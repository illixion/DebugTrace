import DebugLog
import Foundation
import os
import Testing
@testable import DebugTrace

@Suite(.serialized) struct SystemLogCaptureTests {
    init() { #expect(DebugSystemLog.start()) }

    private func subsystem() -> String { "com.illixion.debugtrace.syslog.\(UUID().uuidString.prefix(8))" }

    @Test func keepsFrameworkStyleLinesFormattedOnRead() throws {
        let subsystem = subsystem()
        let secret = "dave-private"
        Logger(subsystem: subsystem, category: "Net").notice("marker \(7, privacy: .public) hidden \(secret) token=abcdef123")
        Logger(subsystem: subsystem, category: "Net").error("failed \(404, privacy: .public)")
        let result = DebugSystemLog.read(
            DebugLogQuery(since: Date().addingTimeInterval(-30), subsystems: [subsystem]), redactor: .standard)
        #expect(result.entries.map(\.message) == ["marker 7 hidden <private> token=<redacted>", "failed 404"])
        #expect(result.entries.map(\.level) == [.notice, .error])
        #expect(result.entries.allSatisfy { $0.category == "Net" && $0.subsystem == subsystem })
    }

    @Test func infoKeptDebugLeftOff() {
        let subsystem = subsystem()
        let log = Logger(subsystem: subsystem, category: "Levels")
        log.debug("debug line")
        log.info("info line")
        let result = DebugSystemLog.read(
            DebugLogQuery(since: Date().addingTimeInterval(-30), subsystems: [subsystem], minimumLevel: .debug),
            redactor: .standard)
        #expect(result.entries.map(\.message) == ["info line"])
    }

    @Test func filtersCountsAndLimits() {
        let subsystem = subsystem()
        for index in 0..<10 { Logger(subsystem: subsystem, category: "Chatty").notice("tick \(index, privacy: .public)") }
        Logger(subsystem: subsystem, category: "Rare").notice("the one that matters")
        let since = Date().addingTimeInterval(-30)
        let limited = DebugSystemLog.read(DebugLogQuery(since: since, subsystems: [subsystem], limit: 3), redactor: .standard)
        #expect(limited.entries.map(\.message) == ["tick 8", "tick 9", "the one that matters"])
        #expect(limited.matched == 11)
        #expect(limited.categoryCounts == ["Chatty": 10, "Rare": 1])

        var excluding = DebugLogQuery(since: since, subsystems: [subsystem])
        excluding.excludedCategories = ["Chatty"]
        #expect(DebugSystemLog.read(excluding, redactor: .standard).entries.map(\.message) == ["the one that matters"])

        let searched = DebugSystemLog.read(
            DebugLogQuery(since: since, subsystems: [subsystem], contains: "TICK 4"), redactor: .standard)
        #expect(searched.entries.map(\.message) == ["tick 4"])
        #expect(searched.matched == 1)
    }

    @Test func readerUsesTheCaptureWhenRunning() throws {
        let subsystem = subsystem()
        let marker = UUID().uuidString
        Logger(subsystem: subsystem, category: "Route").notice("route \(marker, privacy: .public)")
        let result = try DebugLogReader.read(
            DebugLogQuery(since: Date().addingTimeInterval(-30), subsystems: [subsystem]), redactor: .standard)
        #expect(result.entries.map(\.message) == ["route \(marker)"])
        #expect(DebugSystemLog.stats.capturing)
    }

    @Test func evictsOldestToFitTheCaps() {
        let subsystem = subsystem()
        for index in 0..<300 { Logger(subsystem: subsystem, category: "Fill").notice("line \(index, privacy: .public)") }
        let before = DebugSystemLog.stats
        DebugSystemLog.setLimits(capacity: 100, byteCapacity: DebugSystemLog.byteCapacity)
        defer { DebugSystemLog.setLimits(capacity: DebugSystemLog.capacity, byteCapacity: DebugSystemLog.byteCapacity) }
        let after = DebugSystemLog.stats
        #expect(after.count <= 100)
        #expect(after.evicted >= before.evicted + before.count - 100)
        let result = DebugSystemLog.read(
            DebugLogQuery(since: Date().addingTimeInterval(-30), subsystems: [subsystem], limit: 1), redactor: .standard)
        #expect(result.entries.last?.message == "line 299")
    }

    @Test func readingIsCheapWithoutATextFilter() {
        let subsystem = subsystem()
        let log = Logger(subsystem: subsystem, category: "Bulk")
        for index in 0..<20_000 { log.notice("bulk \(index, privacy: .public) of many") }
        let clock = ContinuousClock()
        var result: DebugLogResult?
        let elapsed = clock.measure {
            result = DebugSystemLog.read(
                DebugLogQuery(since: Date().addingTimeInterval(-60), subsystems: [], limit: 200), redactor: .standard)
        }
        #expect(result?.entries.count == 200)
        #expect(elapsed < .seconds(1), "read took \(elapsed)")
        print("system log read of \(DebugSystemLog.stats.count) held lines: \(elapsed)")
    }

    @Test func privateArgumentsKeptAsideReadAsPrivate() {
        let text = "pint <decode: bad range for [%{private}d] got [offs:0 len:4 within:0]> dyn <decode: bad range for [%s] got [offs:4 len:95 within:0]> tail end"
        #expect(DebugSystemLog.withoutPrivateDecodeErrors(text) == "pint <private> dyn <private> tail end")
        #expect(DebugSystemLog.withoutPrivateDecodeErrors("plain") == "plain")
    }
}
