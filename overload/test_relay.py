"""Exercise the embedded relay with local servers and disposable Codex profiles."""

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import ctypes
import gzip
import http.client
import http.server
import importlib.util
import json
import os
from pathlib import Path
import queue
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
RELAY = ROOT / 'third_party/codex-overload-fix/relay/relay.py'
WRAPPER = ROOT / 'standalone-helper/target/release/relay-runtime-v2/codex-overload-backend.exe'
CLI = None


def event_bytes(events):
    return b''.join(b'data: ' + json.dumps(event).encode() + b'\n\n' for event in events)


def success():
    return event_bytes([
        {'type': 'response.created', 'response': {'id': 'resp_fixture'}},
        {'type': 'response.output_item.done', 'item': {'type': 'message', 'role': 'assistant',
            'id': 'msg_fixture', 'content': [{'type': 'output_text', 'text': 'OK'}]}},
        {'type': 'response.completed', 'response': {'id': 'resp_fixture',
            'usage': {'input_tokens': 0, 'output_tokens': 0, 'total_tokens': 0}}},
    ])


def overload():
    return {'type': 'error', 'error': {'type': 'service_unavailable_error',
        'code': 'server_is_overloaded', 'message': 'Selected model is at capacity.'}}


class Fixture:
    def __init__(self, reply, get_reply=None):
        self.reply = reply
        self.get_reply = get_reply
        self.get_requests = []
        self.requests = []
        self.first = threading.Event()
        self.release_tail = threading.Event()
        fixture = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def do_POST(self):
                self.close_connection = True
                data = self.rfile.read(int(self.headers.get('Content-Length', 0)))
                fixture.requests.append((time.monotonic(), self.path, dict(self.headers), data))
                fixture.first.set()
                reply = fixture.reply(len(fixture.requests), data)
                if reply is None:
                    self.close_connection = True
                    return
                status, headers, body = reply
                chunks = body if isinstance(body, tuple) else (body,)
                try:
                    self.send_response(status)
                    for key, value in headers.items():
                        self.send_header(key, value)
                    if 'Transfer-Encoding' not in headers:
                        self.send_header('Content-Length', str(sum(map(len, chunks))))
                    self.end_headers()
                    for index, chunk in enumerate(chunks):
                        if index:
                            fixture.release_tail.wait(3)
                            time.sleep(0.1)
                        self.wfile.write(chunk)
                        self.wfile.flush()
                except OSError:
                    pass

            def do_GET(self):
                self.close_connection = True
                if fixture.get_reply is not None:
                    fixture.get_requests.append(self.path)
                    reply = fixture.get_reply(len(fixture.get_requests))
                    if reply is None:
                        self.close_connection = True
                        return
                    status, body = reply
                    self.send_response(status)
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.send_header('Content-Length', '0')
                self.end_headers()

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.url = f'http://127.0.0.1:{self.server.server_port}/v1'
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *args):
        self.release_tail.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()


@contextlib.contextmanager
def relay(fixture, *, backoff='0.01', extra=(), profile=None):
    with tempfile.TemporaryDirectory(prefix='seer-relay-test-') as tmp:
        path = Path(tmp)
        with (path / 'relay.log').open('w+', encoding='utf-8') as log:
            ready = path / 'ready.json'
            env = dict(os.environ, CODEX_HOME=str(profile or path / 'profile'))
            process = subprocess.Popen([sys.executable, '-u', str(RELAY), '--port', '0',
                '--upstream', fixture.url, '--ready-file', str(ready), '--nonce', 'fixture',
                '--network-backoff-base', backoff, '--network-backoff-max', backoff, *extra],
                stdout=log, stderr=log, env=env, creationflags=subprocess.CREATE_NO_WINDOW)
            try:
                deadline = time.monotonic() + 8
                while True:
                    try:
                        receipt = json.loads(ready.read_text(encoding='utf-8'))
                        break
                    except (FileNotFoundError, PermissionError) as error:
                        if process.poll() is not None or time.monotonic() >= deadline:
                            log.seek(0)
                            raise AssertionError(log.read() or 'Relay startup receipt is unavailable.') from error
                        time.sleep(0.01)
                if receipt.get('capacity_policy') != 'passthrough-v1':
                    raise AssertionError('The started relay must forward model capacity errors.')
                if receipt.get('cleanup_policy') != 'reader-owned-close-v1':
                    raise AssertionError('The relay does not declare request-thread-owned cleanup.')
                if receipt.get('bad_request_policy') != 'bounded-generic-400-v1':
                    raise AssertionError('The relay does not declare bounded generic HTTP 400 recovery.')
                if receipt.get('profile_dir') != env['CODEX_HOME'] or not isinstance(receipt.get('log_utc_offset_s'), (int, float)):
                    raise AssertionError('Relay diagnostics receipt lacks instance or clock ownership.')
                yield receipt['port'], log
            finally:
                process.kill()
                process.wait(timeout=5)


def post(port, body=b'{"input":[]}', headers=None, *, path="responses", timeout=12):
    connection = http.client.HTTPConnection('127.0.0.1', port, timeout=timeout)
    try:
        connection.request('POST', '/backend-api/codex/' + path, body, headers or {})
        response = connection.getresponse()
        return response.status, dict(response.getheaders()), response.read()
    finally:
        connection.close()


class RelayTests(unittest.TestCase):
    def test_relay_start_failure_closes_log_before_temporary_directory_cleanup(self):
        with mock.patch.object(subprocess, 'Popen', side_effect=FileNotFoundError('relay fixture unavailable')):
            with self.assertRaisesRegex(FileNotFoundError, 'relay fixture unavailable'):
                with relay(SimpleNamespace(url='http://127.0.0.1:1')):
                    self.fail('A relay with no child process cannot be ready')

    def test_image_generation_and_edit_both_survive_32_seconds_once(self):
        def slow_image(*_):
            time.sleep(32)
            return 200, {"Content-Type": "application/json", "x-request-id": "img-fixture"}, b'{"data":[{"b64_json":"AA=="}]}'
        paths = ("images/generations", "images/edits")
        with Fixture(slow_image) as fixture, relay(fixture) as (port, log), ThreadPoolExecutor(2) as pool:
            calls = [pool.submit(post, port, b"private-fixture", path=name, timeout=45) for name in paths]
            for call in calls:
                status, _, data = call.result(timeout=45)
                self.assertEqual(status, 200)
                self.assertEqual(json.loads(data)["data"][0]["b64_json"], "AA==")
            self.assertCountEqual([entry[1] for entry in fixture.requests], ["/v1/" + name for name in paths])
            log.seek(0)
            lines = log.read()
            events = [json.loads(line.split("request_event ", 1)[1]) for line in lines.splitlines() if "request_event " in line]
            done = [item for item in events if item["state"] == "completed"]
            self.assertCountEqual([item["op"] for item in done], ["image_generation", "image_edit"])
            self.assertEqual(len({item["id"] for item in done}), 2)
            self.assertTrue(all(item["attempt"] == 1 and item["elapsed_s"] >= 31 and item["upstream_id"] == "img-fixture" for item in done))
            self.assertNotIn("private-fixture", lines)

    def test_image_unknown_timeout_or_5xx_is_not_replayed_and_rejection_is_preserved(self):
        def image_result(index, _body):
            if index == 1:
                return 503, {"X-Request-Id": "up-1"}, b"upstream text"
            if index == 2:
                time.sleep(.7)
                return 200, {}, b"late"
            return 403, {}, b"forbidden"
        with Fixture(image_result) as fixture, relay(fixture, extra=("--image-response-timeout", "0.2")) as (port, log):
            for _ in range(2):
                status, _, data = post(port, path="images/edits")
                self.assertEqual(status, 409)
                self.assertEqual(json.loads(data)["error"]["code"], "image_result_unknown")
            status, _, data = post(port, path="images/generations")
            self.assertEqual((status, data), (403, b"forbidden"))
            self.assertEqual(len(fixture.requests), 3)
            log.seek(0)
            events = [json.loads(line.split("request_event ", 1)[1]) for line in log if "request_event " in line]
            unknown = [item for item in events if item["state"] == "unknown"]
            self.assertEqual([item.get("status") for item in unknown], [503, None])
            self.assertEqual(unknown[0]["upstream_id"], "up-1")
            self.assertEqual(unknown[1]["phase"], "response_headers")

    def test_image_cancellation_while_waiting_stops_single_submission(self):
        waiting = threading.Event()
        def wait_image(*_):
            waiting.wait(4)
            return 200, {}, b"image"
        with Fixture(wait_image) as fixture:
            try:
                with relay(fixture) as (port, log):
                    conn = http.client.HTTPConnection("127.0.0.1", port)
                    conn.request("POST", "/backend-api/codex/images/generations", b"{}")
                    self.assertTrue(fixture.first.wait(2))
                    conn.close()
                    deadline = time.monotonic() + 2
                    while time.monotonic() < deadline:
                        if '"state":"cancelled"' in Path(log.name).read_text(encoding="utf-8"):
                            break
                        time.sleep(.04)
                    else:
                        self.fail("The waiting image request did not stop")
                    self.assertEqual(len(fixture.requests), 1)
            finally:
                waiting.set()

    def test_interrupted_image_body_preserves_known_rejection_or_marks_uncertain_success(self):
        def broken(index, _):
            return (403 if index == 1 else 200), {"Transfer-Encoding": "chunked"}, b"20\r\nshort"
        with Fixture(broken) as fixture, relay(fixture) as (port, _):
            self.assertEqual(post(port, path="images/edits")[0], 403)
            status, _, data = post(port, path="images/generations")
            self.assertEqual(status, 409)
            self.assertEqual(json.loads(data)["error"]["upstream_status"], 200)
            self.assertEqual(len(fixture.requests), 2)

    def test_stream_terminal_is_correlated_and_bare_eof_unconfirmed(self):
        thread = "10000000-0000-4000-8000-000000000001"
        first = {"type": "response.output_text.delta", "delta": "fixture"}
        for kind, final in (("response.completed", "completed"), ("response.failed", "failed"),
                            ("response.incomplete", "incomplete"), (None, "ended")):
            tail = {"type": kind, "response": {"model": "client-model-echo", "headers": {"OpenAI-Model": "served-fixture"},
                                               "error": {"code": "fixture_error"}}}
            data = event_bytes([first] + ([tail] if kind else []))
            with self.subTest(kind=kind), Fixture(lambda *_: (200, {}, data)) as fixture, relay(fixture) as (port, log):
                self.assertEqual(post(port, headers={"x-client-request-id": thread})[2], data)
                log.seek(0)
                events = [json.loads(line.split("request_event ", 1)[1]) for line in log if "request_event " in line]
                self.assertEqual(events[-1]["state"], final)
                self.assertEqual(events[-1]["thread"], thread)
                if kind:
                    self.assertEqual(events[-1]["served_model"], "served-fixture")
                    self.assertEqual(events[-1]["phase"], "stream_read")

    def test_image_cancellation_while_receiving_body_is_prompt(self):
        with Fixture(lambda *_: (200, {}, (b"first", b"last"))) as fixture, relay(fixture) as (port, log):
            client = http.client.HTTPConnection("127.0.0.1", port)
            client.request("POST", "/backend-api/codex/images/edits", b"{}")
            deadline = time.monotonic() + 2
            try:
                while '"phase":"response_body"' not in Path(log.name).read_text() and time.monotonic() < deadline:
                    time.sleep(.02)
                self.assertIn('"phase":"response_body"', Path(log.name).read_text())
                client.close()
                deadline = time.monotonic() + 2
                while '"state":"cancelled"' not in Path(log.name).read_text() and time.monotonic() < deadline:
                    time.sleep(.02)
                self.assertIn('"state":"cancelled"', Path(log.name).read_text())
                self.assertEqual(len(fixture.requests), 1)
            finally:
                client.close()
                fixture.release_tail.set()

    def test_unexpected_request_shape_still_reaches_upstream_unchanged(self):
        documents = [None, [], {'input': ['private-fixture-text']},
                     {'input': [{'type': ['unexpected']}]},
                     {'input': [{'type': 'message', 'role': {'name': 'unexpected'}}]}]
        error = b'{"error":{"code":"invalid_prompt"}}'
        with Fixture(lambda *_: (400, {'Content-Type': 'application/json'}, error)) as fixture:
            with relay(fixture) as (port, log):
                for document in documents:
                    with self.subTest(document=document):
                        body = gzip.compress(json.dumps(document).encode())
                        status, _, response = post(port, body, {'Content-Encoding': 'gzip'})
                        self.assertEqual((status, response), (400, error))
                        self.assertEqual(fixture.requests[-1][3], body)
                self.assertEqual(len(fixture.requests), len(documents))
                log.seek(0)
                text = log.read()
                self.assertNotIn('Traceback', text)
                self.assertNotIn('private-fixture-text', text)

    def test_http_error_preserves_request_id_without_logging_private_response(self):
        secret = 'fixture-private-error-never-log'
        token = 'Bearer fixture-token-never-log'
        error = json.dumps({'error': {'code': 'invalid_prompt', 'message': secret}}).encode()
        for header in ('X-OAI-Request-ID', 'X-Request-Id'):
            with self.subTest(header=header), Fixture(lambda *_:
                    (400, {'Content-Type': 'application/json', header: 'req_fixture_400'}, error)) as fixture:
                with relay(fixture) as (port, log):
                    status, headers, response = post(port, headers={'Authorization': token})
                    self.assertEqual((status, response, len(fixture.requests)), (400, error, 1))
                    self.assertEqual(headers[header], 'req_fixture_400')
                    log.seek(0)
                    text = log.read()
                    self.assertIn('upstream_request_id=req_fixture_400', text)
                    self.assertNotIn(secret, text)
                    self.assertNotIn(token, text)

    def test_generic_bad_request_recovers_with_identical_image_and_tool_history(self):
        error = b'{"detail":"Bad Request"}'
        document = {'model': 'fixture-model', 'input': [
            {'type': 'custom_tool_call', 'call_id': 'fixture-done', 'name': 'exec', 'input': 'fixture'},
            {'type': 'custom_tool_call_output', 'call_id': 'fixture-done', 'output': [
                {'type': 'input_text', 'text': 'private-completed-tool-result'},
                {'type': 'input_image', 'image_url': 'data:image/png;base64,'
                    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='}]}]}
        original = json.dumps(document).encode()
        bodies = [('identity', original), ('gzip', gzip.compress(original))]
        try:
            import zstandard
        except ImportError:
            pass
        else:
            bodies.append(('zstd', zstandard.ZstdCompressor().compress(original)))
        for encoding, body in bodies:
            with self.subTest(encoding=encoding):
                def reply(number, _):
                    if number <= 2:
                        return 400, {'Content-Type': 'application/json',
                                     'X-Request-Id': f'req_generic_{number}'}, error
                    return 200, {'Content-Type': 'text/event-stream'}, success()
                with Fixture(reply) as fixture, relay(fixture) as (port, log):
                    status, _, response = post(port, body, {'Content-Encoding': encoding,
                        'Authorization': 'Bearer private-fixture-token'})
                    self.assertEqual((status, response), (200, success()))
                    self.assertEqual(len(fixture.requests), 3)
                    for _, _, headers, actual in fixture.requests:
                        self.assertEqual(actual, body)
                        self.assertEqual(headers['Content-Encoding'], encoding)
                        self.assertEqual(headers['Authorization'], 'Bearer private-fixture-token')
                    log.seek(0)
                    text = log.read()
                    self.assertIn('network:generic_bad_request', text)
                    self.assertIn('upstream_request_id=req_generic_2', text)
                    self.assertNotIn('private-fixture-token', text)
                    self.assertNotIn('private-completed-tool-result', text)
                    self.assertNotIn('iVBORw0KGgoAAAANSUhEUg', text)

    def test_generic_bad_request_has_a_per_request_limit_and_preserves_final_error(self):
        error = b'{ "detail": "Bad Request" }'
        for extra, expected in (((), 3), (('--max-attempts', '1'), 1)):
            with self.subTest(extra=extra), Fixture(lambda number, _: (400,
                    {'Content-Type': 'application/json', 'X-Request-Id': f'req_last_{number}'}, error)) as fixture:
                with relay(fixture, extra=extra) as (port, _):
                    for request in (1, 2):
                        status, headers, response = post(port)
                        self.assertEqual((status, response), (400, error))
                        self.assertEqual(len(fixture.requests), expected * request)
                        self.assertEqual(headers['X-Request-Id'], f'req_last_{expected * request}')

    def test_other_bad_requests_and_compaction_do_not_replay(self):
        cases = [(400, b'{"detail":"Invalid image"}', '/responses'),
                 (400, b'{"detail":"Bad Request","code":"invalid_prompt"}', '/responses'),
                 (400, b'Bad Request', '/responses'),
                 (400, b'["Bad Request"]', '/responses'),
                 (403, b'{"detail":"Bad Request"}', '/responses'),
                 (400, b'{"detail":"Bad Request"}', '/responses/compact')]
        for status, error, path in cases:
            with self.subTest(path=path, error=error), Fixture(lambda *_:
                    (status, {'Content-Type': 'application/json'}, error)) as fixture:
                with relay(fixture) as (port, _):
                    connection = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
                    try:
                        connection.request('POST', '/backend-api/codex' + path, b'{"input":[]}')
                        response = connection.getresponse()
                        self.assertEqual((response.status, response.read()), (status, error))
                        self.assertEqual(len(fixture.requests), 1)
                    finally:
                        connection.close()

    def test_generic_bad_request_wait_is_cancellable(self):
        with Fixture(lambda *_: (400, {'Content-Type': 'application/json'},
                b'{"detail":"Bad Request"}')) as fixture:
            with relay(fixture, backoff='10') as (port, _):
                connection = socket.create_connection(('127.0.0.1', port))
                connection.sendall(b'POST /responses HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n{}')
                self.assertTrue(fixture.first.wait(2))
                time.sleep(0.15)
                connection.close()
                time.sleep(0.4)
                self.assertEqual(len(fixture.requests), 1)

    def test_relay_waits_for_temporarily_unreadable_startup_receipt(self):
        read_text = Path.read_text
        denied = False

        def read_receipt(path, *args, **kwargs):
            nonlocal denied
            text = read_text(path, *args, **kwargs)
            if path.name == 'ready.json' and not denied:
                denied = True
                raise PermissionError('Simulated Windows sharing violation')
            return text

        with Fixture(lambda *_: (200, {}, b'')) as fixture:
            with mock.patch.object(Path, 'read_text', read_receipt):
                with relay(fixture) as (port, _):
                    self.assertGreater(port, 0)
        self.assertTrue(denied)

    def test_cancel_wakes_reader_without_closing_its_response_from_monitor_thread(self):
        spec = importlib.util.spec_from_file_location('relay_cancel_fixture', RELAY)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        handler = object.__new__(module.Handler)
        handler.client_address = ('127.0.0.1', 1234)
        handler.command, handler.path, handler.headers = "POST", "/responses", {}
        active = threading.Event()
        awakened = threading.Event()
        close_threads = []
        response_close_threads = []
        request_thread = threading.get_ident()
        connection = SimpleNamespace(sock=SimpleNamespace(shutdown=lambda _: awakened.set()),
                                     close=lambda: close_threads.append(threading.get_ident()))
        handler._client_gone = active.is_set

        def read_request():
            handler._active_connection = connection
            handler._active_response = SimpleNamespace(fp=None,
                close=lambda: response_close_threads.append(threading.get_ident()))
            active.set()
            self.assertTrue(awakened.wait(2), 'Cancellation did not wake the blocked read.')
            # The reader finishes using the buffer before it releases the response.
            self.assertEqual(close_threads, [], 'The monitor closed the active reader.')

        handler._proxy_request = read_request
        with mock.patch.object(module, 'log'):
            handler._proxy()
        self.assertTrue(handler._cancelled.is_set())
        self.assertEqual(close_threads, [request_thread])
        self.assertEqual(response_close_threads, [request_thread])

    def test_zstd_diagnostics_use_current_interpreter_and_preserve_compressed_request(self):
        try:
            import zstandard
        except ImportError:
            self.skipTest('Optional zstandard decoder is unavailable in this test interpreter.')
        data = b'{"model":"fixture-model","input":[{"type":"message","content":"private-body"}]}'
        compressed = zstandard.ZstdCompressor().compress(data)
        with Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream'}, success())) as fixture:
            with relay(fixture) as (port, log):
                self.assertEqual(post(port, compressed, {'Content-Encoding': 'zstd'})[2], success())
                self.assertEqual(fixture.requests[0][3], compressed)
                log.seek(0)
                text = log.read()
                self.assertIn('model=fixture-model', text)
                self.assertNotIn('analyze-failed', text)
                self.assertNotIn('private-body', text)

    def test_missing_optional_decoder_keeps_logging_and_forwarding_available(self):
        spec = importlib.util.spec_from_file_location('relay_analysis_fixture', RELAY)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with mock.patch.dict(sys.modules, {'compression': None, 'zstandard': None}):
            summary = module.analyze(SimpleNamespace(headers={'Content-Encoding': 'zstd'}), b'compressed')
        self.assertEqual(summary, ' enc=zstd analysis-skipped(decoder-unavailable)')

    def test_truncated_chunked_stream_recovers_before_output_and_never_replays_output(self):
        for committed in (False, True):
            first = event_bytes([{'type': 'response.output_text.delta', 'delta': 'OK'}] if committed
                                else [{'type': 'response.created', 'response': {}}])
            truncated = f'{len(first):X}\r\n'.encode() + first + b'\r\n'  # No final chunk.
            with self.subTest(committed=committed), Fixture(lambda number, _:
                    (200, {'Content-Type': 'text/event-stream', 'Transfer-Encoding': 'chunked'}, truncated)
                    if number == 1 else (200, {'Content-Type': 'text/event-stream'}, success())) as fixture:
                with relay(fixture) as (port, log):
                    self.assertEqual(post(port)[2], first if committed else success())
                    self.assertEqual(len(fixture.requests), 1 if committed else 2)
                    log.seek(0)
                    text = log.read()
                    self.assertIn('IncompleteRead', text)
                    self.assertNotIn('Traceback', text)

    def test_cancel_during_committed_stream_releases_reader_without_traceback(self):
        first = event_bytes([{'type': 'response.output_text.delta', 'delta': 'OK'}])
        with Fixture(lambda number, _: (200, {'Content-Type': 'text/event-stream'},
                     (first, success()) if number == 1 else success())) as fixture:
            with relay(fixture) as (port, log):
                conn = http.client.HTTPConnection('127.0.0.1', port, timeout=3)
                conn.request('POST', '/responses', b'{}')
                response = conn.getresponse()
                self.assertTrue(response.readline().startswith(b'data:'))
                response.close()
                conn.close()
                time.sleep(0.3)
                self.assertEqual(post(port)[2], success())
                self.assertEqual(len(fixture.requests), 2)
                log.seek(0)
                text = log.read()
                self.assertIn('client_cancelled', text)
                self.assertNotIn('Traceback', text)

    def test_large_compressed_upload_keeps_exact_body_and_content_length(self):
        body = gzip.compress(os.urandom(262144))
        with Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream'}, success())) as fixture:
            with relay(fixture) as (port, _):
                self.assertEqual(post(port, body, {'Content-Encoding': 'gzip'})[0], 200)
                self.assertEqual(fixture.requests[0][3], body)
                self.assertEqual(int(fixture.requests[0][2]['Content-Length']), len(body))
                self.assertNotIn('Transfer-Encoding', fixture.requests[0][2])

    def test_model_metadata_get_retries_and_other_posts_do_not_replay(self):
        with Fixture(lambda *_: None, get_reply=lambda number: None if number == 1 else (200, b'{"models":[]}')) as fixture:
            with relay(fixture) as (port, _):
                conn = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
                conn.request('GET', '/backend-api/codex/models')
                response = conn.getresponse()
                self.assertEqual((response.status, response.read()), (200, b'{"models":[]}'))
                conn.close()
                self.assertEqual(len(fixture.get_requests), 2)
                conn = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
                conn.request('POST', '/other', b'{}')
                self.assertEqual(conn.getresponse().status, 502)
                conn.close()
                self.assertEqual(len(fixture.requests), 1)

    def test_disconnect_and_gateway_failures_retry_with_original_bytes(self):
        token = 'Bearer fixture-secret-never-log'
        data = gzip.compress(b'{"input":[{"content":"fixture-private-never-log"}]}')
        for fault in (None, (502, {}, b'bad gateway'), (503, {}, b'unavailable'),
                      (504, {}, b'timeout'), (200, {}, b'')):
            with self.subTest(fault=fault), Fixture(lambda number, _: fault if number <= 3 else
                    (200, {'Content-Type': 'text/event-stream'}, success())) as fixture:
                with relay(fixture) as (port, log):
                    status, _, body = post(port, data, {'Authorization': token, 'Content-Encoding': 'gzip'})
                    self.assertEqual((status, body, len(fixture.requests)), (200, success(), 4))
                    self.assertTrue(all(row[3] == data and row[2]['Authorization'] == token for row in fixture.requests))
                    log.seek(0)
                    text = log.read()
                    self.assertIn('kind=network', text)
                    self.assertNotIn(token, text)
                    self.assertNotIn('fixture-private-never-log', text)
                    if fault is None:
                        self.assertIn('RemoteDisconnected', text)
                        self.assertIn('response_headers', text)

    def test_stalled_headers_and_stream_head_recover_promptly(self):
        for phase in ('headers', 'head'):
            def reply(number, _):
                if number == 1:
                    if phase == 'headers':
                        time.sleep(0.5)
                    else:
                        return 200, {'Content-Type': 'text/event-stream'}, (
                            event_bytes([{'type': 'response.created', 'response': {}}]), success())
                return 200, {'Content-Type': 'text/event-stream'}, success()
            with self.subTest(phase=phase), Fixture(reply) as fixture:
                with relay(fixture, extra=('--request-timeout', '0.2')) as (port, log):
                    started = time.monotonic()
                    self.assertEqual(post(port)[2], success())
                    self.assertLess(time.monotonic()-started, 2)
                    self.assertEqual(len(fixture.requests), 2)
                    log.seek(0)
                    text = log.read()
                    self.assertIn('TimeoutError', text)
                    self.assertIn('response_headers' if phase == 'headers' else 'stream_head', text)

    def test_committed_stream_idle_timeout_does_not_replay(self):
        first = event_bytes([{'type': 'response.function_call_arguments.delta', 'delta': 'fixture'}])
        with Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream'}, (first, success()))) as fixture:
            with relay(fixture, extra=('--stream-idle-timeout', '0.2')) as (port, log):
                started = time.monotonic()
                self.assertEqual(post(port)[2], first)
                self.assertLess(time.monotonic()-started, 2)
                self.assertEqual(len(fixture.requests), 1)
                log.seek(0)
                text = log.read()
                self.assertIn('"committed": true', text)
                self.assertIn('"retryable": false', text)
                self.assertIn('stream_read', text)

    def test_cancellation_during_header_wait_and_network_backoff(self):
        for phase in ('headers', 'retry'):
            gate = threading.Event()
            def reply(number, _):
                if number == 1:
                    if phase == 'headers':
                        gate.wait(3)
                    else:
                        return None
                return 200, {'Content-Type': 'text/event-stream'}, success()
            with self.subTest(phase=phase), Fixture(reply) as fixture:
                try:
                    with relay(fixture, backoff='60') as (port, log):
                        client = socket.create_connection(('127.0.0.1', port))
                        client.sendall(b'POST /responses HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n{}')
                        self.assertTrue(fixture.first.wait(3))
                        time.sleep(0.1)
                        started = time.monotonic()
                        client.close()
                        time.sleep(0.35)
                        self.assertEqual(len(fixture.requests), 1)
                        # A new turn is independent of the cancelled transport or its backoff.
                        self.assertEqual(post(port)[0], 200)
                        self.assertLess(time.monotonic()-started, 2)
                        log.seek(0)
                        self.assertIn('client_cancelled', log.read())
                finally:
                    gate.set()

    def test_transport_logs_redact_exception_messages_and_certificate_failure_is_permanent(self):
        spec = importlib.util.spec_from_file_location('relay_fixture_module', RELAY)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        module.ARGS = SimpleNamespace(upstream_host='example.test', upstream_port=443, proxy=('127.0.0.1', 1))
        secret = 'Bearer secret-path-query-body-never-log'
        with mock.patch.object(module, 'log') as logger:
            self.assertTrue(module.network_failure(ConnectionResetError(10054, secret), 'send_request', time.monotonic()))
            self.assertFalse(module.network_failure(ssl.SSLCertVerificationError(1, secret), 'connect', time.monotonic()))
            self.assertFalse(module.network_failure(http.client.HTTPException('Tunnel connection failed: 407 '+secret), 'connect', time.monotonic()))
            self.assertNotIn(secret, str(logger.call_args_list))
            self.assertIn('"errno": 10054', str(logger.call_args_list))

    def test_capacity_http_errors_keep_original_status_headers_and_body(self):
        error = overload()['error']
        for status, body, path in (
            (429, json.dumps({'error': error}).encode(), 'responses'),
            (500, b'{"error":{"type":"server_overloaded"}}', 'responses'),
            (503, b'{"error":{"message":"Selected model is at capacity."}}', 'responses/compact'),
            (503, b'Selected model is at capacity.', 'responses'),
            (504, b'{"error":{"code":"flex_unavailable"}}', 'responses'),
        ):
            with self.subTest(status=status, body=body):
                headers = {'Retry-After': '300', 'x-request-id': 'fixture-capacity'}
                with Fixture(lambda *_: (status, headers, body)) as fixture, relay(fixture) as (port, _):
                    actual_status, actual_headers, actual_body = post(port, path=path, timeout=3)
                    self.assertEqual((actual_status, actual_body, len(fixture.requests)), (status, body, 1))
                    self.assertEqual(actual_headers['Retry-After'], '300')
                    self.assertEqual(actual_headers['x-request-id'], 'fixture-capacity')

    def test_capacity_sse_events_pass_through_once_even_with_old_profile_settings(self):
        error = {**overload()['error'], 'headers': {'Retry-After': '300'}}
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp)
            settings = profile / 'assistant-instance/capacity-retry.json'
            settings.parent.mkdir()
            settings.write_text('{"max_wait_seconds":0.01}', encoding='utf-8')
            for failed in ({'type': 'error', 'error': error},
                           {'type': 'response.error', 'error': error},
                           {'type': 'response.failed', 'response': {'error': error}}):
                with self.subTest(kind=failed['type']):
                    body = event_bytes([{'type': 'response.created'}, failed])
                    with Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream'}, body)) as fixture:
                        with relay(fixture, profile=profile) as (port, log):
                            self.assertEqual(post(port, timeout=3)[::2], (200, body))
                            self.assertEqual(len(fixture.requests), 1)
                            log.seek(0)
                            self.assertNotIn('retry_wait attempt=', log.read())

    def test_capacity_on_model_catalog_get_is_not_a_gateway_retry(self):
        body = json.dumps({'error': overload()['error']}).encode()
        with Fixture(None, get_reply=lambda _: (503, body)) as fixture, relay(fixture) as (port, _):
            conn = http.client.HTTPConnection('127.0.0.1', port, timeout=3)
            try:
                conn.request('GET', '/backend-api/codex/models')
                response = conn.getresponse()
                self.assertEqual((response.status, response.read(), len(fixture.get_requests)), (503, body, 1))
            finally:
                conn.close()

    def test_quota_and_auth_errors_pass_through_once(self):
        for status, code in ((429, 'insufficient_quota'), (401, 'invalid_api_key'), (429, 'rate_limit_exceeded')):
            with self.subTest(code=code):
                body = json.dumps({'error': {'code': code, 'message': 'fixture error'}}).encode()
                with Fixture(lambda *_: (status, {'Content-Type': 'application/json'}, body)) as fixture:
                    with relay(fixture) as (port, _):
                        actual_status, _, actual_body = post(port)
                        self.assertEqual((actual_status, actual_body, len(fixture.requests)), (status, body, 1))

    def test_legacy_capacity_settings_do_not_change_network_retry_after_or_rate_limits(self):
        with tempfile.TemporaryDirectory(prefix='seer-policy-boundaries-') as tmp:
            profile = Path(tmp)
            settings = profile / 'assistant-instance/capacity-retry.json'
            settings.parent.mkdir()
            settings.write_text('{"max_wait_seconds":0.1}', encoding='utf-8')
            with Fixture(lambda number, _: (503, {'Retry-After': '1'}, b'gateway error') if number == 1
                    else (200, {}, success())) as fixture:
                with relay(fixture, profile=profile) as (port, _):
                    self.assertEqual(post(port)[2], success())
                    self.assertGreaterEqual(fixture.requests[1][0] - fixture.requests[0][0], 0.95)
            for code in ('rate_limit_exceeded', 'insufficient_quota'):
                with self.subTest(code=code):
                    body = json.dumps({'error': {'code': code}}).encode()
                    with Fixture(lambda *_: (429, {'Retry-After': '300'}, body)) as fixture:
                        with relay(fixture, profile=profile) as (port, _):
                            self.assertEqual(post(port)[::2], (429, body))
                            self.assertEqual(len(fixture.requests), 1)

    def test_committed_tool_or_reasoning_stream_is_not_replayed(self):
        for kind in ('response.function_call_arguments.delta', 'response.reasoning_summary_text.delta'):
            with self.subTest(kind=kind):
                body = event_bytes([{'type': kind, 'delta': 'fixture'}, overload()])
                with Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream', 'X-Fixture': 'preserved'}, body)) as fixture:
                    with relay(fixture) as (port, _):
                        status, headers, actual = post(port)
                        self.assertEqual((status, actual, len(fixture.requests)), (200, body, 1))
                        self.assertEqual(headers['X-Fixture'], 'preserved')

    def test_compressed_body_and_auth_are_unchanged_and_not_logged(self):
        secret = 'fixture-private-content-never-log'
        body = gzip.compress(json.dumps({'input': [{'role': 'user', 'content': secret}]}).encode())
        token = 'Bearer fixture-token-never-log'
        with Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream'}, success())) as fixture:
            with relay(fixture) as (port, log):
                self.assertEqual(post(port, body, {'Authorization': token, 'Content-Encoding': 'gzip'})[0], 200)
                self.assertEqual(fixture.requests[0][3], body)
                self.assertEqual(fixture.requests[0][2]['Authorization'], token)
                log.seek(0)
                text = log.read()
                self.assertNotIn(secret, text)
                self.assertNotIn(token, text)
                self.assertNotIn('"text": "OK"', text)

    def test_cancellation_stops_waiting_and_new_attempts(self):
        with Fixture(lambda *_: (503, {}, b'bad gateway')) as fixture:
            with relay(fixture, backoff='60') as (port, log):
                client = socket.create_connection(('127.0.0.1', port))
                client.sendall(b'POST /responses HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n{}')
                self.assertTrue(fixture.first.wait(3))
                time.sleep(0.1)
                started = time.monotonic()
                client.close()
                time.sleep(0.4)
                self.assertEqual(len(fixture.requests), 1)
                # A second request must remain usable while the first is cancelled.
                fixture.reply = lambda *_: (200, {'Content-Type': 'text/event-stream'}, success())
                self.assertEqual(post(port)[0], 200)
                self.assertLess(time.monotonic() - started, 2)

    def test_remote_upstream_requires_selected_proxy(self):
        result = subprocess.run([sys.executable, str(RELAY), '--port', '0'],
            capture_output=True, text=True, timeout=5, creationflags=subprocess.CREATE_NO_WINDOW)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('selected local HTTP proxy is required', result.stderr)


class BackendClient:
    def __init__(self, home, upstream, *, profile_name='profile', network_contract=False, legacy_provider=None, shell_test=False, use_relay=True):
        self.messages = []
        self.tool_calls = []
        self.tool_finished = threading.Event()
        self.events = queue.Queue()
        self.next_id = 0
        env = {key: value for key, value in os.environ.items() if not key.upper().startswith(('CODEX_', 'OPENAI_'))
               and key.upper() not in {'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY'}}
        self.profile = home / profile_name
        self.proxy_port = 45123
        env.update(USERPROFILE=str(home), HOME=str(home), APPDATA=str(home), LOCALAPPDATA=str(home),
            CODEX_HOME=str(self.profile), CODEX_SQLITE_HOME=str(self.profile),
            CODEX_API_KEY='fixture-only', OPENAI_API_KEY='fixture-only', NO_PROXY='127.0.0.1,localhost',
            CODEX_TIMEZONE='America/Los_Angeles', TZ='America/Los_Angeles',
            CODEX_ASSISTANT_REAL_CLI=str(CLI), CODEX_ASSISTANT_ROOT=str(ROOT),
            CODEX_ASSISTANT_TEST_UPSTREAM=upstream)
        self.profile.mkdir()
        if network_contract:
            env['CODEX_ASSISTANT_PROXY_PORT'] = str(self.proxy_port)
            (self.profile / '.env').write_text('HTTP_PROXY=http://127.0.0.1:9\nHTTPS_PROXY=http://127.0.0.1:9\nALL_PROXY=http://127.0.0.1:9\nNO_PROXY=*\nTZ=UTC\n', encoding='utf-8')
            (self.profile / 'config.toml').write_text('''sandbox_mode = "danger-full-access"
approval_policy = "never"
model_provider = "openai-fixed-http"
model_catalog_json = "frozen-fixture.json"
model_context_window = 999999
[model_providers.openai-fixed-http]
name = "Old HTTP override"
requires_openai_auth = true
wire_api = "responses"
supports_websockets = false
[shell_environment_policy]
inherit = "all"
exclude = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "TZ", "CODEX_*"]
[shell_environment_policy.set]
HTTP_PROXY = "http://127.0.0.1:9"
HTTPS_PROXY = "http://127.0.0.1:9"
ALL_PROXY = "http://127.0.0.1:9"
NO_PROXY = "*"
TZ = "UTC"
CODEX_HOME = "wrong-profile"
''', encoding='utf-8')
            from instances.official_models import restore_profile
            restore_profile(self.profile)
        (home / 'work').mkdir()
        self.errors = (home / 'backend.stderr.log').open('w+', encoding='utf-8')
        args = [str(WRAPPER if use_relay else CLI), 'app-server', '--listen', 'stdio://',
                '-c', 'features.plugins=false', '-c', 'features.code_mode=false']
        if not use_relay:
            args += ['-c', f'openai_base_url="{upstream}"']
        self.process = subprocess.Popen(args, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.errors,
            text=True, encoding='utf-8', creationflags=subprocess.CREATE_NO_WINDOW)

        def read():
            for line in self.process.stdout:
                try:
                    self.events.put(json.loads(line))
                except ValueError:
                    self.events.put({'invalid_line': line})
            self.events.put(None)

        threading.Thread(target=read, daemon=True).start()
        try:
            self.call('initialize', {'clientInfo': {'name': 'seer_fixture', 'version': '1.0'},
                                     'capabilities': {'experimentalApi': True}})
            self.send({'method': 'initialized', 'params': {}})
            params = {'cwd': str(home / 'work'), 'approvalPolicy': 'never',
                                               'sandbox': 'danger-full-access' if shell_test else 'read-only', 'ephemeral': True,
                                               'dynamicTools': [{'type': 'namespace', 'name': 'fixture',
                                                   'description': 'Local test callbacks only', 'tools': [
                                                   {'type': 'function', 'name': 'echo', 'description': 'Return a fixture marker',
                                                    'inputSchema': {'type': 'object', 'properties': {}, 'additionalProperties': False}}]}]}
            if legacy_provider:
                params['modelProvider'] = legacy_provider
            thread = self.call('thread/start', params)
            self.thread_id = thread['thread']['id']
            self.provider = thread['thread']['modelProvider']
        except BaseException:
            self.close()
            raise

    def send(self, message):
        self.process.stdin.write(json.dumps(message) + '\n')
        self.process.stdin.flush()

    def wait(self, predicate, timeout=25):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            message = self.events.get(timeout=max(0.01, deadline - time.monotonic()))
            if message is None:
                self.errors.seek(0)
                raise AssertionError('Backend exited: ' + self.errors.read()[-2500:])
            self.messages.append(message)
            if message.get('method') == 'item/tool/call':
                params = message['params']
                assert (params.get('namespace'), params.get('tool')) == ('fixture', 'echo'), params
                self.tool_calls.append(params['callId'])
                self.send({'id': message['id'], 'result': {'contentItems': [
                    {'type': 'inputText', 'text': 'fixture-completed-once'}], 'success': True}})
                self.tool_finished.set()
                continue
            if predicate(message):
                return message
        raise AssertionError('Backend event deadline exceeded')

    def call(self, method, params):
        self.next_id += 1
        ident = self.next_id
        self.send({'id': ident, 'method': method, 'params': params})
        result = self.wait(lambda message: message.get('id') == ident)
        if 'error' in result:
            raise AssertionError(result['error'])
        return result['result']

    def start(self):
        return self.call('turn/start', {'threadId': self.thread_id,
            'input': [{'type': 'text', 'text': 'Reply OK.'}]})['turn']['id']

    def completed(self):
        return self.wait(lambda message: message.get('method') == 'turn/completed')['params']['turn']

    def assert_quiet(self):
        text = json.dumps(self.messages)
        assert 'at capacity' not in text.lower(), text[-1800:]
        assert 'Reconnecting...' not in text, text[-1800:]

    def relay_sessions(self):
        sessions = []
        for session in (ROOT / '.runtime/capacity').glob(f'{self.process.pid}-*'):
            ready = session / 'ready.json'
            if ready.is_file():
                receipt = json.loads(ready.read_text())
                if receipt.get('profile_dir') == str(self.profile):
                    sessions.append((session, receipt))
        return sessions

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=6)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=5)
        for _, receipt in self.relay_sessions():
            port = receipt['port']
            deadline = time.monotonic() + 2
            while True:
                try:
                    connection = socket.create_connection(('127.0.0.1', port), timeout=0.2)
                    connection.close()
                except OSError:
                    break
                if time.monotonic() > deadline:
                    raise AssertionError('The supervised relay survived backend shutdown')
                time.sleep(0.02)
        self.errors.close()


class IntegrationTests(unittest.TestCase):
    def test_capacity_error_reaches_the_real_app_server(self):
        body = event_bytes([{'type': 'response.failed', 'response': {'error': {
            'code': 'server_overloaded', 'message': 'Selected model is at capacity.'}}}])
        counts = []
        for use_relay in (False, True):
            with Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream'}, body)) as fixture:
                with tempfile.TemporaryDirectory(prefix='seer-backend-capacity-') as tmp:
                    client = BackendClient(Path(tmp), fixture.url, use_relay=use_relay)
                    try:
                        client.start()
                        result = client.completed()
                        self.assertEqual(result['status'], 'failed', result)
                        self.assertIn('capacity', json.dumps(result).lower())
                        counts.append(len(fixture.requests))
                        if use_relay:
                            [(session, receipt)] = client.relay_sessions()
                            self.assertEqual(receipt['capacity_policy'], 'passthrough-v1')
                            log = (session / 'relay.log').read_text(encoding='utf-8')
                            self.assertNotIn('retry_wait attempt=', log)
                            events = [json.loads(line.partition('request_event ')[2]) for line in log.splitlines()
                                      if 'request_event ' in line]
                            attempts = [(e['id'], e['attempt']) for e in events
                                        if e['op'] == 'response' and e['state'] == 'failed']
                            self.assertEqual(len(set(attempts)), counts[-1])
                            self.assertTrue(all(n == 1 for _, n in attempts))
                    finally:
                        client.close()
        self.assertGreater(counts[0], 0)
        self.assertEqual(counts[0], counts[1], 'The relay changed native capacity retry behavior.')

    def test_both_profiles_recover_from_connection_and_gateway_failures_in_parallel(self):
        def run(profile_name):
            def reply(number, _):
                if number == 1:
                    return None
                if number == 2:
                    return 502, {}, b'fixture bad gateway'
                return 200, {'Content-Type': 'text/event-stream'}, success()
            with Fixture(reply) as fixture, tempfile.TemporaryDirectory(prefix='seer-network-profile-') as tmp:
                client = BackendClient(Path(tmp), fixture.url, profile_name=profile_name)
                try:
                    client.start()
                    self.assertEqual(client.completed()['status'], 'completed')
                    self.assertEqual(len(fixture.requests), 3)
                    self.assertTrue(all(row[3] == fixture.requests[0][3] for row in fixture.requests))
                    client.assert_quiet()
                    sessions = client.relay_sessions()
                    self.assertEqual(len(sessions), 1)
                    session, receipt = sessions[0]
                    self.assertEqual(receipt['policy'], 'network-retry-v1')
                    text = (session / 'relay.log').read_text(encoding='utf-8')
                    self.assertIn('response_headers', text)
                    self.assertIn('RemoteDisconnected', text)
                    self.assertIn('kind=network', text)
                    return receipt['port']
                finally:
                    client.close()
        with ThreadPoolExecutor(max_workers=2) as pool:
            ports = list(pool.map(run, ('.codex', '.codex1')))
        self.assertEqual(len(set(ports)), 2)

    def test_both_profiles_interrupt_header_wait_and_start_next_turn_promptly(self):
        for profile_name in ('.codex', '.codex1'):
            gate = threading.Event()
            def reply(number, _):
                if number == 1:
                    gate.wait(5)
                return 200, {'Content-Type': 'text/event-stream'}, success()
            with self.subTest(profile=profile_name), Fixture(reply) as fixture:
                with tempfile.TemporaryDirectory(prefix='seer-network-stop-') as tmp:
                    client = BackendClient(Path(tmp), fixture.url, profile_name=profile_name)
                    try:
                        turn = client.start()
                        self.assertTrue(fixture.first.wait(5))
                        started = time.monotonic()
                        client.call('turn/interrupt', {'threadId': client.thread_id, 'turnId': turn})
                        self.assertEqual(client.completed()['status'], 'interrupted')
                        self.assertLess(time.monotonic()-started, 2)
                        time.sleep(0.3)
                        self.assertEqual(len(fixture.requests), 1)
                        started = time.monotonic()
                        client.start()
                        self.assertEqual(client.completed()['status'], 'completed')
                        self.assertLess(time.monotonic()-started, 3)
                        client.assert_quiet()
                    finally:
                        gate.set()
                        client.close()

    def test_official_provider_and_actual_tool_environment_for_both_profiles(self):
        fields = ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'TZ',
                  'CODEX_HOME', 'CODEX_SQLITE_HOME', 'CODEX_TIMEZONE']
        code = 'import os,json;print(json.dumps({k:os.environ.get(k) for k in '+repr(fields)+'}))'
        for profile_name in ('.codex', '.codex1'):
            with self.subTest(profile=profile_name), Fixture(lambda *_: (200, {'Content-Type': 'text/event-stream'}, success())) as fixture:
                with tempfile.TemporaryDirectory(prefix='seer-env-contract-') as tmp:
                    home = Path(tmp)
                    client = BackendClient(home, fixture.url, profile_name=profile_name, network_contract=True,
                                           legacy_provider='openai-fixed-http', shell_test=True)
                    try:
                        self.assertEqual(client.provider, 'openai')
                        from instances.backend_env import inspect_backend
                        state = inspect_backend(client.process.pid, str(client.profile), client.proxy_port, 'America/Los_Angeles')
                        self.assertEqual(state['Status'], 'ready', state)
                        client.start()
                        self.assertEqual(client.completed()['status'], 'completed')
                        self.assertTrue(fixture.requests, 'The official provider did not use the local retry relay.')
                        # command/exec runs the server's actual child-process environment factory.
                        result = client.call('command/exec', {'command': [sys._base_executable, '-c', code],
                                             'cwd': str(home / 'work'), 'timeoutMs': 10000})
                        self.assertEqual(result['exitCode'], 0, result)
                        observed = json.loads(result['stdout'])
                        proxy = f'socks5h://127.0.0.1:{client.proxy_port}'
                        for key in ('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY'):
                            self.assertEqual(observed[key], proxy)
                        self.assertEqual(observed['NO_PROXY'], 'localhost,127.0.0.1,::1')
                        self.assertEqual(observed['TZ'], 'America/Los_Angeles')
                        self.assertEqual(observed['CODEX_TIMEZONE'], 'America/Los_Angeles')
                        self.assertEqual(Path(observed['CODEX_HOME']), client.profile)
                        self.assertEqual(Path(observed['CODEX_SQLITE_HOME']), client.profile)
                        self.assertTrue((client.profile / '.env').read_text(encoding='utf-8').endswith('TZ=UTC\n'))
                    finally:
                        client.close()

    def test_ordinary_mode_preserves_detached_programs_and_strict_mode_closes_them(self):
        kernel = ctypes.WinDLL('kernel32', use_last_error=True)
        kernel.OpenProcess.argtypes = [ctypes.c_ulong, ctypes.c_int, ctypes.c_ulong]
        kernel.OpenProcess.restype = ctypes.c_void_p
        kernel.GetExitCodeProcess.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ulong)]
        kernel.TerminateProcess.argtypes = [ctypes.c_void_p, ctypes.c_uint]
        kernel.CloseHandle.argtypes = [ctypes.c_void_p]
        for strict in ('0', '1'):
            with self.subTest(strict=strict), Fixture(lambda *_: (200, {}, b'')) as fixture:
                with tempfile.TemporaryDirectory(prefix='seer-lifetime-test-') as tmp:
                    marker = Path(tmp) / 'child.pid'
                    code = ('import pathlib,subprocess,sys;child=subprocess.Popen([sys.executable,"-c",'
                            '"import time;time.sleep(30)"],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,'
                            'stderr=subprocess.DEVNULL,creationflags=subprocess.CREATE_NO_WINDOW);'
                            'pathlib.Path(sys.argv[1]).write_text(str(child.pid))')
                    env = dict(os.environ, CODEX_ASSISTANT_REAL_CLI=sys._base_executable,
                               CODEX_ASSISTANT_ROOT=str(ROOT), CODEX_ASSISTANT_TEST_UPSTREAM=fixture.url,
                               CODEX_ASSISTANT_STRICT_MODE=strict)
                    with (Path(tmp) / 'process.log').open('w') as log:
                        process = subprocess.run([str(WRAPPER), '-c', code, str(marker), 'app-server'],
                            env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log, timeout=12,
                            creationflags=subprocess.CREATE_NO_WINDOW)
                    self.assertEqual(process.returncode, 0)
                    pid = int(marker.read_text())
                    handle = kernel.OpenProcess(0x1000 | 1, False, pid)
                    try:
                        status = ctypes.c_ulong()
                        running = bool(handle and kernel.GetExitCodeProcess(handle, ctypes.byref(status)) and status.value == 259)
                        self.assertEqual(running, strict == '0')
                    finally:
                        if handle:
                            kernel.TerminateProcess(handle, 0)
                            kernel.CloseHandle(handle)

    def test_completed_tool_is_retained_across_network_retry(self):
        for after_commit, fault in ((False, 'network'), (True, 'network'),
                                    (False, 'generic_bad_request')):
            with self.subTest(after_commit=after_commit, fault=fault):
                def reply(number, data):
                    if number == 1:
                        item = {'type': 'function_call', 'id': 'fc_fixture_once', 'call_id': 'call_fixture_once',
                                'name': 'echo', 'namespace': 'fixture', 'arguments': '{}'}
                        events = [{'type': 'response.created', 'response': {'id': 'resp_plan'}},
                                  {'type': 'response.output_item.done', 'item': item}]
                        if after_commit:
                            body = (event_bytes(events), b': upstream eof\n\n')
                        else:
                            events.append({'type': 'response.completed', 'response': {'id': 'resp_plan',
                                           'usage': {'input_tokens': 0, 'output_tokens': 0, 'total_tokens': 0}}})
                            body = event_bytes(events)
                        return 200, {'Content-Type': 'text/event-stream'}, body
                    if not after_commit and number < 4:
                        if fault == 'generic_bad_request':
                            return 400, {'Content-Type': 'application/json'}, b'{"detail":"Bad Request"}'
                        return None
                    return 200, {'Content-Type': 'text/event-stream'}, success()

                with Fixture(reply) as fixture:
                    with tempfile.TemporaryDirectory(prefix='seer-progress-test-') as tmp:
                        client = BackendClient(Path(tmp), fixture.url)
                        fixture.release_tail = client.tool_finished
                        try:
                            client.start()
                            result = client.completed()
                            self.assertEqual(result['status'], 'completed', result)
                            self.assertEqual(client.tool_calls, ['call_fixture_once'])
                            if fault == 'generic_bad_request':
                                self.assertEqual(len(fixture.requests), 4)
                                self.assertEqual(len({request[3] for request in fixture.requests[1:]}), 1)
                                self.assertNotIn('Bad Request', json.dumps(client.messages))
                            for _, _, _, data in fixture.requests[1:]:
                                outputs = [item for item in json.loads(data).get('input', [])
                                           if item.get('type') == 'function_call_output' and item.get('call_id') == 'call_fixture_once']
                                self.assertEqual(len(outputs), 1, 'Recorded tool output must survive a retry')
                            if not (after_commit and fault == 'network'):
                                client.assert_quiet()
                        finally:
                            client.close()


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--cli', type=Path)
    parser.add_argument('--integration-only', action='store_true')
    args = parser.parse_args()
    CLI = args.cli
    if args.integration_only and CLI is None:
        parser.error('--integration-only requires --cli')
    suite = unittest.TestSuite() if args.integration_only else unittest.defaultTestLoader.loadTestsFromTestCase(RelayTests)
    if CLI is not None:
        suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(IntegrationTests))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    raise SystemExit(0 if result.wasSuccessful() else 1)
