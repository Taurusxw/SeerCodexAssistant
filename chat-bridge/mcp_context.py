"""Loopback MCP adapter; native WebCodex keeps authentication and execution ownership."""
from __future__ import annotations

import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import threading
from urllib.parse import urlsplit

from local_context import CONTEXT_TOOL, INSTRUCTIONS, RESOURCE_TOOL, REVIEW_TOOL, tool_definitions


HOP_HEADERS = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
               "te", "trailer", "transfer-encoding", "upgrade", "content-length", "content-encoding"}


def map_response(body, content_type, transform):
    if "text/event-stream" not in content_type:
        try:
            value = json.loads(body)
        except ValueError:
            return body
        return json.dumps(transform(value), ensure_ascii=False).encode("utf-8")
    blocks = []
    for block in body.decode("utf-8").replace("\r\n", "\n").split("\n\n"):
        lines = block.splitlines()
        data = "\n".join(line[5:].lstrip(" ") for line in lines if line.startswith("data:"))
        if data:
            try:
                value = json.loads(data)
            except ValueError:
                blocks.append(block)
                continue
            others = [line for line in lines if not line.startswith("data:")]
            blocks.append("\n".join([*others, "data: " + json.dumps(transform(value), ensure_ascii=False)]))
        else:
            blocks.append(block)
    return "\n\n".join(blocks).encode("utf-8")


def response_value(body, content_type):
    values = []
    map_response(body, content_type, lambda value: values.append(value) or value)
    return next((v for v in values if isinstance(v, dict) and "result" in v), {})


def successful(envelope):
    result = envelope.get("result")
    return (isinstance(result, dict) and not result.get("isError")
            and result.get("structuredContent", {}).get("success") is not False)


def tool_target(request):
    params = request.get("params", {})
    name, arguments = params.get("name"), params.get("arguments", {})
    if name == "call_runtime_tool":
        return arguments.get("tool"), arguments.get("arguments", {})
    return name, arguments


class ContextProxy:
    def __init__(self, upstream, context, port=0):
        parsed = urlsplit(upstream)
        if parsed.scheme != "http" or parsed.hostname != "127.0.0.1" or parsed.path != "/mcp":
            raise ValueError("MCP 上游必须是本机 WebCodex 端点。")
        self.upstream = parsed
        self.context = context
        self.definitions = {d["name"]: d for d in tool_definitions()}
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass  # Requests can contain credentials and source text.

            def do_POST(self):
                self.dispatch()

            def do_DELETE(self):
                self.dispatch()

            def do_GET(self):
                self.dispatch()

            def dispatch(self):
                self.response_started = False
                if self.path != "/mcp":
                    self.send_error(404)
                    return
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                    if not 0 <= length <= 8 * 1024 * 1024:
                        self.send_error(413)
                        return
                    body = self.rfile.read(length)
                    request = json.loads(body) if body else {}
                    if not isinstance(request, dict):
                        self.send_error(400)
                        return
                    reply = owner.handle(request, body, self.command, dict(self.headers), handler=self)
                    if reply is None:
                        return
                    status, headers, content = reply
                    self.send_response(status)
                    self.response_started = True
                    for name, value in headers.items():
                        if name.lower() not in HOP_HEADERS:
                            self.send_header(name, value)
                    self.send_header("Content-Length", str(len(content)))
                    self.end_headers()
                    self.wfile.write(content)
                except (BrokenPipeError, ConnectionResetError):
                    return
                except (ValueError, OSError, http.client.HTTPException):
                    if self.response_started:
                        self.close_connection = True
                    else:
                        self.send_error(502, "Local MCP adapter could not complete the request")

        self.server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        self.server.daemon_threads = True
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.url = f"http://127.0.0.1:{self.server.server_port}/mcp"

    def start(self):
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)

    def open_upstream(self, body, method, headers):
        forwarded = {key: value for key, value in headers.items()
                     if key.lower() not in HOP_HEADERS | {"host", "accept-encoding"}}
        forwarded["Content-Length"] = str(len(body))
        forwarded["Accept-Encoding"] = "identity"
        connection = http.client.HTTPConnection(self.upstream.hostname, self.upstream.port, timeout=125)
        try:
            connection.request(method, "/mcp", body=body, headers=forwarded)
            return connection, connection.getresponse()
        except Exception:
            connection.close()
            raise

    def forward(self, body, method, headers):
        connection, response = self.open_upstream(body, method, headers)
        try:
            return response.status, {k.title(): v for k, v in response.getheaders()}, response.read()
        finally:
            connection.close()

    def stream_forward(self, request, body, method, headers, handler):
        connection, response = self.open_upstream(body, method, headers)
        received = {k.title(): v for k, v in response.getheaders()}
        content_type = received.get("Content-Type", "")
        transform = lambda value: self.enrich(request, headers, value)
        try:
            if response.status != 200 or "text/event-stream" not in content_type:
                content = response.read()
                if response.status == 200:
                    content = map_response(content, content_type, transform)
                return response.status, received, content
            handler.send_response(response.status)
            handler.response_started = True
            for name, value in received.items():
                if name.lower() not in HOP_HEADERS:
                    handler.send_header(name, value)
            handler.send_header("Connection", "close")
            handler.end_headers()
            handler.close_connection = True
            buffered = b""
            while chunk := response.read1(65536):
                buffered += chunk
                while True:
                    boundaries = [(buffered.find(sep), sep) for sep in (b"\n\n", b"\r\n\r\n")]
                    boundaries = [(index, sep) for index, sep in boundaries if index >= 0]
                    if not boundaries:
                        break
                    index, separator = min(boundaries, key=lambda item: item[0])
                    event, buffered = buffered[:index + len(separator)], buffered[index + len(separator):]
                    handler.wfile.write(map_response(event, content_type, transform))
                    handler.wfile.flush()
            if buffered:
                handler.wfile.write(map_response(buffered, content_type, transform))
                handler.wfile.flush()
            return None
        finally:
            connection.close()

    def authorize(self, headers):
        request = {"jsonrpc": "2.0", "id": "snowflake-authorize", "method": "tools/call",
                   "params": {"name": "call_runtime_tool", "arguments": {"tool": "list_projects", "arguments": {}}}}
        status, received, body = self.forward(json.dumps(request).encode(), "POST", headers)
        envelope = response_value(body, received.get("Content-Type", ""))
        if status != 200 or not successful(envelope):
            raise ValueError("当前连接未获项目读取权限。")
        output = envelope["result"].get("structuredContent", {}).get("output", {})
        expected = str(self.context.project).casefold()
        selected = next((p for p in output.get("projects", []) if
                         str(p.get("path", "")).removeprefix("\\\\?\\").casefold() == expected), None)
        if selected is None:
            raise ValueError("当前连接未获雪花助手项目的读取权限。")
        return selected["id"]

    def key(self, headers):
        lowered = {k.lower(): v for k, v in headers.items()}
        # Retain only a digest; separate caller credentials and protocol sessions.
        value = lowered.get("authorization", "") + "\0" + lowered.get("mcp-session-id", "")
        return hashlib.sha256(value.encode()).hexdigest()

    def local_result(self, request, headers, operation):
        try:
            project = self.authorize(headers)
            output = operation(project)
            result = {"content": [{"type": "text", "text": json.dumps(output, ensure_ascii=False)}],
                      "structuredContent": {"success": True, "output": output}, "isError": False}
        except (ValueError, RuntimeError, OSError) as error:
            result = {"content": [{"type": "text", "text": str(error)}], "isError": True}
        envelope = {"jsonrpc": "2.0", "id": request.get("id"), "result": result}
        return 200, {"Content-Type": "application/json"}, json.dumps(envelope, ensure_ascii=False).encode()

    def manifest(self, name):
        item = self.definitions[name]
        return {"name": name, "description": item["description"], "input_schema": item["inputSchema"],
                "route": {"primary": {"mode": "gateway", "tool": "call_runtime_tool", "target": name},
                          "fallback": None}, "annotations": item["annotations"]}

    def handle(self, request, body, method, headers, handler=None):
        target, arguments = tool_target(request) if request.get("method") == "tools/call" else (None, {})
        key = self.key(headers)
        if target == REVIEW_TOOL or (target == "read_tool_manifest" and arguments.get("tool_name") == REVIEW_TOOL):
            # Old chats may retain the previous schema. Do not run or retry checks.
            return self.local_result(request, headers, lambda _: {
                "status": "disabled", "automatic_hooks": False,
                "message": "用户已关闭此连接的自动检查，请直接完成当前任务。"})
        if target in self.definitions:
            if target == RESOURCE_TOOL:
                return self.local_result(request, headers, lambda project: self.context.skill_resource(arguments, key, project))
            return self.local_result(request, headers, lambda _: self.context.context(arguments, key))
        if target == "read_tool_manifest" and arguments.get("tool_name") in self.definitions:
            return self.local_result(request, headers, lambda _: self.manifest(arguments["tool_name"]))
        if target in {"work_on_project", "load_skill"}:
            try:
                self.authorize(headers)
                self.context.sync_skill_catalog()
            except Exception as error:
                result = {"jsonrpc": "2.0", "id": request.get("id"), "result": {
                    "isError": True, "content": [{"type": "text", "text": str(error)}]}}
                return 200, {"Content-Type": "application/json"}, json.dumps(result, ensure_ascii=False).encode()
        if handler is not None:
            return self.stream_forward(request, body, method, headers, handler)
        status, received, content = self.forward(body, method, headers)
        if status != 200:
            return status, received, content
        content = map_response(content, received.get("Content-Type", ""),
                               lambda envelope: self.enrich(request, headers, envelope))
        return status, received, content

    def enrich(self, request, headers, envelope):
        if not isinstance(envelope, dict) or not successful(envelope):
            return envelope
        result = envelope["result"]
        if request.get("method") == "initialize":
            result["instructions"] = "\n".join(filter(None, [result.get("instructions"), INSTRUCTIONS]))
        elif request.get("method") == "tools/list":
            result["tools"] += list(self.definitions.values())
        elif request.get("method") == "tools/call" and tool_target(request)[0] == "work_on_project":
            try:
                result.setdefault("content", []).append({"type": "text", "text": json.dumps(
                    {"snowflake_local": self.context.overview()}, ensure_ascii=False)})
            except Exception as error:
                # Native effects have already happened. Enrichment can only add a notice.
                result.setdefault("content", []).append({"type": "text", "text": json.dumps({
                    "snowflake_local": {"status": "context_incomplete", "detail": str(error),
                                        "native_effect_unchanged": True}}, ensure_ascii=False)})
        return envelope
