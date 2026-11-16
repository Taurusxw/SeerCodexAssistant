"""Own the WebCodex foreground runtime and its private OpenAI Tunnel."""
from __future__ import annotations

import argparse
import base64
import csv
import ctypes
from ctypes import wintypes
import io
import json
import msvcrt
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from urllib.parse import urlsplit, urlunsplit
import uuid

import psutil

PROJECT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(PROJECT / "strict-network"))
from winjob import Job, resume
from install import installed
from local_context import LocalContext
from mcp_context import ContextProxy
from tunnel import TunnelRecovery, tunnel_event

RUNTIME = PROJECT / "third_party" / "webcodex" / "runtime"
DEFAULT_STATE = Path(os.environ["LOCALAPPDATA"]) / "SeerCodexAssistant" / "chat-bridge" / "codex1" / "managed"
NO_WINDOW = subprocess.CREATE_NO_WINDOW


def read_json(path: Path, default=None):
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except FileNotFoundError:
        return default


def atomic_json(path: Path, data) -> None:
    temporary = path.with_name(path.name + "." + uuid.uuid4().hex + ".tmp")
    try:
        with temporary.open("w", encoding="utf-8") as output:
            json.dump(data, output, ensure_ascii=False, indent=2)
            output.flush()
            os.fsync(output.fileno())
        for attempt in range(5):
            try:
                temporary.replace(path)
                return
            except PermissionError:
                if attempt == 4:
                    raise
                time.sleep(0.03)
    finally:
        temporary.unlink(missing_ok=True)


def protected_directory(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True)
    result = subprocess.run(["whoami.exe", "/user", "/fo", "csv", "/nh"],
                            capture_output=True, text=True, creationflags=NO_WINDOW, check=True)
    sid = next(csv.reader(io.StringIO(result.stdout)))[1]
    if not re.fullmatch(r"S-1-5-(?:\d+-)*\d+", sid):
        raise RuntimeError("无法确定本地凭据目录的所有者。")
    subprocess.run(["icacls.exe", str(path), "/inheritance:r", "/grant:r",
                    f"*{sid}:(OI)(CI)F", "*S-1-5-18:(OI)(CI)F"],
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                   creationflags=NO_WINDOW, check=True)


class Blob(ctypes.Structure):
    _fields_ = [("size", wintypes.DWORD), ("data", ctypes.POINTER(ctypes.c_ubyte))]


def protect(value: bytes, decrypt=False) -> bytes:
    buffer = ctypes.create_string_buffer(value)
    source = Blob(len(value), ctypes.cast(buffer, ctypes.POINTER(ctypes.c_ubyte)))
    target = Blob()
    crypt = ctypes.WinDLL("crypt32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.LocalFree.argtypes = [ctypes.c_void_p]
    if decrypt:
        ok = crypt.CryptUnprotectData(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(target))
    else:
        ok = crypt.CryptProtectData(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(target))
    if not ok:
        raise RuntimeError("Windows 本地凭据保护失败。")
    try:
        return ctypes.string_at(target.data, target.size)
    finally:
        kernel.LocalFree(target.data)


def cli(arguments, *, stdin=None, timeout=45):
    result = subprocess.run([str(RUNTIME / "webcodex.exe"), *arguments], input=stdin,
                            encoding="utf-8", capture_output=True, timeout=timeout,
                            creationflags=NO_WINDOW)
    if result.returncode:
        detail = redact((result.stderr or result.stdout).strip())[-600:]
        raise RuntimeError(f"WebCodex {arguments[0]} 未完成：{detail}")
    return json.loads(result.stdout)


def redact(text: str) -> str:
    return re.sub(r"(?:sk-|wc_)[A-Za-z0-9_./+\-=]+", "[credential]", text)


def runtime_output(result):
    structured = result.get("structuredContent", {})
    if result.get("isError") or structured.get("success") is not True:
        raise RuntimeError("本地项目工具未成功：" + redact(str(structured.get("error") or result.get("content"))))
    return structured.get("output")


def project_path_matches(value: str) -> bool:
    def normalized(path):
        return os.path.normcase(str(Path(path).resolve()).removeprefix("\\\\?\\"))
    return normalized(value) == normalized(PROJECT)


def tunnel_environment(base, profile=None, proxy_override=None):
    """Use Codex1's mixed HTTP proxy without changing another instance's environment."""
    if profile is None:
        profile = Path.home() / ".codex1" / "codex1-runtime.json"
    selected = read_json(profile, {})
    proxy = (proxy_override or selected.get("https_proxy") or selected.get("http_proxy") or selected.get("all_proxy")
             or base.get("HTTPS_PROXY") or base.get("HTTP_PROXY") or base.get("ALL_PROXY"))
    environment = base.copy()
    if proxy:
        parsed = urlsplit(proxy)
        if parsed.scheme in ("socks5", "socks5h"):
            if parsed.hostname not in ("127.0.0.1", "localhost", "::1"):
                raise RuntimeError("请为隧道配置助手的本地 HTTP 代理入口。")
            proxy = urlunsplit(("http", parsed.netloc, "", "", ""))
        elif parsed.scheme not in ("http", "https"):
            raise RuntimeError("隧道代理地址需要使用 HTTP 或 HTTPS。")
        for key in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
            environment[key] = proxy
    bypass = selected.get("no_proxy") or base.get("NO_PROXY", "")
    environment["NO_PROXY"] = bypass + ",localhost,127.0.0.1,::1"
    environment["no_proxy"] = environment["NO_PROXY"]
    # The managed host provides the ID itself; native readiness must leave the clipboard alone.
    environment["WEBCODEX_TUNNEL_PROFILE_ID"] = "snowflake-codex1"
    return environment


def status(state: Path):
    status_path = state / "status.json"
    try:
        value = read_json(status_path, {})
        required = {"pid", "created", "instance", "phase", "local_ready", "tunnel_ready", "error"}
        invalid = not isinstance(value, dict) or (status_path.is_file() and not required.issubset(value))
    except (ValueError, UnicodeError):
        value, invalid = {}, True
    if invalid:
        value = {}
        # The status is disposable, unlike credentials and project registration.
        # A live owner may still be serving jobs while its status is unreadable.
        for candidate in psutil.process_iter(["cmdline", "create_time"]):
            try:
                parts = candidate.info["cmdline"] or []
                if (str(Path(__file__).resolve()).lower() not in [part.lower() for part in parts]
                        or "serve" not in parts):
                    continue
                directory = Path(parts[parts.index("--state-dir") + 1]).resolve()
                instance = str(uuid.UUID(parts[parts.index("--instance") + 1]))
                if directory != state.resolve():
                    continue
                value = {"pid": candidate.pid, "created": candidate.info["create_time"],
                         "instance": instance, "phase": "starting", "error": "",
                         "local_ready": False, "tunnel_ready": False}
                break
            except (psutil.Error, ValueError, IndexError, OSError):
                continue
    value["status_unreadable"] = invalid
    live = False
    if value.get("pid"):
        try:
            process = psutil.Process(value["pid"])
            live = (abs(process.create_time() - value["created"]) < 0.001
                    and str(Path(__file__).resolve()).lower() in
                    [part.lower() for part in process.cmdline()])
        except psutil.Error:
            pass
    value["running"] = live
    if not live:
        value["phase"] = "failed" if value.get("error") else "stopped"
        value["local_ready"] = False
        value["tunnel_ready"] = False
        value["context_ready"] = False
    value["installed"] = (RUNTIME / "release.json").exists()
    value["version"] = "0.5.0"
    value["project"] = str(PROJECT)
    value["account"] = "Codex1"
    value["tunnel_configured"] = (state / "tunnel.json").exists()
    value["tunnel_id"] = read_json(state / "tunnel.json", {}).get("tunnel_id", "")
    preference = read_json(state / "startup.json")
    value["resume_on_launch"] = (preference.get("enabled") is True if preference is not None
                                 else value["tunnel_configured"])
    proof = read_json(state / "chat-verification.json", {})
    value["chat_verified"] = bool(value["tunnel_id"]
        and proof.get("tunnel_id") == value["tunnel_id"]
        and proof.get("project") == str(PROJECT)
        and proof.get("marker_matches") is True
        and proof.get("openai_read_files_success") is True)
    return value


class Mcp:
    def __init__(self, url: str, token: str):
        self.url = url
        self.token = token
        self.session = None
        self.protocol = None
        self.identifier = 0
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def call(self, method: str, params=None, notify=False):
        self.identifier += 1
        payload = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            payload["params"] = params
        if not notify:
            payload["id"] = self.identifier
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   "Authorization": "Bearer " + self.token}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        if self.protocol:
            headers["MCP-Protocol-Version"] = self.protocol
        request = urllib.request.Request(self.url, json.dumps(payload).encode(), headers)
        try:
            with self.opener.open(request, timeout=15) as response:
                self.session = response.headers.get("Mcp-Session-Id", self.session)
                body = response.read().decode("utf-8")
        except urllib.error.HTTPError as error:
            detail = redact(error.read(1500).decode("utf-8", errors="replace"))
            raise RuntimeError(f"本地 MCP HTTP {error.code}: {detail}") from error
        if notify or not body:
            return None
        if body.lstrip().startswith("{"):
            envelope = json.loads(body)
        else:
            messages = [json.loads(line[5:].strip()) for line in body.splitlines() if line.startswith("data:")]
            envelope = next(item for item in messages if item.get("id") == self.identifier)
        if "error" in envelope:
            raise RuntimeError("本地 MCP 请求失败：" + str(envelope["error"]))
        return envelope.get("result")

    def initialize(self):
        result = self.call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                           "clientInfo": {"name": "snowflake-local-probe", "version": "1"}})
        self.protocol = result["protocolVersion"]
        self.call("notifications/initialized", notify=True)
        return result

    def tool(self, name, arguments):
        return self.call("tools/call", {"name": "call_runtime_tool",
                         "arguments": {"tool": name, "arguments": arguments}})


def local_mcp(state: Path, url=None):
    connection = read_json(state / "connection.json")
    if not connection:
        raise RuntimeError("本地项目尚未登记。")
    token = Path(connection["user_token_file"]).read_text(encoding="utf-8-sig").strip()
    mcp = Mcp(url or connection["mcp_url"], token)
    mcp.initialize()
    return mcp


def save_tunnel(state: Path, data):
    tunnel_id = str(data.get("tunnel_id", "")).strip()
    api_key = str(data.get("api_key", "")).strip()
    if not re.fullmatch(r"tunnel_[A-Za-z0-9_-]{8,}", tunnel_id):
        raise RuntimeError("请填写官方页面提供的 tunnel_ 开头的隧道编号。")
    if not api_key.startswith("sk-") or len(api_key) < 24:
        raise RuntimeError("请填写具有 Tunnels Read 和 Use 权限的运行密钥。")
    protected_directory(state)
    atomic_json(state / "tunnel.json", {"tunnel_id": tunnel_id,
                "protected_key": base64.b64encode(protect(api_key.encode())).decode("ascii")})
    (state / "pending-tunnel.json").unlink(missing_ok=True)
    return {"saved": True, "tunnel_id": tunnel_id}


def start(state: Path):
    current = status(state)
    protected_directory(state)
    atomic_json(state / "startup.json", {"enabled": True})
    current["resume_on_launch"] = True
    if current["running"]:
        return reconnect(state) if current["tunnel_configured"] and current.get("phase") in (
            "tunnel_failed", "tunnel_reconnecting") else current
    if not installed(RUNTIME):
        raise RuntimeError("请先安装并校验 WebCodex 运行组件。")
    if current["status_unreadable"]:
        (state / "status.json").replace(state / "status.corrupt")
    identifier = str(uuid.uuid4())
    with (state / "supervisor.log").open("ab") as log:
        subprocess.Popen([sys.executable, "-X", "utf8", str(Path(__file__).resolve()), "serve",
                          "--state-dir", str(state), "--instance", identifier],
                         stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                         creationflags=NO_WINDOW, close_fds=True)
    for _ in range(120):
        value = status(state)
        if value.get("instance") == identifier and (value.get("local_ready") or value.get("error")):
            return value
        time.sleep(0.5)
    raise RuntimeError("本地接入服务仍未就绪，请检查连接状态。")


def restore(state: Path):
    current = status(state)
    return start(state) if current["resume_on_launch"] else current


def reconnect(state: Path):
    current = status(state)
    if current["running"] and current["tunnel_configured"]:
        identifier = str(uuid.UUID(current["instance"]))
        (state / ("reconnect-" + identifier)).write_text("reconnect", encoding="ascii")
    return current


def stop(state: Path):
    current = status(state)
    protected_directory(state)
    atomic_json(state / "startup.json", {"enabled": False})
    current["resume_on_launch"] = False
    if not current["running"]:
        return current
    identifier = str(uuid.UUID(current["instance"]))
    (state / ("stop-" + identifier)).write_text("stop", encoding="ascii")
    for _ in range(60):
        value = status(state)
        if not value["running"]:
            return value
        time.sleep(0.25)
    raise RuntimeError("接入服务尚未完成退出，请稍后读取状态。")


def serve(state: Path, identifier: str):
    protected_directory(state)
    lock = (state / "manager.lock").open("a+b")
    lock.seek(0)
    if lock.read(1) == b"":
        lock.write(b"0"); lock.flush()
    lock.seek(0)
    try:
        msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
    except OSError:
        return
    job = Job()
    processes = []
    logs = []
    tunnel_recovery = None
    context_proxy = None
    process = psutil.Process()
    value = {"pid": process.pid, "created": process.create_time(), "instance": identifier,
             "phase": "starting", "local_ready": False, "tunnel_ready": False, "error": ""}
    stop_file = state / ("stop-" + identifier)

    def publish():
        atomic_json(state / "status.json", value)

    def launch(arguments, name, env):
        output = (state / (name + ".log")).open("wb")
        logs.append(output)
        child = job.launch_suspended(arguments, stdin=subprocess.PIPE, stdout=output,
                                     stderr=output, env=env, cwd=PROJECT)
        processes.append(child)
        resume(child.pid)
        return child

    try:
        publish()
        configuration = read_json(state / "server.json")
        env_file = state / "server.env"
        if not configuration:
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                port = reservation.getsockname()[1]
            cli(["server", "init", "--listen", f"127.0.0.1:{port}", "--data-dir", str(state / "data"),
                 "--env-file", str(env_file), "--json"])
            configuration = {"url": f"http://127.0.0.1:{port}"}
            atomic_json(state / "server.json", configuration)
        if not configuration.get("upstream_url"):
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                native_port = reservation.getsockname()[1]
            configuration["upstream_url"] = f"http://127.0.0.1:{native_port}"
            atomic_json(state / "server.json", configuration)
        native_url = configuration["upstream_url"]
        native_env_file = state / "native-server.env"
        native_text, replacements = re.subn(r"(?m)^WEBCODEX_ADDR=.*$", "WEBCODEX_ADDR=" +
            urlsplit(native_url).netloc, env_file.read_text(encoding="utf-8-sig"))
        if replacements != 1:
            raise RuntimeError("本地服务地址配置不完整。")
        native_env_file.write_text(native_text, encoding="utf-8")
        environment = os.environ.copy()
        environment["WEBCODEX_ENV_FILE"] = str(native_env_file)
        environment["NO_PROXY"] = environment.get("NO_PROXY", "") + ",localhost,127.0.0.1,::1"
        environment["no_proxy"] = environment["NO_PROXY"]
        environment["RUST_LOG"] = "warn"
        environment["PYTHONUTF8"] = "1"
        environment["PYTHONIOENCODING"] = "utf-8"
        environment["CODEX_HOME"] = str(Path.home() / ".codex1")
        environment.pop("CODEX_THREAD_ID", None)
        server = launch([str(RUNTIME / "webcodex-server.exe")], "server", environment)
        direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        for _ in range(80):
            if server.poll() is not None:
                raise RuntimeError("WebCodex 本地服务启动失败，请查看 server.log。")
            try:
                with direct.open(native_url + "/health", timeout=1):
                    break
            except urllib.error.HTTPError:
                break  # HTTP routing is ready; authenticated enrollment follows.
            except OSError:
                time.sleep(0.2)
        else:
            raise RuntimeError("WebCodex 本地服务未响应。")
        connection = read_json(state / "connection.json")
        if not connection:
            pairing = cli(["pairing", "create", "--server-url", native_url,
                           "--no-system-proxy", "--env-file", str(env_file), "--username", "codex1", "--json"])
            code = pairing.get("pairing_code") or pairing.get("code")
            if not code:
                raise RuntimeError("本地项目配对未返回登录码。")
            connection = cli(["login", native_url, "--code-stdin", "--no-system-proxy",
                              "--dir", str(state / "client"), "--allowed-root", str(PROJECT),
                              "--project", str(PROJECT), "--json"], stdin=code + "\n")
        connection["mcp_url"] = configuration["url"] + "/mcp"
        atomic_json(state / "connection.json", connection)
        local_context = LocalContext(PROJECT, state)
        local_context.configure_runner(Path(connection["runner_config"]))
        runner_config = Path(connection["runner_config"])
        runner_text, replacements = re.subn(r"(?m)^server_url\s*=.*$", "server_url = " + json.dumps(native_url),
                                            runner_config.read_text(encoding="utf-8-sig"))
        if replacements != 1:
            raise RuntimeError("本地执行进程的服务地址配置不完整。")
        runner_config.write_text(runner_text, encoding="utf-8")
        # Keep the Tunnel's original fixed MCP address and credential binding.
        # Native restart receipts must never be discarded to change a target.
        context_proxy = ContextProxy(native_url + "/mcp", local_context, urlsplit(configuration["url"]).port)
        context_proxy.start()
        atomic_json(state / "context-proxy.json", {"port": context_proxy.server.server_port, "url": context_proxy.url})
        runner = launch([str(RUNTIME / "webcodex-runner.exe"), "--config", connection["runner_config"],
                         "--stop-on-stdin-eof"], "runner", environment)
        last_error = None
        for _ in range(40):
            try:
                mcp = local_mcp(state, native_url + "/mcp")
                projects = mcp.tool("list_projects", {})
                output = runtime_output(projects)
                if not any(item.get("connected") and
                           project_path_matches(item["path"]) for item in output.get("projects", [])):
                    raise RuntimeError("项目尚未就绪。")
                value["local_ready"] = True
                break
            except (OSError, RuntimeError) as error:
                last_error = error
                if runner.poll() is not None:
                    raise RuntimeError("本地执行进程启动失败，请查看 runner.log。")
                time.sleep(0.3)
        else:
            raise RuntimeError(f"本地 MCP 项目验证未通过：{last_error}")
        value["phase"] = "local_ready"
        value["url"] = connection["mcp_url"]
        tunnel_file = env_file
        value["context_ready"] = True
        value["automatic_hooks"] = False
        value["context_url"] = context_proxy.url
        value["context_rules"] = len(local_context.rules())
        value["context_prompts"] = len(local_context.prompts())
        value["context_skills_configured"] = True
        publish()

        def launch_tunnel(proxy):
            secret = read_json(state / "tunnel.json")
            tunnel_env = tunnel_environment(environment, proxy_override=proxy)
            tunnel_env["WEBCODEX_ENV_FILE"] = str(tunnel_file)
            tunnel_env["CONTROL_PLANE_TUNNEL_ID"] = secret["tunnel_id"]
            tunnel_env["CONTROL_PLANE_API_KEY"] = protect(base64.b64decode(secret["protected_key"]), True).decode()
            child = job.launch_suspended([str(RUNTIME / "webcodex.exe"), "server", "tunnel", "--provider", "openai",
                       "--env-file", str(tunnel_file), "--json", "--stop-on-stdin-eof"],
                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                       encoding="utf-8", env=tunnel_env, cwd=PROJECT)
            resume(child.pid)
            return child

        reconnect_file = state / ("reconnect-" + identifier)
        tunnel_recovery = TunnelRecovery(state, launch_tunnel, request=reconnect_file)

        while not stop_file.exists():
            if server.poll() is not None or runner.poll() is not None:
                raise RuntimeError("本地服务或执行进程已退出。")
            changed = tunnel_recovery.tick()
            if changed:
                value.update(changed)
                publish()
            time.sleep(0.5)
        value["phase"] = "stopped"
        value["error"] = ""
    except Exception as error:
        value["phase"] = "failed"
        value["error"] = redact(str(error))[:700]
    finally:
        if tunnel_recovery:
            try:
                tunnel_recovery.close()
            except (OSError, RuntimeError, subprocess.TimeoutExpired):
                value["error"] = "接入线路正在退出，剩余进程将随接入服务回收。"
        for child in reversed(processes):
            if child.stdin and not child.stdin.closed:
                child.stdin.close()
        if context_proxy:
            context_proxy.close()
        job.close()
        for child in processes:
            child.wait(timeout=10)
        for log in logs:
            log.close()
        value["local_ready"] = False
        value["tunnel_ready"] = False
        publish()
        stop_file.unlink(missing_ok=True)
        lock.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("start", "restore", "stop", "status", "reconnect", "save-tunnel", "serve", "verify"))
    parser.add_argument("--state-dir", type=Path, default=DEFAULT_STATE)
    parser.add_argument("--instance")
    args = parser.parse_args()
    state = args.state_dir.resolve()
    if args.command == "serve":
        serve(state, str(uuid.UUID(args.instance)))
        return
    if args.command == "start":
        result = start(state)
    elif args.command == "restore":
        result = restore(state)
    elif args.command == "stop":
        result = stop(state)
    elif args.command == "reconnect":
        result = reconnect(state)
    elif args.command == "save-tunnel":
        result = save_tunnel(state, json.load(sys.stdin))
    elif args.command == "verify":
        mcp = local_mcp(state)
        tools = mcp.call("tools/list")
        projects = mcp.tool("list_projects", {})
        runtime_output(projects)
        result = {"local_verified": True, "tools": [tool["name"] for tool in tools["tools"]],
                  "projects": projects,
                  "chat_verified": False}
    else:
        result = status(state)
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(json.dumps({"error": redact(str(error))}, ensure_ascii=False))
        sys.exit(1)
