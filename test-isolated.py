import datetime
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import zoneinfo

ROOT = Path(__file__).resolve().parent
CLI = Path(os.environ.get('CODEX_CLI_PATH', str(ROOT / 'upstream' / 'codex-rs' / 'target' / 'debug' / 'codex.exe')))
TEST_TIMEZONE = os.environ.get('CODEX_TEST_TIMEZONE', 'America/Los_Angeles')
TEST_TIMEOUT = float(os.environ.get('CODEX_TEST_TIMEOUT', '120'))
requests = []


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        requests.append(json.loads(self.rfile.read(length)))
        events = [
            {'type': 'response.created', 'response': {'id': 'resp_test'}},
            {'type': 'response.output_item.done', 'item': {'type': 'message', 'role': 'assistant', 'id': 'msg_test', 'content': [{'type': 'output_text', 'text': 'OK'}]}},
            {'type': 'response.completed', 'response': {'id': 'resp_test', 'usage': {'input_tokens': 0, 'input_tokens_details': None, 'output_tokens': 0, 'output_tokens_details': None, 'total_tokens': 0}}},
        ]
        body = ''.join('data: ' + json.dumps(e) + '\n\n' for e in events).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    if not CLI.is_file():
        raise SystemExit('Custom backend has not been built.')
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='codex1-zone-test-') as temporary:
            temp = Path(temporary)
            control = '--control' in sys.argv
            profile = temp / ('.codex-other' if control else '.codex1')
            profile.mkdir()
            work = temp / 'work'
            work.mkdir()
            env = dict(os.environ)
            env.pop('CODEX_THREAD_ID', None)
            env.pop('CODEX_ASSISTANT_RETRY_URL', None)
            for key in list(env):
                if key.upper() in {'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'CODEX_HOME', 'CODEX_API_KEY', 'OPENAI_API_KEY', 'CODEX_ACCESS_TOKEN'}:
                    env.pop(key, None)
            env.update(USERPROFILE=str(temp), HOME=str(temp), APPDATA=str(temp), LOCALAPPDATA=str(temp), CODEX_HOME=str(profile), CODEX_SQLITE_HOME=str(profile), CODEX_API_KEY='dummy', NO_PROXY='127.0.0.1,localhost')
            if not control:
                env.update(CODEX_TIMEZONE=TEST_TIMEZONE, TZ=TEST_TIMEZONE)
            else:
                env.pop('CODEX_TIMEZONE', None)
                env.pop('TZ', None)
            node = subprocess.run(['node', '-p', 'Intl.DateTimeFormat().resolvedOptions().timeZone'], env=env, capture_output=True, text=True, check=True)
            node_timezone = node.stdout.strip()
            if not control:
                assert node_timezone == TEST_TIMEZONE, node.stdout
            url = f'http://127.0.0.1:{server.server_port}/v1'
            if env.get('CODEX_ASSISTANT_REAL_CLI'):
                env['CODEX_ASSISTANT_TEST_UPSTREAM'] = url
            cmd = [
                str(CLI),
                'exec',
                '-c', f'openai_base_url="{url}"',
                '-c', 'features.plugins=false',
                '--skip-git-repo-check',
                'Reply OK.',
            ]
            process = subprocess.Popen(cmd, env=env, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                stdout, stderr = process.communicate(timeout=TEST_TIMEOUT)
            except subprocess.TimeoutExpired:
                if os.name == 'nt':
                    subprocess.run(['taskkill', '/PID', str(process.pid), '/T', '/F'], capture_output=True, check=False)
                else:
                    process.kill()
                stdout, stderr = process.communicate(timeout=15)
                raise RuntimeError(f'Fixture backend timed out after {TEST_TIMEOUT:g}s: {stderr[-3000:]}')
            result = subprocess.CompletedProcess(cmd, process.returncode, stdout, stderr)
            if result.returncode:
                raise RuntimeError(f'Fixture backend failed: {result.stderr[-3000:]}')
            if len(requests) != 1:
                raise RuntimeError(f'Expected one local model request, received {len(requests)}')
            texts = [part.get('text', '') for item in requests[0].get('input', []) if item.get('type') == 'message' for part in item.get('content', []) if isinstance(part, dict)]
            context = '\n'.join(text for text in texts if '<environment_context>' in text)
            if control:
                expected_date = datetime.datetime.now(zoneinfo.ZoneInfo(node_timezone)).date().isoformat()
                assert node_timezone in context, context
                assert expected_date in context, context
                print(json.dumps({'control_timezone': node_timezone, 'request_date': expected_date, 'mock_endpoint': 'local only'}))
            else:
                expected_date = datetime.datetime.now(zoneinfo.ZoneInfo(TEST_TIMEZONE)).date().isoformat()
                assert TEST_TIMEZONE in context, context
                assert expected_date in context, context
                print(json.dumps({'node_timezone': node.stdout.strip(), 'request_timezone': TEST_TIMEZONE, 'request_date': expected_date, 'mock_endpoint': 'local only'}))
    finally:
        server.shutdown()
        server.server_close()


if __name__ == '__main__':
    main()
