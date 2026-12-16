"""Sample a selected running assistant instance and score locally with ModelTrace."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
from functools import lru_cache
import importlib.util
import json
import math
import os
from pathlib import Path
import queue
import re
import subprocess
import sys
import threading
import time
import tomllib
from urllib.parse import urlsplit

import psutil

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / "third_party" / "ModelTrace"
SOURCE_COMMIT = "09a0ae5009d943aa6cb5dd3c914b83b7e70826ac"
PROBE_TIMEOUT = 180
PROBE_MODEL = "gpt-6-astra"
PROBE_REASONING = "medium"
COMPARISON_EFFORTS = ("persistent", "max")
MODEL_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\Z")


class ProbeError(RuntimeError):
    pass


class Cancelled(ProbeError):
    pass


class DisabledRejected(ProbeError):
    """Only an explicit rejection of the reasoning value is diagnostic."""


def disabled_rejected(error) -> bool:
    # Do not count "disabled" when it only occurs in a list of allowed values.
    message = json.dumps(error, ensure_ascii=False).lower().replace('\\"', '"')
    message = re.split(r"\bsupported values\b|\ballowed values\b|支持的值", message, maxsplit=1)[0]
    return bool(re.search(r"\bdisabled\b", message)
                and re.search(r"unsupported[ _](?:value|parameter)|not supported|does not support|不支持", message)
                and re.search(r"""reasoning|effort|['"]disabled['"]|推理""", message))


def emit(kind: str, **data) -> None:
    print(json.dumps({"type": kind, **data}, ensure_ascii=False), flush=True)


def same_path(left: str, right: str | Path) -> bool:
    return bool(left) and os.path.normcase(os.path.abspath(left)) == os.path.normcase(os.path.abspath(right))


@lru_cache(maxsize=1)
def engine():
    spec = importlib.util.spec_from_file_location("modeltrace_fingerprint", VENDOR / "fingerprint.py")
    module = importlib.util.module_from_spec(spec)
    # The upstream scorer imports its sibling v6_portable module.
    sys.path.insert(0, str(VENDOR))
    try:
        spec.loader.exec_module(module)
    finally:
        sys.path.pop(0)
    return module


def read_bank() -> dict:
    return json.loads((VENDOR / "data" / "unified_bank.json").read_text(encoding="utf-8"))


def report_path(profile: Path, method="fingerprint") -> Path:
    name = "comparison.json" if method == "comparison" else "latest.json"
    return profile / "assistant-instance" / "modeltrace" / name


def read_config(profile: Path) -> dict:
    try:
        return tomllib.loads((profile / "config.toml").read_text(encoding="utf-8-sig"))
    except (OSError, ValueError) as exc:
        raise ProbeError("实例模型配置读取失败，请先在助手中启动该实例。") from exc


def find_runtime(profile: Path, processes=None) -> dict:
    desktop = []
    for process in processes if processes is not None else psutil.process_iter(["name"]):
        try:
            if process.info["name"].lower() != "codex.exe":
                continue
            if "app-server" not in process.cmdline():
                continue
            env = process.environ()
            if env.get("SEER_MODELTRACE_PROBE") or not same_path(env.get("CODEX_HOME", ""), profile):
                continue
            cli = env.get("CODEX_ASSISTANT_REAL_CLI", "")
            if not cli or not same_path(process.exe(), cli) or not same_path(env.get("CODEX_ASSISTANT_ROOT", ""), ROOT):
                continue
            if not same_path(env.get("CODEX_SQLITE_HOME", ""), profile):
                continue
            mode = env.get("CODEX_ASSISTANT_LAUNCH_MODE", "enhanced")
            if (mode not in {"basic", "enhanced", "portable"}
                    or (mode != "portable" and not env.get("ALL_PROXY"))
                    or (mode == "enhanced" and not env.get("CODEX_ASSISTANT_RETRY_URL"))):
                continue
            # Tool-side app servers inherit the desktop environment, even when
            # the original desktop and its own backend have already exited.
            parent = process.parent()
            if parent and parent.name().lower() == "codex-overload-backend.exe":
                parent = parent.parent()
            if (parent and parent.name().lower() in ("chatgpt.exe", "codex.exe")
                    and not same_path(parent.exe(), cli)):
                desktop.append({"cli": cli, "env": env, "pid": process.pid, "created": process.create_time()})
        except (psutil.Error, OSError):
            continue
    if not desktop:
        raise ProbeError("未找到该实例的桌面后台，请先从“启动与运行”页启动对应实例。")
    if len(desktop) == 1:
        return desktop[0]
    raise ProbeError("该实例有多个运行后台，无法确定当前桌面使用的后台，请核对“启动与运行”页后再检测。")


def sample_effort(levels, key: str, default) -> str | None:
    if levels is not None and not isinstance(levels, list):
        return None
    supported = [level[key] for level in (levels or [])
                 if isinstance(level, dict) and isinstance(level.get(key), str) and level[key]]
    if not supported:
        return None if levels else PROBE_REASONING
    if PROBE_REASONING in supported:
        return PROBE_REASONING
    return default if default in supported else supported[0]


def model_catalog(profile: Path) -> dict[str, str]:
    """Preview the last local catalog when the instance is offline."""
    for name in ("models_cache.json", "models_cache.codex_work_desktop.json"):
        try:
            entries = json.loads((profile / name).read_bytes())["models"]
        except (OSError, KeyError, TypeError, ValueError):
            continue
        models = {}
        for entry in entries if isinstance(entries, list) else ():
            if not isinstance(entry, dict) or entry.get("visibility", "list") != "list":
                continue
            slug = entry.get("slug")
            if not isinstance(slug, str) or not MODEL_ID.fullmatch(slug):
                continue
            effort = sample_effort(entry.get("supported_reasoning_levels"), "effort", entry.get("default_reasoning_level"))
            if effort:
                models[slug] = effort
        if models:
            return models
    return {PROBE_MODEL: PROBE_REASONING}


def report_cursor(runtime: dict, profile: Path, directory: Path | None = None):
    url = urlsplit(runtime.get("env", {}).get("CODEX_ASSISTANT_RETRY_URL", ""))
    if url.hostname != "127.0.0.1":
        return None
    for receipt in (directory or ROOT / ".runtime" / "capacity").glob("*/ready.json"):
        try:
            info = json.loads(receipt.read_bytes())
            if (info.get("port") != url.port or not same_path(info.get("profile_dir", ""), profile)
                    or not info.get("request_policy")
                    or abs(psutil.Process(info["pid"]).create_time() - info["started_at"]) > 120):
                continue
            log = receipt.with_name("relay.log")
            return log, log.stat().st_size
        except (OSError, ValueError, TypeError, KeyError, AttributeError, psutil.Error):
            continue
    return None


def reported_model(cursor, thread_id):
    if not cursor or not thread_id:
        return None
    path, offset = cursor
    try:
        with path.open("rb") as source:
            source.seek(offset)
            result = None
            for line in source:
                _, marker, data = line.partition(b"request_event ")
                if marker and thread_id.encode("ascii") in data:
                    try:
                        item = json.loads(data)
                    except ValueError:
                        continue
                    if (isinstance(item, dict) and item.get("thread") == thread_id and item.get("op") == "response"
                            and item.get("state") in ("streaming", "completed")):
                        model = item.get("served_model")
                        result = model if isinstance(model, str) and MODEL_ID.fullmatch(model) else None
            return result
    except (OSError, ValueError, AttributeError):
        return None


def context(profile: Path) -> dict:
    config = read_config(profile)
    bank = read_bank()
    ready, message, comparison_models = True, "", []
    try:
        client = AppServer(find_runtime(profile), config, threading.Event())
        try:
            client.initialize()
            models = client.models()
            comparison_models = getattr(client, "comparison_models", [])
        finally:
            client.close()
    except (ProbeError, OSError) as exc:
        ready = False
        message = str(exc) if isinstance(exc, ProbeError) else "无法读取该实例的运行模型列表，请刷新后重试。"
        models = model_catalog(profile)
    reports = {}
    for method in ("fingerprint", "comparison"):
        path = report_path(profile, method)
        if not path.is_file():
            continue
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(value, dict) or not isinstance(value.get("profile"), str):
                raise ValueError("The saved report is not an object.")
            if method == "comparison":
                checks = value.get("checks")
                if (value.get("method") != method or not isinstance(checks, list)
                        or not all(isinstance(row, dict) for row in checks)
                        or tuple(row.get("effort") for row in checks) != COMPARISON_EFFORTS):
                    raise ValueError("Invalid comparison report.")
                datetime.fromisoformat(str(value.get("completed_at")))
            if same_path(value.get("profile", ""), profile):
                reports[method] = value
        except (OSError, ValueError):
            if ready:
                message = "上次检测报告无法读取，可重新检测。"
    model = config.get("model") if config.get("model") in models else next(iter(models))
    return {"profile": str(profile), "model": model, "models": list(models),
            "reasoning": models[model], "efforts": models,
            "ready": ready, "message": message,
            "comparison_models": comparison_models, "last_comparison": reports.get("comparison"),
            "bank_models": [entry["id"] for entry in bank["models"]],
            "bank_count": len(bank["models"]), "bank_date": bank["built_at"][:10], "last_result": reports.get("fingerprint")}


def validate_sample(text: str, expected: int) -> list[int]:
    value = text.strip()
    fenced = re.fullmatch(r"```(?:json)?\s*\n?([\s\S]*?)\n?```", value, flags=re.IGNORECASE)
    if fenced:
        value = fenced.group(1).strip()
    if value.startswith("["):
        try:
            numbers = json.loads(value)
        except ValueError as exc:
            raise ProbeError("回答中的数字数组不完整，请重新检测。") from exc
        if not isinstance(numbers, list) or any(type(number) is not int for number in numbers):
            raise ProbeError("回答必须是整数序列，请重新检测。")
    elif re.fullmatch(r"\d+(?:[\s,，]+\d+)*", value):
        numbers = [int(number) for number in re.findall(r"\d+", value)]
    else:
        raise ProbeError("回答包含解释或其他内容，未作为指纹样本计入，请重新检测。")
    if any(number < 1 or number > 355 for number in numbers):
        raise ProbeError("回答含有 1–355 以外的数字，请重新检测。")
    minimum = max(80, math.ceil(expected * 0.55))
    if not minimum <= len(numbers) <= math.ceil(expected * 1.25):
        raise ProbeError(f"本次收到 {len(numbers)} 个数字，未达到完整采样要求，请重新检测。")
    return numbers


def probe_overrides(config: dict) -> list[str]:
    # These overrides apply only to the temporary sampling process.
    entries = ["features.plugins=false", "features.apps=false", "features.hooks=false",
               "features.codex_hooks=false", "features.plugin_hooks=false", "features.code_mode=false",
               "features.shell_tool=false", "features.unified_exec=false", "features.multi_agent=false",
               "features.multi_agent_v2.enabled=false", "web_search=\"disabled\"", "project_doc_max_bytes=0"]
    for name in config.get("mcp_servers", {}):
        if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
            raise ProbeError("实例包含当前采样器尚不支持的 MCP 服务名称，请先核对模型检测配置。")
        entries.append(f"mcp_servers.{name}.enabled=false")
    return [argument for entry in entries for argument in ("-c", entry)]


class AppServer:
    def __init__(self, runtime: dict, config: dict, cancelled: threading.Event):
        self.cancelled = cancelled
        self.events = queue.Queue()
        self.next_id = 0
        self.thread_id = self.turn_id = None
        env = runtime["env"].copy()
        for key in ("CODEX_THREAD_ID", "CODEX_TURN_ID", "CODEX_PARENT_THREAD_ID"):
            env.pop(key, None)
        env["SEER_MODELTRACE_PROBE"] = "1"
        self.process = subprocess.Popen(
            [runtime["cli"], "app-server", "--listen", "stdio://", *probe_overrides(config)],
            env=env, cwd=ROOT / "modeltrace", stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, encoding="utf-8", bufsize=1,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
        def read():
            try:
                for line in self.process.stdout:
                    try:
                        self.events.put(json.loads(line))
                    except ValueError:
                        continue
            finally:
                self.events.put(None)
        self.reader = threading.Thread(target=read, daemon=True)
        self.reader.start()

    def send(self, data: dict) -> None:
        try:
            self.process.stdin.write(json.dumps(data) + "\n")
            self.process.stdin.flush()
        except (BrokenPipeError, OSError) as exc:
            raise ProbeError("检测后台已退出，请确认所选实例仍在运行后重试。") from exc

    def receive(self, deadline: float) -> dict:
        while time.monotonic() < deadline:
            if self.cancelled.is_set():
                raise Cancelled("检测已取消。")
            try:
                message = self.events.get(timeout=min(0.15, max(0.01, deadline - time.monotonic())))
            except queue.Empty:
                continue
            if message is None:
                raise ProbeError("检测后台已退出，请确认所选实例仍在运行后重试。")
            if "method" in message and "id" in message:
                self.send({"id": message["id"], "error": {"code": -32601, "message": "Numeric probes do not use tools."}})
                raise ProbeError("检测回答请求了工具或交互，本次回答未计入结果。")
            if message.get("method") == "item/started":
                kind = message.get("params", {}).get("item", {}).get("type")
                if kind not in {None, "userMessage", "agentMessage", "reasoning", "plan"}:
                    raise ProbeError("检测回答调用了工具，本次回答未计入结果。")
            return message
        raise ProbeError("等待检测后台响应超时，检测已停止；可稍后重试。")

    def call(self, method: str, params: dict, timeout: int = 30) -> dict:
        self.next_id += 1
        ident = self.next_id
        self.send({"id": ident, "method": method, "params": params})
        deadline = time.monotonic() + timeout
        while True:
            message = self.receive(deadline)
            if message.get("id") == ident:
                if "error" in message:
                    if method in ("thread/start", "turn/start") and disabled_rejected(message["error"]):
                        raise DisabledRejected("服务端不支持推理参数 disabled。")
                    raise ProbeError("Codex 未能建立检测会话，请检查实例登录、模型配置和线路后重试。")
                return message["result"]
            if method == "turn/start" and message.get("method") in ("model/rerouted", "error", "item/completed", "turn/completed"):
                self.early_events.append(message)

    def initialize(self):
        self.call("initialize", {"clientInfo": {"name": "seer_modeltrace", "version": "1.0"},
                                 "capabilities": {"experimentalApi": True}})
        self.send({"method": "initialized", "params": {}})

    def models(self) -> dict[str, str]:
        models = {}
        self.comparison_models = []
        params = {"limit": 100}
        cursors = set()
        while True:
            page = self.call("model/list", params)
            for item in page.get("data", []):
                slug = item.get("model")
                if item.get("hidden") or not isinstance(slug, str) or not MODEL_ID.fullmatch(slug):
                    continue
                effort = sample_effort(item.get("supportedReasoningEfforts"), "reasoningEffort", item.get("defaultReasoningEffort"))
                if effort:
                    models[slug] = effort
                    levels = item.get("supportedReasoningEfforts") or []
                    if all(any(isinstance(row, dict) and row.get("reasoningEffort") == name for row in levels)
                           for name in COMPARISON_EFFORTS):
                        self.comparison_models.append(slug)
            cursor = page.get("nextCursor")
            if not cursor:
                break
            if cursor in cursors:
                raise ProbeError("该实例返回的模型列表不完整，请刷新后重试。")
            cursors.add(cursor)
            params = {"limit": 100, "cursor": cursor}
        if not models:
            raise ProbeError("当前实例没有返回可选的模型。")
        return models

    def sample(self, challenge: dict, model: str, effort: str) -> tuple[str, dict]:
        self.early_events = []
        self.rerouted = None
        started = self.call("thread/start", {
            "cwd": str(ROOT / "modeltrace"), "approvalPolicy": "never", "sandbox": "read-only",
            "ephemeral": True, "dynamicTools": [], "environments": [],
            "model": model, "config": {"model_reasoning_effort": effort},
            "developerInstructions": "This is an isolated numeric sampling request. Complete it directly with the language model. Output only the requested integers. Do not call tools, run code, browse, or delegate.",
        })
        self.thread_id = started["thread"]["id"]
        self.turn_id = self.call("turn/start", {"threadId": self.thread_id, "model": model, "effort": effort,
            "input": [{"type": "text", "text": challenge["prompt"]}]})["turn"]["id"]
        texts = {}
        rejected = False
        deadline = time.monotonic() + PROBE_TIMEOUT
        while True:
            message = self.early_events.pop(0) if self.early_events else self.receive(deadline)
            params = message.get("params", {})
            if params.get("threadId") != self.thread_id or params.get("turnId") not in (None, self.turn_id):
                continue
            if message.get("method") == "error" and not params.get("willRetry") and params.get("turnId") == self.turn_id:
                rejected |= disabled_rejected(params.get("error"))
            if message.get("method") == "model/rerouted" and params.get("turnId") == self.turn_id:
                routed = params.get("toModel")
                if isinstance(routed, str) and MODEL_ID.fullmatch(routed):
                    started["reroutedModel"] = routed
                    self.rerouted = routed
            if message.get("method") == "item/completed":
                item = params.get("item", {})
                if item.get("type") == "agentMessage":
                    texts[item["id"]] = item.get("text", "")
            if message.get("method") == "turn/completed" and params.get("turn", {}).get("id") == self.turn_id:
                turn = params["turn"]
                self.turn_id = None
                if turn.get("status") != "completed":
                    if rejected or disabled_rejected(turn.get("error")):
                        raise DisabledRejected("服务端不支持推理参数 disabled。")
                    raise ProbeError("模型未完成本次采样，请检查登录状态、额度和线路后重试。")
                for item in turn.get("items", []):
                    if item.get("type") == "agentMessage":
                        texts[item["id"]] = item.get("text", "")
                return "\n".join(texts.values()), started

    def close(self):
        if self.process.poll() is None:
            if self.thread_id and self.turn_id:
                try:
                    self.send({"id": "cancel-probe", "method": "turn/interrupt", "params": {
                        "threadId": self.thread_id, "turnId": self.turn_id}})
                except ProbeError:
                    pass
            try:
                self.process.stdin.close()
            except OSError:
                pass
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
        self.reader.join(timeout=1)
        self.process.stdout.close()


@contextmanager
def instance_lock(profile: Path):
    directory = report_path(profile).parent
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / "run.lock").open("a+b") as handle:
        handle.seek(0)
        if os.fstat(handle.fileno()).st_size == 0:
            handle.write(b"0")
            handle.flush()
        handle.seek(0)
        import msvcrt
        try:
            msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError as exc:
            raise ProbeError("该实例已有检测正在进行，请等待完成或先取消。") from exc
        try:
            yield
        finally:
            handle.seek(0)
            msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)


def save_report(profile: Path, result: dict) -> dict:
    path = report_path(profile, result.get("method"))
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)
    return result


def compare(profile: Path, cancelled: threading.Event, runtime=None, client_factory=AppServer,
            progress=emit, model=None) -> dict:
    """Ask the same bounded question in two independent, tool-free temporary threads."""
    prompt = ("Find the smallest positive integer whose remainders on division by 7, 11 and 13 "
              "are 2, 5 and 9 respectively. Return only that integer.")
    expected = next(n for n in range(1, 7 * 11 * 13 + 1) if (n % 7, n % 11, n % 13) == (2, 5, 9))
    checks = []
    with instance_lock(profile):
        runtime = runtime or find_runtime(profile)
        config = read_config(profile)
        model = model or config.get("model")
        for index, effort in enumerate(COMPARISON_EFFORTS):
            if cancelled.is_set():
                raise Cancelled("检测已取消。")
            name = effort.capitalize()
            progress("progress", profile=str(profile), completed=index, model=model,
                     message=f"正在检测 {name}（{index + 1}/2）…")
            client = client_factory(runtime, config, cancelled)
            row = {"effort": effort, "answer": None, "rerouted_model": None, "reported_model": None}
            try:
                client.initialize()
                if model not in client.models() or model not in client.comparison_models:
                    raise ProbeError("该实例的模型目录未同时提供 Persistent 和 Max，请刷新列表或改用模型指纹。")
                cursor = report_cursor(runtime, profile)
                try:
                    text, meta = client.sample({"prompt": prompt}, model, effort)
                except Cancelled:
                    raise
                except DisabledRejected:
                    row["status"] = "disabled_rejected"
                except ProbeError as exc:
                    row.update(status="incomplete", detail=str(exc))
                else:
                    answer = text.strip()
                    if re.fullmatch(r"[0-9]{1,12}", answer):
                        row["answer"] = int(answer)
                    row.update(status="correct" if row["answer"] == expected else
                               ("non_numeric" if row["answer"] is None else "incorrect"),
                               selected_model=meta.get("model"), selected_effort=meta.get("reasoningEffort"),
                               rerouted_model=meta.get("reroutedModel"))
                row["rerouted_model"] = row["rerouted_model"] or getattr(client, "rerouted", None)
                row["reported_model"] = reported_model(cursor, getattr(client, "thread_id", None))
                checks.append(row)
            finally:
                client.close()
        if cancelled.is_set():
            raise Cancelled("检测已取消。")
        if all(row["status"] == "incomplete" for row in checks):
            raise ProbeError(checks[0]["detail"])
        for row in checks:
            row["mode_confirmed"] = row.get("selected_effort") == row["effort"] and row.get("selected_model") == model
            row["different_report"] = bool(row["reported_model"] and row["reported_model"] != model)
        if any(row["status"] in ("disabled_rejected", "incorrect") or row["rerouted_model"]
               or row["different_report"] for row in checks):
            verdict = "attention"
        elif any(row["status"] != "correct" or not row["mode_confirmed"] for row in checks):
            verdict = "incomplete"
        else:
            verdict = "pass"
        return save_report(profile, {"method": "comparison", "profile": str(profile), "expected_model": model,
                           "requested_model": model, "checks": checks, "verdict": verdict, "prompt": prompt,
                           "expected_answer": expected, "completed_at": datetime.now(timezone.utc).isoformat(timespec="seconds")})


def run(profile: Path, cancelled: threading.Event, runtime=None, client_factory=AppServer, progress=emit, model=None) -> dict:
    progress("progress", profile=str(profile), completed=0, message="正在读取实例运行环境…")
    with instance_lock(profile):
        runtime = runtime or find_runtime(profile)
        config = read_config(profile)
        progress("progress", profile=str(profile), completed=0, message="正在连接检测后台…")
        cursor = report_cursor(runtime, profile)
        client = client_factory(runtime, config, cancelled)
        try:
            client.initialize()
            models = client.models()
            if model is None:
                model = config.get("model") if config.get("model") in models else next(iter(models))
            if model not in models:
                raise ProbeError("所选模型已不在该实例的目录中，请刷新后重新选择。")
            bank = read_bank()
            scorer = engine()
            challenge = scorer.generate_challenges(1)[0]
            progress("progress", profile=str(profile), completed=0, message="正在生成检测回答…")
            text, meta = client.sample(challenge, model, models[model])
            numbers = validate_sample(text, challenge["expected_count"])
            samples = [{**challenge, "text": text, "parsed_count": len(numbers)}]
            progress("progress", profile=str(profile), completed=1, model=model,
                     message="已收到有效回答，正在本地评分…")
        finally:
            client.close()
        if cancelled.is_set():
            raise Cancelled("检测已取消。")
        score = scorer.analyze_global_outputs(samples, bank)
        served = reported_model(cursor, getattr(client, "thread_id", None))
        source = "response_headers" if served else None
        if not served and meta.get("reroutedModel"):
            served, source = meta["reroutedModel"], "model/rerouted"
        candidates = {entry["id"] for entry in bank["models"]}
        in_bank = model in candidates
        if not in_bank or (served and served not in candidates):
            fingerprint_status = "out_of_bank"
        elif score["decision"] == "accept":
            fingerprint_status = "ranked"
        else:
            fingerprint_status = "inconclusive"
        ranked = fingerprint_status == "ranked"
        result = {**score, "profile": str(profile), "expected_model": model, "requested_model": model,
                  "reported_model": served, "reported_model_source": source,
                  "fingerprint_status": fingerprint_status,
                  "prediction": score["accepted_model"] if ranked else None,
                  "prediction_name": score["accepted_model_name"] if ranked else None,
                  "probability": score["probability"] if ranked else None,
                  "model_provider": meta.get("modelProvider"), "reasoning": meta.get("reasoningEffort"),
                  "expected_in_bank": in_bank,
                  "completed_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                  "bank_built_at": bank["built_at"], "bank_count": len(bank["models"]),
                  "source_commit": SOURCE_COMMIT, "sampling": "independent_ephemeral_thread",
                  "samples": samples}
        return save_report(profile, result)


def watch_cancellation(cancelled: threading.Event, finished: threading.Event):
    # Poll the Windows pipe without holding Python/CRT stdin locks during DLL load or shutdown.
    import ctypes
    from ctypes import wintypes
    import msvcrt
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    peek = kernel.PeekNamedPipe
    peek.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD,
                     ctypes.c_void_p, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
    peek.restype = wintypes.BOOL
    handle = msvcrt.get_osfhandle(sys.stdin.fileno())
    while not finished.wait(0.1):
        available = wintypes.DWORD()
        if not peek(handle, None, 0, None, ctypes.byref(available), None) or available.value:
            cancelled.set()
            return


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("inspect", "run"))
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--model")
    parser.add_argument("--method", choices=("fingerprint", "comparison"), default="fingerprint")
    args = parser.parse_args()
    profile = args.profile.resolve()
    finished, watcher = threading.Event(), None
    try:
        if args.action == "inspect":
            emit("context", **context(profile))
        else:
            cancelled = threading.Event()
            watcher = threading.Thread(target=watch_cancellation, args=(cancelled, finished), daemon=True)
            watcher.start()
            action = compare if args.method == "comparison" else run
            result = action(profile, cancelled, model=args.model)
            emit("result", profile=str(profile), result=result)
    except Cancelled as exc:
        emit("cancelled", profile=str(profile), message=str(exc))
    except ProbeError as exc:
        emit("error", profile=str(profile), message=str(exc))
        return 1
    except Exception:
        emit("error", profile=str(profile), message="检测未完成，请确认助手运行环境可用后重试。")
        return 1
    finally:
        finished.set()
        if watcher:
            watcher.join(timeout=1)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
