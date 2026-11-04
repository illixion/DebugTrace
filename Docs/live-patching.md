# Live code patching (`inject`)

Edit a Swift file, call `inject`, and the running app has the new code in seconds. App setup is
nothing for the patching itself, and one line per view for SwiftUI refresh (last section).

Edit a Swift file, call the `inject` tool, and the running app has the new code in about three
seconds with its state intact. No rebuild, no relaunch, no debugger (LLDB `expr` was tried and is
too slow). **Measured on a Vision Pro (visionOS 27.2, TXM):** rewrite 15 ms, compile 0.9 s warm
(6 s first), sign 0.3 s, load 0.2 s.

```
build-and-sign --run --mcp --inject      once: builds so functions are replaceable, launches, records the build
(edit Foo.swift as usual)
inject                             the `apps` MCP tool: patches what changed since the last injection
inject {run: "return model.speed"} also evaluates a Swift function body afterwards, result in `output`
```

**`inject` gets the app into a patchable state by itself.** When it can't patch directly, it hands the call
to `apparition inject` on this Mac (Apparition's command line, found as `$APPARITION_CLI`, `~/.local/bin/apparition`
or a build of the checkout), which:

- **app not running, or running a build without `--inject`:** rebuilds it with `--inject` as its last launch
  did (the launch record's repo, device, platform, backend and JIT) and relaunches it. The edits are then built
  in, so nothing is left to patch, and the app's state starts over; the reply says `relaunched`. A `run` snippet
  still runs against the new process. The launch needs the device reachable from this Mac (a headset worn).
- **Apparition backend:** attaches as the app's debugger for the call, patches, detaches.

So the first `build-and-sign --run --mcp --inject` above is optional: calling `inject` does it. With no `app`,
it takes the latest app launched for live patching. Nothing else hands off: an ambiguous app name, a refused
token or a refused patch comes back as before. The Store's patch route passes `--no-launch`: it never builds.

Edit and inject as often as you like: **what a patch added is part of the running app from then on.** A later
patch of any file, and a `run` snippet, can call a method an earlier patch added, read its statics, use and change
the types it added, change those methods' bodies, turn its statics into computed properties, or remove them.

**How it works.** The app is built with `ENABLE_TESTABILITY=YES` and `-Xfrontend
-enable-implicit-dynamic -enable-private-imports`, which makes every function replaceable and lets
a patch reach `private` members. For each changed file `Tools/debugtrace-inject/Rewriter` (a
SwiftSyntax tool built on first use against the Xcode toolchain's own SwiftSyntax, no package to
fetch) diffs the token stream against the file as the running app has it and emits
`@_dynamicReplacement` extensions for function and computed-property bodies that changed, copies new
methods as they are, and **refuses** what a patch cannot do (below). `debugtrace-inject` compiles
that with the module's own compiler arguments (recorded from `xcodebuild`'s log by `capture`),
`build-and-sign --sign-dylib` signs it with the development identity (`DEBUGTRACE_BAS` names another
signer, a command with its arguments: `DEBUGTRACE_BAS="apparition build"` for Apparition's Rust port),
and the app `dlopen`s it through `_inject`. Later patches override earlier ones; a function changed back is replaced again
with its original body, because the diff is against the last-injected state (`build/inject/live/`),
not the build. A relaunch (`_patches` empty) resets that state to the build.

**Every patch is a module, and later ones import it.** A patch compiles as `DebugTracePatch_<module>_<n>` (`n`
never reused while the app runs) and keeps its `.swiftmodule` in `build/inject/patches/`; the ledger
`build/inject/patches.json` lists each patch the app loaded, per source file, and what it declared. Each later
patch imports them all (`@_private(sourceFile:)` for its own file's earlier patches, `@testable` for the rest; a
package's patch imports only that package's), and so does a `run` snippet. What a patch added therefore exists
**once**, in the patch that added it: patch modules are built with the same implicit-dynamic flags, so a later
change to an added method's body is a `@_dynamicReplacement` of it, like any app function. A static a patch carries
is declared `dynamic` (implicit dynamic leaves stored properties direct), so a later patch can make it a computed
property by replacing its accessors, and every patch reads the one storage. Removing something only a patch had is
accepted (it stays in its dylib, unused), and putting it back replaces the earlier one rather than declaring it
twice; a type a patch added and a later one removed can't be declared again (rename it). Until 2026-10-24 each
patch compiled against the app alone, so a later patch of another file, or a `run`, could not see what a patch had
added, a re-patch of the same file restated its methods but lost its statics and types, and a patch-added static
could neither become computed nor be removed (found patching Madeira on a Vision Pro; tests:
`Tests/DebugTraceMCPTests/test_inject_end_to_end.py`, which patches a running macOS process). A file whose earlier
patches predate the ledger (the app was patched by an older `debugtrace-inject`) still gets the old restating
patch (`cumulative` in the report).

**What a patch cannot do**, and the reply says what to do instead and applies **nothing** (never half):
a type's header (inheritance, generics), an added or removed instance stored property or a changed initial
value, a stored property of the build turned computed, initializers, protocol requirements, new top-level
declarations other than types (a global function or `let` the rest of the app must see), and the type a `some …`
result returns (a SwiftUI view's structure: see [below](#changing-a-swiftui-views-structure)). The same holds for
what an earlier patch added: once loaded, its types' layout is fixed like the build's. **Most edits that touch a
type still go live**, so check before promising a rebuild:

- a **new type**, top-level or nested in an existing type, comes along whole;
- a new `static let`/`static var` with a value is carried (extensions may hold statics), as `dynamic` storage that
  later patches share, may make computed, or may remove;
- a new `let name: Type = value` becomes a computed property in the patch (re-evaluated per read, so keep
  the value pure; only patched code can see it; a `var`, or a `let` without a type, is refused);
- **new per-instance state** (a `@State`, a `var`) on a type the app has: an instance's layout is fixed, so
  put the state in a new `@Observable` (or `ObservableObject`) class, hold it in a `static let` on the type (one
  shared instance is fine while iterating), and read it from the patched `body` or method. Only the shared,
  not per-instance, state is possible this way; a per-instance need that must survive relaunch is a rebuild;
- **to change what a type is** (`struct Foo: UIViewRepresentable` → `struct Foo: View`, new generics): leave
  `Foo`, write the new shape as a new type and patch the body of whatever creates it to use that one. The old
  type stays in the app, unused. Found when a Longwave agent rewrote a view's conformance and gave up on
  live patching (2026-10-08).

Two more reasons an `inject` fails that are not the edit's fault, both now said in the reply:
with no `files` it diffs **every** changed source file, including ones another agent changed in a shared
package (RAVESDK), and one refused file blocks the rest, so pass `files` with just yours; and a build that
replaced the modules a patch compiles against without the patching flags, which shows as "module … was not compiled for private import".
`build-and-sign --inject` builds into its own `build/DerivedData-inject` so a plain build or deploy can't do that (it
used to share `build/DerivedData`); it still happens after an `xcodebuild` pointed at that directory by hand, or for an app
launched before the split. Relaunch with `--inject`.
**`#if` is evaluated, not refused.** `debugtrace-inject` turns the module's recorded arguments into a
build configuration (target triple → `os`/`arch`/`targetEnvironment`, `-D` conditions, `-swift-version`,
feature flags, and `canImport` against the -I/-F paths, the SDK's frameworks and its module maps) and the
rewriter keeps only each `#if`'s active branch (`SwiftIfConfig.removingInactive`) before diffing, so a
whole-file `#if os(visionOS)`, `#if DEBUG` in a body or `#if canImport(AppKit)` patch like any other code;
a change only in an inactive branch patches nothing. A condition it can't settle (a versioned
`canImport`) leaves that file's `#if`s refused, as before. Verified on Oneiros's
`GameSessionLifecycle.swift` (wrapped whole in `#if os(visionOS)`), 2026-10-07. A loaded dylib cannot be unloaded: undo by
editing back and injecting again.

**Security: signing, not the token, is the gate.** The OS loads a dylib only if the team that signed
the app signed it, so a client holding the bearer token (a sniffed LAN request, a made-up client
name) still cannot make the app run code without the signing key. On top of that: `_inject` is
`destructive`, needs the on-device approval like every command **plus its own prompt**
("Allow code changes?": `DebugApprovalRequest.purpose == .codePatching`, asked for **every
patch** (and for each `run` snippet), with the client's label for it and its size; "Allow This Patch" /
"Allow for 15 Minutes" / "Don't Allow". "Allow for 15 Minutes" lets that client name patch (and `run`)
again without asking for 15 minutes (`DebugApprovalDecision.allowanceWindow`), in memory only, so a
relaunch asks again, and it covers nothing but patching: screen capture keeps its own window. Nothing
else is remembered: not for the build, not for the launch, and a decline covers that patch only; it does not count toward the silence offer; `DebugTraceServer.codePatchingEndpoints` lists the gated names),
refuses in release privacy mode,
and the product is separate so a **submission build leaves it unlinked** (code that loads
executable code at runtime is not something to ship to the App Store; `register` also no-ops in
release). No app needs to link anything: `build-and-sign --inject` compiles the runtime with the app's own
compiler arguments (`debugtrace-inject runtime`), embeds it as `Frameworks/DebugTraceInject.dylib`
(signed with the rest of the bundle), and `DebugTraceServer.start()` loads it when present
(`DebugPatchRuntimeLoader`; development privacy mode only). A build without `--inject`, and every
App Store build, has no such file. Layers of opt-out: don't pass `--inject`;
`DEBUGTRACE_INJECT=off` in a repo's build-signing.conf refuses the flag; `Configuration.loadsPatchRuntime
= false` in the app; release mode never loads. Linking `DebugTraceInject` and calling
`register()` still works for an app that wants it compiled in. `--inject` also sets
`DEAD_CODE_STRIPPING=NO`. Verified on the real xrTimer (28 s build+deploy, no source change).

**Seeing whether it is on.** `apps` lists `inject: {ready: true | false | "unknown"}` per app without contacting the app. A live console session record provides the `injectDir`; if a shell runner reaps the console streamer while the app remains active, Bonjour reattaches that record only when bundle id, device and build key id match. A Bonjour app with no matching record stays `unknown`, and dormant records are not listed unless the matching build advertises.

**`run` sees what patches see.** A snippet compiles against the app module with an `@_private(sourceFile:)` import
per source file, so it reaches `private` members (`TouchControlsHost.window?.isHidden = false`), and against every
loaded patch the same way. Two files' `private` members with the same name are then both in scope; qualify, or
reach one through a patched method. It costs nothing measurable (400 imports type-check as fast as one).

**Costs to know.** Implicit-dynamic makes every call to a replaceable function indirect and blocks
inlining, so an `--inject` build is not the shipping binary's performance: Oneiros spent 28-35% more
CPU in its frame work (measure with a normal build). `INJECT_SCOPE=app` (a repo conf, or the
environment) applies the flags to the app's own module only, via a `$(DTINJECT_FLAGS_$(WRAPPER_EXTENSION))`
macro that is empty for package targets: packages stay fully optimized and cost half as much in
Oneiros (+11-15%), but their code can't be patched, and `inject` refuses such a file with a hint
(`capture --scope` records which). A patch compiles per module, with that module's flags, so changes in several packages are
several dylibs. Not yet checked on a device: generics-heavy code, iOS.

## Gotchas found building it

So they are not rediscovered: without `-enable-testing` the
replaceable functions are `hidden` and loading fails with "symbol not found in flat namespace
…Tx"; `swiftc -emit-module-path … -o app` does not relink the executable, so emit the module
separately; an unsigned or ad-hoc dylib is refused ("missing code signature") while one signed
with the dev cert after install loads, including from the app's `tmp/`; an incremental build prints
no compile command for an up-to-date module, so `capture` keeps what an earlier build recorded
(`rm -rf build/DerivedData-inject` if the record is missing). `-enable-implicit-dynamic` makes functions and
computed properties replaceable but not stored ones: `@_dynamicReplacement(for:)` of a stored static compiles and
silently replaces nothing, hence `dynamic` on the statics a patch carries. The mangler abbreviates repeated words in
an identifier, so a replacement's name is not a substring of its symbol: demangle first. And the rewriter binary is
named after a hash of its sources (`~/.local/state/debugtrace/bin/debugtrace-rewrite-<hash>`), so a worktree and the
main checkout never run each other's.

**A replacement keeps the isolation of what it replaces.** An actor's isolation is part of a method's type
(`(isolated Library) -> …`), and a member of an actor's extension is isolated unless it says otherwise, so a
replacement that dropped `nonisolated` was looked for under the wrong type: "replaced function 'subtitleStream(…)' of
type '(isolated JellyfinLibrary) -> …' could not be found" (Hypnos on a Vision Pro, 2026-11-04). A dropped `nonisolated`
on a computed property compiled, and the replacement could then read the actor's state from outside it. The rewriter
now keeps `nonisolated` (with its argument, `nonisolated(nonsending)`), `consuming`/`borrowing`, and restates an
enclosing extension's attributes and `nonisolated` (`nonisolated extension SomeActor`, `@MainActor extension Plain`)
on the patch's extension, which new methods copied from it keep too. Global-actor isolation (`@MainActor`, or
`-default-isolation MainActor`) is inferred from the replaced declaration by the compiler either way. Test:
`test_10_…` in `test_inject_end_to_end.py`, an actor and a `@MainActor` class patched in a running macOS process.

## Making SwiftUI redraw after a patch

A patch replaces a function body in memory. SwiftUI calls a view's `body` again only when an
input of that view changes, so a patched `body` can sit unused until something recreates the
view (a tab switch does). Nothing refreshes automatically: an app opts in with one of three
tools from `DebugTraceUI` (`DebugPatchRefresh.swift`). The app links `DebugTraceUI` and
`import DebugTraceUI`; nothing else. The runtime posts a notification after each load and
these listen for it by name, because the runtime is embedded, not linked. All three do
nothing when no patch has loaded, so they can stay in an App Store build.

**1. Keep state, refresh one view.** Declare it in the view whose `body` you are patching:

```swift
struct TimerView: View {
    @PatchRefresh var patchRefresh   // never read; declaring it is enough
    @State private var seconds = 0
    var body: some View { ... }
}
```

The view's `@State` survives and its `body` re-runs after each patch. A child re-runs only if
its own inputs changed, so declare it in each view you edit.

**2. Rebuild a screen.** At the point where the screen is created:

```swift
SettingsScreen().rebuildsOnPatch()
```

Everything under it is recreated: `@State` is lost and `onAppear`/`task` run again.

**3. Reopen the window** (for an app with no tabs to switch). On the root view of a
`WindowGroup(id:)` (not a single `Window`, so a copy can open); not available on tvOS:

```swift
WindowGroup(id: "main") { ContentView().reopensWindowOnPatch("main") }
```

After each patch a copy of the window opens and the old one closes. State in models
survives; `@State` in the old window does not.

**Verified on a Vision Pro (Hypnos Settings screen, 2026-10-07)**, patching a header's text with the header
on screen and no navigation:

| Setup | Result |
|---|---|
| `@PatchRefresh` in the patched view, patching that view's own `body` | refreshed |
| `@PatchRefresh` in the patched **child** | refreshed |
| `@PatchRefresh` only in the **parent**, patching a child's `body` | **not refreshed** |
| `.rebuildsOnPatch()` around the patched child | refreshed |

So declare `@PatchRefresh` in each view whose `body` you edit (or wrap a screen in `.rebuildsOnPatch()`);
a parent's opt-in does not reach a child. A row that SwiftUI creates later (a lazy list row scrolled into
view) evaluates the patched code when it appears, with or without any of this: test with the view on
screen when the patch loads. **Not yet verified:** `.reopensWindowOnPatch`.

## Accepted, but not what the source says (`warnings`)

A patch replaces bodies and adds declarations; it cannot change how something is declared or laid out.
Edits like these are accepted, so `inject` replies `ok` with a `warnings` list (also when nothing was patched):

| Edit | What happens |
|---|---|
| a function's signature, generics, `static` or `mutating` changed | added as a new function; every caller in the app still calls the old one: patch the callers, or keep the signature |
| `@MainActor`, `nonisolated`, `final`, `override` or another attribute changed | the body is replaced, the declaration is not: an edit that changes only that does nothing |
| stored properties or enum cases reordered | the app keeps its order (layout, tags, `allCases`); a patch compiles against the app's own types, so nothing crashes |

| the initial value of a static an earlier patch added changed | the running app keeps that storage and its current value; assign the new value from a patched method or `run` |

Adding, removing or changing an enum case is refused (`case x` in `because`), not warned. A warning that
the edit is the one you made means it did **not** take effect; rebuild, or restructure as the entry says.

**Where these rules live.** This page is the reference. `~/Projects/CLAUDE.md` summarises it for every session
under `~/Projects`, the `apps` MCP `instructions` and the `inject` tool description (`Tools/debugtrace-mcp`) say it
at the point of use, and the refusal and warning texts (`Tools/debugtrace-inject`) say it per edit. When behavior
changes, change the page and those summaries together.

## Changing a SwiftUI view's structure

A view's structure is its type: `Text("a")` and `Text("a").padding()` are different types, and so are the two
branches of an `if` holding different views. A patch can change values inside a view freely (text, colors,
numbers, the conditions of an existing `if`) but **not the type**, and `inject` refuses an edit that changes it,
naming the declaration and both types (`was`, `now`).

Why, measured 2026-10-24. In an `--inject` build every replaceable `some View` result is erased (SwiftUI's `View`
declares `@_typeEraser`): the build and each patch hand their view to `AnyView(erasing:)`, which wraps it in SwiftUI's
`DebugReplaceableView`. That is why a structural edit **draws** after the patch, and why Madeira's
`VisionWindowOpener.body(content:)` gaining an `.overlay` looked fine on the Vision Pro. But each view node SwiftUI
already made keeps the type it was made with, and when SwiftUI reattaches such a node it force-casts:
Apparition (tvOS) crashed on the first tab switch after its toolbar `Label` gained `.fixedSize()`, with "Could not
cast value of type DebugReplaceableViewStorage<…new…> to DebugReplaceableViewStorage<…old…>"
(`DebugReplaceableViewChild.updateValue()`). Reproduced on a tvOS 27 simulator with Apparition's shape (a `TabView`
of `NavigationStack`s with a toolbar): `.fixedSize()`, `.labelStyle(.titleOnly)` and a wrapping `VStack` each
crashed on the tab switch; changing the button's text did not; and the same type changes survived repeated tab
switches when the view's identity was renewed right after the patch (`.id`, which `.rebuildsOnPatch()` does). In a
plain `NSHostingView` on macOS the type changes redrew without crashing, so "it drew" proves nothing.

Other opaque results are not erased (`some Scene`, `some ToolbarContent`, `some Commands`, `some Shape`,
`some ShapeStyle`, `some Gesture`, your own protocols), and there the running app keeps the type it resolved first
(it is cached in the conformance's witness table): a new type is read as the old one, which crashes or draws stale
content. Those changes are refused outright.

What to do instead:

- change values, not structure; a new piece of UI can go in a **new view type** whose body you write once, then
  change only its values (adding that type to an existing body still changes the body's type);
- if a `.rebuildsOnPatch()` (or `.reopensWindowOnPatch(…)`) covers **every** place the view is shown, it is made again
  after the patch, which is safe: call `inject` again with `allowViewTypeChange: true` (the reply still warns, and
  `@State` under the modifier resets). `@PatchRefresh` does not help: it re-runs the same node;
- otherwise rebuild with `build-and-sign --run --mcp --inject`.

How it is checked: for each replaced function or computed property whose result is `some …`, `debugtrace-inject`
compiles the patch to SILGen twice, alongside the real compile, as it is and with the old bodies, and compares the
type handed to `AnyView(erasing:)` (or, for a result nothing erases, the type the function returns). The check costs
no wall time (it runs in parallel). If the old body no longer type-checks, the patch goes through with a warning.

## When an edit patches nothing

`inject` replies `nothingToPatch: true` when no function or computed-property body changed in code this build
compiles: the edit is a comment, whitespace, or a branch of an `#if` that is off for this build (a
`#if os(tvOS)` block on a visionOS build; Hypnos's `CacheSettingsSection` has one). Nothing is sent to the
app and the file is recorded as current. Edit the branch the build compiles.

## Large patches

A patch for a big SwiftUI `body` can be over a megabyte: the symbol table carries the body's mangled
generic types (about 800 KB for Hypnos's `SettingsTabView`), more than the server's 1 MiB request limit allows.
The `inject` tool sends such a patch as raw DEFLATE with its inflated size (`encoding=deflate`, `bytes`),
and `_inject` inflates it into a buffer of exactly that size. Ordinary patches go as before. The runtime that
does the inflating is embedded at build time, so an app launched before this existed says to relaunch with
`build-and-sign --run --mcp --inject`.

## Apparition native entry backend (experimental)

`build-and-sign --inject-backend apparition --run --mcp` builds without
`-enable-implicit-dynamic`. It keeps testability/private imports and records native
entry symbols and their original instructions from the exact Mach-O products. Its
DerivedData is separate from both ordinary builds and dynamic-replacement builds.
The default `--inject` backend remains `dynamic`.

Declare a small, synchronous top-level boundary before building (or put the same attributes on a method of a non-generic top-level struct):

```swift
@_silgen_name("debugtrace_entry_update")
@inline(never)
@_optimize(none)
public func updateBoundary(_ input: Int) -> Int { input + 1 }
```

Use unique `debugtrace_entry_` names across the app and packages. The boundary is
intentionally not optimized: its body must not acquire inlined or specialized copies
that would retain old behavior. Keep it small; code outside these boundaries retains
its normal optimization settings. This removes global replacement instrumentation,
but is **not a measured application-performance claim**. It does not make arbitrary
optimized functions patchable.

Edit the boundary's body, then on the build Mac:

```sh
apparition inject com.example.app --device AVP --file Sources/Update.swift
```

The CLI verifies the live DebugTrace session and PID (rebuilding and relaunching the
app first if it isn't running a patchable build, unless `--no-launch`), attaches Apparition, invokes the
same compile/sign/approval path as MCP `inject`, then detaches. `DEBUGTRACE_MCP` can
name the installed `Tools/debugtrace-mcp`; otherwise the CLI uses
`~/Projects/DebugTrace/Tools/debugtrace-mcp`. An ordinary dynamic build uses the same
CLI command without debugger attachment. `--run` accepts the usual Swift snippet.
MCP `inject` hands an Apparition-backend build to this command by itself. To patch through
MCP with your own debugger instead, run `apparition jit <bundle-id> --attach --device AVP`
first and leave it running until the call completes.

The patch is still a development-signed dylib, loaded by dyld. This backend uses
Apparition's debugger write access to redirect native entries; it does not implement
an anonymous-memory Swift JIT or replace dyld. `_inject` accepts `backend: apparition`
only through the existing code-patching approval. A signed manifest inside the dylib
binds each entry to its original image UUID and instructions. `_patches` reports
`debuggerAttached`; app listings report the locally recorded backend without querying
any app.

The private JIT26 extension `x16=0x4151` receives up to 64 fixed records (target address,
16 expected bytes, 16 replacement bytes). During one all-stop breakpoint Apparition
validates all records, refuses overlapping entries or a thread stopped inside an
entry, checks expected instructions, writes and verifies the redirects, and restores
attempted writes if one fails. An absolute ARM64 jump handles replacements beyond
branch range. Build capture refuses entries shorter than 16 bytes or with a call in
the overwritten prologue, which could leave an active return address inside it. Code
and metadata remain loaded for the process lifetime. Never kill or detach a debugger
mid-transaction; a transport or rollback failure requires relaunching the app.

Supported edits are body changes at these boundaries (top-level functions, and instance, mutating or static methods of non-generic top-level structs without protocol conformances) and **new top-level type
generations used by a changed boundary**. Later patches and snippets can import those
generations through the existing patch ledger. Keep an old generation unchanged and
introduce another named type to change its shape. Existing object layouts, protocol
requirements, signatures, initializers, generic/async/throwing boundaries, class and generic-receiver methods, protocol dispatch,
opaque results and arm64e remain unsupported. There is no automatic state migration.
One call patches one module; unsupported changes are refused before loading. This
backend currently requires thin arm64 build products.

### Explicit state generations

An application can prepare a stable storage slot before its initial build and
replace the value it contains through a patched boundary. For example, Apparition
Lab's `Lab/EntryWorkflowState.swift` has a `DebugPatchStateSlot` containing a
`EntryWorkflowStateV1` value and a synchronous main-actor entry taking and returning
`Int`. The slot and entry keep their original layouts and signatures. A patch adds
`EntryWorkflowStateV2`, converts a V1 snapshot into a V2 candidate, validates and
updates the candidate, then publishes it through the slot. Later calls read V2 and
retain its added fields. A later patch can import V2 from the patch ledger and
convert it into a separately named V3 with different fields.

`DebugPatchStateSlot` is an opt-in main-actor class in the `DebugTrace` product.
Declare it in the initial build. It owns the erased payload and exposes typed
`read`, `update` and `migrate` operations; no public setter can bypass publication.
For example, inside a synchronous patched boundary:

```swift
let value = try slot.migrate(from: "v1", as: StateV1.self, to: "v2",
    transform: { StateV2(total: $0.total, history: []) },
    validate: { candidate in
        guard candidate.total >= 0 else {
            throw DebugError(.invalidArgument, "invalid total", hint: "supply nonnegative state")
        }
    })
```

The slot checks both the generation name and exact declared Swift type. A name
already committed in that slot cannot later denote a different Swift type.
`read(generation:as:)` returns a value snapshot; `update(generation:as:transform:validate:)`
keeps its type and generation; `migrate(from:as:to:transform:validate:)` requires a
different generation name. Use `generation` to choose between an update and a
migration. Each successful publication increments `revision` once, starting at
zero. A generation/type mismatch, a thrown transform or failed validation leaves
the payload, generation and revision intact. Reentrant slot access during either
closure throws `DebugError` with a hint. Application validation errors are
propagated unchanged. The API cannot enforce value semantics or undo side effects.

Field mappings remain explicit application code. The runtime does not find
instances or rewrite heap objects. Keep each generation's declaration unchanged.
Keep the slot behind one owner and route every access through its boundary; typed
instances must not escape into callbacks, tasks, views or other objects that would
keep using a previous generation. Use scalar results or another unchanged external
interface. This pattern belongs outside a stateless optimized implementation group.

The initial supported pattern is a single main-actor slot with value payloads:

1. Serialize every read, migration and write on the main actor, without `await`.
2. Read the current generation with the slot's checked API. Refuse an unrecognized value
   without replacing it; never silently reset it or force-cast it to an old type.
3. Construct a separate candidate using value data. Validate it before assigning
   it. Rejection leaves the slot's old value intact. A struct containing mutable
   reference objects is not an independent snapshot; do not mutate shared objects,
   perform I/O, invoke callbacks or start tasks while preparing the candidate.
4. Assign once after success. This is the application operation's publication
   point. It is separate from the debugger's code-entry transaction.

Migration happens lazily on the first successful call through the new entry,
after the patch has loaded. A refused candidate leaves the **new code installed**
and the old state intact so it can retry. Putting a migration in `inject --run`
does not make it transactional with code publication: the snippet runs after entry
replacement. Rolling the entry body back also does not roll back state. Old code
must refuse a newer payload, or a forward patch must supply an explicit reverse
conversion. Main-actor serialization covers this synchronous example; it does not
establish safety for workers holding old state or for arbitrary active frames.

The reproducible device experiment is in Apparition's
`scripts/test-entry-state.py`, with complete replacement sources under
`Lab/Patches/State*.swift`. Launch a fresh Apparition Lab with
`--inject --inject-backend apparition --run --mcp`, then run the script on the
build Mac with `--device AVP`. It restores its edited source in `finally`; relaunch
the baseline lab before repeating. The live app finishes with V3 data and the
original entry refusing it. Relaunch also resets the in-memory slot; persistence
across relaunch requires an application storage format and its own migrations.

Verified on physical AVP through `apparition inject` on 2026-10-31: starting with
V1 total `15` at revision `2`, a rejected candidate returned `-2` and kept both
unchanged; V2 calls produced `17:1:migrated` then `20:2`; V3 imported the
patch-defined V2 and produced `24:[2, 4]` at revision `5`. A subsequent validation
failure after appending to the candidate's array kept total `24`, history `[2, 4]`
and revision `5`. The next update produced `25:[2, 4, 1]` at revision `6`.
Restoring the original body returned `-1` while V3 still held total `25` and
revision `6`. All calls used the same running process. These observations
cover this owned value-slot example, not arbitrary application state.

The slot API covers one owned value at a time. Multiple slots would need one
publication owner and a combined commit; workers would need a proven quiescence
or snapshot protocol. General class layout
replacement, SwiftUI state/identity migration and automatic instance discovery
remain separate work.

### Observed optimized callers

Apparition backend builds also request Swift/LLVM optimization remarks. Capture
collects the known module/source `.opt.yaml` outputs into
`build/inject/optimization-records/` (before the final source-provenance snapshot)
and indexes them in `build/inject/callers.json`. Existing records are retained
across incremental builds. The index includes record digests, source fingerprints,
and the build's entry-image UUIDs/instructions. Compiler records are not trace
uploads or app logs.

Query the compiled source location before considering a broader patch:

```sh
Tools/debugtrace-inject/debugtrace-inject callers --dir /path/to/App/build/inject \
  --file Sources/Model.swift --line 42 --transitive
```

Without `--line`, the query includes observed callees throughout that file.
`--transitive` follows recorded caller declaration locations; when a specialization
remark lacks that location, `unresolvedCallerSymbols` lists the continuation it
cannot follow. `sourceMatchesBuild` compares the current file to the capture's
fingerprint. Results refer to the captured build, even after successful patches.

**This is diagnostic evidence, not a complete invalidation graph.** Every reply
has `complete: false`. Missing edges do not establish independence. LLVM-only
records may lack source locations, some compiler transformations have no remark,
and retained incremental records can over-report dependencies after a declaration
is removed. Counts of unparsed relevant records are included. The query never
relaxes boundary restrictions or authorizes writes. General optimized patching
still needs complete dependency coverage, ABI checks, and replacement of all
required callers/specializations before publication.

### Recompiling a private optimized implementation group

A helper graph can be recompiled safely as a unit without treating optimizer
remarks as complete. Put it in a dedicated Swift file containing only imports,
private enums whose names begin with `DebugTraceImplementation`, and explicit
native entry functions. For example:

```swift
private enum DebugTraceImplementationMath {
    @inline(__always)
    static func leaf(_ value: Int) -> Int { value &* 3 }
    static func caller(_ value: Int) -> Int { leaf(value) &+ 1 }
}

@_silgen_name("debugtrace_entry_compute")
@inline(never)
@_optimize(none)
public func compute(_ value: Int, _ offset: Int) -> Int {
    DebugTraceImplementationMath.caller(value) &+ offset
}
```

Declare the namespace and entry functions before the initial build. Helpers retain
the module's normal optimization, including inlining and constant specialization
inside the group. Generated replacement entries also use the module's normal
optimization: they may inline their newly compiled helpers because the entire
closed graph is regenerated and audited together. They retain `@inline(never)`;
the original built entries still require `@_optimize(none)`. Ordinary boundaries
outside closed groups retain that restriction in their replacements too.
Editing a helper causes **every entry in that file** to be
regenerated, including entries whose bodies did not change. All helper code is
compiled into the new patch module, so new entry calls use that generation instead
of the old optimized helpers. Private helper signatures and helper additions/removals
can change together with their internal callers; public entry signatures stay fixed.
The reply lists automatically regenerated entries in `recompiled` and namespaces in
`implementationGroups`.

The supported group is deliberately state-free: namespaces contain static,
synchronous, non-generic functions only. Functions accept and return scalar types
(`Int`/`UInt` widths, `Bool`, `Float`, `Double`, `String`, or `Void`), with no default
arguments or callbacks. Expressions may use parameters, local values, direct calls
to group helpers, scalar operations and explicit `Swift` scalar constructors.
Stored state, nested types, protocol conformances, external state/calls, closures,
macros, local functions, namespace metatypes and escaping helper references are
refused. Scalar control flow such as `if` and `switch` is allowed when its conditions,
patterns and bodies stay within the same local values and operations. Keep models,
endpoint registration and UI in another file, passing scalar inputs to the group and
applying its results there. Existing active frames may
finish their old generation; the patch is not a migration of live state.

Before compiling and signing the dylib, the driver compiles **both the prior and
replacement groups** to raw SIL and verifies entry bodies and referenced symbol
ownership. Calls or global accesses outside Swift and the new patch module are
rejected. This catches semantic dependencies a syntax check alone would miss, such
as an application-defined operator behind scalar arithmetic. Both generations must
pass, since an old external operation could have retained a callback. No compiler
remark can override this check. Separate files in the same patch may still use the
ordinary boundary backend; only group files receive this additional audit.

The closed audit refuses existential, dynamic and key-path dispatch. These can
invoke an external getter or callback without a direct `function_ref`; a typed
local must not bypass symbol ownership checks. A private single-file group can
retain concrete protocol witnesses emitted by the compiler for scalar operations.

Entry size/prologue checks still apply: the original entry needs at least 16 bytes,
and cannot make a call inside the overwritten prologue. A very small forwarding
wrapper can fail that check. Publication remains one debugger-coordinated entry
transaction, with signed code and the existing device approval. This feature does
not support arbitrary optimized functions, cross-module caller replacement, class
layout changes or automatic state migration.

### Covering optimized callers across source files

An opt-in **implementation domain** extends the closed helper graph across files
in the app module. Put its sources directly in a directory whose name starts with
`DebugTraceImplementation` followed by letters, digits or underscores, for example:

```text
Sources/DebugTraceImplementationMath/
  Leaf.swift       // internal enum DebugTraceImplementationLeaf
  Caller.swift     // internal enum DebugTraceImplementationCaller
  Entries.swift    // public, explicit native entry boundaries
```

Use implicit or explicit `internal` visibility on these namespace enums. They
otherwise follow the private implementation group's scalar/String restrictions.
The namespaces and entries must exist in the initial build. Helpers can call
helpers in other files **within the same domain**. Keep the domain's namespaces,
aliases, extensions and references inside that directory; all application callers
use its public entries. New files and new entry roots require rebuilding.

Editing any member file automatically includes **every captured Swift file in
that domain**, even with `--file Leaf.swift`. This includes edits in peer files;
the directory is one compilation and publication unit. Every root is regenerated
and redirected together, so optimized cross-file inlining and constant
specializations inside the domain belong to the new patch generation. Generated
helpers are private to their patch source. Several independent domains can share
a transaction, up to the existing 64-entry limit. A domain is never split across
transactions.

This coverage comes from inspecting the complete captured app module, rather than
assuming optimizer remarks contain all edges. Before signing, the driver:

1. Validates the domain declarations and expressions and requires every captured
   source input, including generated Swift, and the captured compiler driver and
   frontend fingerprints. Rebuild older captures with current tools before using
   a domain. The captured build products, SDK and compiler inputs must remain
   unchanged.
2. Compiles whole-module raw SIL for the original build, current live sources and
   candidate sources. Original build inspection prevents a source edit from
   hiding a caller already optimized into the binary. Unselected files use their
   captured live sources, so unrelated edits on disk are not included.
3. Checks resolved incoming uses and outgoing dependencies. Domain bodies may
   reference their own helpers and Swift; external operators, state, callbacks,
   helper metatypes and callers outside the domain are refused. It compares
   helper declarations against an isolated domain compile, and rejects external
   namespace references, aliases, extensions and conformances.
4. Checks other captured modules for `@testable` or `@_private` imports of the app
   module. It audits both generated patch generations with the existing raw-SIL
   symbol ownership check before producing a dylib.

These checks also run when patching an unrelated entry in an app containing a
domain, so later patches cannot introduce a caller that bypasses it. A `run`
snippet receives an additional SIL check: call the domain's stable entries;
direct helper or helper-metatype access is refused. Conditional branches outside
the domain are inspected conservatively for namespace references and privileged
imports, even if currently inactive. Domain edits use frozen source snapshots for
rewriting, coverage, compilation and the live-source ledger; edits made while
waiting for approval remain pending for the next injection.

The CLI/MCP result reports `domainCoverage` with the namespaces, inspected
generations and `recompiledSources`. This is scoped evidence for the captured app
module and snippet. `callers.json` remains an incomplete diagnostic graph; this
feature does not authorize arbitrary optimized functions, generic helper graphs,
cross-module helper callers, escaping work or dynamic symbol lookup/unsafe entry
aliasing. Manual runtime loading or code changes outside this pipeline invalidate
its coverage assumptions. Active calls may still finish their old stateless
generation. State migration remains a separate application operation.

App-module macro expansions are currently refused: recompiling their source does
not establish what a plugin emitted during the original build. Private single-file
groups remain available in apps using macros. This includes SwiftUI `@State` on
toolchains that implement it as attached macros; the lab stores its `State`
dynamic properties explicitly to keep its app module eligible. Supporting these apps with whole-module
coverage requires retaining the compiler's actual expanded build inputs or a
dependency record from that same compilation, rather than rerunning plugins.

Domains require direct lowered calls throughout their helper and entry bodies.
Some otherwise scalar operators (for example wrapping integer multiplication on
visionOS) lower through a protocol witness and are refused in a domain. Use
checked scalar operations there, or keep that implementation in a private
single-file group, whose audit permits concrete compiler-emitted witnesses while
still refusing existential and dynamic dispatch.

Whole-module audits add compilation cost proportional to the app module. They
can refuse an app whose complete source inputs cannot be recompiled with captured
flags. Existing private single-file groups remain available without this broader
coverage audit. Apparition's `scripts/test-entry-domain.py` reproduces the
cross-file leaf change, helper signature change, outside-caller/snippet refusals
and restoration on a fresh AVP lab launch.

Verified on physical AVP on 2026-11-01 through the native CLI, in one process:
selecting only `Leaf.swift` changed both entries from `31/131` to `71/171` through
the unchanged `Caller.swift`; changing the leaf signature and its caller yielded
`73/173`; restoration returned `31/131`. An outside entry trying to call the
helper and a module-qualified snippet trying to bypass the roots were both
refused. The independent outside entry kept returning `11` throughout.

### Measuring execution cost

The native backend removes implicit-dynamic instrumentation from the build; it
still has a fixed cost at explicit boundaries. Original boundaries are deliberately
unoptimized, and a patched entry adds an indirect jump into the loaded dylib.
Place the computational loop **inside an optimized implementation helper** and
cross the boundary once per batch. Calling a scalar boundary for every arithmetic
operation magnifies call overhead and lost inlining.

An interleaved Vision Pro Lab measurement on 2026-11-01 compared an optimized,
non-inlined reference with a patched multi-file domain in the same process.
Both computed the recurrence `x = (x * 3 + 1 + i) % 16777213`, starting at 1,
then added the same offset. Inputs varied per call; all checksums matched.
Ten trials alternated variant order, discarding the first trial. Medians were:

| Work per call | Calls per trial | Optimized reference | Patched domain | Difference |
| --- | ---: | ---: | ---: | ---: |
| 1–4 recurrence steps | 5,000,000 | 9.446 ms | 9.693 ms | +2.6% |
| 1,000–1,003 recurrence steps | 30,000 | 97.814 ms | 97.821 ms | +0.007% |

The heavier result is indistinguishable at this measurement's precision; it is
evidence for amortizing boundary costs, not an application-wide guarantee.
Before optimizing closed-group replacement entries, the same test measured
about +23% for tiny calls and +0.15% for the heavier calls. Disassembly confirmed
that the revised replacement inlines the helper loop into its entry.

An earlier sequential test of 50 million multiply/add boundary calls reported
about +27% after patching. Both sides already used the Apparition backend, and
the runs drifted substantially. That number does **not** measure the old dynamic
backend's 25–35% application slowdown or establish that it remains in the native
backend. A full comparison still needs matched normal, dynamic and native app
builds with a representative CPU-bound workload; a GPU-bound Oneiros scene does
not establish that result.

The same session's Oneiros numbers, 0.35 ms average update on a normal build and
0.37 ms on an Apparition backend build (about 6%), came from a capture with **no
entry boundaries**: nothing in that build could be patched. So they hint at the cost
of the build settings alone (testability, private imports, no dead-code stripping,
no implicit-dynamic), and even that weakly: one run each, the scene GPU-bound, the
update work tiny. They say nothing about the default dynamic backend, whose
25–35% (11–15% with `INJECT_SCOPE=app`) still stands. The measurement this backend
needs is the matched CPU-bound comparison above.
