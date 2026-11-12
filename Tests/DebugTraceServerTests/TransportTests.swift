import DebugTrace
import Foundation
import Network
import Testing
@testable import DebugTraceServer

/// An app-supplied listener with its own authentication, and approvals kept
/// under the credential it proves instead of the name a request gives.
@MainActor
@Suite(.serialized) struct TransportTests {
    final class Asked: @unchecked Sendable {
        var clients: [String] = []
        var purposes: [DebugApprovalRequest.Purpose] = []
    }

    /// Stands in for TLS with a pre-shared key: the opening message is one
    /// length byte and that many bytes naming a credential. "bad" is refused,
    /// "enrolled-…" was approved when it was enrolled.
    static func transport(ports: ClosedRange<UInt16> = 0...0) -> DebugTraceServer.Transport {
        DebugTraceServer.Transport(name: "test", ports: ports, parameters: {
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            return parameters
        }, authenticate: { connection in
            guard let length = await read(connection, 1)?.first,
                  let raw = await read(connection, Int(length)) else { return nil }
            let id = String(decoding: raw, as: UTF8.self)
            guard id != "bad" else { return nil }
            return DebugTraceServer.Client(id: id, name: "Paired Mac", approved: id.hasPrefix("enrolled"))
        })
    }

    static func read(_ connection: NWConnection, _ count: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                continuation.resume(returning: data?.count == count ? data : nil)
            }
        }
    }

    func serve(_ approval: DebugApproval = .allowAll, binding: DebugTraceServer.Binding = .loopback,
               surface: DebugSurface = DebugSurface()) async throws -> DebugTraceServer {
        let server = DebugTraceServer(surface: surface, configuration: .init(
            ports: 0...0, binding: binding, authentication: .token("secret"), approval: approval,
            approvalTimeout: .seconds(5), approvalSound: false, transports: [Self.transport()]))
        try await server.start()
        return server
    }

    /// One request over the transport: the opening message, then HTTP. Nil
    /// when the server closed the connection without answering.
    func request(_ server: DebugTraceServer, credential: String, _ method: String = "GET", _ path: String = "/_info",
                 headers: [String: String] = [:]) async throws -> (status: Int, json: JSONValue)? {
        let port = try #require(server.transportPorts["test"])
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        defer { connection.cancel() }
        connection.start(queue: .global())
        var message = Data([UInt8(credential.utf8.count)]) + Data(credential.utf8)
        var head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        message.append(Data((head + "\r\n").utf8))
        connection.send(content: message, completion: .contentProcessed { _ in })
        var reply = Data()
        while true {
            let (data, done): (Data?, Bool) = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    continuation.resume(returning: (data, isComplete || error != nil))
                }
            }
            if let data { reply.append(data) }
            if done { break }
        }
        guard let split = reply.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let statusLine = String(decoding: reply[..<split.lowerBound], as: UTF8.self).split(separator: "\r\n").first ?? ""
        let status = Int(statusLine.split(separator: " ").dropFirst().first ?? "") ?? 0
        return (status, try JSONValue.parse(reply[split.upperBound...]))
    }

    @Test func aTransportClientNeedsNoTokenAndAnUnprovenOneGetsNoAnswer() async throws {
        let server = try await serve()
        defer { server.stop() }
        // No Authorization header: the transport's own check stands in for the token.
        let reply = try #require(try await request(server, credential: "enrolled-1"))
        #expect(reply.status == 200)
        #expect(reply.json["ok"] == true)
        // Help shows the app to it too, where a tokenless plain request gets only how to authenticate.
        let help = try #require(try await request(server, credential: "enrolled-1", "GET", "/"))
        #expect(help.json["endpoints"] != nil)
        #expect(try await request(server, credential: "bad") == nil)
        // The plain listener beside it still wants the token.
        let plain = URL(string: "http://127.0.0.1:\(try #require(server.port))/_info")!
        let (_, response) = try await URLSession.shared.data(from: plain)
        #expect((response as? HTTPURLResponse)?.statusCode == 401)
    }

    @Test func withNoPlainBindingOnlyTheTransportListens() async throws {
        let server = try await serve(binding: .none)
        defer { server.stop() }
        #expect(server.port == nil)
        #expect(server.isRunning)
        let port = try #require(server.transportPorts["test"])
        #expect(try await server.start() == port)
        #expect(try await request(server, credential: "enrolled-1")?.status == 200)
        server.stop()
        #expect(!server.isRunning)
        #expect(server.transportPorts.isEmpty)

        let nothing = DebugTraceServer(surface: DebugSurface(), configuration: .init(ports: 0...0, binding: .none))
        await #expect(throws: DebugError.self) { try await nothing.start() }
    }

    @Test func approvalFollowsTheCredentialNotTheNameARequestGives() async throws {
        let asked = Asked()
        let server = try await serve(.custom { request in
            asked.clients.append(request.client)
            return .allowOnce
        })
        defer { server.stop() }
        // The prompt names the client as it was enrolled, whatever the request calls itself.
        let spoofed = ["X-DebugTrace-Client": "Somebody Else"]
        #expect(try await request(server, credential: "one", headers: spoofed)?.status == 200)
        #expect(try await request(server, credential: "one")?.status == 200)
        #expect(asked.clients == ["Paired Mac"])
        // A second credential with the same name is a different client.
        #expect(try await request(server, credential: "two")?.status == 200)
        #expect(asked.clients == ["Paired Mac", "Paired Mac"])
        // One whose enrollment allowed debug access is never asked for it.
        #expect(try await request(server, credential: "enrolled-3")?.status == 200)
        #expect(asked.clients.count == 2)
    }

    @Test func aDeclineStaysWithItsCredential() async throws {
        var answers: [DebugApprovalDecision] = [.deny, .allowOnce]
        let server = try await serve(.custom { _ in answers.removeFirst() })
        defer { server.stop() }
        #expect(try await request(server, credential: "one")?.status == 403)
        #expect(try await request(server, credential: "two")?.status == 200)
        #expect(try await request(server, credential: "one")?.status == 403)
    }

    @Test func enrollmentCoversAccessOnlyAndWindowsAreKeptPerCredential() async {
        let defaults = UserDefaults(suiteName: "DebugTraceTransportTests-\(UUID().uuidString)")!
        let asked = Asked()
        var answers: [DebugApprovalDecision] = [.allowForAWhile, .deny]
        let approvals = DebugApprovals(mode: .custom { request in
            asked.purposes.append(request.purpose)
            return answers.removeFirst()
        }, defaults: defaults, build: "abc1234")
        func allowed(_ credential: String, _ purpose: DebugApprovalRequest.Purpose) async -> DebugApprovals.Answer {
            await approvals.allowed("Paired Mac", credential: credential, enrolled: true, appName: "App",
                                    purpose: purpose, timeout: .seconds(1))
        }
        #expect(await allowed("one", .access) == .allowed)
        #expect(asked.purposes.isEmpty)
        // Code changes still ask, and "for 15 minutes" covers that credential alone.
        #expect(await allowed("one", .codePatching) == .allowed)
        #expect(await allowed("one", .codePatching) == .allowed)
        #expect(await allowed("two", .codePatching) == .declined)
        #expect(asked.purposes == [.codePatching, .codePatching])
        // A plain client that calls itself the same thing gets nothing from either.
        #expect(DebugApprovals.identity(name: "Paired Mac", credential: nil)
                != DebugApprovals.identity(name: "Paired Mac", credential: "one"))
        #expect(DebugApprovals.clientName(header: "\u{1}credential:one", userAgent: nil) == "credential:one")
    }

    @Test func aReloadKeepsThePortAndKeepsServing() async throws {
        let server = try await serve()
        defer { server.stop() }
        let port = try #require(server.transportPorts["test"])
        await server.reloadTransports()
        #expect(server.transportPorts["test"] == port)
        #expect(try await request(server, credential: "enrolled-1")?.status == 200)
    }

    @Test func startMakesTheSharedServerAndStopForgetsIt() async throws {
        let configuration = DebugTraceServer.Configuration(
            ports: 0...0, binding: .none, authentication: .none, approval: .allowAll, approvalSound: false,
            transports: [Self.transport()])
        let first = try await DebugTraceServer.start(configuration: configuration, surface: DebugSurface())
        #expect(DebugTraceServer.shared === first)
        #expect(first.isRunning)
        // Starting again replaces it.
        let second = try await DebugTraceServer.start(configuration: configuration, surface: DebugSurface())
        #expect(DebugTraceServer.shared === second)
        #expect(!first.isRunning)
        DebugTraceServer.stopShared()
        #expect(DebugTraceServer.shared == nil)
        #expect(!second.isRunning)
        // A start that fails leaves nothing behind.
        await #expect(throws: DebugError.self) {
            try await DebugTraceServer.start(configuration: .init(ports: 0...0, binding: .none), surface: DebugSurface())
        }
        #expect(DebugTraceServer.shared == nil)
    }

    @Test func forgettingRememberedClientsAsksAgain() async {
        let defaults = UserDefaults(suiteName: "DebugTraceTransportTests-\(UUID().uuidString)")!
        let asked = Asked()
        let mode = DebugApproval.custom { request in asked.clients.append(request.client); return .allowForBuild }
        #expect(await DebugApprovals(mode: mode, defaults: defaults, build: "abc1234")
            .allowed("Agent", appName: "App", timeout: .seconds(1)) == .allowed)
        #expect(await DebugApprovals(mode: mode, defaults: defaults, build: "abc1234")
            .allowed("Agent", appName: "App", timeout: .seconds(1)) == .allowed)
        #expect(asked.clients.count == 1)
        // A new password: what was allowed for the old one is asked again.
        DebugTraceServer.forgetRememberedClients(defaults: defaults)
        #expect(await DebugApprovals(mode: mode, defaults: defaults, build: "abc1234")
            .allowed("Agent", appName: "App", timeout: .seconds(1)) == .allowed)
        #expect(asked.clients.count == 2)
    }

    @Test func screenCaptureIsRefusedInReleasePrivacy() {
        #expect(DebugTraceServer.screenCaptureRefusal(privacy: .development) == nil)
        #expect(DebugTraceServer.screenCaptureRefusal(privacy: .release)?.code == .forbidden)
    }
}
