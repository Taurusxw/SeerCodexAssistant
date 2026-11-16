import asyncio
from contextlib import contextmanager
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch

import broker


class BrokerTests(unittest.IsolatedAsyncioTestCase):
    async def exercise(self, *, existing, cancel=False, busy=False):
        with tempfile.TemporaryDirectory(prefix='codex1-broker-test-') as tmp:
            root = Path(tmp)
            profile = root / '.codex1'
            profile.mkdir()
            config = profile / 'codex1-runtime.json'
            previous = b'{"previous":"preserved"}'
            if existing:
                config.write_bytes(previous)
            request = root / 'request.json'
            status = root / 'status.json'
            prepared = {
                'RuntimeConfigPath': str(config), 'DataDir': str(root / 'unused-app-data'),
                'Timezone': 'America/Los_Angeles', 'Proxy': '127.0.0.1:54770',
                'RuntimeConfig': {'all_proxy': 'socks5h://127.0.0.1:54770'},
                'Request': {'codex_home': str(profile)},
            }
            request.write_text(json.dumps(prepared), encoding='utf-8')
            job = Mock()
            job.name = 'Local\\Codex1Strict-fixture'
            guard = Mock()
            guard.stats = {}
            guard.start = AsyncMock(return_value={'status': 'guard_ready'})
            guard.stop = AsyncMock()

            @contextmanager
            def mutex():
                try:
                    yield
                finally:
                    # Restoration must finish before a second launcher gets the lock.
                    if existing:
                        self.assertEqual(config.read_bytes(), previous)
                    else:
                        self.assertFalse(config.exists())

            async def launch(*args):
                if cancel:
                    (root / 'cancel.request').write_text('cancel')
                    return 1234
                raise RuntimeError('fixture launch failure')

            idle = Mock(side_effect=RuntimeError('profile is busy') if busy else None)
            with patch.dict(os.environ, USERPROFILE=str(root)), \
                    patch.object(broker, 'LaunchMutex', mutex), \
                    patch.object(broker, 'Job', return_value=job) as factory, \
                    patch.object(broker, 'Guard', return_value=guard), \
                    patch.object(broker, 'assert_profile_idle', idle), \
                    patch.object(broker, 'other_local_proxy_ports', return_value=[]), \
                    patch.object(broker, 'launch_in_package', side_effect=launch), \
                    patch.object(broker, 'resume') as resume:
                await broker.main(request, status, 'fixture')
                self.assertEqual(json.loads(status.read_text())['status'], 'failed')
                resume.assert_not_called()
                if busy:
                    factory.assert_not_called()
                    guard.start.assert_not_called()
                else:
                    self.assertEqual(idle.call_count, 2)
                    guard.stop.assert_awaited_once()
            if existing:
                self.assertEqual(config.read_bytes(), previous)
            else:
                self.assertFalse(config.exists())

    async def test_failed_start_restores_previous_config_under_lock(self):
        await self.exercise(existing=True)

    async def test_failed_first_start_removes_its_new_config(self):
        await self.exercise(existing=False)

    async def test_cancelled_start_never_resumes_candidate(self):
        await self.exercise(existing=True, cancel=True)

    async def test_busy_profile_never_starts_a_guard(self):
        await self.exercise(existing=True, busy=True)


if __name__ == '__main__':
    unittest.main(verbosity=2)
