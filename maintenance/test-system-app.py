"""Check external-app environment and identity without opening user applications."""

import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location('system_app', Path(__file__).with_name('launch-system-app.py'))
launcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(launcher)

PROBE = '''import ctypes,json,os,pathlib,subprocess,sys
from ctypes import wintypes as w
k=ctypes.WinDLL('kernel32');n=w.UINT()
code=k.GetCurrentPackageFullName(ctypes.byref(n),None)
keys=['TZ','CODEX_TIMEZONE','CODEX_HOME','CODEX_SQLITE_HOME','HTTP_PROXY','HTTPS_PROXY','ALL_PROXY']
child='import ctypes,json,os;from ctypes import wintypes as w;k=ctypes.WinDLL("kernel32");n=w.UINT();print(json.dumps({"package_code":k.GetCurrentPackageFullName(ctypes.byref(n),None),"TZ":os.environ.get("TZ")}))'
descendant=json.loads(subprocess.check_output([sys.executable,'-E','-s','-B','-c',child],creationflags=subprocess.CREATE_NO_WINDOW,text=True))
pathlib.Path(sys.argv[1]).write_text(json.dumps({'package_code':code,'environment':{key:os.environ.get(key) for key in keys},'descendant':descendant}))
'''


class SystemAppTests(unittest.TestCase):
    def test_both_codex_profiles_start_unpacked_with_windows_environment(self):
        expected = launcher.system_environment()
        for profile in ('.codex', '.codex1'):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory(prefix='seer-system-app-') as tmp:
                output = Path(tmp)/'environment and identity.json'
                overrides = {'TZ':'America/Los_Angeles', 'CODEX_TIMEZONE':'America/Los_Angeles',
                    'CODEX_HOME':str(Path(tmp)/profile), 'CODEX_SQLITE_HOME':str(Path(tmp)/profile),
                    'HTTP_PROXY':'http://127.0.0.1:9', 'HTTPS_PROXY':'http://127.0.0.1:9', 'ALL_PROXY':'http://127.0.0.1:9'}
                with mock.patch.dict(os.environ, overrides):
                    receipt = launcher.launch(sys.executable, ['-E','-s','-B','-c',PROBE,str(output)])
                    deadline = time.monotonic()+8
                    while not output.exists() and time.monotonic()<deadline:
                        time.sleep(0.02)
                    data = json.loads(output.read_text())
                    self.assertEqual(data['package_code'],15700)
                    self.assertEqual(data['descendant']['package_code'],15700)
                    self.assertEqual(data['descendant']['TZ'],expected.get('TZ'))
                    self.assertEqual(data['environment'],{key:expected.get(key) for key in overrides})
                    self.assertEqual({key:os.environ.get(key) for key in overrides},overrides)
                    self.assertEqual(receipt['package_identity'],'none')

    def test_missing_executable_is_rejected_before_launch(self):
        with tempfile.TemporaryDirectory(prefix='seer-system-app-') as tmp:
            with self.assertRaises(FileNotFoundError):
                launcher.launch(str(Path(tmp)/'absent.exe'),[])


if __name__ == '__main__':
    unittest.main(verbosity=2)
