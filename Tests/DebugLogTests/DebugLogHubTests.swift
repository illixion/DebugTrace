import Foundation
import Testing
@testable import DebugLog

/// Collects what a hub delivers, for assertions.
final class CapturingSink: DebugLogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DebugLogEvent] = []
    let debug: Bool

    init(wantsDebug: Bool = false) { debug = wantsDebug }

    var events: [DebugLogEvent] { lock.withLock { stored } }

    func receive(_ event: DebugLogEvent) { lock.withLock { stored.append(event) } }
    func wantsDebug(subsystem: String, category: String) -> Bool { debug }
}

@Suite struct DebugLogHubTests {
    @Test func everySinkReceivesTheLine() {
        let first = CapturingSink(), second = CapturingSink()
        let log = DebugLogger(subsystem: "tests.hub", category: "Fan", hub: DebugLogHub(sinks: [first, second], privacyMode: .development))
        log.notice("hello \(7, privacy: .public)")
        for sink in [first, second] {
            let event = try! #require(sink.events.first)
            #expect(sink.events.count == 1)
            #expect(event.level == .notice)
            #expect(event.subsystem == "tests.hub" && event.category == "Fan")
            #expect(event.message.redacted == "hello 7")
        }
    }

    @Test func aSinkCanBeAddedAndRemovedWhileRunning() {
        let hub = DebugLogHub(sinks: [], privacyMode: .development)
        let log = DebugLogger(subsystem: "tests.hub", category: "Add", hub: hub)
        let sink = CapturingSink()
        log.info("before")
        let id = hub.addSink(sink)
        log.info("during")
        hub.removeSink(id)
        log.info("after")
        #expect(sink.events.map(\.message.redacted) == ["during"])
        #expect(hub.sinks.isEmpty)
    }

    @Test func eachLevelMethodMapsToItsLevel() {
        let sink = CapturingSink(wantsDebug: true)
        let log = DebugLogger(subsystem: "tests.hub", category: "Levels", hub: DebugLogHub(sinks: [sink], privacyMode: .development))
        log.debug("d"); log.trace("t"); log.info("i"); log.notice("n"); log.log("l")
        log.warning("w"); log.error("e"); log.fault("f"); log.critical("c")
        #expect(sink.events.map(\.level) == [.debug, .debug, .info, .notice, .notice, .error, .error, .fault, .fault])
    }

    @Test func debugLinesAreNotBuiltOrDeliveredUnlessASinkAsks() {
        let quiet = CapturingSink(), listening = CapturingSink(wantsDebug: true)
        var built = 0
        func expensive() -> String { built += 1; return "x" }

        let quietLog = DebugLogger(subsystem: "tests.hub", category: "Quiet", hub: DebugLogHub(sinks: [quiet], privacyMode: .development))
        quietLog.debug("frame \(expensive(), privacy: .public)")
        #expect(built == 0 && quiet.events.isEmpty)

        // A mixed hub builds the line once and gives it only to the sink that asked.
        let hub = DebugLogHub(sinks: [quiet, listening], privacyMode: .development)
        let log = DebugLogger(subsystem: "tests.hub", category: "Mixed", hub: hub)
        log.debug("frame \(expensive(), privacy: .public)")
        log.info("kept \(expensive(), privacy: .public)")
        #expect(built == 2)
        #expect(listening.events.map(\.level) == [.debug, .info])
        #expect(quiet.events.map(\.level) == [.info])
    }

    @Test func releaseModeKeepsEveryNonPublicValueFromEverySink() {
        let sink = CapturingSink()
        let log = DebugLogger(subsystem: "tests.hub", category: "Release", hub: DebugLogHub(sinks: [sink], privacyMode: .release))
        let email = "ixion@example.com", token = "hunter2"
        log.info("user \(email) as \(email, privacy: .private(mask: .hash)) key \(token, privacy: .sensitive) n=\(3) ok \("yes", privacy: .public)")
        let message = try! #require(sink.events.first).message
        #expect(message.revealed == message.redacted)
        #expect(message.redacted.hasPrefix("user <private> as <hash:"))
        #expect(message.redacted.hasSuffix("> key <private> n=3 ok yes"))
        var dumped = ""
        dump(message, to: &dumped)
        #expect(!dumped.contains(email) && !dumped.contains(token))
    }

    @Test func developmentModeKeepsPrivateForTheDeviceButNeverSensitive() {
        let sink = CapturingSink()
        let log = DebugLogger(subsystem: "tests.hub", category: "Dev", hub: DebugLogHub(sinks: [sink], privacyMode: .development))
        log.info("user \("ixion") key \("hunter2", privacy: .sensitive)")
        let message = try! #require(sink.events.first).message
        #expect(message.revealed == "user ixion key <private>")
        #expect(message.redacted == "user <private> key <private>")
    }

    @Test func theModeCanChangeWhileRunning() {
        let sink = CapturingSink()
        let hub = DebugLogHub(sinks: [sink], privacyMode: .development)
        let log = DebugLogger(subsystem: "tests.hub", category: "Mode", hub: hub)
        log.info("a \("secret")")
        hub.privacyMode = .release
        log.info("b \("secret")")
        #expect(sink.events.map(\.message.revealed) == ["a secret", "b <private>"])
    }

    @Test func aClosureSinkForwardsEvents() {
        let received = DebugLogLocked<[String]>([])
        let hub = DebugLogHub(sinks: [DebugLogClosureSink { event in
            received.withLock { $0.append("\(event.level.letter) \(event.message)") }
        }], privacyMode: .release)
        DebugLogger(subsystem: "tests.hub", category: "Closure", hub: hub).error("boom \(5) \("who")")
        #expect(received.withLock { $0 } == ["E boom 5 <private>"])
    }

    @Test func aMessageFormattedIntoAStringIsTheExportedForm() {
        let message: DebugLogMessage = "path \("/Users/ixion/secret.txt") size \(12)"
        #expect("\(message)" == "path <private> size 12")
    }

    @Test func linesAreNeverLostOrMixedUpAcrossThreads() async {
        let ring = DebugLogBuffer(capacity: 100_000, byteCapacity: 64 * 1024 * 1024, mode: .development)
        let sink = CapturingSink()
        let hub = DebugLogHub(sinks: [ring, sink], privacyMode: .development)
        let threads = 8, perThread = 500
        await withTaskGroup(of: Void.self) { group in
            for thread in 0..<threads {
                group.addTask {
                    let log = DebugLogger(subsystem: "tests.hub", category: "T\(thread)", hub: hub)
                    for index in 0..<perThread {
                        log.info("t\(thread) n\(index) \("private-\(index)")")
                        // Sinks come and go while others log.
                        if index % 50 == 0 {
                            let extra = hub.addSink(CapturingSink())
                            hub.removeSink(extra)
                        }
                    }
                }
            }
        }
        #expect(sink.events.count == threads * perThread)
        let records = ring.records()
        #expect(records.count == threads * perThread)
        #expect(records.map(\.sequence) == Array(1...(threads * perThread)))
        // Per thread, lines arrive in the order they were logged.
        for thread in 0..<threads {
            let mine = records.filter { $0.category == "T\(thread)" }.map(\.redactedMessage)
            #expect(mine == (0..<perThread).map { "t\(thread) n\($0) <private>" })
        }
    }

    @Test func theSystemSinkWritesWithoutTrapping() {
        // The default hub's path: nothing to assert but that it returns.
        DebugLogger(subsystem: "pro.rave.tests.system", category: "Smoke").info("smoke \(1, privacy: .public)")
        let event = DebugLogEvent(level: .info, subsystem: "s", category: "c", message: "hi \(2)")
        #expect(DebugLogSystemSink.line(for: event) == "[s:c] info: hi 2\n")
    }

    @Test func detectedPrivacyModeIsStable() {
        #expect(DebugPrivacyMode.detected == DebugPrivacyMode.detected)
    }
}
