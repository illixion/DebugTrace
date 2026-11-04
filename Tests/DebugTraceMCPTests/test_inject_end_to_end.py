"""Live patching end to end, on this Mac: python3 -m unittest discover -s Tests/DebugTraceMCPTests

A small macOS executable stands in for the app. It is built with the patching flags, recorded by
`debugtrace-inject capture` from a build-log line, and then patched through the `inject` tool with
the real rewriter and compiler; each patch is `dlopen`ed into the running process, as `_inject`
does on a device. Only signing (a no-op here: the linker signs ad hoc) and the network are left out.

The sequence is the one that hit Madeira (2026-10-24): members a patch adds must be reachable from
later patches of other files, from `run` snippets and from later patches of the same file, and a
static a patch added may later become a computed property."""
import base64
import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest

TOOLS = os.path.join(os.path.dirname(__file__), "..", "..", "Tools")


def load(name, path):
    spec = importlib.util.spec_from_loader(name, importlib.machinery.SourceFileLoader(name, path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


mcp = load("debugtrace_mcp_end_to_end", os.path.join(TOOLS, "debugtrace-mcp"))

CONTENT_VIEW = """enum TouchControlsHost {
    static func tap() { }
    static func label() -> String { "shown" }
}
"""

VISION_WINDOWS = """struct VisionWindows {
    static func update(_ on: Bool) -> String { "v1" }
    private static var secret = 3
}
"""

# SwiftUI's shape without SwiftUI: a protocol with an associated Body type, a `some` body, and a renderer that
# asks for the body's type the way SwiftUI's view graph does.
VIEWS = """protocol Drawable { associatedtype Body: Drawable; var body: Body { get }; func draw() -> String }
extension Drawable { func draw() -> String { body.draw() } }
struct Leaf: Drawable { var body: Leaf { self }; func draw() -> String { "Leaf" } }
struct Tagged: Drawable { var id: Int; var body: Leaf { Leaf() }; func draw() -> String { "Tagged(\\(id))" } }
struct Wrapped<Content: Drawable>: Drawable { var content: Content; var extra: [Int]; var body: Leaf { Leaf() }
    func draw() -> String { "Wrapped(\\(content.draw()))" } }
struct Screen: Drawable {
    var body: some Drawable { Tagged(id: 7) }
}
func render<T: Drawable>(_ view: T) -> String { "\\(T.Body.self): \\(view.draw())" }
"""

# Isolation a replacement must keep (Hypnos, 2026-11-04): an actor's `nonisolated func` was replaced by an
# actor-isolated one, and the patch failed with "replaced function … of type '(isolated JellyfinLibrary) -> …'
# could not be found". The isolated members must keep working too.
ISOLATION = """actor Library {
    var count = 1
    nonisolated func stream(from start: Double) -> String { "stream v1" }
    nonisolated var title: String { "title v1" }
    func counted() -> String { "counted v1" }
}
nonisolated extension Library {
    func outside() -> String { "outside v1" }
}
@MainActor final class Model {
    nonisolated func ping() -> String { "ping v1" }
    func pong() -> String { "pong v1" }
}
"""

MAIN = """import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// One command per line: `load PATH` dlopens a patch (and runs its entry, as _inject does), `call` runs app code.
while let line = readLine() {
    if line.hasPrefix("load ") {
        guard let handle = dlopen(String(line.dropFirst(5)), RTLD_NOW) else {
            print("ERROR " + String(cString: dlerror()).replacingOccurrences(of: "\\n", with: " "))
            continue
        }
        if let symbol = dlsym(handle, "debugtrace_patch_entry") {
            typealias Entry = @convention(c) () -> UnsafeMutablePointer<CChar>?
            let text = unsafeBitCast(symbol, to: Entry.self)()
            print("OUTPUT " + (text.map { String(cString: $0) } ?? ""))
        } else {
            print("LOADED")
        }
    } else if line == "isolation" {
        let library = Library(), model = Model()
        let counted = await library.counted()
        print("ISO " + [library.stream(from: 0), library.title, library.outside(), counted, model.ping(), model.pong()].joined(separator: " "))
    } else if line == "draw" {
        print("DRAW " + render(Screen()))
    } else if line == "call" {
        TouchControlsHost.tap()
        print("CALL " + VisionWindows.update(true) + " " + TouchControlsHost.label())
    }
}
"""

ORIGINALS = {"ContentView.swift": CONTENT_VIEW, "VisionWindows.swift": VISION_WINDOWS, "Views.swift": VIEWS, "Isolation.swift": ISOLATION,
             "main.swift": MAIN}


@unittest.skipUnless(shutil.which("xcrun"), "needs Xcode's toolchain")
class CrossPatchEndToEnd(unittest.TestCase):
    """Each test starts from a freshly launched host whose sources are as built."""

    @classmethod
    def setUpClass(cls):
        cls.root = os.path.realpath(tempfile.mkdtemp(prefix="debugtrace-e2e-"))
        sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
        cls.sources = {name: os.path.join(cls.root, "App", name) for name in ORIGINALS}
        os.makedirs(os.path.join(cls.root, "App"))
        cls.write_originals()
        cls.products = os.path.join(cls.root, "products")
        os.makedirs(cls.products)
        # What `build-and-sign --inject` adds to a build, and what an app module's compile line carries.
        args = ["-module-name", "Host", "-Onone", "-enable-testing", "-Xfrontend", "-enable-implicit-dynamic",
                "-Xfrontend", "-enable-private-imports", "-swift-version", "5", "-sdk", sdk,
                "-target", "arm64-apple-macosx14.0"]
        files = sorted(cls.sources.values())
        for extra in (["-emit-module", "-emit-module-path", os.path.join(cls.products, "Host.swiftmodule")],
                      ["-o", os.path.join(cls.products, "host")]):
            built = subprocess.run(["xcrun", "swiftc", *args, *files, *extra], capture_output=True, text=True)
            assert built.returncode == 0, built.stderr
        cls.log = os.path.join(cls.root, "build.log")
        with open(cls.log, "w") as handle:
            handle.write("builtin-SwiftDriver -- /usr/bin/swiftc " + " ".join(args + files) + " -c\n")
        cls.inject_dir = os.path.join(cls.root, "build", "inject")

    @classmethod
    def write_originals(cls):
        for name, text in ORIGINALS.items():
            with open(cls.sources[name], "w") as handle:
                handle.write(text)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, True)

    def setUp(self):
        self._saved = (mcp.resolve, mcp.verified, mcp.app_call, os.environ.get("DEBUGTRACE_BAS"))
        self.addCleanup(self.restore)
        # The linker already signed the patch ad hoc, which is all a Mac process needs.
        os.environ["DEBUGTRACE_BAS"] = "/usr/bin/true"
        # A fresh launch of the build: sources as built, nothing loaded.
        self.write_originals()
        shutil.rmtree(self.inject_dir, True)
        captured = subprocess.run([mcp.INJECT_TOOL, "capture", "--log", self.log, "--out", self.inject_dir, "--root", self.root,
                                   "--app-module", "Host", "--products", self.products], capture_output=True, text=True)
        self.assertEqual(captured.returncode, 0, captured.stdout + captured.stderr)
        self.host = subprocess.Popen([os.path.join(self.products, "host")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.addCleanup(self.stop_host)
        self.loaded = []
        session = {"appName": "Host", "injectDir": self.inject_dir, "projectRoot": self.root}
        mcp.resolve = lambda app: session
        mcp.verified = lambda s: s
        mcp.app_call = self.app_call

    def stop_host(self):
        self.host.stdin.close()
        self.host.wait(timeout=10)
        self.host.stdout.close()

    def restore(self):
        mcp.resolve, mcp.verified, mcp.app_call, bas = self._saved
        if bas is None:
            os.environ.pop("DEBUGTRACE_BAS", None)
        else:
            os.environ["DEBUGTRACE_BAS"] = bas

    def send(self, line):
        self.host.stdin.write(line + "\n")
        self.host.stdin.flush()
        return self.host.stdout.readline().strip()

    def call(self):
        return self.send("call")[len("CALL "):]

    def app_call(self, session, name, arguments):
        """`_patches` and `_inject` as the app answers them."""
        if name == "_patches":
            return 200, {"ok": True, "data": {"patches": [{"label": label} for label in self.loaded]}}
        assert name == "_inject", name
        path = os.path.join(self.root, f"patch-{len(self.loaded)}.dylib")
        with open(path, "wb") as handle:
            handle.write(base64.b64decode(arguments["patch"]))
        reply = self.send("load " + path)
        if reply.startswith("ERROR"):
            return 400, {"ok": False, "error": {"code": "failed_precondition", "message": reply}}
        self.loaded.append(arguments["label"])
        return 200, {"ok": True, "data": {"output": reply[len("OUTPUT "):] if reply.startswith("OUTPUT") else None}}

    def edit(self, name, old, new):
        path = self.sources[name]
        with open(path) as handle:
            text = handle.read()
        self.assertIn(old, text)
        with open(path, "w") as handle:
            handle.write(text.replace(old, new))

    def inject(self, **arguments):
        reply = mcp.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "inject", "arguments": arguments}})
        return reply["result"].get("isError", False), json.loads(reply["result"]["content"][0]["text"])

    def patch_a(self):
        """Patch A: ContentView.swift gains a stored static, a method that sets it, and code that reads it."""
        self.assertEqual(self.call(), "v1 shown")
        self.edit("ContentView.swift", "static func tap() { }",
                  "private static var suppressed = false\n"
                  "    static func setSuppressed(_ on: Bool) { suppressed = on }\n"
                  "    static func tap() { suppressed.toggle() }")
        self.edit("ContentView.swift", '"shown"', 'suppressed ? "hidden" : "shown"')
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.assertIn("App/ContentView.swift: TouchControlsHost.setSuppressed(_:)", body["added"])
        self.assertEqual(self.call(), "v1 hidden")   # tap() toggled it on

    def test_1_a_patch_of_another_file_calls_a_method_an_earlier_patch_added(self):
        self.patch_a()
        # Patch B changes only VisionWindows.swift; ContentView.swift is unchanged since A.
        self.edit("VisionWindows.swift", '{ "v1" }', '{\n        TouchControlsHost.setSuppressed(on)\n        return "v2"\n    }')
        failed, body = self.inject(files=["App/VisionWindows.swift"])
        self.assertFalse(failed, body)
        # tap() toggles it off, then update(true) sets it on again.
        self.assertEqual(self.call(), "v2 hidden")

    def test_2_a_run_snippet_calls_a_method_an_earlier_patch_added(self):
        self.patch_a()
        failed, body = self.inject(run="TouchControlsHost.setSuppressed(false)\nreturn TouchControlsHost.label()")
        self.assertFalse(failed, body)
        self.assertEqual(body["output"], "shown")

    def test_3_a_later_patch_of_the_same_file_shares_the_static_an_earlier_patch_added(self):
        self.patch_a()
        self.edit("ContentView.swift", 'suppressed ? "hidden" : "shown"', 'suppressed ? "hidden 2" : "shown 2"')
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.assertNotIn("App/ContentView.swift: TouchControlsHost.suppressed", body.get("added", []))
        # One storage: patch A's tap() toggles what this patch's label() reads (a copy would stay false).
        self.assertEqual(self.call(), "v1 shown 2")
        self.assertEqual(self.call(), "v1 hidden 2")

    def test_4_a_static_an_earlier_patch_added_can_become_computed(self):
        self.patch_a()
        self.edit("ContentView.swift", "private static var suppressed = false",
                  "private static var suppressed: Bool {\n        get { true }\n        set { }\n    }")
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.assertEqual(self.call(), "v1 hidden")
        self.assertEqual(self.call(), "v1 hidden")

    def test_5_a_method_a_patch_added_then_removed_comes_back_as_the_same_method(self):
        self.patch_a()
        self.edit("ContentView.swift", "    static func setSuppressed(_ on: Bool) { suppressed = on }\n", "")
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.edit("ContentView.swift", "    static func tap()", "    static func setSuppressed(_ on: Bool) { suppressed = !on }\n    static func tap()")
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.assertIn("App/ContentView.swift: TouchControlsHost.setSuppressed(_:)", body.get("patched", []))
        failed, body = self.inject(run="TouchControlsHost.setSuppressed(true)\nreturn TouchControlsHost.label()")
        self.assertEqual(body.get("output"), "shown", body)


    def test_6_a_run_snippet_reaches_private_members_of_the_app_and_of_patches(self):
        failed, body = self.inject(run="return VisionWindows.secret")
        self.assertFalse(failed, body)
        self.assertEqual(body["output"], "3")
        self.patch_a()
        failed, body = self.inject(run="TouchControlsHost.suppressed = false\nreturn TouchControlsHost.label()")
        self.assertFalse(failed, body)
        self.assertEqual(body["output"], "shown")

    def test_7_a_static_an_earlier_patch_added_can_be_removed(self):
        self.patch_a()
        self.edit("ContentView.swift", "private static var suppressed = false\n", "")
        self.edit("ContentView.swift", "{ suppressed = on }", "{ }")
        self.edit("ContentView.swift", "{ suppressed.toggle() }", "{ }")
        self.edit("ContentView.swift", 'suppressed ? "hidden" : "shown"', '"gone"')
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.assertEqual(self.call(), "v1 gone")

    def test_8_a_type_an_earlier_patch_added_can_be_changed_and_used_by_later_patches(self):
        self.edit("ContentView.swift", 'static func label() -> String { "shown" }',
                  'static func label() -> String { KeyStrip().text() }\n}\n\nstruct KeyStrip {\n'
                  '    var keys = ["a", "b"]\n    func text() -> String { keys.joined() }')
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.assertEqual(self.call(), "v1 ab")
        # Its method's body changes; the unchanged use in label() still finds the type.
        self.edit("ContentView.swift", "keys.joined() }", 'keys.joined(separator: "+") }')
        failed, body = self.inject(files=["App/ContentView.swift"])
        self.assertFalse(failed, body)
        self.assertIn("App/ContentView.swift: KeyStrip.text()", body["patched"])
        self.assertEqual(self.call(), "v1 a+b")
        # A method added to it, and another file's patch using the type.
        self.edit("ContentView.swift", "    func text()", '    func count() -> Int { keys.count }\n    func text()')
        self.edit("VisionWindows.swift", '{ "v1" }', '{ "v\\(KeyStrip().count())" }')
        failed, body = self.inject(files=["App/ContentView.swift", "App/VisionWindows.swift"])
        self.assertFalse(failed, body)
        self.assertEqual(self.call(), "v2 a+b")
        # And another file alone, later.
        self.edit("VisionWindows.swift", '{ "v\\(KeyStrip().count())" }', '{ "w\\(KeyStrip().count())" }')
        failed, body = self.inject(files=["App/VisionWindows.swift"])
        self.assertFalse(failed, body)
        self.assertEqual(self.call(), "w2 a+b")

    def test_9_a_changed_opaque_result_type_is_refused_and_a_changed_value_is_not(self):
        self.assertEqual(self.send("draw"), "DRAW Tagged: Tagged(7)")
        # The same type with another value: patched, and the cached Body type still matches.
        self.edit("Views.swift", "{ Tagged(id: 7) }", "{ Tagged(id: 8) }")
        failed, body = self.inject(files=["App/Views.swift"])
        self.assertFalse(failed, body)
        self.assertNotIn("warnings", body)
        self.assertEqual(self.send("draw"), "DRAW Tagged: Tagged(8)")
        # A modifier-like wrapper, and a different view: each would be read as the cached type. Refused, nothing loaded.
        for new in ("{ Wrapped(content: Tagged(id: 8), extra: [1]) }", "{ Leaf() }"):
            self.edit("Views.swift", "{ Tagged(id: 8) }", new)
            loaded = len(self.loaded)
            failed, body = self.inject(files=["App/Views.swift"])
            self.assertTrue(failed, body)
            self.assertTrue(body["rebuildNeeded"])
            self.assertEqual([p["decl"] for p in body["because"]], ["Screen.body"])
            self.assertIn("not a SwiftUI view", body["because"][0]["reason"])
            self.assertEqual(len(self.loaded), loaded)
            self.edit("Views.swift", new, "{ Tagged(id: 8) }")
        self.assertEqual(self.send("draw"), "DRAW Tagged: Tagged(8)")

    def test_10_nonisolated_members_of_an_actor_and_a_main_actor_class_keep_their_isolation(self):
        self.assertEqual(self.send("isolation"), "ISO stream v1 title v1 outside v1 counted v1 ping v1 pong v1")
        for name in ("stream", "title", "outside", "counted", "ping", "pong"):
            self.edit("Isolation.swift", f'"{name} v1"', f'"{name} v2"')
        failed, body = self.inject(files=["App/Isolation.swift"])
        self.assertFalse(failed, body)
        self.assertEqual(sorted(body["patched"]), sorted("App/Isolation.swift: " + name for name in (
            "Library.stream(from:)", "Library.title", "Library.outside()", "Library.counted()", "Model.ping()", "Model.pong()")))
        self.assertEqual(self.send("isolation"), "ISO stream v2 title v2 outside v2 counted v2 ping v2 pong v2")


SWIFTUI_PANEL = """import SwiftUI
struct Panel: View {
    var flag = false
    var body: some View {
        Text("one")
        Text("two")
    }
    var outline: some Shape { Circle() }
}
struct Opener: ViewModifier {
    var open = false
    func body(content: Content) -> some View {
        content.opacity(1)
    }
    var sessionPanel: some View { Text("panel") }
}
"""


@unittest.skipUnless(shutil.which("xcrun"), "needs Xcode's toolchain")
class SwiftUIOpaqueTypeCheck(unittest.TestCase):
    """Which SwiftUI edits keep a result's type (patched) and which change it (refused), on a macOS SwiftUI module.
    Only the plan is made: nothing is loaded. Why it matters is in Docs/live-patching.md: on a tvOS simulator,
    Apparition's toolbar `Label` gaining `.fixedSize()` drew, then crashed on the next tab switch
    (DebugReplaceableViewChild.updateValue, "Could not cast value of type DebugReplaceableViewStorage<…>")."""

    @classmethod
    def setUpClass(cls):
        cls.root = os.path.realpath(tempfile.mkdtemp(prefix="debugtrace-swiftui-"))
        cls.source = os.path.join(cls.root, "Panel.swift")
        cls.write(SWIFTUI_PANEL)
        sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
        products = os.path.join(cls.root, "products")
        os.makedirs(products)
        args = ["-module-name", "UI", "-Onone", "-enable-testing", "-Xfrontend", "-enable-implicit-dynamic", "-Xfrontend",
                "-enable-private-imports", "-swift-version", "5", "-sdk", sdk, "-target", "arm64-apple-macosx14.0", "-parse-as-library"]
        built = subprocess.run(["xcrun", "swiftc", *args, cls.source, "-emit-module", "-emit-module-path",
                                os.path.join(products, "UI.swiftmodule")], capture_output=True, text=True)
        assert built.returncode == 0, built.stderr
        log = os.path.join(cls.root, "build.log")
        with open(log, "w") as handle:
            handle.write("builtin-SwiftDriver -- /usr/bin/swiftc " + " ".join(args + [cls.source]) + " -c\n")
        cls.inject_dir = os.path.join(cls.root, "inject")
        cls.env = dict(os.environ, DEBUGTRACE_BAS="/usr/bin/true")
        done = subprocess.run([mcp.INJECT_TOOL, "capture", "--log", log, "--out", cls.inject_dir, "--root", cls.root,
                               "--app-module", "UI", "--products", products], capture_output=True, text=True, env=cls.env)
        assert done.returncode == 0, done.stdout + done.stderr

    @classmethod
    def write(cls, text):
        with open(cls.source, "w") as handle:
            handle.write(text)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, True)

    def plan(self, old, new, *extra):
        self.write(SWIFTUI_PANEL.replace(old, new))
        self.addCleanup(self.write, SWIFTUI_PANEL)
        done = subprocess.run([mcp.INJECT_TOOL, "patch", "--dir", self.inject_dir, "--file", self.source, *extra],
                              capture_output=True, text=True, env=self.env)
        return json.loads(done.stdout)

    def test_a_changed_value_keeps_the_type(self):
        for old, new in (('Text("two")', 'Text("three")'), ("content.opacity(1)", "content.opacity(open ? 0.5 : 1)")):
            plan = self.plan(old, new)
            self.assertTrue(plan["ok"], plan)
            self.assertFalse(plan["files"]["Panel.swift"].get("warnings"), plan)

    def test_a_changed_view_type_is_refused_unless_allowed(self):
        for old, new in (('Text("two")', 'Text("two").padding()'), ("content.opacity(1)", "content"),
                         # Madeira's VisionWindowOpener (2026-10-24): it drew on the AVP, which nothing reattached before relaunch.
                         ("content.opacity(1)", "content.opacity(1).overlay { if open { sessionPanel } }"),
                         ('Text("one")', 'if flag { Text("one") } else { Image(systemName: "x") }')):
            plan = self.plan(old, new)
            self.assertFalse(plan["ok"], (new, plan))
            [problem] = plan["because"]
            self.assertIn("different view type", problem["reason"])
            self.assertIn("rebuildsOnPatch", plan["hint"])
            self.assertNotEqual(problem["was"], problem["now"])
            # Under a `.rebuildsOnPatch()` the agent may go ahead; the reply keeps saying where it is safe.
            plan = self.plan(old, new, "--allow-view-type-change")
            self.assertTrue(plan["ok"], (new, plan))
            self.assertTrue([w for w in plan["files"]["Panel.swift"]["warnings"] if "allowViewTypeChange" in w])

    def test_another_opaque_type_is_refused_even_when_view_changes_are_allowed(self):
        plan = self.plan("var outline: some Shape { Circle() }", "var outline: some Shape { Rectangle() }",
                         "--allow-view-type-change")
        self.assertFalse(plan["ok"], plan)
        self.assertIn("not a SwiftUI view", plan["because"][0]["reason"])
        plan = self.plan("var outline: some Shape { Circle() }", "var outline: some Shape { Circle().inset(by: 2) }")
        self.assertFalse(plan["ok"], plan)


if __name__ == "__main__":
    unittest.main()
