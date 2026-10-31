import Foundation

/// Who the app's own diagnostics are for, which decides what is kept.
///
/// - `development`: the developer's own builds. Private values are kept in
///   the in-process log buffer and shown on this device's own console, so
///   debugging doesn't need everything marked public. Every export (traces,
///   the debug server, the clipboard, the OS log) still withholds them.
/// - `release`: App Store and TestFlight builds, where traces come from real
///   users. Private values are dropped the moment they are logged, debug
///   lines are not captured unless switched on, and a trace carries only
///   what an endpoint has declared safe (`releaseSafe`) and never the OS log
///   of other subsystems.
///
/// Both modes run every export through the pattern redactor, which catches
/// secrets a call site wrongly marked `.public`.
public enum DebugPrivacyMode: String, Sendable, Codable, CaseIterable {
    case development, release

    /// `release` for App Store and TestFlight installs, `development` for
    /// everything else. Detection fails safe: a store-distributed build has no
    /// development provisioning profile, and anything that can't be shown to
    /// be a development build is treated as release.
    ///
    /// Off Apple platforms there is no provisioning profile to read, so
    /// `RAVE_LOG_PRIVATE=1` in the environment selects `development`.
    public static let detected: DebugPrivacyMode = {
        #if !canImport(Darwin)
        return ProcessInfo.processInfo.environment["RAVE_LOG_PRIVATE"] == "1" ? .development : .release
        #elseif targetEnvironment(simulator)
        return .development
        #elseif os(macOS)
        // Mac App Store installs carry a receipt; developer builds don't.
        let receipt = Bundle.main.bundleURL.appendingPathComponent("Contents/_MASReceipt/receipt")
        return FileManager.default.fileExists(atPath: receipt.path) ? .release : .development
        #else
        // Development, ad hoc and enterprise builds embed their provisioning
        // profile. The App Store and TestFlight strip it.
        return Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil
            ? .development : .release
        #endif
    }()
}

/// One line in the in-process buffer.
public struct DebugLogRecord: Sendable, Identifiable {
    /// Increases by one per record for the life of the process, so a reader
    /// can ask for what arrived after the last record it saw.
    public let sequence: Int
    public let date: Date
    public let level: DebugLogLevel
    public let subsystem: String
    public let category: String
    public let message: DebugLogMessage

    public var id: Int { sequence }

    /// The message as exports show it: hidden values replaced. Pass it
    /// through the configured redactor before it leaves the process.
    public var redactedMessage: String { message.redacted }

    /// The message for this device's own screen: private values in full in
    /// development mode (release mode never stored them).
    public var revealedMessage: String { message.revealed }
}

/// The in-process ring of this app's own log lines, a sink on the hub, capped
/// by count and by bytes. It lives only in memory: nothing is written to disk, and it is
/// gone when the process ends (breadcrumbs are the part that persists).
///
/// Reading it costs a lock and a copy — unlike `OSLogStore`, whose every read
/// makes `logd` scan the whole system archive — so a console can tail it live.
public final class DebugLogBuffer: DebugLogSink, @unchecked Sendable {
    public struct Stats: Sendable, Codable {
        public let count: Int
        public let bytes: Int
        /// Records evicted to stay under the caps since launch.
        public let evicted: Int
        public let capacity: Int
        public let byteCapacity: Int
        public let capturesDebug: Bool
        public let privacy: DebugPrivacyMode
    }

    private struct State {
        var records: [DebugLogRecord?]
        var head = 0
        var count = 0
        var bytes = 0
        var evicted = 0
        var nextSequence = 1
        var capacity: Int
        var byteCapacity: Int
        var mode: DebugPrivacyMode
        var capturesDebug: Bool
    }

    private let state: DebugLogLocked<State>

    public init(capacity: Int = 5_000, byteCapacity: Int = 2 * 1024 * 1024,
                mode: DebugPrivacyMode = .detected, capturesDebug: Bool? = nil) {
        state = DebugLogLocked(State(
            records: Array(repeating: nil, count: max(capacity, 1)),
            capacity: max(capacity, 1), byteCapacity: byteCapacity, mode: mode,
            capturesDebug: capturesDebug ?? (mode == .development)))
    }

    /// The buffer `DebugLogHub.shared` writes to.
    public static let shared = DebugLogBuffer()

    public var mode: DebugPrivacyMode {
        get { state.withLock { $0.mode } }
        set { state.withLock { $0.mode = newValue } }
    }

    /// Whether `.debug` lines are kept. On by default in development, off in
    /// release; a support flow can switch it on while reproducing a problem.
    public var capturesDebug: Bool {
        get { state.withLock { $0.capturesDebug } }
        set { state.withLock { $0.capturesDebug = newValue } }
    }

    public var stats: Stats {
        state.withLock {
            Stats(count: $0.count, bytes: $0.bytes, evicted: $0.evicted, capacity: $0.capacity,
                  byteCapacity: $0.byteCapacity, capturesDebug: $0.capturesDebug, privacy: $0.mode)
        }
    }

    /// The sequence number the next record will get.
    public var nextSequence: Int { state.withLock { $0.nextSequence } }

    /// Stores a line, applying this buffer's own privacy mode on top of the
    /// hub's (the stricter of the two wins).
    public func receive(_ event: DebugLogEvent) {
        state.withLock { state in
            if event.level == .debug && !state.capturesDebug { return }
            let kept = state.mode == .release
                ? event.message.withholdingHiddenValues()
                : event.message.withholdingSensitiveValues()
            let record = DebugLogRecord(sequence: state.nextSequence, date: event.date, level: event.level,
                                        subsystem: event.subsystem, category: event.category, message: kept)
            state.nextSequence += 1
            let size = kept.byteCount + event.subsystem.utf8.count + event.category.utf8.count + 48
            if state.count == state.capacity { Self.evictOldest(&state) }
            let slot = (state.head + state.count) % state.capacity
            state.records[slot] = record
            state.count += 1
            state.bytes += size
            while state.bytes > state.byteCapacity && state.count > 1 { Self.evictOldest(&state) }
        }
    }

    public func wantsDebug(subsystem: String, category: String) -> Bool { capturesDebug }

    private static func evictOldest(_ state: inout State) {
        guard state.count > 0, let oldest = state.records[state.head] else { return }
        state.bytes -= oldest.message.byteCount + oldest.subsystem.utf8.count + oldest.category.utf8.count + 48
        state.records[state.head] = nil
        state.head = (state.head + 1) % state.capacity
        state.count -= 1
        state.evicted += 1
    }

    /// Records with a sequence number above `sequence`, oldest first.
    public func records(after sequence: Int = 0) -> [DebugLogRecord] {
        state.withLock { state in
            var out: [DebugLogRecord] = []
            out.reserveCapacity(state.count)
            for offset in 0..<state.count {
                if let record = state.records[(state.head + offset) % state.capacity], record.sequence > sequence {
                    out.append(record)
                }
            }
            return out
        }
    }

    /// Empties the buffer. Sequence numbers keep counting up.
    public func clear() {
        state.withLock { state in
            state.records = Array(repeating: nil, count: state.capacity)
            state.head = 0
            state.count = 0
            state.bytes = 0
        }
    }
}

