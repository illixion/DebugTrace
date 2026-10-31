import Foundation
#if canImport(os)
import os
#endif
import Testing
@testable import DebugLog

/// A logger on a hub of its own with only `buffer` as a sink, so a test sees
/// exactly its own lines.
func testLogger(_ subsystem: String, _ category: String, _ buffer: DebugLogBuffer) -> DebugLogger {
    DebugLogger(subsystem: subsystem, category: category,
                hub: DebugLogHub(sinks: [buffer], privacyMode: .development))
}

@Suite struct DebugLogMessageTests {
    @Test func callSitesWrittenForOSLoggerCompile() {
        // The spellings every app uses today, against os.Logger.
        let logger = testLogger("pro.rave.tests.compile", "C", DebugLogBuffer(mode: .development))
        let name = "ixion"
        logger.info("a \(1, privacy: .public) b \(name, privacy: .private) c \(name)")
        logger.error("hash \(name, privacy: .private(mask: .hash)) gone \(name, privacy: .sensitive)")
        #if canImport(os)
        logger.log(level: .debug, "level \(2.5, privacy: .public)")
        #endif
        logger.emit(.debug, "level \(2.5, privacy: .public)")
        logger.log("default level")
        logger.warning("warn \(true)")
        logger.notice("\(Optional<Int>.none) \(Optional(3))")
        logger.info("t \(1.23456, format: .fixed(precision: 3))s \(1500.0, format: .fixed(precision: 0)) ms")
    }

    @Test func autoPrivacyFollowsOSLog() {
        let text = "hello"
        let message: DebugLogMessage = "n=\(42) f=\(1.5) b=\(false) s=\(text) o=\(Optional(7))"
        #expect(message.redacted == "n=42 f=1.5 b=false s=<private> o=7")
        #expect(message.revealed == "n=42 f=1.5 b=false s=hello o=7")
    }

    @Test func floatFormatMatchesOSLog() {
        let message: DebugLogMessage = "\(1.23456, format: .fixed(precision: 3)) \(2.0, format: .fixed(precision: 0))"
        #expect(message.redacted == "1.235 2")
    }

    @Test func errorsKeepDomainAndCodePublic() {
        let error: any Error = NSError(domain: NSURLErrorDomain, code: -1001,
                                       userInfo: [NSLocalizedDescriptionKey: "timed out loading https://home.example/api"])
        let message: DebugLogMessage = "load failed: \(error)"
        #expect(message.redacted == "load failed: NSURLErrorDomain -1001: <private>")
        #expect(message.revealed.contains("home.example"))
        let shown: DebugLogMessage = "\(error, privacy: .public)"
        #expect(shown.redacted.hasSuffix("https://home.example/api"))
        struct Local: Error {}
        let local: DebugLogMessage = "\(Local())"
        #if canImport(Darwin)
        #expect(local.redacted.hasPrefix("DebugLogTests.DebugLogMessageTests"))
        #endif
    }

    @Test func embeddedMessagesKeepTheirPrivacy() {
        let inner: DebugLogMessage = "to \("home.example") after \(2)s"
        let outer: DebugLogMessage = "WS \(inner) (\("ok", privacy: .public))"
        #expect(outer.redacted == "WS to <private> after 2s (ok)")
        #expect(outer.revealed == "WS to home.example after 2s (ok)")
    }

    @Test func sensitiveIsNeverRevealed() {
        let secret = "hunter2"
        let message: DebugLogMessage = "pw \(secret, privacy: .sensitive)"
        #expect(message.revealed == "pw <private>")
        #expect(!message.withholdingSensitiveValues().revealed.contains(secret))
    }

    @Test func hashMaskIsStableWithinALaunchAndHidesTheValue() {
        let a: DebugLogMessage = "\("alice@example.com", privacy: .private(mask: .hash))"
        let b: DebugLogMessage = "\("alice@example.com", privacy: .private(mask: .hash))"
        let c: DebugLogMessage = "\("bob@example.com", privacy: .private(mask: .hash))"
        #expect(a.redacted == b.redacted)
        #expect(a.redacted != c.redacted)
        #expect(a.redacted.hasPrefix("<hash:"))
        #expect(!a.redacted.contains("alice"))
    }
}

@Suite struct DebugLogBufferTests {
    @Test func developmentKeepsPrivateForTheDeviceButNotForExport() {
        let buffer = DebugLogBuffer(mode: .development)
        let log = testLogger("pro.rave.tests.dev", "Auth", buffer)
        log.info("signed in as \("ixion@example.com") token \("abc", privacy: .sensitive)")
        let record = try! #require(buffer.records().first)
        #expect(record.revealedMessage == "signed in as ixion@example.com token <private>")
        #expect(record.redactedMessage == "signed in as <private> token <private>")
    }

    @Test func releaseNeverStoresPrivateValues() {
        let buffer = DebugLogBuffer(mode: .release)
        let log = testLogger("pro.rave.tests.release", "Auth", buffer)
        log.info("signed in as \("ixion@example.com") after \(3, privacy: .public) tries")
        let record = try! #require(buffer.records().first)
        #expect(record.revealedMessage == "signed in as <private> after 3 tries")
        // Not merely hidden at render time: the value is gone from the record.
        var dumped = ""
        dump(record.message, to: &dumped)
        #expect(!dumped.contains("ixion"))
    }

    @Test func releaseSkipsDebugLinesWithoutBuildingThem() {
        let buffer = DebugLogBuffer(mode: .release)
        let log = testLogger("pro.rave.tests.lazy", "Hot", buffer)
        var built = 0
        func expensive() -> String { built += 1; return "x" }
        log.debug("frame \(expensive(), privacy: .public)")
        #expect(buffer.records().isEmpty)
        // No other sink wants debug lines, so the message was never built.
        #expect(built == 0)
        buffer.capturesDebug = true
        log.debug("frame \(expensive(), privacy: .public)")
        #expect(buffer.records().count == 1)
    }

    @Test func capsEvictTheOldestAndSequencesKeepCounting() {
        let buffer = DebugLogBuffer(capacity: 3, mode: .development)
        let log = testLogger("pro.rave.tests.cap", "C", buffer)
        for index in 1...5 { log.info("line \(index)") }
        let records = buffer.records()
        #expect(records.map(\.redactedMessage) == ["line 3", "line 4", "line 5"])
        #expect(buffer.stats.evicted == 2)
        #expect(buffer.records(after: records[1].sequence).map(\.redactedMessage) == ["line 5"])
        buffer.clear()
        log.info("after clear")
        #expect(buffer.records().first?.sequence == 6)
    }

    @Test func byteCapBoundsMemory() {
        let buffer = DebugLogBuffer(capacity: 1_000, byteCapacity: 2_000, mode: .development)
        let log = testLogger("pro.rave.tests.bytes", "C", buffer)
        let payload = String(repeating: "x", count: 200)
        for _ in 0..<100 { log.info("\(payload, privacy: .public)") }
        #expect(buffer.stats.bytes <= 2_000)
        #expect(buffer.stats.count < 100)
        #expect(buffer.stats.count > 0)
    }

}
