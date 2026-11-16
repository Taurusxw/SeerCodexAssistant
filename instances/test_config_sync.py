from pathlib import Path
import tomllib
import unittest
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

if __name__=='__main__':
    unittest.main()
