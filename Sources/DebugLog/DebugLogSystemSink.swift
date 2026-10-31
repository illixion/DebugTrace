import Foundation
#if canImport(os)
import os
#endif

/// The platform's own log, as a sink.
///
/// On Apple platforms that is the unified log, so Xcode, Console.app and
/// `log stream` see every line. Only the exported form of a message goes
/// there (hidden values replaced), in both privacy modes, and always as one
/// public string: the message's own privacy has already been decided.
///
/// Elsewhere (Linux, for RoboFrame's Pi kiosk) it is one line per message on
/// stderr, which systemd puts in the journal: `[subsystem:category] level: text`.
/// Debug lines are dropped unless `RAVE_LOG_DEBUG=1`, as the unified log
/// doesn't keep them either. `RAVE_LOG_PRIVATE=1` selects the development
/// privacy mode (`DebugPrivacyMode.detected`), and in that mode the line
/// shows `.private` values too, for debugging at the device; `.sensitive` ones
/// are never shown.
public final class DebugLogSystemSink: DebugLogSink, @unchecked Sendable {
    #if canImport(os)
    private struct Channel {
        let logger: Logger
        let log: OSLog
    }

    private struct Key: Hashable {
        let subsystem: String
        let category: String
    }

    private let channels = DebugLogLocked<[Key: Channel]>([:])

    public init() {}

    private func channel(subsystem: String, category: String) -> Channel {
        channels.withLock { channels in
            let key = Key(subsystem: subsystem, category: category)
            if let channel = channels[key] { return channel }
            let channel = Channel(logger: Logger(subsystem: subsystem, category: category),
                                  log: OSLog(subsystem: subsystem, category: category))
            channels[key] = channel
            return channel
        }
    }

    public func wantsDebug(subsystem: String, category: String) -> Bool {
        channel(subsystem: subsystem, category: category).log.isEnabled(type: .debug)
    }

    public func receive(_ event: DebugLogEvent) {
        let text = event.message.redacted
        channel(subsystem: event.subsystem, category: event.category).logger
            .log(level: event.level.osLogType, "\(text, privacy: .public)")
    }
    #else
    private static let minimumLevel: DebugLogLevel =
        ProcessInfo.processInfo.environment["RAVE_LOG_DEBUG"] == "1" ? .debug : .info

    private let lock = DebugLogLocked<Void>(())

    public init() {}

    public func wantsDebug(subsystem: String, category: String) -> Bool {
        Self.minimumLevel == .debug
    }

    public func receive(_ event: DebugLogEvent) {
        guard event.level >= Self.minimumLevel else { return }
        let line = Self.line(for: event)
        // One write per line, under a lock, so lines from different threads
        // never interleave mid-line.
        lock.withLock { _ in
            try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
        }
    }

    #endif

    /// The line the stderr form writes, including the newline.
    static func line(for event: DebugLogEvent) -> String {
        "[\(event.subsystem):\(event.category)] \(event.level.rawValue): \(event.message.revealed)\n"
    }
}
