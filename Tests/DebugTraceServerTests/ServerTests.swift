import DebugTrace
import Foundation
import Testing
@testable import DebugTraceServer

@MainActor
@Suite(.serialized) struct DebugTraceServerTests {
    final class Flag: @unchecked Sendable {
        var value = false
    }

    struct Client {
        let base: URL
        let session: URLSession

        func request(_ method: String, _ path: String, json: String? = nil,
                     token: String? = "secret", headers: [String: String] = [:]) async throws -> (Int, Data, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: path, relativeTo: base)!)
            request.httpMethod = method
            if let json {
                request.httpBody = Data(json.utf8)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await session.data(for: request)
            let http = response as! HTTPURLResponse
            return (http.statusCode, data, http)
        }

        func json(_ method: String, _ path: String, json body: String? = nil, token: String? = "secret",
                  headers: [String: String] = [:]) async throws -> (Int, JSONValue) {
            let (status, data, _) = try await request(method, path, json: body, token: token, headers: headers)
            return (status, try JSONValue.parse(data))
        }
    }

    let exited = Flag()

    func start(_ configure: (DebugSurface) -> Void = { _ in }) async throws -> (DebugTraceServer, Client) {
        let surface = DebugSurface()
        surface.register(.query("position", "player position", parameters: [
            .string("space", "coordinate space", default: "world", choices: ["world", "chunk"]),
        ]) { args in ["x": 1.5, "y": 64, "space": .string(try args.requireString("space"))] as JSONValue })
        surface.register(.command("teleport", "move the player", parameters: [
            .number("x", "x", required: true), .number("z", "z", required: true),
        ]) { args in ["x": .double(try args.requireDouble("x")), "z": .double(try args.requireDouble("z"))] as JSONValue })
        surface.register(.raw("screenshot", kind: .query, "next frame as PNG") { _ in
            .binary(Data([0x89, 0x50, 0x4E, 0x47]), contentType: "image/png", filename: "frame.png")
        })
        let flag = exited
        surface.register(.raw("exit", kind: .command, "leave", destructive: true) { _ in
            try DebugResult.json(["exiting": true]).then { flag.value = true }
        })
        configure(surface)
        let server = DebugTraceServer(surface: surface, configuration: .init(ports: 0...0, binding: .loopback, authentication: .token("secret"), approval: .allowAll))
        let port = try await server.start()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        return (server, Client(base: URL(string: "http://127.0.0.1:\(port)")!, session: URLSession(configuration: configuration)))
    }

    @Test func helpWithoutTheTokenSaysHowToAuthenticateAndNothingAboutTheApp() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        for token in [nil, "wrong"] {
            let (status, help) = try await client.json("GET", "/", token: token)
            #expect(status == 200)
            #expect(help["auth"]?["required"] == true)
            #expect(help["app"] == nil)
            #expect(help["endpoints"] == nil)
            #expect(try await client.json("GET", "/_help?endpoint=position", token: token).1["endpoints"] == nil)
        }
    }

    @Test func helpWithTheTokenIsSelfDescribing() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (status, help) = try await client.json("GET", "/", token: "secret")
        #expect(status == 200)
        #expect(help["auth"]?["required"] == true)
        #expect(help["app"]?["bundleId"] != nil)
        let endpoints = help["endpoints"]?.arrayValue ?? []
        let teleport = try #require(endpoints.first { $0["name"] == "teleport" })
        #expect(teleport["method"] == "POST")
        #expect(teleport["example"]?.stringValue?.contains(#"-d '{"x":0,"z":0}'"#) == true)
        #expect(endpoints.first?["name"]?.stringValue?.hasPrefix("_") == true)

        let (_, one) = try await client.json("GET", "/_help?endpoint=position", token: "secret")
        #expect(one["endpoints"]?.arrayValue?.count == 1)
    }

    /// One process, several modules (Nexus): `GET /` lists what is no module's and each module's
    /// names, `?module=` describes one, and the MCP tool list says whose each tool is.
    @Test func helpGroupsEndpointsByModule() async throws {
        let (server, client) = try await start { surface in
            surface.inModule("hypnos") { surface.register(.query("film", "the film player") { _ in ["ok": true] }) }
            surface.inModule("raven") { surface.register(.query("assistant", "the page assistant") { _ in ["ok": true] }) }
        }
        defer { server.stop() }

        let (_, summary) = try await client.json("GET", "/")
        let names = (summary["endpoints"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(names.contains("position") && !names.contains("film"), "module endpoints stay out of the default listing")
        #expect(summary["modules"]?["hypnos"] == ["film"])
        #expect(summary["modules"]?["raven"] == ["assistant"])
        #expect(summary["modulesNote"]?.stringValue?.contains("?module=") == true)

        let (_, hypnos) = try await client.json("GET", "/?module=hypnos")
        let hypnosEndpoints = hypnos["endpoints"]?.arrayValue ?? []
        #expect(hypnosEndpoints.compactMap { $0["name"]?.stringValue } == ["film"])
        #expect(hypnosEndpoints.first?["module"] == "hypnos")

        let (_, everything) = try await client.json("GET", "/?module=all")
        let all = (everything["endpoints"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(all.contains("film") && all.contains("assistant") && all.contains("position"))

        let (_, one) = try await client.json("GET", "/?endpoint=assistant")
        #expect(one["endpoints"]?.arrayValue?.first?["module"] == "raven")

        let (status, unknown) = try await client.json("GET", "/?module=longwave")
        #expect(status == 404)
        #expect(unknown["error"]?["hint"]?.stringValue?.contains("hypnos, raven") == true)

        let (_, tools) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let film = (tools["result"]?["tools"]?.arrayValue ?? []).first { $0["name"] == "film" }
        #expect(film?["description"]?.stringValue?.hasPrefix("[hypnos] Query") == true)
    }

    /// The Simulator has nobody at the device to tap Allow, so a request over loopback is let in;
    /// a device or a Mac never is, and a request from another machine is not, in the Simulator either.
    @Test func theSimulatorLetsLoopbackIn() {
        let allows = DebugTraceServer.simulatorAutoApproves
        #expect(allows(nil, true, true))
        #expect(allows("allow", true, true))
        #expect(!allows("ask", true, true), "DEBUGTRACE_SIMULATOR_APPROVE=ask brings the prompts back")
        #expect(!allows(nil, false, true), "another machine on the network still asks")
        #expect(!allows(nil, true, false), "a device or a Mac always asks")
        #expect(!allows("allow", true, false), "the variable cannot turn it on outside the Simulator")
    }

    /// A Mac app lets in a caller that proved who it is, in any build configuration, so an agent can
    /// test it unattended; a tokenless server and every device (Debug or Release) still ask.
    @Test func aMacLetsAuthenticatedCallersIn() {
        let allows = DebugTraceServer.macOSAutoApproves
        #expect(allows(nil, true, true))
        #expect(!allows("ask", true, true), "DEBUGTRACE_APPROVE=ask brings the prompts back")
        #expect(!allows(nil, true, false), "a server without a token is open to anyone, so it asks")
        #expect(!allows(nil, false, true), "a device always asks, Debug build or not")
        #expect(!allows("allow", false, true), "the variable cannot turn it on off the Mac")
    }

    @Test func anAppWithoutModulesKeepsItsFullListing() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (_, help) = try await client.json("GET", "/")
        #expect(help["modules"] == nil)
        #expect((help["endpoints"]?.arrayValue ?? []).contains { $0["name"] == "teleport" })
        let (status, _) = try await client.json("GET", "/?module=hypnos")
        #expect(status == 404)
    }

    /// A signed request: the token never travels, each nonce works once, and the proof covers
    /// what was asked, so a copy of it can't be replayed for anything else.
    @Test func aSignedRequestNeedsNoTokenOnTheWireAndWorksOnce() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        func nonce() async throws -> String {
            let (status, reply) = try await client.json("GET", "/_nonce", token: nil)
            #expect(status == 200)
            return try #require(reply["nonce"]?.stringValue)
        }
        func signed(_ method: String, _ target: String, body: String? = nil, nonce: String, token: String = "secret") async throws -> Int {
            let proof = DebugTraceServer.requestProof(token: token, nonce: nonce, method: method, target: target, body: Data((body ?? "").utf8))
            return try await client.request(method, target, json: body, token: nil,
                                            headers: ["Authorization": "DebugTrace-HMAC nonce=\(nonce), mac=\(proof)"]).0
        }
        let first = try await nonce()
        #expect(try await signed("GET", "/_info", nonce: first) == 200)
        #expect(try await signed("GET", "/_info", nonce: first) == 401, "a nonce is spent by its first use")
        #expect(try await signed("GET", "/_info", nonce: try await nonce(), token: "wrong") == 401)
        #expect(try await signed("GET", "/_info", nonce: "ffffffffffffffffffffffffffffffff") == 401, "a nonce the server never issued")
        // The body and the target are covered.
        let n = try await nonce()
        let proof = DebugTraceServer.requestProof(token: "secret", nonce: n, method: "POST", target: "/_call", body: Data(#"{"name":"position"}"#.utf8))
        let tampered = try await client.request("POST", "/_call", json: #"{"name":"exit"}"#, token: nil,
                                                headers: ["Authorization": "DebugTrace-HMAC nonce=\(n), mac=\(proof)"]).0
        #expect(tampered == 401)
        #expect(!exited.value)
        #expect(try await signed("POST", "/_call", body: #"{"name":"position"}"#, nonce: try await nonce()) == 200)
        // The bearer still works, for curl.
        #expect(try await client.json("GET", "/_info", token: "secret").0 == 200)
    }

    @Test func tokenIsRequired() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (missing, body) = try await client.json("GET", "/_info", token: nil)
        #expect(missing == 401)
        #expect(body["error"]?["code"] == "unauthenticated")
        #expect(body["error"]?["hint"] != nil)
        #expect(try await client.json("GET", "/_info", token: "wrong").0 == 401)
        let (ok, info) = try await client.json("GET", "/_info")
        #expect(ok == 200)
        #expect(info["ok"] == true)
        #expect(info["data"]?["app"]?["platform"] == "macOS")
    }

    @Test func queriesTakeValidatedQueryParameters() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (status, body) = try await client.json("GET", "/position?space=chunk")
        #expect(status == 200)
        #expect(body["data"]?["space"] == "chunk")
        let (bad, error) = try await client.json("GET", "/position?spcae=chunk")
        #expect(bad == 400)
        #expect(error["error"]?["hint"]?.stringValue?.contains("did you mean 'space'") == true)
    }

    @Test func commandsNeedPost() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (status, error) = try await client.json("GET", "/teleport?x=1&z=2")
        #expect(status == 405)
        #expect(error["error"]?["hint"]?.stringValue?.contains("-X POST") == true)
        let (ok, body) = try await client.json("POST", "/teleport", json: #"{"x": 10, "z": -4.5}"#)
        #expect(ok == 200)
        #expect(body["data"] == ["x": 10.0, "z": -4.5])
    }

    @Test func unknownEndpointSuggests() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (status, body) = try await client.json("GET", "/postion")
        #expect(status == 404)
        #expect(body["error"]?["details"]?["suggestions"]?[0] == "position")
    }

    @Test func browserOriginatedWritesAreRefused() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (status, _) = try await client.json("POST", "/teleport", json: #"{"x":1,"z":1}"#,
                                                headers: ["Origin": "https://evil.example"])
        #expect(status == 403)
    }

    @Test func binaryResultsAndDeferredActions() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (status, data, response) = try await client.request("GET", "/screenshot")
        #expect(status == 200)
        #expect(response.value(forHTTPHeaderField: "Content-Type") == "image/png")
        #expect(data == Data([0x89, 0x50, 0x4E, 0x47]))

        #expect(!exited.value)
        let (ok, _) = try await client.json("POST", "/exit")
        #expect(ok == 200)
        try await Task.sleep(for: .milliseconds(200))
        #expect(exited.value)
    }

    @Test func mcpSpeaksToolsOverJSON() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (_, initialized) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)
        #expect(initialized["result"]?["protocolVersion"] == "2025-06-18")
        #expect(initialized["result"]?["capabilities"]?["tools"] != nil)

        let (notified, _, _) = try await client.request("POST", "/mcp", json: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(notified == 202)

        let (_, list) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let tools = list["result"]?["tools"]?.arrayValue ?? []
        let teleport = try #require(tools.first { $0["name"] == "teleport" })
        #expect(teleport["annotations"]?["readOnlyHint"] == false)
        #expect(teleport["inputSchema"]?["required"] == ["x", "z"])
        #expect(tools.first { $0["name"] == "exit" }?["annotations"]?["destructiveHint"] == true)

        let (_, called) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"position","arguments":{}}}"#)
        #expect(called["result"]?["isError"] == false)
        #expect(called["result"]?["structuredContent"]?["y"] == 64)

        let (_, failed) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"teleport","arguments":{"x":1}}}"#)
        #expect(failed["result"]?["isError"] == true)
        #expect(failed["result"]?["content"]?[0]?["text"]?.stringValue?.contains("missing required argument") == true)

        let (_, image) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"screenshot"}}"#)
        #expect(image["result"]?["content"]?[0]?["type"] == "image")

        let (_, unknown) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":6,"method":"resources/list"}"#)
        #expect(unknown["error"]?["code"] == -32601)
    }

    /// A surface that is an app's own tool list: its own name and
    /// instructions, and none of the debug built-ins added behind its back.
    @Test func aToolSurfaceSaysWhatItIs() async throws {
        let surface = DebugSurface(includeBuiltins: false)
        surface.register(.query("page", "the page") { _ in ["title": "Home"] as JSONValue })
        let server = DebugTraceServer(surface: surface, configuration: .init(
            ports: 0...0, binding: .loopback, authentication: .token("secret"), approval: .allowAll,
            addsDiagnostics: false, mcpServerName: "browser", mcpInstructions: "Start with page."))
        let port = try await server.start()
        defer { server.stop() }
        let client = Client(base: URL(string: "http://127.0.0.1:\(port)")!, session: URLSession(configuration: .ephemeral))
        let (_, initialized) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)
        #expect(initialized["result"]?["serverInfo"]?["name"] == "browser")
        #expect(initialized["result"]?["instructions"] == "Start with page.")
        let (_, list) = try await client.json("POST", "/mcp", json: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        #expect(list["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["page"])
    }

    @Test func tracesAreDownloadable() async throws {
        let (server, client) = try await start()
        defer { server.stop() }
        let (status, reply) = try await client.json("POST", "/_trace", json: #"{"note":"from test","logMinutes":1}"#)
        #expect(status == 200)
        let download = try #require(reply["data"]?["download"]?.stringValue)
        let (ok, data, response) = try await client.request("GET", download)
        #expect(ok == 200)
        #expect(response.value(forHTTPHeaderField: "Content-Type") == "application/zip")
        #expect(data.prefix(2) == Data("PK".utf8))
    }

    @Test func responsesAreRedacted() async throws {
        let surface = DebugSurface(includeBuiltins: false)
        surface.register(.query("config", "config") { _ in ["server": "https://u:pw@host/x", "apiKey": "k"] as JSONValue })
        let server = DebugTraceServer(surface: surface, configuration: .init(ports: 0...0, binding: .loopback, authentication: .none, approval: .allowAll))
        let port = try await server.start()
        defer { server.stop() }
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/config")!)
        let body = try JSONValue.parse(data)
        #expect(body["data"] == ["server": "https://<redacted>@host/x", "apiKey": "<redacted>"])
    }

    @Test func parserHandlesSplitBodiesAndPercentEncoding() {
        let head = "POST /a%20b?x=1%202&flag HTTP/1.1\r\nHost: h\r\nContent-Length: 4\r\n\r\n"
        guard case .needMore = HTTPParser.parse(Data((head + "ab").utf8), maxBodyBytes: 100) else {
            Issue.record("partial body parsed as complete")
            return
        }
        guard case .complete(let request) = HTTPParser.parse(Data((head + "abcd").utf8), maxBodyBytes: 100) else {
            Issue.record("complete request not parsed")
            return
        }
        #expect(request.path == "/a b")
        #expect(request.query == ["x": "1 2", "flag": ""])
        #expect(request.body == Data("abcd".utf8))
        guard case .invalid(let status, _) = HTTPParser.parse(Data((head + "abcd").utf8), maxBodyBytes: 2) else {
            Issue.record("oversized body accepted")
            return
        }
        #expect(status == 413)
    }

    @Test func queryDecodesPlusAsSpaceButKeepsEncodedPlus() {
        let raw = "GET /say?text=hello+world&sum=1%2B1&name+x=a HTTP/1.1\r\nHost: h\r\n\r\n"
        guard case .complete(let request) = HTTPParser.parse(Data(raw.utf8), maxBodyBytes: 100) else {
            Issue.record("request not parsed")
            return
        }
        #expect(request.query == ["text": "hello world", "sum": "1+1", "name x": "a"])
    }
}

@MainActor @Suite struct PortSearchTests {
    @Test func aTakenPortMovesToTheNextAndAFullRangeFailsWithAHint() async throws {
        let first = DebugTraceServer(surface: DebugSurface(), configuration: .init(ports: 0...0, binding: .loopback, authentication: .none, approval: .allowAll))
        let taken = try await first.start()
        defer { first.stop() }

        // The ports next to a fresh one are often held by client connections
        // (ephemeral ports run sequentially), so only "somewhere later in the
        // range" is guaranteed.
        let second = DebugTraceServer(surface: DebugSurface(), configuration: .init(ports: taken...(taken + 20), binding: .loopback, authentication: .none, approval: .allowAll))
        let moved = try await second.start()
        defer { second.stop() }
        #expect(moved > taken)

        let third = DebugTraceServer(surface: DebugSurface(), configuration: .init(ports: taken...taken, binding: .loopback, authentication: .none, approval: .allowAll))
        do {
            _ = try await third.start()
            third.stop()
            Issue.record("a third server bound a taken port")
        } catch let error as DebugError {
            #expect(error.code == .unavailable)
            #expect(error.hint?.contains("bas --mcp") == true)
        }
        #expect(!third.isRunning)
    }
}
