import CryptoKit
import Foundation
import os
#if canImport(MetricKit) && !os(tvOS)
import MetricKit
#endif

/// One batch of diagnostics the OS delivered about an earlier run.
public struct DebugCrashReport: Sendable, Identifiable {
    public let id: String
    public let receivedAt: Date
    /// `crash`, `hang`, `cpuException`, `diskWriteException`, `appLaunch`.
    public let kinds: [String]
    /// The stored envelope: `{id, receivedAt, source, kinds, report}`, where
    /// `report` is MetricKit's own JSON.
    public let data: Data
    /// Breadcrumbs snapshotted when the report arrived, if any (`<id>.breadcrumbs.jsonl`).
    public let breadcrumbsData: Data?

    public init(id: String, receivedAt: Date, kinds: [String], data: Data, breadcrumbsData: Data? = nil) {
        self.id = id
        self.receivedAt = receivedAt
        self.kinds = kinds
        self.data = data
        self.breadcrumbsData = breadcrumbsData
    }
}

/// Delivery state of one `DebugCrashReport`.
public enum DebugCrashReportState: String, Codable, Sendable, Equatable {
    case pending
    case uploading
    case uploaded
    case rejected
    case failed
    case shared
}

/// Stored delivery and prompt metadata for one `DebugCrashReport`.
public struct DebugCrashReportRecord: Codable, Sendable, Equatable {
    public var state: DebugCrashReportState
    public var traceId: String?
    public var reason: String?
    public var error: String?
    public var attempts: Int
    public var updatedAt: Date
    public var nextRetryAt: Date?
    public var promptedAt: Date?

    public var referenceId: String? {
        traceId.map { String($0.prefix(8)) }
    }

    public init(
        state: DebugCrashReportState,
        traceId: String? = nil,
        reason: String? = nil,
        error: String? = nil,
        attempts: Int = 0,
        updatedAt: Date = Date(),
        nextRetryAt: Date? = nil,
        promptedAt: Date? = nil
    ) {
        self.state = state
        self.traceId = traceId
        self.reason = reason
        self.error = error
        self.attempts = attempts
        self.updatedAt = updatedAt
        self.nextRetryAt = nextRetryAt
        self.promptedAt = promptedAt
    }

    private enum CodingKeys: String, CodingKey {
        case state, traceId, reason, error, attempts, updatedAt, nextRetryAt, promptedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try container.decode(DebugCrashReportState.self, forKey: .state)
        self.traceId = try container.decodeIfPresent(String.self, forKey: .traceId)
        self.reason = try container.decodeIfPresent(String.self, forKey: .reason)
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
        self.attempts = try container.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        self.nextRetryAt = try container.decodeIfPresent(Date.self, forKey: .nextRetryAt)
        self.promptedAt = try container.decodeIfPresent(Date.self, forKey: .promptedAt)
    }
}

/// One trace or problem report recorded for the in-app status list (kept 7 days).
public struct DebugTraceReportRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public var referenceId: String { String(id.prefix(8)) }
    public let createdAt: Date
    /// `"report"` (user-prepared) or `"automatic"` (uploaded diagnostics).
    public let kind: String
    /// `"prepared"`, `"uploading"`, `"uploaded"`, `"failed"`, or `"rejected"`.
    public var status: String
    public var crashIds: [String]
    public var encrypted: Bool?
    public var filename: String?
    public var error: String?

    public init(
        id: String,
        createdAt: Date = Date(),
        kind: String,
        status: String,
        crashIds: [String] = [],
        encrypted: Bool? = nil,
        filename: String? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.status = status
        self.crashIds = crashIds
        self.encrypted = encrypted
        self.filename = filename
        self.error = error
    }
}

/// Crash, hang and resource-exception diagnostics from MetricKit, kept on disk
/// until a trace carries them off the device.
///
/// An app cannot read the `.ips` files in Settings, but the OS hands the app
/// the same events through MetricKit on the launch after they happen: no signal
/// handler, and it sees kills (watchdog, memory) that one cannot. The report is
/// a call-stack tree of binary UUIDs and offsets, not a symbolicated crash log;
/// the store symbolicates it. See [traces.md](../../Docs/traces.md).
///
/// Lock-guarded like `DebugBreadcrumbs`: MetricKit calls back on its own queue.
public final class DebugCrashReports: @unchecked Sendable {
    public static let shared = DebugCrashReports(
        directory: DebugBreadcrumbs.defaultDirectory?.appendingPathComponent("Diagnostics", isDirectory: true))

    public static let archiveWindow: TimeInterval = 7 * 24 * 3600
    public static let didChangeNotification = Notification.Name("DebugCrashReportsDidChange")

    public let directory: URL?
    private let lock = NSLock()
    private var started = false
    private var didRecord: (@Sendable () -> Void)?
    private var uploadingIds: Set<String> = []
    #if canImport(MetricKit) && !os(tvOS)
    private var retained: [AnyObject] = []
    #endif

    static let keptReports = 20
    static let maxAge: TimeInterval = 14 * 24 * 3600
    private static let uploadsFile = "uploads.json"
    private static let historyFile = "history.json"
    private static let maxBreadcrumbsBytes = 64 * 1024

    public init(directory: URL?) {
        self.directory = directory
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    // MARK: Intake

    /// Subscribes to MetricKit. Idempotent. `didRecord` runs after each new
    /// report is stored. Does nothing on tvOS (no MetricKit) or in a process
    /// with no identity of its own, such as a test runner.
    public func start(didRecord: (@Sendable () -> Void)? = nil) {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        self.didRecord = didRecord
        lock.unlock()
        #if canImport(MetricKit) && !os(tvOS)
        guard let identifier = Bundle.main.bundleIdentifier, !identifier.hasPrefix("com.apple.") else { return }
        // DEBUGTRACE_LEGACY_METRICKIT=1 forces the pre-27 path, to test it on a 27 device.
        let forceLegacy = ProcessInfo.processInfo.environment["DEBUGTRACE_LEGACY_METRICKIT"] == "1"
        // MetricManager and its types exist only in the version 27 SDK, so an older toolchain (Xcode
        // 26.x is Swift 6.3 or earlier, Xcode 27 is Swift 6.4) cannot compile that path even behind
        // `#available`. It falls back to MXMetricManager there.
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *), !forceLegacy {
            startMetricManager()
            return
        }
        #endif
        let subscriber = LegacySubscriber { [weak self] kinds, json in
            self?.record(kinds: kinds, report: json, source: "MXMetricManager",
                         breadcrumbs: Self.snapshotBreadcrumbs())
        }
        lock.lock(); retained = [subscriber]; lock.unlock()
        MXMetricManager.shared.add(subscriber)
        #endif
    }

    #if canImport(MetricKit) && !os(tvOS) && compiler(>=6.4)
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    private func startMetricManager() {
        let manager = MetricManager()
        let task = Task { [weak self] in
            for await report in manager.diagnosticReports {
                guard let self else { return }
                let kind: String
                switch report.result {
                case .crash: kind = "crash"
                case .hang: kind = "hang"
                case .cpuException: kind = "cpuException"
                case .diskWriteException: kind = "diskWriteException"
                case .appLaunch: kind = "appLaunch"
                @unknown default: kind = "unknown"
                }
                // A crash's call-stack tree nests once per frame: converted on a
                // deep stack, with each frame tree flattened as it is encoded,
                // so nothing deep is ever stored (see Self.flattened).
                let json: JSONValue? = DebugDeepStack.run {
                    let encoder = JSONValueEncoder()
                    encoder.intercept = { value in
                        (value as? ContiguousArray<CallStackFrame>).map(Self.flatFrames)
                    }
                    return (try? encoder.encode(report)).map(Self.flattened)
                }
                guard let json else { continue }
                self.record(kinds: [kind], report: json, source: "MetricManager",
                            breadcrumbs: Self.snapshotBreadcrumbs())
            }
        }
        lock.lock(); retained = [manager, TaskBox(task)]; lock.unlock()
    }
    #endif

    func record(kinds: [String], report: JSONValue, source: String, breadcrumbs: Data? = nil) {
        guard let directory else { return }
        let report = report.isDeep ? DebugDeepStack.run { Self.flattened(report) } : report
        let digest = SHA256.hash(data: report.serialized()).prefix(6).map { String(format: "%02x", $0) }.joined()
        let now = Date()
        let url = directory.appendingPathComponent("\(digest).json")
        lock.lock()
        guard !FileManager.default.fileExists(atPath: url.path) else {
            lock.unlock()
            return
        }
        let envelope: JSONValue = [
            "id": .string(digest),
            "receivedAt": .string(DebugTime.iso(now)),
            "source": .string(source),
            "kinds": .array(kinds.map(JSONValue.string)),
            "report": report,
        ]
        do { try envelope.serialized().write(to: url, options: .atomic) } catch {
            lock.unlock()
            return
        }
        if let breadcrumbs, !breadcrumbs.isEmpty {
            let crumbsURL = directory.appendingPathComponent("\(digest).breadcrumbs.jsonl")
            try? Self.trimmedBreadcrumbs(breadcrumbs).write(to: crumbsURL, options: .atomic)
        }
        prune(directory)
        let callback = didRecord
        lock.unlock()
        postDidChange()
        DispatchQueue.global(qos: .utility).async { callback?() }
    }

    // MARK: Flat frames

    /// MetricKit nests a call stack one level per frame (`subFrames`), which
    /// no coder here can take at any real depth: 300 frames overflowed a
    /// task's stack (Hypnos, 2026-10-11) and 256 hit Foundation's 512-level
    /// limit. Stored reports carry each tree as a flat list instead: every
    /// `rootFrames` (27+) or `callStackRootFrames` (older) becomes `frames`,
    /// the tree's frames in depth-first order, each with its `depth` (0 for a
    /// root) and without `subFrames`. A frame's children are the frames after
    /// it one level deeper, up to the next frame at its own depth or less.
    static func flattened(_ value: JSONValue) -> JSONValue {
        switch value {
        case .array(let items):
            return .array(items.map(flattened))
        case .object(let members):
            var out: [String: JSONValue] = [:]
            for (key, member) in members {
                if key == "rootFrames" || key == "callStackRootFrames" {
                    let roots: [JSONValue] = member.arrayValue ?? [member]
                    // Already flat (flattened as MetricKit's report was encoded).
                    let flat = roots.allSatisfy { $0["depth"] != nil && $0["subFrames"] == nil }
                    out["frames"] = .array(flat ? roots : flatFrames(roots))
                } else {
                    out[key] = flattened(member)
                }
            }
            return .object(out)
        default:
            return value
        }
    }

    /// Depth-first, without recursion.
    static func flatFrames(_ roots: [JSONValue]) -> [JSONValue] {
        var out: [JSONValue] = []
        var pending: [(JSONValue, Int)] = roots.reversed().map { ($0, 0) }
        while let (frame, depth) = pending.popLast() {
            guard var members = frame.objectValue else { continue }
            let children = members.removeValue(forKey: "subFrames")?.arrayValue ?? []
            members["depth"] = .int(depth)
            out.append(.object(members))
            for child in children.reversed() { pending.append((child, depth + 1)) }
        }
        return out
    }

    #if canImport(MetricKit) && !os(tvOS) && compiler(>=6.4)
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    static func flatFrames(_ roots: ContiguousArray<CallStackFrame>) -> JSONValue {
        var out: [JSONValue] = []
        var pending: [(CallStackFrame, Int)] = roots.reversed().map { ($0, 0) }
        while let (frame, depth) = pending.popLast() {
            var members: [String: JSONValue] = ["depth": .int(depth)]
            if let uuid = frame.binaryUUID { members["binaryUUID"] = .string(uuid.uuidString) }
            if let address = frame.address { members["address"] = .int(Int(clamping: address)) }
            if let offset = frame.offsetIntoBinaryTextSegment { members["offsetIntoBinaryTextSegment"] = .int(Int(clamping: offset)) }
            if let count = frame.sampleCount { members["sampleCount"] = .int(count) }
            out.append(.object(members))
            for child in frame.subFrames.reversed() { pending.append((child, depth + 1)) }
        }
        return .array(out)
    }
    #endif

    // MARK: Reading

    /// Stored reports, oldest first. `pendingOnly` leaves out those already
    /// uploaded, rejected, or manually shared.
    public func reports(pendingOnly: Bool = false) -> [DebugCrashReport] {
        lock.lock()
        let result = readReportsLocked(pendingOnly: pendingOnly)
        lock.unlock()
        return result
    }

    /// Stored reports within `seconds` (default 7 days), newest first.
    public func archived(within seconds: TimeInterval = archiveWindow) -> [DebugCrashReport] {
        let cutoff = Date().addingTimeInterval(-seconds)
        return reports().filter { $0.receivedAt >= cutoff }.reversed()
    }

    /// Crashes within `seconds` (default 7 days) that have not been prompted
    /// for yet and have not already been uploaded, rejected, or shared; newest first.
    public func unpromptedCrashes(within seconds: TimeInterval = archiveWindow) -> [DebugCrashReport] {
        let cutoff = Date().addingTimeInterval(-seconds)
        lock.lock()
        let done = uploadRecordsLocked(directory)
        let all = readReportsLocked(pendingOnly: false)
        lock.unlock()
        return all.filter { report in
            guard report.receivedAt >= cutoff, report.kinds.contains("crash") else { return false }
            if let rec = done[report.id] {
                if rec.promptedAt != nil { return false }
                if rec.state == .uploaded || rec.state == .rejected || rec.state == .shared { return false }
            }
            return true
        }.reversed()
    }

    /// What a hand-captured trace carries as context: the last week's, at
    /// most ten, newest kept.
    public func recent(limit: Int = 10, within seconds: TimeInterval = archiveWindow) -> [DebugCrashReport] {
        let cutoff = Date().addingTimeInterval(-seconds)
        return Array(reports().filter { $0.receivedAt >= cutoff }.suffix(limit))
    }

    public func status(for id: String) -> DebugCrashReportRecord? {
        lock.lock()
        defer { lock.unlock() }
        var record = directory.map { uploadRecordsLocked($0) }?[id]
        if uploadingIds.contains(id) {
            if record == nil {
                record = DebugCrashReportRecord(state: .uploading)
            } else {
                record?.state = .uploading
            }
        }
        return record
    }

    public func statuses() -> [String: DebugCrashReportRecord] {
        lock.lock()
        defer { lock.unlock() }
        var records = directory.map { uploadRecordsLocked($0) } ?? [:]
        for id in uploadingIds {
            if var existing = records[id] {
                existing.state = .uploading
                records[id] = existing
            } else {
                records[id] = DebugCrashReportRecord(state: .uploading)
            }
        }
        return records
    }

    public func markUploading(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        lock.lock()
        for id in ids { uploadingIds.insert(id) }
        lock.unlock()
        postDidChange()
    }

    public func clearUploading(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        lock.lock()
        for id in ids { uploadingIds.remove(id) }
        lock.unlock()
        postDidChange()
    }

    /// Records the store's verdict so an uploaded or refused report is not
    /// sent again.
    public func markDone(_ ids: [String], state: String, traceId: String? = nil, reason: String? = nil) {
        guard !ids.isEmpty else { return }
        let resolvedState: DebugCrashReportState
        switch state {
        case "uploaded": resolvedState = .uploaded
        case "rejected": resolvedState = .rejected
        case "shared": resolvedState = .shared
        case "failed": resolvedState = .failed
        default: resolvedState = .pending
        }
        let now = Date()
        lock.lock()
        for id in ids { uploadingIds.remove(id) }
        if let directory {
            var records = uploadRecordsLocked(directory)
            for id in ids {
                var rec = records[id] ?? DebugCrashReportRecord(state: resolvedState, updatedAt: now)
                rec.state = resolvedState
                if let traceId { rec.traceId = traceId }
                rec.reason = reason
                rec.error = nil
                rec.nextRetryAt = nil
                rec.updatedAt = now
                if resolvedState == .uploaded {
                    rec.attempts += 1
                }
                records[id] = rec
            }
            saveUploadRecordsLocked(records, directory: directory)
        }
        lock.unlock()
        postDidChange()
    }

    /// Records a transient upload failure and optional backoff time for the
    /// next automatic attempt.
    public func markFailed(_ ids: [String], error: String, nextRetryAt: Date?) {
        guard !ids.isEmpty else { return }
        let now = Date()
        lock.lock()
        for id in ids { uploadingIds.remove(id) }
        if let directory {
            var records = uploadRecordsLocked(directory)
            for id in ids {
                var rec = records[id] ?? DebugCrashReportRecord(state: .failed, updatedAt: now)
                rec.state = .failed
                rec.error = error
                rec.attempts += 1
                rec.nextRetryAt = nextRetryAt
                rec.updatedAt = now
                records[id] = rec
            }
            saveUploadRecordsLocked(records, directory: directory)
        }
        lock.unlock()
        postDidChange()
    }

    /// Records that the user saw the relaunch crash prompt for these crashes.
    /// Does not alter `state`, so automatic uploads or manual reporting still work.
    public func markPrompted(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let now = Date()
        lock.lock()
        if let directory {
            var records = uploadRecordsLocked(directory)
            for id in ids {
                var rec = records[id] ?? DebugCrashReportRecord(state: .pending, updatedAt: now)
                if rec.promptedAt == nil { rec.promptedAt = now }
                rec.updatedAt = now
                records[id] = rec
            }
            saveUploadRecordsLocked(records, directory: directory)
        }
        lock.unlock()
        postDidChange()
    }

    /// Records that a crash was included in a manually prepared/shared problem report.
    public func markShared(_ ids: [String], traceId: String) {
        guard !ids.isEmpty else { return }
        let now = Date()
        lock.lock()
        for id in ids { uploadingIds.remove(id) }
        if let directory {
            var records = uploadRecordsLocked(directory)
            for id in ids {
                var rec = records[id] ?? DebugCrashReportRecord(state: .shared, updatedAt: now)
                rec.state = .shared
                rec.traceId = traceId
                if rec.promptedAt == nil { rec.promptedAt = now }
                rec.error = nil
                rec.nextRetryAt = nil
                rec.updatedAt = now
                records[id] = rec
            }
            saveUploadRecordsLocked(records, directory: directory)
        }
        lock.unlock()
        postDidChange()
    }

    /// Deletes a stored crash report, its companion breadcrumbs, and its status entry.
    public func delete(_ id: String) {
        guard !id.isEmpty, !id.contains("/"), !id.contains("\\"), id != ".", id != ".." else { return }
        lock.lock()
        uploadingIds.remove(id)
        if let directory {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).json"))
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).breadcrumbs.jsonl"))
            var records = uploadRecordsLocked(directory)
            if records.removeValue(forKey: id) != nil {
                saveUploadRecordsLocked(records, directory: directory)
            }
        }
        lock.unlock()
        postDidChange()
    }

    // MARK: Report history

    public func recordReport(_ record: DebugTraceReportRecord) {
        lock.lock()
        if let directory {
            var entries = readHistoryLocked(directory)
            entries.removeAll { $0.id == record.id }
            entries.append(record)
            let cutoff = Date().addingTimeInterval(-Self.archiveWindow)
            entries = entries
                .filter { $0.createdAt >= cutoff }
                .sorted { $0.createdAt > $1.createdAt }
            if entries.count > Self.keptReports {
                entries = Array(entries.prefix(Self.keptReports))
            }
            if let data = try? Self.encoder.encode(entries) {
                try? data.write(to: directory.appendingPathComponent(Self.historyFile), options: .atomic)
            }
        }
        lock.unlock()
        postDidChange()
    }

    public func reportHistory(within seconds: TimeInterval = archiveWindow) -> [DebugTraceReportRecord] {
        let cutoff = Date().addingTimeInterval(-seconds)
        lock.lock()
        let entries = directory.map { readHistoryLocked($0) } ?? []
        lock.unlock()
        return entries
            .filter { $0.createdAt >= cutoff }
            .sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: Files

    private enum UploadEntry: Codable {
        case legacy(String)
        case record(DebugCrashReportRecord)

        init(from decoder: any Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let legacy = try? single.decode(String.self) {
                self = .legacy(legacy)
                return
            }
            self = .record(try single.decode(DebugCrashReportRecord.self))
        }

        func encode(to encoder: any Encoder) throws {
            switch self {
            case .legacy(let text):
                var container = encoder.singleValueContainer()
                try container.encode(text)
            case .record(let record):
                try record.encode(to: encoder)
            }
        }

        var record: DebugCrashReportRecord {
            switch self {
            case .legacy(let text):
                let state: DebugCrashReportState
                switch text {
                case "uploaded": state = .uploaded
                case "rejected": state = .rejected
                case "shared": state = .shared
                case "failed": state = .failed
                default: state = .pending
                }
                return DebugCrashReportRecord(state: state, updatedAt: .distantPast)
            case .record(let record):
                var copy = record
                if copy.state == .uploading { copy.state = .pending }
                return copy
            }
        }
    }

    private func readReportsLocked(pendingOnly: Bool) -> [DebugCrashReport] {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let done = uploadRecordsLocked(directory)
        var reports: [DebugCrashReport] = []
        for name in names where name.hasSuffix(".json") && name != Self.uploadsFile && name != Self.historyFile {
            let url = directory.appendingPathComponent(name)
            guard var data = try? Data(contentsOf: url) else { continue }
            // Stored before frames were flattened: flatten it once, on a deep
            // stack, and keep the flat copy.
            if JSONValue.nesting(of: data) > DebugDeepStack.depthThreshold {
                guard let flat = DebugDeepStack.run({ () -> Data? in
                    guard var deep = try? JSONValue.parse(data) else { return nil }
                    let flat = Self.flattened(deep).serialized()
                    JSONValue.dismantle(&deep)
                    return flat
                }) else { continue }
                try? flat.write(to: url, options: .atomic)
                data = flat
            }
            guard let envelope = try? JSONValue.parse(data),
                  let id = envelope["id"]?.stringValue else { continue }
            if pendingOnly, let state = done[id]?.state, state == .uploaded || state == .rejected || state == .shared {
                continue
            }
            let received = envelope["receivedAt"]?.stringValue.flatMap(Self.parseDate) ?? .distantPast
            let kinds = envelope["kinds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let crumbsURL = directory.appendingPathComponent("\(id).breadcrumbs.jsonl")
            let breadcrumbs = try? Data(contentsOf: crumbsURL)
            reports.append(DebugCrashReport(id: id, receivedAt: received, kinds: kinds, data: data,
                                            breadcrumbsData: breadcrumbs))
        }
        return reports.sorted { $0.receivedAt < $1.receivedAt }
    }

    private func uploadRecordsLocked(_ directory: URL?) -> [String: DebugCrashReportRecord] {
        guard let directory,
              let data = try? Data(contentsOf: directory.appendingPathComponent(Self.uploadsFile)),
              let raw = try? Self.decoder.decode([String: UploadEntry].self, from: data) else { return [:] }
        return raw.mapValues(\.record)
    }

    private func saveUploadRecordsLocked(_ records: [String: DebugCrashReportRecord], directory: URL) {
        if let data = try? Self.encoder.encode(records) {
            try? data.write(to: directory.appendingPathComponent(Self.uploadsFile), options: .atomic)
        }
    }

    private func readHistoryLocked(_ directory: URL) -> [DebugTraceReportRecord] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.historyFile)),
              let decoded = try? Self.decoder.decode([DebugTraceReportRecord].self, from: data) else { return [] }
        return decoded
    }

    /// Called with the lock held. Drops reports past the age or count cap.
    private func prune(_ directory: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        let reports = files.filter { $0.pathExtension == "json" && $0.lastPathComponent != Self.uploadsFile && $0.lastPathComponent != Self.historyFile }
            .map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        let cutoff = Date().addingTimeInterval(-Self.maxAge)
        var removedIDs: [String] = []
        for (index, entry) in reports.enumerated() where index >= Self.keptReports || entry.1 < cutoff {
            let stem = entry.0.deletingPathExtension().lastPathComponent
            removedIDs.append(stem)
            try? FileManager.default.removeItem(at: entry.0)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(stem).breadcrumbs.jsonl"))
        }
        if !removedIDs.isEmpty {
            var records = uploadRecordsLocked(directory)
            var changed = false
            for id in removedIDs where records.removeValue(forKey: id) != nil {
                changed = true
            }
            if changed { saveUploadRecordsLocked(records, directory: directory) }
        }
    }

    private func postDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    private static func snapshotBreadcrumbs() -> Data? {
        let contents = DebugTrace.breadcrumbs.fileContents()
        var combined = Data()
        if let previous = contents.previous { combined.append(previous) }
        if let current = contents.current { combined.append(current) }
        return combined.isEmpty ? nil : trimmedBreadcrumbs(combined)
    }

    private static func trimmedBreadcrumbs(_ data: Data) -> Data {
        guard data.count > maxBreadcrumbsBytes else { return data }
        let slice = data.suffix(maxBreadcrumbsBytes)
        if let newline = slice.firstIndex(of: 0x0A) {
            let after = slice.index(after: newline)
            if after < slice.endIndex {
                return Data(slice[after...])
            }
        }
        return Data(slice)
    }

    private static func parseDate(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601.year().month().day()
            .time(includingFractionalSeconds: true).timeZone(separator: .omitted)))
            ?? (try? Date(text, strategy: .iso8601.year().month().day()
                .time(includingFractionalSeconds: false).timeZone(separator: .omitted)))
    }

    private static var encoder: JSONEncoder { JSONValue.valueEncoder() }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = parseDate(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid ISO 8601 date: \(text)")
            }
            return date
        }
        return decoder
    }
}

#if canImport(MetricKit) && !os(tvOS)
private final class TaskBox: @unchecked Sendable {
    let task: Task<Void, Never>
    init(_ task: Task<Void, Never>) { self.task = task }
    deinit { task.cancel() }
}

/// The pre-iOS 27 delivery path.
private final class LegacySubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    private let handler: @Sendable ([String], JSONValue) -> Void

    init(handler: @escaping @Sendable ([String], JSONValue) -> Void) {
        self.handler = handler
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            var kinds: [String] = []
            if payload.crashDiagnostics?.isEmpty == false { kinds.append("crash") }
            if payload.hangDiagnostics?.isEmpty == false { kinds.append("hang") }
            if payload.cpuExceptionDiagnostics?.isEmpty == false { kinds.append("cpuException") }
            if payload.diskWriteExceptionDiagnostics?.isEmpty == false { kinds.append("diskWriteException") }
            #if !os(macOS)
            if payload.appLaunchDiagnostics?.isEmpty == false { kinds.append("appLaunch") }
            #endif
            let data = payload.jsonRepresentation()
            guard let json: JSONValue = DebugDeepStack.run({
                guard var deep = try? JSONValue.parse(data) else { return nil }
                let flat = DebugCrashReports.flattened(deep)
                JSONValue.dismantle(&deep)
                return flat
            }) else { continue }
            handler(kinds, json)
        }
    }
}
#endif
