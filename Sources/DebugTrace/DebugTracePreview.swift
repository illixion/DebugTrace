import Foundation

// What the preview of a staged trace reads its files through: a text file as
// numbered lines that can be searched, and a crash report as a summary. Rules
// only, so DebugTraceUI draws them and the tests cover them without a view.

/// A staged text file as lines, for a list that draws only what is on screen.
public struct DebugTraceFileText: Sendable, Equatable {
    public struct Line: Sendable, Equatable, Identifiable {
        /// Position in `lines`.
        public let id: Int
        /// The line's number in the file, from 1. A line too long to draw as
        /// one row continues on the next rows under the same number.
        public let number: Int
        public let isContinuation: Bool
        public let text: String
    }

    public let lines: [Line]
    /// Whether the text was laid out again for reading: JSON written on one
    /// line is shown indented. The bytes that are sent are not changed.
    public let reformatted: Bool

    /// Longer lines are split, so one row never lays out megabytes of text.
    public static let maxLineLength = 2_000

    public init(_ file: DebugTraceStagedFile) {
        self.init(text: file.text ?? "", isJSON: (file.path as NSString).pathExtension.lowercased() == "json")
    }

    public init(text: String, isJSON: Bool = false) {
        var text = text
        var reformatted = false
        // JSON written compactly is one unreadable line; files the trace
        // builder wrote are indented already and are shown as they are.
        if isJSON, !text.trimmingCharacters(in: .whitespacesAndNewlines).contains("\n"),
           let value = try? JSONValue.parse(Data(text.utf8)) {
            let pretty = String(decoding: value.serialized(pretty: true), as: UTF8.self)
            if pretty != text {
                text = pretty
                reformatted = true
            }
        }
        var lines: [Line] = []
        var number = 0
        text.enumerateLines { line, _ in
            number += 1
            if line.count <= Self.maxLineLength {
                lines.append(Line(id: lines.count, number: number, isContinuation: false, text: line))
                return
            }
            var rest = Substring(line)
            var first = true
            while !rest.isEmpty {
                let piece = rest.prefix(Self.maxLineLength)
                lines.append(Line(id: lines.count, number: number, isContinuation: !first, text: String(piece)))
                rest = rest.dropFirst(piece.count)
                first = false
            }
        }
        self.lines = lines
        self.reformatted = reformatted
    }

    /// The lines containing `query`, ignoring case; all of them for an empty query.
    public func matches(_ query: String) -> [Line] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return lines }
        return lines.filter { $0.text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Where `query` occurs in `line`, as character offsets, for highlighting.
    public static func occurrences(of query: String, in line: String) -> [Range<Int>] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var found: [Range<Int>] = []
        var start = line.startIndex
        while start < line.endIndex,
              let range = line.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: start..<line.endIndex) {
            let lower = line.distance(from: line.startIndex, to: range.lowerBound)
            found.append(lower..<(lower + line.distance(from: range.lowerBound, to: range.upperBound)))
            start = range.isEmpty ? line.index(after: range.lowerBound) : range.upperBound
        }
        return found
    }
}

/// What a `crashes/<id>.json` report says, for a person deciding whether to
/// send it: the kind of event, when, which build, and where it happened.
///
/// Reads both of MetricKit's layouts (`MetricManager` on 27 and later,
/// `MXMetricManager` before) and both ways a call stack is stored: flat
/// `frames` with a `depth`, as `DebugCrashReports` writes them, and nested
/// `subFrames`, as older builds did. Nothing here is symbolicated: a frame is
/// a binary's name and an offset, which is all the device has.
public struct DebugCrashSummary: Sendable, Equatable {
    public struct Frame: Sendable, Equatable {
        public let binary: String
        public let offset: Int

        public var text: String { "\(binary) +0x\(String(offset, radix: 16))" }
    }

    public struct Diagnostic: Sendable, Equatable, Identifiable {
        public let id: Int
        /// "Crash", "Hang", "CPU exception", "Disk-write exception", "Slow launch".
        public let kind: String
        /// "signal 5 (SIGTRAP)", "exception type 6", "hung for 2.4 s".
        public let facts: [String]
        /// The build the event happened in, which can be older than the one reporting it.
        public let build: String?
        public let version: String?
        public let os: String?
        /// Whether `frames` is the thread the system blamed, rather than just the first one.
        public let blamed: Bool
        /// The start of that thread's stack, innermost call first.
        public let frames: [Frame]
        /// How many frames the thread has in all.
        public let frameCount: Int
        public let threadCount: Int
    }

    public let id: String?
    /// When the app received the report, which is at the launch after the event.
    public let receivedAt: String?
    /// `MetricManager` or `MXMetricManager`.
    public let source: String?
    public let kinds: [String]
    /// The period the report covers.
    public let begin: String?
    public let end: String?
    public let diagnostics: [Diagnostic]

    public static let shownFrames = 12

    /// Nil when the data is not a stored report envelope.
    public init?(_ data: Data) {
        guard let envelope = try? JSONValue.parse(data), let report = envelope["report"]?.objectValue else { return nil }
        id = envelope["id"]?.stringValue
        receivedAt = envelope["receivedAt"]?.stringValue
        source = envelope["source"]?.stringValue
        kinds = envelope["kinds"]?.arrayValue?.compactMap(\.stringValue) ?? []
        begin = report["timeRange"]?["begin"]?.stringValue ?? Self.text(report["timeStampBegin"])
        end = report["timeRange"]?["end"]?.stringValue ?? Self.text(report["timeStampEnd"])

        let environment = report["environment"]
        let sharedMeta = report["metaData"]
        var found: [Diagnostic] = []
        for key in report.keys.sorted() {
            // 27 and later: one `crashDiagnostic`; before: a list, `crashDiagnostics`.
            let items: [JSONValue]
            if key.hasSuffix("Diagnostics") {
                items = report[key]?.arrayValue ?? []
            } else if key.hasSuffix("Diagnostic"), let one = report[key] {
                items = [one]
            } else {
                continue
            }
            for item in items where item.objectValue != nil {
                found.append(Self.diagnostic(id: found.count, key: key, item,
                                             meta: item["diagnosticMetaData"] ?? sharedMeta, environment: environment))
            }
        }
        diagnostics = found
    }

    private static func diagnostic(id: Int, key: String, _ item: JSONValue, meta: JSONValue?,
                                   environment: JSONValue?) -> Diagnostic {
        func value(_ name: String) -> JSONValue? { item[name] ?? meta?[name] }
        var facts: [String] = []
        if let signal = value("signal")?.intValue {
            facts.append("signal \(signal)" + (signalNames[signal].map { " (\($0))" } ?? ""))
        }
        if let type = value("exceptionType")?.intValue { facts.append("exception type \(type)") }
        if let code = value("exceptionCode")?.intValue { facts.append("exception code \(code)") }
        if let reason = text(value("terminationReason")) { facts.append("ended: \(reason)") }
        if let message = text(value("exceptionReason")?["composedMessage"]) { facts.append("reason: \(message)") }
        if let duration = measurement(value("hangDuration")) { facts.append("hung for \(duration)") }
        if let cpu = measurement(value("totalCPUTime")) { facts.append("CPU time \(cpu)") }
        if let sampled = measurement(value("totalSampledTime")) { facts.append("over \(sampled)") }
        if let writes = measurement(value("writesCaused") ?? value("totalWritesCaused")) { facts.append("wrote \(writes)") }
        if let launch = measurement(value("launchDuration")) { facts.append("launch took \(launch)") }

        let threads = item["callStackTree"].map(threads) ?? []
        let chosen = threads.first { $0.attributed } ?? threads.first
        let os: String? = text(meta?["osVersion"]) ?? environment?["osVersion"].flatMap { version in
            let parts = [version["platform"], version["number"]].compactMap(text)
            let build = text(version["buildNumber"]).map { " (\($0))" } ?? ""
            return parts.isEmpty ? nil : parts.joined(separator: " ") + build
        }
        return Diagnostic(
            id: id, kind: kindName(key), facts: facts,
            build: text(meta?["appBuildVersion"]) ?? text(environment?["applicationBuildVersion"]),
            version: text(meta?["appVersion"]) ?? text(environment?["applicationVersion"]),
            os: os, blamed: chosen?.attributed ?? false,
            frames: Array((chosen?.frames ?? []).prefix(shownFrames)),
            frameCount: chosen?.frames.count ?? 0, threadCount: threads.count)
    }

    /// Each thread's stack as one chain, innermost call first.
    private static func threads(_ tree: JSONValue) -> [(attributed: Bool, frames: [Frame])] {
        var names: [String: String] = [:]
        for binary in tree["binaryInfo"]?.arrayValue ?? [] {
            if let uuid = binary["uuid"]?.stringValue { names[uuid] = binary["name"]?.stringValue }
        }
        func frame(_ raw: JSONValue) -> Frame {
            let name = raw["binaryName"]?.stringValue ?? raw["binaryUUID"]?.stringValue.flatMap { names[$0] } ?? "?"
            return Frame(binary: name, offset: raw["offsetIntoBinaryTextSegment"]?.intValue ?? 0)
        }
        var out: [(Bool, [Frame])] = []
        // 27 and later, then before.
        for thread in (tree["callStackThreads"]?.arrayValue ?? []) + (tree["callStacks"]?.arrayValue ?? []) {
            let attributed = thread["threadAttributed"]?.boolValue ?? false
            if let flat = thread["frames"]?.arrayValue {
                for chain in flatChains(flat) { out.append((attributed, chain.map(frame))) }
            }
            var roots = thread["rootFrames"]?.arrayValue ?? []
            if let legacy = thread["callStackRootFrames"] {
                roots += legacy.arrayValue ?? (legacy.objectValue != nil ? [legacy] : [])
            }
            for root in roots where root.objectValue != nil {
                out.append((attributed, heaviest(root).map(frame)))
            }
        }
        return out
    }

    /// One chain per root of a flat frame list, following the branch with the
    /// most samples: a crash is one chain, a hang a tree.
    static func flatChains(_ frames: [JSONValue]) -> [[JSONValue]] {
        func depth(_ index: Int) -> Int { frames[index]["depth"]?.intValue ?? 0 }
        func samples(_ index: Int) -> Int { frames[index]["sampleCount"]?.intValue ?? 0 }
        var chains: [[JSONValue]] = []
        for start in frames.indices where depth(start) == 0 {
            var chain = [frames[start]]
            var current = start
            while true {
                let level = depth(current)
                var best: Int?
                var next = current + 1
                while next < frames.count, depth(next) > level {
                    if depth(next) == level + 1, best.map({ samples(next) > samples($0) }) ?? true { best = next }
                    next += 1
                }
                guard let best else { break }
                chain.append(frames[best])
                current = best
            }
            chains.append(chain)
        }
        return chains
    }

    /// The same for a nested tree. A loop, not recursion: a stack can be hundreds of frames deep.
    static func heaviest(_ root: JSONValue) -> [JSONValue] {
        var chain: [JSONValue] = []
        var frame: JSONValue? = root
        while let current = frame {
            chain.append(current)
            frame = (current["subFrames"]?.arrayValue ?? [])
                .max { ($0["sampleCount"]?.intValue ?? 0) < ($1["sampleCount"]?.intValue ?? 0) }
        }
        return chain
    }

    private static func kindName(_ key: String) -> String {
        let stem = key.hasSuffix("Diagnostics") ? String(key.dropLast("Diagnostics".count))
            : key.hasSuffix("Diagnostic") ? String(key.dropLast("Diagnostic".count)) : key
        switch stem {
        case "crash": return "Crash"
        case "hang": return "Hang"
        case "cpuException": return "CPU exception"
        case "diskWriteException": return "Disk-write exception"
        case "appLaunch": return "Slow launch"
        default: return stem
        }
    }

    private static let signalNames: [Int: String] = [
        4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 13: "SIGPIPE",
    ]

    /// A string, or a number written out; nil for anything else or an empty string.
    private static func text(_ value: JSONValue?) -> String? {
        if let string = value?.stringValue { return string.isEmpty ? nil : string }
        if let int = value?.intValue { return String(int) }
        if let double = value?.doubleValue { return String(double) }
        return nil
    }

    /// `{value, unit}` (27 and later) as "2.4 s"; a plain string or number as it is.
    private static func measurement(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let amount = value["value"]?.doubleValue {
            let number = amount == amount.rounded() ? String(Int(amount)) : String(format: "%.2f", amount)
            return [number, value["unit"]?.stringValue].compactMap { $0 }.joined(separator: " ")
        }
        return text(value)
    }
}
