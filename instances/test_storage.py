import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('storage', Path(__file__).with_name('storage.py'))
storage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(storage)


class StorageIsolationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='codex-storage-fixture-')
        self.addCleanup(self.temp.cleanup)
        self.profile = Path(self.temp.name) / 'profile'
        self.profile.mkdir()

    def config(self, text):
        (self.profile / 'config.toml').write_text(text, encoding='utf-8')

    def test_empty_profile(self):
        storage.validate_storage(self.profile)

    def test_default_storage_and_unrelated_table(self):
        self.config('[unrelated]\nsqlite_home = "preserved input"\n')
        storage.validate_storage(self.profile)

    def test_explicit_own_storage(self):
        self.config(f"sqlite_home = '{self.profile}'\n")
        storage.validate_storage(self.profile)

    def test_bom_config_accepts_own_storage_and_checks_mismatch(self):
        config = self.profile / 'config.toml'
        config.write_text(f"sqlite_home = '{self.profile}'", encoding='utf-8-sig')
        storage.validate_storage(self.profile)
        config.write_text(f"sqlite_home = '{self.profile / 'other'}'", encoding='utf-8-sig')
        with self.assertRaisesRegex(ValueError, '不一致'):
            storage.validate_storage(self.profile)

    def test_external_storage_is_rejected_without_writes(self):
        for target in (self.profile.parent / 'ordinary', self.profile / 'child'):
            text = f"sqlite_home = '{target}'\n"
            self.config(text)
            with self.assertRaisesRegex(ValueError, '不一致'):
                storage.validate_storage(self.profile)
            self.assertEqual((self.profile / 'config.toml').read_text(encoding='utf-8'), text)
            self.assertFalse(target.exists())

    def test_relative_and_invalid_storage(self):
        for value in ('"../other"', 'false', '123'):
            self.config(f'sqlite_home = {value}\n')
            with self.assertRaisesRegex(ValueError, '完整路径'):
                storage.validate_storage(self.profile)


if __name__ == '__main__':
    unittest.main()
