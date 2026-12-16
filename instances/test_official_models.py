"""Model discovery restores only model overrides, with recoverable configuration."""
import json
from pathlib import Path
import tempfile
import tomllib
import unittest

from official_models import restore_profile, restore_text


class OfficialModelsTests(unittest.TestCase):
    def test_both_profiles_preserve_accounts_and_normal_preferences(self):
        for name in ('.codex', '.codex1'):
            with self.subTest(profile=name), tempfile.TemporaryDirectory(prefix='seer-official-models-') as temporary:
                profile = Path(temporary) / name
                profile.mkdir()
                before = '''# User preferences
model_provider = "openai-fixed-http"
model = "gpt-6.1-sol"
model_reasoning_effort = "high"
model_catalog_json = 'C:\\fixture\\frozen.json'
model_context_window = 999999
model_auto_compact_token_limit = 900000
[model_providers.openai-fixed-http]
name = "Old override"
requires_openai_auth = true
[model_providers.openai-fixed-http.capabilities]
supports_images = false
[mcp_servers.fixture.env]
FIXTURE_VALUE = "preserved"
[projects.'C:\\fixture work']
trust_level = "trusted"
[profiles.work]
model_provider = "codex-hotpatch-http"
model = "gpt-6-astra"
model_context_window = 400000
model_auto_compact_token_limit = 350000
'''
                (profile / 'config.toml').write_text(before, encoding='utf-8')
                account = b'{"fixture_account":"preserve"}'
                (profile / 'auth.json').write_bytes(account)
                cache = b'{"models":[{"slug":"frozen-fixture-model"}]}'
                (profile / 'models_cache.json').write_bytes(cache)
                result = restore_profile(profile)
                actual = tomllib.loads((profile / 'config.toml').read_text(encoding='utf-8'))
                self.assertEqual(result['Status'], 'restored')
                self.assertEqual(actual['model_provider'], 'openai')
                self.assertEqual(actual['profiles']['work']['model_provider'], 'openai')
                self.assertEqual(actual['model'], 'gpt-6.1-sol')
                self.assertEqual(actual['model_reasoning_effort'], 'high')
                self.assertNotIn('model_providers', actual)
                self.assertNotIn('model_catalog_json', actual)
                self.assertEqual(actual['model_context_window'], 999999)
                self.assertEqual(actual['model_auto_compact_token_limit'], 900000)
                self.assertEqual(actual['profiles']['work']['model_context_window'], 400000)
                self.assertEqual(actual['profiles']['work']['model_auto_compact_token_limit'], 350000)
                self.assertEqual(actual['mcp_servers']['fixture']['env']['FIXTURE_VALUE'], 'preserved')
                self.assertEqual((profile / 'auth.json').read_bytes(), account)
                backup = Path(result['BackupDirectory'])
                self.assertEqual((backup / 'config.toml').read_text(encoding='utf-8'), before)
                self.assertEqual((backup / 'models_cache.json').read_bytes(), cache)
                self.assertFalse((profile / 'models_cache.json').exists())
                refreshed = json.dumps({'models': [{'slug': 'fresh-official-fixture'}]}).encode()
                (profile / 'models_cache.json').write_bytes(refreshed)
                self.assertEqual(restore_profile(profile)['Status'], 'unchanged')
                self.assertEqual((profile / 'models_cache.json').read_bytes(), refreshed)

    def test_official_astra_launch_preserves_context_without_resetting_cache(self):
        with tempfile.TemporaryDirectory(prefix='seer-astra-context-') as temporary:
            profile = Path(temporary)
            settings = (
                b'model = "gpt-6.3-astra"\n'
                b'model_provider = "openai"\n'
                b'model_context_window = 400000\n'
                b'model_auto_compact_token_limit = 350000\n'
            )
            (profile / 'config.toml').write_bytes(settings)
            (profile / 'models_cache.json').write_bytes(b'{"models":[]}')
            self.assertEqual(restore_profile(profile)['Status'], 'unchanged')
            self.assertEqual((profile / 'config.toml').read_bytes(), settings)
            self.assertTrue((profile / 'models_cache.json').is_file())
            self.assertFalse((profile / 'assistant-model-backups').exists())

    def test_unhandled_model_syntax_stops_before_writing(self):
        with tempfile.TemporaryDirectory(prefix='seer-model-syntax-') as temporary:
            profile = Path(temporary)
            before = '"model_provider" = "old-provider"\nmodel = "fixture"\n'
            (profile / 'config.toml').write_text(before, encoding='utf-8')
            with self.assertRaises(ValueError):
                restore_profile(profile)
            self.assertEqual((profile / 'config.toml').read_text(encoding='utf-8'), before)
            self.assertFalse((profile / 'assistant-model-backups').exists())

    def test_multiline_override_and_unrelated_tables(self):
        text = 'model_catalog_json = """C:/fixture/catalog.json"""\n[mcp_servers.local]\ncommand = "fixture"\n'
        self.assertEqual(tomllib.loads(restore_text(text)), {'mcp_servers': {'local': {'command': 'fixture'}}})


if __name__ == '__main__':
    unittest.main(verbosity=2)
