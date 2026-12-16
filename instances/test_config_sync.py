from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest.mock import patch
from instances import config_sync as sync
from instances.config_sync import project_config

class SandboxConfigTests(unittest.TestCase):
    def test_instance_isolation_choice_survives_primary_sync(self):
        source=b'[windows]\nsandbox = "unelevated"\n[features]\nexample = true\n'
        local=b'[windows]\nsandbox = "elevated"\n'
        output=tomllib.loads(project_config(source,local,Path("C:/fixture/.codex"),Path("C:/fixture/.codex1")).decode())
        self.assertEqual(output['windows']['sandbox'],'elevated')
        self.assertTrue(output['features']['example'])

    def test_new_instance_inherits_selected_initial_mode(self):
        source=b'[windows]\nsandbox = "elevated"\n'
        output=tomllib.loads(project_config(source,None,Path("C:/fixture/.codex"),Path("C:/fixture/.codex1")).decode())
        self.assertEqual(output['windows']['sandbox'],'elevated')

class TransactionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parents[1] / ".runtime")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.primary, self.profile = self.root / ".codex", self.root / ".codex1"
        self.primary.mkdir()
        self.profile.mkdir()
        self.main = b'model = "new"\n'
        self.old = b'model = "old"\n'
        (self.profile / "config.toml").write_bytes(self.old)
        (self.profile / "hooks.json").write_bytes(b'{"before":true}')
        self.settings = {Path("hooks.json"): b'{"after":true}'}

    def run_sync(self):
        return sync.sync_profile(self.primary, self.profile, self.main, self.settings)

    def test_late_invalid_toml_and_json_are_rejected_before_any_write(self):
        for filename in ("z.config.toml", "agents/z.toml", "requirements.toml", "keybindings.json"):
            with self.subTest(filename=filename):
                self.settings[Path(filename)] = b"[secret-content"
                with patch.object(sync, "sync_file", side_effect=AssertionError("early write")), self.assertRaises(sync.SyncError) as failure:
                    self.run_sync()
                self.assertIn(filename, str(failure.exception))
                self.assertNotIn("secret-content", str(failure.exception))
                self.assertEqual((self.profile / "hooks.json").read_bytes(), b'{"before":true}')
                self.assertEqual((self.profile / "config.toml").read_bytes(), self.old)
                self.settings.pop(Path(filename))

    def fail_on_main(self, during_failure=None):
        original = sync.sync_file
        def write(primary, profile, relative, data, previous):
            if Path(relative) == Path("config.toml"):
                if during_failure:
                    during_failure()
                raise PermissionError("fixture")
            return original(primary, profile, relative, data, previous)
        return patch.object(sync, "sync_file", side_effect=write)

    def test_rollback_change_create_delete_junction_plugin_and_retry(self):
        (self.profile / "AGENTS.md").write_text("local", encoding="utf8")
        for home, text in ((self.primary, "shared"), (self.profile, "separate")):
            (home / "skills").mkdir()
            (home / "skills/test").write_text(text)
        self.settings[Path("prompts/new.md")] = b"prompt"
        plugin = Path("plugins/cache/openai-curated/tool/1.0")
        (self.primary / plugin).mkdir(parents=True)
        (self.primary / plugin / "plugin.json").write_text("{}")
        self.main += b'[plugins."tool@openai-curated"]\nenabled = true\n'
        with self.fail_on_main(), self.assertRaisesRegex(sync.SyncError, "config.toml.*已恢复"):
            self.run_sync()
        self.assertEqual((self.profile / "hooks.json").read_bytes(), b'{"before":true}')
        self.assertEqual((self.profile / "AGENTS.md").read_text(), "local")
        self.assertFalse((self.profile / "prompts/new.md").exists())
        self.assertFalse((self.profile / plugin).exists())
        self.assertFalse((self.profile / "skills").is_junction())
        self.assertEqual((self.profile / "skills/test").read_text(), "separate")
        self.assertEqual((self.profile / "config.toml").read_bytes(), self.old)
        self.assertIn("config.toml", self.run_sync())
        self.assertEqual((self.profile / "skills/test").read_text(), "shared")
        self.assertTrue((self.profile / plugin / "plugin.json").is_file())
        self.assertEqual(self.run_sync(), [])

    def test_external_edit_is_preserved_and_reported(self):
        path = self.profile / "hooks.json"
        with self.fail_on_main(lambda: path.write_bytes(b'{"external":true}')), self.assertRaisesRegex(sync.SyncError, "未能恢复.*hooks.json"):
            self.run_sync()
        self.assertEqual(path.read_bytes(), b'{"external":true}')

    def test_parent_redirect_during_rollback_leaves_external_file_alone(self):
        folder, outside = self.profile / "agents", self.root / "outside"
        folder.mkdir()
        outside.mkdir()
        (folder / "a.toml").write_bytes(b"x=1")
        (outside / "a.toml").write_bytes(b"x=2")
        self.settings[Path("agents/a.toml")] = b"x=2"
        def redirect():
            folder.rename(self.profile / "original-agents")
            folder.symlink_to(outside, target_is_directory=True)
        with self.fail_on_main(redirect), self.assertRaisesRegex(sync.SyncError, "未能恢复.*agents/a.toml"):
            self.run_sync()
        self.assertEqual((outside / "a.toml").read_bytes(), b"x=2")

    def test_legacy_setting_link_restored_without_changing_primary(self):
        name = Path("hooks.json")
        (self.primary / name).write_bytes(b'{"origin":true}')
        target = self.profile / name
        target.unlink()
        target.symlink_to(self.primary / name)
        with self.fail_on_main(), self.assertRaisesRegex(sync.SyncError, "已恢复"):
            self.run_sync()
        self.assertTrue(target.is_symlink())
        self.assertEqual((self.primary / name).read_bytes(), b'{"origin":true}')

    def test_plugin_path_is_named_and_second_sync_cannot_start(self):
        folder = Path("plugins/cache/openai-curated/tool/1.0")
        (self.primary / folder).mkdir(parents=True)
        (self.primary / folder / "plugin.json").write_text("{}")
        self.main += b'[plugins."tool@openai-curated"]\nenabled = true\n'
        (self.profile / "plugins").write_text("existing")
        with self.assertRaisesRegex(sync.SyncError, folder.as_posix()):
            self.run_sync()
        with sync.sync_lock(self.profile), self.assertRaisesRegex(sync.SyncError, "同步正在进行"):
            self.run_sync()


if __name__=='__main__':
    unittest.main()
