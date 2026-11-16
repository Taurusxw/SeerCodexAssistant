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

import psutil

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / "third_party" / "ModelTrace"
SOURCE_COMMIT = "6cd4a8ff0f3f4e49d6d6969dd2fbadfa1569fde2"
PROBE_TIMEOUT = 180
PROBE_MODEL = "gpt-6-astra"
PROBE_REASONING = "medium"


class ProbeError(RuntimeError):
    pass


class Cancelled(ProbeError):
    pass


def emit(kind: str, **data) -> None:
    print(json.dumps({"type": kind, **data}, ensure_ascii=False), flush=True)


def same_path(left: str, right: str | Path) -> bool:
    return bool(left) and os.path.normcase(os.path.abspath(left)) == os.path.normcase(os.path.abspath(right))


@lru_cache(maxsize=1)
def engine():
    spec = importlib.util.spec_from_file_location("modeltrace_fingerprint", VENDOR / "fingerprint.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_bank() -> dict:
    return json.loads((VENDOR / "data" / "unified_bank.json").read_text(encoding="utf-8"))


def report_path(profile: Path) -> Path:
    return profile / "assistant-instance" / "modeltrace" / "latest.json"


def read_config(profile: Path) -> dict:
    try:
        return tomllib.loads((profile / "config.toml").read_text(encoding="utf-8-sig"))
    except (OSError, ValueError) as exc:
        raise ProbeError("实例模型配置读取失败，请先在助手中启动该实例。") from exc


def find_runtime(profile: Path, processes=None) -> dict:
    matches = []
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
            matches.append({"cli": cli, "env": env, "pid": process.pid, "created": process.create_time()})
        except (psutil.Error, OSError):
            continue
    if not matches:
        raise ProbeError("未找到该实例的助手后台，请先从“启动”页启动对应实例。")
    if len(matches) != 1:
        raise ProbeError("该实例有多个运行后台，请在“运行”页退出重复后台后再检测。")
    return matches[0]


def context(profile: Path) -> dict:
    config = read_config(profile)
    bank = read_bank()
    ready, message = True, ""
    try:
        find_runtime(profile)
    except ProbeError as exc:
        ready, message = False, str(exc)
    last = None
    if report_path(profile).is_file():
        try:
            value = json.loads(report_path(profile).read_text(encoding="utf-8"))
            if not isinstance(value, dict):
                raise ValueError("The saved report is not an object.")
            if same_path(value.get("profile", ""), profile):
                last = value
        except (OSError, ValueError):
            if ready:
                message = "上次检测报告无法读取，可重新检测。"
    return {"profile": str(profile), "model": PROBE_MODEL,
            "reasoning": PROBE_REASONING,
            "ready": ready, "message": message,
            "bank_count": len(bank["models"]), "bank_date": bank["built_at"][:10], "last_result": last}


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
    entries = [f'model="{PROBE_MODEL}"', f'model_reasoning_effort="{PROBE_REASONING}"',
               "features.plugins=false", "features.apps=false", "features.hooks=false",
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
                raise ProbeError("检测回答请求了工具或交互，未计入指纹样本。")
            if message.get("method") == "item/started":
                kind = message.get("params", {}).get("item", {}).get("type")
                if kind not in {None, "userMessage", "agentMessage", "reasoning", "plan"}:
                    raise ProbeError("检测回答调用了工具，未计入指纹样本。")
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
                    raise ProbeError("Codex 未能建立检测会话，请检查实例登录、模型配置和线路后重试。")
                return message["result"]

    def initialize(self):
        self.call("initialize", {"clientInfo": {"name": "seer_modeltrace", "version": "1.0"},
                                 "capabilities": {"experimentalApi": True}})
        self.send({"method": "initialized", "params": {}})

    def sample(self, challenge: dict) -> tuple[str, dict]:
        started = self.call("thread/start", {
            "cwd": str(ROOT / "modeltrace"), "approvalPolicy": "never", "sandbox": "read-only",
            "ephemeral": True, "dynamicTools": [], "environments": [],
            "developerInstructions": "This is an isolated numeric sampling request. Complete it directly with the language model. Output only the requested integers. Do not call tools, run code, browse, or delegate.",
        })
        self.thread_id = started["thread"]["id"]
        self.turn_id = self.call("turn/start", {"threadId": self.thread_id,
            "input": [{"type": "text", "text": challenge["prompt"]}]})["turn"]["id"]
        texts = {}
        deadline = time.monotonic() + PROBE_TIMEOUT
        while True:
            message = self.receive(deadline)
            params = message.get("params", {})
            if params.get("threadId") != self.thread_id:
                continue
            if message.get("method") == "item/completed":
                item = params.get("item", {})
                if item.get("type") == "agentMessage":
                    texts[item["id"]] = item.get("text", "")
            if message.get("method") == "turn/completed" and params.get("turn", {}).get("id") == self.turn_id:
                turn = params["turn"]
                self.turn_id = None
                if turn.get("status") != "completed":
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


def run(profile: Path, cancelled: threading.Event, runtime=None, client_factory=AppServer, progress=emit) -> dict:
    progress("progress", profile=str(profile), completed=0, message="正在读取实例运行环境…")
    with instance_lock(profile):
        runtime = runtime or find_runtime(profile)
        config = {**read_config(profile), "model": PROBE_MODEL, "model_reasoning_effort": PROBE_REASONING}
        progress("progress", profile=str(profile), completed=0, message="正在加载本地指纹库…")
        bank = read_bank()
        scorer = engine()
        challenge = scorer.generate_challenges(1)[0]
        progress("progress", profile=str(profile), completed=0, message="正在连接检测后台…")
        client = client_factory(runtime, config, cancelled)
        try:
            client.initialize()
            progress("progress", profile=str(profile), completed=0, message="正在生成检测回答…")
            text, meta = client.sample(challenge)
            numbers = validate_sample(text, challenge["expected_count"])
            samples = [{**challenge, "text": text, "parsed_count": len(numbers)}]
            progress("progress", profile=str(profile), completed=1, model=meta["model"],
                     message="已收到有效回答，正在本地评分…")
        finally:
            client.close()
        if cancelled.is_set():
            raise Cancelled("检测已取消。")
        score = scorer.analyze_global_outputs(samples, bank)
        result = {**score, "profile": str(profile), "expected_model": meta["model"],
                  "model_provider": meta.get("modelProvider"), "reasoning": meta.get("reasoningEffort"),
                  "expected_in_bank": meta["model"] in {model["id"] for model in bank["models"]},
                  "completed_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                  "bank_built_at": bank["built_at"], "bank_count": len(bank["models"]),
                  "source_commit": SOURCE_COMMIT, "sampling": "independent_ephemeral_thread",
                  "samples": samples}
        path = report_path(profile)
        temporary = path.with_suffix(".tmp")
        temporary.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        temporary.replace(path)
        return result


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
    args = parser.parse_args()
    profile = args.profile.resolve()
    finished, watcher = threading.Event(), None
    try:
        if args.action == "inspect":
            emit("context", **context(profile))
        else:
            engine()
            cancelled = threading.Event()
            watcher = threading.Thread(target=watch_cancellation, args=(cancelled, finished), daemon=True)
            watcher.start()
            result = run(profile, cancelled)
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
