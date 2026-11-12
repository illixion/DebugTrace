"""Paired apps in Tools/debugtrace-mcp: python3 -m unittest discover -s Tests/DebugTraceMCPTests"""
import importlib.machinery
import importlib.util
import json
import os
import stat
import sys
import tempfile
import textwrap
import unittest

PATH = os.path.join(os.path.dirname(__file__), "..", "..", "Tools", "debugtrace-mcp")
spec = importlib.util.spec_from_loader("debugtrace_mcp_paired", importlib.machinery.SourceFileLoader("debugtrace_mcp_paired", PATH))
mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mcp)

RECORD = {"hostID": "ABCDEF12-0000-0000-0000-000000000000", "name": "Apparition on Apple Vision Pro",
          "computerID": "C0FFEE00-0000-0000-0000-000000000000", "token": "the-pairing-token",
          "addresses": ["192.168.1.20"], "pairedAt": "2026-11-13T10:00:00Z"}

# Stands in for `rave-debug proxy <app>`: a loopback HTTP server that wants its own
# bearer token, says where it listens on its first line, and stops when its input closes.
FAKE_HELPER = textwrap.dedent('''\
    #!/usr/bin/env python3
    import http.server, json, sys, threading
    TOKEN = "local-proxy-token"
    class Handler(http.server.BaseHTTPRequestHandler):
        def reply(self):
            ok = self.headers.get("Authorization") == "Bearer " + TOKEN
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length)) if length else None
            data = json.dumps({"ok": ok, "endpoint": self.path, "data": {"app": {"bundleId": "com.example.paired"},
                               "arguments": sys.argv[1:], "body": body}}).encode()
            self.send_response(200 if ok else 401)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        do_GET = do_POST = reply
        def log_message(self, *args): pass
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    print(json.dumps({"port": server.server_address[1], "token": TOKEN}), flush=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    sys.stdin.read()
    ''')


def call_tool(name, arguments):
    reply = mcp.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                        "params": {"name": name, "arguments": arguments}})
    return reply["result"]


class PairedApps(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        with open(os.path.join(self.directory.name, RECORD["hostID"] + ".json"), "w") as handle:
            json.dump(RECORD, handle)
        # Not records: this Mac's own id, and a file that isn't JSON.
        with open(os.path.join(self.directory.name, "computer-id"), "w") as handle:
            handle.write("C0FFEE00-0000-0000-0000-000000000000")
        with open(os.path.join(self.directory.name, "broken.json"), "w") as handle:
            handle.write("{")
        self.helper = os.path.join(self.directory.name, "fake-rave-debug")
        with open(self.helper, "w") as handle:
            handle.write(FAKE_HELPER.replace("#!/usr/bin/env python3", "#!" + sys.executable))
        os.chmod(self.helper, os.stat(self.helper).st_mode | stat.S_IXUSR)
        self.saved = (mcp.PAIRED_DIR, mcp.pair_helper, mcp.discovered_sessions, mcp.session_records, dict(mcp._proxies))
        mcp.PAIRED_DIR = self.directory.name
        mcp.pair_helper = lambda: self.helper
        mcp.discovered_sessions = lambda services=None: []
        mcp.session_records = lambda: []
        mcp._discovery["at"] = 0.0
        mcp._proxies.clear()

    def tearDown(self):
        mcp._stop_proxies()
        for running in mcp._proxies.values():
            running["process"].wait(timeout=10)
            running["process"].stdout.close()
            running["process"].stdin.close()
        mcp._proxies.clear()
        mcp.PAIRED_DIR, mcp.pair_helper, mcp.discovered_sessions, mcp.session_records, proxies = self.saved
        mcp._proxies.update(proxies)
        mcp._discovery["at"] = 0.0

    def test_a_pairing_is_listed_from_its_record_without_its_key_or_a_helper(self):
        def refuse(*args, **kwargs):
            raise AssertionError("listing started the helper")
        original = mcp.paired_endpoint
        mcp.paired_endpoint = refuse
        try:
            result = call_tool("apps", {})
        finally:
            mcp.paired_endpoint = original
        text = result["content"][0]["text"]
        self.assertFalse(result.get("isError"), result)
        listed = json.loads(text)["apps"]
        self.assertEqual([(a["appName"], a["device"], a["source"]) for a in listed],
                         [("Apparition", "Apple Vision Pro", "paired")])
        self.assertNotIn("the-pairing-token", text)
        self.assertFalse(listed[0]["inject"]["ready"])

    def test_a_call_goes_through_the_helpers_proxy_with_the_proxys_own_token(self):
        result = call_tool("call", {"app": "Apparition", "endpoint": "_info"})
        self.assertFalse(result.get("isError"), result)
        reply = json.loads(result["content"][0]["text"])
        self.assertTrue(reply["ok"])
        # The helper was asked for this pairing, by id.
        self.assertEqual(reply["data"]["arguments"], ["proxy", RECORD["hostID"]])
        self.assertNotIn("the-pairing-token", result["content"][0]["text"])
        # One helper serves every later call.
        first = mcp._proxies[RECORD["hostID"]]["process"].pid
        again = call_tool("call", {"app": "apparition", "endpoint": "teleport", "arguments": {"x": 1}})
        self.assertFalse(again.get("isError"), again)
        self.assertEqual(json.loads(again["content"][0]["text"])["data"]["body"],
                         {"name": "teleport", "arguments": {"x": 1}})
        self.assertEqual(mcp._proxies[RECORD["hostID"]]["process"].pid, first)

    def test_a_helper_that_stopped_is_started_again(self):
        self.assertFalse(call_tool("call", {"app": "Apparition", "endpoint": "_info"}).get("isError"))
        process = mcp._proxies[RECORD["hostID"]]["process"]
        process.stdin.close()
        process.wait(timeout=10)
        process.stdout.close()
        self.assertFalse(call_tool("call", {"app": "Apparition", "endpoint": "_info"}).get("isError"))
        self.assertNotEqual(mcp._proxies[RECORD["hostID"]]["process"].pid, process.pid)

    def test_without_the_helper_the_error_says_where_it_lives(self):
        mcp.pair_helper = lambda: None
        result = call_tool("call", {"app": "Apparition", "endpoint": "_info"})
        self.assertTrue(result.get("isError"))
        self.assertIn("rave-debug", result["content"][0]["text"])

    def test_an_app_launched_here_wins_over_a_pairing_with_the_same_app(self):
        launched = {"appName": "Apparition", "bundleId": "com.illixion.apparition", "device": "AVP",
                    "url": "http://avp:8642", "token": "t", "source": "session"}
        mcp.session_records = lambda: [dict(launched, pid=os.getpid())]
        saved = mcp.pid_is_console_streamer
        mcp.pid_is_console_streamer = lambda pid: True
        try:
            self.assertEqual(mcp.resolve("apparition")["source"], "session")
            # Unnamed, the launched app is meant: a pairing is listed whether or not its app is open.
            self.assertEqual(mcp.resolve(None)["source"], "session")
        finally:
            mcp.pid_is_console_streamer = saved
        mcp.session_records = lambda: []
        self.assertEqual(mcp.resolve(None)["source"], "paired")

    def test_the_helper_is_found_beside_the_checkout_or_where_the_environment_says(self):
        mcp.pair_helper = self.saved[1]
        saved = os.environ.get("DEBUGTRACE_PAIR_HELPER")
        try:
            os.environ["DEBUGTRACE_PAIR_HELPER"] = self.helper
            self.assertEqual(mcp.pair_helper(), self.helper)
            os.environ["DEBUGTRACE_PAIR_HELPER"] = os.path.join(self.directory.name, "missing")
            self.assertIsNone(mcp.pair_helper())
        finally:
            if saved is None:
                del os.environ["DEBUGTRACE_PAIR_HELPER"]
            else:
                os.environ["DEBUGTRACE_PAIR_HELPER"] = saved


if __name__ == "__main__":
    unittest.main()
