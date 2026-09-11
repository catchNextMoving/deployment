import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock


SCRIPT = Path(__file__).parents[1] / "scripts" / "search_deployment_continuity.py"
DEPLOY_SCRIPT = Path(__file__).parents[1] / "scripts" / "deploy-service.sh"
SPEC = importlib.util.spec_from_file_location("search_deployment_continuity", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class SseParserTest(unittest.TestCase):
    def test_parses_named_json_event_and_retry(self):
        parser = MODULE.SseParser()
        self.assertIsNone(parser.feed("retry: 2500"))
        self.assertIsNone(parser.feed("id: sse:test"))
        self.assertIsNone(parser.feed("event: chart-search"))
        self.assertIsNone(parser.feed('data: {"requestId":10,"status":"RUNNING"}'))

        event = parser.feed("")

        self.assertEqual(("chart-search", '{"requestId":10,"status":"RUNNING"}', "sse:test"), event)
        self.assertEqual(2500, parser.retry_millis)

    def test_ignores_comment_heartbeat(self):
        parser = MODULE.SseParser()
        self.assertIsNone(parser.feed(":keepalive"))
        self.assertIsNone(parser.feed(""))


class MultipartTest(unittest.TestCase):
    def test_encodes_json_and_image_parts(self):
        body, content_type = MODULE.encode_multipart([
            ("contentJson", json.dumps({"resultLimit": 10}).encode(), "application/json", None),
            ("images", b"png", "image/png", "fixture.png"),
        ])

        self.assertTrue(content_type.startswith("multipart/form-data; boundary="))
        self.assertIn(b'name="contentJson"', body)
        self.assertIn(b"Content-Type: application/json", body)
        self.assertIn(b'name="images"; filename="fixture.png"', body)


class FixtureTest(unittest.TestCase):
    def test_generates_valid_png_signature(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fixture.png"
            MODULE.generate_chart_fixture(path, width=320, height=180)
            data = path.read_bytes()

        self.assertTrue(data.startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertGreater(len(data), 500)


class SecurityBoundaryTest(unittest.TestCase):
    def test_accepts_only_fixed_ingress_origins(self):
        self.assertEqual(
            "https://catchnexttrading.com",
            MODULE.validate_base_url("https://catchnexttrading.com/"),
        )
        self.assertEqual(
            "http://127.0.0.1:18080",
            MODULE.validate_base_url("http://127.0.0.1:18080"),
        )
        for value in (
            "https://example.com",
            "https://catchnexttrading.com.evil.example",
            "https://catchnexttrading.com/path",
            "https://user@catchnexttrading.com",
            "http://catchnexttrading.com",
        ):
            with self.subTest(value=value), self.assertRaises(MODULE.ProbeError):
                MODULE.validate_base_url(value)

    def test_redirect_handler_never_forwards_request(self):
        handler = MODULE.NoRedirectHandler()
        request = object()

        redirected = handler.redirect_request(request, None, 302, "Found", {}, "https://example.com")

        self.assertIsNone(redirected)

    def test_deployment_subprocess_does_not_inherit_session(self):
        class FakeProcess:
            stdout = []

            def wait(self, timeout=None):
                return 0

        captured = {}

        def fake_popen(*args, **kwargs):
            captured.update(kwargs)
            return FakeProcess()

        with mock.patch.dict(
            MODULE.os.environ,
            {"SEARCH_CONTINUITY_WEASEL_SESSION": "secret", "SAFE_VALUE": "kept"},
            clear=True,
        ), mock.patch.object(MODULE.subprocess, "Popen", side_effect=fake_popen):
            process = MODULE.DeploymentProcess(
                ["/bin/true"], "weasel-api", {"SEARCH_CONTINUITY_WEASEL_SESSION"}
            )
            process.start()
            process.wait(1)

        self.assertNotIn("SEARCH_CONTINUITY_WEASEL_SESSION", captured["env"])
        self.assertEqual("kept", captured["env"]["SAFE_VALUE"])

    def test_csrf_bootstrap_adds_cookie_and_decoded_header_to_unsafe_requests(self):
        client = MODULE.ApiClient("https://catchnexttrading.com", "session-value", 1)
        with mock.patch.object(
            client,
            "request",
            return_value=(200, b'{"status":"ok"}', {
                "Set-Cookie": "XSRF-TOKEN=token%3Dvalue; Path=/; SameSite=Lax",
            }),
        ):
            client.bootstrap_csrf()

        headers = client.request_headers("POST")

        self.assertEqual("token=value", headers["X-XSRF-TOKEN"])
        self.assertEqual(
            "WEASEL_SESSION=session-value; XSRF-TOKEN=token%3Dvalue",
            headers["Cookie"],
        )

    def test_unsafe_request_is_rejected_before_csrf_bootstrap(self):
        client = MODULE.ApiClient("https://catchnexttrading.com", "session-value", 1)

        with self.assertRaises(MODULE.ProbeError):
            client.request_headers("POST")


class EvidenceTest(unittest.TestCase):
    def record(self, created_at, completed_at):
        return MODULE.SearchRecord(
            sequence=1,
            phase="overlap",
            thread_id=1,
            user_message_id=2,
            request_id=3,
            response_received_at=100.0,
            created_at=created_at,
            completed_at=completed_at,
        )

    def test_spanning_uses_server_timestamps_conservatively(self):
        self.assertTrue(MODULE.spans_cutover(self.record(99, 101), 100))
        self.assertFalse(MODULE.spans_cutover(self.record(100, 101), 100))
        self.assertFalse(MODULE.spans_cutover(self.record(99, 100), 100))
        self.assertFalse(MODULE.spans_cutover(self.record(99, None), 100))

    def test_reconnect_evidence_is_per_observer_and_ordered(self):
        observer = mock.Mock()
        observer.events = [
            MODULE.SseEvent("snapshot", {}, "1", 10.0, 1),
            MODULE.SseEvent("server-restarting", {}, "2", 20.0, 1),
            MODULE.SseEvent("snapshot", {}, "3", 21.0, 2),
        ]

        evidence = MODULE.reconnect_evidence(observer, 15.0)

        self.assertIsNotNone(evidence)
        self.assertIsNone(MODULE.reconnect_evidence(observer, 20.5))

    def test_deployment_marker_uses_emitted_epoch(self):
        class FakeProcess:
            stdout = ["Traffic switched: weasel-api green at 1234567890.\n"]

            def wait(self, timeout=None):
                return 0

        with mock.patch.object(MODULE.subprocess, "Popen", return_value=FakeProcess()):
            process = MODULE.DeploymentProcess(["/bin/true"], "weasel-api")
            process.start()
            process.wait(1)

        self.assertEqual(1234567890, process.cutover_at)
        self.assertIsNotNone(process.cutover_received_at)

    def test_deploy_script_emits_marker_after_routing_and_before_observation(self):
        source = DEPLOY_SCRIPT.read_text(encoding="utf-8")
        function = source[source.index("deploy_blue_green() {"):source.index("rollback_blue_green() {")]
        marker = function.index('echo "Traffic switched: ${service} ${target_color} at $(date +%s)."')
        route = function.rfind("route_to_color", 0, marker)
        observation = function.index('if ! observe_deployment "${target_color}"')

        self.assertGreaterEqual(route, 0)
        self.assertLess(route, marker)
        self.assertLess(marker, observation)


if __name__ == "__main__":
    unittest.main()
