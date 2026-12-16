"""Targeted Responses endpoint probes over the current session's HTTP CONNECT proxy."""

from __future__ import annotations

import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
from queue import Empty, Queue
import re
import ssl
from threading import Thread
import time
import tomllib


CHATGPT = ("chatgpt.com", "/backend-api/codex/responses")
OPENAI = ("api.openai.com", "/v1/responses")
WS_BETA = "responses_websockets=2026-02-06"
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
TIMEOUT = 7.0
MAX_PROFILE_BYTES = 1024 * 1024


def result(status: str, detail: str) -> dict:
    return {"Ok": status == "ok", "Status": status, "Detail": detail}


def header_value(value) -> str:
    return value if isinstance(value, str) and re.fullmatch(r"[!-~]+", value) else ""


def permits_official_credentials(profile: Path) -> bool:
    try:
        with (profile / "config.toml").open("rb") as stream:
            raw = stream.read(MAX_PROFILE_BYTES + 1)
        if len(raw) > MAX_PROFILE_BYTES:
            return False
        config = tomllib.loads(raw.decode("utf-8-sig"))
    except FileNotFoundError:
        return True
    except (OSError, ValueError):
        return False
    active = config.get("profile")
    profiles = config.get("profiles", {})
    selected = profiles.get(active, {}) if isinstance(active, str) and isinstance(profiles, dict) else {}
    if not isinstance(selected, dict):
        return False
    for settings in (config, selected):
        if (settings.get("model_provider") not in (None, "openai")
                or settings.get("openai_base_url") not in (None, "", "https://api.openai.com/v1", "https://api.openai.com/v1/")
                or settings.get("chatgpt_base_url") not in (None, "https://chatgpt.com/backend-api", "https://chatgpt.com/backend-api/")):
            return False
    return True


def official_route(profile: Path) -> tuple[tuple[str, str], dict]:
    auth_file = profile / "auth.json"
    try:
        if auth_file.resolve().parent != profile.resolve():
            return CHATGPT, {}
        with auth_file.open("rb") as stream:
            raw = stream.read(MAX_PROFILE_BYTES + 1)
        if len(raw) > MAX_PROFILE_BYTES:
            return CHATGPT, {}
        saved = json.loads(raw)
    except (OSError, ValueError, RuntimeError):
        return CHATGPT, {}
    if not isinstance(saved, dict):
        return CHATGPT, {}
    mode = saved.get("auth_mode")
    api_key = header_value(saved.get("OPENAI_API_KEY"))
    if mode == "apikey" or (mode is None and api_key):
        if not api_key or not permits_official_credentials(profile):
            return OPENAI, {}
        return OPENAI, {"Authorization": f"Bearer {api_key}"}
    tokens = saved.get("tokens")
    if mode not in (None, "chatgpt", "chatgptAuthTokens") or not isinstance(tokens, dict):
        return CHATGPT, {}
    access = header_value(tokens.get("access_token"))
    if not access or not permits_official_credentials(profile):
        return CHATGPT, {}
    headers = {"Authorization": f"Bearer {access}"}
    if account := header_value(tokens.get("account_id")):
        headers["ChatGPT-Account-Id"] = account
    return CHATGPT, headers


def check_https(response: http.client.HTTPResponse) -> dict:
    status = response.status
    if 200 <= status < 300 or status in (401, 405):
        return result("ok", f"官方模型端点可达（HTTP {status}，仅验证传输）。")
    return result("fail", f"官方模型端点返回 HTTP {status}。")


def check_websocket(response: http.client.HTTPResponse, connection: http.client.HTTPSConnection,
                    key: str, authenticated: bool) -> dict:
    if response.status == 401:
        message = "官方模型端点未接受当前登录。" if authenticated else "当前实例没有可用于本次探测的登录凭据。"
        return result("unavailable", f"{message}WebSocket 握手未验证（HTTP 401）。")
    if response.status != 101:
        return result("fail", f"WebSocket 握手返回 HTTP {response.status}。")
    digest = hashlib.sha1((key + WS_GUID).encode("ascii"), usedforsecurity=False).digest()
    expected = base64.b64encode(digest).decode("ascii")
    connection_tokens = response.getheader("Connection", "").lower().split(",")
    if (response.getheader("Upgrade", "").lower() != "websocket"
            or "upgrade" not in {value.strip() for value in connection_tokens}
            or response.getheader("Sec-WebSocket-Accept") != expected or connection.sock is None):
        return result("fail", "官方模型端点返回的 WebSocket 握手无效。")
    connection.sock.settimeout(0.25)
    try:
        frame = response.fp.peek(1)
    except TimeoutError:
        pass
    else:
        if not frame or frame[0] & 0x0F == 8:
            return result("fail", "WebSocket 握手后立即关闭。")
    if not authenticated:
        return result("unavailable", "WebSocket 握手通过，当前实例的登录未验证。")
    return result("ok", "官方模型端点的 WebSocket 握手通过。")


def probe(port: int, endpoint: tuple[str, str], context: ssl.SSLContext, auth: dict | None = None) -> dict:
    host, path = endpoint
    use_websocket = auth is not None
    headers = {"Host": host, "User-Agent": "SeerCodexAssistant/route-check", "originator": "codex_cli_rs"}
    if use_websocket:
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        headers.update(auth)
        headers.update({"Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Key": key,
                        "Sec-WebSocket-Version": "13", "OpenAI-Beta": WS_BETA})
    connection = http.client.HTTPSConnection("127.0.0.1", port, timeout=TIMEOUT, context=context)
    connection.set_tunnel(host, port=443)
    try:
        connection.request("GET" if use_websocket else "HEAD", path, headers=headers)
        with connection.getresponse() as response:
            if use_websocket:
                return check_websocket(response, connection, key, bool(auth))
            return check_https(response)
    except TimeoutError:
        return result("fail", "连接超时。")
    except ssl.SSLCertVerificationError:
        return result("fail", "官方模型端点的 TLS 证书未通过校验。")
    except ssl.SSLEOFError:
        return result("fail", "TLS 连接被提前关闭。")
    except ssl.SSLError:
        return result("fail", "TLS 连接失败。")
    except (OSError, http.client.HTTPException, ValueError):
        return result("fail", "无法通过当前代理连接官方模型端点。")
    finally:
        connection.close()


def model_transport(profile: Path, port: int) -> dict:
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError("本次线路的本机代理端口无效。")
    endpoint, auth = official_route(profile)
    context = ssl.create_default_context()
    checks = Queue()

    def run(name, auth_headers):
        checks.put((name, probe(port, endpoint, context, auth_headers)))

    # The runtime process exits after returning the result, including when a peer
    # trickles response headers beyond the total budget. Both probes start together.
    names = ("Http", "WebSocket")
    deadline = time.monotonic() + TIMEOUT + 0.5
    for name, auth_headers in zip(names, (None, auth)):
        Thread(target=run, args=(name, auth_headers), daemon=True).start()
    outcome = {}
    for _ in names:
        try:
            name, value = checks.get(timeout=max(0, deadline - time.monotonic()))
        except Empty:
            break
        outcome[name] = value
    return {name: outcome.get(name, result("fail", "连接超时。")) for name in names}
