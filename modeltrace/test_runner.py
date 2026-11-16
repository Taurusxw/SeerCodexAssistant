"""Local protocol and instance-isolation tests; no live model requests."""
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import runner


class FakeClient:
    instances = []

    def __init__(self, runtime, config, cancelled):
        self.model = config.get("model", "gpt-6-astra")
        self.reasoning = config.get("model_reasoning_effort")
        self.cancelled = cancelled
        self.closed = False
        self.calls = 0
        self.instances.append(self)

    def initialize(self):
        pass

    def sample(self, challenge):
        if self.cancelled.is_set():
            raise runner.Cancelled("检测已取消。")
        self.calls += 1
        # Synthetic fixture content validates plumbing, never model identity.
        values = [(index * 37) % 355 + 1 for index in range(challenge["expected_count"])]
        return json.dumps(values), {"model": self.model, "modelProvider": "openai", "reasoningEffort": self.reasoning}

    def close(self):
        self.closed = True


class RunnerTests(unittest.TestCase):
    def test_worker_initializes_and_exits_with_open_cancel_pipe(self):
        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime", prefix="modeltrace-pipe-") as temp:
            process = subprocess.Popen([sys.executable, "-X", "utf8", "-B", str(Path(runner.__file__)),
                                        "run", "--profile", temp], stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                process.wait(timeout=10)
                events = [json.loads(line) for line in process.stdout.read().splitlines()]
                self.assertEqual(events[-1]["type"], "error")
                self.assertIn("未找到该实例", events[-1]["message"])
                self.assertNotIn(b"Fatal Python error", process.stderr.read())
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)
                process.stdin.close()
                process.stdout.close()
                process.stderr.close()

    def test_parser_rejects_contamination(self):
        good = json.dumps(list(range(1, 301)))
        self.assertEqual(len(runner.validate_sample(good, 300)), 300)
        self.assertEqual(len(runner.validate_sample("```json\n" + good + "\n```", 300)), 300)
        for bad in ("Here is the result: " + good, "[1,2,", "[]", good.replace("300]", "356]"), good.replace("300]", "3.5]")):
            with self.subTest(bad=bad[:20]), self.assertRaises(runner.ProbeError):
                runner.validate_sample(bad, 300)

    def test_fixed_probe_config_preserves_profile_settings_and_isolated_results(self):
        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime", prefix="modeltrace-test-") as temp:
            for name, model in (("codex", "gpt-6-astra"), ("codex1", "unlisted-model")):
                profile = Path(temp) / name
                profile.mkdir()
                (profile / "config.toml").write_text(f'model = "{model}"\n', encoding="utf-8")
                config_before = (profile / "config.toml").read_bytes()
                result = runner.run(profile, threading.Event(), runtime={"fixture": True}, client_factory=FakeClient, progress=lambda *a, **k: None)
                self.assertEqual(result["expected_model"], "gpt-6-astra")
                self.assertEqual(result["reasoning"], "medium")
                self.assertTrue(result["expected_in_bank"])
                self.assertEqual((profile / "config.toml").read_bytes(), config_before)
                self.assertEqual(result["used_outputs"], 1)
                self.assertEqual(len(result["samples"]), 1)
                self.assertEqual(result["calibration"]["queries"], "1")
                self.assertEqual(json.loads(runner.report_path(profile).read_text(encoding="utf-8"))["profile"], str(profile))
                self.assertTrue(FakeClient.instances[-1].closed)
                before = runner.report_path(profile).read_bytes()
                cancelled = threading.Event()
                cancelled.set()
                with self.assertRaises(runner.Cancelled):
                    runner.run(profile, cancelled, runtime={"fixture": True}, client_factory=FakeClient, progress=lambda *a, **k: None)
                self.assertEqual(runner.report_path(profile).read_bytes(), before)
                self.assertTrue(FakeClient.instances[-1].closed)

    def test_running_instance_selection(self):
        class Process:
            info = {"name": "codex.exe", "cmdline": ["codex.exe", "app-server"]}
            pid = 123
            def __init__(self, profile, probe=False, mode="enhanced", overrides=None):
                self.profile, self.probe, self.mode = profile, probe, mode
                self.overrides = overrides or {}
            def exe(self):
                return "C:/fixture/codex.exe"
            def cmdline(self):
                return self.info["cmdline"]
            def create_time(self):
                return 1.0
            def environ(self):
                return {"CODEX_HOME": self.profile, "CODEX_SQLITE_HOME": self.profile,
                        "CODEX_ASSISTANT_ROOT": str(runner.ROOT), "CODEX_ASSISTANT_REAL_CLI": self.exe(),
                        "ALL_PROXY": "" if self.mode == "portable" else "socks5h://127.0.0.1:1234",
                        "CODEX_ASSISTANT_LAUNCH_MODE": self.mode,
                        "CODEX_ASSISTANT_RETRY_URL": "http://127.0.0.1:1235/backend-api/codex" if self.mode == "enhanced" else "",
                        "SEER_MODELTRACE_PROBE": "1" if self.probe else ""} | self.overrides
        first, second = Process("C:/fixture/codex"), Process("C:/fixture/codex1")
        value = runner.find_runtime(Path(second.profile), [first, second, Process(second.profile, probe=True)])
        self.assertEqual(value["env"]["CODEX_HOME"], second.profile)
        basic = Process(second.profile, mode="basic")
        value = runner.find_runtime(Path(second.profile), [first, basic, Process(second.profile, probe=True)])
        self.assertEqual(value["env"]["CODEX_ASSISTANT_LAUNCH_MODE"], "basic")
        self.assertEqual(value["env"]["CODEX_ASSISTANT_RETRY_URL"], "")
        for proxy in ("", "http://127.0.0.1:1234"):
            with self.subTest(portable_proxy=proxy):
                portable = Process(second.profile, mode="portable", overrides={"ALL_PROXY": proxy})
                value = runner.find_runtime(Path(second.profile), [first, portable])
                self.assertEqual(value["env"]["ALL_PROXY"], proxy)
                self.assertEqual(value["env"]["CODEX_ASSISTANT_LAUNCH_MODE"], "portable")
        for key in ("CODEX_HOME", "CODEX_SQLITE_HOME", "CODEX_ASSISTANT_ROOT", "CODEX_ASSISTANT_REAL_CLI"):
            with self.subTest(portable_wrong_identity=key), self.assertRaises(runner.ProbeError):
                runner.find_runtime(Path(second.profile), [Process(second.profile, mode="portable", overrides={key: "C:/other"})])
        for mode in ("basic", "enhanced"):
            with self.subTest(missing_proxy=mode), self.assertRaises(runner.ProbeError):
                runner.find_runtime(Path(second.profile), [Process(second.profile, mode=mode, overrides={"ALL_PROXY": ""})])
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [Process(second.profile, overrides={"CODEX_ASSISTANT_RETRY_URL": ""})])
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [basic, second])
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [Process(second.profile, mode="unknown")])
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [first])
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [second, second])

    def test_duplicate_run_is_rejected(self):
        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime", prefix="modeltrace-lock-") as temp:
            with runner.instance_lock(Path(temp)):
                with self.assertRaises(runner.ProbeError):
                    with runner.instance_lock(Path(temp)):
                        self.fail("A second detector acquired the instance lock")

    def test_unreadable_history_keeps_the_detector_available(self):
        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime", prefix="modeltrace-report-") as temp:
            profile = Path(temp)
            (profile / "config.toml").write_text('model="fixture"\n', encoding="utf-8")
            path = runner.report_path(profile)
            path.parent.mkdir(parents=True)
            for text in ("[]", "null", "{incomplete"):
                with self.subTest(report=text), patch.object(runner, "find_runtime", return_value={}):
                    path.write_text(text, encoding="utf-8")
                    state = runner.context(profile)
                    self.assertTrue(state["ready"])
                    self.assertIsNone(state["last_result"])
                    self.assertIn("报告无法读取", state["message"])
                    self.assertEqual(path.read_text(encoding="utf-8"), text)
            with patch.object(runner, "find_runtime", side_effect=runner.ProbeError("实例未运行")):
                self.assertEqual(runner.context(profile)["message"], "实例未运行")


@unittest.skipUnless(os.environ.get("MODELTRACE_TEST_CLI"), "Native backend path not supplied")
class NativeProtocolTests(unittest.TestCase):
    def test_one_ephemeral_request_against_local_fixture(self):
        requests = []
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                requests.append(payload)
                text = json.dumps([(index * 37) % 355 + 1 for index in range(310)])
                events = [
                    {"type": "response.created", "response": {"id": "resp_fixture"}},
                    {"type": "response.output_item.done", "item": {"type": "message", "role": "assistant", "id": "msg_fixture", "content": [{"type": "output_text", "text": text}]}},
                    {"type": "response.completed", "response": {"id": "resp_fixture", "usage": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}},
                ]
                data = "".join("data: " + json.dumps(event) + "\n\n" for event in events).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            def log_message(self, *args):
                pass
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime", prefix="modeltrace-native-") as temp:
                profile = Path(temp)
                url = f"http://127.0.0.1:{server.server_port}/v1"
                (profile / "config.toml").write_text(f'model = "gpt-6-luna"\nmodel_reasoning_effort = "max"\nopenai_base_url = "{url}"\n[mcp_servers.node_repl]\ncommand = "must-not-start-during-numeric-probe"\n', encoding="utf-8")
                config_before = (profile / "config.toml").read_bytes()
                env = {key: value for key, value in os.environ.items() if not key.upper().startswith(("CODEX_", "OPENAI_")) and key.upper() not in {"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"}}
                env.update(CODEX_HOME=str(profile), CODEX_SQLITE_HOME=str(profile), OPENAI_API_KEY="fixture-only", CODEX_API_KEY="fixture-only", NO_PROXY="127.0.0.1,localhost")
                runtime = {"cli": os.environ["MODELTRACE_TEST_CLI"], "env": env}
                result = runner.run(profile, threading.Event(), runtime=runtime, progress=lambda *a, **k: None)
                self.assertEqual(result["used_outputs"], 1)
                self.assertEqual(len(requests), 1)
                self.assertEqual(result["calibration"]["queries"], "1")
                self.assertEqual(result["expected_model"], "gpt-6-astra")
                self.assertEqual(result["reasoning"], "medium")
                self.assertEqual((profile / "config.toml").read_bytes(), config_before)
                self.assertFalse(list(profile.glob("sessions/**/*.jsonl")), "Temporary probes persisted chat history")
                for payload in requests:
                    self.assertEqual(payload["model"], "gpt-6-astra")
                    self.assertEqual(payload["reasoning"]["effort"], "medium")
                    self.assertFalse([item for item in payload.get("input", []) if item.get("role") == "assistant"], "A probe inherited another probe's output")
                    # Context paths and ephemeral ports can contain 355 too.
                    prompt = result["samples"][0]["prompt"]
                    challenge_messages = [item for item in payload.get("input", [])
                        if item.get("role") == "user" and any(
                            part.get("text") == prompt for part in item.get("content", []))]
                    self.assertEqual(len(challenge_messages), 1, "Each temporary thread must contain one numeric challenge")
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
