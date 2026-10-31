import Foundation
#if canImport(os)
import os
#endif

/// A drop-in for `os.Logger` that sends each line to every sink on a
/// `DebugLogHub`: by default the unified log (stderr off Apple platforms) and
/// an in-memory ring, plus whatever DebugTrace, the app or a test has added.
/// Declare it where the app declared its loggers:
///
/// ```swift
/// static let render = DebugLogger(subsystem: subsystem, category: "Render")
/// AppLog.render.info("frame \(index) took \(ms, privacy: .public) ms")
/// ```
///
/// Each interpolated value keeps its own privacy through to the sinks, and
/// the hub applies its privacy mode before any sink sees the line. The unified
/// log therefore never gets a private value, in either mode.
///
/// `debug` takes its message lazily: when no sink wants debug lines, the
/// message is never built, so per-frame logging stays cheap.
public struct DebugLogger: Sendable {
    public let subsystem: String
    public let category: String
    public let hub: DebugLogHub

    public init(subsystem: String, category: String, hub: DebugLogHub = .shared) {
        self.subsystem = subsystem
        self.category = category
        self.hub = hub
    }

    /// The one entry every level method (and a bridge from another logging
    /// system) goes through.
    public func emit(_ level: DebugLogLevel, _ message: @autoclosure () -> DebugLogMessage) {
        if level == .debug, !hub.wantsDebug(subsystem: subsystem, category: category) { return }
        hub.emit(level, subsystem: subsystem, category: category, message: message())
    }

    public func debug(_ message: @autoclosure () -> DebugLogMessage) { emit(.debug, message()) }
    public func trace(_ message: @autoclosure () -> DebugLogMessage) { emit(.debug, message()) }
    public func info(_ message: @autoclosure () -> DebugLogMessage) { emit(.info, message()) }
    public func notice(_ message: @autoclosure () -> DebugLogMessage) { emit(.notice, message()) }
    /// `os.Logger.log(_:)` is the default level, which is notice.
    public func log(_ message: @autoclosure () -> DebugLogMessage) { emit(.notice, message()) }
    /// `os.Logger.warning` is the error level underneath; so is this.
    public func warning(_ message: @autoclosure () -> DebugLogMessage) { emit(.error, message()) }
    public func error(_ message: @autoclosure () -> DebugLogMessage) { emit(.error, message()) }
    public func fault(_ message: @autoclosure () -> DebugLogMessage) { emit(.fault, message()) }
    public func critical(_ message: @autoclosure () -> DebugLogMessage) { emit(.fault, message()) }

    #if canImport(os)
    public func log(level: OSLogType, _ message: @autoclosure () -> DebugLogMessage) {
        switch level {
        case .debug: emit(.debug, message())
        case .info: emit(.info, message())
        case .error: emit(.error, message())
        case .fault: emit(.fault, message())
        default: emit(.notice, message())
        }
    }
    #endif
}
