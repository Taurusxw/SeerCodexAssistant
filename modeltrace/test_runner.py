"""Local protocol and instance-isolation tests; no live model requests."""
import http.server
import json
import os
from pathlib import Path
from types import SimpleNamespace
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
        self.available = runtime.get("models", {runner.PROBE_MODEL: runner.PROBE_REASONING})
        self.cancelled = cancelled
        self.closed = False
        self.calls = 0
        self.instances.append(self)

    def initialize(self):
        pass

    def models(self):
        return self.available

    def sample(self, challenge, model, effort):
        self.model = model
        self.reasoning = effort
        if self.cancelled.is_set():
            raise runner.Cancelled("检测已取消。")
        self.calls += 1
        # Synthetic fixture content validates plumbing, never model identity.
        values = [(index * 37) % 355 + 1 for index in range(challenge["expected_count"])]
        return json.dumps(values), {"model": self.model, "modelProvider": "openai", "reasoningEffort": self.reasoning}

    def close(self):
        self.closed = True


class RunnerTests(unittest.TestCase):
    def test_comparison_checks_capabilities_preserves_history_and_keeps_signals_separate(self):
        model = "gpt-6.3-astra"
        class PairClient(FakeClient):
            comparison_models = [model]
            samples = []
            failures = {}

            def sample(self, challenge, model, effort):
                self.samples.append((self, challenge["prompt"], effort))
                item = self.failures.get(effort)
                if isinstance(item, Exception):
                    raise item
                text, changes = item or ("555", {})
                return text, {"model": model, "reasoningEffort": effort, **changes}

        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime") as temp:
            profile = Path(temp)
            cfg = 'model="gpt-6.3-astra"\nmodel_reasoning_effort="high"\n'
            (profile / "config.toml").write_text(cfg, encoding="utf-8")
            legacy = runner.report_path(profile)
            legacy.parent.mkdir(parents=True)
            legacy.write_text(json.dumps({"profile": temp, "expected_model": "previous"}))
            path = runner.report_path(profile, "comparison")
            runtime = {"models": {model: "medium"}}
            def check():
                return runner.compare(profile, threading.Event(), runtime=runtime, client_factory=PairClient,
                                      progress=lambda *a, **k: None)

            result = check()
            self.assertEqual((result["expected_answer"], result["verdict"]), (555, "pass"))
            self.assertEqual([item[2] for item in PairClient.samples], ["persistent", "max"])
            self.assertEqual(len({item[1] for item in PairClient.samples}), 1)
            self.assertIsNot(PairClient.samples[0][0], PairClient.samples[1][0])
            self.assertTrue(all(item[0].closed for item in PairClient.samples))
            with patch.object(runner, "find_runtime", return_value=runtime), patch.object(runner, "AppServer", PairClient):
                view = runner.context(profile)
                self.assertEqual(view["last_result"]["expected_model"], "previous")
                self.assertEqual(view["last_comparison"], result)
            for value, status, verdict in (
                (runner.DisabledRejected("disabled"), "disabled_rejected", "attention"),
                (runner.ProbeError("timeout"), "incomplete", "incomplete"),
                (("556", {}), "incorrect", "attention"),
                (("555 is the answer", {}), "non_numeric", "incomplete"),
                (("555", {"reroutedModel": "gpt-6.2-astra"}), "correct", "attention"),
                (("555", {"reasoningEffort": "medium"}), "correct", "incomplete"),
            ):
                PairClient.failures = {"persistent": value}
                pair = check()
                self.assertEqual((pair["checks"][0]["status"], pair["verdict"]), (status, verdict))
                self.assertEqual(pair["checks"][1]["status"], "correct")
            saved = path.read_bytes()
            PairClient.failures = {"persistent": runner.Cancelled("cancel")}
            with self.assertRaises(runner.Cancelled):
                check()
            count = len(PairClient.samples)
            PairClient.comparison_models = []
            with self.assertRaisesRegex(runner.ProbeError, "Persistent"):
                check()
            self.assertEqual(len(PairClient.samples), count)
            self.assertEqual(path.read_bytes(), saved)
            self.assertEqual((profile / "config.toml").read_text(), cfg)

    def test_early_reroute_and_explicit_parameter_errors(self):
        client = object.__new__(runner.AppServer)
        client.next_id = 0
        client.send = lambda request: None
        events = [
            {"id": 1, "result": {"thread": {"id": "t"}}},
            {"method": "model/rerouted", "params": {"threadId": "t", "turnId": "a", "toModel": "other"}},
            {"id": 2, "result": {"turn": {"id": "a"}}},
            {"method": "model/rerouted", "params": {"threadId": "t", "turnId": "b", "toModel": "foreign"}},
            {"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": "a", "status": "completed"}}},
        ]
        client.receive = lambda deadline: events.pop(0)
        _, meta = client.sample({"prompt": "test"}, "model", "max")
        self.assertEqual(meta["reroutedModel"], "other")
        failure = {"message": "Unsupported value: 'reasoning.effort' does not support 'disabled'."}
        self.assertFalse(runner.disabled_rejected({"message": "network disabled"}))
        self.assertFalse(runner.disabled_rejected({"message": "reasoning.effort 'low' not supported"}))
        self.assertFalse(runner.disabled_rejected({"message": "Unsupported value: reasoning.effort 'low'. Supported values: 'disabled'."}))
        events.append({"id": 3, "error": failure})
        with self.assertRaises(runner.DisabledRejected):
            client.sample({"prompt": "test"}, "model", "persistent")
        events.extend([{"id": 4, "result": {"thread": {"id": "t2"}}},
                       {"id": 5, "result": {"turn": {"id": "c"}}},
                       {"method": "turn/completed", "params": {"threadId": "t2", "turn": {
                           "id": "c", "status": "failed", "error": failure}}}])
        with self.assertRaises(runner.DisabledRejected):
            client.sample({"prompt": "test"}, "model", "persistent")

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
            def parent(self):
                return SimpleNamespace(name=lambda: "ChatGPT.exe", exe=lambda: "C:/desktop/ChatGPT.exe")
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
        tool = Process(second.profile, overrides={"CODEX_INTERNAL_ORIGINATOR_OVERRIDE": "Codex Desktop"})
        tool.parent = lambda: SimpleNamespace(name=lambda: "worker.exe", exe=lambda: "C:/fixture/worker.exe")
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [tool])
        tool.parent = lambda: None
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [tool])
        desktop = Process(second.profile, overrides={"CODEX_INTERNAL_ORIGINATOR_OVERRIDE": "Codex Desktop"})
        root = SimpleNamespace(name=lambda: "ChatGPT.exe", exe=lambda: "C:/desktop/ChatGPT.exe")
        desktop.parent = lambda: SimpleNamespace(name=lambda: "codex-overload-backend.exe", parent=lambda: root)
        self.assertEqual(runner.find_runtime(Path(second.profile), [tool, desktop])["env"]["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"], "Codex Desktop")
        with self.assertRaises(runner.ProbeError):
            runner.find_runtime(Path(second.profile), [desktop, desktop, second])

    def test_malformed_efforts_preserve_other_models_and_desktop_fallback(self):
        with tempfile.TemporaryDirectory() as temp:
            profile = Path(temp)
            primary = profile / "models_cache.json"
            secondary = profile / "models_cache.codex_work_desktop.json"
            secondary.write_text(json.dumps({"models": [{"slug": "desktop-model"}]}))
            for value in (7, "low", {}, [42]):
                with self.subTest(value=value):
                    invalid = {"slug": "invalid-model", "supported_reasoning_levels": value}
                    primary.write_text(json.dumps({"models": [invalid, {"slug": "valid-model"}]}))
                    self.assertEqual(runner.model_catalog(profile), {"valid-model": "medium"})
                    primary.write_text(json.dumps({"models": [invalid]}))
                    self.assertEqual(runner.model_catalog(profile), {"desktop-model": "medium"})

    def test_catalog_choice_and_missing_model_bank_do_not_change_profile(self):
        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime") as temp:
            profile = Path(temp)
            (profile / "config.toml").write_text('model="gpt-6.2-sol"\n', encoding="utf-8")
            (profile / "models_cache.json").write_text(json.dumps({"models":[
                {"slug": "gpt-6.2-sol"}, {"slug": "gpt-6.2-astra"}, {"slug": "gpt-6-astra"},
                {"slug": "unlisted-model"}, {"slug": "hidden", "visibility": "hide"}, {"slug": 'bad" slug'}]}))
            runtime = {"models": runner.model_catalog(profile)}
            with patch.object(runner, "find_runtime", return_value=runtime), patch.object(runner, "AppServer", FakeClient):
                view = runner.context(profile)
            self.assertEqual(view["model"], "gpt-6.2-sol")
            self.assertEqual(view["models"], ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-astra", "unlisted-model"])
            self.assertEqual((view["bank_count"], view["bank_date"]), (22, "2026-11-25"))
            kwargs = dict(runtime=runtime, client_factory=FakeClient, progress=lambda *a, **k: None)
            result = runner.run(profile, threading.Event(), model="gpt-6.2-astra", **kwargs)
            self.assertEqual(FakeClient.instances[-1].model, "gpt-6.2-astra")
            self.assertEqual(result["requested_model"], "gpt-6.2-astra")
            self.assertIsNone(result["reported_model"])
            self.assertEqual(result["fingerprint_status"], "inconclusive")
            self.assertTrue(result["expected_in_bank"])
            self.assertEqual(result["decision"], "reject")
            self.assertEqual(result["source_commit"], "09a0ae5009d943aa6cb5dd3c914b83b7e70826ac")
            self.assertIsNone(result["prediction"])
            self.assertIsNone(result["probability"])
            candidates = {entry["model"] for entry in result["results"]}
            self.assertEqual(len(candidates), 22)
            self.assertTrue({"gpt-6.1-sol", "gpt-6.1-terra", "gpt-6.2-astra", "gpt-6.2-sol"} <= candidates)
            self.assertAlmostEqual(sum(row["probability"] for row in result["results"]) + result["unknown_probability"], 1.0)

            result = runner.run(profile, threading.Event(), model="unlisted-model", **kwargs)
            self.assertEqual(result["fingerprint_status"], "out_of_bank")
            self.assertIsNone(result["prediction"])
            self.assertIsNone(result["probability"])

            accepted = {"decision": "accept", "accepted_model": "gpt-6.2-astra",
                        "accepted_model_name": "GPT-6.2-Astra", "probability": 0.9}
            with patch.object(runner.engine(), "analyze_global_outputs", return_value=accepted):
                result = runner.run(profile, threading.Event(), model="gpt-6.2-astra", **kwargs)
                self.assertEqual((result["fingerprint_status"], result["prediction"], result["probability"]),
                                 ("ranked", "gpt-6.2-astra", 0.9))
                with patch.object(runner, "reported_model", return_value="served-unlisted"):
                    result = runner.run(profile, threading.Event(), model="gpt-6.2-astra", **kwargs)
                self.assertEqual(result["fingerprint_status"], "out_of_bank")
                self.assertIsNone(result["prediction"])

            with self.assertRaises(runner.ProbeError):
                runner.run(profile, threading.Event(), model="hidden", **kwargs)
            self.assertEqual((profile / "config.toml").read_text(), 'model="gpt-6.2-sol"\n')

    def test_running_backend_selects_its_own_catalog_and_reasoning_level(self):
        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime") as temp:
            profile = Path(temp)
            (profile / "config.toml").write_text('model="gpt-6.2-astra"\n')
            (profile / "models_cache.json").write_text(json.dumps({"models": [{"slug": "stale-cli-model"}]}))
            pages = [
                {"data": [{"model": "hidden", "hidden": True}], "nextCursor": "next"},
                {"data": [{"model": "gpt-6.3-astra", "defaultReasoningEffort": "low",
                           "supportedReasoningEfforts": [{"reasoningEffort": "low"}]}]},
            ]
            client = object.__new__(runner.AppServer)
            with patch.object(client, "call", side_effect=pages) as call:
                available = client.models()
            call.assert_called_with("model/list", {"limit": 100, "cursor": "next"})
            self.assertEqual(available, {"gpt-6.3-astra": "low"})
            runtime = {"models": available}
            with patch.object(runner, "find_runtime", return_value=runtime), patch.object(runner, "AppServer", FakeClient):
                view = runner.context(profile)
            self.assertTrue(view["ready"])
            self.assertEqual((view["models"], view["reasoning"]), (["gpt-6.3-astra"], "low"))
            with self.assertRaises(runner.ProbeError):
                runner.run(profile, threading.Event(), runtime=runtime, client_factory=FakeClient,
                           model="stale-cli-model", progress=lambda *a, **k: None)

    def test_server_model_only_uses_this_thread_in_the_live_instance_log(self):
        with tempfile.TemporaryDirectory(dir=runner.ROOT / ".runtime") as temp:
            folder = Path(temp)
            session = folder / "session"
            session.mkdir()
            log = session / "relay.log"
            log.write_bytes(b"prior\n")
            ready = {"profile_dir": str(folder), "port": 12345, "pid": os.getpid(),
                     "started_at": runner.psutil.Process().create_time(), "request_policy": "events"}
            (session / "ready.json").write_text(json.dumps(ready))
            runtime = {"env": {"CODEX_ASSISTANT_RETRY_URL": "http://127.0.0.1:12345/backend-api/codex"}}
            cursor = runner.report_cursor(runtime, folder, folder)
            self.assertIsNotNone(cursor)
            self.assertIsNone(runner.report_cursor(runtime, folder / "other", folder))
            thread = "10000000-0000-4000-8000-000000000000"
            with log.open("ab") as writer:
                for tid, state, slug in ((thread, "retrying", "old"), (thread, "completed", "served-new"),
                                         ("20000000-0000-4000-8000-000000000000","completed","other")):
                    record = {"thread": tid, "op": "response", "state": state, "served_model": slug}
                    writer.write(b"stamp request_event " + json.dumps(record).encode() + b"\n")
            self.assertEqual(runner.reported_model(cursor, thread), "served-new")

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
                with self.subTest(report=text), patch.object(runner, "find_runtime", return_value={}), patch.object(runner, "AppServer", FakeClient):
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
                    {"type": "response.created", "response": {"id": "resp_fixture",
                        "model": "configured-echo", "headers": {"openai-model": "served-by-fixture"}}},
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
                (profile / "models_cache.json").write_text(json.dumps({"models":[{"slug":"gpt-6.2-astra"},{"slug":"gpt-6-astra"}]}))
                env = {key: value for key, value in os.environ.items() if not key.upper().startswith(("CODEX_", "OPENAI_")) and key.upper() not in {"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"}}
                env.update(CODEX_HOME=str(profile), CODEX_SQLITE_HOME=str(profile), OPENAI_API_KEY="fixture-only", CODEX_API_KEY="fixture-only", NO_PROXY="127.0.0.1,localhost")
                runtime = {"cli": os.environ["MODELTRACE_TEST_CLI"], "env": env}
                sys.path.insert(0, str(runner.ROOT))
                from overload.test_relay import relay
                from types import SimpleNamespace
                with relay(SimpleNamespace(url=url), profile=profile) as (port, log):
                    route = f"http://127.0.0.1:{port}/backend-api/codex"
                    settings_file = profile / "config.toml"
                    config_before = settings_file.read_bytes().replace(url.encode(), route.encode())
                    settings_file.write_bytes(config_before)
                    env["CODEX_ASSISTANT_RETRY_URL"] = route
                    env["OPENAI_BASE_URL"] = route
                    with patch.object(runner, "report_cursor", return_value=(Path(log.name), 0)):
                        result = runner.run(profile, threading.Event(), runtime=runtime, model="gpt-6.2-astra", progress=lambda *a, **k: None)
                self.assertEqual(result["reported_model"], "served-by-fixture")
                self.assertEqual(result["fingerprint_status"], "out_of_bank")
                self.assertEqual(result["used_outputs"], 1)
                self.assertEqual(len(requests), 1)
                self.assertEqual(result["calibration"]["queries"], "1")
                self.assertEqual(result["expected_model"], "gpt-6.2-astra")
                self.assertEqual(result["reasoning"], "medium")
                self.assertEqual((profile / "config.toml").read_bytes(), config_before)
                self.assertFalse(list(profile.glob("sessions/**/*.jsonl")), "Temporary probes persisted chat history")
                for payload in requests:
                    self.assertEqual(payload["model"], "gpt-6.2-astra")
                    self.assertEqual(payload["reasoning"]["effort"], "medium")
                    self.assertFalse([item for item in payload.get("input", []) if item.get("role") == "assistant"], "A probe inherited another probe's output")
                    # Context paths and ephemeral ports can contain 355 too.
                    prompt = result["samples"][0]["prompt"]
                    challenge_messages = [item for item in payload.get("input", [])
                        if item.get("role") == "user" and any(
                            part.get("text") == prompt for part in item.get("content", []))]
                    self.assertEqual(len(challenge_messages), 1, "Each temporary thread must contain one numeric challenge")
                # Use a local endpoint with dummy credentials to verify the actual installed CLI wire values.
                env.pop("CODEX_ASSISTANT_RETRY_URL")
                env["OPENAI_BASE_URL"] = url
                settings_file.write_text(f'model="gpt-6.3-astra"\nopenai_base_url="{url}"\n', encoding="utf-8")
                client = runner.AppServer(runtime, runner.read_config(profile), threading.Event())
                try:
                    client.initialize()
                    for mode in runner.COMPARISON_EFFORTS:
                        client.sample({"prompt": "Return only 555."}, "gpt-6.3-astra", mode)
                finally:
                    client.close()
                self.assertEqual([(entry["model"], entry["reasoning"]["effort"]) for entry in requests[1:]],
                                 [("gpt-6.3-astra", "disabled"), ("gpt-6.3-astra", "max")])
                self.assertFalse(list(profile.glob("sessions/**/*.jsonl")))
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
