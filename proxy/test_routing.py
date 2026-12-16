"""Exercise shared routing with a real core and local, instrumented destinations."""
from __future__ import annotations

import http.server
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import select
import shutil
import socket
import socketserver
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import patch
import uuid
import psutil

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from clash import catalog
from proxy import providers, routing

ROOT = Path(__file__).resolve().parents[1]


def exact(sock, length):
    result = b""
    while len(result) < length:
        chunk = sock.recv(length - len(result))
        if not chunk:
            raise EOFError()
        result += chunk
    return result


class Echo(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"route": self.server.label}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class Socks(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        try:
            version, count = exact(self.request, 2)
            exact(self.request, count)
            self.request.sendall(b"\x05\x00")
            version, command, reserved, kind = exact(self.request, 4)
            if kind == 3:
                host = exact(self.request, exact(self.request, 1)[0]).decode()
            elif kind == 1:
                host = socket.inet_ntoa(exact(self.request, 4))
            else:
                return
            port = int.from_bytes(exact(self.request, 2), "big")
            self.server.destinations.append((host, port))
            if self.server.reject:
                self.request.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
                return
            with socket.create_connection(self.server.echo, timeout=3) as upstream:
                self.request.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
                while True:
                    ready, _, _ = select.select([self.request, upstream], [], [], 4)
                    if not ready:
                        return
                    for source in ready:
                        data = source.recv(65536)
                        if not data:
                            return
                        (upstream if source is self.request else self.request).sendall(data)
        except (OSError, EOFError):
            pass


class TcpServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


class RoutingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = ROOT / ".runtime/routing-tests" / uuid.uuid4().hex
        cls.directory.mkdir(parents=True)
        routing.stage_geoip(catalog.clash_root(), cls.directory)
        cls.direct = http.server.ThreadingHTTPServer(("127.0.0.2", 0), Echo)
        cls.direct.label = "direct"
        cls.remote = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Echo)
        cls.remote.label = "selected-node"
        cls.socks = TcpServer(("127.0.0.1", 0), Socks)
        cls.socks.destinations = []
        cls.socks.reject = False
        cls.socks.echo = cls.remote.server_address
        cls.servers = [cls.direct, cls.remote, cls.socks]
        cls.lan = None
        for addresses in psutil.net_if_addrs().values():
            for address in addresses:
                if address.family == socket.AF_INET:
                    ip = ipaddress.ip_address(address.address)
                    if ip.is_private and not ip.is_loopback and not ip.is_link_local:
                        cls.lan = http.server.ThreadingHTTPServer((address.address, 0), Echo)
                        cls.lan.label = 'direct'
                        cls.servers.append(cls.lan)
                        break
            if cls.lan:
                break
        for server in cls.servers:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        with socket.socket() as reserved:
            reserved.bind(("127.0.0.1", 0))
            cls.port = reserved.getsockname()[1]
        config = routing.engine_config({"type": "socks5", "server": "127.0.0.1",
                                        "port": cls.socks.server_address[1], "udp": False}, cls.port)
        config["dns"]["enable"] = False
        cls.core = subprocess.Popen([str(catalog.engine_path()), "-d", str(cls.directory), "-f", "-"],
                                    stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW)
        cls.core.stdin.write(json.dumps(config).encode())
        cls.core.stdin.close()
        end = time.monotonic() + 5
        while time.monotonic() < end:
            if cls.core.poll() is not None:
                raise RuntimeError("The routing fixture core failed to start.")
            try:
                with socket.create_connection(("127.0.0.1", cls.port), timeout=.1):
                    return
            except OSError:
                time.sleep(.03)
        raise RuntimeError("The routing fixture did not become ready.")

    @classmethod
    def tearDownClass(cls):
        cls.core.terminate()
        cls.core.wait(timeout=4)
        for server in cls.servers:
            server.shutdown()
            server.server_close()
        assert cls.directory.parent == (ROOT / ".runtime/routing-tests").resolve()
        shutil.rmtree(cls.directory)

    def request(self, host, port, socks=False):
        route = ["--socks5-hostname", f"127.0.0.1:{self.port}"] if socks else ["--proxy", f"http://127.0.0.1:{self.port}"]
        env = {k: v for k, v in os.environ.items() if k.upper() not in {"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"}}
        return subprocess.run(["curl.exe", *route, "--noproxy", "", "--max-time", "4", "--silent", "--fail-with-body",
                               "http://" + host + ":" + str(port) + "/routing"],
                              env=env, capture_output=True, timeout=6)

    def test_geoip_source_keeps_custom_directory_and_falls_back_to_verge(self):
        fixture = self.directory / "geoip-selection"
        default = fixture / "verge"
        custom = fixture / "custom"
        session = fixture / "session"
        local = fixture / "SeerCodexAssistant" / "mihomo" / "Country.mmdb"
        local.parent.mkdir(parents=True)
        for folder in (default, custom, session):
            folder.mkdir()
        (default / local.name).write_bytes(b"verge")
        (custom / local.name).write_bytes(b"custom")
        with patch.dict(os.environ, {"LOCALAPPDATA": str(fixture)}), \
                patch.object(catalog, "clash_root", return_value=default):
            self.assertEqual(routing.geoip_source(default), default / local.name)
            local.write_bytes(b"assistant")
            self.assertEqual(providers._routing_inputs(default)[0][-1], local)
            routing.stage_geoip(default, session)
            self.assertEqual((session / local.name).read_bytes(), b"assistant")
            self.assertEqual(routing.geoip_source(custom), custom / local.name)

    def test_http_and_socks_keep_local_traffic_off_selected_node(self):
        before = len(self.socks.destinations)
        for via_socks in [False, True]:
            reply = self.request("127.0.0.2", self.direct.server_port, via_socks)
            self.assertEqual(reply.returncode, 0, reply.stderr)
            self.assertEqual(json.loads(reply.stdout)["route"], "direct")
        self.assertEqual(len(self.socks.destinations), before)

    def test_lan_address_is_direct_for_http_and_socks(self):
        if self.lan is None:
            self.skipTest('This host has no assigned private LAN address.')
        before = len(self.socks.destinations)
        for via_socks in [False, True]:
            reply = self.request(*self.lan.server_address, socks=via_socks)
            self.assertEqual(reply.returncode, 0, reply.stderr)
            self.assertEqual(json.loads(reply.stdout)['route'], 'direct')
        self.assertEqual(len(self.socks.destinations), before)

    def test_model_traffic_uses_selected_outbound_and_failure_stays_local(self):
        for via_socks in [False, True]:
            reply = self.request("api.openai.invalid", self.direct.server_port, via_socks)
            self.assertEqual(reply.returncode, 0, reply.stderr)
            self.assertEqual(json.loads(reply.stdout)["route"], "selected-node")
        self.socks.reject = True
        try:
            reply = self.request("api.openai.invalid", self.direct.server_port)
            self.assertNotIn(b'"route": "direct"', reply.stdout)
            self.assertTrue(reply.returncode or b"502" in reply.stdout)
            direct = self.request("127.0.0.2", self.direct.server_port)
            self.assertEqual(json.loads(direct.stdout)["route"], "direct")
        finally:
            self.socks.reject = False

    def test_native_and_clash_sources_receive_the_same_destination_rules(self):
        spec = importlib.util.spec_from_file_location("fixture_sdk", ROOT / "proxy/test_runtime.py")
        module = importlib.util.module_from_spec(spec)
        exec(compile((ROOT / 'proxy/test_runtime.py').read_bytes(), str(ROOT / 'proxy/test_runtime.py'), 'exec'), module.__dict__)
        import vpn365
        with patch.dict(sys.modules, {"vpn365.sdk": module.fake_sdk()}), \
                patch.object(vpn365, "sdk", module.fake_sdk(), create=True), \
                patch.object(providers.routing, 'stage_geoip'), \
                patch.object(providers.clash, "find_node", return_value={"name": "fixture", "type": "socks5", "server": "127.0.0.1", "port": 9}):
            native, native_info = providers.prepare("365vpn-us", catalog.clash_root(), self.directory, 21001, upstream_port=21002)
            clash, clash_info = providers.prepare("ea-us", catalog.clash_root(), self.directory, 21003)
        self.assertEqual(native[-1].bootstrap["rules"], clash[-1].bootstrap["rules"])
        self.assertEqual(native[-1].bootstrap["dns"], clash[-1].bootstrap["dns"])
        self.assertEqual(native_info["RoutingSha256"], clash_info["RoutingSha256"])
        self.assertEqual((len(native), len(clash)), (2, 1))

    def test_node_fetch_and_http_reach_local_subnets_through_the_router(self):
        spec = importlib.util.spec_from_file_location("node_fixture", ROOT / "standalone-helper/test-node-runtime.py")
        module = importlib.util.module_from_spec(spec)
        source = ROOT / 'standalone-helper/test-node-runtime.py'
        exec(compile(source.read_bytes(), str(source), 'exec'), module.__dict__)
        url = json.dumps(f"http://127.0.0.2:{self.direct.server_port}/node")
        code = """(async()=>{
          const first=await(await fetch(URL)).json();
          const second=await new Promise((resolve,reject)=>require('http').get(URL,r=>{
            let body='';r.on('data',s=>body+=s);r.on('end',()=>resolve(JSON.parse(body)));
          }).on('error',reject));console.log(JSON.stringify([first,second]));
        })().catch(e=>{console.error(e);process.exit(1)});""".replace("URL", url)
        env = module.clean_env()
        env.update(ALL_PROXY=f"socks5h://127.0.0.1:{self.port}", NO_PROXY="localhost,127.0.0.1,::1",
                   TZ="America/Los_Angeles", NODE_REPL_NODE_MODULE_DIRS=str(module.NODE.parent / "node_modules"))
        before = len(self.socks.destinations)
        reply = subprocess.run([str(module.NODE), "--require", str(module.MODULE), "-e", code],
                               env=env, capture_output=True, timeout=8, creationflags=subprocess.CREATE_NO_WINDOW)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertEqual([v["route"] for v in json.loads(reply.stdout)], ["direct", "direct"])
        self.assertEqual(len(self.socks.destinations), before)


if __name__ == "__main__":
    unittest.main(verbosity=2)
