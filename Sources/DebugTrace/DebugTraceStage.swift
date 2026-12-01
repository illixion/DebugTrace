import DebugLog
import Foundation

/// What a trace may carry, picked per capture. `README.md`, `info.json` and
/// `note.txt` always go in: the first two say what the trace is, the third is
/// the reporter's own words.
public enum DebugTraceCategory: String, CaseIterable, Sendable, Codable, Identifiable {
    /// `logs.txt`, and `system-log.txt` where the configuration allows it.
    case logs
    /// `breadcrumbs.jsonl` and `breadcrumbs.previous.jsonl`.
    case breadcrumbs
    /// `snapshot.json`, binary query results and registered attachments.
    case appState
    /// `crashes/<id>.json`: the OS's reports about earlier runs. MetricKit's
    /// exception reason can carry strings the app never chose to log, so a
    /// report meant for strangers leaves these out unless the person ticks them.
    case crashReports

    public var id: String { rawValue }

    /// For a checkbox.
    public var title: String {
        switch self {
        case .logs: "Logs"
        case .breadcrumbs: "What the app was doing"
        case .appState: "App state"
        case .crashReports: "Crash reports"
        }
    }
}

/// How one capture differs from the configuration.
public struct DebugTraceCaptureOptions: Sendable, Equatable {
    public var categories: Set<DebugTraceCategory>
    /// Captures this trace in a stricter privacy mode than the app runs in.
    /// It can only tighten: `.release` on a development build gives a release
    /// trace (release-safe endpoints only, no unified log), while
    /// `.development` on a release build changes nothing. Nil: the
    /// configuration's mode.
    public var privacy: DebugPrivacyMode?
    /// Unified-log history for `system-log.txt`. Nil: the configuration's.
    public var logWindowSeconds: Int?

    public init(categories: Set<DebugTraceCategory> = Set(DebugTraceCategory.allCases),
                privacy: DebugPrivacyMode? = nil, logWindowSeconds: Int? = nil) {
        self.categories = categories
        self.privacy = privacy
        self.logWindowSeconds = logWindowSeconds
    }

    /// Everything the configuration allows; what `capture` has always done.
    public static let standard = DebugTraceCaptureOptions()

    /// For a problem report a stranger sends to a public tracker: redacted as
    /// a release build would be, crash reports left out until ticked.
    public static let report = DebugTraceCaptureOptions(categories: [.logs, .breadcrumbs, .appState],
                                                        privacy: .release)

    func effectivePrivacy(_ configured: DebugPrivacyMode) -> DebugPrivacyMode {
        privacy == .release || configured == .release ? .release : .development
    }
}

/// One file of a staged trace, with what it is, for the preview.
public struct DebugTraceStagedFile: Sendable, Identifiable, Equatable {
    public let path: String
    public let data: Data
    /// Nil for the files every trace carries (`README.md`, `info.json`, `note.txt`).
    public let category: DebugTraceCategory?
    /// One line for the person deciding whether to send it.
    public let summary: String

    public var id: String { path }
    public var bytes: Int { data.count }

    /// The last path component, for a row inside its folder.
    public var name: String { (path as NSString).lastPathComponent }

    /// Opened as text in the preview: logs, JSON, Markdown.
    public var isText: Bool {
        ["txt", "json", "jsonl", "md", "log", "ips"].contains((path as NSString).pathExtension.lowercased())
    }

    public var text: String? { isText ? String(decoding: data, as: UTF8.self) : nil }

    /// Whether the preview opens at the file's end: logs and breadcrumbs
    /// grow downwards, so what happened last is what the reader wants first.
    public var opensAtEnd: Bool { category == .logs || category == .breadcrumbs || path.hasSuffix(".breadcrumbs.jsonl") }

    /// A `crashes/<id>.json` report, which the preview shows as a summary
    /// (`DebugCrashSummary`) before the raw JSON.
    public var isCrashReport: Bool { category == .crashReports && path.hasSuffix(".json") }

    public init(path: String, data: Data, category: DebugTraceCategory?, summary: String) {
        self.path = path
        self.data = data
        self.category = category
        self.summary = summary
    }
}

/// A trace whose files are gathered but not yet sealed: the person can read
/// every file and remove some before `DebugTrace.seal` writes the manifest,
/// signs it and zips exactly what is left.
public struct DebugTraceStage: Sendable, Identifiable {
    public let id: String
    public let createdAt: Date
    public private(set) var note: String?
    /// The mode the files were captured in, after `DebugTraceCaptureOptions.privacy`.
    public let privacy: DebugPrivacyMode
    public let categories: Set<DebugTraceCategory>
    public private(set) var files: [DebugTraceStagedFile]
    /// Paths taken out after capture, in the order they were removed.
    public private(set) var removed: [String] = []

    let session: String
    let app: DebugTraceManifest.App
    let device: DebugTraceManifest.Device

    public var bytes: Int { files.reduce(0) { $0 + $1.bytes } }

    public func file(_ path: String) -> DebugTraceStagedFile? {
        files.first { $0.path == path }
    }

    /// Takes a file out of the trace. The manifest is written at seal time,
    /// so it lists only what is left. Returns whether the path was there.
    @discardableResult
    public mutating func remove(_ path: String) -> Bool {
        guard let index = files.firstIndex(where: { $0.path == path }) else { return false }
        files.remove(at: index)
        removed.append(path)
        return true
    }

    /// Takes out every file of a category, for a checkbox unticked after capture.
    public mutating func remove(category: DebugTraceCategory) {
        for file in files where file.category == category {
            remove(file.path)
        }
    }

    /// Replaces the reporter's note without gathering the other files again,
    /// so a note typed after the capture changes nothing the person has
    /// already read. Redacted like the note of a capture; nil or empty takes
    /// `note.txt` out.
    public mutating func setNote(_ note: String?) {
        let text = note?.isEmpty == false ? note : nil
        self.note = text
        files.removeAll { $0.path == Self.notePath }
        removed.removeAll { $0 == Self.notePath }
        guard let text else { return }
        let redacted = DebugTrace.configurationSnapshot.redactor.redact(text)
        files.append(DebugTraceStagedFile(path: Self.notePath, data: Data(redacted.utf8), category: nil,
                                          summary: "Your note"))
    }

    static let notePath = "note.txt"

    /// One row of a folder in the preview: a file, or a folder with what it holds.
    public enum Entry: Identifiable, Sendable, Equatable {
        case file(DebugTraceStagedFile)
        /// `path` ends in a slash (`crashes/`), ready for `entries(in:)`.
        case folder(name: String, path: String, fileCount: Int, bytes: Int)

        public var id: String {
            switch self {
            case .file(let file): file.path
            case .folder(_, let path, _, _): path
            }
        }
    }

    /// What sits directly inside `folder`: `""` is the top level, `"crashes/"`
    /// a folder. Files come first, in the order they were gathered, then
    /// folders by name, so a preview shows one level per screen.
    public func entries(in folder: String = "") -> [Entry] {
        var rows: [Entry] = []
        var folders: [String: (count: Int, bytes: Int)] = [:]
        for file in files where file.path.hasPrefix(folder) {
            let rest = file.path.dropFirst(folder.count)
            if let slash = rest.firstIndex(of: "/") {
                let name = String(rest[..<slash])
                folders[name, default: (0, 0)].count += 1
                folders[name, default: (0, 0)].bytes += file.bytes
            } else {
                rows.append(.file(file))
            }
        }
        for name in folders.keys.sorted() {
            let held = folders[name] ?? (0, 0)
            rows.append(.folder(name: name, path: "\(folder)\(name)/", fileCount: held.count, bytes: held.bytes))
        }
        return rows
    }

    init(id: String, createdAt: Date, note: String?, privacy: DebugPrivacyMode,
         categories: Set<DebugTraceCategory>, files: [DebugTraceStagedFile],
         session: String, app: DebugTraceManifest.App, device: DebugTraceManifest.Device) {
        self.id = id
        self.createdAt = createdAt
        self.note = note
        self.privacy = privacy
        self.categories = categories
        self.files = files
        self.session = session
        self.app = app
        self.device = device
    }
}
