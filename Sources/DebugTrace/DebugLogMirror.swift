import DebugLog
import Foundation
import os

/// Mirrors the app's own log lines to stderr, one compact line each, when the
/// launch environment sets `DEBUGTRACE_STDERR=1` in a development build.
///
/// This is for `build-and-sign --log`, which launches the app with
/// `devicectl --console` and writes what it prints to a file that a language
/// model reads. Mirroring the unified log instead (`OS_ACTIVITY_DT_MODE`)
/// drowns the app's lines in Apple framework output, in a verbose format.
/// Here it's only the app's lines, debug included, in the trace's `logs.txt`
/// format, exported the same way: hidden values withheld and the redactor
/// applied, since the file is read off the device. Never in release mode.
///
/// It is a `DebugLogSink` on `DebugLogHub.shared`, added by `install()`
/// (which `DebugTrace.configure` and the first read of
/// `DebugTrace.configuration` call). Lines logged before that are replayed
/// from the ring buffer, so the file still starts at launch.
public enum DebugLogMirror {
    public static let environmentKey = "DEBUGTRACE_STDERR"

    public static var isEnabled: Bool {
        requested && DebugLogBuffer.shared.mode == .development
    }

    private static let requested = ProcessInfo.processInfo.environment[environmentKey] == "1"

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static let lock = OSAllocatedUnfairLock()
    /// The console stream can close while the app is still importing clips.
    /// Without this, writing to its pipe delivers SIGPIPE and aborts logging.
    private static let safeStderr: Bool = fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1) == 0

    /// Adds the mirror to the shared hub, once, when it is requested; replays
    /// what the ring already holds.
    static func install() {
        _ = installed
    }

    private static let installed: Void = {
        guard requested else { return }
        DebugLogHub.shared.addSink(Sink())
        let buffer = DebugLogBuffer.shared
        for record in buffer.records(after: 0) where isEnabled {
            write(level: record.level, subsystem: record.subsystem, category: record.category,
                  text: record.redactedMessage, date: record.date)
        }
    }()

    private struct Sink: DebugLogSink {
        func receive(_ event: DebugLogEvent) {
            guard isEnabled, event.level != .debug || DebugLogBuffer.shared.capturesDebug else { return }
            write(level: event.level, subsystem: event.subsystem, category: event.category,
                  text: event.message.redacted, date: event.date)
        }

        func wantsDebug(subsystem: String, category: String) -> Bool {
            isEnabled && DebugLogBuffer.shared.capturesDebug
        }
    }

    static func write(level: DebugLogLevel, subsystem: String, category: String, text: String, date: Date = Date()) {
        guard safeStderr else { return }
        let configuration = DebugTrace.configurationSnapshot
        let source = subsystem == configuration.subsystems.first ? category : "\(subsystem)/\(category)"
        let message = configuration.redactor.redact(text)
        // One write per line, under a lock, so lines from different threads
        // never interleave mid-line.
        lock.withLock {
            let line = "\(formatter.string(from: date)) \(level.letter) \(source): \(message)\n"
            // A closed console pipe is a normal end to the stream. The
            // throwing API reports EPIPE; the old write(Data) raised an
            // Objective-C exception and terminated the app.
            try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
        }
    }
}
