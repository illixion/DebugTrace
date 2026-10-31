import Foundation
#if canImport(os)
import os
#endif

/// State behind a lock, for the hub and the sinks. `os_unfair_lock` where
/// there is one, `NSLock` elsewhere (Linux), so the facility needs nothing
/// beyond Foundation and os and works from any thread without an `await`.
final class DebugLogLocked<State>: @unchecked Sendable {
    private var state: State
    #if canImport(os)
    private let lock = OSAllocatedUnfairLock()
    #else
    private let lock = NSLock()
    #endif

    init(_ state: State) {
        self.state = state
    }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}
