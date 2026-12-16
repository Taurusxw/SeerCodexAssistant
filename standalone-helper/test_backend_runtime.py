"""The desktop and filtered plugin environments must select the same backend."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = Path(os.environ.get('ASSISTANT_WRAPPER_UNDER_TEST', ROOT / 'standalone-helper/target/release/relay-runtime-v2/codex-overload-backend.exe'))


class BackendRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory(prefix='backend-runtime-', dir=ROOT / '.runtime')
        self.addCleanup(self.folder.cleanup)
        self.profile = Path(self.folder.name)
        self.env = {k: v for k, v in os.environ.items() if not k.upper().startswith('CODEX_')}
        self.env['CODEX_HOME'] = str(self.profile)
        self.env['CODEX_CAPACITY_RETRY'] = '1'  # inherited from an older launcher
        self.runtime = dict(schema_version=1, backend_cli=sys.executable, assistant_root=str(ROOT),
                            timezone='America/Los_Angeles', no_proxy='localhost,127.0.0.1,::1',
                            http_proxy='socks5h://127.0.0.1:45123',
                            https_proxy='socks5h://127.0.0.1:45123',
                            all_proxy='socks5h://127.0.0.1:45123')
        self.save()

    def save(self):
        (self.profile / 'codex1-runtime.json').write_text(json.dumps(self.runtime), encoding='utf-8')

    def run_cli(self, *args):
        return subprocess.run([str(WRAPPER), *args], env=self.env, capture_output=True,
                              text=True, encoding='utf-8', timeout=10,
                              creationflags=subprocess.CREATE_NO_WINDOW)

    def prepare_sandbox_adapter(self, namespace):
        adapter = self.profile / 'adapters' / 'test-adapter'
        cli = adapter / 'bin' / 'codex.exe'
        cli.parent.mkdir(parents=True)
        shutil.copyfile(sys._base_executable, cli)
        base = Path(sys.base_prefix)
        for dll in base.glob('*.dll'):
            shutil.copyfile(dll, cli.parent / dll.name)
        manifest = dict(schema=1, cli_path=str(cli), sandbox_profile=str(self.profile),
                        sandbox_namespace=namespace)
        (adapter / 'adapter.json').write_text(json.dumps(manifest), encoding='utf-8-sig')
        self.runtime.update(backend_cli=str(cli), sandbox_namespace=namespace)
        self.env.update(CODEX_HOME=str(self.profile), PYTHONHOME=sys.base_prefix,
                        PATH=sys.base_prefix + os.pathsep + self.env['PATH'])
        self.save()
        return cli

    def test_filtered_plugin_environment_uses_its_own_profile(self):
        for name, timezone, port in [('codex', 'America/Los_Angeles', 45123), ('codex1', 'Asia/Tokyo', 45124)]:
            with self.subTest(profile=name):
                self.runtime.update(timezone=timezone)
                for key in ['http_proxy', 'https_proxy', 'all_proxy']:
                    self.runtime[key] = f'socks5h://127.0.0.1:{port}'
                self.save()
                self.env['CODEX_SQLITE_HOME'] = str(self.profile / 'other-profile')
                result = self.run_cli('-c', 'import os,json; print(json.dumps({k:v for k,v in os.environ.items() if k.startswith("CODEX_") or k in ("TZ","HTTP_PROXY","HTTPS_PROXY","ALL_PROXY","NO_PROXY")}))')
                self.assertEqual(result.returncode, 0, result.stderr)
                values = json.loads(result.stdout)
                self.assertEqual(values['CODEX_HOME'], str(self.profile))
                self.assertEqual(values['CODEX_SQLITE_HOME'], str(self.profile))
                self.assertEqual(values['CODEX_ASSISTANT_REAL_CLI'], sys.executable)
                self.assertEqual(values['CODEX_ASSISTANT_ROOT'], str(ROOT))
                self.assertEqual(values['CODEX_ASSISTANT_PROXY_PORT'], str(port))
                self.assertEqual(values['TZ'], timezone)
                self.assertEqual(values['CODEX_TIMEZONE'], timezone)
                self.assertNotIn('CODEX_CAPACITY_RETRY', values)
                for key in ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY']:
                    self.assertEqual(values[key], self.runtime['all_proxy'])

    def test_filtered_plugin_restores_each_instances_sandbox(self):
        base = self.profile
        for name, namespace in [('codex', '0123456789'), ('codex1', 'abcdef1234')]:
            with self.subTest(profile=name):
                self.profile = base / name
                cli = self.prepare_sandbox_adapter(namespace)
                self.env.update(CODEX_ASSISTANT_SANDBOX_NAMESPACE='stale', CODEX_WINDOWS_REGISTERED_CORE='1')
                result = self.run_cli('-c', 'import json,os,sys; print(json.dumps(['
                                      'sys.executable,os.environ["CODEX_HOME"],'
                                      'os.environ["CODEX_ASSISTANT_SANDBOX_NAMESPACE"],'
                                      'os.environ.get("CODEX_WINDOWS_REGISTERED_CORE")]))')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), [str(cli), str(self.profile), namespace, None])

    def test_namespaced_plugin_rejects_a_different_instance_or_namespace(self):
        base = self.profile
        self.profile = base / 'first'
        first_cli = self.prepare_sandbox_adapter('0123456789')
        self.profile = base / 'second'
        self.prepare_sandbox_adapter('abcdef1234')
        valid = self.runtime.copy()
        for override in (dict(backend_cli=str(first_cli), sandbox_namespace='0123456789'),
                         dict(sandbox_namespace='0123456789'), dict(sandbox_namespace='abcdefghij')):
            with self.subTest(override=override):
                self.runtime = {**valid, **override}
                self.save()
                self.assertEqual(self.run_cli('--version').returncode, 2)

    def test_complete_desktop_environment_keeps_precedence(self):
        self.env.update(CODEX_ASSISTANT_REAL_CLI=sys.executable, CODEX_TIMEZONE='Asia/Singapore')
        (self.profile / 'codex1-runtime.json').write_text('invalid', encoding='utf-8')
        result = self.run_cli('-c', 'import os; print(os.environ["CODEX_TIMEZONE"])')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'Asia/Singapore')
        self.assertEqual(self.run_cli('-c', 'import sys; sys.exit(23)').returncode, 23)

    def test_invalid_contracts_fail_instead_of_guessing_a_backend(self):
        original = self.runtime.copy()
        for changes in [dict(schema_version=2), dict(backend_cli='relative.exe'),
                        dict(backend_cli=str(WRAPPER)), dict(assistant_root='relative'),
                        dict(all_proxy='socks5h://127.0.0.1:0'),
                        dict(all_proxy='socks5h://example.com:45123'),
                        dict(https_proxy='socks5h://127.0.0.1:45124')]:
            with self.subTest(changes=changes):
                self.runtime = dict(original, **changes)
                self.save()
                self.assertEqual(self.run_cli('--version').returncode, 2)
        self.runtime = original
        self.runtime.pop('backend_cli')
        self.save()
        self.assertEqual(self.run_cli('--version').returncode, 2)


if __name__ == '__main__':
    unittest.main()
