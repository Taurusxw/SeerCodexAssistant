"""Recover the outbound tunnel without restarting local MCP jobs."""
from __future__ import annotations

import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import threading
import time

import psutil


def tunnel_event(value, event):
    name = event.get("event")
    if name == "ready" and event.get("provider") == "openai":
        value.update(tunnel_ready=True, phase="tunnel_ready", error="")
    elif name == "health":
        ready = event.get("tunnel_ready") is True and event.get("local_mcp_ready") is True
        value.update(tunnel_ready=ready, phase="tunnel_ready" if ready else "tunnel_starting")
        if ready:
            value["error"] = ""
    elif name == "failure":
        reason = event.get("reason_code", "unknown")
        message = ("无法连接 OpenAI 隧道服务。" if reason == "tunnel_control_plane_unreachable"
                   else "官方隧道连接失败。")
        value.update(tunnel_ready=False, phase="tunnel_failed", error=f"{message}（{reason}）")


class TunnelRecovery:
    """Own one tunnel generation and a proxy independent of the Codex1 window."""

    def __init__(self, state: Path, spawn, *, request: Path, profile=None):
        self.directory = state
        self.spawn = spawn
        self.request = request
        self.profile = profile or Path.home() / ".codex1" / "codex1-runtime.json"
        self.child = None
        self.reader = None
        self.events = queue.Queue()
        self.proxy = None
        self.proxy_created = None
        self.signature = None
        self.route = None
        self.attempt = 0
        self.next_attempt = 0.0
        self.blocked = False
        self.unready_since = None
        self.failure = None
        self.closed = False
        self.value = {"tunnel_ready": False, "phase": "local_ready", "error": "",
                      "tunnel_attempt": 0, "tunnel_pid": None, "tunnel_proxy_owned": False}

    def _network(self, action, *arguments):
        script = Path(__file__).resolve().parent.parent / "proxy" / "runtime.py"
        result = subprocess.run([sys.executable, "-X", "utf8", "-B", str(script), action,
            *arguments, "--state-root", str(self.directory / "network")], capture_output=True,
            encoding="utf-8", timeout=25, creationflags=subprocess.CREATE_NO_WINDOW)
        try:
            reply = json.loads(result.stdout)
        except ValueError:
            raise RuntimeError("Chat 接入的独立线路未返回有效状态。") from None
        if result.returncode or reply.get("Status") == "failed":
            raise RuntimeError("Chat 接入的独立线路暂不可用。")
        return reply

    def _proxy_alive(self):
        if not self.proxy:
            return True
        try:
            owner = psutil.Process(self.proxy["SupervisorPid"])
            return owner.is_running() and abs(owner.create_time() - self.proxy_created) < 0.001
        except psutil.NoSuchProcess:
            return False
        except psutil.Error:
            return True  # Unknown ownership must still go through the normal stop path.

    def _close_proxy(self):
        if self.proxy:
            if self._proxy_alive():
                self._network("stop", "--session", self.proxy["SessionId"])
            self.proxy = None
            self.proxy_created = None
        self.value["tunnel_proxy_owned"] = False

    def _proxy_address(self, environment):
        if not environment:
            return None
        if self.proxy and not self._proxy_alive():
            self._close_proxy()
        if self.proxy is None:
            self.proxy = self._network("start", "--environment", environment,
                                       "--owner-pid", str(os.getpid()))
            self.proxy_created = psutil.Process(self.proxy["SupervisorPid"]).create_time()
        self.value.update(tunnel_proxy_owned=True, tunnel_environment=environment,
                          tunnel_proxy_port=self.proxy["Port"],
                          tunnel_proxy_supervisor_pid=self.proxy["SupervisorPid"],
                          tunnel_proxy_engine_pid=self.proxy.get("EnginePid"))
        return f"http://127.0.0.1:{self.proxy['Port']}"

    def _read(self, child):
        for line in child.stdout:
            try:
                event = json.loads(line)
                if isinstance(event, dict):
                    self.events.put((child.pid, event))
            except (ValueError, UnicodeError):
                pass

    def _drain(self):
        while not self.events.empty():
            pid, event = self.events.get()
            if self.child is None or pid != self.child.pid:
                continue
            tunnel_event(self.value, event)
            if event.get("event") == "failure":
                self.failure = event.get("reason_code", "unknown")
                self.blocked = self.failure != "tunnel_control_plane_unreachable"
                self.value["tunnel_last_failure"] = self.failure
            if self.value["tunnel_ready"]:
                self.attempt = 0
                self.blocked = False
                self.failure = None
                self.unready_since = None
                self.value.update(tunnel_attempt=0, tunnel_retry_at=None)
            elif self.unready_since is None:
                self.unready_since = time.monotonic()

    def _close_child(self):
        if self.child is None:
            return True
        if self.child.stdin and not self.child.stdin.closed:
            self.child.stdin.close()
        try:
            self.child.wait(timeout=10)
        except subprocess.TimeoutExpired:
            # Preserve the native shutdown fence. Never launch over an uncertain owner.
            self.value.update(tunnel_ready=False, phase="tunnel_failed",
                              error="原隧道进程尚未退出，正在等待它完成关闭。")
            return False
        if self.reader:
            self.reader.join(timeout=1)
        self._drain()
        if self.child.stdout:
            self.child.stdout.close()
        self.child = None
        self.reader = None
        self.value["tunnel_pid"] = None
        return True

    def _retry(self, reason):
        self.attempt += 1
        delay = min(60, 2 ** min(self.attempt, 6))
        self.next_attempt = time.monotonic() + delay
        self.value.update(tunnel_ready=False, phase="tunnel_reconnecting", error="",
                          tunnel_attempt=self.attempt, tunnel_last_failure=reason,
                          tunnel_retry_at=time.time() + delay)

    def _tick(self):
        selected = json.loads(self.profile.read_text(encoding="utf-8-sig")) if self.profile.exists() else {}
        if not isinstance(selected, dict):
            raise ValueError("Invalid route configuration")
        environment = selected.get("environment_id")
        # An independent route must not follow the other instance's ephemeral port.
        route = (environment, None if environment else tuple(selected.get(k) for k in
                 ("https_proxy", "http_proxy", "all_proxy", "no_proxy")))
        credentials = self.directory / "tunnel.json"
        revision = credentials.stat().st_mtime_ns if credentials.exists() else None
        signature = (revision, route)
        requested = self.request.exists()
        if signature != self.signature or requested:
            if not self._close_child():
                return
            if route != self.route:
                self._close_proxy()
            self.signature, self.route = signature, route
            self.request.unlink(missing_ok=True)
            self.attempt = 0
            self.next_attempt = 0
            self.blocked = False
            self.failure = None
            self.unready_since = None
            self.value.update(tunnel_ready=False, phase="tunnel_starting" if revision else "local_ready",
                              error="", tunnel_attempt=0)
        if not revision:
            return
        self._drain()
        if self.child is not None and self.child.poll() is not None:
            self._close_child()
            if self.failure and self.failure != "tunnel_control_plane_unreachable":
                self.blocked = True
            else:
                self._retry(self.failure or "tunnel_process_exited")
        proxy_lost = self.proxy is not None and not self._proxy_alive()
        if self.child is not None and (proxy_lost or (not self.blocked and
                self.unready_since is not None and time.monotonic() - self.unready_since >= 120)):
            if not self._close_child():
                return
            self._retry("tunnel_proxy_lost_or_startup_timeout")
        if proxy_lost and self.child is None:
            self._close_proxy()
            self.blocked = False
            if self.value["phase"] != "tunnel_reconnecting":
                self._retry("tunnel_proxy_lost")
        if self.child is not None or self.blocked or time.monotonic() < self.next_attempt:
            return
        try:
            proxy = self._proxy_address(environment)
        except (OSError, RuntimeError, ValueError, psutil.Error, subprocess.TimeoutExpired):
            self._retry("tunnel_proxy_unavailable")
            return
        try:
            self.child = self.spawn(proxy)
        except (OSError, RuntimeError, ValueError):
            self.blocked = True
            self.value.update(tunnel_ready=False, phase="tunnel_failed",
                              error="无法启动官方隧道，请核对本地运行组件和已保存的隧道配置。")
            return
        self.failure = None
        self.unready_since = time.monotonic()
        self.value.update(tunnel_ready=False, phase="tunnel_starting", error="",
                          tunnel_pid=self.child.pid)
        self.reader = threading.Thread(target=self._read, args=(self.child,), daemon=True)
        self.reader.start()

    def tick(self):
        if self.closed:
            return None
        previous = dict(self.value)
        try:
            self._tick()
        except (OSError, ValueError):
            self.signature = None
            self.blocked = True
            self.value.update(tunnel_ready=False, phase="tunnel_failed",
                              error="接入线路或隧道配置暂时无法读取，原配置已保留。")
        except (RuntimeError, psutil.Error, subprocess.TimeoutExpired):
            self._retry("tunnel_recovery_waiting")
        if self.value != previous:
            # Only lifecycle fields are recorded; credentials never enter this log.
            record = {k: v for k, v in self.value.items() if k != "error"}
            record["at"] = time.time()
            with (self.directory / "tunnel-recovery.jsonl").open("a", encoding="utf-8") as output:
                output.write(json.dumps(record, ensure_ascii=False) + "\n")
            return dict(self.value)
        return None

    def close(self):
        self.closed = True
        try:
            self._close_child()
        finally:
            self._close_proxy()
