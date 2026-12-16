"""Exercise transport decisions without contacting external services."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from proxy import transport


class TransportTests(unittest.TestCase):
    def test_official_route_uses_only_selected_profile_credentials(self):
        parent = Path(__file__).resolve().parents[1] / ".runtime"
        parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=parent, prefix="transport-test-") as scratch:
            first = Path(scratch) / "first"
            second = Path(scratch) / "second"
            first.mkdir()
            second.mkdir()
            (first / "auth.json").write_text(json.dumps({"auth_mode": "chatgpt", "tokens": {
                "access_token": "fixture-token", "account_id": "fixture-id", "refresh_token": "unused",
            }}), encoding="utf-8")
            self.assertEqual(transport.official_route(first), (transport.CHATGPT, {
                "Authorization": "Bearer fixture-token", "ChatGPT-Account-Id": "fixture-id",
            }))
            for config in ('openai_base_url = "https://custom.invalid/v1"', 'model_provider = "custom"',
                           'profile = "named"\n[profiles.named]\nchatgpt_base_url = "https://custom.invalid/"'):
                (first / "config.toml").write_text(config, encoding="utf-8")
                self.assertEqual(transport.official_route(first), (transport.CHATGPT, {}))
            self.assertEqual(transport.official_route(second), (transport.CHATGPT, {}))
            (second / "auth.json").write_text(json.dumps({"auth_mode": "apikey", "OPENAI_API_KEY": "fixture-key"}), encoding="utf-8")
            self.assertEqual(transport.official_route(second), (transport.OPENAI, {"Authorization": "Bearer fixture-key"}))
            (second / "auth.json").write_text(json.dumps({"auth_mode": "apikey", "OPENAI_API_KEY": "bad\r\nheader"}), encoding="utf-8")
            self.assertEqual(transport.official_route(second), (transport.OPENAI, {}))

    def test_https_marks_reachability_without_equating_it_to_model_access(self):
        response = MagicMock()
        for status in (200, 204, 401, 405, 302, 403, 407, 429, 502, 503):
            with self.subTest(status=status):
                response.status = status
                check = transport.check_https(response)
                self.assertEqual(check["Ok"], status in (200, 204, 401, 405))
                self.assertIn(str(status), check["Detail"])
                if check["Ok"]:
                    self.assertIn("仅验证传输", check["Detail"])

    def test_websocket_accepts_verified_upgrade_and_handles_close_and_auth(self):
        response, connection = MagicMock(), MagicMock()
        key = "dGhlIHNhbXBsZSBub25jZQ=="
        headers = {"Connection": "keep-alive, Upgrade", "Upgrade": "WebSocket",
                   "Sec-WebSocket-Accept": "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="}
        response.getheader.side_effect = headers.get
        response.status = 101
        response.fp.peek.side_effect = TimeoutError
        self.assertTrue(transport.check_websocket(response, connection, key, True)["Ok"])
        self.assertEqual(transport.check_websocket(response, connection, key, False)["Status"], "unavailable")
        response.fp.peek.side_effect = None
        for frame in (b"", b"\x88\x00"):
            response.fp.peek.return_value = frame
            self.assertFalse(transport.check_websocket(response, connection, key, True)["Ok"])
        headers["Sec-WebSocket-Accept"] = "incorrect"
        self.assertFalse(transport.check_websocket(response, connection, key, True)["Ok"])
        response.status = 401
        for auth in (True, False):
            check = transport.check_websocket(response, connection, key, auth)
            self.assertEqual((check["Ok"], check["Status"]), (False, "unavailable"))
        for status in (302, 403, 502):
            response.status = status
            self.assertEqual(transport.check_websocket(response, connection, key, True)["Status"], "fail")

    def test_probe_uses_loopback_connect_and_does_not_follow_redirects(self):
        with patch.object(transport.http.client, "HTTPSConnection") as make_connection:
            conn = make_connection.return_value
            response = conn.getresponse.return_value.__enter__.return_value
            response.status = 302
            response.getheader.return_value = "https://custom.invalid/token-sink"
            context = object()
            check = transport.probe(45678, transport.CHATGPT, context, {"Authorization": "Bearer fixture-token"})
            self.assertEqual(check["Status"], "fail")
            self.assertNotIn("fixture-token", json.dumps(check))
            self.assertNotIn("custom.invalid", json.dumps(check))
            make_connection.assert_called_once_with("127.0.0.1", 45678, timeout=transport.TIMEOUT, context=context)
            conn.set_tunnel.assert_called_once_with("chatgpt.com", port=443)
            conn.request.assert_called_once()
            self.assertEqual(conn.request.call_args.args, ("GET", transport.CHATGPT[1]))
            self.assertEqual(conn.request.call_args.kwargs["headers"]["Authorization"], "Bearer fixture-token")
            conn.close.assert_called_once()

    def test_socket_failures_report_safe_transport_errors(self):
        with patch.object(transport.http.client, "HTTPSConnection") as make_connection:
            conn = make_connection.return_value
            for error, expected in ((TimeoutError("fixture-private"), "超时"),
                                    (transport.ssl.SSLCertVerificationError("fixture-private"), "证书未通过校验"),
                                    (transport.ssl.SSLEOFError("fixture-private"), "提前关闭"),
                                    (transport.ssl.SSLError("fixture-private"), "TLS 连接失败"),
                                    (OSError("fixture-private"), "无法")):
                with self.subTest(error=type(error)):
                    conn.request.side_effect = error
                    check = transport.probe(45678, transport.CHATGPT, object())
                    self.assertFalse(check["Ok"])
                    self.assertIn(expected, check["Detail"])
                    self.assertNotIn("fixture-private", check["Detail"])

    def test_both_transport_results_are_collected_independently(self):
        with patch.object(transport, "official_route", return_value=(transport.CHATGPT, {})), \
                patch.object(transport.ssl, "create_default_context", return_value=object()), \
                patch.object(transport, "probe", side_effect=lambda *args: transport.result(
                    "ok" if args[-1] is None else "fail", "fixture")) as probe:
            checks = transport.model_transport(Path("fixture"), 45678)
            self.assertTrue(checks["Http"]["Ok"])
            self.assertFalse(checks["WebSocket"]["Ok"])
            self.assertEqual(probe.call_count, 2)


if __name__ == "__main__":
    unittest.main()
