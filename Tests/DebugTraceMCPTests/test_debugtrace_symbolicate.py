"""Tests for Tools/debugtrace-symbolicate: python3 -m unittest discover -s Tests/DebugTraceMCPTests

atos is replaced by a stub that answers `fn_<address>`, so these cover which frames are
resolved, against which dSYM, and what is printed when there is none."""
import importlib.machinery
import importlib.util
import io
import json
import os
import plistlib
import stat
import tempfile
import unittest
import zipfile

TOOL = os.path.join(os.path.dirname(__file__), "..", "..", "Tools", "debugtrace-symbolicate")
spec = importlib.util.spec_from_loader("symbolicate", importlib.machinery.SourceFileLoader("symbolicate", TOOL))
sym = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sym)

APP, SYSTEM = "AAAAAAAA-0000-0000-0000-000000000001", "BBBBBBBB-0000-0000-0000-000000000002"


def frame(uuid, offset, name=None, subs=None):
    f = {"binaryUUID": uuid, "offsetIntoBinaryTextSegment": offset, "sampleCount": 1}
    if name:
        f["binaryName"] = name
    if subs:
        f["subFrames"] = subs
    return f


# 27+: a crashDiagnostic with callStackThreads and a binaryInfo table.
NEW = {"crashDiagnostic": {"signal": 5, "exceptionType": 6, "callStackTree": {
    "binaryInfo": [{"uuid": APP, "name": "App"}, {"uuid": SYSTEM, "name": "libsystem"}],
    "callStackThreads": [
        {"threadAttributed": False, "rootFrames": [frame(SYSTEM, 0x10)]},
        {"threadAttributed": True, "rootFrames": [frame(APP, 0x100, subs=[frame(SYSTEM, 0x20)])]}]}},
    "environment": {"applicationBuildVersion": "abc1234"}}

# Before 27: crashDiagnostics, frames carry their own binaryName.
LEGACY = {"crashDiagnostics": [{"diagnosticMetaData": {"appBuildVersion": "def5678", "signal": 11},
    "callStackTree": {"callStacks": [{"threadAttributed": True,
        "callStackRootFrames": frame(APP, 0x200, "App", subs=[frame(SYSTEM, 0x30, "libsystem")])}]}}]}


class SymbolicateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = self.tmp.name
        stub = os.path.join(root, "atos")
        with open(stub, "w") as f:
            f.write('#!/bin/sh\nshift 6\nfor a; do echo "fn_$a"; done\n')
        os.chmod(stub, os.stat(stub).st_mode | stat.S_IXUSR)
        os.environ["DEBUGTRACE_ATOS"] = stub
        self.addCleanup(os.environ.pop, "DEBUGTRACE_ATOS", None)
        self.dsyms = os.path.join(root, "dsyms")

    def slot(self, name, uuid, build, mtime=None):
        directory = os.path.join(self.dsyms, name)
        os.makedirs(directory)
        open(os.path.join(directory, "App.dwarf"), "w").close()
        path = os.path.join(directory, "uuids.json")
        json.dump({"bundleId": "x", "device": "d", "build": build,
                   "uuids": {uuid: {"arch": "arm64", "dwarf": "App.dwarf"}}}, open(path, "w"))
        if mtime:
            os.utime(path, (mtime, mtime))

    def run_report(self, report, show_all=False, known=None):
        path = os.path.join(self.tmp.name, "r.json")
        json.dump({"id": "r", "kinds": ["crash"], "source": "test", "report": report}, open(path, "w"))
        out = io.StringIO()
        sym.render(path, show_all, sym.archive(self.dsyms) if known is None else known, out)
        return out.getvalue()

    def test_new_layout_resolves_only_the_archived_binary(self):
        self.slot("a", APP, "abc1234")
        text = self.run_report(NEW)
        self.assertIn("fn_0x100000100", text)         # vmaddr + offset
        self.assertIn("libsystem +0x20", text)         # no dSYM: name and offset
        self.assertIn("crashed build abc1234", text)
        self.assertNotIn("libsystem +0x10", text)      # the other thread is not blamed
        self.assertIn("unsymbolicated in the blamed thread: libsystem", text)

    def test_all_threads_flag_prints_the_rest(self):
        self.slot("a", APP, "abc1234")
        self.assertIn("libsystem +0x10", self.run_report(NEW, show_all=True))

    def test_legacy_layout(self):
        self.slot("a", APP, "def5678")
        text = self.run_report(LEGACY)
        self.assertIn("fn_0x100000200", text)
        self.assertIn("crashed build def5678", text)
        self.assertIn("signal 11", text)

    def test_no_archive_says_so_and_keeps_offsets(self):
        text = self.run_report(NEW)
        self.assertIn("App +0x100", text)
        self.assertIn("no dSYMs kept", text)

    def test_newest_archive_wins_a_duplicate_uuid(self):
        self.slot("old", APP, "old", mtime=1000)
        self.slot("new", APP, "new", mtime=2000)
        self.assertEqual(sym.archive(self.dsyms)[APP]["build"], "new")

    def test_immutable_build_archive_and_legacy_slots_are_both_read(self):
        self.slot("x@device.previous", SYSTEM, "legacy")
        self.slot("x@build-id", APP, "old-build")
        path = os.path.join(self.dsyms, "x@build-id", "uuids.json")
        with open(path) as handle:
            record = json.load(handle)
        record.update(format="apparition-symbols/1", buildId="build-id", keyId="key-id")
        with open(path, "w") as handle:
            json.dump(record, handle)
        known = sym.archive(self.dsyms)
        self.assertEqual(known[APP]["buildId"], "build-id")
        self.assertEqual(known[SYSTEM]["build"], "legacy")

    def test_missing_symbols_do_not_override_an_older_available_copy(self):
        self.slot("old", APP, "available", mtime=1000)
        self.slot("new", APP, "missing", mtime=2000)
        os.unlink(os.path.join(self.dsyms, "new", "App.dwarf"))
        self.assertEqual(sym.archive(self.dsyms)[APP]["build"], "available")

    def test_trace_folder_is_found_by_path_and_id(self):
        folder = os.path.join(self.tmp.name, "trace", "files", "crashes")
        os.makedirs(folder)
        open(os.path.join(folder, "r.json"), "w").write("{}")
        self.assertEqual(len(sym.report_files(os.path.join(self.tmp.name, "trace"))), 1)
        self.assertEqual(sym.report_files(os.path.join(self.tmp.name, "nothing")), [])

    def test_ips_resolves_app_frames_and_keeps_the_devices_own_symbols(self):
        self.slot("a", APP, "abc1234")
        ips = os.path.join(self.tmp.name, "c.ips")
        header = {"app_name": "App", "app_version": "1.0", "build_version": "abc1234", "os_version": "xrOS 27.2"}
        body = {"pid": 7, "captureTime": "t", "faultingThread": 1,
                "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP"}, "termination": {"indicator": "Trace/BPT trap: 5"},
                "usedImages": [{"uuid": SYSTEM.lower(), "name": "libsystem"}, {"uuid": APP.lower(), "name": "App"}],
                "threads": [{"frames": [{"imageIndex": 0, "imageOffset": 1, "symbol": "idle"}]},
                            {"triggered": True, "frames": [{"imageIndex": 1, "imageOffset": 0x100},
                                                           {"imageIndex": 0, "imageOffset": 0x20, "symbol": "start", "symbolLocation": 8}]}]}
        open(ips, "w").write(json.dumps(header) + "\n" + json.dumps(body))
        out = io.StringIO()
        sym.render_ips(ips, False, sym.archive(self.dsyms), out)
        text = out.getvalue()
        self.assertIn("fn_0x100000100", text)       # the app frame, from the archive
        self.assertIn("start + 8", text)             # the device's own symbol kept
        self.assertIn("EXC_BREAKPOINT, SIGTRAP", text)
        self.assertNotIn("idle", text)               # the other thread, not blamed
        sym.render_ips(ips, True, {}, out)
        self.assertIn("no dSYM kept for this build's binary", out.getvalue())

    def test_a_hang_follows_the_heaviest_branch(self):
        root = frame(APP, 1, subs=[dict(frame(APP, 2), sampleCount=1), dict(frame(APP, 3), sampleCount=9)])
        self.assertEqual([f["offsetIntoBinaryTextSegment"] for f in sym.heaviest(root)], [1, 3])


    def flat(self, tree, depth=0):
        """A tree as DebugTrace stores it: depth first, each frame with its depth."""
        f = {k: v for k, v in tree.items() if k != "subFrames"}
        f["depth"] = depth
        return [f] + [x for sub in tree.get("subFrames", []) for x in self.flat(sub, depth + 1)]

    def test_flat_layout_reads_like_the_nested_one(self):
        self.slot("a", APP, "abc1234")
        flat = json.loads(json.dumps(NEW))
        for t in flat["crashDiagnostic"]["callStackTree"]["callStackThreads"]:
            t["frames"] = [x for root in t.pop("rootFrames") for x in self.flat(root)]
        self.assertEqual(self.run_report(flat), self.run_report(NEW))
        legacy = json.loads(json.dumps(LEGACY))
        for t in legacy["crashDiagnostics"][0]["callStackTree"]["callStacks"]:
            t["frames"] = self.flat(t.pop("callStackRootFrames"))
        self.slot("b", APP, "def5678")
        self.assertIn("fn_0x100000200", self.run_report(legacy))

    def test_flat_hang_follows_the_heaviest_branch(self):
        root = frame(APP, 1, subs=[dict(frame(APP, 2, subs=[frame(APP, 4)]), sampleCount=1), dict(frame(APP, 3), sampleCount=9)])
        chains = sym.flat_chains(self.flat(root) + self.flat(frame(APP, 7)))
        self.assertEqual([[f["offsetIntoBinaryTextSegment"] for f in c] for c in chains], [[1, 3], [7]])

    def test_a_deep_flat_chain_needs_no_recursion(self):
        frames = [{"binaryUUID": APP, "offsetIntoBinaryTextSegment": i, "depth": i, "sampleCount": 1} for i in range(5000)]
        self.assertEqual(len(sym.flat_chains(frames)[0]), 5000)


class ImportDsymsTests(unittest.TestCase):
    """`import-dsyms`: a release's dSYMs zip into the archive. dwarfdump is a stub that reads each
    DWARF file's UUID from the file itself, and atos the stub above."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = self.tmp.name
        for name, body in (("atos", 'shift 6\nfor a; do echo "fn_$a"; done\n'),
                           ("dwarfdump", 'for f in "$2"/Contents/Resources/DWARF/*; do echo "UUID: $(cat "$f") (arm64) $f"; done\n')):
            stub = os.path.join(root, name)
            with open(stub, "w") as f:
                f.write("#!/bin/sh\n" + body)
            os.chmod(stub, os.stat(stub).st_mode | stat.S_IXUSR)
            os.environ["DEBUGTRACE_" + name.upper()] = stub
            self.addCleanup(os.environ.pop, "DEBUGTRACE_" + name.upper(), None)
        self.dsyms = os.path.join(root, "dsyms")

    def release_zip(self, name, binaries, folder="zips"):
        """A zip as scripts/package-release.sh makes one: `<binary>.dSYM/` bundles at its top."""
        directory = os.path.join(self.tmp.name, folder)
        os.makedirs(directory, exist_ok=True)
        path = os.path.join(directory, name)
        with zipfile.ZipFile(path, "w") as z:
            for binary, uuid in binaries.items():
                bundle = f"{binary}.dSYM/Contents"
                z.writestr(f"{bundle}/Info.plist", plistlib.dumps({
                    "CFBundleIdentifier": f"com.apple.xcode.dsym.com.example.{binary.split('.')[0].lower()}",
                    "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "298"}))
                z.writestr(f"{bundle}/Resources/DWARF/{binary.split('.')[0]}", uuid)
        return path

    @staticmethod
    def read(path):
        with open(path) as handle:
            return handle.read()

    def read_json(self, path):
        return json.loads(self.read(path))

    @staticmethod
    def write(path, text):
        with open(path, "w") as handle:
            handle.write(text)

    def run_import(self, *zips):
        out, err = io.StringIO(), io.StringIO()
        status = sym.import_dsyms(list(zips), self.dsyms, out, err)
        return status, out.getvalue(), err.getvalue()

    def test_a_release_zip_becomes_a_set_the_symbolicator_reads(self):
        path = self.release_zip("Apparition-1.0.0-visionOS-dSYMs.zip", {"Apparition.app": APP, "Helper.framework": SYSTEM})
        status, out, err = self.run_import(path)
        self.assertEqual((status, err), (0, ""))
        self.assertEqual(out, "Apparition-1.0.0-visionOS-dSYMs.zip: kept 2 UUIDs as com.example.apparition@release-1.0.0-visionOS\n")
        slot = os.path.join(self.dsyms, "com.example.apparition@release-1.0.0-visionOS")
        record = self.read_json(os.path.join(slot, "uuids.json"))
        self.assertEqual({k: record[k] for k in ("format", "buildId", "bundleId", "build", "version", "platform", "release", "source")},
                         {"format": "apparition-symbols/1", "buildId": None, "bundleId": "com.example.apparition", "build": "298",
                          "version": "1.0.0", "platform": "visionOS", "release": "1.0.0", "source": "Apparition-1.0.0-visionOS-dSYMs.zip"})
        self.assertEqual(record["uuids"][APP]["dwarf"], "Apparition.app.dSYM/Contents/Resources/DWARF/Apparition")
        self.assertEqual(record["uuids"][APP]["bytes"], 36)
        known = sym.archive(self.dsyms)
        self.assertEqual(known[APP]["dwarf"], os.path.realpath(os.path.join(slot, record["uuids"][APP]["dwarf"])))
        self.assertEqual((known[APP]["bundleId"], known[APP]["build"], known[APP]["buildId"]), ("com.example.apparition", "298", None))
        # A public copy's crash report now resolves, with no build id anywhere.
        report = os.path.join(self.tmp.name, "r.json")
        self.write(report, json.dumps({"id": "r", "kinds": ["crash"], "source": "test", "report": NEW}))
        text = io.StringIO()
        sym.render(report, False, known, text)
        self.assertIn("fn_0x100000100", text.getvalue())
        self.assertIn("fn_0x100000020", text.getvalue())   # the framework's dSYM came with the zip
        self.assertEqual([n for n in os.listdir(self.dsyms) if n.startswith(".")], [], "no staging folder is left")

    def test_importing_again_changes_nothing_and_a_set_is_never_replaced(self):
        path = self.release_zip("Apparition-1.0.0-iOS-dSYMs.zip", {"Apparition.app": APP})
        self.assertEqual(self.run_import(path)[0], 0)
        index = os.path.join(self.dsyms, "com.example.apparition@release-1.0.0-iOS", "uuids.json")
        before = self.read(index)
        status, out, _ = self.run_import(path)
        self.assertEqual((status, out), (0, "Apparition-1.0.0-iOS-dSYMs.zip: already kept as com.example.apparition@release-1.0.0-iOS (1 UUID)\n"))
        self.assertEqual(self.read(index), before)
        # The same name with other symbols inside is refused, and the kept set stays.
        other = self.release_zip("Apparition-1.0.0-iOS-dSYMs.zip", {"Apparition.app": SYSTEM}, folder="other")
        status, out, err = self.run_import(other)
        self.assertEqual((status, out), (1, ""))
        self.assertIn("already holds a different symbol set; nothing was changed", err)
        self.assertEqual(self.read(index), before)
        self.assertEqual(sorted(os.listdir(self.dsyms)), ["com.example.apparition@release-1.0.0-iOS"])

    def test_other_sets_are_left_alone_and_each_zip_gets_its_own(self):
        build = os.path.join(self.dsyms, "com.example.apparition@abc123")
        os.makedirs(build)
        self.write(os.path.join(build, "uuids.json"), json.dumps({"bundleId": "com.example.apparition", "build": "dev", "uuids": {}}))
        vision = self.release_zip("Apparition-1.0.0-visionOS-dSYMs.zip", {"Apparition.app": APP})
        tv = self.release_zip("Apparition-1.0.0-tvOS-dSYMs.zip", {"Apparition.app": SYSTEM})
        bad = os.path.join(self.tmp.name, "broken-dSYMs.zip")
        self.write(bad, "not a zip")
        status, out, err = self.run_import(vision, bad, tv)
        self.assertEqual(status, 1, "one failed")
        self.assertEqual(out.count("kept 1 UUID as"), 2, "the others were still imported")
        self.assertIn("broken-dSYMs.zip: ", err)
        self.assertEqual(sorted(os.listdir(self.dsyms)), ["com.example.apparition@abc123",
                         "com.example.apparition@release-1.0.0-tvOS", "com.example.apparition@release-1.0.0-visionOS"])
        self.assertEqual(self.read_json(os.path.join(build, "uuids.json"))["build"], "dev")

    def test_a_zip_named_otherwise_is_kept_under_its_symbols(self):
        path = self.release_zip("symbols.zip", {"Apparition.app": APP})
        status, out, _ = self.run_import(path)
        self.assertEqual(status, 0)
        self.assertRegex(out, r"^symbols\.zip: kept 1 UUID as com\.example\.apparition@release-[0-9a-f]{12}\n$")

    def test_a_zip_that_reaches_outside_or_holds_no_symbols_is_refused(self):
        escape = os.path.join(self.tmp.name, "escape-1.0.0-iOS-dSYMs.zip")
        with zipfile.ZipFile(escape, "w") as z:
            z.writestr("../outside.dSYM/Contents/Resources/DWARF/x", APP)
        empty = os.path.join(self.tmp.name, "empty-1.0.0-iOS-dSYMs.zip")
        with zipfile.ZipFile(empty, "w") as z:
            z.writestr("README.txt", "nothing here")
        status, out, err = self.run_import(escape, empty)
        self.assertEqual((status, out), (1, ""))
        self.assertIn("unsafe path in the zip: '../outside.dSYM/Contents/Resources/DWARF/x'", err)
        self.assertIn("no dSYM with a binary UUID in it", err)
        self.assertEqual(os.listdir(self.dsyms), [], "nothing was kept and no staging folder is left")
        self.assertFalse(os.path.exists(os.path.join(self.tmp.name, "outside.dSYM")))


if __name__ == "__main__":
    unittest.main()
