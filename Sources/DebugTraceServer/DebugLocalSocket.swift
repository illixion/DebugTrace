#if os(macOS)
import Darwin
import os
import DebugTrace
import Foundation

/// The `.local` binding's listener: a Unix domain socket in a directory only this user can enter,
/// so a Mac app can be debugged from its own Mac with no network port, no Local Network or firewall
/// prompt and no Bonjour record.
///
/// Network.framework can connect to a Unix endpoint but not listen on one (an `NWListener` given
/// `requiredLocalEndpoint = .unix(path:)` quietly binds a TCP port instead), so this is a plain
/// BSD socket with a dispatch source for `accept` and a `DispatchIO` per connection.
///
/// Beside the socket `<pid>-<n>.sock` sits `<pid>-<n>.json`, which says which app and build
/// serves it. Clients list the directory to find apps, so listing sends no request to any of them
/// (`debugtrace-mcp`, the Apparition Store). Both files go when the server stops; a crashed app's
/// are swept by the next server to start, and clients skip any whose pid is gone.
///
/// A sandboxed app may bind a socket only inside its container, even where a file exception lets
/// it write (`com.apple.security.temporary-exception.files.home-relative-path.read-write` for
/// `/.local/state/debugtrace/sockets/`, which it needs for the record). So when the bind is
/// refused there, the socket goes in the container's temporary directory and `<pid>-<n>.sock` is a
/// symlink to it: clients still connect to the name beside the record, and the kernel follows the link.
final class DebugLocalSocketListener: @unchecked Sendable {
    /// `~/.local/state/debugtrace/sockets`, from the account's real home (a sandboxed app's
    /// `NSHomeDirectory()` is its container). `DEBUGTRACE_SOCKET_DIR` overrides it, for tests.
    nonisolated static func directory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let configured = environment["DEBUGTRACE_SOCKET_DIR"], !configured.isEmpty { return configured }
        var home = environment["HOME"] ?? NSHomeDirectory()
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir { home = String(cString: dir) }
        return (home as NSString).appendingPathComponent(".local/state/debugtrace/sockets")
    }

    /// The longest path a `sockaddr_un` holds, without its terminating NUL.
    nonisolated static let maxPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    private static let serial = OSAllocatedUnfairLock(initialState: 0)

    /// The socket's name beside its record: the socket itself, or a symlink to it.
    let path: String
    let infoPath: String
    /// Where the socket is bound: `path`, or inside a sandboxed app's container.
    let boundPath: String
    private let fd: Int32
    private let source: DispatchSourceRead

    /// Binds `<directory>/<pid>-<n>.sock`, writes its `.json` beside it and starts accepting.
    /// `info` is what the `.json` holds (pid and socket path are added).
    ///
    /// `containerDirectory` is where the socket goes when binding at `path` is refused (EPERM, the
    /// sandbox): the container's temporary directory for a sandboxed app, nil otherwise. Tests
    /// pass `alwaysInContainer` to take that route unsandboxed.
    init(directory: String, info: [String: JSONValue], queue: DispatchQueue,
         containerDirectory: String? = DebugLocalSocketListener.sandboxContainerDirectory(),
         alwaysInContainer: Bool = false,
         accept: @escaping @Sendable (DebugLocalSocketConnection) -> Void) throws {
        let pid = getpid()
        let n = Self.serial.withLock { value in value += 1; return value }
        let base = (directory as NSString).appendingPathComponent("\(pid)-\(n)")
        path = base + ".sock"
        infoPath = base + ".json"
        guard path.utf8.count <= Self.maxPathBytes else {
            throw DebugError(.unavailable, "the local socket's path is \(path.utf8.count) bytes, more than a Unix socket takes (\(Self.maxPathBytes))",
                             hint: "set DEBUGTRACE_SOCKET_DIR to a shorter directory, or use binding .loopback")
        }
        try Self.prepare(directory)
        Self.sweep(directory)
        if let containerDirectory { Self.sweep(containerDirectory, prefix: "debugtrace-") }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.failure("socket") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        unlink(path) // a leftover at this exact name can only be an earlier server of this pid
        var boundPath = path
        var refused = alwaysInContainer ? EPERM : Self.bind(fd, to: path)
        if refused == EPERM, let containerDirectory {
            let inside = (containerDirectory as NSString).appendingPathComponent("debugtrace-\(pid)-\(n).sock")
            if inside.utf8.count <= Self.maxPathBytes {
                unlink(inside)
                refused = Self.bind(fd, to: inside)
                if refused == 0 {
                    boundPath = inside
                    guard symlink(inside, path) == 0 else {
                        let error = Self.failure("symlink"); close(fd); unlink(inside); throw error
                    }
                }
            }
        }
        guard refused == 0 else {
            errno = refused
            let error = Self.failure("bind"); close(fd); throw error
        }
        self.boundPath = boundPath
        // The directory is already 0700; the socket is the user's alone too.
        chmod(boundPath, 0o600)
        guard listen(fd, 16) == 0 else { let error = Self.failure("listen"); close(fd); Self.remove(path, boundPath); throw error }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.fd = fd

        var record = info
        record["pid"] = .int(Int(pid))
        record["socket"] = .string(path)
        do {
            try Self.writePrivately(JSONValue.object(record).serialized(pretty: true), to: infoPath)
        } catch {
            close(fd)
            Self.remove(path, boundPath)
            throw error
        }

        let uid = geteuid()
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            while true {
                let client = Darwin.accept(fd, nil, nil)
                guard client >= 0 else { return }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                // A reply written to a client that hung up must not raise SIGPIPE and kill the app.
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                // The file mode already keeps other users out; check the peer anyway.
                var peerUID = uid_t.max, peerGID = gid_t.max
                guard getpeereid(client, &peerUID, &peerGID) == 0, peerUID == uid else { close(client); continue }
                accept(DebugLocalSocketConnection(fd: client, queue: queue))
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    /// Stops accepting and removes the socket and its record. Connections already open finish.
    func cancel() {
        source.cancel()
        Self.remove(path, boundPath)
        unlink(infoPath)
    }

    private static func remove(_ path: String, _ boundPath: String) {
        unlink(path)
        if boundPath != path { unlink(boundPath) }
    }

    /// Binds `fd` to `path`; 0, or the errno it failed with.
    private static func bind(_ fd: Int32, to path: String) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        return result == 0 ? 0 : errno
    }

    /// A sandboxed app's temporary directory, inside its container (the only place it may bind a
    /// socket); nil for an app that isn't sandboxed.
    nonisolated static func sandboxContainerDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard environment["APP_SANDBOX_CONTAINER_ID"] != nil else { return nil }
        return NSTemporaryDirectory()
    }

    private static func failure(_ call: String) -> DebugError {
        DebugError(.unavailable, "\(call) failed for the local socket: \(String(cString: strerror(errno)))",
                   hint: "check that ~/.local/state/debugtrace/sockets is writable (a sandboxed app can't write there), or use binding .loopback")
    }

    /// Creates the directory (and its parents) and keeps it the user's alone.
    private static func prepare(_ directory: String) throws {
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw DebugError(.unavailable, "can't create the local socket directory: \(error.localizedDescription)",
                             hint: "a sandboxed app can't write to ~/.local/state; use binding .loopback")
        }
        chmod(directory, 0o700)
    }

    /// Removes sockets and records left by processes that are gone (an app that crashed or was
    /// killed never ran `cancel()`).
    private static func sweep(_ directory: String, prefix: String = "") {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for name in names where name.hasPrefix(prefix) && (name.hasSuffix(".sock") || name.hasSuffix(".json")) {
            let stem = name.dropFirst(prefix.count)
            guard let dash = stem.firstIndex(of: "-"), let pid = pid_t(stem[..<dash]), pid > 0 else { continue }
            if kill(pid, 0) != 0, errno == ESRCH {
                unlink((directory as NSString).appendingPathComponent(name))
            }
        }
    }

    /// Writes `data` readable by this user only, replacing `path` in one step.
    private static func writePrivately(_ data: Data, to path: String) throws {
        let temporary = path + ".tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("open") }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard written == data.count, rename(temporary, path) == 0 else {
            unlink(temporary)
            throw failure("write")
        }
    }
}

/// One accepted connection on the local socket: what the server needs of an `NWConnection`.
final class DebugLocalSocketConnection: DebugServerConnection, @unchecked Sendable {
    private let channel: DispatchIO
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var ended = false
    private var waiting: (@Sendable (Data?, Bool) -> Void)?

    init(fd: Int32, queue: DispatchQueue) {
        channel = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue, cleanupHandler: { _ in close(fd) })
        channel.setLimit(lowWater: 1)
        // One read for the connection's life, handing on whatever arrives. It holds the
        // connection until the peer hangs up or `cancel()` closes the channel.
        channel.read(offset: 0, length: Int.max, queue: queue) { done, data, _ in
            self.deliver(data.flatMap { $0.isEmpty ? nil : Data($0) }, done: done)
        }
    }

    private func deliver(_ data: Data?, done: Bool) {
        lock.lock()
        if let data { chunks.append(data) }
        if done { ended = true }
        guard let completion = waiting, !chunks.isEmpty || ended else { return lock.unlock() }
        waiting = nil
        let next = chunks.isEmpty ? nil : chunks.removeFirst()
        lock.unlock()
        completion(next, next == nil)
    }

    func receiveChunk(_ completion: @escaping @Sendable (Data?, Bool) -> Void) {
        lock.lock()
        if !chunks.isEmpty {
            let next = chunks.removeFirst()
            lock.unlock()
            return completion(next, false)
        }
        if ended {
            lock.unlock()
            return completion(nil, true)
        }
        waiting = completion
        lock.unlock()
    }

    func sendAndClose(_ data: Data, completion: @escaping @Sendable () -> Void) {
        let payload = data.withUnsafeBytes { DispatchData(bytes: $0) }
        let channel = channel
        channel.write(offset: 0, data: payload, queue: DispatchQueue.global()) { done, _, _ in
            guard done else { return }
            channel.close(flags: .stop)
            completion()
        }
    }

    func cancel() {
        channel.close(flags: .stop)
    }

    var origin: HTTPRequest.Origin { .localSocket }
}
#endif
