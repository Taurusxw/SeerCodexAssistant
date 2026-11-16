import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

from tunnel import TunnelRecovery, tunnel_event


class Child:
    def __init__(self, pid):
        self.pid = pid
        self.stdin = io.StringIO()
        self.stdout = io.StringIO()
        self.returncode = None
        self.refuse_shutdown = False

    def poll(self):
        return self.returncode

    def wait(self, timeout):
        if self.refuse_shutdown:
            raise subprocess.TimeoutExpired("fixture", timeout)
        if self.returncode is None:
            self.returncode = 0
        return self.returncode


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        owner = Path(__file__).resolve().parent.parent / ".runtime" / "chat-bridge"
        self.temporary = tempfile.TemporaryDirectory(dir=owner)
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.profile = self.root / "profile.json"
        self.settings = {"environment_id": "365vpn-us", "https_proxy": "http://127.0.0.1:10441"}
        self.save_profile()
        self.credentials = self.root / "tunnel.json"
        self.credentials.write_text('{"protected_key":"encrypted-fixture"}')
        self.receipt = self.root / "native-receipt.json"
        self.receipt.write_text('{"native_shutdown_fence":"preserve"}')
        self.clock = 100.0
        timer = patch("tunnel.time.monotonic", side_effect=lambda: self.clock)
        timer.start()
        self.addCleanup(timer.stop)
        self.children = []
        self.proxies_used = []

        def spawn(proxy):
            child = Child(10000 + len(self.children))
            self.children.append(child)
            self.proxies_used.append(proxy)
            return child

        self.connection = TunnelRecovery(self.root, spawn, request=self.root / "reconnect",
                                         profile=self.profile)
        self.connection._network = Mock(side_effect=self.network)
        self.addCleanup(self.connection.close)
        self.sessions = 0

    def save_profile(self):
        self.profile.write_text(json.dumps(self.settings), encoding="utf-8")

    def network(self, action, *args):
        if action == "start":
            self.sessions += 1
            return {"SessionId": str(self.sessions), "SupervisorPid": os.getpid(),
                    "Port": 45000 + self.sessions}
        return {"Status": "stopped"}

    def event(self, **event):
        self.connection.events.put((self.connection.child.pid, event))

    def ready(self):
        self.event(event="ready", provider="openai")
        self.connection.tick()
        self.assertTrue(self.connection.value["tunnel_ready"])

    def test_network_failure_retries_and_ignores_the_old_generation(self):
        before = self.credentials.read_bytes(), self.receipt.read_bytes()
        self.connection.tick()
        first = self.connection.child
        self.event(event="failure", reason_code="tunnel_control_plane_unreachable")
        first.returncode = 1
        self.connection.tick()
        self.assertEqual(self.connection.value["phase"], "tunnel_reconnecting")
        self.connection.tick()
        self.assertEqual(len(self.children), 1)
        self.clock += 2
        self.connection.tick()
        self.assertEqual(len(self.children), 2)
        self.assertEqual(self.sessions, 1)
        self.assertEqual(self.proxies_used, ["http://127.0.0.1:45001"] * 2)
        self.connection.events.put((first.pid, {"event": "ready", "provider": "openai"}))
        self.connection.tick()
        self.assertFalse(self.connection.value["tunnel_ready"])
        self.ready()
        self.assertEqual(self.connection.value["error"], "")
        self.assertEqual(before, (self.credentials.read_bytes(), self.receipt.read_bytes()))

    def test_instance_port_changes_do_not_replace_the_independent_route(self):
        self.connection.tick()
        self.ready()
        first = self.connection.child
        self.settings["https_proxy"] = "socks5h://127.0.0.1:55555"
        self.save_profile()
        self.connection.tick()
        self.assertIs(self.connection.child, first)
        self.assertEqual(self.sessions, 1)
        self.assertTrue(self.connection.value["tunnel_proxy_owned"])

    def test_selected_environment_changes_replace_only_the_owned_connection(self):
        self.connection.tick()
        first = self.connection.child
        self.settings["environment_id"] = "365vpn-jp"
        self.save_profile()
        self.connection.tick()
        self.assertTrue(first.stdin.closed)
        self.assertEqual(len(self.children), 2)
        self.assertEqual(self.connection.value["tunnel_environment"], "365vpn-jp")
        self.assertEqual(self.proxies_used[-1], "http://127.0.0.1:45002")

    def test_dead_private_proxy_is_recreated_before_reconnecting(self):
        self.connection.tick()
        self.ready()
        with patch.object(self.connection, "_proxy_alive", return_value=False):
            self.connection.tick()
            self.clock += 2
            self.connection.tick()
        self.assertEqual(self.sessions, 2)
        self.assertEqual(len(self.children), 2)
        self.ready()

    def test_proxy_loss_recovers_when_the_child_exit_event_arrives_first(self):
        self.connection.tick()
        self.event(event="failure", reason_code="tunnel_child_exited")
        self.connection.child.returncode = 1
        self.connection.tick()
        self.assertTrue(self.connection.blocked)
        with patch.object(self.connection, "_proxy_alive", return_value=False):
            self.connection.tick()
        self.clock += 2
        self.connection.tick()
        self.assertEqual(self.sessions, 2)
        self.assertEqual(len(self.children), 2)

    def test_auth_failure_waits_for_an_explicit_retry(self):
        self.connection.tick()
        self.event(event="failure", reason_code="tunnel_auth_rejected")
        self.connection.child.returncode = 1
        self.connection.tick()
        self.clock += 500
        self.connection.tick()
        self.assertEqual(len(self.children), 1)
        self.assertEqual(self.connection.value["phase"], "tunnel_failed")
        self.connection.request.write_text("reconnect")
        self.connection.tick()
        self.assertEqual(len(self.children), 2)

    def test_unknown_shutdown_keeps_the_native_fence_and_owner(self):
        self.connection.tick()
        first = self.connection.child
        first.refuse_shutdown = True
        self.connection.request.write_text("reconnect")
        self.connection.tick()
        self.assertIs(self.connection.child, first)
        self.assertEqual(len(self.children), 1)
        self.assertTrue(self.connection.request.exists())
        self.assertEqual(self.receipt.read_text(), '{"native_shutdown_fence":"preserve"}')
        first.refuse_shutdown = False

    def test_retry_backoff_is_bounded_and_close_cannot_restart_it(self):
        self.connection.tick()
        delays = []
        for _ in range(9):
            self.connection.child.returncode = 1
            self.connection.tick()
            delays.append(self.connection.next_attempt - self.clock)
            self.clock = self.connection.next_attempt
            self.connection.tick()
        self.assertEqual(delays, [2, 4, 8, 16, 32, 60, 60, 60, 60])
        self.connection.close()
        count = len(self.children)
        self.clock += 500
        self.connection.tick()
        self.assertEqual(len(self.children), count)

    def test_health_recovery_clears_a_previous_network_error(self):
        value = {}
        tunnel_event(value, {"event": "failure", "reason_code": "tunnel_control_plane_unreachable"})
        tunnel_event(value, {"event": "health", "tunnel_ready": True, "local_mcp_ready": True})
        self.assertTrue(value["tunnel_ready"])
        self.assertEqual(value["error"], "")


if __name__ == "__main__":
    unittest.main()
