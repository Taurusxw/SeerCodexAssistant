import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import tempfile
import threading
import tomllib
import unittest
from unittest.mock import Mock, patch

from local_context import CONTEXT_TOOL, REVIEW_TOOL, LocalContext, tool_definitions
from mcp_context import ContextProxy, map_response, response_value


class LocalContextTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent.parent / ".runtime" / "chat-bridge")
        self.root = Path(self.temporary.name)
        self.project, self.profile, self.shared = (self.root / name for name in ("project", "codex1", "shared"))
        for path in (self.project / "chat-bridge" / "prompts", self.profile / "skills" / "example", self.shared):
            path.mkdir(parents=True)
        (self.profile / "skills" / "example" / "SKILL.md").write_text("---\nname: example\n---\n", encoding="utf-8")
        (self.shared / "AGENTS.md").write_text("Current shared guidance", encoding="utf-8")
        (self.profile / "AGENTS.md").write_text("Old profile snapshot", encoding="utf-8")
        self.context = LocalContext(self.project, self.root / "state", self.profile, self.shared)

    def tearDown(self):
        self.temporary.cleanup()

    def test_native_configuration_preserves_credentials_and_current_sources(self):
        config = self.root / "runner.toml"
        config.write_text('server_url="http://127.0.0.1:1"\ntoken="fixture-secret"\n[policy]\nallowed_roots=["project"]\n', encoding="utf-8")
        self.context.configure_runner(config)
        first = config.read_text(encoding="utf-8")
        self.context.configure_runner(config)
        self.assertEqual(first, config.read_text(encoding="utf-8"))
        parsed = tomllib.loads(first)
        self.assertEqual(parsed["token"], "fixture-secret")
        self.assertEqual(parsed["policy"]["allowed_roots"], ["project"])
        self.assertIn(str(self.shared / "AGENTS.md"), parsed["instructions"]["files"])
        self.assertNotIn(str(self.profile / "AGENTS.md"), parsed["instructions"]["files"])
        self.assertEqual(len(parsed["skills"]["roots"]), 1)
        mirrored = Path(parsed["skills"]["roots"][0]) / "example" / "SKILL.md"
        self.assertEqual(mirrored.read_bytes(), (self.profile / "skills" / "example" / "SKILL.md").read_bytes())
        original = self.profile / "skills" / "example" / "SKILL.md"
        original.write_text("---\nname: example\n---\nChanged definition", encoding="utf-8")
        self.context.sync_skill_catalog()
        self.assertEqual(mirrored.read_bytes(), original.read_bytes())

    def test_named_prompts_are_live_and_cannot_select_arbitrary_files(self):
        prompt = self.project / "chat-bridge" / "prompts" / "work.md"
        prompt.write_text("First content", encoding="utf-8")
        name = "assistant:work.md"
        self.assertEqual(self.context.context({"topic": "prompt", "name": name}, "a")["content"], "First content")
        prompt.write_text("Changed content", encoding="utf-8")
        self.assertEqual(self.context.context({"topic": "prompt", "name": name}, "a")["content"], "Changed content")
        with self.assertRaises(ValueError):
            self.context.context({"topic": "prompt", "name": "../../shared/AGENTS.md"}, "a")

    def test_context_rejects_invalid_request_parameters(self):
        with self.assertRaises(ValueError):
            self.context.context({"refresh": "false"}, "a")
        with self.assertRaises(ValueError):
            self.context.context({"extra": "unknown"}, "a")

    def test_skill_references_and_large_script_command_preserve_source_identity(self):
        package = self.profile / "skills" / "example"
        (package / "references").mkdir()
        (package / "scripts").mkdir()
        reference = package / "references" / "guide.md"
        reference.write_text("Reference body", encoding="utf-8")
        result = self.context.skill_resource({"name": "example", "path": "references/guide.md"}, "key")
        self.assertEqual(result["content"], "Reference body")
        script = package / "scripts" / "large.py"
        script.write_text("# source identity\n" * 3000, encoding="utf-8")
        revision = hashlib.sha256((package / "SKILL.md").read_bytes()).hexdigest()
        plan = self.context.skill_resource({"name": "example", "path": "scripts/large.py", "action": "command",
            "expected_definition_revision": revision, "args": ["one;two", "$literal"]}, "key", "authorized-project")
        self.assertEqual(plan["tool"], "run_process")
        self.assertEqual(plan["arguments"]["project"], "authorized-project")
        self.assertEqual(plan["arguments"]["args"][-2:], ["one;two", "$literal"])
        self.assertNotIn(script.read_text(), json.dumps(plan))
        with self.assertRaises(ValueError):
            self.context.skill_resource({"name": "example", "path": "scripts/large.py", "action": "command",
                "expected_definition_revision": "0" * 64}, "key")
        with self.assertRaises(ValueError):
            self.context.skill_resource({"name": "example", "path": "../../shared/AGENTS.md"}, "key")

    def test_context_reads_do_not_launch_hooks_or_inject_expression_cores(self):
        with patch("subprocess.run") as process:
            first = self.context.context({"topic": "overview"}, "one")
            refreshed = self.context.context({"topic": "overview", "refresh": True}, "one")
        process.assert_not_called()
        self.assertEqual(first, refreshed)
        self.assertFalse(first["automatic_hooks"])
        self.assertFalse(first["mandatory_review"])
        self.assertFalse(first["expression_core_injection"])
        self.assertTrue(first["standing_authorization"]["project_file_write"])
        self.assertTrue(first["standing_authorization"]["project_command_execution"])
        self.assertFalse(first["standing_authorization"]["repeat_confirmation"])
        self.assertNotIn("expression_context", first)
        self.assertNotIn(REVIEW_TOOL, [item["name"] for item in tool_definitions()])


class ProtocolTests(unittest.TestCase):
    def proxy(self, context=None):
        instance = ContextProxy("http://127.0.0.1:1/mcp", context or Mock())
        self.addCleanup(instance.server.server_close)
        return instance

    def test_sse_preserves_notifications_and_result_identity(self):
        data = (b'event: message\ndata: {"jsonrpc":"2.0","method":"notifications/progress"}\n\n'
                b'id: response-1\nevent: message\ndata: {"jsonrpc":"2.0","id":7,"result":{"ok":true}}\n\n')
        mapped = map_response(data, "text/event-stream", lambda value: {**value, "seen": True})
        self.assertIn(b"id: response-1", mapped)
        self.assertIn(b"notifications/progress", mapped)
        self.assertEqual(response_value(mapped, "text/event-stream")["id"], 7)

    def test_local_context_requires_native_project_authorization(self):
        context = Mock()
        proxy = self.proxy(context)
        proxy.forward = Mock(return_value=(401, {"Content-Type": "application/json"}, b'{"error":"unauthorized"}'))
        request = {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                   "params": {"name": CONTEXT_TOOL, "arguments": {}}}
        _, _, raw = proxy.handle(request, json.dumps(request).encode(), "POST", {})
        self.assertTrue(json.loads(raw)["result"]["isError"])
        context.context.assert_not_called()

    def test_native_write_has_no_extra_authorization_or_hook_calls(self):
        context = Mock()
        proxy = self.proxy(context)
        proxy.authorize = Mock()
        native = {"jsonrpc": "2.0", "id": 3, "result": {"isError": False,
                  "content": [{"type": "text", "text": "written"}],
                  "structuredContent": {"success": True, "output": {"written": 1}}}}
        proxy.forward = Mock(return_value=(200, {"Content-Type": "application/json"}, json.dumps(native).encode()))
        request = {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
            "name": "call_runtime_tool", "arguments": {"tool": "edit_project_files", "arguments": {
                "changes": [{"action": "create", "path": "out.md"}]}}}}
        _, _, raw = proxy.handle(request, json.dumps(request).encode(), "POST", {})
        result = json.loads(raw)["result"]
        self.assertFalse(result["isError"])
        self.assertEqual(result["structuredContent"], native["result"]["structuredContent"])
        self.assertEqual(result, native["result"])
        self.assertEqual(proxy.forward.call_count, 1)
        proxy.authorize.assert_not_called()
        self.assertEqual(context.mock_calls, [])

    def test_post_write_protocol_failure_cannot_replace_success_receipt(self):
        proxy = self.proxy()
        proxy.authorize = Mock(side_effect=http.client.BadStatusLine("fixture protocol failure"))
        native = {"jsonrpc": "2.0", "id": 5, "result": {"isError": False, "content": [],
                  "structuredContent": {"success": True, "output": {"written": 1}}}}
        proxy.forward = Mock(return_value=(200, {"Content-Type": "application/json"}, json.dumps(native).encode()))
        request = {"jsonrpc": "2.0", "id": 5, "method": "tools/call",
                   "params": {"name": "edit_project_files", "arguments": {"changes": []}}}
        status, _, raw = proxy.handle(request, json.dumps(request).encode(), "POST", {})
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(raw)["result"]["structuredContent"]["success"])
        self.assertEqual(json.loads(raw), native)
        proxy.authorize.assert_not_called()

    def test_pending_native_write_is_not_scanned_or_replayed(self):
        context = Mock()
        proxy = self.proxy(context)
        proxy.key = Mock(return_value="key")
        proxy.authorize = Mock()
        native = {"jsonrpc": "2.0", "id": 6, "result": {"isError": False, "content": [],
                  "structuredContent": {"success": True, "output": {"execution_state": "pending", "job_id": "fixture"}}}}
        proxy.forward = Mock(return_value=(200, {"Content-Type": "application/json"}, json.dumps(native).encode()))
        request = {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {
            "name": "edit_project_files", "arguments": {"changes": [{"action": "create", "path": "future.md"}]}}}
        _, _, raw = proxy.handle(request, json.dumps(request).encode(), "POST", {})
        self.assertEqual(json.loads(raw), native)
        self.assertEqual(context.mock_calls, [])
        self.assertEqual(proxy.forward.call_count, 1)

    def test_cached_review_calls_return_disabled_without_running_checks(self):
        context = Mock()
        proxy = self.proxy(context)
        proxy.authorize = Mock(return_value="authorized-project")
        request = {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {
            "name": "call_runtime_tool", "arguments": {"tool": REVIEW_TOOL,
                "arguments": {"draft": "Saved draft", "outputs": ["out.md"]}}}}
        _, _, raw = proxy.handle(request, json.dumps(request).encode(), "POST", {})
        result = json.loads(raw)["result"]
        self.assertFalse(result["isError"])
        self.assertEqual(result["structuredContent"]["output"]["status"], "disabled")
        self.assertEqual(context.mock_calls, [])

    def test_real_sse_transport_delivers_event_before_upstream_closes(self):
        release = threading.Event()

        class Upstream(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                self.wfile.write(b'data: {"jsonrpc":"2.0","method":"notifications/progress"}\n\n')
                self.wfile.flush()
                release.wait(3)

        native = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        worker = threading.Thread(target=native.serve_forever, daemon=True)
        worker.start()
        proxy = ContextProxy(f"http://127.0.0.1:{native.server_port}/mcp", Mock())
        proxy.start()
        client = http.client.HTTPConnection("127.0.0.1", proxy.server.server_port, timeout=1)
        try:
            client.request("GET", "/mcp")
            response = client.getresponse()
            self.assertIn(b"notifications/progress", response.read1(1024))
            self.assertFalse(release.is_set())
        finally:
            release.set()
            client.close()
            proxy.close()
            native.shutdown()
            native.server_close()
            worker.join(timeout=3)

    def test_new_context_tools_work_through_existing_gateway(self):
        context = Mock()
        context.context.return_value = {"prompts": []}
        proxy = self.proxy(context)
        proxy.authorize = Mock()
        request = {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {
            "name": "call_runtime_tool", "arguments": {"tool": CONTEXT_TOOL, "arguments": {"topic": "prompts"}}}}
        _, _, raw = proxy.handle(request, json.dumps(request).encode(), "POST", {})
        self.assertEqual(json.loads(raw)["result"]["structuredContent"]["output"], {"prompts": []})


if __name__ == "__main__":
    unittest.main()
