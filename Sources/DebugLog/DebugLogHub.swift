import Foundation

/// One log line on its way to the sinks. Its message has already been through
/// the hub's privacy mode: in `.release` every value that is not public is gone,
/// and in `.development` a `.sensitive` value is gone. A sink therefore cannot
/// leak what the hub withheld, whatever it does with the message.
public struct DebugLogEvent: Sendable {
    public let date: Date
    public let level: DebugLogLevel
    public let subsystem: String
    public let category: String
    public let message: DebugLogMessage

    public init(date: Date = Date(), level: DebugLogLevel, subsystem: String, category: String,
                message: DebugLogMessage) {
        self.date = date
        self.level = level
        self.subsystem = subsystem
        self.category = category
        self.message = message
    }
}

/// Somewhere log lines go: the unified log, an in-memory ring, a file, a
/// network forwarder, a capture for a test.
///
/// `receive` runs synchronously on the thread that logged, so it must be quick
/// and thread-safe, and it must not log into the hub that called it. Show a
/// message with `message.redacted` anywhere it can leave the process (a file,
/// the network, the OS log) and with `message.revealed` only on this device's
/// own screen.
public protocol DebugLogSink: Sendable {
    func receive(_ event: DebugLogEvent)

    /// Whether this sink wants `.debug` lines from this logger. `DebugLogger.debug`
    /// builds its message only if some sink does, so per-frame logging stays
    /// cheap when none is listening. Defaults to no.
    func wantsDebug(subsystem: String, category: String) -> Bool
}

extension DebugLogSink {
    public func wantsDebug(subsystem: String, category: String) -> Bool { false }
}

/// A sink made of a closure, for forwarding lines into another logging system
/// or capturing them in a test.
public struct DebugLogClosureSink: DebugLogSink {
    private let handler: @Sendable (DebugLogEvent) -> Void
    private let debug: Bool

    public init(wantsDebug: Bool = false, _ handler: @escaping @Sendable (DebugLogEvent) -> Void) {
        self.handler = handler
        self.debug = wantsDebug
    }

    public func receive(_ event: DebugLogEvent) { handler(event) }
    public func wantsDebug(subsystem: String, category: String) -> Bool { debug }
}

/// Names a registered sink, for removing it again.
public struct DebugLogSinkID: Hashable, Sendable {
    let raw: Int
}

/// Where every `DebugLogger` line goes: the registry of sinks, and the privacy
/// mode that decides what they may see.
///
/// `DebugLogHub.shared` is what loggers use unless given another. It starts
/// with the platform's system sink (os_log, or stderr off Apple platforms) and
/// the in-memory ring `DebugLogBuffer.shared`; DebugTrace adds its own and
/// apps or tests add theirs. A separate hub (`DebugLogHub(sinks:)`) isolates a
/// test from the global one.
public final class DebugLogHub: @unchecked Sendable {
    private struct State {
        var ids: [DebugLogSinkID] = []
        var sinks: [any DebugLogSink] = []
        var mode: DebugPrivacyMode
        var nextID = 1
    }

    private let state: DebugLogLocked<State>

    public init(sinks: [any DebugLogSink] = [], privacyMode: DebugPrivacyMode = .detected) {
        var state = State(mode: privacyMode)
        for sink in sinks {
            state.ids.append(DebugLogSinkID(raw: state.nextID))
            state.nextID += 1
            state.sinks.append(sink)
        }
        self.state = DebugLogLocked(state)
    }

    public static let shared = DebugLogHub(sinks: [DebugLogSystemSink(), DebugLogBuffer.shared])

    /// What sinks may see. Setting it applies from the next line.
    public var privacyMode: DebugPrivacyMode {
        get { state.withLock { $0.mode } }
        set { state.withLock { $0.mode = newValue } }
    }

    public var sinks: [any DebugLogSink] { state.withLock { $0.sinks } }

    /// Adds a sink; it receives every line from now on.
    @discardableResult
    public func addSink(_ sink: some DebugLogSink) -> DebugLogSinkID {
        state.withLock { state in
            let id = DebugLogSinkID(raw: state.nextID)
            state.nextID += 1
            state.ids.append(id)
            state.sinks.append(sink)
            return id
        }
    }

    public func removeSink(_ id: DebugLogSinkID) {
        state.withLock { state in
            guard let index = state.ids.firstIndex(of: id) else { return }
            state.ids.remove(at: index)
            state.sinks.remove(at: index)
        }
    }

    /// Whether any sink wants `.debug` lines from this logger.
    public func wantsDebug(subsystem: String, category: String) -> Bool {
        sinks.contains { $0.wantsDebug(subsystem: subsystem, category: category) }
    }

    /// Applies the privacy mode and hands the line to every sink. A `.debug`
    /// line goes only to the sinks that asked for them.
    public func emit(_ level: DebugLogLevel, subsystem: String, category: String,
                     message: DebugLogMessage, date: Date = Date()) {
        let (sinks, mode) = state.withLock { ($0.sinks, $0.mode) }
        guard !sinks.isEmpty else { return }
        let kept = mode == .release ? message.withholdingHiddenValues() : message.withholdingSensitiveValues()
        let event = DebugLogEvent(date: date, level: level, subsystem: subsystem, category: category, message: kept)
        for sink in sinks where level != .debug || sink.wantsDebug(subsystem: subsystem, category: category) {
            sink.receive(event)
        }
    }
}
