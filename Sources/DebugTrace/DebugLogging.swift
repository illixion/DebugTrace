// Logging is its own small product, `DebugLog` (Sources/DebugLog): the emitter
// (`DebugLogger`, `DebugLogMessage`), the sink protocol and hub, and the
// built-in sinks (the unified log, the in-memory ring). It depends on nothing,
// so a package that only logs links it alone. DebugTrace re-exports it, so
// `import DebugTrace` still gives every name an app already uses, and adds the
// parts that need the rest of this package: the readers, the redactor, the
// breadcrumbs, the trace and the stderr mirror.
@_exported import DebugLog

import Foundation
import OSLog

extension DebugLogLevel {
    /// `Logger.warning` is `.error` underneath — os_log has no warning level.
    init(_ level: OSLogEntryLog.Level) {
        switch level {
        case .debug: self = .debug
        case .info: self = .info
        case .notice: self = .notice
        case .error: self = .error
        case .fault: self = .fault
        default: self = .info
        }
    }
}

extension DebugLogRecord {
    func entry(redactor: DebugRedactor) -> DebugLogEntry {
        DebugLogEntry(time: DebugTime.iso(date), level: level, subsystem: subsystem,
                      category: category, message: redactor.redact(redactedMessage), sequence: sequence)
    }
}

extension DebugLogger {
    /// A logger writing to one buffer and the unified log instead of the
    /// shared hub, for a test that wants a buffer of its own.
    public init(subsystem: String, category: String, buffer: DebugLogBuffer) {
        self.init(subsystem: subsystem, category: category,
                  hub: DebugLogHub(sinks: [buffer, DebugLogSystemSink()], privacyMode: .development))
    }
}
