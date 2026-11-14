# Logging and privacy

`DebugLogger`, what each privacy level does, and what leaves the device. Switching an app over is
step 3 of [integration.md](integration.md#3-switch-logging-to-debuglogger).

## The facility: `DebugLog`

Logging is its own product, **`DebugLog`**, with no dependencies (Foundation and os only; it
builds and tests on Linux, and has DebugTrace's floor: iOS 17, tvOS 17, visionOS 1, macOS 14).
`DebugTrace` re-exports it (`@_exported import`), so `import DebugTrace` still gives every name
an app uses and nothing at a call site changed.

**Which product to link:**

| You are | Link |
|---|---|
| A package or target that only logs (RAVENet, RAVEConsent, RAVEMedia, RAVEInput...) | `DebugLog` |
| An app, or anything that reads logs, registers endpoints, builds a trace or shows the console | `DebugTrace` (it includes `DebugLog`) |
| Code that must build on Linux | `DebugLog` |

```
emitters                         DebugLogHub (privacy mode applied once)            sinks
DebugLogger (every app, RAVE) -> DebugLogHub.shared  ------------------------->  DebugLogSystemSink  os_log (Apple) / stderr (Linux)
a bridge for another logger  -/  (add/remove sinks, thread-safe)  ------------>  DebugLogBuffer.shared  the in-memory ring
                                                                 ------------>  DebugLogMirror  stderr for build-and-sign --log (DebugTrace)
                                                                 ------------>  your sink: a file, a forwarder, a test capture
```

What is in `DebugLog`: `DebugLogger`, `DebugLogMessage` and the privacy labels, `DebugLogLevel`,
`DebugPrivacyMode`, `DebugLogEvent`, `DebugLogSink`, `DebugLogHub`, `DebugLogClosureSink`, and two
sinks: `DebugLogSystemSink` and `DebugLogBuffer` (the ring). What stays in `DebugTrace`: the readers
(`DebugLogReader`, `OSLogStore`), the pattern redactor, breadcrumbs, the trace, the endpoints,
`DebugLogMirror`. The ring is in the facility, not DebugTrace, on purpose: a library logs before the
app has called anything of DebugTrace's, and the ring must already be listening or the in-app
console would open without the early lines.

**The hub applies the privacy mode, not each sink.** `DebugLogHub.privacyMode` (default
`DebugPrivacyMode.detected`; `DebugTrace.configure` sets it) turns a message into what sinks may
see before any sink does: in `.release` every value that is not public is gone, in `.development`
a `.sensitive` one is. A sink cannot leak what the hub withheld. Show a message with
`message.redacted` wherever it can leave the process, and `message.revealed` only on this
device's own screen.

**Adding an emitter.** Anything that has its own logging (a package that must not import
DebugTrace, such as Vergence's `VergenceLog`) takes a hook and the app or a bridge target wires it
to a `DebugLogger`. Build a `DebugLogMessage` value by value with each value's privacy, never from a
finished `String` (`RAVEMediaLog.debugMessage` is the reference). Then
`logger.emit(level, message)`, or `logger.info(message)`. A plain `String` you cannot classify is
private by default: `logger.info("\(text)")`.

**Adding a sink.**

```swift
struct FileSink: DebugLogSink {
    func receive(_ event: DebugLogEvent) {          // quick, thread-safe, never logs into the hub
        append(event.message.redacted)              // redacted: this leaves the process
    }
    func wantsDebug(subsystem: String, category: String) -> Bool { false }   // default
}
DebugLogHub.shared.addSink(FileSink())              // returns an id for removeSink
```

A closure is enough for a forwarder: `DebugLogHub.shared.addSink(DebugLogClosureSink { event in ... })`.
A test that wants its lines alone makes its own hub: `DebugLogHub(sinks: [capture], privacyMode: .development)`
and `DebugLogger(subsystem:category:hub:)`; a `DebugLogBuffer(mode: .development)` is itself a capture
(`records()`), and `DebugLogger(subsystem:category:buffer:)` (DebugTrace) builds one on a private hub.
A `.debug` line is built, and delivered, only if some sink's `wantsDebug` says yes.

**Lines logged before `DebugTrace.configure`** reach the system log and the ring. The stderr mirror
is added at configure (or the first read of `DebugTrace.configuration`) and replays the ring, so
`device-console.log` still starts at launch.

**Off Apple platforms** the system sink writes `[subsystem:category] level: text` to stderr, info
and up unless `RAVE_LOG_DEBUG=1`, and the privacy mode is `release` unless `RAVE_LOG_PRIVATE=1`
(then private values show, for debugging at the device). `mask: .hash` uses Swift's per-process
`Hasher` there and on Apple platforms alike (CryptoKit's HMAC before the split), so it is
stable within one launch and joins nothing across launches.

Apps log through **`DebugLogger`**, a drop-in for `os.Logger`: the same method names and
the same `\(value, privacy: .public)` spelling, so switching an app means changing its
logger declarations, not its call sites. Each line goes to two places:

- **`DebugLogBuffer.shared`**, an in-memory ring capped by count and bytes (default 5,000 /
  2 MB). It holds every level including debug, for the whole run. Nothing is written to disk,
  because the user ruled out disk persistence (SSD wear). Reading it is a lock and a copy,
  so the console tails it live and `_logs` defaults to it.
- **The unified log**, with hidden values already withheld, so Xcode and `log stream` still
  see every line. Private values never reach the OS log, in either mode.

**The system log** is for what the app doesn't control: Apple frameworks and packages still
on `os.Logger` (`_logs source=system`, `system-log.txt`). Reading it back through
`OSLogStore` makes `logd` scan its whole archive every time: seconds per call, enough to
time `_logs` out on a busy device, and polling it once a second slowed visionOS apps to a
crawl (fixed in RAVEConsole 2026-09-29). So development builds capture it in process
instead (`DebugSystemLog`, 2026-11-14): libsystem_trace's private `os_log_set_hook`
hands each message to a C hook (`DebugTraceSystemLog`), which copies the format string
and argument buffer into a bounded ring (50,000 lines / 8 MB) and does nothing else.
Formatting and redaction happen only when a reader asks, and only for the lines it
returns (every candidate when it filters on `contains`).

- Info level and up, from `configure` (or the first read of `DebugTrace.configuration`)
  on. Framework `.debug` lines stay off, as they were in the log store.
- The private-data part of a message is never copied, so private arguments read
  `<private>`; on the simulators, which keep them there, the formatter's range error is
  rewritten to `<private>` too.
- The hook's message layout is private. `dt_syslog_start` logs a probe message with a
  known format and buffer through `_os_log_impl` and checks the hook sees those pointers
  before keeping anything. On a mismatch capture stays off and `DebugLogReader.read`
  falls back to `OSLogStore`; `_logs` says which in `system.capturing`.
- Release builds, and apps that set `includesSystemLog: false`, never install it.
- It is compiled in only when `DEBUGTRACE_DEVELOPMENT_BUILD` is set: the package sets it
  for the Debug configuration (Xcode runs, `swift test`), and Apparition's builder passes
  `GCC_PREPROCESSOR_DEFINITIONS=$(inherited) DEBUGTRACE_DEVELOPMENT_BUILD=1` to
  `xcodebuild`, so `build-and-sign` and Store deploys get it in Release too. An App Store
  archive gets a stub, so the binary never names `os_log_set_hook`; `_logs` reports
  `system.compiledIn: false` there.

**Privacy is the design constraint, not a filter bolted on.** Cloud LLMs read these logs
over the server, and the same traces are meant for App Store user support.

- **`privacy:` levels follow os_log.** `.auto` (the default) makes numbers and bools public
  and everything else private. `.private` shows only on the device's own screen in
  development mode. `.sensitive` is never stored at all. `mask: .hash` gives a short
  HMAC under a key made fresh at each launch: equal values match within a trace, but can't
  be joined across traces.
- **Every export withholds hidden values, then runs `DebugRedactor`**, which catches secrets
  a call site wrongly marked `.public`. Exports are traces, server replies, the console's
  copy button and the OS log. `contains` searches match the redacted text, so a search
  can't probe a hidden value.
- **Breadcrumb details are stored redacted** (they persist on disk), and event names must
  be code identifiers.
- **`DebugPrivacyMode`.** `.development` keeps private values in the buffer for the local
  console. `.release` drops them the moment they're logged and turns off debug capture by
  default. Release traces also carry only `releaseSafe: true` endpoints (the others are
  named in `withheldInRelease`) and no system log. `_logs source=system` is refused, and
  `DebugTraceServer.start()` throws unless `allowedInRelease`. The mode is detected: an
  App Store or TestFlight install (no embedded provisioning profile, or a Mac App Store
  receipt) is release. Detection fails safe: anything not provably a development build is
  release.
- **The mode can change while the app runs.** `DebugTrace.setPrivacy(_:)` sets it for an app
  that offers it as a setting (Apparition, while its debug server is on). It applies to lines
  logged from then on: lines already in the buffer stay as they were stored, so going to
  `.release` does not withdraw private values kept earlier (they were only ever for the
  device's own screen), and going to `.development` can't bring back ones never kept. Traces,
  snapshots and the server read the mode per request; the server refuses screen capture in
  `.release` per call for the same reason.
- **`includesSystemLog: false` keeps the unified log in the app entirely**, in development
  too: no `system-log.txt` in traces, and `_logs source=system` is refused. Set it when a
  linked framework may log people (RegentChat does, for LiveKit's participant and room
  lines). The app's own `DebugLogger` lines are unaffected.
- **The person sending a trace can read it first.** `DebugTraceView` opens every text file,
  and in release mode it describes the trace in end-user terms.

**`build-and-sign --log`** launches the app through `devicectl --console` and writes what it
prints to `build/device-console.log`, which an LLM reads. When the app contains DebugTrace
(the script greps the binary for the `DEBUGTRACE_STDERR` marker), it sets
`DEBUGTRACE_STDERR=1`. `DebugLogMirror` then writes each app line to stderr in `logs.txt`
format: only the app's lines, debug included, exported and redacted, in place of the whole
unified log. `--log-all` mirrors the whole unified log instead.
