import io
import json
from pathlib import Path
import tempfile
import tarfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import psutil

import install
import manager
from install import archive_members


def write_release(runtime, version):
    runtime.mkdir()
    files = {}
    for name in install.PROGRAMS:
        component = runtime / name
        component.write_text(f"{name} {version}", encoding="utf-8")
        files[name] = install.digest(component)
    (runtime / "release.json").write_text(json.dumps({"version": version,
        "archive_sha256": install.RELEASES[version], "files": files}), encoding="utf-8")


class InstallTests(unittest.TestCase):
    def test_upgrade_restores_previous_runtime_if_publication_fails(self):
        with tempfile.TemporaryDirectory() as folder:
            vendor = Path(folder)
            downloads = vendor / "downloads"
            runtime = vendor / "runtime"
            backup = vendor / f".install-backup-{install.PREVIOUS_VERSION}"
            write_release(runtime, install.PREVIOUS_VERSION)
            previous = (runtime / "release.json").read_bytes()
            rename = Path.rename

            def mock_download(target):
                with tarfile.open(target, "w:gz") as archive:
                    for name in install.PROGRAMS:
                        content = b"verified release fixture"
                        member = tarfile.TarInfo(name)
                        member.size = len(content)
                        archive.addfile(member, io.BytesIO(content))

            def fail_publication(source, destination):
                if source.name.startswith(".install-stage-"):
                    raise PermissionError("publication failed")
                return rename(source, destination)

            check = SimpleNamespace(returncode=0, stdout=f"webcodex {install.VERSION}\n")
            with patch.object(install, "download", side_effect=mock_download), \
                    patch.object(install, "runtime_in_use", return_value=False), \
                    patch.object(install.subprocess, "run", return_value=check):
                with patch.object(Path, "rename", autospec=True, side_effect=fail_publication):
                    with self.assertRaises(PermissionError):
                        install.install(vendor, downloads)
                self.assertEqual((runtime / "release.json").read_bytes(), previous)
                self.assertFalse(backup.exists())
                result = install.install(vendor, downloads)
            self.assertEqual(result["version"], install.VERSION)
            self.assertEqual((backup / "release.json").read_bytes(), previous)
            self.assertTrue(install.installed(runtime))


class ManagerTests(unittest.TestCase):
    def test_status_uses_the_installed_manifest_version(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for version in install.RELEASES:
                runtime = root / version
                write_release(runtime, version)
                with patch.object(manager, "RUNTIME", runtime):
                    state = root / "state"
                    self.assertEqual(manager.status(state)["version"], version)
                    self.assertTrue(manager.status(state)["installed"])
                    (runtime / "release.json").write_text("[broken", encoding="utf-8")
                    self.assertEqual(manager.status(state)["version"], "")
                    self.assertFalse(manager.status(state)["installed"])

    def test_corrupt_status_is_readable_without_changing_saved_credentials(self):
        for damaged in (b"", b"\0" * 429, b'{"pid":', b"[]", b"null", b"{}", b'{"pid":2147483647,"created":0}'):
            with self.subTest(damaged=damaged[:10]), tempfile.TemporaryDirectory() as folder:
                state = Path(folder)
                (state / "status.json").write_bytes(damaged)
                manager.atomic_json(state / "tunnel.json", {"tunnel_id": "tunnel_fixture01234567",
                                                           "protected_key": "unchanged"})
                credentials = (state / "tunnel.json").read_bytes()
                with patch.object(manager.psutil, "process_iter", return_value=[]):
                    observed = manager.status(state)
                self.assertFalse(observed["running"])
                self.assertTrue(observed["status_unreadable"])
                self.assertFalse(observed["resume_on_launch"])
                self.assertEqual((state / "status.json").read_bytes(), damaged)
                self.assertEqual((state / "tunnel.json").read_bytes(), credentials)

    def test_corrupt_status_finds_the_existing_owner(self):
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            (state / "status.json").write_bytes(b"\0")
            parts = [manager.sys.executable, str(Path(manager.__file__).resolve()), "serve",
                     "--state-dir", str(state), "--instance", "f3481051-e72a-4a79-99e1-fc806bb654e7"]
            candidate = SimpleNamespace(pid=1234, info={"cmdline": parts, "create_time": 123.0})
            owner = Mock()
            owner.create_time.return_value = 123.0
            owner.cmdline.return_value = parts
            with patch.object(manager.psutil, "process_iter", return_value=[candidate]), \
                    patch.object(manager.psutil, "Process", return_value=owner):
                for damaged in (b"\0", b"{}", b'{"pid":1234}'):
                    with self.subTest(damaged=damaged):
                        (state / "status.json").write_bytes(damaged)
                        observed = manager.status(state)
                        self.assertTrue(observed["running"])
                        self.assertEqual(observed["pid"], candidate.pid)
                        self.assertEqual(observed["instance"], parts[-1])
                        self.assertFalse(observed["local_ready"])
                        self.assertFalse(observed["tunnel_ready"])

    def test_corrupt_credentials_are_not_treated_as_missing(self):
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            (state / "tunnel.json").write_bytes(b"\0" * 20)
            with self.assertRaises(json.JSONDecodeError):
                manager.status(state)

    def test_atomic_save_flushes_before_replacing_the_previous_file(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "status.json"
            path.write_text('{"old": true}', encoding="utf-8")

            def before_replace(descriptor):
                self.assertEqual(json.loads(path.read_text()), {"old": True})
                temporary = next(path.parent.glob("*.tmp"))
                self.assertEqual(json.loads(temporary.read_text()), {"new": True})

            with patch.object(manager.os, "fsync", side_effect=before_replace) as flush:
                manager.atomic_json(path, {"new": True})
            flush.assert_called_once()
            self.assertEqual(json.loads(path.read_text()), {"new": True})
            self.assertFalse(list(path.parent.glob("*.tmp")))

    def test_opening_with_saved_credentials_or_legacy_preference_stays_idle(self):
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            with patch.object(manager, "start") as start:
                manager.restore(state)
                start.assert_not_called()
                manager.atomic_json(state / "tunnel.json", {"tunnel_id": "tunnel_fixture01234567"})
                credentials = (state / "tunnel.json").read_bytes()
                for preference in (None, False, True):
                    if preference is not None:
                        manager.atomic_json(state / "startup.json", {"enabled": preference})
                    observed = manager.restore(state)
                    self.assertFalse(observed["running"])
                    self.assertFalse(observed["resume_on_launch"])
                start.assert_not_called()
                self.assertEqual((state / "tunnel.json").read_bytes(), credentials)

    def test_windows_credentials_round_trip_without_cleartext_storage(self):
        with tempfile.TemporaryDirectory(dir=manager.PROJECT / ".runtime" / "chat-bridge") as folder:
            state = Path(folder)
            key = "sk-fixture-" + "x" * 40
            result = manager.save_tunnel(state, {"tunnel_id": "tunnel_fixture01234567", "api_key": key})
            raw = (state / "tunnel.json").read_text(encoding="utf-8")
            self.assertNotIn(key, raw)
            saved = json.loads(raw)
            self.assertEqual(manager.protect(manager.base64.b64decode(saved["protected_key"]), True).decode(), key)
            self.assertEqual(result["saved"], True)

    def test_bad_credentials_leave_no_saved_configuration(self):
        with tempfile.TemporaryDirectory(dir=manager.PROJECT / ".runtime" / "chat-bridge") as folder:
            state = Path(folder)
            with self.assertRaises(RuntimeError):
                manager.save_tunnel(state, {"tunnel_id": "not-a-tunnel", "api_key": "invalid"})
            self.assertFalse((state / "tunnel.json").exists())

    def test_pid_reuse_does_not_claim_a_live_connection(self):
        with tempfile.TemporaryDirectory(dir=manager.PROJECT / ".runtime" / "chat-bridge") as folder:
            state = Path(folder)
            process = psutil.Process()
            manager.atomic_json(state / "status.json", {"pid": process.pid,
                "instance": "f3481051-e72a-4a79-99e1-fc806bb654e7",
                "created": process.create_time() - 100, "phase": "tunnel_ready",
                "local_ready": True, "tunnel_ready": True, "error": ""})
            observed = manager.status(state)
            self.assertFalse(observed["running"])
            self.assertFalse(observed["tunnel_ready"])
            self.assertFalse(observed["chat_verified"])

    def test_tunnel_health_loss_revokes_ready_state(self):
        state = {"tunnel_ready": False, "phase": "tunnel_starting", "error": ""}
        manager.tunnel_event(state, {"event": "ready", "provider": "other"})
        self.assertFalse(state["tunnel_ready"])
        manager.tunnel_event(state, {"event": "ready", "provider": "openai"})
        self.assertTrue(state["tunnel_ready"])
        manager.tunnel_event(state, {"event": "health", "tunnel_ready": False, "local_mcp_ready": True})
        self.assertFalse(state["tunnel_ready"])
        manager.tunnel_event(state, {"event": "failure", "reason_code": "tunnel_auth_rejected"})
        self.assertIn("tunnel_auth_rejected", state["error"])

    def test_failed_tool_envelope_is_not_success(self):
        with self.assertRaises(RuntimeError):
            manager.runtime_output({"isError": False, "structuredContent": {"success": False, "error": "denied"}})

    def test_chat_verification_requires_matching_tunnel_project_and_read_evidence(self):
        with tempfile.TemporaryDirectory(dir=manager.PROJECT / ".runtime" / "chat-bridge") as folder:
            state = Path(folder)
            manager.atomic_json(state / "tunnel.json", {"tunnel_id": "tunnel_fixture01234567"})
            proof = {"tunnel_id": "tunnel_fixture01234567", "project": str(manager.PROJECT),
                     "marker_matches": True, "openai_read_files_success": True}
            manager.atomic_json(state / "chat-verification.json", proof)
            self.assertTrue(manager.status(state)["chat_verified"])
            for field, invalid in (("tunnel_id", "tunnel_another01234567"),
                                   ("project", str(manager.PROJECT.parent)),
                                   ("openai_read_files_success", False)):
                changed = dict(proof)
                changed[field] = invalid
                manager.atomic_json(state / "chat-verification.json", changed)
                self.assertFalse(manager.status(state)["chat_verified"])

    def test_tunnel_uses_codex1_http_proxy_and_preserves_other_instances(self):
        with tempfile.TemporaryDirectory(dir=manager.PROJECT / ".runtime" / "chat-bridge") as folder:
            profile = Path(folder) / "codex1-runtime.json"
            manager.atomic_json(profile, {"https_proxy": "socks5h://127.0.0.1:10441",
                                         "no_proxy": "localhost,127.0.0.1,::1"})
            original = {"HTTPS_PROXY": "socks5h://127.0.0.1:63108", "http_proxy": "http://127.0.0.1:63108"}
            adapted = manager.tunnel_environment(original, profile)
            for key in ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy"):
                self.assertEqual(adapted[key], "http://127.0.0.1:10441")
            self.assertEqual(original["HTTPS_PROXY"], "socks5h://127.0.0.1:63108")
            self.assertIn("127.0.0.1", adapted["NO_PROXY"])
            self.assertEqual(adapted["WEBCODEX_TUNNEL_PROFILE_ID"], "snowflake-codex1")
            owned = manager.tunnel_environment(original, profile, proxy_override="http://127.0.0.1:45999")
            self.assertEqual(owned["HTTPS_PROXY"], "http://127.0.0.1:45999")
            self.assertEqual(json.loads(profile.read_text())["https_proxy"], "socks5h://127.0.0.1:10441")

    def test_reconnect_signals_only_the_current_running_owner(self):
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            current = {"running": True, "tunnel_configured": True,
                       "instance": "f3481051-e72a-4a79-99e1-fc806bb654e7"}
            with patch.object(manager, "status", return_value=current):
                manager.reconnect(state)
            request = state / ("reconnect-" + current["instance"])
            self.assertTrue(request.exists())
            request.unlink()
            current["running"] = False
            with patch.object(manager, "status", return_value=current):
                manager.reconnect(state)
            self.assertFalse(request.exists())

    def test_native_windows_project_prefix_matches_registered_root(self):
        self.assertTrue(manager.project_path_matches("\\\\?\\" + str(manager.PROJECT)))
        self.assertFalse(manager.project_path_matches(manager.PROJECT.parent))

    def test_archive_path_escape_and_links_are_rejected(self):
        for name, kind in (("../outside.exe", tarfile.REGTYPE), ("C:/outside.exe", tarfile.REGTYPE), ("alias", tarfile.SYMTYPE)):
            payload = io.BytesIO()
            with tarfile.open(fileobj=payload, mode="w") as archive:
                item = tarfile.TarInfo(name)
                item.type = kind
                item.linkname = "outside"
                archive.addfile(item)
            payload.seek(0)
            with tarfile.open(fileobj=payload, mode="r") as archive:
                with self.assertRaises(RuntimeError):
                    list(archive_members(archive))


if __name__ == "__main__":
    unittest.main()
