"""Fixture-based preset, credential-boundary and owned-process lifecycle checks."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import unittest
from unittest.mock import patch
import uuid

import psutil
import yaml

import catalog
import runtime
from clash import catalog as shared_catalog


TEST_ROOT = Path(__file__).resolve().parents[1] / ".runtime" / "clash-tests"


class EnvironmentTests(unittest.TestCase):
    def setUp(self):
        self.directory = TEST_ROOT / str(uuid.uuid4())
        self.source = self.directory / "source"
        self.state = self.directory / "state"
        (self.source / "profiles").mkdir(parents=True)
        self.us = {
            "name": "🇺🇸 高级 专线 美国 02", "type": "anytls",
            "server": "127.0.0.1", "port": 9, "password": "fixture-secret-never-persisted",
            "skip-cert-verify": True,
        }
        self.ea = {
            "name": "ea-果冻", "type": "vless", "server": "127.0.0.1", "port": 9,
            "uuid": "00000000-0000-0000-0000-000000000001",
        }
        profiles = {"current": "us", "items": [
            {"uid": "us", "name": "YToo", "file": "us.yaml"},
            {"uid": "ea", "name": "ea-guodong_clash_verge.yaml", "file": "ea.yaml"},
        ]}
        self.write(self.source / "profiles.yaml", profiles)
        self.write(self.source / "clash-verge.yaml", {
            "proxies": [self.us, {"name": "到期: fixture", "type": "anytls"}],
            "mixed-port": 7897, "tun": {"enable": True}, "secret": "fixture-controller-secret",
        })
        self.write(self.source / "profiles" / "ea.yaml", {"proxies": [self.ea]})
        shutil.copyfile(catalog.clash_root() / 'Country.mmdb', self.source / 'Country.mmdb')
        self.sessions = []
        self.owners = []

    def write(self, path, value):
        path.write_text(yaml.safe_dump(value, allow_unicode=True), encoding="utf-8")

    def args(self, environment="ytoo-us-02", **values):
        return argparse.Namespace(
            environment=environment, clash_root=self.source, state_root=self.state,
            owner_pid=values.get("owner_pid", os.getpid()), session=values.get("session"),
        )

    def start(self, **values):
        result = runtime.start(self.args(**values))
        self.sessions.append(result["SessionId"])
        return result

    def tearDown(self):
        for identifier in self.sessions:
            runtime.stop(self.args(session=identifier))
        for owner in self.owners:
            if owner.poll() is None:
                owner.terminate()
            owner.wait(timeout=5)
        # Remove only the exact task-owned fixture directory.
        self.assertEqual(self.directory.resolve().parent, TEST_ROOT.resolve())
        shutil.rmtree(self.directory)

    def test_two_presets_only_and_public_metadata(self):
        rows = catalog.candidates(self.source, self.state)
        self.assertEqual([p["Id"] for p in rows], ["ea-us", "ytoo-us-02"])
        self.assertTrue(all(p["IsSelectable"] for p in rows))
        text = json.dumps(rows)
        for secret in ["fixture-secret-never-persisted", self.ea["uuid"], "fixture-controller-secret"]:
            self.assertNotIn(secret, text)
        self.assertEqual(catalog.find_node(catalog.get_preset("ea-us"), self.source)["type"], "vless")

    def test_shared_router_uses_private_stable_or_selected_verge_alpha(self):
        stable = self.directory / "verge-mihomo.exe"
        alpha = self.directory / "verge-mihomo-alpha.exe"
        local = self.directory / "SeerCodexAssistant" / "mihomo" / "mihomo.exe"
        local.parent.mkdir(parents=True)
        settings = self.source / "verge.yaml"
        with patch.dict(os.environ, {"LOCALAPPDATA": str(self.directory)}), \
                patch.object(shared_catalog, "clash_root", return_value=self.source), \
                patch.object(shared_catalog, "installed_engine_path", side_effect={
                    "verge-mihomo": stable, "verge-mihomo-alpha": alpha,
                }.__getitem__):
            self.assertEqual(shared_catalog.engine_path(), stable)
            local.touch()
            self.write(settings, {"clash_core": "verge-mihomo"})
            self.assertEqual(shared_catalog.engine_path(), local)
            self.write(settings, {"clash_core": "verge-mihomo-alpha"})
            self.assertEqual(shared_catalog.engine_path(), alpha)
            self.write(settings, {"clash_core": "unknown"})
            self.assertEqual(shared_catalog.engine_path(), local)

    def test_private_core_uses_shared_rules_without_inheriting_global_control(self):
        config = catalog.engine_config(self.us, 45678)
        self.assertEqual(config['proxies'][0]['password'], self.us['password'])
        self.assertNotIn('proxy', config['listeners'][0])
        self.assertIn('DOMAIN-SUFFIX,chatgpt.com,assistant-selected', config['rules'])
        self.assertIn('DOMAIN-SUFFIX,weixin.qq.com,DIRECT', config['rules'])
        self.assertEqual(config["listeners"][0]["listen"], "127.0.0.1")
        self.assertFalse(config["tun"]["enable"])
        self.assertFalse(config["external-controller"])
        self.assertFalse(config["external-controller-pipe"])
        self.assertFalse(config["proxy-groups"])
        self.assertNotIn("fixture-controller-secret", json.dumps(config))

    def test_associations_are_separate_and_safe_under_parallel_remember(self):
        def save(values):
            identifier, zone = values
            command = [
                sys.executable, "-B", str(Path(runtime.__file__)), "remember",
                "--environment", identifier, "--timezone", zone,
                "--state-root", str(self.state), "--clash-root", str(self.source),
            ]
            result = subprocess.run(command, capture_output=True, timeout=15, creationflags=runtime.NO_WINDOW)
            self.assertEqual(result.returncode, 0)
        with ThreadPoolExecutor(max_workers=2) as workers:
            list(workers.map(save, [("ea-us", "America/Los_Angeles"), ("ytoo-us-02", "America/New_York")]))
        state = catalog.read_state(self.state)["environments"]
        self.assertEqual(state["ea-us"]["timezone"], "America/Los_Angeles")
        self.assertEqual(state["ytoo-us-02"]["timezone"], "America/New_York")

    def test_changed_or_removed_node_is_not_silently_substituted(self):
        self.write(self.source / "clash-verge.yaml", {"proxies": []})
        rows = catalog.candidates(self.source, self.state)
        self.assertTrue(rows[0]["IsSelectable"])
        self.assertFalse(rows[1]["IsSelectable"])
        with self.assertRaises(ValueError):
            catalog.find_node(catalog.get_preset("ytoo-us-02"), self.source)

    def test_profiles_keep_independent_selection_and_session_ownership(self):
        roots = [self.directory / name / "clash-runtime" for name in ("first", "second")]
        catalog.remember(roots[0], "ea-us", "America/Los_Angeles", "192.0.2.1", "first")
        catalog.remember(roots[1], "ytoo-us-02", "America/New_York", "192.0.2.2", "second")
        self.assertEqual(catalog.read_state(roots[0])["selected_id"], "ea-us")
        self.assertEqual(catalog.read_state(roots[1])["selected_id"], "ytoo-us-02")
        self.assertEqual(set(catalog.read_state(roots[0])["environments"]), {"ea-us"})
        self.assertEqual(set(catalog.read_state(roots[1])["environments"]), {"ytoo-us-02"})
        sessions = []
        try:
            for root in roots:
                args = self.args()
                args.state_root = root
                result = runtime.start(args)
                args.session = result["SessionId"]
                sessions.append((args, result))
                self.assertEqual(Path(result["ProfileDir"]), root.parent.resolve())
                self.assertTrue(runtime.session_path(root, args.session).is_dir())
            self.assertNotEqual(sessions[0][1]["Port"], sessions[1][1]["Port"])
            self.assertNotEqual(sessions[0][1]["EnginePid"], sessions[1][1]["EnginePid"])
            wrong = self.args(session=sessions[0][0].session)
            wrong.state_root = roots[1]
            runtime.stop(wrong)
            self.assertTrue(runtime.session_path(roots[0], sessions[0][0].session).is_dir())
            runtime.stop(sessions[0][0])
            self.assertTrue(runtime.session_path(roots[1], sessions[1][0].session).is_dir())
        finally:
            for args, _ in sessions:
                runtime.stop(args)

    def test_private_engine_ready_port_and_explicit_stop(self):
        result = self.start()
        process = psutil.Process(result["EnginePid"])
        self.assertTrue(any(c.status == psutil.CONN_LISTEN and c.laddr.port == result["Port"]
                            and c.laddr.ip == "127.0.0.1" for c in process.net_connections(kind="tcp")))
        self.assertEqual(process.cmdline()[-2:], ["-f", "-"])
        self.assertNotIn("fixture-secret-never-persisted", " ".join(process.cmdline()))
        session = runtime.session_path(self.state, result["SessionId"])
        for path in session.rglob("*"):
            if path.is_file():
                self.assertNotIn(b"fixture-secret-never-persisted", path.read_bytes())
        runtime.stop(self.args(session=result["SessionId"]))
        process.wait(timeout=5)
        self.assertFalse(session.exists())

    def test_owner_handover_then_owner_exit_cleans_only_the_private_engine(self):
        result = self.start()
        owner = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"],
                                 creationflags=runtime.NO_WINDOW)
        self.owners.append(owner)
        runtime.attach(self.args(session=result["SessionId"], owner_pid=owner.pid))
        self.assertIsNone(owner.poll())
        private = psutil.Process(result["EnginePid"])
        owner.terminate()
        owner.wait(timeout=5)
        deadline = time.monotonic() + 6
        path = runtime.session_path(self.state, result["SessionId"])
        while path.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(path.exists())
        private.wait(timeout=5)

    def test_session_cleanup_rejects_paths_outside_its_owner(self):
        with self.assertRaises(ValueError):
            runtime.session_path(self.state, "../outside")
        with self.assertRaises(ValueError):
            runtime.remove_session(self.state, self.source)
        self.assertTrue(self.source.is_dir())


if __name__ == "__main__":
    unittest.main()
