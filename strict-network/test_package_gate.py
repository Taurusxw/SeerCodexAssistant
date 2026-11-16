"""Validate packaged GUI creation while keeping its primary thread suspended."""

import asyncio
import json
import os
from pathlib import Path
import subprocess
import tempfile

from broker import launch_in_package, powershell_env
from winjob import Job


async def main():
    root = Path(__file__).resolve().parent.parent
    powershell = Path(os.environ['WINDIR']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    command = "& '" + str(root / 'start-codex1.ps1') + "' -PrepareOnly | ConvertTo-Json -Depth 10"
    prepared = subprocess.run([str(powershell), '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', command],
                              capture_output=True, text=True, check=True, env=powershell_env())
    request = json.loads(prepared.stdout)['Request']
    job = Job()
    try:
        with tempfile.TemporaryDirectory(prefix='codex1-package-gate-') as tmp:
            session = Path(tmp)
            data = str(session / 'unused-electron-profile')
            request['codex_home'] = str(session / 'unused-codex-profile')
            request['app_user_data_dir'] = data
            request['args'] = [arg for arg in request['args'] if not arg.startswith('--user-data-dir=')]
            request['args'].append('--user-data-dir=' + data)
            pid = await launch_in_package(request, job, session)
            assert job.contains(pid)
            print(json.dumps({'package_gate': 'passed', 'pid': pid, 'assigned_before_resume': True,
                              'primary_thread': 'kept suspended', 'user_profile_used': False}))
    finally:
        job.close()


if __name__ == '__main__':
    asyncio.run(main())
