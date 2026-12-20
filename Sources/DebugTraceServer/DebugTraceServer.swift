import DebugTrace
import Foundation
import CryptoKit
import Network
import os

/// Serves a `DebugSurface` over HTTP, to `curl` and to MCP clients.
///
/// Replaces RAVEEngine's `RAVEDebugServer`. What changed, and why — the main
/// client is now a language model:
///
/// - **Self-describing.** `GET /` returns every endpoint with its parameter
///   types, defaults, ranges and a ready-to-run `curl` line, so a model needs
///   no prior knowledge of the app.
/// - **One envelope.** Every JSON reply is `{ok: true, endpoint, data}` or
///   `{ok: false, error: {code, message, hint}}`, whatever the app.
/// - **Validated arguments.** An unknown or mistyped argument is a 400 with a
///   "did you mean", not a silently ignored query key.
/// - **MCP.** `POST /mcp` speaks the streamable-HTTP transport with JSON
///   replies: `claude mcp add --transport http <name> http://<device>:<port>/mcp`
///   gives an agent every endpoint as a tool.
/// - **Reads vs writes.** Queries answer GET; commands need POST.
/// - **Auth.** A bearer token when the build carries one (build-and-sign
///   embeds a per-build token; the store's ledger has it). Requests carrying
///   an `Origin` header on anything but GET are refused, so a web page can't
///   drive commands through the browser.
///
/// Binding a listener triggers the Local Network privacy prompt: the host app
/// needs `NSLocalNetworkUsageDescription`, or it hears nothing. build-and-sign
/// adds that key, and `NSBonjourServices` for the advertisement, to the
/// Info.plist of the dev builds it signs, so an app's own plist (and with it
/// the App Store build) never has to carry them.
///
/// **When it runs.** `startIfRequested()` starts it in a development build
/// that build-and-sign signed (its credential carries a `CommandToken`), on
/// every launch, so a client can attach to an app that is already running.
/// It also starts for an explicit `DEBUGTRACE_SERVER=1`. An App Store or
/// TestFlight build is `release` and has no credential, so it never listens
/// and never shows the Local Network prompt.
@MainActor
public final class DebugTraceServer {
    public enum Binding: Sendable {
        /// Only this device. On iOS other apps can reach it too, which is why
        /// loopback is not exempt from the token.
        case loopback
        /// Wi-Fi, Ethernet and VPN interfaces (Tailscale); never cellular.
        case network
        /// No plain-HTTP listener at all: the server answers only on its
        /// `transports`. For an app whose clients must come in encrypted.
        case none
        /// macOS only: this Mac's own processes, over a Unix domain socket in
        /// `~/.local/state/debugtrace/sockets` that only this user can open. No
        /// network port, so no Local Network or firewall prompt and no Bonjour
        /// record; `debugtrace-mcp` and the Apparition Store find it by listing
        /// that directory. The default on macOS (`platformDefault`). A launch can
        /// add a TCP listener for another Mac with `DEBUGTRACE_BINDING=network`
        /// (or `loopback`) in the environment, or the `DebugTraceBinding`
        /// user default (`defaults write <bundle id> DebugTraceBinding network`).
        /// Elsewhere `start()` refuses it.
        case local

        /// `.local` on macOS, `.network` everywhere else: a Mac app is debugged
        /// from its own Mac unless asked otherwise, a device from the Mac beside it.
        public static var platformDefault: Binding {
            #if os(macOS)
            .local
            #else
            .network
            #endif
        }
    }

    /// The `.local` binding widened by a launch (`DEBUGTRACE_BINDING`, else the
    /// `DebugTraceBinding` user default): whether to serve the Unix socket, and
    /// which TCP listener to open beside it. Other bindings ignore the override.
    nonisolated static func listeners(for binding: Binding, override: String?) -> (localSocket: Bool, tcp: Binding) {
        guard binding == .local else { return (false, binding) }
        switch override?.lowercased() {
        case "network": return (true, .network)
        case "loopback": return (true, .loopback)
        default: return (true, .none)
        }
    }

    /// Who is calling, as a `Transport` established it: the holder of one
    /// credential (a paired computer), not a name the request chose for
    /// itself. Approval is tied to `id`.
    public struct Client: Sendable, Equatable {
        /// Names the credential. Stable for as long as the credential exists.
        public var id: String
        /// What the person at the device called this client, or agreed to
        /// when they enrolled it. Shown in prompts.
        public var name: String
        /// The enrollment itself allowed debug access (the person compared a
        /// code and tapped Allow), so "Allow debug access?" is not asked
        /// again. Code changes and screen capture still ask.
        public var approved: Bool

        public init(id: String, name: String, approved: Bool) {
            self.id = id
            self.name = name
            self.approved = approved
        }
    }

    /// An extra listener the app supplies: its own `NWParameters` (TLS with a
    /// pre-shared key per paired computer, say) and a check that runs on every
    /// connection before any request is read and says who is calling.
    ///
    /// A request that arrives over a transport needs no bearer token: the
    /// transport's own authentication stands in for it. Everything after that
    /// is the same server: the same endpoints, envelope and prompts.
    public struct Transport: Sendable {
        /// For logs and `transportPorts`: "paired".
        public var name: String
        /// Tried in order until one binds. Keep it apart from
        /// `Configuration.ports`, so neither listener takes the other's.
        public var ports: ClosedRange<UInt16>
        /// Made afresh for every listener, so a changed key set takes effect
        /// at `reloadTransports()`. Network.framework fixes a listener's
        /// pre-shared keys when it is made.
        public var parameters: @Sendable () -> NWParameters
        /// A Bonjour record for the listener. Its type must be in the app's
        /// `NSBonjourServices`. Nil: unadvertised.
        public var service: (@Sendable () -> NWListener.Service?)?
        /// Runs once per connection, before the request is read. Reads the
        /// transport's own opening message from the connection (exactly its
        /// bytes: the request follows on the same connection) and returns who
        /// is calling. Nil closes the connection without an answer.
        public var authenticate: @Sendable (NWConnection) async -> Client?

        public init(name: String, ports: ClosedRange<UInt16>, parameters: @escaping @Sendable () -> NWParameters,
                    service: (@Sendable () -> NWListener.Service?)? = nil,
                    authenticate: @escaping @Sendable (NWConnection) async -> Client?) {
            self.name = name
            self.ports = ports
            self.parameters = parameters
            self.service = service
            self.authenticate = authenticate
        }
    }

    public enum Authentication: Sendable {
        /// The token `build-and-sign --run --mcp` passes at launch
        /// (`DEBUGTRACE_TOKEN`), else the bundle credential's `CommandToken`,
        /// else open.
        case automatic
        case token(String)
        case none
    }

    public struct Configuration: Sendable {
        /// Tried in order until one binds, so several apps can serve at once.
        /// Clients never need to know which port an app got: `bas --mcp` reads
        /// it from the "listening on port N" line and records it with the
        /// session, and the Mac-side `apps` MCP server routes by app name.
        public var ports: ClosedRange<UInt16>
        public var binding: Binding
        public var authentication: Authentication
        public var maxBodyBytes: Int
        /// Apply the trace redactor to replies. On by default: the reader's
        /// transcript is a leak path too.
        public var redactsResponses: Bool
        /// Whether `start()` may run in release privacy mode (App Store and
        /// TestFlight builds). Off: the server only ever starts from a
        /// development launch, and this keeps it that way even if a caller
        /// forgets to check.
        public var allowedInRelease: Bool
        /// Advertise over Bonjour as `_debugtrace._tcp`, with the bundle id,
        /// build and key id in the TXT record, so clients find the app
        /// without knowing its port. Only when the Info.plist declares the
        /// type in `NSBonjourServices`: iOS refuses undeclared types.
        public var advertises: Bool
        /// Whether a client must be allowed on the device first. `.ask` by
        /// default: the token proves the caller has this build's ledger, the
        /// prompt that the person holding the device agrees.
        public var approval: DebugApproval
        /// How long a request waits for that answer before it gets a 403
        /// saying the prompt is still open.
        public var approvalTimeout: Duration
        /// Chime when a prompt is shown, and again every few seconds while it
        /// waits: the prompt is easy to miss on a headset. On by default.
        public var approvalSound: Bool
        /// Load the live-patching runtime if a development build embeds one
        /// (`build-and-sign --inject`). Set false in an app that must never
        /// run patched code, such as a confidential one; it is also never
        /// loaded in release mode.
        public var loadsPatchRuntime: Bool
        /// For apps that carry private content (a messenger). Serves only
        /// queries marked `releaseSafe` and no command at all, so a leaked token
        /// reads a status page and nothing else; `_logs`, `_snapshot`, `_trace`
        /// and every `_inject`-style command are refused, and the patch
        /// runtime never loads. An app still keeps its own content out of
        /// those replies: this limits what can be asked, not what a safe
        /// endpoint returns, so test them (see RegentChat's privacy tests).
        public var confidential: Bool
        /// Register `_profile`, `_screenshot` and `_screen` on the surface at
        /// start. Off for a surface that is an app's own tool list rather than
        /// a debug one (Raven's agent harness serves page tools, and an
        /// agent there has no use for the app's profiler).
        public var addsDiagnostics: Bool
        /// What MCP `initialize` says: the server's name, and how to use it.
        /// Nil keeps the debug surface's ("<app> debug", start with `_info`).
        public var mcpServerName: String?
        public var mcpInstructions: String?
        /// Extra listeners with their own security, beside (or, with
        /// `binding: .none`, instead of) the plain-HTTP one. See `Transport`.
        public var transports: [Transport]

        public static let defaultPorts: ClosedRange<UInt16> = 8642...8691

        /// `ports: 0...0` picks any free port (tests); read it back from `start()`.
        /// `binding` defaults to `.local` on macOS and `.network` elsewhere.
        public init(ports: ClosedRange<UInt16> = Configuration.defaultPorts, binding: Binding = .platformDefault,
                    authentication: Authentication = .automatic, maxBodyBytes: Int = 1 << 20,
                    redactsResponses: Bool = true, allowedInRelease: Bool = false, advertises: Bool = true,
                    approval: DebugApproval = .ask, approvalTimeout: Duration = .seconds(60),
                    approvalSound: Bool = true, loadsPatchRuntime: Bool = true, confidential: Bool = false,
                    addsDiagnostics: Bool = true, mcpServerName: String? = nil, mcpInstructions: String? = nil,
                    transports: [Transport] = []) {
            self.ports = ports
            self.binding = binding
            self.authentication = authentication
            self.maxBodyBytes = maxBodyBytes
            self.redactsResponses = redactsResponses
            self.allowedInRelease = allowedInRelease
            self.advertises = advertises
            self.approval = approval
            self.approvalTimeout = approvalTimeout
            self.approvalSound = approvalSound
            self.loadsPatchRuntime = loadsPatchRuntime && !confidential
            self.confidential = confidential
            self.addsDiagnostics = addsDiagnostics
            self.mcpServerName = mcpServerName
            self.mcpInstructions = mcpInstructions
            self.transports = transports
        }
    }

    public let surface: DebugSurface
    public let configuration: Configuration
    /// The plain-HTTP listener's port. Nil while stopped, with `binding: .none`, and with
    /// `.local` unless a launch added a TCP listener.
    public private(set) var port: UInt16?
    /// The `.local` binding's Unix socket. Nil while stopped and for other bindings.
    public var socketPath: String? {
        #if os(macOS)
        localListener?.path
        #else
        nil
        #endif
    }
    public var isRunning: Bool {
        listener != nil || socketPath != nil || transportListeners.values.contains { $0.listener != nil }
    }
    /// The port each running transport bound, by `Transport.name`.
    public var transportPorts: [String: UInt16] { transportListeners.compactMapValues(\.port) }

    let token: String?
    /// Lifecycle lines go to the app's log like any other, with the port
    /// public and the device's addresses private.
    private let log: DebugLogger
    private var listener: NWListener?
    /// The port the last listener held, tried first on a restart so clients'
    /// recorded URLs keep working.
    private var lastPort: UInt16?
    private struct TransportListener {
        var listener: NWListener?
        var port: UInt16?
        var lastPort: UInt16?
    }
    private var transportListeners: [String: TransportListener] = [:]
    #if os(macOS)
    private var localListener: DebugLocalSocketListener?
    /// Where the `.local` socket goes instead of `~/.local/state/debugtrace/sockets` (tests).
    var localSocketDirectory: String?
    #endif
    /// The TCP listener this run opens: `configuration.binding`, or for `.local` none unless a
    /// launch asked for one. Set by `start()`.
    private var tcpBinding: Binding = .none
    /// Whether a Debug build's automatic access grant was logged yet this launch.
    private var loggedAutomaticAccess = false
    private let queue = DispatchQueue(label: "DebugTraceServer")
    private lazy var mcp = MCPHandler(server: self)
    private lazy var approvals = DebugApprovals(mode: configuration.approval, playsSound: configuration.approvalSound)

    public init(surface: DebugSurface = .shared, configuration: Configuration = Configuration()) {
        self.surface = surface
        self.configuration = configuration
        self.log = DebugLogger(subsystem: DebugTrace.configuration.subsystems.first ?? "DebugTrace",
                               category: "DebugServer")
        switch configuration.authentication {
        case .automatic:
            token = ProcessInfo.processInfo.environment["DEBUGTRACE_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
                ?? DebugTrace.credential?.commandToken
        case .token(let value): token = value
        case .none: token = nil
        }
    }

    // MARK: Lifecycle

    /// True in a development build that either build-and-sign signed (its
    /// credential carries a `CommandToken`) or whose launch environment sets
    /// `DEBUGTRACE_SERVER=1`. `DEBUGTRACE_SERVER=0` turns it off for one
    /// launch. Never in release: App Store and TestFlight builds stay silent.
    public nonisolated static var requestedAtLaunch: Bool {
        requested(environment: ProcessInfo.processInfo.environment["DEBUGTRACE_SERVER"],
                  privacy: DebugTrace.privacy, hasCommandToken: DebugTrace.credential?.commandToken != nil)
    }

    nonisolated static func requested(environment: String?, privacy: DebugPrivacyMode, hasCommandToken: Bool) -> Bool {
        guard privacy == .development else { return false }
        switch environment {
        case "1": return true
        case "0": return false
        default: return hasCommandToken
        }
    }

    public nonisolated static let serviceType = "_debugtrace._tcp"

    /// Whether this app's Info.plist lets it advertise `serviceType`.
    nonisolated static func declaresBonjourService(_ info: [String: Any]?) -> Bool {
        (info?["NSBonjourServices"] as? [String])?.contains(serviceType) == true
    }

    /// The TXT record, built so a passer-by on the network learns nothing:
    /// no app name, bundle id or version, and nothing stable to recognise the
    /// device by on the next network. `n` is a fresh random nonce per
    /// listener and `t` a tag over it under this build's token, so only a Mac
    /// whose key ledger holds the token can tell which app this is
    /// (`debugtrace-mcp` tries each ledger token). A build without a token
    /// advertises a bare record, which nobody can attach to anyway.
    nonisolated static func txtRecord(token: String?, nonce: String) -> [String: String] {
        guard let token else { return ["txtvers": "3"] }
        return ["txtvers": "3", "n": nonce, "t": advertisementTag(token: token, nonce: nonce)]
    }

    /// base64url(HMAC-SHA256(token, "debugtrace-advert3|" + nonce)), first 12
    /// bytes. Truncated: it identifies, it doesn't authenticate. The label
    /// carries the protocol version (v2 used "debugtrace-advert|"), so a
    /// record copied from this app can't be passed off as a v2 one: a client
    /// that matches this label knows the app takes signed requests, and never
    /// sends it the token itself (see `requestProof`).
    nonisolated static func advertisementTag(token: String, nonce: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("debugtrace-advert3|\(nonce)".utf8),
                                                  using: SymmetricKey(data: Data(token.utf8)))
        return Data(mac.prefix(12)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// What a client sends instead of the token: base64url(HMAC-SHA256(token,
    /// "debugtrace-request|" + nonce + "\n" + METHOD + "\n" + target + "\n" +
    /// hex(SHA-256(body)))), in `Authorization: DebugTrace-HMAC nonce=<n>, mac=<m>`.
    /// The nonce comes from `GET /_nonce`, is single use and expires after
    /// `challengeLifetimeSeconds`. The token never crosses the network, so a
    /// server that merely claims to be this app (a copied Bonjour record) gets
    /// one signed request for itself and nothing it can reuse for another.
    nonisolated static func requestProof(token: String, nonce: String, method: String, target: String, body: Data) -> String {
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let message = "debugtrace-request|\(nonce)\n\(method)\n\(target)\n\(digest)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(token.utf8)))
        return Data(mac).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static let challengeLifetimeSeconds: Double = 30
    nonisolated static let maxOutstandingChallenges = 256

    /// Issued, unused challenge nonces and when each expires.
    private var challenges: [String: Date] = [:]

    private func issueChallenge() -> String {
        let now = Date()
        challenges = challenges.filter { $0.value > now }
        if challenges.count >= Self.maxOutstandingChallenges, let oldest = challenges.min(by: { $0.value < $1.value })?.key {
            challenges[oldest] = nil
        }
        let nonce = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        challenges[nonce] = now.addingTimeInterval(Self.challengeLifetimeSeconds)
        return nonce
    }

    /// True once per issued, unexpired nonce.
    private func consumeChallenge(_ nonce: String) -> Bool {
        guard let expires = challenges.removeValue(forKey: nonce) else { return false }
        return expires > Date()
    }

    nonisolated static func randomNonce() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// The server `startIfRequested()` started, if any.
    public private(set) static var shared: DebugTraceServer?

    /// Call once at launch, after `DebugTrace.configure`. Starts a server over
    /// `DebugSurface.shared` when this launch asked for one
    /// (`requestedAtLaunch`), and does nothing otherwise. Endpoints can be
    /// registered before or after: the server reads the surface per request.
    public static func startIfRequested(configuration: Configuration = Configuration()) {
        guard requestedAtLaunch, shared == nil else { return }
        let server = DebugTraceServer(configuration: configuration)
        shared = server
        server.startInBackground()
    }

    /// Starts a server over `surface` now, whatever the launch asked for, and
    /// makes it `shared`: for an app that offers debugging as a setting the
    /// person turns on (Apparition's "Allow debugging from a computer"). A
    /// `shared` server already running is stopped first, so calling this again
    /// with a new configuration replaces it. Throws what `start()` throws, and
    /// then leaves `shared` nil.
    @discardableResult
    public static func start(configuration: Configuration, surface: DebugSurface = .shared) async throws -> DebugTraceServer {
        stopShared()
        let server = DebugTraceServer(surface: surface, configuration: configuration)
        try await server.start()
        // A second caller may have started one while this one was binding.
        shared?.stop()
        shared = server
        return server
    }

    /// Stops `shared` and forgets it. Does nothing when no server runs.
    public static func stopShared() {
        shared?.stop()
        shared = nil
    }

    /// How long a client has to finish sending its request.
    nonisolated static let requestReadTimeoutSeconds: Double = 60

    /// Starts listening on the first free port in `configuration.ports` and
    /// returns it.
    /// With `binding: .none` there is no plain-HTTP port: the result is then
    /// the first transport's (`transportPorts` has each).
    @discardableResult
    public func start() async throws -> UInt16 {
        if isRunning { return port ?? transportPorts.values.min() ?? 0 }
        stopped = false
        if configuration.binding == .none, configuration.transports.isEmpty {
            throw DebugError(.unavailable, "nothing to listen on: binding is .none and no transport is configured",
                             hint: "give Configuration a transport, or a binding of .network or .loopback")
        }
        if configuration.binding == .local, !Self.isMacOS {
            throw DebugError(.unavailable, "binding .local is a Unix socket on the Mac; this platform has no use for one",
                             hint: "use .network (the default here) or .loopback")
        }
        if DebugTrace.privacy == .release && !configuration.allowedInRelease {
            throw DebugError(.forbidden, "the debug server does not run in release builds",
                             hint: "set Configuration.allowedInRelease, or capture a trace from the app instead")
        }
        let override = ProcessInfo.processInfo.environment["DEBUGTRACE_BINDING"].flatMap { $0.isEmpty ? nil : $0 }
            ?? UserDefaults.standard.string(forKey: "DebugTraceBinding")
        var (servesLocalSocket, tcp) = Self.listeners(for: configuration.binding, override: override)
        if let override, !["local", "network", "loopback"].contains(override.lowercased()) {
            log.error("DebugTraceServer: ignoring DEBUGTRACE_BINDING/DebugTraceBinding '\(override, privacy: .public)': use local, network or loopback")
        } else if override != nil, configuration.binding != .local {
            log.log("DebugTraceServer: ignoring DEBUGTRACE_BINDING/DebugTraceBinding: it widens only the .local binding, and this app chose its own")
        }
        if configuration.loadsPatchRuntime { DebugPatchRuntimeLoader.loadIfEmbedded(log: log) }
        if configuration.addsDiagnostics, surface.endpoint(named: "_profile") == nil { surface.register(DebugProfiler.endpoint) }
        // What is on screen is personal: a release build never offers it.
        if configuration.addsDiagnostics, DebugTrace.privacy != .release {
            for endpoint in DebugScreenCapture.endpoints where surface.endpoint(named: endpoint.name) == nil { surface.register(endpoint) }
        }
        do {
            #if os(macOS)
            if servesLocalSocket {
                do {
                    try listenLocal()
                } catch {
                    // A sandboxed app can't write to ~/.local/state, and a long home path can
                    // overflow a socket address: serve this Mac over loopback TCP instead,
                    // which still opens nothing to the network.
                    log.error("DebugTraceServer: no local socket (\(String(describing: error), privacy: .public)); listening on loopback instead")
                    servesLocalSocket = false
                    if tcp == .none { tcp = .loopback }
                }
            }
            #endif
            tcpBinding = tcp
            let screenCapture = ProcessInfo.processInfo.environment["DEBUGTRACE_SCREEN_CAPTURE"]
            if Self.screenCaptureOptOut(environment: screenCapture, binding: tcp, macOS: Self.isMacOS, overLocalSocket: servesLocalSocket) {
                log.log("DebugTraceServer: screen capture is allowed without asking (DEBUGTRACE_SCREEN_CAPTURE=allow) for clients on this Mac")
            } else if screenCapture != nil {
                log.log("DebugTraceServer: ignoring DEBUGTRACE_SCREEN_CAPTURE: it applies only to a loopback or local-socket server on macOS")
            }
            if tcp != .none { try await listenPlain() }
            for transport in configuration.transports { try await listen(transport) }
        } catch {
            // Half a server is worse than none: a caller that asked for an
            // encrypted transport must not be left with only the plain port.
            stop()
            throw error
        }
        return port ?? transportPorts.values.min() ?? 0
    }

    /// Starts the plain-HTTP listener on the first free port of the range,
    /// or on `only` and nowhere else.
    private func listenPlain(only: UInt16? = nil) async throws {
        if listener != nil { return }
        let candidates = only.map { [$0] } ?? (lastPort.map { [$0] } ?? []) + configuration.ports.filter { $0 != lastPort }
        for candidate in candidates {
            do {
                let parameters = NWParameters.tcp
                switch tcpBinding {
                case .loopback: parameters.requiredInterfaceType = .loopback
                case .network: parameters.prohibitedInterfaceTypes = [.cellular]
                case .none, .local: return
                }
                let info = Bundle.main.infoDictionary
                var service: NWListener.Service?
                if configuration.advertises, Self.declaresBonjourService(info) {
                    // The instance name is as opaque as the record: the app's own name
                    // would announce it to everyone on the network.
                    let nonce = Self.randomNonce()
                    service = NWListener.Service(name: "debugtrace-\(nonce.prefix(8))", type: Self.serviceType,
                                                 txtRecord: NWTXTRecord(Self.txtRecord(token: token, nonce: nonce)))
                }
                let (listener, bound) = try await open(parameters, on: candidate, service: service, transport: nil)
                self.listener = listener
                port = bound
                lastPort = bound
                let auth = token == nil ? "no token" : "bearer token required"
                log.notice("listening on port \(bound, privacy: .public) (\(auth, privacy: .public)) — \(Self.localAddresses().joined(separator: ", "))")
                return
            } catch NWError.posix(.EADDRINUSE) {
                continue
            } catch {
                log.error("failed to start: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
        if only != nil { throw NWError.posix(.EADDRINUSE) }
        let range = "\(configuration.ports.lowerBound)-\(configuration.ports.upperBound)"
        log.error("failed to start: every port in \(range, privacy: .public) is in use")
        throw DebugError(.unavailable, "every port in \(range) is in use",
                         hint: "other apps' debug servers hold them; stop one (each bas --mcp launch runs one)")
    }

    #if os(macOS)
    /// The `.local` binding's Unix socket, and the record beside it that tells clients which
    /// app and build it is (the key id names the ledger record holding this build's token).
    private func listenLocal() throws {
        if localListener != nil { return }
        let info = Bundle.main.infoDictionary ?? [:]
        let bundleId = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        var record: [String: JSONValue] = [
            "service": "debugtrace/1",
            "bundleId": .string(bundleId),
            "appName": .string((info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? ProcessInfo.processInfo.processName),
            "tokenRequired": .bool(token != nil),
            "startedAt": .string(DebugTime.iso(Date())),
        ]
        if let version = info["CFBundleShortVersionString"] as? String { record["version"] = .string(version) }
        if let build = info["CFBundleVersion"] as? String { record["build"] = .string(build) }
        if let keyId = DebugTrace.credential?.keyId { record["keyId"] = .string(keyId) }
        let maxBody = configuration.maxBodyBytes
        let listener = try DebugLocalSocketListener(directory: localSocketDirectory ?? DebugLocalSocketListener.directory(), info: record, queue: queue) { [weak self] connection in
            Self.serve(connection, maxBodyBytes: maxBody, queue: self?.queue ?? .main) { result in
                Task { @MainActor in self?.dispatch(result, on: connection) }
            }
        }
        localListener = listener
        let auth = token == nil ? "no token" : "bearer token required"
        // Only the file name is public: the directory holds the account's name.
        log.notice("listening on local socket sockets/\((listener.path as NSString).lastPathComponent, privacy: .public) (\(auth, privacy: .public)) — \(listener.path, privacy: .private)")
    }
    #endif

    /// Starts one transport's listener on the first free port of its range,
    /// or on `only` and nowhere else.
    private func listen(_ transport: Transport, only: UInt16? = nil) async throws {
        if transportListeners[transport.name]?.listener != nil { return }
        let last = transportListeners[transport.name]?.lastPort
        let candidates = only.map { [$0] } ?? (last.map { [$0] } ?? []) + transport.ports.filter { $0 != last }
        for candidate in candidates {
            do {
                let (listener, bound) = try await open(transport.parameters(), on: candidate,
                                                        service: transport.service?(), transport: transport)
                transportListeners[transport.name] = TransportListener(listener: listener, port: bound, lastPort: bound)
                // Not the plain listener's "listening on port" wording, which
                // build-and-sign reads the HTTP port from.
                log.notice("transport \(transport.name, privacy: .public) ready on port \(bound, privacy: .public)")
                return
            } catch NWError.posix(.EADDRINUSE) {
                continue
            } catch {
                log.error("transport \(transport.name, privacy: .public) failed to start: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
        if only != nil { throw NWError.posix(.EADDRINUSE) }
        let range = "\(transport.ports.lowerBound)-\(transport.ports.upperBound)"
        log.error("transport \(transport.name, privacy: .public) failed to start: every port in \(range, privacy: .public) is in use")
        throw DebugError(.unavailable, "every port in \(range) is in use",
                         hint: "another app's debug transport holds them; stop one")
    }

    /// Makes a listener, wires its connections to the server and waits until
    /// it is ready. `transport` nil: the plain-HTTP listener.
    private func open(_ parameters: NWParameters, on candidate: UInt16, service: NWListener.Service?,
                      transport: Transport?) async throws -> (NWListener, UInt16) {
        // Rebinding right after a stop must not trip over connections still
        // closing. A port another listener holds is still refused.
        parameters.allowLocalEndpointReuse = true
        let requested: NWEndpoint.Port = candidate == 0 ? .any : (NWEndpoint.Port(rawValue: candidate) ?? .any)
        let listener = try NWListener(using: parameters, on: requested)
        listener.service = service
        let maxBody = configuration.maxBodyBytes
        let queue = queue
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: queue)
            // A client that connects and never finishes sending a request
            // would otherwise hold the connection forever. The deadline
            // covers only that phase (a transport's own opening message
            // included): once a request is in, the endpoint's own `timeout`
            // bounds the handler, however long it is.
            let received = OSAllocatedUnfairLock(initialState: false)
            queue.asyncAfter(deadline: .now() + Self.requestReadTimeoutSeconds) {
                if !received.withLock({ $0 }) { connection.cancel() }
            }
            let read: @Sendable (Client?) -> Void = { client in
                Self.receive(on: connection, buffer: Data(), maxBodyBytes: maxBody) { result in
                    received.withLock { $0 = true }
                    Task { @MainActor in self?.dispatch(result, on: connection, client: client) }
                }
            }
            guard let transport else { return read(nil) }
            Task {
                // Nobody is told why: an unauthenticated peer learns nothing
                // from a closed connection.
                guard let client = await transport.authenticate(connection) else { return connection.cancel() }
                read(client)
            }
        }
        let name = transport?.name
        do {
            let bound: UInt16 = try await withCheckedThrowingContinuation { continuation in
                let once = OSAllocatedUnfairLock(initialState: false)
                listener.stateUpdateHandler = { [weak self] state in
                    let outcome: Result<UInt16, any Error>?
                    switch state {
                    case .ready: outcome = .success(listener.port?.rawValue ?? 0)
                    case .failed(let error): outcome = .failure(error)
                    case .cancelled: outcome = .failure(CancellationError())
                    default: outcome = nil
                    }
                    guard let outcome else { return }
                    if once.withLock({ let first = !$0; $0 = true; return first }) {
                        continuation.resume(with: outcome)
                    } else if case .failure = outcome {
                        // After start-up: the OS can drop a listening socket
                        // (across a suspension, or with a failed Bonjour
                        // registration). Without this the server kept
                        // claiming to run on a port that refused everyone.
                        Task { @MainActor in self?.listenerDied(listener, state, transport: name) }
                    }
                }
                listener.start(queue: queue)
            }
            return (listener, bound)
        } catch {
            listener.cancel()
            throw error
        }
    }

    /// A running listener failed or was cancelled behind our back: log why
    /// and listen again on the same port. A deliberate `stop()` has already
    /// cleared the listener, so it is left alone.
    ///
    /// The port is what clients hold (the launch record, an MCP session), so
    /// the dead socket is waited out and the same port tried for a few
    /// seconds before any other: restarting a second after a bare `cancel()`
    /// found it still bound and moved to the next free one (8642 → 8644 after
    /// a suspension's `DefunctConnection`, 2026-12-20), and the client's next
    /// call was reset.
    private func listenerDied(_ dead: NWListener, _ state: NWListener.State, transport name: String?) {
        if let name {
            guard transportListeners[name]?.listener === dead else { return }
            log.error("transport \(name, privacy: .public) on port \(self.transportListeners[name]?.port ?? 0, privacy: .public) stopped: \(String(describing: state), privacy: .public); restarting")
            transportListeners[name]?.listener = nil
            transportListeners[name]?.port = nil
        } else {
            guard listener === dead else { return }
            log.error("listener on port \(self.port ?? 0, privacy: .public) stopped: \(String(describing: state), privacy: .public); restarting")
            listener = nil
            port = nil
        }
        Task {
            await closed(dead)
            let transport = name.flatMap { name in configuration.transports.first { $0.name == name } }
            let needed: () -> Bool = {
                guard !self.stopped else { return false }
                guard let name else { return self.listener == nil }
                return self.transportListeners[name] != nil && self.transportListeners[name]?.listener == nil
            }
            let samePort = name.map { transportListeners[$0]?.lastPort } ?? lastPort
            if let samePort {
                for attempt in 0..<Self.samePortAttempts {
                    if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                    guard needed() else { return }
                    do {
                        if let transport { try await listen(transport, only: samePort) } else { try await listenPlain(only: samePort) }
                        return
                    } catch {
                        continue
                    }
                }
                log.error("port \(samePort, privacy: .public) still taken after \(Self.samePortAttempts, privacy: .public) tries; moving to another")
            }
            guard needed() else { return }
            if let transport { try? await listen(transport) } else { try? await listenPlain() }
        }
    }

    /// How many times (a second apart) a restart tries the port it had before
    /// taking another.
    static let samePortAttempts = 5

    /// Fire-and-forget start for call sites that are not async.
    public func startInBackground() {
        Task { try? await start() }
    }

    /// Replaces every transport's listener with a fresh one on the same port,
    /// so new `Transport.parameters` apply: a computer was paired or removed,
    /// and Network.framework fixes a listener's keys when it is made.
    /// A request being answered finishes on its own connection.
    public func reloadTransports() async {
        guard !stopped else { return }
        for transport in configuration.transports {
            guard let running = transportListeners[transport.name] else { continue }
            transportListeners[transport.name]?.listener = nil
            transportListeners[transport.name]?.port = nil
            if let old = running.listener { await closed(old) }
            guard !stopped else { return }
            // The same port, so what clients remembered still works. The old
            // socket can take a moment to go; the range is the last resort.
            var back = false
            if let port = running.port ?? running.lastPort {
                for _ in 0..<10 where !back {
                    if (try? await listen(transport, only: port)) != nil { back = true } else { try? await Task.sleep(for: .milliseconds(100)) }
                }
            }
            if !back, (try? await listen(transport)) == nil {
                log.error("transport \(transport.name, privacy: .public) did not come back after a reload")
            }
        }
    }

    /// Cancels a listener and waits until its socket is closed (or a second passes).
    private func closed(_ listener: NWListener) async {
        let queue = queue
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                if once.withLock({ done in defer { done = true }; return !done }) { continuation.resume() }
            }
            listener.stateUpdateHandler = { state in
                if case .cancelled = state { finish() }
            }
            listener.cancel()
            queue.asyncAfter(deadline: .now() + 1) { finish() }
        }
    }

    /// True between `stop()` and the next `start()`, so a listener that dies
    /// as it is cancelled is not brought back.
    private var stopped = false

    public func stop() {
        stopped = true
        listener?.cancel()
        listener = nil
        port = nil
        #if os(macOS)
        localListener?.cancel()
        localListener = nil
        #endif
        for name in Array(transportListeners.keys) {
            transportListeners[name]?.listener?.cancel()
            transportListeners[name]?.listener = nil
            transportListeners[name]?.port = nil
        }
    }

    // MARK: Connections

    /// Reads one request from a connection that needs no opening message (the local socket),
    /// giving up on a client that never finishes sending it.
    private nonisolated static func serve(_ connection: any DebugServerConnection, maxBodyBytes: Int, queue: DispatchQueue,
                                          completion: @escaping @Sendable (HTTPParseResult) -> Void) {
        let received = OSAllocatedUnfairLock(initialState: false)
        queue.asyncAfter(deadline: .now() + Self.requestReadTimeoutSeconds) {
            if !received.withLock({ $0 }) { connection.cancel() }
        }
        receive(on: connection, buffer: Data(), maxBodyBytes: maxBodyBytes) { result in
            received.withLock { $0 = true }
            completion(result)
        }
    }

    private nonisolated static func receive(
        on connection: any DebugServerConnection, buffer: Data, maxBodyBytes: Int,
        completion: @escaping @Sendable (HTTPParseResult) -> Void
    ) {
        connection.receiveChunk { data, ended in
            var buffer = buffer
            if let data { buffer.append(data) }
            let parsed = HTTPParser.parse(buffer, maxBodyBytes: maxBodyBytes)
            if case .needMore = parsed {
                if ended {
                    connection.cancel()
                } else {
                    receive(on: connection, buffer: buffer, maxBodyBytes: maxBodyBytes, completion: completion)
                }
                return
            }
            completion(parsed)
        }
    }

    private func dispatch(_ parsed: HTTPParseResult, on connection: any DebugServerConnection, client: Client? = nil) {
        switch parsed {
        case .needMore:
            connection.cancel()
        case .invalid(let status, let message):
            send(errorResponse(DebugError(.invalidArgument, message), status: status), on: connection)
        case .complete(var request):
            request.origin = connection.origin
            request.client = client
            Task { @MainActor in
                let (response, after) = await self.respond(to: request)
                self.send(response, on: connection, then: after)
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: any DebugServerConnection,
                      then after: (@MainActor @Sendable () -> Void)? = nil) {
        connection.sendAndClose(response.serialized()) {
            if let after { Task { @MainActor in after() } }
        }
    }

    // MARK: Routing

    typealias Reply = (HTTPResponse, (@MainActor @Sendable () -> Void)?)

    func respond(to request: HTTPRequest) async -> Reply {
        let path = request.path.count > 1 && request.path.hasSuffix("/") ? String(request.path.dropLast()) : request.path

        if request.method != "GET", request.method != "HEAD", request.header("origin") != nil {
            return (errorResponse(DebugError(.forbidden, "requests from a web page are refused",
                                             hint: "call this from curl or an MCP client, which send no Origin header")), nil)
        }

        // Help stays open so a model can learn how to authenticate; what it
        // shows past that needs the token.
        if request.method == "GET", path == "/" || path == "/_help" {
            return (help(request), nil)
        }

        // A challenge for a signed request: open, like help, and worth nothing
        // without the token. A tokenless server has nothing to sign with.
        if request.method == "GET", path == "/_nonce", token != nil {
            return (jsonResponse(200, ["nonce": .string(issueChallenge()), "expiresIn": .int(Int(Self.challengeLifetimeSeconds))]), nil)
        }

        if let failure = authenticate(request) {
            return (errorResponse(failure), nil)
        }
        if let failure = await approve(request) {
            return (errorResponse(failure), nil)
        }

        switch path {
        case "/mcp":
            guard request.method == "POST" else {
                return (errorResponse(DebugError(.methodNotAllowed, "the MCP endpoint takes POST only (no SSE stream is offered)",
                                                 hint: "POST a JSON-RPC message with Content-Type: application/json")), nil)
            }
            return await mcp.handle(request)
        case "/_tools":
            return (jsonResponse(200, ["tools": .array(servedCatalog.map(MCPHandler.toolDefinition))]), nil)
        case "/_call":
            guard request.method == "POST" else {
                return (errorResponse(DebugError(.methodNotAllowed, "/_call takes POST",
                                                 hint: #"POST {"name": "<endpoint>", "arguments": {...}}"#)), nil)
            }
            guard let body = try? JSONValue.parse(request.body), let name = body["name"]?.stringValue else {
                return (errorResponse(.invalidArgument(#"body must be {"name": "<endpoint>", "arguments": {...}}"#)), nil)
            }
            let callArguments = body["arguments"]?.objectValue ?? [:]
            if let failure = await gateSensitive(name, arguments: callArguments, for: request) { return (errorResponse(failure, endpoint: name), nil) }
            return await invoke(name, arguments: callArguments, pretty: false)
        default:
            break
        }

        if path.hasPrefix("/_traces/"), request.method == "GET", !configuration.confidential {
            return (traceDownload(String(path.dropFirst("/_traces/".count))), nil)
        }

        let name = String(path.dropFirst())
        guard let endpoint = surface.endpoint(named: name), permits(endpoint) else {
            return (errorResponse(surface.notFound(name), endpoint: name), nil)
        }

        var arguments: [String: JSONValue] = request.query.mapValues(JSONValue.string)
        let declaresPretty = endpoint.parameters.contains { $0.name == "pretty" }
        let pretty = !declaresPretty && (arguments.removeValue(forKey: "pretty").map { $0 != .string("0") && $0 != .string("false") } ?? false)

        switch (request.method, endpoint.kind) {
        case ("GET", .query), ("POST", _):
            break
        case ("GET", .command):
            return (errorResponse(DebugError(
                .methodNotAllowed, "'\(name)' is a command and changes app state; it needs POST",
                hint: "curl -s -X POST \(baseURL(request))/\(name) -H 'Content-Type: application/json' -d '\(HelpDocument.exampleBody(endpoint))'"),
                endpoint: name), nil)
        default:
            return (errorResponse(DebugError(.methodNotAllowed, "\(request.method) is not supported", hint: "use GET for queries, POST for commands"),
                                  endpoint: name), nil)
        }

        if request.method == "POST", !request.body.isEmpty {
            guard let body = try? JSONValue.parse(request.body), case .object(let object) = body else {
                return (errorResponse(.invalidArgument("POST body must be a JSON object of arguments",
                                                       hint: "send -d '{\"name\": value}' with Content-Type: application/json, or pass query parameters"),
                                      endpoint: name), nil)
            }
            arguments.merge(object) { _, fromBody in fromBody }
        }
        if let failure = await gateSensitive(name, arguments: arguments, for: request) { return (errorResponse(failure, endpoint: name), nil) }
        return await invoke(name, arguments: arguments, pretty: pretty)
    }

    private func invoke(_ name: String, arguments: [String: JSONValue], pretty: Bool) async -> Reply {
        let start = ContinuousClock.now
        switch await call(name, arguments: arguments) {
        case .failure(let error):
            return (errorResponse(error, endpoint: name), nil)
        case .success(let result):
            switch result.body {
            case .binary(let binary):
                var response = HTTPResponse(status: 200, contentType: binary.contentType, body: binary.data)
                if let filename = binary.filename {
                    response.extraHeaders.append(("Content-Disposition", "inline; filename=\"\(filename)\""))
                }
                return (response, result.afterDelivery)
            case .json(let data):
                let elapsed = ContinuousClock.now - start
                let envelope: JSONValue = [
                    "ok": true,
                    "endpoint": .string(name),
                    "elapsedMs": .double(Self.milliseconds(elapsed)),
                    "data": redact(data),
                ]
                return (.json(200, envelope.serialized(pretty: pretty)), result.afterDelivery)
            }
        }
    }

    private func authenticate(_ request: HTTPRequest) -> DebugError? {
        // The transport already established who this is, with its own secret.
        if request.client != nil { return nil }
        guard let token else { return nil }
        if let authorization = request.header("authorization"), authorization.lowercased().hasPrefix("debugtrace-hmac ") {
            var fields: [String: String] = [:]
            for part in authorization.dropFirst("debugtrace-hmac ".count).split(separator: ",") {
                guard let equals = part.firstIndex(of: "=") else { continue }
                fields[part[..<equals].trimmingCharacters(in: .whitespaces).lowercased()] =
                    part[part.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            }
            guard let nonce = fields["nonce"], let mac = fields["mac"] else {
                return DebugError(.unauthenticated, "a signed request needs nonce and mac",
                                  hint: "send Authorization: DebugTrace-HMAC nonce=<from GET /_nonce>, mac=<proof>")
            }
            // The nonce is spent by the attempt, right or wrong.
            guard consumeChallenge(nonce) else {
                return DebugError(.unauthenticated, "that nonce was not issued, was used already, or has expired",
                                  hint: "fetch a fresh one with GET /_nonce for every request")
            }
            let expected = Self.requestProof(token: token, nonce: nonce, method: request.method, target: request.target, body: request.body)
            guard Self.constantTimeEqual(mac, expected) else {
                return DebugError(.unauthenticated, "wrong debug token",
                                  hint: "tokens change with every build; fetch the one for the build now installed (see _help → app.build)")
            }
            return nil
        }
        let presented: String? = {
            if let authorization = request.header("authorization"), authorization.lowercased().hasPrefix("bearer ") {
                return String(authorization.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
            }
            return request.header("x-debug-token")
        }()
        guard let presented else {
            return DebugError(.unauthenticated, "this build requires its debug token",
                              hint: "send Authorization: Bearer <token>, or sign the request (GET /_nonce, then Authorization: DebugTrace-HMAC); the token is per build — look it up in the app store server's ledger for this bundle id and build")
        }
        guard Self.constantTimeEqual(presented, token) else {
            return DebugError(.unauthenticated, "wrong debug token",
                              hint: "tokens change with every build; fetch the one for the build now installed (see _help → app.build)")
        }
        return nil
    }

    // MARK: Confidential profile

    /// Whether this server may serve `endpoint` at all. Always yes, unless
    /// `configuration.confidential`: then only a query its author marked
    /// `releaseSafe` (free of personal content), and never a command.
    func permits(_ endpoint: DebugEndpoint) -> Bool {
        !configuration.confidential || (endpoint.kind == .query && endpoint.releaseSafe)
    }

    /// The endpoints a client can see and call.
    var servedCatalog: [DebugEndpoint] { surface.catalog.filter(permits) }

    /// `surface.call`, minus what this server's profile withholds. A withheld
    /// endpoint answers as unknown names do, so a probe learns nothing about
    /// what the app has.
    func call(_ name: String, arguments: [String: JSONValue]) async -> Result<DebugResult, DebugError> {
        if configuration.confidential, !(surface.endpoint(named: name).map(permits) ?? false) {
            return .failure(surface.notFound(name))
        }
        return await surface.call(name, arguments: arguments)
    }

    /// Endpoints that make the app run code a client sent. Each call needs its own
    /// allowance on the device, one per patch, on top of access.
    nonisolated static let codePatchingEndpoints: Set<String> = ["_inject"]

    /// Endpoints that show what is on screen. Asked for every call, or once for 15 minutes.
    nonisolated static let screenCaptureEndpoints: Set<String> = ["_screenshot", "_screen"]

    /// `DEBUGTRACE_SCREEN_CAPTURE=allow` in the launch environment skips the screen-capture
    /// prompt, for scripted runs on the developer's own Mac (a test harness taking screenshots
    /// with nobody at the keyboard). Honoured only on macOS, by a loopback server or for a
    /// request over the `.local` binding's socket: there the app and every client run on the Mac
    /// whose environment already chose. On iOS and visionOS other apps can reach loopback, and a
    /// network server answers other machines, so those always ask. Debug access and code
    /// patching are never affected.
    nonisolated static func screenCaptureOptOut(environment: String?, binding: Binding,
                                                macOS: Bool, overLocalSocket: Bool = false) -> Bool {
        environment == "allow" && macOS && (binding == .loopback || overLocalSocket)
    }

    /// What is on screen is personal, so release privacy never serves it. `start()` leaves the
    /// built-in endpoints unregistered in that mode, but the mode can change while the server
    /// runs (`DebugTrace.setPrivacy`) and an app's own screen endpoints are registered whatever
    /// the mode, so the refusal is made per call too.
    nonisolated static func screenCaptureRefusal(privacy: DebugPrivacyMode) -> DebugError? {
        guard privacy == .release else { return nil }
        return DebugError(.forbidden, "screen capture is off in release privacy mode",
                          hint: "what is on screen is personal; if the app offers showing private values to connected computers, the person at the device can turn that on")
    }

    private nonisolated static var isMacOS: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    private func screenCaptureOptedOut(_ request: HTTPRequest) -> Bool {
        // A request over TCP on a server that also listens on the network is not this Mac's
        // own, so only a loopback-only server or the local socket counts.
        Self.screenCaptureOptOut(environment: ProcessInfo.processInfo.environment["DEBUGTRACE_SCREEN_CAPTURE"],
                                 binding: tcpBinding, macOS: Self.isMacOS, overLocalSocket: request.fromLocalSocket)
    }

    /// Nil unless the person at the device has allowed what `name` does, when it is one of the
    /// endpoints that need more than debug access: loading code or capturing the screen (each asked every call, or once for 15 minutes).
    func gateSensitive(_ name: String, arguments: [String: JSONValue] = [:], for request: HTTPRequest) async -> DebugError? {
        // An endpoint declares what it needs; the built-ins are also named, so a registry that
        // replaced one with a plain stub is still gated.
        let declared = surface.endpoint(named: name)?.sensitivity ?? .none
        if declared == .codePatching || Self.codePatchingEndpoints.contains(name) {
            return await approve(request, purpose: .codePatching, detail: Self.patchDetail(arguments))
        }
        if declared == .screenCapture || Self.screenCaptureEndpoints.contains(name) {
            if let refusal = Self.screenCaptureRefusal(privacy: DebugTrace.privacy) { return refusal }
            if screenCaptureOptedOut(request) { return nil }
            let detail: String
            switch name {
            case "_screenshot": detail = "a screenshot of its windows"
            case "_screen": detail = "the text of what is on screen"
            default: detail = "what its \"\(name)\" endpoint returns, a picture of what is on screen"
            }
            return await approve(request, purpose: .screenCapture, detail: detail)
        }
        return nil
    }

    /// What the prompt shows about a patch: the label the client gave it and its size.
    /// The label is the client's own words, so the prompt says whose they are.
    nonisolated static func patchDetail(_ arguments: [String: JSONValue]) -> String {
        let label = arguments["label"]?.stringValue.map { String($0.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(120)) }
        let bytes = (arguments["patch"]?.stringValue?.utf8.count ?? 0) / 4 * 3
        var lines = ["The client calls it: \(label ?? "(no label)")"]
        if bytes > 0 { lines.append("Size: \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))") }
        return lines.joined(separator: "\n")
    }

    nonisolated static func declinedHint(_ purpose: DebugApprovalRequest.Purpose) -> String {
        switch purpose {
        case .access: "relaunch the app to be asked again, and choose Allow"
        case .codePatching: "the person declined this patch; nothing was applied. Ask them before sending it again: each patch asks unless they chose Allow for 15 Minutes"
        case .screenCapture: "the person declined this capture. Ask them before trying again: each capture asks unless they chose Allow for 15 Minutes"
        }
    }

    nonisolated static func waitingHint(_ purpose: DebugApprovalRequest.Purpose) -> String {
        switch purpose {
        case .access: "accept the prompt in the app (it must be in the foreground), then retry"
        case .codePatching: "ask the person to tap Allow on the device (Allow for 15 Minutes stops it asking again), then call inject again: unless they chose that, an allowance covers one patch, so a prompt that was answered after this reply does not apply to the retry"
        case .screenCapture: "ask the person to tap Allow on the device (Allow for 15 Minutes stops it asking again), then retry"
        }
    }

    /// In the Simulator nobody is at the device to tap Allow: the app runs on the developer's own
    /// Mac, and the clients that matter (an agent's `debugtrace-mcp`, a script) are on it too. So a
    /// request that arrives over loopback is allowed without asking, for access, code changes and
    /// screen capture alike. A request from another machine (a simulator app listens on the Mac's
    /// network interfaces too) still asks, which in practice means it is refused.
    /// `DEBUGTRACE_SIMULATOR_APPROVE=ask` in the launch environment (`SIMCTL_CHILD_` from the shell)
    /// brings the prompts back, to try the approval window itself. Never true on a device; a Mac has its own rule (`macOSAutoApproves`).
    nonisolated static func simulatorAutoApproves(environment: String?, fromLoopback: Bool, simulator: Bool) -> Bool {
        simulator && fromLoopback && environment != "ask"
    }

    private nonisolated static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// A macOS app doesn't ask either, in any build configuration: the app runs on the developer's
    /// own Mac, so an agent can test it with nobody there to tap Allow. Debug access, code changes
    /// and screen capture are all granted, and each grant is logged. Only for a caller that proved
    /// who it is: this build's token (the key ledger on the Mac that built it), an enrolled
    /// transport credential, or the Mac's own uid-checked local socket. A server with no token is
    /// open to anyone who finds its port, so it keeps asking.
    /// `DEBUGTRACE_APPROVE=ask` in the launch environment brings the prompts back. Applies to the
    /// default `.ask` mode only: an app's `.custom` handler (its own access setting) still decides.
    /// Never true on a device, whether the build is Debug or Release: there the prompt is the
    /// wearer's or holder's only say over what an agent sees and runs.
    nonisolated static func macOSAutoApproves(environment: String?, macOS: Bool, authenticated: Bool) -> Bool {
        macOS && authenticated && environment != "ask"
    }

    /// Nil when the person at the device has allowed this client (for this launch, or for
    /// this one patch).
    private func approve(_ request: HTTPRequest, purpose: DebugApprovalRequest.Purpose = .access,
                         detail: String? = nil) async -> DebugError? {
        let environment = ProcessInfo.processInfo.environment
        if Self.simulatorAutoApproves(environment: environment["DEBUGTRACE_SIMULATOR_APPROVE"] ?? environment["DEBUGTRACE_APPROVE"],
                                      fromLoopback: request.fromLoopback, simulator: Self.isSimulator) {
            return nil
        }
        // Reached only once the request passed `authenticate`, so on a server with a token it holds it.
        let authenticated = token != nil || request.client != nil || request.fromLocalSocket
        if case .ask = configuration.approval,
           Self.macOSAutoApproves(environment: environment["DEBUGTRACE_APPROVE"], macOS: Self.isMacOS,
                                  authenticated: authenticated) {
            // Every patch and capture is logged; access, which every request needs, once per launch.
            if purpose != .access || !loggedAutomaticAccess {
                if purpose == .access { loggedAutomaticAccess = true }
                let what = switch purpose { case .access: "debug access"; case .codePatching: "a code change"; case .screenCapture: "a screen capture" }
                log.notice("DebugTraceServer: allowed \(what, privacy: .public) without asking (macOS)")
            }
            return nil
        }
        // A transport's client goes by the name its enrollment gave it, never by
        // what this request calls itself, and its answers are kept under its credential.
        let client = request.client?.name
            ?? DebugApprovals.clientName(header: request.header("x-debugtrace-client"),
                                         userAgent: request.header("user-agent"))
        let appName = (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (Bundle.main.infoDictionary?["CFBundleName"] as? String) ?? "this app"
        let what = switch purpose { case .access: "debug access"; case .codePatching: "code changes"; case .screenCapture: "screen capture" }
        switch await approvals.allowed(client, credential: request.client?.id, enrolled: request.client?.approved == true,
                                       appName: appName, purpose: purpose, detail: detail,
                                       timeout: configuration.approvalTimeout) {
        case .allowed:
            return nil
        case .declined:
            return DebugError(.forbidden, "\(what) for \"\(client)\" was declined on the device",
                              hint: Self.declinedHint(purpose))
        case .silenced(let until):
            return DebugError(.forbidden, "the device is refusing new debug clients without asking, until \(DebugTime.iso(until))",
                              hint: "after declining requests, the person at the device silenced the prompt; relaunch the app to be asked again")
        case .waiting:
            return DebugError(.forbidden, "waiting for someone to allow \(what) for \"\(client)\" on the device",
                              hint: Self.waitingHint(purpose))
        }
    }

    private func traceDownload(_ file: String) -> HTTPResponse {
        let id = file.hasSuffix(".zip") ? String(file.dropLast(4)) : file
        guard let archive = DebugTrace.archive(id: id), let data = try? Data(contentsOf: archive.url) else {
            return errorResponse(DebugError(.notFound, "no recent trace '\(id)'",
                                            hint: "only the last few traces are kept; make one with POST /_trace"))
        }
        var response = HTTPResponse(status: 200, contentType: "application/zip", body: data)
        response.extraHeaders.append(("Content-Disposition", "attachment; filename=\"\(archive.filename)\""))
        return response
    }

    private func help(_ request: HTTPRequest) -> HTTPResponse {
        // Without this build's token, only how to authenticate: the app's
        // name, version and endpoint list would identify it to anyone who
        // finds the port.
        if token != nil, request.client == nil, authenticate(request) != nil {
            return .json(200, HelpDocument.anonymous().serialized(pretty: request.query["pretty"] != "0"))
        }
        let only = request.query["endpoint"]
        if let only, !(surface.endpoint(named: only).map(permits) ?? false) {
            return errorResponse(surface.notFound(only))
        }
        let module = request.query["module"]
        if let module, module != "all", !surface.modules.contains(module) {
            return errorResponse(DebugError(
                .notFound, "no module named '\(module)'",
                hint: surface.modules.isEmpty
                    ? "this app has no modules: GET / lists its endpoints"
                    : "modules: \(surface.modules.joined(separator: ", ")); module=all lists every endpoint"))
        }
        let document = HelpDocument.build(catalog: servedCatalog, baseURL: baseURL(request),
                                          tokenRequired: token != nil, only: only, module: module,
                                          unixSocket: request.fromLocalSocket ? socketPath : nil)
        return .json(200, document.serialized(pretty: request.query["pretty"] != "0"))
    }

    // MARK: Encoding

    func redact(_ value: JSONValue) -> JSONValue {
        configuration.redactsResponses ? DebugTrace.configuration.redactor.redact(value) : value
    }

    func jsonResponse(_ status: Int, _ value: JSONValue) -> HTTPResponse {
        .json(status, value.serialized())
    }

    func errorResponse(_ error: DebugError, endpoint: String? = nil, status: Int? = nil) -> HTTPResponse {
        var envelope: [String: JSONValue] = ["ok": false, "error": error.json]
        if let endpoint { envelope["endpoint"] = .string(endpoint) }
        return .json(status ?? error.httpStatus, JSONValue.object(envelope).serialized())
    }

    func baseURL(_ request: HTTPRequest) -> String {
        // Over the socket the Host header names nothing reachable: curl wants --unix-socket.
        if request.fromLocalSocket { return "http://localhost" }
        return "http://\(request.header("host") ?? "127.0.0.1:\(port ?? configuration.ports.lowerBound)")"
    }

    static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return ((Double(seconds) * 1000 + Double(attoseconds) / 1e15) * 10).rounded() / 10
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// `en0 192.168.1.20`-style pairs, loopback excluded, logged on start so
    /// the device's address doesn't have to be hunted down in Settings.
    public nonisolated static func localAddresses() -> [String] {
        var results: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return results }
        defer { freeifaddrs(list) }
        var pointer = list
        while let entry = pointer {
            let ifa = entry.pointee
            if let address = ifa.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !text.hasPrefix("127.") { results.append("\(String(cString: ifa.ifa_name)) \(text)") }
                }
            }
            pointer = ifa.ifa_next
        }
        return results
    }
}

/// What the server needs of a connection: an `NWConnection` from a TCP listener or a transport,
/// or the `.local` binding's Unix socket. One request in, one response out, then closed.
protocol DebugServerConnection: AnyObject, Sendable {
    /// The next bytes the peer sent, and whether nothing more will come.
    func receiveChunk(_ completion: @escaping @Sendable (Data?, Bool) -> Void)
    func sendAndClose(_ data: Data, completion: @escaping @Sendable () -> Void)
    func cancel()
    var origin: HTTPRequest.Origin { get }
}

extension NWConnection: DebugServerConnection {
    func receiveChunk(_ completion: @escaping @Sendable (Data?, Bool) -> Void) {
        receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            completion(data, error != nil || isComplete)
        }
    }

    func sendAndClose(_ data: Data, completion: @escaping @Sendable () -> Void) {
        send(content: data, completion: .contentProcessed { _ in
            self.cancel()
            completion()
        })
    }

    /// Loopback when the peer is this device's own loopback interface.
    var origin: HTTPRequest.Origin {
        guard case .hostPort(let host, _)? = currentPath?.remoteEndpoint else { return .network }
        switch host {
        case .ipv4(let address): return address.isLoopback ? .loopback : .network
        case .ipv6(let address): return address.isLoopback || address.asIPv4?.isLoopback == true ? .loopback : .network
        default: return .network
        }
    }
}
