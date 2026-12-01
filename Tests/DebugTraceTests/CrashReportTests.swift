import CryptoKit
import Foundation
import Testing
@testable import DebugTrace

@MainActor
@Suite(.serialized) struct CrashReportTests {
    static func store() -> DebugCrashReports {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrashReportTests-\(UUID().uuidString)", isDirectory: true)
        return DebugCrashReports(directory: directory)
    }

    static let report: JSONValue = [
        "crashDiagnostics": [["callStackTree": ["callStacks": []], "exceptionType": 1]],
        "metaData": ["appBuildVersion": "abc1234", "token": "Bearer hunter2hunter2hunter2"],
    ]

    @Test func recordsOncePerReportAndTracksUploads() throws {
        let store = Self.store()
        store.record(kinds: ["crash"], report: Self.report, source: "test")
        store.record(kinds: ["crash"], report: Self.report, source: "test")
        let pending = store.reports(pendingOnly: true)
        #expect(pending.count == 1)
        #expect(pending[0].kinds == ["crash"])

        store.markDone(pending.map(\.id), state: "uploaded", traceId: "11111111-2222-3333-4444-555555555555")
        #expect(store.reports(pendingOnly: true).isEmpty)
        #expect(store.reports().count == 1)
        #expect(store.status(for: pending[0].id)?.state == .uploaded)
        #expect(store.status(for: pending[0].id)?.referenceId == "11111111")

        store.record(kinds: ["hang"], report: ["hangDiagnostics": [[:]]], source: "test")
        #expect(store.reports(pendingOnly: true).map(\.kinds) == [["hang"]])
    }

    @Test func decodesLegacyUploadsAndTracksPromptFailureAndDelete() throws {
        let store = Self.store()
        let dir = try #require(store.directory)
        store.record(kinds: ["crash"], report: Self.report, source: "test",
                     breadcrumbs: Data("{\"event\":\"before\",\"token\":\"Bearer secret\"}\n".utf8))
        let id = try #require(store.reports().first?.id)

        // Legacy string-valued uploads.json remains readable.
        try Data(#"{"legacy123": "uploaded", "stuck456": {"state": "uploading", "attempts": 1}}"#.utf8)
            .write(to: dir.appendingPathComponent("uploads.json"))
        #expect(store.status(for: "legacy123")?.state == .uploaded)
        #expect(store.status(for: "stuck456")?.state == .pending, "stale uploading states normalize to pending on load")

        // Prompting marks promptedAt without hiding the crash from pending auto-uploads.
        #expect(store.unpromptedCrashes().map(\.id) == [id])
        store.markPrompted([id])
        #expect(store.unpromptedCrashes().isEmpty)
        #expect(store.reports(pendingOnly: true).map(\.id) == [id])
        #expect(store.archived().map(\.id) == [id])

        // Failure increments attempts and keeps the crash eligible for retry.
        let retryAt = Date().addingTimeInterval(15)
        store.markFailed([id], error: "offline", nextRetryAt: retryAt)
        let failedStatus = try #require(store.status(for: id))
        #expect(failedStatus.state == .failed)
        #expect(failedStatus.attempts == 1)
        #expect(failedStatus.error == "offline")
        #expect(store.reports(pendingOnly: true).map(\.id) == [id])

        // Uploading overlays live state, then shared marks done.
        store.markUploading([id])
        #expect(store.status(for: id)?.state == .uploading)
        store.markShared([id], traceId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        #expect(store.status(for: id)?.state == .shared)
        #expect(store.reports(pendingOnly: true).isEmpty)

        // Report history keeps newest first.
        store.recordReport(DebugTraceReportRecord(
            id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", kind: "report", status: "prepared",
            crashIds: [id], encrypted: true, filename: "App.trace.zip"))
        let history = store.reportHistory()
        #expect(history.count == 1)
        #expect(history[0].referenceId == "aaaaaaaa")

        // Deleting removes JSON, companion breadcrumbs, and status entry.
        store.delete(id)
        #expect(store.reports().isEmpty)
        #expect(store.status(for: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(id).breadcrumbs.jsonl").path))
    }

    @Test func keepsOnlyTheNewestReports() {
        let store = Self.store()
        for index in 0..<(DebugCrashReports.keptReports + 5) {
            store.record(kinds: ["crash"], report: ["n": .int(index)], source: "test")
        }
        #expect(store.reports().count == DebugCrashReports.keptReports)
    }

    @Test func traceCarriesRedactedReportsAndCompanionBreadcrumbs() async throws {
        let store = Self.store()
        store.record(kinds: ["crash"], report: Self.report, source: "test",
                     breadcrumbs: Data("{\"event\":\"crash.leadup\",\"detail\":\"Bearer hunter2hunter2hunter2\"}\n".utf8))
        let reports = store.reports()
        DebugTrace.setCredential(nil)
        let archive = try await DebugTrace.capture(
            surface: DebugSurface(includeBuiltins: false), logWindowSeconds: 60, diagnostics: reports)

        let path = "crashes/\(reports[0].id).json"
        let crumbsPath = "crashes/\(reports[0].id).breadcrumbs.jsonl"
        #expect(archive.manifest.files.contains { $0.path == path })
        #expect(archive.manifest.files.contains { $0.path == crumbsPath })
        let text = try #require(archive.textFiles[path])
        #expect(text.contains("abc1234"))
        #expect(text.contains("\"kinds\""))
        #expect(!text.contains("hunter2"))
        let crumbsText = try #require(archive.textFiles[crumbsPath])
        #expect(crumbsText.contains("crash.leadup"))
        #expect(!crumbsText.contains("hunter2"))
    }

    @Test func incomingURLAndSignedAnnouncementVerify() throws {
        let url = try #require(DebugTrace.incomingURL(from: URL(string: "https://store.example/api/traces/?a=1")!))
        #expect(url.absoluteString == "https://store.example/api/traces/incoming?a=1")

        let key = Curve25519.Signing.PrivateKey()
        let credential = try DebugTraceCredential(
            keyId: "key-1",
            signingKey: key.rawRepresentation,
            uploadURL: URL(string: "https://store.example/api/traces")!)
        let info = DebugAppInfo.current()
        let announcement = DebugTraceIncomingAnnouncement(
            format: "debugtrace-incoming/1",
            announcementId: "11111111-2222-3333-4444-555555555555",
            createdAt: DebugTime.iso(Date()),
            state: "uploading",
            keyId: credential.keyId,
            app: .init(bundleId: info.app.bundleId, name: info.app.name, version: info.app.version,
                       build: info.app.build, platform: info.app.platform),
            device: .init(model: info.device.model, os: info.device.os),
            diagnosticIds: ["abcd1234"],
            kinds: ["crash"],
            traceId: nil,
            error: nil,
            attempt: 1)
        let request = try DebugTrace.makeIncomingRequest(
            announcement: announcement, credential: credential, uploadURL: try #require(credential.uploadURL))
        #expect(request.url?.absoluteString == "https://store.example/api/traces/incoming")
        #expect(request.value(forHTTPHeaderField: "X-DebugTrace-Key-Id") == "key-1")
        let sigData = try #require(request.value(forHTTPHeaderField: "X-DebugTrace-Signature").flatMap { Data(base64Encoded: $0) })
        let body = try #require(request.httpBody)
        #expect(key.publicKey.isValidSignature(sigData, for: body))
    }

    @Test func diagnosticsBuiltinReportsStatus() async throws {
        let surface = DebugSurface()
        let reply = try await surface.call("_diagnostics").get().json
        #expect(reply?["uploading"] != nil)
        #expect(reply?["canUpload"] != nil)
        #expect(reply?["reports"]?.arrayValue != nil)
        #expect(reply?["history"]?.arrayValue != nil)
    }
}
