"""Tests for Tools/debugtrace-mcp: python3 -m unittest discover -s Tests/DebugTraceMCPTests"""
import importlib.machinery
import importlib.util
import json
import os
import unittest

PATH = os.path.join(os.path.dirname(__file__), "..", "..", "Tools", "debugtrace-mcp")
spec = importlib.util.spec_from_loader("debugtrace_mcp", importlib.machinery.SourceFileLoader("debugtrace_mcp", PATH))
mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mcp)


class Recorder:
    """Stands in for the app: records what the call tool would send."""

    def __init__(self):
        self.sent = []
        self._saved = (mcp.resolve, mcp.verified, mcp.request)

    def __enter__(self):
        mcp.resolve = lambda app: {"app": app}
        mcp.verified = lambda session: session
        def request(session, path, body=None):
            self.sent.append((session, path, body))
            return 200, "application/json", json.dumps({"ok": True, "data": {}}).encode()
        mcp.request = request
        return self

    def __exit__(self, *exc):
        mcp.resolve, mcp.verified, mcp.request = self._saved


def call_tool(name, arguments):
    reply = mcp.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                        "params": {"name": name, "arguments": arguments}})
    return reply["result"]


def notes(result):
    return [c["text"] for c in result["content"] if c["text"].startswith("note:")]


class CallArguments(unittest.TestCase):
    def sent_arguments(self, arguments):
        with Recorder() as rec:
            result = call_tool("call", arguments)
        self.assertFalse(result.get("isError"), result)
        (_, path, body), = rec.sent
        self.assertEqual(path, "/_call")
        return body, result

    def test_canonical_form_passes_through_without_a_note(self):
        body, result = self.sent_arguments({"endpoint": "_logs", "arguments": {"level": "error"}})
        self.assertEqual(body, {"name": "_logs", "arguments": {"level": "error"}})
        self.assertEqual(notes(result), [])

    def test_aliases_for_arguments_are_accepted_and_reported(self):
        for alias in ("args", "params", "parameters", "input", "payload", "body"):
            with self.subTest(alias=alias):
                body, result = self.sent_arguments({"endpoint": "_trace", alias: {"upload": True}})
                self.assertEqual(body["arguments"], {"upload": True})
                self.assertIn(f"`{alias}` was accepted as `arguments`", notes(result)[0])

    def test_aliases_for_endpoint_and_app(self):
        body, result = self.sent_arguments({"name": "_info", "bundleId": "pro.example.app"})
        self.assertEqual(body["name"], "_info")
        self.assertEqual(len(notes(result)), 1)
        self.assertIn("`name` was accepted as `endpoint`", notes(result)[0])
        self.assertIn("`bundleId` was accepted as `app`", notes(result)[0])

    def test_flattened_endpoint_arguments_are_treated_as_arguments(self):
        body, result = self.sent_arguments({"endpoint": "_logs", "level": "error", "limit": 5})
        self.assertEqual(body["arguments"], {"level": "error", "limit": 5})
        self.assertIn("top level", notes(result)[0])

    def test_arguments_given_as_a_json_string(self):
        body, result = self.sent_arguments({"endpoint": "_logs", "arguments": '{"level": "error"}'})
        self.assertEqual(body["arguments"], {"level": "error"})
        self.assertIn("JSON string", notes(result)[0])

    def test_no_arguments_sends_an_empty_object(self):
        body, _ = self.sent_arguments({"endpoint": "_info"})
        self.assertEqual(body["arguments"], {})

    def test_both_alias_and_canonical_is_an_error(self):
        with Recorder() as rec:
            result = call_tool("call", {"endpoint": "_logs", "arguments": {"a": 1}, "args": {"b": 2}})
        self.assertTrue(result["isError"])
        self.assertIn("given twice", result["content"][0]["text"])
        self.assertEqual(rec.sent, [])

    def test_flattened_arguments_next_to_arguments_is_an_error(self):
        with Recorder() as rec:
            result = call_tool("call", {"endpoint": "_logs", "arguments": {}, "level": "error"})
        self.assertTrue(result["isError"])
        self.assertIn("inside `arguments`", result["content"][0]["text"])
        self.assertEqual(rec.sent, [])

    def test_bad_argument_types_are_errors_with_hints(self):
        for bad in ("not json", [1, 2], 5):
            with self.subTest(bad=bad), Recorder() as rec:
                result = call_tool("call", {"endpoint": "_logs", "arguments": bad})
                self.assertTrue(result["isError"])
                self.assertIn("hint:", result["content"][0]["text"])
                self.assertEqual(rec.sent, [])

    def test_missing_endpoint_still_says_what_to_do(self):
        with Recorder():
            result = call_tool("call", {})
        self.assertTrue(result["isError"])
        self.assertIn("`endpoint` is required", result["content"][0]["text"])


class LargeReplies(unittest.TestCase):
    """A whole-run `_logs` read is bigger than an agent's tool result."""

    def run_call(self, reply):
        import tempfile
        saved = (mcp.resolve, mcp.verified, mcp.request)
        with tempfile.TemporaryDirectory() as root:
            mcp.resolve = lambda app: {"app": app, "projectRoot": root}
            mcp.verified = lambda session: session
            mcp.request = lambda session, path, body=None: (200, "application/json", json.dumps(reply).encode())
            try:
                result = call_tool("call", {"app": "Raven", "endpoint": "_logs"})
                body = json.loads(result["content"][0]["text"])
                saved_text = open(body["savedTo"]).read() if "savedTo" in body else None
            finally:
                mcp.resolve, mcp.verified, mcp.request = saved
        return result, body, saved_text

    def test_a_large_log_reply_is_saved_as_lines_with_the_newest_inline(self):
        lines = [f"2026-10-20T12:{i // 60:02d}:{i % 60:02d}Z I cameraProxy: latency {i} " + "x" * 80
                 for i in range(1200)]
        reply = {"ok": True, "data": {"source": "app", "entries": lines, "returned": 1200, "matched": 1200,
                                      "truncated": False, "lastSequence": 1200, "categories": {"cameraProxy": 1200}}}
        result, body, saved_text = self.run_call(reply)
        self.assertNotIn("isError", result)
        self.assertTrue(body["savedTo"].endswith(".log"))
        self.assertEqual(saved_text.splitlines(), lines)
        self.assertEqual(body["newest"], lines[-mcp.SPILL_TAIL_LINES:])
        self.assertEqual(body["categories"], {"cameraProxy": 1200})
        self.assertIn("excludeCategory", body["hint"])
        self.assertLess(len(result["content"][0]["text"]), mcp.MAX_INLINE_REPLY)

    def test_a_small_reply_is_returned_inline_unchanged(self):
        reply = {"ok": True, "data": {"entries": ["one line"], "returned": 1}}
        result, body, saved_text = self.run_call(reply)
        self.assertIsNone(saved_text)
        self.assertEqual(body, reply)

    def test_another_large_reply_is_saved_as_json(self):
        reply = {"ok": True, "data": {"blob": "y" * (mcp.MAX_INLINE_REPLY + 10)}}
        _, body, saved_text = self.run_call(reply)
        self.assertTrue(body["savedTo"].endswith(".json"))
        self.assertEqual(json.loads(saved_text), reply)
        self.assertEqual(body["dataKeys"], ["blob"])


class OtherTools(unittest.TestCase):
    def test_unknown_parameter_gets_a_did_you_mean_and_the_valid_list(self):
        with Recorder() as rec:
            result = call_tool("trace", {"nte": "x"})
        self.assertTrue(result["isError"])
        text = result["content"][0]["text"]
        self.assertIn("unknown parameter `nte`", text)
        self.assertIn("did you mean `note`", text)
        self.assertIn("valid parameters:", text)
        self.assertEqual(rec.sent, [])

    def test_trace_accepts_app_alias_and_reports_it(self):
        with Recorder() as rec:
            # request() returns a bare ok reply, so the trace tool fails after normalising:
            # what matters here is that the alias reached it as `app`.
            call_tool("trace", {"bundleId": "pro.example.app", "note": "n"})
        self.assertEqual(rec.sent[0][0], {"app": "pro.example.app"})

    def test_apps_takes_no_parameters(self):
        result = call_tool("apps", {"x": 1})
        self.assertTrue(result["isError"])
        self.assertIn("valid parameters: none", result["content"][0]["text"])

    def test_help_rejects_arguments_with_the_valid_names(self):
        result = call_tool("help", {"arguments": {}})
        self.assertTrue(result["isError"])
        self.assertIn("app, endpoint", result["content"][0]["text"])

    def test_help_can_ask_for_one_module(self):
        with Recorder() as rec:
            result = call_tool("help", {"module": "hypnos film"})
        self.assertFalse(result.get("isError"), result)
        self.assertEqual(rec.sent[0][1], "/?module=hypnos%20film")

    def test_help_for_one_endpoint_wins_over_a_module(self):
        with Recorder() as rec:
            call_tool("help", {"endpoint": "film", "module": "hypnos"})
        self.assertEqual(rec.sent[0][1], "/?endpoint=film")

    def test_non_object_tool_arguments(self):
        reply = mcp.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                            "params": {"name": "apps", "arguments": [1]}})
        self.assertTrue(reply["result"]["isError"])


ZONE = r"""Browsing for _debugtrace._tcp.local
_debugtrace._tcp                                PTR     Spatial\032Home\032\195\169._debugtrace._tcp
Spatial\032Home\032\195\169._debugtrace._tcp   SRV     0 0 8643 ixPhone.local. ; Replace with unicast FQDN of target host
Spatial\032Home\032\195\169._debugtrace._tcp   TXT     "txtvers=1" "bundleId=pro.example.home" "name=Spatial Home" "keyId=k1" "build=abc1234"
Half._debugtrace._tcp                           SRV     0 0 8644 avp.local. ; no TXT yet
_other._tcp                                     PTR     Nope._other._tcp
Nope._other._tcp                                SRV     0 0 1 x.local.
Nope._other._tcp                                TXT     "a=b"
"""


class Discovery(unittest.TestCase):
    def setUp(self):
        import tempfile
        self.keys = tempfile.mkdtemp()
        self._saved = (mcp.KEY_DIR, mcp.reachable)
        mcp.KEY_DIR = self.keys
        # No real network: only the hosts a test lists answer.
        self.answering = set()
        mcp.reachable = lambda host, port, timeout=1.0: (host, port) in self.answering

    def tearDown(self):
        mcp.KEY_DIR, mcp.reachable = self._saved

    def ledger(self, key_id, **record):
        with open(os.path.join(self.keys, f"{key_id}.json"), "w") as handle:
            json.dump(record, handle)

    def test_parses_complete_services_only(self):
        services = mcp.parse_zone(ZONE)
        self.assertEqual(len(services), 1)
        service, = services
        self.assertEqual(service["instance"], "Spatial Home é")
        self.assertEqual((service["host"], service["port"]), ("ixPhone.local", 8643))
        self.assertEqual(service["txt"]["bundleId"], "pro.example.home")
        self.assertEqual(service["txt"]["name"], "Spatial Home")

    def test_txt_values_with_quotes_and_equals(self):
        zone = 'A._debugtrace._tcp SRV 0 0 1 h.local.\nA._debugtrace._tcp TXT "name=say \\"hi\\"" "x=a=b"'
        service, = mcp.parse_zone(zone)
        self.assertEqual(service["txt"]["name"], 'say "hi"')
        self.assertEqual(service["txt"]["x"], "a=b")

    def signed_zone(self, token="tok", nonce="0011223344556677"):
        return ('debugtrace-00112233._debugtrace._tcp SRV 0 0 8643 ixPhone.local.\n'
                f'debugtrace-00112233._debugtrace._tcp TXT "txtvers=3" "n={nonce}" "t={mcp.advertisement_tag(token, nonce)}"')

    def test_a_key_id_alone_is_never_sent_a_token(self):
        # An old record names its keyId, which anything on the network can copy.
        self.ledger("k1", device="ixPhone", commandToken="tok")
        session, = mcp.discovered_sessions(mcp.parse_zone(ZONE))
        self.assertFalse(session["attachable"])
        self.assertNotIn("token", session)

    def test_ledger_token_makes_a_service_attachable(self):
        self.ledger("k1", device="ixPhone", commandToken="tok")
        session, = mcp.discovered_sessions(mcp.parse_zone(self.signed_zone()))
        self.assertTrue(session["attachable"])
        self.assertEqual(session["token"], "tok")
        self.assertEqual(session["url"], "http://ixPhone.local:8643")
        self.assertEqual(session["device"], "ixPhone")
        self.assertNotIn("token", mcp.describe(session))
        self.assertNotIn("proof", mcp.describe(session))

    def test_an_attachable_service_is_reached_at_its_tailnet_name_when_that_answers(self):
        # macOS refuses Python's LAN connections, so the `.local` host is the fallback.
        self.ledger("k1", device="ixPhone", commandToken="tok")
        self.answering = {("ixphone", 8643)}
        session, = mcp.discovered_sessions(mcp.parse_zone(self.signed_zone()))
        self.assertEqual(session["url"], "http://ixphone:8643")
        self.answering = {("ixphone", 9999)}
        session, = mcp.discovered_sessions(mcp.parse_zone(self.signed_zone()))
        self.assertEqual(session["url"], "http://ixPhone.local:8643")

    def test_an_unattachable_service_is_not_probed(self):
        def refuse(*args, **kwargs):
            raise AssertionError("probed a service nobody can attach to")
        mcp.reachable = refuse
        session, = mcp.discovered_sessions(mcp.parse_zone(ZONE))
        self.assertEqual(session["url"], "http://ixPhone.local:8643")

    def test_apps_says_whether_live_patching_is_ready(self):
        launched = mcp.describe({"appName": "A", "injectDir": "/p/build/inject"})
        self.assertIs(launched["inject"]["ready"], True)
        self.assertNotIn("/p/build/inject", json.dumps(launched))
        self.assertIs(mcp.describe({"appName": "A", "source": "record"})["inject"]["ready"], False)
        self.assertEqual(mcp.describe({"appName": "A", "source": "bonjour"})["inject"]["ready"], "unknown")

    def test_unknown_or_tokenless_builds_are_listed_but_not_attachable(self):
        session, = mcp.discovered_sessions(mcp.parse_zone(ZONE))
        self.assertFalse(session["attachable"])
        self.assertIn("ledger", session["reason"])
        self.ledger("k1", device="ixPhone")
        session, = mcp.discovered_sessions(mcp.parse_zone(ZONE))
        self.assertFalse(session["attachable"])
        self.assertIn("no command token", session["reason"])

    def test_a_tagged_advertisement_is_recognised_only_by_the_ledger_holding_its_token(self):
        nonce = "0011223344556677"
        # The pair DebugTraceServer's AttachTests pins too.
        self.assertEqual(mcp.advertisement_tag("tok", nonce), "2N7A_4Gb9-GQ1mCG")
        self.assertEqual(mcp.legacy_advertisement_tag("tok", nonce), "2q1z0OLi6fUaWdLY")
        zone = ('debugtrace-00112233._debugtrace._tcp SRV 0 0 8642 ixPhone.local.\n'
                f'debugtrace-00112233._debugtrace._tcp TXT "txtvers=3" "n={nonce}" "t={mcp.advertisement_tag("tok", nonce)}"')
        session, = mcp.discovered_sessions(mcp.parse_zone(zone))
        self.assertFalse(session["attachable"])
        self.assertIsNone(session["bundleId"])
        self.ledger("k0", keyId="k0", bundleId="pro.example.nope", commandToken="other")
        self.ledger("k2", keyId="k2", bundleId="pro.example.home", build="abc1234", device="ixPhone",
                    project="/Users/x/Projects/SpatialHome", commandToken="tok")
        session, = mcp.discovered_sessions(mcp.parse_zone(zone))
        self.assertTrue(session["attachable"])
        self.assertEqual((session["appName"], session["bundleId"], session["build"], session["keyId"]),
                         ("SpatialHome", "pro.example.home", "abc1234", "k2"))
        self.assertEqual(session["token"], "tok")
        self.assertTrue(session["proof"], "found by Bonjour: signed requests only")
        # A build from before signed requests is named but not attached: its tag can be copied.
        old = zone.replace("txtvers=3", "txtvers=2").replace(mcp.advertisement_tag("tok", nonce), mcp.legacy_advertisement_tag("tok", nonce))
        session, = mcp.discovered_sessions(mcp.parse_zone(old))
        self.assertFalse(session["attachable"])
        self.assertNotIn("token", session)
        self.assertIn("rebuild", session["reason"])

    def test_a_request_proof_is_the_servers_vector(self):
        proof = mcp.request_proof("tok", "00112233445566778899aabbccddeeff", "POST", "/_call", b'{"name":"_info"}')
        self.assertEqual(proof, "XBj45-WJrouo1KLc21k4unl9KF-WTwtS1s7fo9YLj2o")

    def test_key_ids_cannot_escape_the_ledger(self):
        self.assertIsNone(mcp.ledger_record("../../etc/passwd"))
        self.assertIsNone(mcp.ledger_record(None))

    def test_a_session_record_wins_over_its_own_advertisement(self):
        saved = (mcp.session_records, mcp.recent_discoveries)
        try:
            mcp.session_records = lambda: [{"bundleId": "pro.example.home", "url": "http://ixphone:8643", "consoleLog": "/x"}]
            mcp.recent_discoveries = lambda: [
                {"bundleId": "pro.example.home", "url": "http://ixPhone.local:8643", "attachable": True},
                {"bundleId": "pro.example.other", "url": "http://ixPhone.local:8644", "attachable": False},
            ]
            sessions = mcp.all_sessions()
            self.assertEqual([s.get("consoleLog") for s in sessions], ["/x", None])
            self.assertEqual(len(mcp.live_sessions()), 1)
        finally:
            mcp.session_records, mcp.recent_discoveries = saved

    def test_live_session_record_follows_bonjour_when_listener_restarts_on_a_new_port(self):
        saved = (mcp.session_records, mcp.recent_discoveries)
        try:
            mcp.session_records = lambda: [{
                "appName": "Longwave", "bundleId": "pro.longwave.app", "device": "AVP",
                "keyId": "k-build-1", "url": "http://avp:8643", "consoleLog": "/tmp/avp.log",
                "projectRoot": "/Users/x/Projects/Longwave", "startedAt": "2026-12-17T15:13:21+00:00",
                "token": "tok",
            }]
            mcp.recent_discoveries = lambda: [{
                "appName": "Longwave", "bundleId": "pro.longwave.app", "device": "AVP",
                "keyId": "k-build-1", "build": "d10722a8", "url": "http://avp:8644",
                "source": "bonjour", "attachable": True, "proof": True, "token": "tok",
            }]
            sessions = mcp.all_sessions()
            self.assertEqual(len(sessions), 1)
            session, = sessions
            self.assertEqual(session["url"], "http://avp:8644")
            self.assertTrue(session.get("proof"))
            self.assertEqual(session["consoleLog"], "/tmp/avp.log")
            self.assertEqual(session["projectRoot"], "/Users/x/Projects/Longwave")
            self.assertEqual(session["build"], "d10722a8")
        finally:
            mcp.session_records, mcp.recent_discoveries = saved

    def test_same_bundle_and_port_on_two_devices_are_both_listed(self):
        saved = (mcp.session_records, mcp.recent_discoveries)
        try:
            mcp.session_records = lambda: [{
                "appName": "Hypnos", "bundleId": "pro.example.hypnos", "device": "AVP",
                "keyId": "k-avp", "url": "http://avp:8643", "consoleLog": "/tmp/avp.log",
            }]
            mcp.recent_discoveries = lambda: [{
                "appName": "Hypnos", "bundleId": "pro.example.hypnos", "device": "ixPhone",
                "keyId": "k-phone", "url": "http://ixphone:8643", "source": "bonjour",
                "attachable": True, "proof": True,
            }]
            sessions = mcp.all_sessions()
            self.assertEqual([s["device"] for s in sessions], ["AVP", "ixPhone"])
        finally:
            mcp.session_records, mcp.recent_discoveries = saved

    def test_an_apparition_console_counts_as_a_live_streamer(self):
        import subprocess
        # `sh -c CMD NAME` shows NAME in its command line (`; :` keeps sh from exec-ing sleep).
        streamers = [subprocess.Popen(["/bin/sh", "-c", "sleep 30; :", name]) for name in ("apparition launch", "devicectl", "something else")]
        try:
            self.assertEqual([mcp.pid_is_console_streamer(p.pid) for p in streamers], [True, True, False])
        finally:
            for process in streamers:
                process.kill()
                process.wait()
        self.assertFalse(mcp.pid_is_console_streamer(None))

    def test_bonjour_recovers_injection_metadata_after_console_streamer_exits(self):
        import tempfile
        saved = (mcp.SESSIONS_DIR, mcp.pid_is_console_streamer, mcp.recent_discoveries)
        try:
            with tempfile.TemporaryDirectory() as directory:
                mcp.SESSIONS_DIR = directory
                mcp.pid_is_console_streamer = lambda pid: False
                record = {
                    "bundleId": "pro.example.app", "device": "ixPhone", "keyId": "build-key-1",
                    "url": "http://ixphone:8645", "pid": 12345, "projectRoot": "/Users/x/Projects/App",
                    "injectDir": "/Users/x/Projects/App/build/inject", "consoleLog": "/tmp/app.log",
                    "startedAt": "2026-10-18T12:00:00+00:00", "token": "old-token",
                }
                path = os.path.join(directory, "pro.example.app@ixPhone.json")
                with open(path, "w") as handle:
                    json.dump(record, handle)
                mcp.recent_discoveries = lambda: [{
                    "bundleId": "pro.example.app", "device": "ixPhone", "keyId": "build-key-1",
                    "url": "http://ixphone:8645", "token": "ledger-token", "attachable": True,
                    "source": "bonjour", "build": "abc1234",
                }]

                sessions = mcp.all_sessions()

                self.assertEqual(len(sessions), 1)
                self.assertEqual(sessions[0]["injectDir"], record["injectDir"])
                self.assertEqual(sessions[0]["projectRoot"], record["projectRoot"])
                self.assertEqual(sessions[0]["token"], "ledger-token")
                self.assertEqual(sessions[0]["source"], "bonjour")
                self.assertTrue(os.path.exists(path))
        finally:
            mcp.SESSIONS_DIR, mcp.pid_is_console_streamer, mcp.recent_discoveries = saved

    def test_dormant_session_metadata_is_not_listed_without_matching_bonjour(self):
        import tempfile
        saved = (mcp.SESSIONS_DIR, mcp.pid_is_console_streamer, mcp.recent_discoveries)
        try:
            with tempfile.TemporaryDirectory() as directory:
                mcp.SESSIONS_DIR = directory
                mcp.pid_is_console_streamer = lambda pid: False
                path = os.path.join(directory, "pro.example.app@ixPhone.json")
                with open(path, "w") as handle:
                    json.dump({"bundleId": "pro.example.app", "device": "ixPhone", "pid": 12345,
                               "url": "http://ixphone:8645", "keyId": "build-key-1"}, handle)
                mcp.recent_discoveries = lambda: []

                self.assertEqual(mcp.all_sessions(), [])
                self.assertTrue(os.path.exists(path))
        finally:
            mcp.SESSIONS_DIR, mcp.pid_is_console_streamer, mcp.recent_discoveries = saved

    def test_dormant_metadata_from_another_build_does_not_enable_injection(self):
        import tempfile
        saved = (mcp.SESSIONS_DIR, mcp.pid_is_console_streamer, mcp.recent_discoveries)
        try:
            with tempfile.TemporaryDirectory() as directory:
                mcp.SESSIONS_DIR = directory
                mcp.pid_is_console_streamer = lambda pid: False
                with open(os.path.join(directory, "pro.example.app@ixPhone.json"), "w") as handle:
                    json.dump({"bundleId": "pro.example.app", "device": "ixPhone", "pid": 12345,
                               "url": "http://ixphone:8645", "keyId": "old-build",
                               "injectDir": "/old/build/inject"}, handle)
                mcp.recent_discoveries = lambda: [{
                    "bundleId": "pro.example.app", "device": "ixPhone", "keyId": "new-build",
                    "url": "http://ixphone:8645", "token": "ledger-token", "attachable": True,
                    "source": "bonjour",
                }]

                session, = mcp.all_sessions()

                self.assertNotIn("injectDir", session)
        finally:
            mcp.SESSIONS_DIR, mcp.pid_is_console_streamer, mcp.recent_discoveries = saved


if __name__ == "__main__":
    unittest.main()


class ResolveAcrossDevices(unittest.TestCase):
    SESSIONS = [
        {"appName": "Convolution", "bundleId": "com.illixion.spatialstash", "device": "ixPhone"},
        {"appName": "Hypnos", "bundleId": "com.illixion.spatialstash", "device": "AVP"},
        {"appName": "xrTimer", "bundleId": "com.illixion.worldcast.xrTimer", "device": "AVP"},
    ]

    def setUp(self):
        self.saved = mcp.live_sessions
        mcp.live_sessions = lambda: [dict(s) for s in self.SESSIONS]

    def tearDown(self):
        mcp.live_sessions = self.saved

    def test_same_bundle_on_two_devices_names_the_qualified_forms(self):
        with self.assertRaises(mcp.ToolError) as caught:
            mcp.resolve("com.illixion.spatialstash")
        self.assertIn("com.illixion.spatialstash@AVP", caught.exception.hint)
        self.assertIn("com.illixion.spatialstash@ixPhone", caught.exception.hint)

    def test_device_suffix_picks_one(self):
        self.assertEqual(mcp.resolve("com.illixion.spatialstash@ixphone")["device"], "ixPhone")
        self.assertEqual(mcp.resolve("Hypnos@AVP")["device"], "AVP")

    def test_the_internal_project_name_finds_an_app_listed_under_its_display_name(self):
        """Hypnos ships as Convolution: a launch record names the app by its display name and
        carries the project folder, so `Hypnos@ATV` finds it, as does the display name or the
        bundle id, each with or without the device."""
        launched = {"appName": "Convolution", "bundleId": "com.illixion.spatialstash", "device": "ATV",
                    "projectRoot": "/Users/someone/Projects/Hypnos"}
        mcp.live_sessions = lambda: [dict(launched), {"appName": "Longwave", "bundleId": "pro.longwave.ios", "device": "ixPhone"}]
        for name in ("Hypnos@ATV", "hypnos@atv", "Convolution@ATV", "com.illixion.spatialstash@ATV", "hypnos", "Hypnos", "spatialstash"):
            self.assertEqual(mcp.resolve(name)["device"], "ATV", name)
        with self.assertRaises(mcp.ToolError):
            mcp.resolve("Hypnos@ixPhone")

    def test_unknown_device_lists_the_known_ones(self):
        with self.assertRaises(mcp.ToolError) as caught:
            mcp.resolve("xrTimer@ATV")
        self.assertIn("AVP", caught.exception.hint)

    def test_device_qualified_lookup_retries_a_missed_bonjour_browse(self):
        saved = (mcp.live_sessions, mcp.discovered_sessions, mcp.time.sleep, dict(mcp._discovery))
        mcp.discovered_sessions = lambda: []
        mcp.time.sleep = lambda _: None
        try:
            for first_result in ([], [dict(self.SESSIONS[0])]):
                attempts = iter((first_result, [dict(self.SESSIONS[1])]))
                mcp.live_sessions = lambda: next(attempts, [dict(self.SESSIONS[1])])
                self.assertEqual(mcp.resolve("Hypnos@AVP")["device"], "AVP")
        finally:
            mcp.live_sessions, mcp.discovered_sessions, mcp.time.sleep, mcp._discovery = saved

    def test_device_qualified_lookup_can_use_authenticated_launch_record(self):
        saved = (mcp.live_sessions, mcp.discovered_sessions, mcp.session_records, mcp.time.sleep, dict(mcp._discovery))
        record = dict(self.SESSIONS[1], token="private-token", url="http://avp:8644")
        mcp.live_sessions = lambda: []
        mcp.discovered_sessions = lambda: []
        mcp.session_records = lambda: [record]
        mcp.time.sleep = lambda _: None
        try:
            self.assertEqual(mcp.resolve("Hypnos@AVP"), record)
        finally:
            mcp.live_sessions, mcp.discovered_sessions, mcp.session_records, mcp.time.sleep, mcp._discovery = saved


class ListingReachesNoApp(unittest.TestCase):
    """Any request makes the device ask "Allow debug access?"; listing must not."""

    def test_apps_and_discover_make_no_request(self):
        saved = (mcp.all_sessions, mcp.request)
        mcp.all_sessions = lambda: [{"appName": "Hypnos", "bundleId": "com.example.hypnos", "device": "AVP",
                                     "url": "http://avp:8642", "keyId": "k1"}]
        def refuse(*args, **kwargs):
            raise AssertionError("listing apps sent a request to an app")
        mcp.request = refuse
        try:
            result = call_tool("apps", {})
            self.assertFalse(result.get("isError"), result)
            self.assertIn("Hypnos", result["content"][0]["text"])
        finally:
            mcp.all_sessions, mcp.request = saved


class LocalSockets(unittest.TestCase):
    """Mac apps on the `.local` binding: a Unix socket and a record beside it, no network port."""

    def setUp(self):
        import tempfile
        # Short: a socket path is limited to 103 bytes.
        self.dir = tempfile.mkdtemp(dir="/tmp", prefix="dts")
        self.keys = tempfile.mkdtemp()
        self._saved = (mcp.SOCKET_DIR, mcp.KEY_DIR, mcp.recent_discoveries, mcp.session_records, mcp.paired_sessions)
        mcp.SOCKET_DIR, mcp.KEY_DIR = self.dir, self.keys
        mcp.recent_discoveries = lambda max_age=5.0: []
        mcp.session_records = lambda: []
        mcp.paired_sessions = lambda: []
        self.servers = []

    def tearDown(self):
        mcp.SOCKET_DIR, mcp.KEY_DIR, mcp.recent_discoveries, mcp.session_records, mcp.paired_sessions = self._saved
        for server in self.servers:
            server.shutdown()
            server.server_close()

    def serve(self, name="%d-1" % os.getpid(), record=None, seen=None):
        """A stand-in app on a real Unix socket, answering every request with `_info`."""
        import socketserver, threading, http.server
        seen = seen if seen is not None else []

        class Handler(http.server.BaseHTTPRequestHandler):
            def address_string(self):
                return "local"

            def log_message(self, *args):
                pass

            def handle_one(self):
                length = int(self.headers.get("Content-Length") or 0)
                seen.append((self.command, self.path, self.headers.get("Authorization"), self.rfile.read(length)))
                body = json.dumps({"ok": True, "data": {"app": {"bundleId": "com.example.mac"}}}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            do_GET = do_POST = handle_one

        class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

        path = os.path.join(self.dir, name + ".sock")
        server = Server(path, Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.servers.append(server)
        record = record if record is not None else {"bundleId": "com.example.mac", "appName": "MacApp",
                                                     "keyId": "k1", "tokenRequired": True, "socket": "/elsewhere"}
        with open(os.path.join(self.dir, name + ".json"), "w") as handle:
            json.dump(record, handle)
        return path, seen

    def ledger(self, key_id, **record):
        with open(os.path.join(self.keys, f"{key_id}.json"), "w") as handle:
            json.dump(record, handle)

    def test_a_local_app_is_listed_from_its_record_with_the_ledger_token(self):
        path, _ = self.serve()
        self.ledger("k1", commandToken="tok", build="abc")
        session, = mcp.all_sessions()
        self.assertEqual(session["source"], "local")
        # The socket beside the record, not the path the record names.
        self.assertEqual(session["url"], "unix:" + path)
        self.assertEqual(session["token"], "tok")
        self.assertTrue(session["attachable"])
        self.assertEqual(session["build"], "abc")
        self.assertEqual(session["device"], mcp.THIS_MAC)
        self.assertNotIn("token", mcp.describe(session))
        self.assertEqual(mcp.describe(session)["inject"]["ready"], "unknown")

    def test_requests_go_over_the_socket_with_a_plain_bearer(self):
        _, seen = self.serve()
        self.ledger("k1", commandToken="tok")
        session = mcp.verified(mcp.resolve("MacApp"))
        status, _, raw = mcp.request(session, "/_call", {"name": "_info", "arguments": {}})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(raw)["data"]["app"]["bundleId"], "com.example.mac")
        self.assertEqual(seen[0][:3], ("GET", "/_info", "Bearer tok"))
        self.assertEqual(seen[-1][0], "POST")
        self.assertEqual(json.loads(seen[-1][3])["name"], "_info")

    def test_dead_processes_and_unknown_builds(self):
        self.serve(name="99999999-1")  # no such pid
        self.assertEqual(mcp.all_sessions(), [])
        self.serve()
        session, = mcp.all_sessions()  # k1 is not in the ledger
        self.assertFalse(session["attachable"])
        self.assertIn("ledger", session["reason"])
        self.assertNotIn("token", session)

    def test_an_open_server_needs_no_token(self):
        self.serve(record={"bundleId": "com.example.mac", "appName": "MacApp", "tokenRequired": False})
        session, = mcp.all_sessions()
        self.assertTrue(session["attachable"])
        self.assertNotIn("token", session)

    def test_the_socket_wins_over_the_same_builds_advertisement(self):
        self.serve()
        self.ledger("k1", commandToken="tok")
        mcp.recent_discoveries = lambda max_age=5.0: [{"appName": "MacApp", "bundleId": "com.example.mac", "keyId": "k1",
                                                       "url": "http://mac:8642", "source": "bonjour", "attachable": True}]
        session, = mcp.all_sessions()
        self.assertEqual(session["source"], "local")

    def test_listing_connects_to_no_socket(self):
        self.serve()
        self.ledger("k1", commandToken="tok")
        saved = mcp.unix_request
        def refuse(*args, **kwargs):
            raise AssertionError("listing apps connected to an app")
        mcp.unix_request = refuse
        try:
            result = call_tool("apps", {})
            self.assertFalse(result.get("isError"), result)
            self.assertIn("MacApp", result["content"][0]["text"])
        finally:
            mcp.unix_request = saved
