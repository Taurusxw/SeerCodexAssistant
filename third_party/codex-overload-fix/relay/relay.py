#!/usr/bin/env python3
"""Local retry relay for Codex /responses.

Listens on http://127.0.0.1:<port> and forwards to
https://chatgpt.com/backend-api/codex, retrying when the upstream answers
with a server-overload ("Selected model is at capacity") response instead of
handing that failure straight to Codex.

Everything is byte-transparent: request bodies (including zstd-compressed
ones) and auth headers are forwarded untouched. Only the very start of the
SSE stream is inspected to decide whether the attempt succeeded.
"""

import argparse
import calendar
import email.utils
import gzip
import http.client
import json
import math
import os
import random
import re
import select
import socket
import ssl
import sys
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOP_BY_HOP = {
    "connection",
    "proxy-connection",
    "keep-alive",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
    "accept-encoding",
}

OVERLOAD_CODES = {
    "server_overloaded",      # response.failed / response.error
    "server_is_overloaded",   # bare {"type":"error"} event (observed on real traffic)
    "service_unavailable_error",
    "flex_unavailable",
    "queue_full",
}


def is_overload(err):
    code = (err.get("code") or "").lower()
    etype = (err.get("type") or "").lower()
    msg = (err.get("message") or "").lower()
    if code in {"insufficient_quota", "credit_balance_exhausted", "usage_not_included",
                "organization_spend_limit_exceeded", "project_spend_limit_exceeded",
                "invalid_api_key", "invalid_prompt", "rate_limit_exceeded", "slow_down"}:
        return False
    return (
        code in OVERLOAD_CODES
        or etype in OVERLOAD_CODES
        or (not code and "selected model is at capacity" in msg)
    )

LOG_LOCK = threading.Lock()
LOG_SIZE = [0]
LOG_MAX = 8 * 1024 * 1024


def log(msg):
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    with LOG_LOCK:
        print(line, flush=True)
        if ARGS.log:
            try:
                if LOG_SIZE[0] > LOG_MAX:
                    os.replace(ARGS.log, ARGS.log + ".1")
                    LOG_SIZE[0] = 0
                with open(ARGS.log, "a", encoding="utf-8") as f:
                    f.write(line + "\n")
                LOG_SIZE[0] += len(line) + 1
            except OSError:
                pass


ARGS = None
TRANSIENT_HTTP = {408, 500, 502, 503, 504}
GENERIC_BAD_REQUEST_RETRIES = 2
PERMANENT_CODES = {
    'insufficient_quota', 'credit_balance_exhausted', 'usage_not_included',
    'organization_spend_limit_exceeded', 'project_spend_limit_exceeded',
    'invalid_api_key', 'invalid_prompt', 'rate_limit_exceeded', 'slow_down',
}


def set_phase(client, phase):
    if client is not None:
        client._phase = phase
        client._phase_started = time.monotonic()


def transient_exception(exc):
    if isinstance(exc, ssl.SSLCertVerificationError):
        return False
    return isinstance(exc, (OSError, http.client.RemoteDisconnected,
                            http.client.IncompleteRead))


def network_failure(exc, phase, started, client=None, *, committed=False):
    """Log diagnostic fields, never arbitrary exception text or request content."""
    if client is not None and client._cancelled.is_set():
        return False
    retryable = transient_exception(exc)
    tunnel = re.match(r'^Tunnel connection failed:\s*(\d{3})\b', str(exc))
    if tunnel:
        retryable = int(tunnel[1]) in TRANSIENT_HTTP
    retryable = retryable and not committed
    fields = {
        'phase': phase, 'exception': type(exc).__name__,
        'errno': getattr(exc, 'errno', None), 'winerror': getattr(exc, 'winerror', None),
        'elapsed_s': round(time.monotonic() - started, 3), 'retryable': retryable,
        'target': f'{ARGS.upstream_host}:{ARGS.upstream_port}',
        'proxy': f'{ARGS.proxy[0]}:{ARGS.proxy[1]}' if ARGS.proxy else 'loopback-fixture',
        'committed': committed,
    }
    if client is not None:
        fields['attempt'] = getattr(client, '_attempt_no', 1)
        fields['phase_elapsed_s'] = round(time.monotonic() - client._phase_started, 3)
    if tunnel:
        fields['tunnel_status'] = int(tunnel[1])
    reason = getattr(exc, 'reason', None)
    if isinstance(reason, str) and re.fullmatch(r'[A-Z0-9_]+', reason):
        fields['tls_reason'] = reason
    if isinstance(exc, ssl.SSLCertVerificationError):
        fields['verify_code'] = getattr(exc, 'verify_code', None)
    ident = client.client_address[1] if client is not None else '-'
    log(f'[{ident}] network_failure {json.dumps(fields, ensure_ascii=True)}')
    return retryable


def request_timeout():
    return min(ARGS.timeout, ARGS.request_timeout)


def upstream_request_diagnostics(headers):
    """Keep a bounded server request reference, never error bodies or arbitrary headers."""
    for key, value in headers.items():
        if (key.lower() in ('x-oai-request-id', 'x-request-id')
                and re.fullmatch(r'[A-Za-z0-9_-]{1,128}', value)):
            return f' upstream_request_id={value}'
    return ''


def capacity_wait_limit():
    """Read only this instance's optional capacity wait cap; other retries keep Retry-After."""
    home = os.environ.get('CODEX_HOME')
    if not home:
        return None
    path = os.path.join(home, 'assistant-instance', 'capacity-retry.json')
    try:
        with open(path, encoding='utf-8-sig') as source:
            value = json.load(source).get('max_wait_seconds')
        if (isinstance(value, (int, float)) and not isinstance(value, bool)
                and math.isfinite(value) and value > 0):
            return float(value)
    except (OSError, ValueError, AttributeError):
        pass
    return None


def send_request(conn, method, path, headers, body, client):
    if not body:
        conn.request(method, path, body=body, headers=headers)
        return
    headers = dict(headers, **{'Content-Length': str(len(body))})

    def chunks():
        # Each send gets its own idle limit; a large progressing upload may take longer.
        for offset in range(0, len(body), 65536):
            if client is not None and client._cancelled.is_set():
                raise ConnectionAbortedError()
            set_phase(client, 'send_request')
            yield body[offset:offset+65536]

    conn.request(method, path, body=chunks(), headers=headers)


def set_stream_timeout(conn, resp):
    raw = getattr(getattr(resp, 'fp', None), 'raw', None)
    sock = conn.sock or getattr(raw, '_sock', None)
    if sock is not None and sock.fileno() >= 0:
        sock.settimeout(min(ARGS.timeout, ARGS.stream_idle_timeout))


def close_upstream(conn, resp=None):
    """Release response-owned sockets too; called only by the request thread."""
    try:
        if resp is not None:
            resp.close()
    finally:
        if conn is not None:
            conn.close()


def upstream_connection(timeout):
    host = ARGS.upstream_host
    port = ARGS.upstream_port
    if ARGS.proxy:
        phost, pport = ARGS.proxy
        conn = http.client.HTTPSConnection(phost, pport, timeout=timeout)
        conn.set_tunnel(host, port)
        return conn
    if ARGS.upstream_scheme == "http":
        return http.client.HTTPConnection(host, port, timeout=timeout)
    return http.client.HTTPSConnection(host, port, timeout=timeout)


def read_request_body(handler):
    te = (handler.headers.get("Transfer-Encoding") or "").lower()
    if "chunked" in te:
        chunks = []
        while True:
            line = handler.rfile.readline(65536)
            if not line:
                break
            size = int(line.split(b";")[0].strip() or b"0", 16)
            if size == 0:
                handler.rfile.readline(65536)
                break
            chunks.append(handler.rfile.read(size))
            handler.rfile.readline(65536)
        return b"".join(chunks)
    length = int(handler.headers.get("Content-Length") or 0)
    return handler.rfile.read(length) if length else b""


def forward_headers(handler):
    out = {}
    for k, v in handler.headers.items():
        if k.lower() in HOP_BY_HOP:
            continue
        out[k] = v
    out["Host"] = ARGS.upstream_host
    out["Accept-Encoding"] = "identity"
    return out


def classify_event(payload):
    """Return ('retry'|'commit'|None, info)."""
    try:
        evt = json.loads(payload)
    except (ValueError, TypeError):
        return None, None
    kind = evt.get("type")
    if kind == "response.failed":
        err = (evt.get("response") or {}).get("error") or {}
        code = err.get("code") or ""
        if is_overload(err):
            return "retry", code or "overload"
        return "commit", f"non-retryable failure {code}"
    if kind in (
        "response.output_text.delta",
        "response.reasoning_summary_text.delta",
        "response.reasoning_text.delta",
        "response.function_call_arguments.delta",
        "response.output_item.done",
        "response.completed",
        "response.incomplete",
    ):
        return "commit", kind
    if kind == "error":
        err = evt.get("error") or {}
        if is_overload(err):
            return "retry", f"error event overload: {(err.get('code') or err.get('type') or '')}"
        return "commit", "error event"
    return None, None


def attempt(path, headers, body, timeout, commit_by, client=None):
    """One upstream attempt.

    Returns (mode, status, resp_headers, prelude, conn, resp)
    mode in {"stream", "retry", "passthrough"}
    """
    started = time.monotonic()
    phase = 'connect'
    set_phase(client, phase)
    conn = upstream_connection(min(timeout, ARGS.connect_timeout))
    resp = None
    if client is not None:
        client._active_connection = conn
        client._active_response = None
    try:
        conn.connect()
        if client is not None and client._cancelled.is_set():
            close_upstream(conn, resp)
            return "passthrough", 499, {}, b"", None, "cancelled"
        conn.sock.settimeout(request_timeout())
        phase = 'send_request'
        set_phase(client, phase)
        send_request(conn, 'POST', path, headers, body, client)
        phase = 'response_headers'
        set_phase(client, phase)
        resp = conn.getresponse()
        if client is not None:
            client._active_response = resp
    except Exception as exc:  # noqa: BLE001 - classify transport failures explicitly
        close_upstream(conn, resp)
        retryable = network_failure(exc, phase, started, client)
        return ("retry" if retryable else "passthrough"), 502, {"Content-Type": "text/plain"}, b"relay: upstream connection failed\n", None, "network:connection"

    if resp.status != 200:
        data = b""
        set_phase(client, 'error_body')
        try:
            data = resp.read()
        except Exception as exc:  # noqa: BLE001
            network_failure(exc, 'error_body', started, client)
        response_headers = dict(resp.getheaders())
        close_upstream(conn, resp)
        status = resp.status
        document = None
        try:
            document = json.loads(data)
            error = document.get("error") or {}
        except (ValueError, AttributeError):
            error = {}
        if not isinstance(error, dict):
            error = {}
        # This opaque response gives no permanent validation reason. Retry it only
        # within the request's small independent allowance, preserving every byte.
        if (status == 400 and document == {'detail': 'Bad Request'}
                and path.split('?', 1)[0].endswith('/responses')):
            return "retry", status, response_headers, data, None, "network:generic_bad_request"
        if status in (429, 500, 502, 503, 504) and is_overload(error):
            return "retry", status, response_headers, data, None, f"http {status}"
        if status in TRANSIENT_HTTP and error.get('code') not in PERMANENT_CODES:
            ident = client.client_address[1] if client is not None else '-'
            log(f'[{ident}] upstream_http_failure status={status} elapsed_s={time.monotonic()-started:.3f}'
                f'{upstream_request_diagnostics(response_headers)}')
            return "retry", status, response_headers, data, None, f"network:http_{status}"
        return "passthrough", status, response_headers, data, None, ""

    prelude = bytearray()
    buf = b""
    event_lines = []
    seen = 0
    set_phase(client, 'stream_head')
    while True:
        try:
            chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
        except Exception as exc:  # noqa: BLE001
            close_upstream(conn, resp)
            retryable = network_failure(exc, 'stream_head', started, client)
            return ("retry" if retryable else "passthrough"), 502, {"Content-Type": "text/plain"}, b"relay: upstream stream failed\n", None, "network:stream_head"
        if not chunk:
            close_upstream(conn, resp)
            network_failure(http.client.RemoteDisconnected(), 'stream_head', started, client)
            return "retry", 502, {}, b"relay: upstream ended before output\n", None, "network:early_eof"
        set_phase(client, 'stream_head')
        prelude.extend(chunk)
        buf += chunk
        # Only need the head of the stream to make the call.
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            line = line.rstrip(b"\r")
            if line.startswith(b"data:"):
                event_lines.append(line[5:].lstrip(b" "))
                continue
            if line or not event_lines:
                continue
            payload = b"\n".join(event_lines)
            event_lines.clear()
            if not payload or payload == b"[DONE]":
                continue
            seen += 1
            if seen <= 12:
                try:
                    _ev = json.loads(payload)
                    _t = _ev.get("type")
                except (ValueError, TypeError):
                    _ev, _t = {}, "?"
                _served = (_ev.get("response") or {}).get("model") if _ev else None
                _tag = f"[served={_served}] " if _served else ""
                log(f"  evt#{seen} {_t} {_tag}")
            verdict, info = classify_event(payload)
            if verdict == "retry":
                close_upstream(conn, resp)
                advice = dict(resp.getheaders())
                try:
                    event = json.loads(payload)
                    event_error = (event.get("response") or {}).get("error") or event.get("error") or {}
                    for key, value in (event_error.get("headers") or {}).items():
                        if key.lower() == "retry-after":
                            advice["Retry-After"] = str(value)
                except (ValueError, AttributeError):
                    pass
                return "retry", 200, advice, bytes(prelude), None, info or "overload"
            if verdict == "commit":
                return "stream", 200, dict(resp.getheaders()), bytes(prelude), conn, resp
        if len(prelude) > 262144:
            # Nothing conclusive after 256 KiB - assume it is a real stream.
            return "stream", 200, dict(resp.getheaders()), bytes(prelude), conn, resp
        if time.time() >= commit_by:
            # Held the head back long enough; stop delaying the client.
            return "stream", 200, dict(resp.getheaders()), bytes(prelude), conn, resp


def analyze(handler, body):
    """One-line size breakdown of a /responses body. Sizes only, no content."""
    if len(body) > 64 << 20:
        return f" | analyze-skipped({len(body)}B too large)"
    enc = (handler.headers.get("Content-Encoding") or "").lower()
    try:
        if enc in ("", "identity"):
            raw = body
        elif enc == "gzip":
            raw = gzip.decompress(body)
        elif enc == "deflate":
            raw = zlib.decompress(body)
        elif enc == "zstd":
            try:
                from compression import zstd
            except ImportError:
                try:
                    import zstandard
                except ImportError:
                    # Body inspection is optional; compressed bytes still pass through.
                    return " enc=zstd analysis-skipped(decoder-unavailable)"
                raw = zstandard.ZstdDecompressor().decompress(body, max_output_size=64 << 20)
            else:
                raw = zstd.decompress(body)
        else:
            return f" enc={enc} analysis-skipped"
        doc = json.loads(raw)
        parts = []
        if doc.get("model"):
            parts.append(f"model={doc['model']}")
        _r = doc.get("reasoning") or {}
        if isinstance(_r, dict) and _r.get("effort"):
            parts.append(f"effort={_r['effort']}")
        if doc.get("service_tier"):
            parts.append(f"tier={doc['service_tier']}")
        if isinstance(doc.get("instructions"), str):
            parts.append(f"instructions={len(doc['instructions'])}c")
        tools = doc.get("tools") or []
        if tools:
            tb = len(json.dumps(tools, ensure_ascii=False).encode())
            parts.append(f"tools={tb}B/{len(tools)}")
        items = doc.get("input") or []
        if isinstance(items, list):
            by = {}
            for it in items:
                role = it.get("type") or "?"
                if role == "message":
                    role = "msg:" + (it.get("role") or "?")
                b = len(json.dumps(it, ensure_ascii=False).encode())
                by[role] = by.get(role, 0) + b
            top = ",".join(f"{k}={v}" for k, v in sorted(by.items(), key=lambda kv: -kv[1])[:4])
            parts.append(f"input={len(json.dumps(items, ensure_ascii=False).encode())}B/{len(items)}it({top})")
        if doc.get("prompt_cache_key"):
            parts.append("cache_key=yes")
        return " | " + (" ".join(parts) if parts else "empty")
    except Exception as exc:  # noqa: BLE001 - optional diagnostics cannot block forwarding
        return f" analyze-failed({exc.__class__.__name__})"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # silence default stderr logging
        pass

    def _proxy(self):
        self._cancelled = threading.Event()
        self._monitor_stop = threading.Event()
        self._active_connection = None
        self._active_response = None
        self._attempt_no = 0
        set_phase(self, 'read_request')

        def monitor():
            while not self._monitor_stop.wait(0.1):
                if not self._client_gone():
                    continue
                self._cancelled.set()
                log(f'[{self.client_address[1]}] client_cancelled phase={self._phase} '
                    f'phase_elapsed_s={time.monotonic()-self._phase_started:.3f}')
                connection = self._active_connection
                response = self._active_response
                raw = getattr(getattr(response, 'fp', None), 'raw', None)
                for active_socket in (getattr(connection, 'sock', None), getattr(raw, '_sock', None)):
                    if active_socket is not None:
                        try:
                            active_socket.shutdown(socket.SHUT_RDWR)
                        except OSError:
                            pass
                # Only the request thread may close HTTPResponse's buffered reader.
                # Closing it here races read1()/_close_conn() after a chunked EOF.
                # Socket shutdown wakes the read; its owner then closes the response.
                return

        watcher = threading.Thread(target=monitor, daemon=True)
        watcher.start()
        try:
            self._proxy_request()
        finally:
            self.close_connection = True
            self._monitor_stop.set()
            watcher.join(timeout=0.3)
            close_upstream(self._active_connection, self._active_response)

    def _proxy_request(self):
        path = self.path
        if path == '/backend-api/codex' or path.startswith('/backend-api/codex/'):
            path = path[len('/backend-api/codex'): ] or '/'
        upstream_path = ARGS.upstream_prefix + path
        body = read_request_body(self)
        headers = forward_headers(self)

        is_responses = self.command == "POST" and path.split("?")[0].endswith(("/responses", "/responses/compact"))
        if not is_responses:
            self._passthrough(upstream_path, headers, body)
            return

        cport = self.client_address[1]
        log(f"[{cport}] {self.command} {path} ({len(body)}B){analyze(self, body)}")
        deadline = time.monotonic() + ARGS.total_budget if ARGS.total_budget > 0 else None
        attempt_no = 0
        generic_bad_requests = 0
        last = None
        while True:
            if self._cancelled.is_set() or self._client_gone():
                # Codex cancelled the turn or exited; stop burning upstream quota.
                log(f"abandoning retries after {attempt_no} attempts (client gone)")
                return
            attempt_no += 1
            self._attempt_no = attempt_no
            mode, status, resp_headers, prelude, conn, resp = attempt(
                upstream_path, headers, body, ARGS.timeout,
                time.time() + ARGS.commit_deadline,
                client=self,
            )
            if self._cancelled.is_set():
                return
            if mode == "retry" and resp == "network:generic_bad_request":
                generic_bad_requests += 1
                if generic_bad_requests > GENERIC_BAD_REQUEST_RETRIES:
                    log(f"[{cport}] generic_bad_request_exhausted retries={GENERIC_BAD_REQUEST_RETRIES}")
                    mode = "passthrough"
            if mode == "stream":
                log(f"[{cport}] attempt {attempt_no}: ok, streaming")
                self._stream_back(resp_headers, prelude, conn, resp)
                return
            if mode == "passthrough":
                log(f"[{cport}] attempt {attempt_no}: upstream {status}, passthrough"
                    f"{upstream_request_diagnostics(resp_headers)}")
                self._send_simple(status, resp_headers, prelude)
                return
            last = (status, prelude, resp)
            log(f"[{cport}] attempt {attempt_no}: retryable ({resp})"
                f"{upstream_request_diagnostics(resp_headers)}")
            if ((ARGS.max_attempts > 0 and attempt_no >= ARGS.max_attempts)
                    or (deadline is not None and time.monotonic() >= deadline)):
                log(f"[{cport}] giving up after {attempt_no} attempts")
                if last and last[1]:
                    self._send_simple(status or 503, resp_headers, last[1])
                else:
                    self._send_simple(503, {"Content-Type": "text/plain"}, b"relay: upstream overloaded\n")
                return
            if not self._wait_retry(attempt_no, resp_headers, str(resp).startswith('network:'), deadline):
                return

    def _wait_retry(self, attempt_no, headers, network, deadline):
        base = ARGS.network_backoff_base if network else ARGS.backoff_base
        ceiling = ARGS.network_backoff_max if network else ARGS.backoff_max
        delay = min(ceiling, base * (1.6 ** min(attempt_no - 1, 32)))
        delay = min(ceiling, delay * random.uniform(0.8, 1.2))
        advice = next((value for key, value in headers.items() if key.lower() == 'retry-after'), None)
        if advice is not None:
            try:
                server_delay = float(advice)
            except (ValueError, TypeError):
                try:
                    server_delay = email.utils.parsedate_to_datetime(advice).timestamp() - time.time()
                except (ValueError, TypeError, OverflowError):
                    server_delay = 0
            if math.isfinite(server_delay):
                delay = max(delay, server_delay)
        if deadline is not None:
            delay = min(delay, max(0, deadline-time.monotonic()))
        limit = None if network else capacity_wait_limit()
        effective = min(delay, limit) if limit is not None else delay
        set_phase(self, 'retry_wait')
        log(f'[{self.client_address[1]}] retry_wait attempt={attempt_no} '
            f'kind={"network" if network else "capacity"} delay_s={effective:.3f}'
            f' uncapped_delay_s={delay:.3f}')
        if network:
            return not self._cancelled.wait(delay)
        started = time.monotonic()
        while not self._cancelled.is_set():
            limit = capacity_wait_limit()
            updated = min(delay, limit) if limit is not None else delay
            if updated != effective:
                effective = updated
                log(f'[{self.client_address[1]}] retry_wait_updated attempt={attempt_no} '
                    f'delay_s={effective:.3f} elapsed_s={time.monotonic()-started:.3f}')
            remaining = effective - (time.monotonic()-started)
            if remaining <= 0:
                return True
            if self._cancelled.wait(min(remaining, 0.25)):
                return False
        return False

    def _client_gone(self):
        """True when the Codex side has closed its end of the socket."""
        try:
            readable, _, _ = select.select([self.connection], [], [], 0)
            if not readable:
                return False
            return self.connection.recv(1, socket.MSG_PEEK) == b""
        except (OSError, ValueError):
            return True

    def _passthrough(self, path, headers, body):
        deadline = time.monotonic()+ARGS.total_budget if ARGS.total_budget > 0 else None
        while not self._cancelled.is_set():
            self._attempt_no += 1
            started = time.monotonic()
            conn = upstream_connection(min(ARGS.timeout, ARGS.connect_timeout))
            resp = None
            self._active_connection = conn
            self._active_response = None
            phase = 'connect'
            set_phase(self, phase)
            try:
                conn.connect()
                if self._cancelled.is_set():
                    return
                conn.sock.settimeout(request_timeout())
                phase = 'send_request'
                set_phase(self, phase)
                send_request(conn, self.command, path, headers, body or None, self)
                phase = 'response_headers'
                set_phase(self, phase)
                resp = conn.getresponse()
                self._active_response = resp
                phase = 'response_body'
                set_phase(self, phase)
                data = resp.read()
                response_headers = dict(resp.getheaders())
                retryable = resp.status in TRANSIENT_HTTP and self.command == 'GET'
                if not retryable:
                    self._send_simple(resp.status, response_headers, data)
                    log(f'[{self.client_address[1]}] {self.command} status={resp.status} '
                        f'bytes={len(data)} elapsed_s={time.monotonic()-started:.3f}')
                    return
                status = resp.status
                log(f'[{self.client_address[1]}] upstream_http_failure status={status}')
            except Exception as exc:  # noqa: BLE001
                retryable = network_failure(exc, phase, started, self) and self.command == 'GET'
                status, response_headers, data = 502, {}, b'relay: upstream connection failed\n'
            finally:
                close_upstream(conn, resp)
            if self._cancelled.is_set():
                return
            if (not retryable or (ARGS.max_attempts > 0 and self._attempt_no >= ARGS.max_attempts)
                    or (deadline is not None and time.monotonic() >= deadline)):
                self._send_simple(status, response_headers, data)
                return
            if not self._wait_retry(self._attempt_no, response_headers, True, deadline):
                return

    def _stream_back(self, resp_headers, prelude, conn, resp):
        started = time.monotonic()
        sent = 0
        phase = 'client_write'
        try:
            set_stream_timeout(conn, resp)
            set_phase(self, phase)
            self.send_response(200)
            for key, value in resp_headers.items():
                if key.lower() not in HOP_BY_HOP:
                    self.send_header(key, value)
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            self.wfile.write(prelude)
            self.wfile.flush()
            sent += len(prelude)
            while True:
                phase = 'stream_read'
                set_phase(self, phase)
                chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
                if not chunk:
                    log(f'[{self.client_address[1]}] stream_closed bytes_sent={sent} '
                        f'elapsed_s={time.monotonic()-started:.3f}')
                    break
                phase = 'client_write'
                set_phase(self, phase)
                self.wfile.write(chunk)
                self.wfile.flush()
                sent += len(chunk)
        except (OSError, http.client.HTTPException) as exc:
            network_failure(exc, phase, started, self, committed=True)
        finally:
            close_upstream(conn, resp)

    def _send_simple(self, status, headers, data):
        try:
            self.send_response(status)
            for k, v in headers.items():
                if k.lower() in HOP_BY_HOP:
                    continue
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            self.wfile.write(data)
        except OSError:
            pass

    do_GET = _proxy
    do_POST = _proxy
    do_PUT = _proxy
    do_DELETE = _proxy
    do_PATCH = _proxy


def parse_upstream(value):
    scheme = "https"
    if value.startswith("http://"):
        scheme, value = "http", value[len("http://"):]
    elif value.startswith("https://"):
        value = value[len("https://"):]
    hostport, _, path = value.partition("/")
    host, _, port = hostport.partition(":")
    port = int(port) if port else (80 if scheme == "http" else 443)
    prefix = "/" + path.strip("/") if path.strip("/") else ""
    return scheme, host, port, prefix


def main():
    global ARGS
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8787)
    p.add_argument("--upstream", default="chatgpt.com/backend-api/codex")
    p.add_argument("--proxy", default="", help="e.g. http://127.0.0.1:7897")
    p.add_argument("--max-attempts", type=int, default=0, help="0 keeps retrying until cancelled")
    p.add_argument("--total-budget", type=float, default=0, help="0 disables the total retry deadline")
    p.add_argument("--backoff-base", type=float, default=5.0)
    p.add_argument("--backoff-max", type=float, default=60.0)
    p.add_argument("--commit-deadline", type=float, default=120.0,
                   help="max seconds to hold the stream head while deciding to retry")
    p.add_argument("--timeout", type=float, default=600.0)
    p.add_argument('--connect-timeout', type=float, default=10.0)
    p.add_argument('--request-timeout', type=float, default=30.0,
                   help='idle limit for sending, response headers and uncommitted stream reads')
    p.add_argument('--stream-idle-timeout', type=float, default=60.0,
                   help='idle read limit after output has started; active streams have no total limit')
    p.add_argument('--network-backoff-base', type=float, default=1.0)
    p.add_argument('--network-backoff-max', type=float, default=5.0)
    p.add_argument("--log", default="")
    p.add_argument("--ready-file", default="")
    p.add_argument("--nonce", default="")
    ARGS = p.parse_args()
    for name in ('timeout', 'connect_timeout', 'request_timeout', 'stream_idle_timeout',
                 'network_backoff_base', 'network_backoff_max'):
        value = getattr(ARGS, name)
        if not math.isfinite(value) or value <= 0:
            p.error(f'{name.replace("_", "-")} must be a finite positive number')

    if ARGS.log and os.path.exists(ARGS.log):
        try:
            LOG_SIZE[0] = os.path.getsize(ARGS.log)
        except OSError:
            LOG_SIZE[0] = 0
    ARGS.upstream_scheme, ARGS.upstream_host, ARGS.upstream_port, ARGS.upstream_prefix = (
        parse_upstream(ARGS.upstream)
    )
    if ARGS.proxy:
        host, _, port = ARGS.proxy.replace("http://", "").partition(":")
        ARGS.proxy = (host, int(port or 80))
    elif ARGS.upstream_scheme != 'http' or ARGS.upstream_host != '127.0.0.1':
        p.error('A selected local HTTP proxy is required for a remote upstream.')

    log(f"relay listening on 127.0.0.1:{ARGS.port} -> https://{ARGS.upstream} via {ARGS.proxy}")
    log(f'relay_policy=network-retry-v1 connect_timeout_s={ARGS.connect_timeout} '
        f'request_timeout_s={request_timeout()} stream_idle_timeout_s={min(ARGS.timeout, ARGS.stream_idle_timeout)} '
        f'network_backoff_s={ARGS.network_backoff_base}..{ARGS.network_backoff_max}')
    log(f'capacity_policy=instance-wait-cap-v1 max_wait_s={capacity_wait_limit()}')
    srv = ThreadingHTTPServer(("127.0.0.1", ARGS.port), Handler)
    srv.daemon_threads = True
    if ARGS.ready_file:
        record = json.dumps({'status': 'ready', 'port': srv.server_port,
                             'pid': os.getpid(), 'nonce': ARGS.nonce, 'policy': 'network-retry-v1',
                             'diagnostics_policy': 'transparent-analysis-v1',
                             'bad_request_policy': 'bounded-generic-400-v1',
                             'capacity_policy': 'instance-wait-cap-v1',
                             'cleanup_policy': 'reader-owned-close-v1',
                             'profile_dir': os.environ.get('CODEX_HOME', ''),
                             'started_at': time.time(),
                             'log_utc_offset_s': round((calendar.timegm(time.localtime()) - time.time()) / 60) * 60})
        pending = ARGS.ready_file + '.pending'
        with open(pending, 'w', encoding='utf-8') as output:
            output.write(record)
        os.replace(pending, ARGS.ready_file)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    sys.exit(main())
