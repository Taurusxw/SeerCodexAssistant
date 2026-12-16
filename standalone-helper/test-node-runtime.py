import gzip
import http.server
import ipaddress
import json
import os
from pathlib import Path
import select
import socket
import socketserver
import subprocess
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parent
RUNTIME = ROOT / 'target' / 'release' / 'node-runtime-v4'
WRAPPER = RUNTIME / 'codex-node-repl-zone.exe'
MODULE = RUNTIME / 'node-repl-proxy.cjs'
node_override = os.environ.get('NODE_REPL_NODE_PATH')
if node_override:
    NODE = Path(node_override)
else:
    node_root = Path(os.environ['LOCALAPPDATA']) / 'OpenAI/Codex/runtimes/cua_node'
    NODE = max(node_root.glob('*/bin/node.exe'), key=lambda path: path.stat().st_mtime)


def clean_env():
    excluded = {
        'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'NODE_OPTIONS',
        'NODE_PATH', 'NODE_REPL_NODE_MODULE_DIRS',
        'TZ', 'CODEX_TIMEZONE', 'CODEX_HOME', 'OPENAI_API_KEY', 'CODEX_API_KEY',
        'CODEX_ACCESS_TOKEN',
    }
    return {key: value for key, value in os.environ.items() if key.upper() not in excluded}


def read_exact(connection, length):
    data = b''
    while len(data) < length:
        part = connection.recv(length - len(data))
        if not part:
            raise EOFError()
        data += part
    return data


class SocksHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        try:
            version, count = read_exact(self.request, 2)
            read_exact(self.request, count)
            self.request.sendall(b'\x05\x00')
            version, command, reserved, kind = read_exact(self.request, 4)
            if kind == 1:
                host = socket.inet_ntop(socket.AF_INET, read_exact(self.request, 4))
            elif kind == 3:
                host = read_exact(self.request, read_exact(self.request, 1)[0]).decode()
            elif kind == 4:
                host = socket.inet_ntop(socket.AF_INET6, read_exact(self.request, 16))
            else:
                return
            port = int.from_bytes(read_exact(self.request, 2), 'big')
            if command != 1 or not ipaddress.ip_address(host).is_loopback:
                return
            self.server.connections.append((host, port))
            with socket.create_connection((host, port), timeout=4) as remote:
                self.request.sendall(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
                while True:
                    readable, _, _ = select.select([self.request, remote], [], [], 4)
                    if not readable:
                        return
                    for source in readable:
                        data = source.recv(65536)
                        if not data:
                            return
                        (remote if source is self.request else self.request).sendall(data)
        except (OSError, EOFError, ValueError):
            return


class SocksServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


class HttpHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def do_GET(self):
        self.server.requests.append(self.path)
        body = b'{"ok":true}'
        status = 200
        if self.path == '/redirect':
            status, body = 302, b''
        elif self.path in ('/204', '/205', '/304'):
            status, body = int(self.path[1:]), b''
        elif self.path == '/gzip':
            body = gzip.compress(body)
        self.send_response(status)
        if status == 302:
            self.send_header('Location', '/ok')
        if self.path == '/gzip':
            self.send_header('Content-Encoding', 'gzip')
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Connection', 'close')
        self.end_headers()
        if body:
            self.wfile.write(body)
        self.close_connection = True

    def log_message(self, *args):
        pass


class NodeRuntimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.http = http.server.ThreadingHTTPServer(('127.0.0.1', 0), HttpHandler)
        cls.http.requests = []
        cls.proxy = SocksServer(('127.0.0.1', 0), SocksHandler)
        cls.proxy.connections = []
        for server in (cls.http, cls.proxy):
            threading.Thread(target=server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        for server in (cls.http, cls.proxy):
            server.shutdown()
            server.server_close()

    def node(self, code, no_proxy='', proxy=None):
        env = clean_env()
        env.update({
            'TZ': 'America/Los_Angeles',
            'ALL_PROXY': proxy or f'socks5h://127.0.0.1:{self.proxy.server_address[1]}',
            'NO_PROXY': no_proxy,
        })
        result = subprocess.run(
            [str(NODE), '--require', str(MODULE), '-e', code], env=env,
            capture_output=True, text=True, timeout=10,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_native_fetch_redirect_compression_and_empty_responses(self):
        origin = f'http://127.0.0.1:{self.http.server_port}'
        code = '''(async () => {
          const output = [];
          for (const route of ['/redirect', '/gzip', '/204', '/205', '/304']) {
            const response = await fetch(ORIGIN + route);
            const body = await response.text();
            output.push({status: response.status, body, url: response.url});
          }
          const manual = await fetch(ORIGIN + '/redirect', {redirect: 'manual'});
          output.push({status: manual.status});
          await manual.body.cancel();
          console.log(JSON.stringify(output));
        })().catch(error => {console.error(error); process.exitCode = 1;});'''
        result = self.node(code.replace('ORIGIN', json.dumps(origin)))
        self.assertEqual([item['status'] for item in result], [200, 200, 204, 205, 304, 302])
        self.assertEqual(result[0]['url'], origin + '/ok')
        self.assertEqual(result[0]['body'], '{"ok":true}')
        self.assertEqual(result[1]['body'], '{"ok":true}')
        self.assertTrue(all(item['body'] == '' for item in result[2:5]))

    def test_proxy_and_no_proxy_apply_to_http_and_fetch(self):
        url = json.dumps(f'http://127.0.0.1:{self.http.server_port}/ok')
        before = len(self.proxy.connections)
        code = '''(async () => {
          const body = await new Promise((resolve, reject) => {
            require('node:http').get(URL, response => {
              let text = ''; response.setEncoding('utf8');
              response.on('data', value => {text += value;});
              response.on('end', () => resolve(text));
            }).on('error', reject);
          });
          const second = await (await fetch(URL)).text();
          console.log(JSON.stringify([body, second]));
        })().catch(error => {console.error(error); process.exitCode = 1;});'''
        expected = ['{"ok":true}', '{"ok":true}']
        code = code.replace('URL', url)
        self.assertEqual(self.node(code), expected)
        self.assertEqual(self.proxy.connections[before:], [self.http.server_address] * 2)
        self.assertEqual(self.node(code, no_proxy='localhost,127.0.0.1,::1'), expected)
        self.assertEqual(len(self.proxy.connections), before + 2)

    def test_proxy_failure_does_not_fall_back_to_direct(self):
        url = json.dumps(f'http://127.0.0.1:{self.http.server_port}/must-not-connect-directly')
        with socket.socket() as closed:
            closed.bind(('127.0.0.1', 0))
            proxy = f'socks5h://127.0.0.1:{closed.getsockname()[1]}'
            code = '''Promise.all([
              new Promise(resolve => require('node:http').get(URL, () => resolve(false))
                .on('error', () => resolve(true))),
              fetch(URL).then(() => false, () => true),
            ]).then(results => console.log(JSON.stringify(results)))'''
            self.assertEqual(self.node(code.replace('URL', url), proxy=proxy), [True, True])
        self.assertNotIn('/must-not-connect-directly', self.http.requests)

    def test_runtime_config_errors_stop_the_wrapper(self):
        valid = {
            'schema_version': 1, 'timezone': 'America/Los_Angeles',
            'http_proxy': 'socks5h://127.0.0.1:54770',
            'https_proxy': 'socks5h://127.0.0.1:54770',
            'all_proxy': 'socks5h://127.0.0.1:54770', 'no_proxy': 'localhost',
        }
        cases = {
            'missing': None, 'malformed': '{invalid', 'incomplete': '{}',
            'unknown_timezone': json.dumps(dict(valid, timezone='Not/A_Timezone')),
            'split_proxy': json.dumps(dict(valid, http_proxy='socks5h://127.0.0.1:1')),
        }
        for name, content in cases.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory(prefix='codex1-config-test-') as tmp:
                if content is not None:
                    (Path(tmp) / 'codex1-runtime.json').write_text(content, encoding='utf-8')
                env = clean_env()
                env.update(CODEX_HOME=tmp, NODE_REPL_NODE_PATH=str(NODE))
                result = subprocess.run([str(WRAPPER)], input='', env=env, capture_output=True,
                                        text=True, timeout=6, creationflags=subprocess.CREATE_NO_WINDOW)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertIn('Codex1 Node runtime:', result.stderr)

    def test_preflight_rejects_unknown_timezone(self):
        powershell = Path(os.environ['WINDIR']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
        result = subprocess.run([
            str(powershell), '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
            str(ROOT.parent / 'start-codex1.ps1'), '-TimeZone', 'Not/A_Timezone',
        ], capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=10,
           creationflags=subprocess.CREATE_NO_WINDOW)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Unknown IANA timezone', result.stderr)
        self.assertNotIn('validated', result.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
