import importlib.machinery
import importlib.util
import json
import os
import tempfile
import unittest

PATH = os.path.join(os.path.dirname(__file__), "..", "..", "Tools", "debugtrace-mcp")
spec = importlib.util.spec_from_loader("debugtrace_mcp_panel", importlib.machinery.SourceFileLoader("debugtrace_mcp_panel", PATH))
mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mcp)


class Panels(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        mcp.PANELS_DIR = self.dir
        mcp.resolve = lambda app: (_ for _ in ()).throw(mcp.ToolError("no apps running"))

    def body(self, result):
        return json.loads(result["content"][0]["text"])

    def test_create_list_remove_by_bundle_id(self):
        controls = [{"kind": "slider", "tunable": "hdr.peakNits"},
                    {"kind": "slider", "endpoint": "setGain", "argument": "gain", "min": 0, "max": 2},
                    {"kind": "readout", "endpoint": "stats", "path": "peak"}]
        reply = self.body(mcp.tool_panel({"app": "com.example.app", "name": "hdr", "title": "HDR", "controls": controls}))
        self.assertTrue(reply["ok"])
        with open(os.path.join(self.dir, "com.example.app", "hdr.json")) as handle:
            self.assertEqual(json.load(handle)["controls"], controls)
        listed = self.body(mcp.tool_panel({"app": "com.example.app"}))
        self.assertEqual([p["name"] for p in listed["panels"]], ["hdr"])
        self.assertTrue(self.body(mcp.tool_panel({"app": "com.example.app", "name": "hdr", "remove": True}))["removed"])

    def test_bad_controls_are_refused_with_reasons(self):
        bad = [
            [{"kind": "dial", "tunable": "a"}],
            [{"kind": "slider"}],
            [{"kind": "slider", "tunable": "a", "endpoint": "b"}],
            [{"kind": "slider", "endpoint": "b", "argument": "x"}],
            [{"kind": "toggle", "endpoint": "b"}],
            [{"kind": "button", "tunable": "a"}],
        ]
        for controls in bad:
            with self.assertRaises(mcp.ToolError):
                mcp.tool_panel({"app": "com.example.app", "name": "p", "controls": controls})
        with self.assertRaises(mcp.ToolError):
            mcp.tool_panel({"app": "com.example.app", "name": "../x", "controls": [{"kind": "toggle", "tunable": "a"}]})

    def test_no_app_and_no_bundle_id_says_so(self):
        with self.assertRaises(mcp.ToolError):
            mcp.tool_panel({"app": "Hypnos"})


if __name__ == "__main__":
    unittest.main()
