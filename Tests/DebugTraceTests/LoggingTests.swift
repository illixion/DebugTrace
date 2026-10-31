import Foundation
import OSLog
import Testing
@testable import DebugTrace


@Suite struct LoggingReaderTests {
    @Test func readerRedactsAndCannotBeUsedToProbeHiddenValues() {
        let buffer = DebugLogBuffer(mode: .development)
        let log = DebugLogger(subsystem: "pro.rave.tests.reader", category: "Net", buffer: buffer)
        log.info("user \("carol-secret-name")")
        log.info("header \("Authorization: Bearer abcdefghijklmnopqrstuvwxyz0123", privacy: .public)")
        let since = Date().addingTimeInterval(-60)
        let probe = DebugLogReader.buffered(DebugLogQuery(since: since, subsystems: [], contains: "carol"),
                                            buffer: buffer, redactor: .standard)
        #expect(probe.matched == 0)
        let all = DebugLogReader.buffered(DebugLogQuery(since: since, subsystems: []), buffer: buffer, redactor: .standard)
        #expect(all.entries.count == 2)
        #expect(!all.entries.map(\.message).joined().contains("abcdefghijklmnop"))
        #expect(all.entries[0].message == "user <private>")
    }

    @Test func privateValuesNeverReachTheUnifiedLog() throws {
        let subsystem = "pro.rave.tests.forward.\(UUID().uuidString.prefix(8))"
        let log = DebugLogger(subsystem: subsystem, category: "Fwd", buffer: DebugLogBuffer(mode: .development))
        let start = Date().addingTimeInterval(-1)
        log.notice("visible \(7, privacy: .public) hidden \("dave-private")")
        let result = try DebugLogReader.read(DebugLogQuery(since: start, subsystems: [subsystem], minimumLevel: .notice),
                                             redactor: .standard)
        let messages = result.entries.map(\.message)
        #expect(messages == ["visible 7 hidden <private>"])
    }
}

@Suite struct ReleaseTraceTests {
    @MainActor @Test func releaseSnapshotCarriesOnlyReleaseSafeEndpoints() async throws {
        let surface = DebugSurface(includeBuiltins: false)
        surface.register([
            .query("health", "no personal data", releaseSafe: true) { _ in ["ok": true] as JSONValue },
            .query("library", "file names") { _ in ["files": ["holiday.jpg"]] as JSONValue },
        ])
        let release = await surface.snapshot(privacy: .release)
        #expect(release.json["providers"]?["health"] != nil)
        #expect(release.json["providers"]?["library"] == nil)
        #expect(release.json["withheldInRelease"] == ["library"])
        let development = await surface.snapshot(privacy: .development)
        #expect(development.json["providers"]?["library"] != nil)
        #expect(development.json["withheldInRelease"] == nil)
    }

    @Test func systemLogIsReadableOnlyInDevelopmentAndWhenNotOptedOut() {
        #expect(DebugTraceConfiguration(privacy: .development).systemLogReadable)
        #expect(!DebugTraceConfiguration(privacy: .development, includesSystemLog: false).systemLogReadable)
        #expect(!DebugTraceConfiguration(privacy: .release).systemLogReadable)
        #expect(!DebugTraceConfiguration(privacy: .release, includesSystemLog: true).systemLogReadable)
    }

    @Test func breadcrumbDetailsAreStoredWithoutPrivateValues() {
        let email = "erin@example.com"
        DebugTrace.mark("tests.login", "as \(email) attempt \(2)")
        let crumb = DebugTrace.breadcrumbs.recent(limit: 20).last { $0.event == "tests.login" }
        #expect(crumb?.detail == "as <private> attempt 2")
    }
}

@Suite struct TraceLogTests {
    @MainActor @Test func traceLogsComeFromTheBufferWithPrivateValuesWithheld() async throws {
        let log = DebugLogger(subsystem: "pro.rave.tests.trace", category: "Flow")
        log.info("opened \("frank-private-album") with \(12, privacy: .public) items")
        let archive = try await DebugTrace.capture(note: "test", surface: DebugSurface(includeBuiltins: false))
        let logs = try #require(archive.textFiles["logs.txt"])
        #expect(logs.contains("opened <private> with 12 items"))
        #expect(!logs.contains("frank-private-album"))
        #expect(archive.textFiles["README.md"]?.contains("<private>") == true)
    }
}
