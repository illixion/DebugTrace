import DebugLog
import Foundation
import os

/// The app's registry of debug endpoints — one list that the HTTP server, the
/// MCP endpoint and the debug trace all read.
///
/// That single list is the point: whatever an app exposes for a model to
/// query live is, with no extra code, what a trace captures for a model to
/// read later. A feature adds an endpoint here once and appears everywhere.
///
/// `@MainActor`, like the servers it replaces: handlers read app models
/// race-free with no snapshot plumbing, and traffic is a handful of small
/// requests while someone is debugging.
@MainActor
public final class DebugSurface {
    public static let shared = DebugSurface()

    /// A file a trace includes as-is (LambdaVision's `crash.log`).
    public struct Attachment: Sendable {
        public let name: String
        /// Whether a release-privacy trace (an App Store build's, or a problem report) may
        /// carry it: only a file with no personal content. Off by default, as for endpoints.
        public let releaseSafe: Bool
        public let provider: @MainActor @Sendable () async throws -> Data?
    }

    /// Names apps may register: camelCase, as tool names for MCP and as
    /// path segments for HTTP. Built-ins take a leading underscore.
    public static let namePattern = "^[a-z][A-Za-z0-9]{0,47}$"

    /// Endpoint results larger than this are refused from snapshots, so one
    /// runaway provider can't crowd out the rest of a trace.
    public static let snapshotProviderLimit = 512 * 1024

    public let allowCommands: Bool
    private var endpoints: [String: DebugEndpoint] = [:]
    private var order: [String] = []
    private var attachments: [String: Attachment] = [:]
    private let nameRegex = try! NSRegularExpression(pattern: DebugSurface.namePattern)

    /// - Parameter allowCommands: false makes this a read-only surface:
    ///   commands stay listed (so a model is told why) but refuse to run.
    public init(includeBuiltins: Bool = true, allowCommands: Bool = true) {
        self.allowCommands = allowCommands
        if includeBuiltins { registerBuiltins() }
    }

    // MARK: Registration

    /// Registers an endpoint, replacing one of the same name from the same module.
    ///
    /// One process can host several apps (Nexus). Each registers inside `inModule(_:_:)`, which tags
    /// its endpoints, and a name another module already holds is never silently replaced: the
    /// newcomer is registered as `<module><Name>` (`ravenList`) with a note in its description, and
    /// the clash is logged. Names stay as each app wrote them otherwise, so an app's own docs,
    /// skills and panels work the same standalone and hosted.
    public func register(_ endpoint: DebugEndpoint) {
        var endpoint = endpoint
        if !endpoint.isBuiltin, endpoint.module == nil, let registeringModule {
            endpoint = endpoint.inModule(registeringModule)
        }
        precondition(endpoint.isBuiltin || isValidName(endpoint.name),
                     "DebugSurface: '\(endpoint.name)' is not a valid endpoint name (\(Self.namePattern))")
        if !endpoint.isBuiltin, let taken = endpoints[endpoint.name], taken.module != endpoint.module {
            guard let moved = movedAside(endpoint, taken: taken) else { return }
            endpoint = moved
        }
        if endpoints[endpoint.name] == nil { order.append(endpoint.name) }
        endpoints[endpoint.name] = endpoint
    }

    public func register(_ endpoints: [DebugEndpoint]) {
        for endpoint in endpoints { register(endpoint) }
    }

    public func unregister(_ name: String) {
        endpoints[name] = nil
        order.removeAll { $0 == name }
    }

    /// Everything registered while `body` runs belongs to `module`: a short camelCase name for one
    /// app of a process that hosts several (`character`, `hypnos`). The host wraps each module's
    /// construction in this, so the modules themselves need no change.
    public func inModule<T>(_ module: String, _ body: () throws -> T) rethrows -> T {
        precondition(Self.isValidModuleName(module),
                     "DebugSurface: '\(module)' is not a valid module name (\(Self.modulePattern))")
        let outer = registeringModule
        registeringModule = module
        defer { registeringModule = outer }
        return try body()
    }

    /// Removes every endpoint a module registered, for a module that is torn down.
    public func unregister(module: String) {
        let names = order.filter { endpoints[$0]?.module == module }
        for name in names { unregister(name) }
    }

    /// Modules that registered endpoints, in the order they first did.
    public var modules: [String] {
        var seen = Set<String>()
        return order.compactMap { endpoints[$0]?.module }.filter { seen.insert($0).inserted }
    }

    /// Module names: short camelCase, because they prefix an endpoint name when two modules want the same one.
    public static let modulePattern = "^[a-z][A-Za-z0-9]{0,15}$"

    static func isValidModuleName(_ name: String) -> Bool {
        name.range(of: modulePattern, options: .regularExpression) != nil
    }

    private var registeringModule: String?
    private static let log = DebugLogger(subsystem: Bundle.main.bundleIdentifier ?? "DebugTrace", category: "DebugSurface")

    /// `endpoint` under `<module><Name>`, because another module holds its name; nil (and logged) when
    /// that name is also taken, or the endpoint has no module to prefix it with.
    private func movedAside(_ endpoint: DebugEndpoint, taken: DebugEndpoint) -> DebugEndpoint? {
        let owner = taken.module ?? "the app"
        guard let module = endpoint.module else {
            Self.log.error("endpoint '\(endpoint.name, privacy: .public)' replaces one registered by \(owner, privacy: .public): it has no module to tell it apart, so the later one wins")
            return endpoint
        }
        let prefixed = String((module + endpoint.name.prefix(1).uppercased() + endpoint.name.dropFirst()).prefix(48))
        if let other = endpoints[prefixed], other.module != module {
            Self.log.error("endpoint '\(endpoint.name, privacy: .public)' of \(module, privacy: .public) is not registered: \(owner, privacy: .public) holds the name and '\(prefixed, privacy: .public)' is taken too")
            return nil
        }
        Self.log.error("endpoint '\(endpoint.name, privacy: .public)' of \(module, privacy: .public) is registered as '\(prefixed, privacy: .public)': \(owner, privacy: .public) holds the name")
        return endpoint.copy(
            name: prefixed,
            description: endpoint.description + " (Registered as '\(prefixed)': another module holds '\(endpoint.name)'.)",
            module: module)
    }

    /// A file every trace carries under `attachments/`. A release-privacy trace leaves it out
    /// unless `releaseSafe`, and names it in `snapshot.json`'s `attachmentsWithheldInRelease`.
    public func registerAttachment(_ name: String, releaseSafe: Bool = false,
                                   provider: @escaping @MainActor @Sendable () async throws -> Data?) {
        attachments[name] = Attachment(name: name, releaseSafe: releaseSafe, provider: provider)
    }

    public func unregisterAttachment(_ name: String) {
        attachments[name] = nil
    }

    private func isValidName(_ name: String) -> Bool {
        nameRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    // MARK: Lookup

    /// Built-ins first, then app endpoints in registration order.
    public var catalog: [DebugEndpoint] {
        let all = order.compactMap { endpoints[$0] }
        return all.filter(\.isBuiltin) + all.filter { !$0.isBuiltin }
    }

    public func endpoint(named name: String) -> DebugEndpoint? { endpoints[name] }

    public var registeredAttachments: [Attachment] {
        attachments.values.sorted { $0.name < $1.name }
    }

    public func notFound(_ name: String) -> DebugError {
        let suggestions = DebugSuggest.ranked(name, in: order)
        return DebugError(
            .notFound, "no endpoint named '\(name)'",
            hint: suggestions.isEmpty
                ? "list endpoints with _help"
                : "did you mean \(suggestions.map { "'\($0)'" }.joined(separator: " or "))? list endpoints with _help",
            details: suggestions.isEmpty ? nil : .object(["suggestions": .array(suggestions.map(JSONValue.string))]))
    }

    // MARK: Calling

    /// Validates `arguments` against the endpoint's parameters and runs it.
    /// Never throws: every failure comes back as a `DebugError`, the shape
    /// every transport reports.
    public func call(_ name: String, arguments: [String: JSONValue] = [:]) async -> Result<DebugResult, DebugError> {
        guard let endpoint = endpoints[name] else { return .failure(notFound(name)) }
        if endpoint.kind == .command && !allowCommands {
            return .failure(DebugError(.forbidden, "'\(name)' is a command and this surface is read-only",
                                       hint: "queries still work; see _help"))
        }
        let validated: DebugArguments
        do {
            validated = try validate(arguments, for: endpoint)
        } catch {
            return .failure(error)
        }
        return await Self.run(endpoint, with: validated)
    }

    func validate(_ arguments: [String: JSONValue], for endpoint: DebugEndpoint) throws(DebugError) -> DebugArguments {
        let declared = Dictionary(uniqueKeysWithValues: endpoint.parameters.map { ($0.name, $0) })
        for key in arguments.keys.sorted() where declared[key] == nil {
            let accepted = endpoint.parameters.map(\.signature)
            let suggestion = DebugSuggest.closest(to: key, in: Array(declared.keys))
            var hint = accepted.isEmpty
                ? "'\(endpoint.name)' takes no arguments"
                : "accepted: \(accepted.joined(separator: "; "))"
            if let suggestion { hint = "did you mean '\(suggestion)'? " + hint }
            throw .invalidArgument("unknown argument '\(key)' for '\(endpoint.name)'", hint: hint)
        }
        var values: [String: JSONValue] = [:]
        var missing: [DebugParameter] = []
        for parameter in endpoint.parameters {
            if let raw = arguments[parameter.name], raw != .null {
                values[parameter.name] = try parameter.coerce(raw, endpoint: endpoint.name)
            } else if let defaultValue = parameter.defaultValue {
                values[parameter.name] = defaultValue
            } else if parameter.required {
                missing.append(parameter)
            }
        }
        if !missing.isEmpty {
            throw .invalidArgument(
                "missing required argument\(missing.count == 1 ? "" : "s") for '\(endpoint.name)': \(missing.map(\.name).joined(separator: ", "))",
                hint: "expected \(missing.map(\.signature).joined(separator: "; "))")
        }
        return DebugArguments(values, endpoint: endpoint.name)
    }

    /// Runs a handler with the endpoint's timeout. A handler that overruns
    /// is cancelled and its eventual result dropped; the caller has already
    /// been told `timeout`.
    private static func run(_ endpoint: DebugEndpoint, with arguments: DebugArguments) async -> Result<DebugResult, DebugError> {
        let once = OSAllocatedUnfairLock(initialState: false)
        let handler = endpoint.handler
        let name = endpoint.name
        let timeout = endpoint.timeout
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<DebugResult, DebugError>, Never>) in
            // The timer is cancelled as soon as the handler finishes, so a
            // fast call leaves nothing sleeping behind it.
            let timer = Task { try await Task.sleep(for: timeout) }
            let work = Task { @MainActor in
                let result: Result<DebugResult, DebugError>
                do {
                    result = .success(try await handler(arguments))
                } catch {
                    result = .failure(DebugError.wrapping(error))
                }
                timer.cancel()
                if once.withLock({ let first = !$0; $0 = true; return first }) {
                    continuation.resume(returning: result)
                }
            }
            Task {
                guard (try? await timer.value) != nil else { return }
                if once.withLock({ let first = !$0; $0 = true; return first }) {
                    work.cancel()
                    continuation.resume(returning: .failure(DebugError(
                        .timeout, "'\(name)' did not finish within \(timeout)",
                        hint: "the app may be busy or the handler is stuck; check _logs")))
                }
            }
        }
    }

    // MARK: Snapshot

    public struct Snapshot: Sendable {
        /// `{format, capturedAt, providers: {name: {version, ok, data | error | attachment, elapsedMs}}}`
        public let json: JSONValue
        /// Binary results of traced queries, keyed by their path in a trace.
        public let files: [String: Data]
    }

    /// Calls every traced query. What a trace captures and what `_snapshot`
    /// returns — the same code, so a model can check live what a trace would
    /// have recorded.
    public func snapshot(privacy: DebugPrivacyMode? = nil) async -> Snapshot {
        var providers: [String: JSONValue] = [:]
        var files: [String: Data] = [:]
        var withheld: [String] = []
        let privacy = privacy ?? DebugTrace.privacy
        for endpoint in catalog {
            guard let arguments = endpoint.traceArguments else { continue }
            // A release trace comes from a real user: only what an endpoint
            // declared free of personal data goes in.
            if privacy == .release && !endpoint.releaseSafe {
                withheld.append(endpoint.name)
                continue
            }
            let start = ContinuousClock.now
            let result = await call(endpoint.name, arguments: arguments)
            let elapsed = ContinuousClock.now - start
            var entry: [String: JSONValue] = [
                "version": .int(endpoint.version),
                "elapsedMs": .double(Self.milliseconds(elapsed)),
            ]
            if let module = endpoint.module { entry["module"] = .string(module) }
            switch result {
            case .success(let output):
                output.afterDelivery?()
                switch output.body {
                case .json(let value):
                    if value.serialized().count > Self.snapshotProviderLimit {
                        entry["ok"] = false
                        entry["error"] = DebugError(.tooLarge, "result exceeds \(Self.snapshotProviderLimit) bytes",
                                                    hint: "narrow its trace arguments or split it").json
                    } else {
                        entry["ok"] = true
                        entry["data"] = value
                    }
                case .binary(let binary):
                    let path = "attachments/\(binary.filename ?? "\(endpoint.name).bin")"
                    files[path] = binary.data
                    entry["ok"] = true
                    entry["attachment"] = .string(path)
                    entry["contentType"] = .string(binary.contentType)
                }
            case .failure(let error):
                entry["ok"] = false
                entry["error"] = error.json
            }
            providers[endpoint.name] = .object(entry)
        }
        var document: [String: JSONValue] = [
            "format": "debugsurface/1",
            "capturedAt": .string(DebugTime.iso(Date())),
            "privacy": .string(privacy.rawValue),
            "providers": .object(providers),
        ]
        if !withheld.isEmpty {
            // Named, so a reader knows the data exists and why it's absent.
            document["withheldInRelease"] = .array(withheld.map { .string($0) })
        }
        let json = JSONValue.object(document)
        return Snapshot(json: json, files: files)
    }

    static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return ((Double(seconds) * 1000 + Double(attoseconds) / 1e15) * 10).rounded() / 10
    }

    // MARK: Built-ins

    /// `"a, b"` → `["a", "b"]`; nil or blank → `[]`.
    static func categoryList(_ text: String?) -> [String] {
        (text ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func registerBuiltins() {
        registerTunableBuiltins()
        register(.query("_info", "App identity (bundle id, git SHA build, version), device, process health (memory footprint, thermal state, uptime) and trace configuration, including the privacy mode and the log buffer's fill. Start here.",
                        releaseSafe: true) { _ in
            DebugAppInfo.current()
        })

        register(.query(
            "_logs",
            "This app's log lines, newest last. source=app (default) is the app's own logging, every level including debug, for the whole run up to the buffer's cap: cheap, call it as often as needed. source=system is the OS unified log of this process (Apple frameworks, code not yet on the app's logger): development builds only, info level and up, captured in memory since DebugTrace.configure up to a cap (`system` in the reply says since when and what scrolled out), also cheap. If `system.capturing` is false (`compiledIn` false: not built by Xcode Debug or build-and-sign; else the OS's log layout didn't check out) each call scans the OS log daemon's archive instead (seconds, slows the device), so don't poll it then. Both are gone after a relaunch (see _features for what persists). Values the app logged as private show as <private>; secrets are redacted. Every reply counts its matches per category (`categories`): when one chatty category fills `limit`, pass it to excludeCategory rather than raising the limit. For the whole run in one file, capture a trace instead.",
            parameters: [
                .string("source", "app: the app's own log buffer; system: the OS unified log (development builds only)",
                        default: "app", choices: ["app", "system"]),
                .integer("sinceSeconds", "how far back to read", default: 300, range: 1...86_400),
                .string("level", "minimum level", default: "info", choices: DebugLogLevel.allCases.map(\.rawValue)),
                .string("category", "only these logger categories (exact match, comma-separated)"),
                .string("excludeCategory", "drop these logger categories (exact match, comma-separated), e.g. a per-frame latency line"),
                .string("contains", "only entries whose message or category contains this text (case-insensitive, matched against the redacted text)"),
                .integer("limit", "maximum entries returned; the newest are kept", default: 200, range: 1...5_000),
                .string("format", "lines: one compact string per entry; json: objects", default: "lines", choices: ["lines", "json"]),
                .integer("afterSequence", "source=app: only lines after this cursor (a reply's lastSequence); sinceSeconds is then ignored. Pass 0 for the whole buffer"),
                .integer("waitSeconds", "source=app with afterSequence: wait up to this long for a matching line before replying (long poll, for a live tail)", default: 0, range: 0...25),
            ],
            trace: .never
        ) { arguments in
            let configuration = DebugTrace.configuration
            let system = arguments.string("source") == "system"
            if system && configuration.privacy == .release {
                throw DebugError(.forbidden, "the unified log is not readable in release builds",
                                 hint: "use source=app; release builds only share the app's own, privacy-filtered log")
            }
            if system && !configuration.systemLogReadable {
                throw DebugError(.forbidden, "this app does not share the unified log",
                                 hint: "use source=app; this app turned off includesSystemLog because framework log lines can carry personal data")
            }
            let after = arguments.int("afterSequence")
            let wait = arguments.int("waitSeconds") ?? 0
            if let after, after < 0 {
                throw DebugError(.invalidArgument, "afterSequence must be 0 or more",
                                 hint: "pass 0 for the whole buffer, then each reply's lastSequence")
            }
            if system && after != nil {
                throw DebugError(.invalidArgument, "afterSequence reads the app's own buffer only",
                                 hint: "drop source=system, or use sinceSeconds with it")
            }
            if wait > 0 && after == nil {
                throw DebugError(.invalidArgument, "waitSeconds needs afterSequence",
                                 hint: "pass afterSequence=0 first, then each reply's lastSequence")
            }
            var query = DebugLogQuery(
                since: Date().addingTimeInterval(-Double(arguments.int("sinceSeconds") ?? 300)),
                subsystems: [],
                minimumLevel: DebugLogLevel(rawValue: arguments.string("level") ?? "info") ?? .info,
                category: arguments.string("category"),
                contains: arguments.string("contains"),
                limit: arguments.int("limit") ?? 200)
            query.afterSequence = after
            query.categories = Self.categoryList(arguments.string("category"))
            query.category = nil
            query.excludedCategories = Self.categoryList(arguments.string("excludeCategory"))
            let initialQuery = query
            var result = system
                ? try await Task.detached(priority: .utility) {
                    try DebugLogReader.read(initialQuery, redactor: configuration.redactor)
                }.value
                : DebugLogReader.buffered(query, redactor: configuration.redactor)
            // Long poll: the buffer has no change notification, and a 150 ms
            // look is cheap next to a log line's own cost.
            if !system, wait > 0, result.entries.isEmpty {
                let deadline = ContinuousClock.now + .seconds(wait)
                while result.entries.isEmpty, ContinuousClock.now < deadline, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(150))
                    query.afterSequence = result.lastSequence
                    result = DebugLogReader.buffered(query, redactor: configuration.redactor)
                }
            }
            let primary = configuration.subsystems.first
            let entries: JSONValue = arguments.string("format") == "json"
                ? try JSONValue(encoding: result.entries)
                : .array(result.entries.map { .string($0.line(primarySubsystem: primary)) })
            return DebugLogsReply(source: system ? "system" : "app", entries: entries,
                                  returned: result.entries.count, matched: result.matched,
                                  truncated: result.truncated, lastSequence: result.lastSequence,
                                  categories: result.categoryCounts,
                                  buffer: system ? nil : DebugLogBuffer.shared.stats,
                                  system: system ? DebugSystemLog.stats : nil)
        })

        register(.query("_memory", "Memory the app is using, with the headroom left before the system kills it: footprint (what jetsam counts), peak, resident and compressed bytes, `availableBytes` (os_proc_available_memory; absent on macOS), malloc totals, GPU memory the Metal device has allocated, and the largest kinds of mapped memory by dirty size (malloc, iosurface, swift metadata, stacks). Call it twice around an action to see what grew; all sizes are bytes. Costs a few milliseconds.",
                        parameters: [.integer("regions", "how many of the largest kinds of mapped memory to list", default: 12, range: 1...60)],
                        trace: .never, releaseSafe: true) { arguments in
            DebugMemoryReport.capture(topRegions: arguments.int("regions") ?? 12)
        })

        register(.query("_features", "Features in use right now, and this session's recent feature marks, newest last. The marks also persist across relaunches in a trace's breadcrumbs files.",
                        parameters: [.integer("limit", "recent marks returned", default: 50, range: 1...500)],
                        releaseSafe: true) { arguments in
            let crumbs = DebugTrace.breadcrumbs
            return DebugFeaturesReply(session: crumbs.sessionId,
                                      sessionStartedAt: DebugTime.iso(crumbs.sessionStartedAt),
                                      active: crumbs.active,
                                      recent: crumbs.recent(limit: arguments.int("limit") ?? 50))
        })

        register(.raw("_snapshot", kind: .query,
                      "Every traced query's current result in one document — exactly what a debug trace would capture as snapshot.json.",
                      trace: .never) { [weak self] _ in
            guard let self else { throw DebugError.unavailable("surface is gone") }
            return DebugResult(body: .json(await self.snapshot().json))
        })

        register(.command(
            "_trace",
            "Build a debug trace archive (logs, breadcrumbs, snapshot, info; signed when the build carries a key) and optionally upload it to the app store server. Returns its manifest and, over HTTP, a download path.",
            parameters: [
                .string("note", "what was being investigated; stored as note.txt"),
                .boolean("upload", "also upload it to the store", default: false),
                .integer("logMinutes", "minutes of unified-log history to include (system-log.txt); the app's own log is always the whole run", default: 30, range: 1...1_440),
            ],
            timeout: .seconds(120)
        ) { [weak self] arguments in
            guard let self else { throw DebugError.unavailable("surface is gone") }
            let archive = try await DebugTrace.capture(
                note: arguments.string("note"), surface: self,
                logWindowSeconds: (arguments.int("logMinutes") ?? 30) * 60)
            var upload: DebugTraceUploadResult?
            if arguments.bool("upload") == true {
                upload = try await DebugTrace.upload(archive)
            }
            return DebugTraceReply(traceId: archive.id, filename: archive.filename, bytes: archive.bytes,
                                   signed: archive.signed, download: "/_traces/\(archive.id).zip",
                                   files: archive.manifest.files, upload: upload)
        })

        register(.query(
            "_diagnostics",
            "OS crash, hang and resource-exception diagnostics kept on this device (last 7 days), whether an automatic upload is in flight, and recent report history.",
            trace: .never
        ) { _ in
            Self.diagnosticsReply()
        })

        register(.command(
            "_uploadDiagnostics",
            "Upload any pending or previously failed OS diagnostics to the Store now.",
            timeout: .seconds(90)
        ) { _ in
            guard DebugTrace.canUpload else {
                throw DebugError.unavailable("this build has no upload URL",
                                             hint: "dev builds from build-and-sign embed one; share a report from Settings instead")
            }
            await DebugTrace.retryPendingDiagnostics()
            return Self.diagnosticsReply()
        })
    }

    private static func diagnosticsReply() -> DebugDiagnosticsReply {
        let store = DebugCrashReports.shared
        let statuses = store.statuses()
        let archived = store.archived()
        let reports = archived.map { report -> DebugDiagnosticsReply.Report in
            let rec = statuses[report.id]
            return DebugDiagnosticsReply.Report(
                id: report.id,
                receivedAt: DebugTime.iso(report.receivedAt),
                kinds: report.kinds,
                hasBreadcrumbs: report.breadcrumbsData != nil,
                state: (rec?.state ?? .pending).rawValue,
                traceId: rec?.traceId,
                referenceId: rec?.referenceId,
                attempts: rec?.attempts ?? 0,
                error: rec?.error,
                reason: rec?.reason,
                nextRetryAt: rec?.nextRetryAt.map(DebugTime.iso),
                promptedAt: rec?.promptedAt.map(DebugTime.iso))
        }
        let history = store.reportHistory().map { entry in
            DebugDiagnosticsReply.HistoryEntry(
                id: entry.id,
                referenceId: entry.referenceId,
                createdAt: DebugTime.iso(entry.createdAt),
                kind: entry.kind,
                status: entry.status,
                crashIds: entry.crashIds,
                encrypted: entry.encrypted,
                filename: entry.filename,
                error: entry.error)
        }
        return DebugDiagnosticsReply(
            uploading: DebugTrace.isUploadingDiagnostics,
            canUpload: DebugTrace.canUpload,
            pendingCount: store.reports(pendingOnly: true).count,
            reports: reports,
            history: history)
    }
}

struct DebugLogsReply: Encodable {
    let source: String
    let entries: JSONValue
    let returned: Int
    let matched: Int
    let truncated: Bool
    /// For source=app: the cursor to pass back as afterSequence.
    let lastSequence: Int?
    /// Matches per category before `limit`, to see what to exclude.
    let categories: [String: Int]
    /// For source=app: fill and evictions, so a reader can tell "nothing
    /// happened" from "it scrolled out".
    let buffer: DebugLogBuffer.Stats?
    /// For source=system: whether it came from the in-memory capture, since
    /// when, and its fill and evictions.
    let system: DebugSystemLog.Stats?
}

struct DebugFeaturesReply: Encodable {
    let session: String
    let sessionStartedAt: String
    let active: [DebugActiveFeature]
    let recent: [DebugBreadcrumb]
}

struct DebugTraceReply: Encodable {
    let traceId: String
    let filename: String
    let bytes: Int
    let signed: Bool
    let download: String
    let files: [DebugTraceFile]
    let upload: DebugTraceUploadResult?
}

struct DebugDiagnosticsReply: Encodable {
    struct Report: Encodable {
        let id: String
        let receivedAt: String
        let kinds: [String]
        let hasBreadcrumbs: Bool
        let state: String
        let traceId: String?
        let referenceId: String?
        let attempts: Int
        let error: String?
        let reason: String?
        let nextRetryAt: String?
        let promptedAt: String?
    }

    struct HistoryEntry: Encodable {
        let id: String
        let referenceId: String
        let createdAt: String
        let kind: String
        let status: String
        let crashIds: [String]
        let encrypted: Bool?
        let filename: String?
        let error: String?
    }

    let uploading: Bool
    let canUpload: Bool
    let pendingCount: Int
    let reports: [Report]
    let history: [HistoryEntry]
}
