import DebugLog
import Foundation
import os

public struct DebugTraceConfiguration: Sendable {
    /// The app's own log subsystems, the first being the primary one. Lines
    /// from `DebugLogger` are captured whatever their subsystem; this list
    /// only decides which subsystem is shown without a prefix, and which the
    /// unified-log reader treats as the app's.
    public var subsystems: [String]
    /// See `DebugPrivacyMode`. Detected from how the app was installed
    /// unless set.
    public var privacy: DebugPrivacyMode
    /// Whether `.debug` lines are kept in the buffer. Nil: on in development,
    /// off in release.
    public var capturesDebug: Bool?
    /// Whether the unified log (every subsystem in the process: Apple
    /// frameworks, packages still on `os.Logger`) may leave the app, in a
    /// trace or through `_logs source=system`. Nil: in development only.
    /// When readable, `configure` starts capturing it in memory
    /// (`DebugSystemLog`). Framework lines can carry user data the app never
    /// chose to log, so an app whose frameworks may log people (a
    /// messenger's call SDK) sets this false.
    public var includesSystemLog: Bool?
    /// How much unified-log history a trace includes (`system-log.txt`). The
    /// app's own log (`logs.txt`) is always the whole in-memory buffer.
    public var logWindowSeconds: Int
    public var maxLogEntries: Int
    public var redactor: DebugRedactor
    /// Whether to collect the OS's crash, hang and resource-exception
    /// diagnostics about earlier runs (MetricKit) and, in a build with an
    /// upload destination, send them to the store on the next launch.
    public var collectsDiagnostics: Bool

    public init(
        subsystems: [String]? = nil,
        privacy: DebugPrivacyMode = .detected,
        capturesDebug: Bool? = nil,
        includesSystemLog: Bool? = nil,
        logWindowSeconds: Int = 30 * 60,
        maxLogEntries: Int = 20_000,
        redactor: DebugRedactor = .standard,
        collectsDiagnostics: Bool = true
    ) {
        self.subsystems = subsystems ?? [Bundle.main.bundleIdentifier].compactMap { $0 }
        self.privacy = privacy
        self.capturesDebug = capturesDebug
        self.includesSystemLog = includesSystemLog
        self.logWindowSeconds = logWindowSeconds
        self.maxLogEntries = maxLogEntries
        self.redactor = redactor
        self.collectsDiagnostics = collectsDiagnostics
    }

    var resolvedIncludesSystemLog: Bool { includesSystemLog ?? (privacy == .development) }

    /// Whether `_logs source=system` answers: never in release, and not when
    /// the app has opted out of sharing the unified log at all.
    var systemLogReadable: Bool { privacy == .development && resolvedIncludesSystemLog }
}

/// Entry points: configure once at launch, mark features as they are used,
/// capture a trace when something goes wrong.
///
/// ```swift
/// DebugTrace.configure(.init(subsystems: ["pro.longwave.ios", "pro.longwave"]))
/// DebugTrace.begin("pcvr.stream", "90 Hz, foveated")
/// ...
/// let archive = try await DebugTrace.capture(note: "audio dropped after 2 min")
/// ```
public enum DebugTrace {
    private static let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var configuration = DebugTraceConfiguration()
        var credential: DebugTraceCredential? = DebugTraceCredential.load()
    }

    public static var configuration: DebugTraceConfiguration {
        DebugLogMirror.install()
        let configuration = configurationSnapshot
        if !systemLogFollowed.withLock({ let done = $0; $0 = true; return done }) {
            DebugSystemLog.follow(configuration)
        }
        return configuration
    }

    /// Whether the system-log capture has been matched to a configuration yet:
    /// the first read of `configuration` does it, so an app that never calls
    /// `configure` still gets it, and `configure` does it again.
    private static let systemLogFollowed = OSAllocatedUnfairLock(initialState: false)

    /// `configuration` without installing the log mirror, for the mirror itself.
    static var configurationSnapshot: DebugTraceConfiguration {
        state.withLock { $0.configuration }
    }

    public static func configure(_ configuration: DebugTraceConfiguration) {
        state.withLock { $0.configuration = configuration }
        DebugLogHub.shared.privacyMode = configuration.privacy
        DebugLogBuffer.shared.mode = configuration.privacy
        DebugLogBuffer.shared.capturesDebug = configuration.capturesDebug ?? (configuration.privacy == .development)
        DebugLogMirror.install()
        systemLogFollowed.withLock { $0 = true }
        DebugSystemLog.follow(configuration)
        if configuration.collectsDiagnostics {
            DebugCrashReports.shared.start {
                Task { @MainActor in await DebugTrace.uploadPendingDiagnostics() }
            }
            // Reports stored by an earlier launch whose upload did not finish.
            if !DebugCrashReports.shared.reports(pendingOnly: true).isEmpty {
                Task { @MainActor in await DebugTrace.uploadPendingDiagnostics() }
            }
        }
    }

    public static var privacy: DebugPrivacyMode { configuration.privacy }

    /// Changes the privacy mode while the app runs, for an app that offers it
    /// as a setting. It applies to lines logged from now on: lines already in
    /// the buffer stay as they were stored, so switching to `.release` does
    /// not withdraw private values kept earlier, and switching to
    /// `.development` cannot bring back ones that were never kept. Traces,
    /// snapshots and the debug server read the mode per request.
    public static func setPrivacy(_ privacy: DebugPrivacyMode) {
        let capturesDebug = state.withLock { state -> Bool? in
            state.configuration.privacy = privacy
            return state.configuration.capturesDebug
        }
        DebugLogHub.shared.privacyMode = privacy
        DebugLogBuffer.shared.mode = privacy
        DebugLogBuffer.shared.capturesDebug = capturesDebug ?? (privacy == .development)
    }

    /// The bundle's embedded credential, if build-and-sign put one there.
    public static var credential: DebugTraceCredential? {
        state.withLock { $0.credential }
    }

    /// Replaces the credential — for tests, or a host that ships its own.
    public static func setCredential(_ credential: DebugTraceCredential?) {
        state.withLock { $0.credential = credential }
    }

    /// Whether `upload` has somewhere to send to.
    public static var canUpload: Bool { credential?.uploadURL != nil }

    // MARK: Breadcrumbs

    public static let breadcrumbs: DebugBreadcrumbs = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return DebugBreadcrumbs(directory: DebugBreadcrumbs.defaultDirectory,
                                sessionDetail: "\(version) (\(build)) pid \(ProcessInfo.processInfo.processIdentifier)")
    }()

    /// Records a feature-level event. Callable from any thread.
    ///
    /// Breadcrumbs are written to disk and survive relaunches, so the detail
    /// is stored as exports show it: values not marked `.public` are
    /// withheld before the write, in both privacy modes. Event names are code
    /// identifiers (`world.streaming`), never user data.
    public static func mark(_ event: String, _ detail: DebugLogMessage? = nil) {
        breadcrumbs.mark(event, detail.map(storedDetail))
    }

    public static func begin(_ feature: String, _ detail: DebugLogMessage? = nil) {
        breadcrumbs.begin(feature, detail.map(storedDetail))
    }

    public static func end(_ feature: String, _ detail: DebugLogMessage? = nil) {
        breadcrumbs.end(feature, detail.map(storedDetail))
    }

    private static func storedDetail(_ detail: DebugLogMessage) -> String {
        configuration.redactor.redact(detail.redacted)
    }

    // MARK: Capture

    /// The last few archives, newest last; the server serves them for
    /// download by id.
    @MainActor public private(set) static var recentArchives: [DebugTraceArchive] = []

    /// Captures, seals and keeps a trace in one step.
    @MainActor
    public static func capture(
        note: String? = nil,
        surface: DebugSurface = .shared,
        logWindowSeconds: Int? = nil,
        options: DebugTraceCaptureOptions = .standard,
        diagnostics: [DebugCrashReport]? = nil
    ) async throws -> DebugTraceArchive {
        var options = options
        if let logWindowSeconds { options.logWindowSeconds = logWindowSeconds }
        return try seal(await stage(note: note, surface: surface, options: options, diagnostics: diagnostics))
    }

    /// Gathers a trace's files without sealing it, so the person sending it
    /// can read each file and remove some first (`DebugTraceStage.remove`).
    /// `seal` then writes the manifest over what is left.
    @MainActor
    public static func stage(
        note: String? = nil,
        surface: DebugSurface = .shared,
        options: DebugTraceCaptureOptions = .standard,
        diagnostics: [DebugCrashReport]? = nil
    ) async throws -> DebugTraceStage {
        try await DebugTraceBuilder.stage(
            note: note, surface: surface, configuration: configuration, options: options,
            diagnostics: diagnostics ?? DebugCrashReports.shared.recent())
    }

    /// Writes the manifest over the staged files, signs it with the build's
    /// credential if there is one, zips it and keeps it in `recentArchives`.
    @MainActor
    public static func seal(_ stage: DebugTraceStage) throws -> DebugTraceArchive {
        let archive = try DebugTraceBuilder.seal(stage, credential: credential)
        recentArchives.append(archive)
        if recentArchives.count > DebugTraceBuilder.keptArchives {
            recentArchives.removeFirst(recentArchives.count - DebugTraceBuilder.keptArchives)
        }
        mark("_trace.captured", "\(archive.id, privacy: .public)")
        return archive
    }

    @MainActor
    public static func archive(id: String) -> DebugTraceArchive? {
        recentArchives.last { $0.id == id }
    }

    // MARK: Upload

    /// POSTs the archive to the store. The signature travels inside the zip
    /// (`manifest.sig`), so the same file verifies whether it arrives here
    /// or is dropped into the store's web UI after an AirDrop.
    public static func upload(_ archive: DebugTraceArchive, to destination: URL? = nil) async throws -> DebugTraceUploadResult {
        guard let url = destination ?? credential?.uploadURL else {
            throw DebugError.unavailable("this build has no upload URL",
                                         hint: "builds from build-and-sign embed one; share the file instead")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        request.setValue(archive.id, forHTTPHeaderField: "X-DebugTrace-Id")
        if let keyId = archive.manifest.signature?.keyId {
            request.setValue(keyId, forHTTPHeaderField: "X-DebugTrace-Key-Id")
        }
        request.timeoutInterval = 60
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.upload(for: request, fromFile: archive.url)
        } catch {
            // The case that used to leave no trace anywhere: the request never
            // got an answer, so the store has nothing to log either.
            mark("_trace.uploadFailed", "\(archive.id, privacy: .public): \(String(describing: error), privacy: .public)")
            log.error("trace \(archive.id, privacy: .public) upload failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONValue.parse(data)) ?? (data.isEmpty ? nil : .string(String(decoding: data.prefix(2_000), as: UTF8.self)))
        let result = DebugTraceUploadResult(statusCode: status, accepted: (200..<300).contains(status), response: body)
        mark("_trace.uploaded", "\(archive.id, privacy: .public) → \(status)")
        if result.accepted {
            log.info("trace \(archive.id, privacy: .public) uploaded")
        } else {
            log.error("trace \(archive.id, privacy: .public) refused: HTTP \(status, privacy: .public) \(result.reason ?? "", privacy: .public)")
        }
        return result
    }

    /// Upload outcomes, in the app's own log so they reach its console and
    /// the next trace whether or not anyone was looking at the sheet.
    private static let log = DebugLogger(subsystem: Bundle.main.bundleIdentifier ?? "DebugTrace",
                                         category: "DebugTrace")
}

extension DebugTrace {
    private static let diagnosticsUploading = OSAllocatedUnfairLock(initialState: false)
    @MainActor private static var diagnosticsRetryTask: Task<Void, Never>?
    private static let retryBackoffSeconds: [TimeInterval] = [15, 60, 300]

    public static var isUploadingDiagnostics: Bool {
        diagnosticsUploading.withLock { $0 }
    }

    @MainActor
    public static func retryPendingDiagnostics() async {
        diagnosticsRetryTask?.cancel()
        diagnosticsRetryTask = nil
        await uploadPendingDiagnostics()
    }

    static func incomingURL(from uploadURL: URL) -> URL? {
        guard var components = URLComponents(url: uploadURL, resolvingAgainstBaseURL: false) else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/incoming"
        return components.url
    }

    static func makeIncomingRequest(
        announcement: DebugTraceIncomingAnnouncement,
        credential: DebugTraceCredential,
        uploadURL: URL
    ) throws -> URLRequest {
        guard let url = incomingURL(from: uploadURL) else {
            throw DebugError.invalidArgument("could not derive incoming URL from \(uploadURL.absoluteString)")
        }
        let body = try JSONValue(encoding: announcement).serialized()
        let signature = try credential.sign(body)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(credential.keyId, forHTTPHeaderField: "X-DebugTrace-Key-Id")
        request.setValue(signature.base64EncodedString(), forHTTPHeaderField: "X-DebugTrace-Signature")
        request.timeoutInterval = 10
        request.httpBody = body
        return request
    }

    private static func announceIncoming(
        announcementId: String,
        state: String,
        pending: [DebugCrashReport],
        kinds: [String],
        traceId: String?,
        error: String?,
        attempt: Int
    ) async {
        guard let credential, let uploadURL = credential.uploadURL else { return }
        let info = DebugAppInfo.current(privacy: configurationSnapshot.privacy)
        let announcement = DebugTraceIncomingAnnouncement(
            format: "debugtrace-incoming/1",
            announcementId: announcementId,
            createdAt: DebugTime.iso(Date()),
            state: state,
            keyId: credential.keyId,
            app: .init(bundleId: info.app.bundleId, name: info.app.name, version: info.app.version,
                       build: info.app.build, platform: info.app.platform),
            device: .init(model: info.device.model, os: info.device.os),
            diagnosticIds: pending.map(\.id),
            kinds: kinds,
            traceId: traceId,
            error: error,
            attempt: attempt)
        do {
            let request = try makeIncomingRequest(announcement: announcement, credential: credential, uploadURL: uploadURL)
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<300).contains(status) {
                log.debug("incoming announcement \(state, privacy: .public) returned HTTP \(status, privacy: .public)")
            }
        } catch {
            log.debug("incoming announcement \(state, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Sends the OS diagnostics not yet uploaded as one trace, which also
    /// carries the breadcrumbs of the run that ended. Does nothing without an
    /// upload destination. A refusal by the store is final (the same trace
    /// would be refused again); a transient failure notifies the store and
    /// retries with backoff in this session and at the next launch.
    @MainActor
    public static func uploadPendingDiagnostics() async {
        guard canUpload,
              diagnosticsUploading.withLock({ busy in defer { busy = true }; return !busy }) else { return }
        diagnosticsRetryTask?.cancel()
        diagnosticsRetryTask = nil
        let pending = DebugCrashReports.shared.reports(pendingOnly: true)
        guard !pending.isEmpty else {
            diagnosticsUploading.withLock { $0 = false }
            return
        }
        let ids = pending.map(\.id)
        let kindsArray = Array(Set(pending.flatMap(\.kinds))).sorted()
        let kinds = kindsArray.joined(separator: ", ")
        let attempt = (ids.compactMap { DebugCrashReports.shared.status(for: $0)?.attempts }.max() ?? 0) + 1
        let announcementId = UUID().uuidString.lowercased()

        DebugCrashReports.shared.markUploading(ids)
        log.info("uploading \(pending.count, privacy: .public) pending OS diagnostic(s) (\(kinds, privacy: .public)), attempt \(attempt, privacy: .public)")
        await announceIncoming(
            announcementId: announcementId, state: "uploading", pending: pending,
            kinds: kindsArray, traceId: nil, error: nil, attempt: attempt)

        var capturedArchive: DebugTraceArchive?
        var finished = false
        defer {
            if !finished { DebugCrashReports.shared.clearUploading(ids) }
            diagnosticsUploading.withLock { $0 = false }
        }
        do {
            // The log window is short: this launch's own log says nothing about
            // the run that ended. The lead-up is in the breadcrumbs.
            let archive = try await capture(
                note: "Automatic report: \(pending.count) OS diagnostic(s) from an earlier run (\(kinds))",
                logWindowSeconds: 60, diagnostics: pending)
            capturedArchive = archive
            let result = try await upload(archive)
            if result.accepted {
                finished = true
                DebugCrashReports.shared.markDone(ids, state: "uploaded", traceId: archive.id)
                DebugCrashReports.shared.recordReport(.init(
                    id: archive.id, createdAt: Date(), kind: "automatic", status: "uploaded",
                    crashIds: ids, encrypted: false, filename: archive.filename, error: nil))
            } else if (400..<500).contains(result.statusCode) {
                finished = true
                let reason = result.reason ?? "HTTP \(result.statusCode)"
                DebugCrashReports.shared.markDone(ids, state: "rejected", traceId: archive.id, reason: reason)
                DebugCrashReports.shared.recordReport(.init(
                    id: archive.id, createdAt: Date(), kind: "automatic", status: "rejected",
                    crashIds: ids, encrypted: false, filename: archive.filename, error: reason))
                await announceIncoming(
                    announcementId: announcementId, state: "failed", pending: pending,
                    kinds: kindsArray, traceId: archive.id,
                    error: "refused (HTTP \(result.statusCode)): \(reason)", attempt: attempt)
            } else {
                let message = "HTTP \(result.statusCode)" + (result.reason.map { ": \($0)" } ?? "")
                finished = true
                handleTransientDiagnosticFailure(
                    ids: ids, pending: pending, kinds: kindsArray, attempt: attempt,
                    announcementId: announcementId, archive: archive, message: message)
                await announceIncoming(
                    announcementId: announcementId, state: "failed", pending: pending,
                    kinds: kindsArray, traceId: archive.id, error: message, attempt: attempt)
            }
        } catch {
            let message = error.localizedDescription
            finished = true
            handleTransientDiagnosticFailure(
                ids: ids, pending: pending, kinds: kindsArray, attempt: attempt,
                announcementId: announcementId, archive: capturedArchive, message: message)
            await announceIncoming(
                announcementId: announcementId, state: "failed", pending: pending,
                kinds: kindsArray, traceId: capturedArchive?.id, error: message, attempt: attempt)
        }
    }

    @MainActor
    private static func handleTransientDiagnosticFailure(
        ids: [String],
        pending: [DebugCrashReport],
        kinds: [String],
        attempt: Int,
        announcementId: String,
        archive: DebugTraceArchive?,
        message: String
    ) {
        let backoffIndex = attempt - 1
        let delay: TimeInterval? = retryBackoffSeconds.indices.contains(backoffIndex) ? retryBackoffSeconds[backoffIndex] : nil
        let nextRetryAt = delay.map { Date().addingTimeInterval($0) }
        DebugCrashReports.shared.markFailed(ids, error: message, nextRetryAt: nextRetryAt)
        DebugCrashReports.shared.recordReport(.init(
            id: archive?.id ?? announcementId, createdAt: Date(), kind: "automatic", status: "failed",
            crashIds: ids, encrypted: false, filename: archive?.filename, error: message))
        mark("_diagnostics.uploadFailed", "\(message, privacy: .public)")
        log.error("automatic diagnostic upload failed (attempt \(attempt, privacy: .public)): \(message, privacy: .public)")
        if let delay {
            diagnosticsRetryTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await DebugTrace.uploadPendingDiagnostics()
            }
        }
    }
}

public struct DebugTraceIncomingAnnouncement: Codable, Sendable {
    public let format: String
    public let announcementId: String
    public let createdAt: String
    public let state: String
    public let keyId: String
    public let app: DebugTraceManifest.App
    public let device: DebugTraceManifest.Device
    public let diagnosticIds: [String]
    public let kinds: [String]
    public let traceId: String?
    public let error: String?
    public let attempt: Int
}

public struct DebugTraceUploadResult: Codable, Sendable {
    public let statusCode: Int
    public let accepted: Bool
    public let response: JSONValue?

    /// Why the server refused it. The store answers `{"error": "why"}`;
    /// DebugTrace's own server `{"error": {"message": "why"}}`.
    public var reason: String? {
        let error = response?["error"]
        return error?.stringValue ?? error?["message"]?.stringValue
    }
}
