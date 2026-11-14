import DebugLog
import DebugTraceSystemLog
import Foundation

/// The unified log of this process, kept in memory as it is written.
///
/// Reading the unified log back through `OSLogStore` makes `logd` scan its
/// whole archive on every call (seconds, and long enough on a busy device to
/// time `_logs` out). So in development builds DebugTrace hooks the log in
/// process instead, with libsystem_trace's private `os_log_set_hook`, and
/// keeps each message as it was logged: the format string and argument
/// buffer, copied, in a bounded ring. Nothing is formatted or redacted
/// until a reader asks, and then only the lines it returns (every candidate
/// when it filters on text), so a chatty framework costs a copy per line.
///
/// - Info level and up, as the log store kept; framework `.debug` lines stay
///   off so the hook doesn't turn them on.
/// - From `DebugTrace.configure` (or the first read of
///   `DebugTrace.configuration`) on: lines logged before it are not held.
/// - Private arguments are never copied, so they read `<private>`, as in the
///   log store.
/// - Compiled in only for development builds (`DEBUGTRACE_DEVELOPMENT_BUILD`:
///   Debug, or Apparition's builder), so an App Store archive doesn't name
///   the private symbol.
/// - The hook's message layout is private. `start` checks it with a probe
///   message and stays off on a mismatch, and `DebugLogReader.read` then
///   falls back to `OSLogStore`.
public enum DebugSystemLog {
    public static let capacity = 50_000
    public static let byteCapacity = 8 * 1024 * 1024

    public struct Stats: Sendable, Codable {
        /// False in a build for distribution, which leaves the hook out.
        public let compiledIn: Bool
        public let capturing: Bool
        public let count: Int
        public let bytes: Int
        /// Records evicted to stay under the caps since capture began.
        public let evicted: Int
        public let capacity: Int
        public let byteCapacity: Int
        /// When capture began; nothing logged earlier is held.
        public let since: String?
    }

    nonisolated(unsafe) private static var startedAt: Date?
    private static let startLock = NSLock()

    /// Starts capturing, once. False when the hook is unavailable or its
    /// layout didn't check out.
    @discardableResult
    public static func start() -> Bool {
        startLock.lock()
        defer { startLock.unlock() }
        if dt_syslog_capturing() { return true }
        let ok = dt_syslog_start(capacity, byteCapacity)
        if ok, startedAt == nil { startedAt = Date() }
        return ok
    }

    public static var isCapturing: Bool { dt_syslog_capturing() }

    /// Starts or stops capture to match whether `_logs source=system` and
    /// traces may read the unified log at all.
    static func follow(_ configuration: DebugTraceConfiguration) {
        if configuration.systemLogReadable {
            if !isCapturing { start() }
        } else if isCapturing {
            stop()
        }
    }

    public static func stop() {
        startLock.lock()
        defer { startLock.unlock() }
        dt_syslog_stop()
        startedAt = nil
    }

    public static var stats: Stats {
        var raw = dt_syslog_stats()
        dt_syslog_get_stats(&raw)
        startLock.lock()
        let since = startedAt
        startLock.unlock()
        return Stats(compiledIn: dt_syslog_compiled_in(), capturing: isCapturing, count: raw.count, bytes: raw.bytes, evicted: Int(raw.evicted),
                     capacity: raw.capacity, byteCapacity: raw.byte_capacity, since: since.map(DebugTime.iso))
    }

    static func setLimits(capacity: Int, byteCapacity: Int) {
        dt_syslog_set_limits(capacity, byteCapacity)
    }

    static func level(of type: UInt8) -> DebugLogLevel {
        switch type {
        case 1: .info
        case 2: .debug
        case 16: .error
        case 17: .fault
        default: .notice
        }
    }

    /// The held lines matching `query`, newest `limit`, oldest first.
    /// Filters on the raw records first; formats and redacts only what it
    /// returns, or every candidate when `contains` needs the text.
    public static func read(_ query: DebugLogQuery, redactor: DebugRedactor) -> DebugLogResult {
        var records: UnsafeMutablePointer<UnsafePointer<dt_syslog_record>?>?
        let count = dt_syslog_snapshot(&records, nil)
        defer { dt_syslog_release(records, count) }
        guard let records, count > 0 else { return DebugLogResult(entries: [], matched: 0) }

        let since = query.since.timeIntervalSince1970
        let subsystems = Set(query.subsystems)
        let included = query.includedCategories
        let excluded = Set(query.excludedCategories)
        let needle = query.contains?.lowercased()
        let limit = max(1, query.limit)

        struct Candidate {
            let record: UnsafePointer<dt_syslog_record>
            let category: String
            var message: String?
        }
        var candidates: [Candidate] = []
        var counts: [String: Int] = [:]
        for index in 0..<count {
            guard let record = records[index] else { continue }
            let raw = record.pointee
            guard Double(raw.seconds) + Double(raw.nanoseconds) / 1e9 >= since,
                  level(of: raw.type) >= query.minimumLevel else { continue }
            if !subsystems.isEmpty, !subsystems.contains(String(cString: raw.subsystem)) { continue }
            let category = String(cString: raw.category)
            if !included.isEmpty, !included.contains(category) { continue }
            if excluded.contains(category) { continue }
            var message: String?
            if let needle {
                // Match what the caller would be shown, not the raw text.
                let text = redactor.redact(format(record))
                if !text.lowercased().contains(needle), !category.lowercased().contains(needle) { continue }
                message = text
            }
            counts[category, default: 0] += 1
            candidates.append(Candidate(record: record, category: category, message: message))
        }
        let kept = candidates.suffix(limit)
        let entries = kept.map { candidate in
            let raw = candidate.record.pointee
            let date = Date(timeIntervalSince1970: Double(raw.seconds) + Double(raw.nanoseconds) / 1e9)
            return DebugLogEntry(time: DebugTime.iso(date), level: level(of: raw.type),
                                 subsystem: String(cString: raw.subsystem), category: candidate.category,
                                 message: candidate.message ?? redactor.redact(format(candidate.record)))
        }
        return DebugLogResult(entries: entries, matched: candidates.count, categoryCounts: counts)
    }

    private static func format(_ record: UnsafePointer<dt_syslog_record>) -> String {
        guard let text = dt_syslog_format(record) else { return String(cString: record.pointee.format) }
        defer { free(text) }
        return withoutPrivateDecodeErrors(String(cString: text))
    }

    /// Where the OS put a private argument in the private-data part (the
    /// simulators do; macOS and devices without private logging don't), the
    /// formatter, handed none, says `<decode: bad range for [%{private}s] got
    /// [offs:0 len:7 within:0]>`. That part was never kept, so it reads as
    /// what it is.
    static func withoutPrivateDecodeErrors(_ text: String) -> String {
        guard text.contains("<decode: bad range for [") else { return text }
        return text.replacing(privateDecodeError, with: "<private>")
    }

    nonisolated(unsafe) private static let privateDecodeError =
        /<decode: bad range for \[[^\]]*\] got \[[^\]]*within:0\]>/
}
