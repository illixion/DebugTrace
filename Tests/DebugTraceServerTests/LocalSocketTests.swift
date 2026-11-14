#if os(macOS)
import DebugTrace
import Foundation
import Testing
@testable import DebugTraceServer

/// The `.local` binding: a Mac app served over a Unix socket, with no network port.
@MainActor
@Suite(.serialized) struct LocalSocketTests {
    /// One HTTP/1.1 exchange over the socket, read to the end (the server closes after replying).
    nonisolated static func exchange(_ path: String, _ method: String, _ target: String, body: Data = Data(),
                                     token: String? = "secret") async throws -> (status: Int, headers: String, body: Data) {
        try await Task.detached {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            withUnsafeMutableBytes(of: &address.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard connected == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var head = "\(method) \(target) HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(body.count)\r\nX-DebugTrace-Client: test\r\n"
            if let token { head += "Authorization: Bearer \(token)\r\n" }
            if !body.isEmpty { head += "Content-Type: application/json\r\n" }
            let request = Data((head + "\r\n").utf8) + body
            _ = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            var reply = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                reply.append(buffer, count: n)
            }
            guard let split = reply.range(of: Data("\r\n\r\n".utf8)) else { throw POSIXError(.EBADMSG) }
            let headers = String(decoding: reply[..<split.lowerBound], as: UTF8.self)
            let status = Int(headers.split(separator: " ").dropFirst().first ?? "") ?? 0
            return (status, headers, Data(reply[split.upperBound...]))
        }.value
    }

    let directory: String = {
        // Short: a socket path is limited to 103 bytes.
        let path = "/tmp/dt-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }()

    func start(_ configure: (DebugSurface) -> Void = { _ in }) async throws -> DebugTraceServer {
        let surface = DebugSurface()
        surface.register(.query("position", "player position") { _ in ["x": 1.5] as JSONValue })
        // Bigger than a socket buffer, so the reply is written in pieces.
        surface.register(.raw("blob", kind: .query, "a large reply") { _ in
            .binary(Data(repeating: 0xAB, count: 3 << 20), contentType: "application/octet-stream", filename: "blob.bin")
        })
        configure(surface)
        let server = DebugTraceServer(surface: surface, configuration: .init(
            ports: 0...0, binding: .local, authentication: .token("secret"), approval: .allowAll, approvalSound: false))
        server.localSocketDirectory = directory
        try await server.start()
        return server
    }

    @Test func servesOverTheSocketWithNoPort() async throws {
        let server = try await start()
        defer { server.stop() }
        let path = try #require(server.socketPath)
        #expect(server.port == nil)
        #expect(server.isRunning)
        #expect(path.hasPrefix(directory + "/\(getpid())-") && path.hasSuffix(".sock"))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let (status, _, body) = try await Self.exchange(path, "GET", "/position")
        #expect(status == 200)
        #expect(try JSONValue.parse(body)["data"]?["x"] == 1.5)
    }

    @Test func theTokenIsStillRequired() async throws {
        let server = try await start()
        defer { server.stop() }
        let path = try #require(server.socketPath)
        #expect(try await Self.exchange(path, "GET", "/position", token: nil).status == 401)
        #expect(try await Self.exchange(path, "GET", "/position", token: "wrong").status == 401)
    }

    @Test func theRecordBesideTheSocketNamesTheApp() async throws {
        let server = try await start()
        let path = try #require(server.socketPath)
        let infoPath = String(path.dropLast(".sock".count)) + ".json"
        let record = try JSONValue.parse(Data(contentsOf: URL(fileURLWithPath: infoPath)))
        #expect(record["pid"] == .int(Int(getpid())))
        #expect(record["socket"] == .string(path))
        #expect(record["tokenRequired"] == true)
        #expect(record["bundleId"]?.stringValue?.isEmpty == false)
        let mode = try FileManager.default.attributesOfItem(atPath: infoPath)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(!FileManager.default.fileExists(atPath: infoPath))
        #expect(!server.isRunning)
    }

    /// A sandboxed app may bind only inside its container: the socket goes there, and the name
    /// beside the record is a symlink that clients connect through unchanged.
    @Test func aSocketInTheContainerIsReachedThroughALinkBesideTheRecord() async throws {
        let container = "/tmp/dtc-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: container) }
        let listener = try DebugLocalSocketListener(directory: directory, info: [:], queue: .main,
                                                    containerDirectory: container, alwaysInContainer: true) { connection in
            connection.sendAndClose(Data("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n".utf8)) {}
        }
        #expect(listener.boundPath.hasPrefix(container + "/debugtrace-\(getpid())-"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: listener.path) == listener.boundPath)
        #expect(try await Self.exchange(listener.path, "GET", "/").status == 204)

        listener.cancel()
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: listener.path)) == nil)
        #expect(!FileManager.default.fileExists(atPath: listener.boundPath))
        #expect(!FileManager.default.fileExists(atPath: listener.infoPath))
    }

    @Test func largeRepliesArriveWhole() async throws {
        let server = try await start()
        defer { server.stop() }
        let (status, headers, body) = try await Self.exchange(try #require(server.socketPath), "GET", "/blob")
        #expect(status == 200)
        #expect(headers.lowercased().contains("content-type: application/octet-stream"))
        #expect(body.count == 3 << 20)
        #expect(body.allSatisfy { $0 == 0xAB })
    }

    @Test func commandsAndHelpWork() async throws {
        let server = try await start { surface in
            surface.register(.command("teleport", "move", parameters: [.number("x", "x", required: true)]) { args in
                ["x": .double(try args.requireDouble("x"))] as JSONValue
            })
        }
        defer { server.stop() }
        let path = try #require(server.socketPath)
        let (status, _, body) = try await Self.exchange(path, "POST", "/_call", body: Data(#"{"name":"teleport","arguments":{"x":4}}"#.utf8))
        #expect(status == 200)
        #expect(try JSONValue.parse(body)["data"]?["x"] == 4)

        let help = try JSONValue.parse(try await Self.exchange(path, "GET", "/").body)
        #expect(help["unixSocket"] == .string(path))
        #expect(help["baseUrl"] == "http://localhost")
        #expect(help["endpoints"]?.arrayValue?.first?["example"]?.stringValue?.contains("--unix-socket '\(path)'") == true)
    }

    @Test func leftoversOfDeadProcessesAreSwept() async throws {
        // A pid no process has (pid_max is far below this).
        let stale = directory + "/99999999-1"
        FileManager.default.createFile(atPath: stale + ".json", contents: Data("{}".utf8))
        FileManager.default.createFile(atPath: stale + ".sock", contents: Data())
        let server = try await start()
        defer { server.stop() }
        #expect(!FileManager.default.fileExists(atPath: stale + ".json"))
        #expect(!FileManager.default.fileExists(atPath: stale + ".sock"))
    }

    @Test func twoServersInOneProcessGetTwoSockets() async throws {
        let first = try await start()
        let second = try await start()
        defer { first.stop(); second.stop() }
        #expect(first.socketPath != second.socketPath)
        #expect(try await Self.exchange(try #require(second.socketPath), "GET", "/position").status == 200)
    }

    @Test func aLaunchCanWidenLocalToTheNetwork() {
        #expect(DebugTraceServer.listeners(for: .local, override: nil) == (true, .none))
        #expect(DebugTraceServer.listeners(for: .local, override: "network") == (true, .network))
        #expect(DebugTraceServer.listeners(for: .local, override: "Loopback") == (true, .loopback))
        #expect(DebugTraceServer.listeners(for: .local, override: "bogus") == (true, .none))
        // An app that chose its binding keeps it.
        #expect(DebugTraceServer.listeners(for: .loopback, override: "network") == (false, .loopback))
        #expect(DebugTraceServer.listeners(for: .none, override: "network") == (false, .none))
        #expect(DebugTraceServer.Binding.platformDefault == .local)
        #expect(DebugTraceServer.Configuration().binding == .local)
    }

    @Test func screenCaptureOptOutCoversTheSocket() {
        #expect(DebugTraceServer.screenCaptureOptOut(environment: "allow", binding: .none, macOS: true, overLocalSocket: true))
        #expect(!DebugTraceServer.screenCaptureOptOut(environment: "allow", binding: .network, macOS: true, overLocalSocket: false))
        #expect(!DebugTraceServer.screenCaptureOptOut(environment: nil, binding: .none, macOS: true, overLocalSocket: true))
    }
}
#endif
