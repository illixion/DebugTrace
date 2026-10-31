import Foundation
#if canImport(os)
import os
#endif

/// How serious a line is. The levels are os_log's: it has no warning level
/// (`Logger.warning` is `.error` underneath), and so neither does this.
public enum DebugLogLevel: String, CaseIterable, Sendable, Codable, Comparable {
    case debug, info, notice, error, fault

    var rank: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .notice: 2
        case .error: 3
        case .fault: 4
        }
    }

    public static func < (lhs: DebugLogLevel, rhs: DebugLogLevel) -> Bool { lhs.rank < rhs.rank }

    /// One letter, as the trace's `logs.txt` and the console show it.
    public var letter: String {
        switch self {
        case .debug: "D"
        case .info: "I"
        case .notice: "N"
        case .error: "E"
        case .fault: "F"
        }
    }

    #if canImport(os)
    var osLogType: OSLogType {
        switch self {
        case .debug: .debug
        case .info: .info
        case .notice: .default
        case .error: .error
        case .fault: .fault
        }
    }
    #endif
}
