"""Fake provider stacks and real Windows Jobs; no installed VPN or account data."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import types
import unittest
from unittest.mock import patch, MagicMock
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from proxy import runtime, providers
from vpn365 import catalog
from clash.catalog import InvalidAssociationTimeZone, read_state
import psutil

ROOT = Path(__file__).resolve().parents[1] / ".runtime" / "proxy-tests"
SECRET = "fixture-encrypted-bootstrap-never-persist"
ENGINE = """import json, socket, sys, time, subprocess
value = json.load(sys.stdin)
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], creationflags=subprocess.CREATE_NO_WINDOW)
sock = socket.socket()
port = value['listeners'][0]['port'] if value.get('listeners') else value['port']
sock.bind(('127.0.0.1', port))
sock.listen()
time.sleep(60)
"""


def fake_sdk():
    sdk = types.ModuleType("vpn365.sdk")
    sdk.read_regions = lambda: [
        {"Tag": "us-tag", "Label": "美国", "Country": "US"},
        {"Tag": "jp-tag", "Label": "日本", "Country": "JP"},
    ]
    sdk.prepare_worker = lambda tag, port: {"tag": tag, "port": port, "encrypted": SECRET}
    sdk.worker_command = lambda path: [sys.executable, "-u", "-c", ENGINE]
    sdk.reserved_ports = lambda: {57777, 50000}
    sdk.ReservedPortWatch = lambda: types.SimpleNamespace(ports=lambda: sdk.reserved_ports())
    return sdk


def install_fake_sdk():
    import vpn365
    sdk = fake_sdk()
    sys.modules["vpn365.sdk"] = sdk
    vpn365.sdk = sdk
    providers.routing.stage_geoip = lambda source, path: None
    providers.clash.engine_path = lambda: Path(sys.executable)
    original = subprocess.Popen
    def fake_router(command, *args, **kwargs):
        if isinstance(command, list) and command[-2:] == ['-f', '-']:
            command = [sys.executable, '-u', '-c', ENGINE]
        return original(command, *args, **kwargs)
    runtime.subprocess.Popen = fake_router
    return sdk


class ProxyTests(unittest.TestCase):
    def setUp(self):
        self.path = ROOT / uuid.uuid4().hex
        self.path.mkdir(parents=True)
        self.sessions = []
        self.owners = []
        import vpn365
        self.sdk = fake_sdk()
        self.modules = patch.dict(sys.modules, {"vpn365.sdk": self.sdk})
        self.attribute = patch.object(vpn365, "sdk", self.sdk, create=True)
        self.modules.start()
        self.attribute.start()

    def tearDown(self):
        for args, _ in self.sessions:
            runtime.stop(args)
        for owner in self.owners:
            if owner.poll() is None:
                owner.terminate()
            owner.wait(timeout=5)
        self.attribute.stop()
        self.modules.stop()
        self.assertEqual(self.path.resolve().parent, ROOT.resolve())
        shutil.rmtree(self.path)

    def args(self, profile="first", environment="365vpn-us", session=None, owner=None):
        return argparse.Namespace(
            state_root=self.path / profile / "clash-runtime", clash_root=self.path / "no-clash",
            environment=environment, session=session, owner_pid=owner or os.getpid(),
        )

    def start(self, args):
        original = subprocess.Popen
        def popen(command, *values, **keywords):
            if isinstance(command, list) and str(Path(runtime.__file__)) in command:
                command = list(command)
                index = command.index(str(Path(runtime.__file__)))
                command[index] = str(Path(__file__).resolve())
                command[index + 1] = "fake-daemon"
            return original(command, *values, **keywords)
        with patch.object(runtime.subprocess, "Popen", side_effect=popen):
            result = runtime.start(args)
        args.session = result["SessionId"]
        self.sessions.append((args, result))
        return result

    def test_provider_switch_and_two_profile_memory(self):
        root = self.args().state_root
        other = self.args("second").state_root
        providers.remember(root, "ea-us", "America/Los_Angeles", "192.0.2.1", "clash")
        providers.remember(root, "365vpn-jp", "Asia/Tokyo", "192.0.2.2", "Tokyo")
        providers.remember(other, "365vpn-us", "America/New_York", "192.0.2.3", "New York")
        clash_rows = [{"EnvironmentId": "ea-us"}, {"EnvironmentId": "ytoo-us-02"}]
        with patch.object(providers.clash, "candidates", return_value=clash_rows):
            rows = providers.candidates(self.path, root)
        self.assertEqual([r["EnvironmentId"] for r in rows if r["IsPreferred"]], ["365vpn-jp"])
        japan = next(r for r in rows if r["EnvironmentId"] == "365vpn-jp")
        self.assertEqual((japan["Source"], japan["Region"], japan["TimeZone"]), ("365vpn", "日本", "Asia/Tokyo"))
        self.assertEqual(read_state(root)["environments"]["ea-us"]["ip"], "192.0.2.1")
        self.assertEqual(read_state(other)["selected_id"], "365vpn-us")
        self.assertNotIn("365vpn-jp", read_state(other)["environments"])
        with patch.object(providers.clash, "candidates", return_value=clash_rows):
            self.assertEqual(len(providers.candidates(self.path, root, clash_only=True)), 2)

    def test_unavailable_native_catalog_keeps_clash_available(self):
        (self.path / "Country.mmdb").touch()
        clash_rows = [{"EnvironmentId": "ea-us", "IsSelectable": True}, {"EnvironmentId": "ytoo-us-02", "IsSelectable": True}]
        for error in (ValueError("365VPN 尚未登录。"), OSError("fixture unreadable"), ImportError("fixture missing")):
            with patch.object(self.sdk, "read_regions", side_effect=error), patch.object(
                providers.clash, "engine_path", return_value=Path(sys.executable)
            ), patch.object(providers.clash, "candidates", return_value=clash_rows):
                rows = providers.candidates(self.path, self.args().state_root, refresh=True)
            self.assertTrue(all(r["IsSelectable"] for r in rows[:2]))
            self.assertEqual({r["EnvironmentId"] for r in rows[2:]}, {"365vpn-us", "365vpn-sg", "365vpn-jp"})
            self.assertTrue(all(not r["IsSelectable"] and r["Description"] for r in rows[2:]))
            self.assertNotIn("fixture unreadable", json.dumps(rows))

    def test_shared_router_assets_disable_and_restore_both_sources(self):
        state = self.args().state_root
        def clash_rows(*args):
            return [{"EnvironmentId": "ea-us", "IsSelectable": True}]

        with patch.object(providers.clash, "candidates", side_effect=clash_rows), patch.object(
            providers.clash, "engine_path", return_value=Path(sys.executable)
        ) as engine:
            for only in (False, True):
                rows = providers.candidates(self.path, state, clash_only=only)
                self.assertTrue(rows)
                self.assertTrue(all(not row["IsSelectable"] and "Country.mmdb" in row["Summary"] for row in rows))
            (self.path / "Country.mmdb").touch()
            self.assertTrue(all(row["IsSelectable"] for row in providers.candidates(self.path, state)))
            engine.side_effect = ValueError("未找到 Clash Verge 的代理内核")
            rows = providers.candidates(self.path, state)
            self.assertTrue(any(row["EnvironmentId"].startswith("365vpn-") for row in rows))
            self.assertTrue(all(not row["IsSelectable"] and "代理内核" in row["Summary"] for row in rows))

    def test_association_rejects_invalid_timezone_before_writing(self):
        root = self.args().state_root
        for zone in (None, "", "../../outside", "Invalid/Unknown"):
            with self.assertRaises(InvalidAssociationTimeZone):
                providers.remember(root, "ea-us", zone, "192.0.2.1", "fixture")
        self.assertFalse(root.exists())
        providers.remember(root, "ea-us", "UTC", "192.0.2.1", "fixture")
        self.assertEqual(read_state(root)["environments"]["ea-us"]["timezone"], "UTC")

    def test_association_reuses_current_owned_session_without_catalog_query(self):
        root = self.args().state_root
        identifier = str(uuid.uuid4())
        path = runtime.session_path(root, identifier)
        path.mkdir(parents=True)
        pid = os.getpid()
        (path / "ready.json").write_text(json.dumps({
            "Status": "ready", "SessionId": identifier, "Source": "365vpn",
            "EnvironmentId": "365vpn-jp", "ProfileDir": str(root.parent),
            "LauncherPid": pid, "SupervisorPid": pid, "EnginePids": [pid],
        }), encoding="utf-8")
        with patch.object(providers.vpn365, "get_region", side_effect=AssertionError("repeat catalog query")):
            with self.assertRaises(ValueError):
                providers.remember(root, "365vpn-jp", "Asia/Tokyo", "192.0.2.1", "fixture",
                                   session=identifier, owner_pid=pid + 1)
            self.assertFalse((root / "environments.json").exists())
            providers.remember(root, "365vpn-jp", "Asia/Tokyo", "192.0.2.1", "fixture",
                               session=identifier, owner_pid=pid)
        self.assertEqual(read_state(root)["environments"]["365vpn-jp"]["timezone"], "Asia/Tokyo")

    def test_manual_check_stops_owned_session_before_saving_without_selecting_it(self):
        args = self.args(environment="365vpn-jp")
        args.timezone, args.ip, args.location = "Asia/Tokyo", "192.0.2.8", "fixture"
        providers.remember(args.state_root, "ea-us", "UTC", "192.0.2.7", "previous")
        self.start(args)
        session = runtime.session_path(args.state_root, args.session)
        with patch.object(providers.vpn365, "get_region", side_effect=AssertionError("repeat catalog query")):
            self.assertEqual(runtime.finish_check(args), {"Status": "saved"})
        self.assertFalse(session.exists())
        state = read_state(args.state_root)
        self.assertEqual(state["selected_id"], "ea-us")
        self.assertEqual(state["environments"]["365vpn-jp"]["timezone"], "Asia/Tokyo")

    def test_manual_check_stop_failure_preserves_state_and_rejects_mismatched_receipt(self):
        args = self.args(environment="365vpn-jp")
        args.timezone, args.ip, args.location = "Asia/Tokyo", "192.0.2.8", "fixture"
        self.start(args)
        state = args.state_root / "environments.json"
        with patch.object(runtime, "stop", side_effect=runtime.ProxyStopTimeout("fixture stop")) as stop:
            with self.assertRaises(runtime.ProxyStopTimeout):
                runtime.finish_check(args)
            self.assertFalse(state.exists())
            providers.remember(args.state_root, "ea-us", "UTC", "192.0.2.7", "previous")
            before = state.read_bytes()
            with self.assertRaises(runtime.ProxyStopTimeout):
                runtime.finish_check(args)
            self.assertEqual(state.read_bytes(), before)
            self.assertEqual(stop.call_count, 2)
            args.environment = "365vpn-us"
            with self.assertRaisesRegex(ValueError, "不一致"):
                runtime.finish_check(args)
            self.assertEqual(stop.call_count, 2)

    def test_reserved_ports_and_bootstrap_boundary(self):
        self.assertEqual(providers.reserved_ports("365vpn-us"), {57777, 50000})
        socket = MagicMock()
        socket.__enter__.return_value = socket
        socket.getsockname.side_effect = [("127.0.0.1", port) for port in (57777, 50000, 50001)]
        with patch.object(runtime.socket, "socket", return_value=socket):
            self.assertEqual(runtime.reserve_port({57777, 50000}), 50001)
        with patch.object(providers.routing, 'stage_geoip'), patch.object(providers.clash, 'engine_path', return_value=Path(sys.executable)):
            steps, public = providers.prepare("365vpn-jp", self.path, self.path, 50001, upstream_port=50002)
        command, value = steps[0].command, steps[0].bootstrap
        self.assertIn("--job-supervised", command)
        self.assertEqual(value["tag"], "jp-tag")
        self.assertNotIn(SECRET, " ".join(command))
        self.assertEqual(value["encrypted"], SECRET)
        self.assertEqual((public['Label'], public['Region'], public['ExpectedCountry']), ('365VPN · 日本','日本','JP'))
        self.assertEqual([step.port for step in steps], [50002, 50001])
        self.assertEqual(steps[-1].bootstrap['proxies'][0]['port'], 50002)
        self.assertEqual(public['RoutingSha256'], providers.routing.load_policy().digest)
        self.assertNotIn(SECRET, json.dumps(public))

    def test_catalog_cache_invalidates_for_source_state_binary_and_expiry(self):
        source=self.path/'source'
        profiles=source/'profiles'
        profiles.mkdir(parents=True)
        (source / "Country.mmdb").touch()
        config=profiles/'fixture.yaml'
        config.write_text('fixture source')
        appdata=self.path/'appdata'
        login=appdata/'365VPN/.config.dat'
        login.parent.mkdir(parents=True)
        login.write_bytes(b'fixture-encrypted-login')
        programs=self.path/'programs'
        core=programs/'365VPN/core.dll'
        core.parent.mkdir(parents=True)
        core.write_bytes(b'fixture-native-code')
        state=self.args().state_root
        rows=[{"EnvironmentId":"ea-us","IsSelectable":True}]
        with patch.dict(os.environ,APPDATA=str(appdata),ProgramW6432=str(programs)), \
                patch.object(providers.clash,'engine_path',return_value=core), \
                patch.object(providers.clash,'candidates',return_value=rows) as scan:
            first=providers.candidates(source,state)
            self.assertEqual(first,providers.candidates(source,state))
            self.assertEqual(scan.call_count,1)
            for changed in (config,login,core):
                changed.write_bytes(changed.read_bytes()+b'changed')
                providers.candidates(source,state)
            self.assertEqual(scan.call_count,4)
            bridge=core.with_name('365vpn.dll')
            bridge.write_bytes(b'fixture-proxy-bridge')
            providers.candidates(source,state)
            bridge.write_bytes(b'updated-fixture-proxy-bridge')
            providers.candidates(source,state)
            self.assertEqual(scan.call_count,6)
            providers.remember(state,'365vpn-jp','Asia/Tokyo','192.0.2.1','Tokyo')
            updated=providers.candidates(source,state)
            japan=next(row for row in updated if row['EnvironmentId']=='365vpn-jp')
            self.assertTrue(japan['IsPreferred'])
            self.assertEqual((japan['TimeZone'],japan['GeoIpText']),('Asia/Tokyo','192.0.2.1'))
            self.assertEqual(scan.call_count,6)
            providers.candidates(source,state,refresh=True)
            self.assertEqual(scan.call_count,7)
            now=time.time()
            with patch.object(providers.time,'time',return_value=now+61):
                providers.candidates(source,state)
            self.assertEqual(scan.call_count,8)
        text=(state/'catalog-cache.json').read_text(encoding='utf-8')
        for secret in (SECRET,'fixture-encrypted-login','fixture-native-code'):
            self.assertNotIn(secret,text)

    def test_unwritable_or_corrupt_display_cache_does_not_block_live_candidates(self):
        (self.path / "Country.mmdb").touch()
        root=self.args().state_root
        root.mkdir(parents=True)
        (root/'catalog-cache.json').write_text('broken JSON')
        with patch.object(providers.clash,'engine_path',return_value=Path(sys.executable)), \
                patch.object(providers.clash,'candidates',return_value=[]), \
                patch.object(providers.clash,'atomic_json',side_effect=PermissionError):
            rows=providers.candidates(self.path,root)
        self.assertEqual(len(rows),2)
        self.assertTrue(all(row['IsSelectable'] for row in rows))

    def test_locked_catalog_write_keeps_original_and_removes_only_its_pending_file(self):
        path = self.path / 'catalog-cache.json'
        path.write_text('{"value":"original"}', encoding='utf-8')
        unrelated = self.path / 'catalog-cache.json.other.pending'
        unrelated.write_text('another writer', encoding='utf-8')
        with path.open('rb'):
            with self.assertRaises(PermissionError):
                providers.clash.atomic_json(path, {'value': 'replacement'})
        self.assertEqual(json.loads(path.read_text(encoding='utf-8')), {'value': 'original'})
        self.assertEqual(list(self.path.glob('*.pending')), [unrelated])
        providers.clash.atomic_json(path, {'value': 'replacement'})
        self.assertEqual(json.loads(path.read_text(encoding='utf-8')), {'value': 'replacement'})
        self.assertEqual(unrelated.read_text(encoding='utf-8'), 'another writer')
        self.assertEqual(list(self.path.glob('*.pending')), [unrelated])

    def test_cleanup_tolerates_cache_deleted_during_enumeration(self):
        root=self.args().state_root
        path=runtime.session_path(root,str(uuid.uuid4()))
        path.mkdir(parents=True)
        cache=path/'.config.dat'
        cache.write_bytes(b'fixture-encrypted-cache')
        (path/'ready.json').write_text('{}')
        unlink=os.unlink
        def concurrently_deleted(filename,*args,**kwargs):
            if Path(filename)==cache:
                unlink(filename,*args,**kwargs)
            return unlink(filename,*args,**kwargs)
        with patch.object(shutil.os,'unlink',side_effect=concurrently_deleted):
            runtime.remove_session(root,path)
        self.assertFalse(path.exists())

    def test_prune_checks_session_ownership_and_keeps_live_or_recent_sessions(self):
        root = self.args().state_root
        now = time.time()

        def fixture(*, owner=400004, profile=None, old=True, unexpected=False):
            path = runtime.session_path(root, str(uuid.uuid4()))
            path.mkdir(parents=True)
            (path / "ready.json").write_text(json.dumps({
                "Status": "ready", "SessionId": path.name, "Source": "365vpn",
                "ProfileDir": str(profile or root.parent),
                "SupervisorPid": 400001, "EnginePid": 400002, "EnginePids": [400002, 400003],
            }), encoding="utf-8")
            for name in ("owner.json", "owner-ack.json"):
                (path / name).write_text(json.dumps({"pid": owner}), encoding="utf-8")
            (path / ".config.dat").write_bytes(b"fixture encrypted cache")
            if unexpected:
                (path / "local-notes.txt").write_text("keep")
            if old:
                for item in (*path.iterdir(), path):
                    os.utime(item, (now - 7200, now - 7200))
            return path

        orphan = fixture()
        active = fixture(owner=os.getpid())
        recent = fixture(old=False)
        other = fixture(profile=self.path / "second")
        unknown = fixture(unexpected=True)
        linked = fixture()
        outside = self.path / "outside"
        outside.mkdir()
        (outside / "keep.txt").write_text("outside")
        (linked / "app").symlink_to(outside, target_is_directory=True)
        os.utime(linked, (now - 7200, now - 7200))
        with patch.object(psutil, "pid_exists", side_effect=lambda pid: pid == os.getpid()):
            result = runtime.prune_sessions(root, now)
        self.assertEqual(result["Removed"], [orphan.name])
        self.assertEqual({row["SessionId"] for row in result["Deferred"]}, {other.name, unknown.name, linked.name})
        self.assertFalse(orphan.exists())
        self.assertTrue(all(path.is_dir() for path in (active, recent, other, unknown, linked)))
        self.assertEqual((outside / "keep.txt").read_text(), "outside")

    def test_prune_verified_failed_start_but_keep_live_or_legacy_receipts(self):
        root = self.args().state_root
        now = time.time()

        def fixture(*, engine=None, legacy=False):
            path = runtime.session_path(root, str(uuid.uuid4()))
            path.mkdir(parents=True)
            receipt = {"Status": "failed"}
            if not legacy:
                receipt.update(SessionId=path.name, Source="365vpn", ProfileDir=str(root.parent),
                               LauncherPid=400001, SupervisorPid=400002,
                               EnginePids=[] if engine is None else [engine])
            (path / "failed.json").write_text(json.dumps(receipt), encoding="utf-8")
            (path / ".config.dat").write_bytes(b"fixture encrypted cache")
            for item in (*path.iterdir(), path):
                os.utime(item, (now - 7200, now - 7200))
            return path

        failed = fixture()
        alive = fixture(engine=os.getpid())
        legacy = fixture(legacy=True)
        with patch.object(psutil, "pid_exists", side_effect=lambda pid: pid == os.getpid()):
            result = runtime.prune_sessions(root, now)
        self.assertEqual(result["Removed"], [failed.name])
        self.assertEqual([item["SessionId"] for item in result["Deferred"]], [legacy.name])
        self.assertTrue(alive.is_dir())

    def test_failed_start_restores_receipt_if_removal_only_partially_succeeds(self):
        args = self.args(session=str(uuid.uuid4()))
        path = runtime.session_path(args.state_root, args.session)
        path.mkdir(parents=True)
        receipt = path / "failed.json"

        def partial_cleanup(root, failed):
            self.assertEqual((root, failed), (args.state_root, path))
            receipt.unlink()
            raise PermissionError("fixture file remains busy")

        with patch.object(runtime, "Job") as job, \
                patch.object(providers, "prepare", side_effect=ValueError(SECRET)), \
                patch.object(runtime.time, "sleep"), \
                patch.object(runtime, "remove_session", side_effect=partial_cleanup):
            with self.assertRaises(PermissionError):
                runtime.daemon(args)
        job.return_value.close.assert_called_once_with()
        saved = json.loads(receipt.read_text(encoding="utf-8"))
        self.assertEqual(saved["SessionId"], args.session)
        self.assertEqual(saved["LauncherPid"], os.getpid())
        self.assertEqual(saved["EnginePids"], [])
        self.assertNotIn(SECRET, json.dumps(saved))

    def test_supervisor_spawn_failure_leaves_no_session_directory(self):
        args = self.args()
        with patch.object(runtime.subprocess, "Popen", side_effect=OSError("fixture spawn failed")):
            with self.assertRaises(OSError):
                runtime.start(args)
        self.assertEqual(list((args.state_root / "sessions").iterdir()), [])

    def test_two_owned_jobs_wrong_profile_stop_and_credentials(self):
        first = self.args()
        second = self.args("second", "365vpn-jp")
        results = [self.start(first), self.start(second)]
        self.assertNotEqual(results[0]["Port"], results[1]["Port"])
        processes = [psutil.Process(result["EnginePid"]) for result in results]
        children = []
        for args, result, process in zip((first, second), results, processes):
            self.assertEqual(Path(result["ProfileDir"]), args.state_root.parent.resolve())
            self.assertEqual(result["Source"], "365vpn")
            self.assertEqual(result["ExpectedCountry"], "US" if args is first else "JP")
            self.assertNotIn(result["Port"], self.sdk.reserved_ports())
            self.assertNotIn(SECRET, " ".join(process.cmdline()))
            self.assertEqual(len(result['EnginePids']), 2)
            self.assertNotEqual(result['Port'], result['UpstreamPort'])
            children.append(process.children())
            for file in runtime.session_path(args.state_root, args.session).rglob("*"):
                if file.is_file():
                    self.assertNotIn(SECRET.encode(), file.read_bytes())
        self.assertTrue(all(children))
        wrong = self.args("second", session=first.session)
        runtime.stop(wrong)
        self.assertTrue(processes[0].is_running())
        runtime.stop(first)
        processes[0].wait(timeout=5)
        for pid in results[0]['EnginePids']:
            self.assertFalse(psutil.pid_exists(pid))
        for child in children[0]:
            child.wait(timeout=5)
        self.assertTrue(processes[1].is_running())
        runtime.stop(second)
        processes[1].wait(timeout=5)
        for child in children[1]:
            child.wait(timeout=5)

    def test_owner_handover_exit_cleans_job(self):
        args = self.args()
        result = self.start(args)
        process = psutil.Process(result["EnginePid"])
        children = process.children()
        owner = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"], creationflags=runtime.NO_WINDOW)
        self.owners.append(owner)
        handover = self.args(session=args.session, owner=owner.pid)
        runtime.attach(handover)
        path = runtime.session_path(args.state_root, args.session)
        ack = json.loads((path / "owner-ack.json").read_text(encoding="utf-8"))
        self.assertEqual(ack, {"pid": owner.pid, "created": psutil.Process(owner.pid).create_time()})
        owner.terminate()
        owner.wait(timeout=5)
        deadline = time.monotonic() + 6
        while path.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(path.exists())
        process.wait(timeout=5)
        for child in children:
            child.wait(timeout=5)

    def test_new_global_port_stops_the_job(self):
        for field in ("Port", "UpstreamPort"):
            with self.subTest(port=field):
                args = self.args(profile=field)
                result = self.start(args)
                processes = [psutil.Process(pid) for pid in result["EnginePids"]]
                pending = args.state_root / "port.pending"
                pending.write_text(str(result[field]), encoding="ascii")
                pending.replace(args.state_root / "fixture-reserved-port")
                for process in processes:
                    process.wait(timeout=5)


if __name__ == "__main__" and len(sys.argv) > 1 and sys.argv[1] == "fake-daemon":
    sdk = install_fake_sdk()
    parser = argparse.ArgumentParser()
    parser.add_argument("action")
    parser.add_argument("--environment")
    parser.add_argument("--session")
    parser.add_argument("--owner-pid", type=int)
    parser.add_argument("--clash-root", type=Path)
    parser.add_argument("--state-root", type=Path)
    args = parser.parse_args()
    original_ports = sdk.reserved_ports

    def fixture_ports():
        try:
            value = (args.state_root / "fixture-reserved-port").read_text(encoding="ascii")
        except FileNotFoundError:
            return original_ports()
        return original_ports() | {int(value)}

    sdk.reserved_ports = fixture_ports
    runtime.daemon(args)
elif __name__ == "__main__":
    unittest.main()
