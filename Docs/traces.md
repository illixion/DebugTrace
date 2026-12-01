# The debug trace

What a trace contains, how it is signed and uploaded, and the wire formats that other repos
depend on.

The layout is documented in `DebugTraceBuilder` and in the `README.md` written into every
zip. Signing:

- `manifest.json` lists the SHA-256 of every other file.
- `manifest.sig` is a raw 64-byte Ed25519 signature over manifest.json's exact bytes.
- The signature travels inside the zip, so a file shared by AirDrop and later dropped into
  the store verifies the same way as a direct upload.

A verifier must reject any file not listed in the manifest.

**Wire formats that other repos depend on**, so change them only together with those repos:

- `DebugTraceCredential.plist` (`Version`, `KeyID`, `SigningKey`, `UploadURL`; optional
  `CommandToken`) is written by `~/bin/build-and-sign` (Step 4.7) into every dev build of an
  app that links DebugTrace, whatever the launch flags, so Upload always works. Not for
  `--distribution`. The public half goes to the key ledger,
  `~/.local/state/debugtrace/keys/<keyId>.json`, which the Apparition Store verifies against.
- `format: "debugtrace/1"`, the manifest keys and `manifest.sig` are verified by the
  Apparition Store server (`~/Projects/Apparition/store/server.js`).
- The upload is a POST of the zip body, `Content-Type: application/zip`, with
  `X-DebugTrace-Id` and `X-DebugTrace-Key-Id` headers, to `POST /api/traces`. The store
  answers `{error: "why"}` on refusal; `DebugTraceView` shows that reason and stays open to retry, and every outcome (sent, refused, no answer) is also a `DebugTrace` log line in the app. Verified traces
  land unpacked in `<data>/traces/<traceId>/files/`, where `<data>` is `~/Library/Application Support/Apparition/Store/data` when the Apparition desktop app runs the Apparition Store, else the Apparition Store checkout's `data/`.

**Choosing what goes in, and previewing it.** `DebugTrace.capture` is two steps an app can take
apart: `stage(note:options:)` gathers the files, redacted, and writes nothing. `seal(_:)` writes
the manifest over what is left, signs it if the build has a credential, and zips it. Between
the two, the person can read every file (`DebugTraceStagedFile`: path, bytes, category, a one-line
`summary`, `text`) and take some out (`stage.remove(path)`, `remove(category:)`). The manifest
lists only what was sealed, so the store's verifier needs no change. `stage.setNote(_:)`
replaces the note without gathering anything again, so a note typed after the capture changes
none of the files the person has already read.

**The preview is `DebugTraceStageBrowser`** (DebugTraceUI), a run of rows for a `Form` or `List`
section inside a `NavigationStack`, over a `Binding<DebugTraceStage>`. Both sheets use it, so
every DebugTrace app has it:

- **One folder per screen** (`stage.entries(in:)`: files in the order gathered, then folders by
  name; `crashes/`, `attachments/`). Each row shows the size and the file's `summary`.
- **Text opens whole**, in a list that draws a screenful of lines at a time
  (`DebugTraceFileText`: numbered lines, a line over 2,000 characters split across rows), with
  search that narrows to the matching lines and highlights the matches. Logs and breadcrumbs
  open at their end (`opensAtEnd`). JSON written on one line is shown indented, and the screen
  says so: the bytes sent are the ones written.
- **A crash report opens as a summary** (`DebugCrashSummary`): the kind, the signal and
  exception, the build and system it happened in, the period it covers and the top frames of
  the blamed thread as binary and offset, with the raw JSON one tap away. It reads both
  MetricKit layouts and both ways a stack is stored (flat `frames`, nested `subFrames`).
- **Anything else opens in Quick Look** on iOS, visionOS and macOS, from a copy written to a
  temporary folder that is removed when the sheet closes. tvOS has no Quick Look: the row
  opens a screen that says what the file is.
- **Remove** on any file or folder: swipe (iOS, visionOS, macOS), the context menu
  (everywhere; on tvOS, hold the row down), or the button on the file's own screen.
- **tvOS** scrolls by moving focus, so every line of a file and every row of a summary can
  take it, and search is a field at the top of the file rather than `.searchable`, which
  reserves a third of the screen there.

**The sheets gather every category once**, when they open, also the ones that start unticked,
and show only what is ticked and not removed. So ticking a category shows its files at once,
"Put Back Removed Files" restores what was taken out, and nothing already read changes. What
is unticked or removed is not in the stage that gets sealed; gathering reads files that are on
the device anyway. Sealing happens when the person sends, never before:

- `DebugTraceView` (`DebugTraceButton`): the arrow seals and uploads. With no upload destination
  the arrow seals, then becomes a share button for the sealed zip; "Share Instead…" does the
  same beside an upload. Changing the note or the files unseals it. On tvOS with no destination,
  "Seal for the Debug Server" makes it fetchable at `/_traces/<id>.zip`.
- `DebugTraceReportView` (`DebugTraceReportButton`), for an app anyone can install: always
  `.report` (below), Continue seals and by default encrypts to
  `DebugTraceReportConfiguration.recipient`, then the sheet offers the file to the share sheet
  and a button to the app's issue form (`issueURL`). It sends nothing itself. With no
  recipient only the plain zip is offered. tvOS has no share sheet: Continue seals the plain
  zip for a computer with debug access to fetch.

- `DebugTraceCaptureOptions.categories`: `logs` (`logs.txt`, `system-log.txt`), `breadcrumbs`,
  `appState` (`snapshot.json`, binary results, attachments), `crashReports` (`crashes/`).
  `README.md`, `info.json` and `note.txt` always go in.
- `DebugTraceCaptureOptions.privacy` can only tighten: `.release` on a development build gives
  what a release build would export (release-safe endpoints only, no unified log, `info.json`
  saying `release`). Log lines are exported without private values in both modes already.
- `.report` is the preset for a problem report sent to a public tracker: release privacy, crash
  reports left out until the person ticks them. MetricKit's exception reason can carry strings
  the app never chose to log.

**Encrypted traces (`.trace`)** let a person attach a trace to a public issue that only the
maintainer can open. `DebugTrace.encrypt(archive, to: DebugTraceRecipient(publicKey:))` writes
`<name>.trace` beside the zip: HPKE (RFC 9180, base mode, X25519 / HKDF-SHA256 /
ChaCha20-Poly1305, `info` `debugtrace/hpke/1`) over the whole zip. The header (magic
`DTRCHPKE`, version 1, the recipient key's id, the encapsulated key) is the AAD; the layout is
in `DebugTraceEncryption`. The zip inside is an ordinary trace, so once opened it is read like
any other.

- **The attachable form is a zip.** GitHub takes only some file types on an issue, `.zip` among
  them and `.trace` not. So `DebugTrace.encryptedAttachment(archive, to:)` writes
  `<name>.trace.zip`: a standard zip holding exactly one entry, `<name>.trace`, its bytes the
  encrypted file unchanged (`DebugTraceAttachment`). It is what `DebugTraceReportView` shares.
  **Reader rule:** a zip whose only entry has a plain name (no directory part) ending `.trace`
  is a wrapped report; unwrap it and treat it as the `.trace`. A trace zip, with its
  `manifest.json` and other files, is never mistaken for one. A bare `.trace` still opens
  everywhere.
- The maintainer's side is `Tools/debugtrace-decrypt/debugtrace-decrypt` (a small Swift package
  over DebugTrace; it builds itself on first run). `keygen` makes a key pair and prints the
  public key the app embeds. `<file.trace.zip>` or `<file.trace>` writes the opened trace
  beside it as `<name>.zip`. `keys` lists the stored keys, `encrypt [--wrap] <zip> <public key>`
  does what the app does, for testing. Private keys are
  `~/.local/state/debugtrace/report-keys/<keyId>.key`, mode 600 (`DEBUGTRACE_REPORT_KEYS`
  overrides), or a key kept in 1Password: `<keyId>.op` there holds only
  `ref: op://<vault>/<item>/password` (and optionally `account: <account>`), and the key is read
  with `op read` when a file needs it, kept in memory only. Each file names its key id, so old
  keys keep working beside new ones.
- **Or the Apparition Store:** drop the file on its Crashes & traces page, or run
  `apparition crash-reports add <file>`. It is opened with the same keys and unpacked into
  `data/traces/<traceId>/files/` like any other trace, tagged as a report, so `crash-reports`
  and symbolication work on it. The rules are in Apparition's `docs/STORE.md`, "Problem reports
  from public copies".
- A public build has no credential, so its traces are unsigned: the encryption says who can
  read it, not who made it.
- **Attachments** registered with `DebugSurface.registerAttachment` go into a release-privacy
  trace (a report, or an App Store build's) only when registered `releaseSafe: true`; the others
  are named in `snapshot.json`'s `attachmentsWithheldInRelease`.

**OS diagnostics (MetricKit)** (`DebugCrashReports`): `DebugTrace.configure` subscribes to MetricKit
(`MetricManager` on 27+, `MXMetricManager` before; not on tvOS), which hands the app the crash,
hang, CPU- and disk-write-exception diagnostics of an earlier run at its next launch. Each is kept
in `Application Support/DebugTrace/Diagnostics/<id>.json` (newest 20, 14 days on disk; surfaced in
the UI archive and report history for 7 days) alongside a `<id>.breadcrumbs.jsonl` snapshot taken
when the report arrives. Where the build has an upload URL, the launch that receives one notifies
the Store before uploading via `POST /api/traces/incoming` (a signed `debugtrace-incoming/1` JSON
announcement authenticated with `X-DebugTrace-Key-Id` and base64 Ed25519 `X-DebugTrace-Signature`
over the exact body bytes), captures a trace and uploads it with `note` "Automatic report: …". A
4xx refusal is final; a transient failure announces `state: "failed"` and retries with in-session
backoff (`15 s`, `60 s`, `300 s`) as well as on the next launch. `_diagnostics` (query) and
`_uploadDiagnostics` (command) expose status and manual retry on the debug server. Turn collection
off with `collectsDiagnostics: false`.

- For public releases with no upload URL, `DebugTraceReportView` includes a **Previous Crashes**
  section (7-day archive, reviewable and attachable anytime) and a **Recent Reports** section with
  8-character Reference IDs matching the Store's trace IDs. Apps can also opt into a relaunch alert
  by attaching `.debugCrashReportPrompt(configuration:)` (`DebugTraceUI`), which opens the report
  sheet for that crash or lets the user defer it to **Previous Crashes**.

- A hand-made trace carries the last week's reports as context too.
- Files are `crashes/<id>.json` (`{id, receivedAt, source, kinds, report}`) and optional
  companion `crashes/<id>.breadcrumbs.jsonl` snapshots. On 27+ (`source: MetricManager`) `report`
  is `{crashDiagnostic | hangDiagnostic
  | …, environment, timeRange, version}`; the crashed build is `environment.applicationBuildVersion`,
  which can differ from the trace's `app.build` (the build that reported it). Before 27
  (`source: MXMetricManager`) it is the `MXDiagnosticPayload`: `{crashDiagnostics: [{callStackTree,
  diagnosticMetaData: {appBuildVersion, signal, …}}], timeStampBegin, timeStampEnd}`.
  Either way it is a call-stack tree of binary UUIDs and offsets, not an `.ips`.
- **Frame trees are stored flat.** MetricKit nests a call stack one level per frame
  (`subFrames`). A 300-frame crash overflowed a Swift task's 512 KB stack while being
  encoded, which took Hypnos down mid-film and again on every relaunch while it retried
  (2026-10-11), and Foundation's coders refuse anything past 512 levels anyway. So every
  `rootFrames` (27+) or `callStackRootFrames` (older) becomes `frames`: the tree depth
  first, each frame with its `depth` (0 for a root) and no `subFrames`; a frame's children
  are the frames after it one level deeper, up to the next frame at its depth or less.
  The 27+ report is flattened as it is encoded (`JSONValueEncoder` with an intercept, on
  `DebugDeepStack`), an older payload after parsing, and a report stored nested by an older
  build when it is next read. The symbolicator reads both layouts. More generally,
  `JSONValue`'s `serialized`, `parse` and the redactor handle a value of any depth on any
  thread: past 64 levels they switch to iterative coders or a 64 MB stack
  (`JSONValueDepth.swift`).
- **Symbolicating:** `Tools/debugtrace-symbolicate <trace id>` prints the blamed thread (`--all`
  for every thread) with app frames resolved to function and line; Apple's frames stay
  `name +offset`. It reads the Apparition Store's `data/traces/<id>/files/crashes/` and the dSYM archive.
  `build-and-sign` keeps immutable symbol sets in
  `~/.local/state/debugtrace/dsyms/<bundleId>@<buildId>/`. The build ID is the public per-build
  credential ID, also recorded by the build service and trace receiver; it is distinct from
  the Git SHA in `CFBundleVersion`. Each `uuids.json` maps binary UUIDs to archived DWARF
  files. A later build never removes an earlier build's symbols, including reports delayed
  across several updates. Legacy `<bundleId>@<device>` and `.previous` slots are still read.
  **A public release has no build ID**, so its symbols are imported:
  `debugtrace-symbolicate import-dsyms <App>-<version>-<platform>-dSYMs.zip...` (the zips a release
  attaches; `apparition crash-reports import-dsyms` runs it) unpacks each zip into its own set,
  `<bundleId>@release-<version>-<platform>/`, with the same `uuids.json` (`buildId` null, plus
  `version`, `release` and `source`). The archive is read by binary UUID, and signing a copy on a
  device doesn't change the UUID, so one import covers every copy of that release. Importing a
  zip again changes nothing, and a set is never replaced.
  Symbol copies use APFS cloning when possible. Development `--no-deploy` builds are archived
  too, so source-feed and remote-test artifacts have symbols before installation. Distribution
  and sign-only builds are excluded. Archives currently have no automatic pruning; retention
  must account for reports and published builds before any future cleanup. By hand: match a frame's `binaryUUID` to
  `dwarfdump --uuid`, then `atos -arch arm64 -o <DWARF file> -l 0x100000000 0x100000000+<offsetIntoBinaryTextSegment>`
  (an executable's text segment starts at 0x100000000).
  Checked on xrTimer 2026-10-09: with the build folder's dSYM already replaced by a newer build,
  the archived one resolved the crash to its closure and line.
- **The `.ips` itself** (full crash log, Apple's frames symbolicated; the only report on tvOS) is
  pulled from each device by the Apparition Store's poller (`devicectl … --domain-type systemCrashLogs`,
  also while the device is locked) and shown beside the traces. `debugtrace-symbolicate` reads an
  `.ips` too. The Apparition Store links it to the trace of the same crash by app, pid and time.
- **Agents** reach all of this through the Apparition Store's `bin/crash-reports` (`list`, `show`, `done`):
  `~/Projects/CLAUDE.md` tells them to look there first and, once a crash is fixed and verified, to
  move what they investigated to the Trash with `done`, never `rm`.
- No wire-format change: the store verifies any listed file, and `crashes/` is just more files.
- **Testing:** a simulator never delivers MetricKit diagnostics (checked on the visionOS 27
  simulator: the app crashed, nothing arrived in 90 s). Use a device. To exercise the pre-27
  `MXMetricManager` path on a 27 device, launch with `DEBUGTRACE_LEGACY_METRICKIT=1`
  (`devicectl device process launch --environment-variables '{"DEBUGTRACE_LEGACY_METRICKIT":"1"}'`);
  verified on the Vision Pro, 2026-10-09. Fault injection: crash once per install, then relaunch.
- Measured on the Vision Pro with a `build-and-sign --no-mcp` build: the crash was delivered
  and uploaded within seconds of relaunching the app.
- MetricKit sends no report for every event (hangs need the device to be sampling), and the
  lead-up to a crash is only in `breadcrumbs*.jsonl`. The `.ips` itself stays on the device:
  `xcrun devicectl device copy from --device <d> --domain-type systemCrashLogs`.

**Limits, which no code here can lift:**

- The buffer and the system-log capture both cover only the current run. `DebugBreadcrumbs` is the one
  thing that persists across launches, so a crash's lead-up lives there.
- `system-log.txt` holds info level and up, from `configure` on, up to the capture's caps
  (see `logging-and-privacy.md`). Where the capture can't start, it is read from
  `OSLogStore`, which never returns `.debug` entries and loses `.info` ones within minutes.
  The app's own lines, debug included, always come from the buffer.
