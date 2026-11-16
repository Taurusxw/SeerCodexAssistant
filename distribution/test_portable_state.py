"""Portable window identity checks without launching a desktop client."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

import psutil


SOURCE = Path(__file__).with_name('portable-state.py')
PROFILE = 'C:/fixture/portable-profile'


class PortableStateTests(unittest.TestCase):
    def process(self, pid=1, name='chatgpt.exe', args=None, **environment):
        args = args or ['ChatGPT.exe']
        process = Mock(pid=pid, info={'name': name, 'cmdline': args})
        process.cmdline.return_value = args
        process.environ.return_value = {
            'CODEX_ASSISTANT_LAUNCH_MODE': 'portable',
            'CODEX_HOME': PROFILE, 'CODEX_ASSISTANT_ROOT': str(SOURCE.parent),
            **environment,
        }
        return process

    def read(self, processes):
        output = io.StringIO()
        with patch.object(psutil, 'process_iter', return_value=processes), \
                patch.object(sys, 'argv', [str(SOURCE), PROFILE]), redirect_stdout(output):
            exec(compile(SOURCE.read_bytes(), str(SOURCE), 'exec'), {'__file__': str(SOURCE)})
        return json.loads(output.getvalue())

    def test_main_window_requires_its_profile_root_and_mode(self):
        unrelated = self.process(pid=2, name='other.exe')
        renderer = self.process(pid=3, args=['ChatGPT.exe', '--type=renderer'])
        wrong = [self.process(**{field: 'wrong'}) for field in (
            'CODEX_HOME', 'CODEX_ASSISTANT_ROOT', 'CODEX_ASSISTANT_LAUNCH_MODE')]
        result = self.read([unrelated, renderer, *wrong, self.process(pid=9)])
        self.assertEqual(result, {'Matched': True, 'Pid': 9, 'CustomProxy': False})
        unrelated.cmdline.assert_not_called()
        unrelated.environ.assert_not_called()
        renderer.environ.assert_not_called()

    def test_custom_proxy_is_reported_for_the_matching_main_window(self):
        result = self.read([self.process(args=['ChatGPT.exe', '--proxy-server=http://127.0.0.1:1234'])])
        self.assertEqual(result, {'Matched': True, 'Pid': 1, 'CustomProxy': True})

    def test_multiple_matching_windows_do_not_report_one_owner(self):
        self.assertEqual(self.read([self.process(pid=1), self.process(pid=2)]), {'Matched': False})

    def test_inaccessible_command_line_does_not_hide_another_window(self):
        denied = self.process(pid=2)
        denied.info['cmdline'] = None
        denied.cmdline.side_effect = psutil.AccessDenied(pid=2)
        denied.environ.side_effect = psutil.AccessDenied(pid=2)
        self.assertEqual(self.read([denied, self.process(pid=9)]), {'Matched': True, 'Pid': 9, 'CustomProxy': False})


if __name__ == '__main__':
    unittest.main()
