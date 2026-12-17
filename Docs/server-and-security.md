# The debug server: when it runs and how it is secured

Who can reach an app's debug server, how, and what protects it. Read before changing
authentication, approval, discovery or the confidential profile.

## When the server runs

Every app links `DebugTraceServer` and calls `DebugTraceServer.startIfRequested()` once at
launch. It starts in a **development** build when either:

- build-and-sign signed it, so its credential carries a `CommandToken`. That is every launch
  of such a build, from the home screen too, so a client can **attach to an app that is
  already running** with its state intact. `DEBUGTRACE_SERVER=0` in the launch environment,
  or `DEBUGTRACE_SERVER=off` in a repo's build-signing.conf, turns this off.
- the launch environment sets `DEBUGTRACE_SERVER=1` (`bas --mcp`, or an Xcode scheme).

An Xcode run has no credential, so it listens only when asked. A release build (App Store,
TestFlight) never listens: `requested(...)` and `start()` both refuse.

**An app can also offer the server as a setting** the person turns on, for a copy that no
launch asked a server of (see [Public builds](#public-builds)):
`try await DebugTraceServer.start(configuration:)` starts one now and makes it `shared`,
replacing a `shared` server already running, and `DebugTraceServer.stopShared()` stops it.
`startIfRequested()` stays the call for launch; the two don't conflict, because a build the
launch started a server for keeps that one.

- **A Mac app opens no port** (the `.local` binding, the default on macOS). See
  [The Mac: a local socket, not a port](#the-mac-a-local-socket-not-a-port).
- **No Local Network prompt in shipped apps.** The prompt comes from binding the listener.
  build-and-sign adds `NSLocalNetworkUsageDescription` and `NSBonjourServices`
  (`_debugtrace._tcp`) to the Info.plist of the dev builds it signs, only when absent. An app's
  own Info.plist doesn't need either key for debugging, so an App Store build of an app with no
  LAN feature carries neither and never prompts.
- **Bonjour.** The listener advertises `_debugtrace._tcp` as `debugtrace-<nonce>` with TXT
  `txtvers=3`, `n` (a random nonce, new per listener) and `t` (base64url of the first 12
  bytes of `HMAC-SHA256(token, "debugtrace-advert3|" + n)`), when the Info.plist declares
  that type; iOS refuses undeclared types, so without it the server still runs,
  unadvertised. No app name, bundle id or stable id, so the record can't identify the app or
  follow the device between networks. The label carries the version, so a copy of a v3
  record can't be passed off as an older one. `debugtrace-mcp` browses with `dns-sd -Z`, finds the
  ledger record whose token makes that tag, and lists the app under that record's identity.
  Builds from before signed requests (`txtvers=1`, which names a `keyId`, and `txtvers=2`, tag
  label `debugtrace-advert|`) are listed but never attached to over Bonjour: both can be copied by
  anything on the network, and the client would send the copy the token. Rebuild with
  build-and-sign.
  `debugtrace-mcp discover` prints the same as JSON (no tokens) for other tools, such as the
  Apparition Store page. Bonjour only finds apps on the local network. An attachable app is then
  reached at the device's tailnet name (its name lowercased) when that port answers, with the
  `.local` host as the fallback: macOS Local Network privacy silently refuses LAN connections
  from Python, Xcode's `/usr/bin/python3` included ("No route to host"), and WireGuard keeps
  the bearer token off the LAN. Off the local network, `bas --mcp` records a session.
- **Signed requests: the token is never sent to a Bonjour address.** An advertisement, even one
  whose tag matches, is only a claim about who answers at that address; a copy of it (the tag is a
  plain value on the LAN) would otherwise be sent the bearer token. So a client that found an app by
  Bonjour proves the token without sending it. `GET /_nonce` (open, like help) returns a random
  single-use nonce, valid 30 seconds; the request then carries
  `Authorization: DebugTrace-HMAC nonce=<n>, mac=<m>` with
  `m = base64url(HMAC-SHA256(token, "debugtrace-request|" + n + "\n" + METHOD + "\n" + target + "\n" + hex(SHA-256(body))))`,
  where `target` is the request target as sent (path and query). The nonce is spent by the first
  attempt, right or wrong, and the proof covers the method, target and body, so a server that only
  claims to be the app gets one request meant for it and nothing it can replay for another. What it
  can still do is what any server on a plain-HTTP network can: read that request and answer it with
  lies; use Tailscale off the home network. The `Bearer` form still works (curl, launch records
  whose address `build-and-sign` itself recorded). Test vectors:
  `Tests/DebugTraceServerTests/AttachTests.swift`, mirrored in the Python tool and Apparition's Rust Store.
- **Ports are not identities.** The server takes the first free port in 8642–8691, so several
  apps can serve at once. Discovery and session records carry the port.
- **Session records** (`bas --run --mcp`, a launch with `--log`) live in
  `~/.local/state/debugtrace/sessions/<bundle id>@<device>.json`, with the pid of the
  `devicectl --console` process as liveness. `bas` reads the port from the server's
  `listening on port N` line and finds a reachable host: the device name lowercased first
  (its tailnet name, `avp`), then the CoreDevice tunnel address. A record wins over the same
  app's Bonjour advertisement, since it also has the console log; if the app's listener later
  restarts on a different port while the console streamer is still alive, the record adopts the
  live Bonjour address (same bundle, device and `keyId`) and switches to signed requests for it.
- **One MCP entry for every agent.** `apps` runs `Tools/debugtrace-mcp`, a stdio server with no
  dependencies, registered at Claude Code user scope and copied to Codex and Copilot by
  `agents-sync`. It reads records and browses on each call (cached 5 s), and checks `_info` so
  a reused port can't misroute. Its five tools never change: `apps`, `help`, `call`, `trace`, `inject`.
- **Live tail.** `_logs` takes `afterSequence` (a reply's `lastSequence`) and `waitSeconds`
  (long poll, up to 25 s) on the app's own buffer. The cursor is clamped to what exists.

Keep the `listening on port N` wording and both marker strings (`DEBUGTRACE_STDERR`,
`DEBUGTRACE_SERVER`): the script depends on them.

When adding an endpoint, mark it `releaseSafe` only if its data has no personal content:
versions, counts, modes, health, error states. File names, URLs, account names, message
text and locations are personal.

## Security model

- **Token.** `Authentication.automatic` (the default) takes `DEBUGTRACE_TOKEN` from the
  launch environment, else the bundle credential's `CommandToken`. build-and-sign writes a
  per-build `CommandToken` into the credential and into the key ledger record (mode 600).
  The app authenticates from its signed credential, so build-and-sign must not put the bearer
  token in `devicectl` arguments; it uses `DEVICECTL_CHILD_*` for launch settings instead.
  The MCP session record uses that same ledger token, so a session and a later attach agree.
  With neither credential token nor launch token, the server is open.
- **Approval on the device.** After the token check (or a transport's own, see
  [Transports](#transports-an-apps-own-listener)), each client must be allowed in the app
  (`Configuration.approval`, `.ask` by default): the first request from a client name
  (`X-DebugTrace-Client`, else the User-Agent) shows "Allow debug access?" with *Allow* (this
  launch), *Always for This Build* (remembered in UserDefaults per `CFBundleVersion`) and
  *Don't Allow* (sticks for the launch). Concurrent requests share one prompt; a request waits
  up to `approvalTimeout` (60 s), then gets a 403 saying the prompt is open. Help (`GET /`)
  needs no approval, and shows the app only with the token. The name is the client's own label, not an identity: the
  token is what proves the caller holds this build's ledger, which is why a flood of made-up
  names is handled as spam rather than authenticated away:
  - **One prompt on screen at a time.** Prompts for different clients queue behind each other,
    and a queued prompt whose requests have all timed out is dropped, never shown.
  - **Silence after the second decline.** Every second *Don't Allow* is followed by "Stop
    asking for a while?": *Silence for an hour* refuses new clients without asking (403 naming
    the end time) until it expires or the app relaunches; clients already allowed keep working.
    The offer takes the declined prompt's turn, so it can't stack on the next one.
  - **The prompt's UI.** `.ask` uses a registered `DebugApprovalPresenter` first, else a system
    alert. DebugTraceUI's `DebugApprovalWindow` scene plus `.debugApprovalPrompts()` on the
    app's windows registers one (visionOS 2 / macOS 15: a `Window` on visionOS 26, a `WindowGroup`
    opened with one fixed value before it); use it in **every visionOS app** (all of the
    portfolio's do, as of 2026-10-07): it opens as a utility panel in front of the person, while a UIKit
    alert attaches to the frontmost window, where 3D content (Hypnos's 3D player) hides it, and an
    immersive-only app has no window for it at all. `.custom(_:silence:)` is for
    an app's own UI; `.allowAll` is for tests. `debugtrace-mcp` calls itself "An agent on
    <host>" (`DEBUGTRACE_CLIENT_NAME` overrides), the Apparition Store page "Apparition Store page on <host>".
- **Three questions, asked differently.** Debug access (above) is asked once per client, optionally
  for the build. **Code changes** (`_inject`) are asked for every patch, with "Allow for 15 Minutes" as
  the only way to skip asking again; never remembered for the build or across launches
  ([live-patching.md](live-patching.md)). **Screen capture** (`_screenshot`, `_screen`) is asked for
  every call, with "Allow for 15 Minutes" as the only way to skip asking again
  ([inspecting-a-running-app.md](inspecting-a-running-app.md)). The two 15-minute windows are separate:
  a window for one covers nothing of the other. Each is its own `DebugApprovalRequest.Purpose`;
  allowing one says nothing about the others, and a decline of the latter two does not count toward the
  silence offer.
- **Scripted captures on your own Mac:** `DEBUGTRACE_SCREEN_CAPTURE=allow` in the launch environment
  skips the screen-capture prompt (only that one), so a test harness can take screenshots with nobody at
  the keyboard. It is honoured only by a **loopback** server in a **macOS** app, where the app and every
  client already run on the Mac whose environment chose it; on iOS/visionOS (loopback is reachable by
  other apps) and for a network-bound server it is ignored, and the server logs that it was. Don't work
  around the prompt by registering an image endpoint without `sensitivity: .screenCapture`: that hides
  the capture from the person at the device everywhere, not just on your Mac.
- **The Simulator doesn't ask.** An app in the iOS, visionOS or tvOS Simulator runs on the developer's
  own Mac, with nobody at a device to tap Allow, so a request that arrives over **loopback** is allowed
  without a prompt: debug access, code changes and screen capture alike. A request from another machine
  (the Simulator listens on the Mac's network interfaces too) still asks. `DEBUGTRACE_SIMULATOR_APPROVE=ask`
  in the launch environment (`SIMCTL_CHILD_DEBUGTRACE_SIMULATOR_APPROVE=ask xcrun simctl launch …`)
  brings the prompts back, to try the approval window itself. It never applies on a device or a Mac. An
  app needs no flag or `approval: .allowAll` of its own for this.
- **A macOS app doesn't ask**, in any build configuration. A Mac app grants debug access, code changes
  and screen capture without a prompt, so an agent can test it with nobody there to tap Allow. Each patch
  and capture is logged ("allowed a screen capture without asking (macOS)"), access once per launch. Only
  for a caller that proved who it is: the build's token, an enrolled transport credential, or the Mac's
  uid-checked local socket; a tokenless server keeps asking. It applies to the default `.ask` mode only;
  an app's `.custom` handler still decides. `DEBUGTRACE_APPROVE=ask` in the launch environment brings the
  prompts back. **A device always asks, Debug or Release**: the prompt is the wearer's only say.
  (Until 2026-11-28 a Debug build skipped the prompts on any device; a Debug build left on a headset
  that way ran decode loops at a third of real time, unnoticed. The configuration no longer matters.)
- **Loopback is not exempt:** on iOS, other apps on the same device can reach 127.0.0.1.
- **Browsers are refused.** Any non-GET request carrying `Origin` gets a 403, so a web page
  can't POST commands through the user's browser. No CORS headers are sent. The old server
  sent `Access-Control-Allow-Origin: *`, which let any page read state.
- **Binding.** `.network` prohibits cellular. `.loopback` is loopback only. `.local` (macOS) is a
  Unix socket only this user can open, and no port at all.
- **Use Tailscale, not the LAN, from anywhere but home.** The server speaks plain HTTP, so on
  a LAN the bearer token, and the replies, cross the network in clear: anyone who can sniff
  it (open Wi-Fi, hotels, conferences) can replay the token, and copy the approved client's
  label with it. Over Tailscale WireGuard encrypts both. `bas --mcp` already prefers the
  device's tailnet name.
- **No fingerprints.** A dev build carries its server onto every network it joins, so nothing
  it shows a stranger may say which app, build or device it is. The Bonjour record and
  instance name are opaque (below), and `GET /` without the token is reduced to how to
  authenticate. A tokenless server (an Xcode run with `DEBUGTRACE_SERVER=1`) has nothing to
  gate on and shows its full help.
- **Power.** An idle listener costs nothing: a suspended app gets no CPU however many
  sockets it holds, and a connection to it isn't delivered until it resumes, so the open port
  can't wake the device. The advertisement is answered by `mDNSResponder`, which runs anyway.
  iOS reclaims a suspended app's listener; the server notices on resume and listens again.

**The approval prompt chimes** (`Configuration.approvalSound`, default on): it is easy to miss on a
headset, so it plays a three-note descending mallet chime when shown (the code-changes prompt instead plays two sharp 1568 Hz pulses, xrTimer's interval beep, so it is told apart by ear) and every 8 s while unanswered. It is an
`AudioServices` alert sound: an `AVAudioPlayer` activates the app's audio session and **pauses
music in other apps** (seen on the Vision Pro, even with `mixWithOthers`); an alert sound only
ducks it.

## The Mac: a local socket, not a port

On macOS `Configuration.binding` defaults to `.local` (`Binding.platformDefault`; `.network`
everywhere else). The server listens on a Unix domain socket instead of a TCP port, so a Mac app
being debugged from its own Mac opens nothing to the network: no Local Network or firewall prompt,
no Bonjour record, no token on a wire.

- **Where.** `~/.local/state/debugtrace/sockets/<pid>-<n>.sock` (from the account's real home;
  `DEBUGTRACE_SOCKET_DIR` overrides it). The directory is 0700 and the socket 0600, and the server
  also checks the peer's uid (`getpeereid`), so only this user's processes get in.
- **Found by listing.** Beside the socket, `<pid>-<n>.json` (0600) names the app: `bundleId`,
  `appName`, `version`, `build`, `keyId` (the build's ledger record), `tokenRequired`, `pid`,
  `socket`, `startedAt`. `debugtrace-mcp` and the Apparition Store list the directory, skip records
  whose pid is gone, and take the token from the ledger by `keyId`, so listing still sends no
  request to any app. The socket wins over the same build's Bonjour advertisement.
- **Same checks as TCP.** The bearer token (sent plain: nothing crosses a network, and anything
  that could plant a fake record could read the ledger anyway) and "Allow debug access?" apply
  unchanged. `DEBUGTRACE_SCREEN_CAPTURE=allow` is honoured for requests over the socket.
- **Cleanup.** `stop()` removes both files; a crashed app's are swept by the next server to start.
- **Logs** say `listening on local socket sockets/<pid>-<n>.sock`, never the `listening on port N`
  wording build-and-sign reads (it doesn't launch Mac apps). `server.socketPath` has the path and
  `port` is nil. Help over the socket gives curl lines with `--unix-socket`.
- **Debugging from another Mac** is opt-in per launch: `DEBUGTRACE_BINDING=network` (or
  `loopback`) in the environment, or the user default for an app opened from Finder:
  `defaults write <bundle id> DebugTraceBinding network` (`defaults delete` to undo). That adds the
  TCP listener beside the socket, with Bonjour and everything above. The override only widens
  `.local`; an app that chose `.loopback` or `.network` keeps it.
- **Sandboxed Mac apps.** The sandbox lets an app bind a socket only inside its container, and write
  to `~/.local/state` only with a file exception. Give the app's **Debug** configuration an
  entitlements file with
  `com.apple.security.temporary-exception.files.home-relative-path.read-write` =
  `[/.local/state/debugtrace/sockets/]` (for the record; set `CODE_SIGN_ENTITLEMENTS[sdk=macosx*]` in
  the Debug configuration only, and Xcode merges it with the sandbox build settings). The server then
  binds `<container>/Data/tmp/debugtrace-<pid>-<n>.sock` and makes `<pid>-<n>.sock` beside the record
  a symlink to it, so clients connect to the usual name unchanged. No network entitlement
  (`ENABLE_INCOMING_NETWORK_CONNECTIONS`) is needed; AnythingUSDZ is the example.
- **Fallback.** If the socket can't be made (a sandboxed app without that exception, or a long home
  path that overflows a socket address), the server logs why and listens on loopback TCP, which a
  sandboxed app can only do with the incoming-connections entitlement.
- `.local` on iOS, tvOS or visionOS is refused by `start()`.

Network.framework can connect to a Unix endpoint but not listen on one (an `NWListener` with
`requiredLocalEndpoint = .unix(path:)` silently binds a TCP port instead), so the listener is a
BSD socket with a dispatch source (`DebugLocalSocket.swift`), behind the same
`DebugServerConnection` protocol `NWConnection` conforms to.

## Transports: an app's own listener

`Configuration.transports` adds listeners with their own security beside the plain-HTTP one, or
instead of it with `binding: .none`. A `DebugTraceServer.Transport` is:

- `parameters`, the listener's `NWParameters` (TLS with a pre-shared key per client, say), made
  afresh for every listener;
- `ports`, tried in order, kept apart from `Configuration.ports`;
- `service`, an optional Bonjour record (its type must be in `NSBonjourServices`);
- `authenticate`, which runs once per connection before any request is read. It reads the
  transport's own opening message from the connection, exactly its bytes, and returns a
  `DebugTraceServer.Client` (`id`, `name`, `approved`), or nil to close the connection without an
  answer.

What a request over a transport gets, and doesn't:

- **No bearer token.** The transport's authentication stands in for it, so `authenticate` must
  prove the caller holds a secret. Help shows the app to it as it does with the token.
- **Approval tied to the credential, not to a name.** `Client.id` names the secret the caller
  proved. Its answers ("Allow", "Don't Allow", "Always for This Build", the 15-minute windows)
  are kept under that id. The prompt shows `Client.name`, which the app got when it enrolled the
  client, and ignores `X-DebugTrace-Client`: a request can't rename itself. Two clients with the
  same name are two clients, and a plain-HTTP client that uses that name gets nothing from
  either.
- **`approved: true` skips "Allow debug access?" only.** It says the enrollment was the approval
  (the person compared a code and tapped Allow). Code changes and screen capture still ask, per
  call or for 15 minutes, as for anyone.
- The same server otherwise: endpoints, envelope, MCP, the confidential profile.

A listener's keys are fixed when it is made, so after the set of clients changes call
`await server.reloadTransports()`: each transport's listener is replaced on the same port.
`start()` is all or nothing: if a transport can't bind, the plain listener is stopped too, so an
app that asked for an encrypted transport is never left with only the plain port.
`transportPorts` has each transport's port; `port` is the plain listener's, nil with
`binding: .none`. A transport logs `transport <name> ready on port N`, not the plain listener's
`listening on port N`, which `build-and-sign` reads.

RAVESDK's `RAVEDebugAccess` is the one transport there is: RAVECompanion's six-digit pairing
with the device as the side that approves, then TLS 1.2 with a pre-shared key per paired
computer and a proof of which computer it is. DebugTrace can't hold it, because RAVESDK depends
on DebugTrace. `debugtrace-mcp` reaches such an app through RAVESDK's `Tools/rave-debug`
(`debugtrace-mcp pair`, then the app is in `apps`).

## Public builds

A copy of an app from its public release (Apparition's IPAs, signed on the device) has no
credential and no launch environment, so by the rules above it never listens. An app that ships
outside the App Store can offer the server to the person who installed it, so they can debug
their own copy from their own Mac. What that takes, in the app:

- **Off by default, and the person's choice each time.** A setting starts the server with
  `DebugTraceServer.start(configuration:)` and stops it with `stopShared()`. Apparition asks
  "for an hour" or "until I turn it off" whenever it is turned on.
- **Encrypted by default.** `binding: .none` plus the paired transport: no plain-HTTP port, no
  bearer token on the network, and each computer has its own key the person can remove.
- **A password only as an advanced option, over Tailscale.** `binding: .network` with
  `authentication: .token(<password>)` is the plain-HTTP server as dev builds run it: on a LAN
  the password and every reply cross in clear. Generate it, never let the person choose it, and
  keep it in the Keychain as this-device-only.
- **Token precedence.** A launch `DEBUGTRACE_TOKEN`, then a credential's `CommandToken`, then
  the app's own password: a dev build keeps working exactly as before, because
  `startIfRequested()` has already started its server and the setting leaves that one alone.
- **Privacy mode is the person's too.** `DebugTrace.setPrivacy(.release)` while the server runs
  keeps the system log, screen capture and all but release-safe snapshot entries from connected
  computers, and needs `allowedInRelease: true`. Log lines never carry private values to a
  client in either mode, and an endpoint called by name answers in full in both: the mode does
  not make a personal query content-free, so mark `releaseSafe` honestly and keep personal state
  out of what a default-on query returns.
- **Bonjour.** Declare the transport's service types (`RAVEDebugAccessProtocol.bonjourServices`)
  and, for the password listener, `_debugtrace._tcp` in the app's own Info.plist: nothing signs
  a public copy with build-and-sign to add them. Both records name nothing.
- **Reports are separate.** A trace for a public issue tracker is staged with
  `DebugTraceCaptureOptions.report` and encrypted to the maintainer
  ([traces.md](traces.md)); it needs no server.

## Confidential profile

`Configuration.confidential` (pass it to `startIfRequested(configuration:)`) is
default-deny: the server serves only queries marked `releaseSafe` (so `_info`, `_features` and the app's
own content-free ones) and **no command at all**, which also keeps `_inject` out and stops the patch
runtime loading. `_logs`, `_snapshot`, `_trace`, trace downloads and any other endpoint answer 404
like an unknown name, and the help and tool lists omit them. It limits what can be asked, not what a
safe endpoint returns, so keep the seeded-value leak test. RegentChat uses it (2026-10-07).

RegentChat adopted it on 2026-10-03 under a stricter rule than the default: two read-only,
content-free queries, `includesSystemLog: false`, the extension left unlinked, and a test
that seeds personal values and fails if one reaches a reply. Copy that shape for any app that
carries private messages.
