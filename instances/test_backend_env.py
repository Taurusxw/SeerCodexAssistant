import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

from instances.backend_env import CONTRACT, inspect_backend, wait_backend


class BackendEnvironmentTests(unittest.TestCase):
    def setUp(self):
        self.profile = r'C:\fixture\profile'
        self.cli = r'C:\fixture\codex.exe'
        proxy = 'socks5h://127.0.0.1:45123'
        self.env = dict(CODEX_HOME=self.profile, CODEX_SQLITE_HOME=self.profile,
                        HTTP_PROXY=proxy, HTTPS_PROXY=proxy, ALL_PROXY=proxy,
                        NO_PROXY='localhost,127.0.0.1,::1', CODEX_ASSISTANT_PROXY_PORT='45123',
                        TZ='UTC', CODEX_TIMEZONE='UTC', CODEX_ASSISTANT_ENV_CONTRACT=CONTRACT,
                        CODEX_ASSISTANT_RETRY_URL='http://127.0.0.1:45124/backend-api/codex')
        self.root_env = dict(CODEX_HOME=self.profile, CODEX_ASSISTANT_REAL_CLI=self.cli)
        self.child = Mock(pid=2)
        self.child.name.return_value = 'codex.exe'
        self.child.exe.return_value = self.cli
        self.child.cmdline.return_value = ['codex.exe', 'app-server']
        self.child.create_time.return_value = 101
        self.child.environ.return_value = self.env
        self.child.is_running.return_value = True
        self.root = Mock()
        self.root.create_time.return_value = 100
        self.root.environ.return_value = self.root_env
        self.root.children.return_value = [self.child]
        self.root.is_running.return_value = True

    def inspect(self, copy_proof=""):
        with patch('instances.backend_env.psutil.Process', return_value=self.root):
            return inspect_backend(1, self.profile, 45123, 'UTC', copy_proof)

    def basic(self):
        self.root_env['CODEX_ASSISTANT_LAUNCH_MODE'] = 'basic'
        for key in ('TZ', 'CODEX_TIMEZONE', 'CODEX_ASSISTANT_ENV_CONTRACT', 'CODEX_ASSISTANT_RETRY_URL'):
            self.env.pop(key)
        self.env['CODEX_CLI_PATH'] = self.cli

    def test_enhanced_contract_still_requires_its_relay(self):
        self.assertEqual(self.inspect()['Status'], 'ready')
        self.env.pop('CODEX_ASSISTANT_RETRY_URL')
        self.assertEqual(self.inspect()['Status'], 'mismatch')

    def test_running_backend_with_legacy_capacity_retry_is_stale(self):
        self.env['CODEX_CAPACITY_RETRY'] = '1'
        self.assertEqual(self.inspect()['Mismatches'], [{'Pid': 2, 'Fields': ['CODEX_CAPACITY_RETRY']}])

    def test_basic_mode_accepts_official_backend(self):
        self.basic()
        state = self.inspect()
        self.assertEqual((state['Status'], state['Mode']), ('ready', 'basic'))

    def test_basic_desktop_can_resolve_its_bundled_cli(self):
        self.basic()
        self.env.pop('CODEX_CLI_PATH')
        for inherited in ({}, {'CODEX_CLI_PATH': ''}):
            with self.subTest(inherited=inherited), patch.dict(self.root_env, inherited):
                self.assertEqual(self.inspect()['Status'], 'ready')
        self.child.exe.return_value = str(Path(self.cli).with_name('unrelated.exe'))
        self.assertNotEqual(self.inspect()['Status'], 'ready')

    def test_desktop_copy_must_match_the_bundled_cli(self):
        self.basic()
        self.env.pop('CODEX_CLI_PATH')
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, LOCALAPPDATA=folder):
            bundled = Path(folder) / 'codex.exe'
            image = Path(folder) / 'OpenAI/Codex/bin/0123456789abcdef/codex.exe'
            image.parent.mkdir(parents=True)
            bundled.write_bytes(b'version 1')
            image.write_bytes(bundled.read_bytes())
            self.root_env['CODEX_ASSISTANT_REAL_CLI'] = str(bundled)
            self.child.exe.return_value = str(image)
            state = self.inspect()
            self.assertEqual(state['Status'], 'ready')
            proof = state['VerifiedCopy']
            with patch('instances.backend_env.hashlib.file_digest') as compare:
                self.assertEqual(self.inspect(proof)['Status'], 'ready')
                compare.assert_not_called()
            other = Path(folder) / 'replacement.exe'
            other.write_bytes(b'version 2')
            other.replace(image)
            self.assertNotEqual(self.inspect(proof)['Status'], 'ready')
            self.child.exe.return_value = str(other)
            other.write_bytes(bundled.read_bytes())
            self.assertNotEqual(self.inspect(proof)['Status'], 'ready')
            self.child.exe.return_value = str(image)
            self.root_env['CODEX_ASSISTANT_SANDBOX_NAMESPACE'] = 'isolated'
            image.write_bytes(bundled.read_bytes())
            self.assertNotEqual(self.inspect(proof)['Status'], 'ready')

    def test_basic_mode_accepts_the_launchers_http_route(self):
        self.basic()
        proxy = 'http://127.0.0.1:45123'
        self.root_env['HTTP_PROXY'] = proxy
        self.env.update(HTTP_PROXY=proxy, HTTPS_PROXY=proxy, ALL_PROXY=proxy)
        self.assertEqual(self.inspect()['Status'], 'ready')
        self.env['HTTPS_PROXY'] = 'http://127.0.0.1:57777'
        self.assertEqual(self.inspect()['Status'], 'mismatch')

    def test_isolated_basic_checks_namespace_and_disables_registered_core(self):
        self.basic()
        self.root_env['CODEX_ASSISTANT_SANDBOX_NAMESPACE'] = 'fixture'
        self.env.update(CODEX_ASSISTANT_SANDBOX_NAMESPACE='fixture', CODEX_ASSISTANT_PROXY_PORT='')
        self.assertEqual(self.inspect()['Status'], 'ready')
        with patch.dict(self.env, CODEX_CLI_PATH=''):
            self.assertEqual(self.inspect()['Status'], 'mismatch')
        self.env['CODEX_WINDOWS_REGISTERED_CORE'] = '1'
        self.assertEqual(self.inspect()['Status'], 'mismatch')
        self.env['CODEX_WINDOWS_REGISTERED_CORE'] = ''
        self.env['CODEX_ASSISTANT_SANDBOX_NAMESPACE'] = 'other-profile'
        self.assertEqual(self.inspect()['Status'], 'mismatch')

    def test_legacy_plugin_must_use_the_same_profile_bound_adapter(self):
        with tempfile.TemporaryDirectory() as folder:
            profile = Path(folder).resolve() / 'profile'
            adapter = profile / 'adapters' / 'test-adapter'
            cli = adapter / 'bin' / 'codex.exe'
            cli.parent.mkdir(parents=True)
            cli.touch()
            self.profile, self.cli = str(profile), str(cli)
            namespace = '0123456789'
            manifest = dict(schema=1, cli_path=self.cli, sandbox_profile=self.profile, sandbox_namespace=namespace)
            manifest_path = adapter / 'adapter.json'
            manifest_path.write_text(json.dumps(manifest), encoding='utf-8-sig')
            wrapper_path = str(Path(folder) / 'codex-overload-backend.exe')
            self.root_env.update(CODEX_HOME=self.profile, CODEX_ASSISTANT_REAL_CLI=self.cli,
                                 CODEX_ASSISTANT_SANDBOX_NAMESPACE=namespace, CODEX_CLI_PATH=wrapper_path)
            self.env.update(CODEX_HOME=self.profile, CODEX_SQLITE_HOME=self.profile)
            self.child.exe.return_value = self.cli
            wrapper = self.child.parent.return_value
            wrapper.exe.return_value = wrapper_path
            wrapper.create_time.return_value = 100.5
            wrapper.cmdline.return_value = [wrapper_path, 'app-server']
            plugin_env = {'CODEX_HOME': self.profile}
            wrapper.environ.return_value = plugin_env
            self.assertEqual(self.inspect()['Status'], 'ready')

            for key, value in [('CODEX_ASSISTANT_SANDBOX_NAMESPACE', 'other'), ('CODEX_WINDOWS_REGISTERED_CORE', '1')]:
                with self.subTest(field=key):
                    self.env[key] = value
                    self.assertEqual(self.inspect()['Status'], 'mismatch')
                    self.env.pop(key)
            wrapper.environ.return_value = {**plugin_env, 'CODEX_ASSISTANT_REAL_CLI': self.cli}
            self.assertEqual(self.inspect()['Status'], 'mismatch')
            wrapper.environ.return_value = plugin_env
            manifest_path.write_text(json.dumps({**manifest, 'sandbox_namespace': 'abcdef1234'}), encoding='utf-8')
            self.assertEqual(self.inspect()['Status'], 'mismatch')

    def test_basic_mode_still_checks_profile_and_network(self):
        self.basic()
        for key in ('CODEX_HOME', 'CODEX_SQLITE_HOME', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY'):
            with self.subTest(field=key):
                original = self.env[key]
                self.env[key] = 'wrong-instance'
                self.assertEqual(self.inspect()['Status'], 'mismatch')
                self.env[key] = original

    def test_basic_mode_rejects_stale_wrappers(self):
        self.basic()
        for key in ('CODEX_CLI_PATH', 'CODEX_NODE_REPL_PATH', 'CODEX_ASSISTANT_RETRY_URL', 'CODEX_CAPACITY_RETRY'):
            with self.subTest(field=key):
                original = self.env.get(key)
                self.env[key] = 'stale-wrapper'
                self.assertEqual(self.inspect()['Status'], 'mismatch')
                if original is None:
                    self.env.pop(key)
                else:
                    self.env[key] = original

    def test_unknown_launch_mode_is_not_trusted(self):
        self.root_env['CODEX_ASSISTANT_LAUNCH_MODE'] = 'unknown'
        self.assertEqual(self.inspect()['Status'], 'mismatch')

    def test_reused_process_identity_cannot_report_ready(self):
        self.child.is_running.return_value = False
        self.assertEqual(self.inspect()['Status'], 'pending')
        self.child.is_running.return_value = True
        self.root.is_running.return_value = False
        self.assertEqual(self.inspect()['Status'], 'unreadable')

    def test_wait_retries_pending_and_stops_at_definitive_result(self):
        for status in ('ready', 'mismatch'):
            with self.subTest(status=status), patch(
                'instances.backend_env.inspect_backend', side_effect=[{'Status': 'pending'}, {'Status': status}]
            ) as inspect, patch('instances.backend_env.time.sleep') as sleep:
                self.assertEqual(wait_backend(1, self.profile, 45123, 'UTC', 1)['Status'], status)
                self.assertEqual(inspect.call_count, 2)
                sleep.assert_called_once()

    def test_wait_respects_deadline_and_supports_single_observation(self):
        for seconds, samples, count in ((0, [0, 0], 1), (0.2, [0, 0, 0.2], 2)):
            with self.subTest(seconds=seconds), patch(
                'instances.backend_env.inspect_backend', return_value={'Status': 'pending'}
            ) as inspect, patch('instances.backend_env.time.monotonic', side_effect=samples), patch(
                'instances.backend_env.time.sleep'
            ):
                self.assertEqual(wait_backend(1, self.profile, 45123, 'UTC', seconds)['Status'], 'pending')
                self.assertEqual(inspect.call_count, count)


if __name__ == '__main__':
    unittest.main()
