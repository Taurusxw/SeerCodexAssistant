"""Supervise one candidate Codex process group and its packet filter."""

import argparse
import asyncio
import base64
import json
import os
from pathlib import Path
import subprocess
import time
from urllib.parse import urlsplit
import uuid
import winreg

import psutil

from engine import Guard
from winjob import Job, LaunchMutex, resume

ROOT = Path(__file__).resolve().parent
POWERSHELL = Path(os.environ['WINDIR']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'


def powershell_env():
    env = dict(os.environ)
    env['PSModulePath'] = os.pathsep.join([
        str(POWERSHELL.parent / 'Modules'),
        str(Path(os.environ['ProgramFiles']) / 'WindowsPowerShell/Modules'),
    ])
    return env


def publish(path, data):
    pending = path.with_suffix('.pending')
    pending.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding='utf-8')
    pending.replace(path)


def assert_not_cancelled(session):
    if (session / 'cancel.request').exists():
        raise RuntimeError('Candidate startup was cancelled before activation.')


def assert_profile_idle(data_dir):
    for process in psutil.process_iter(['name', 'cmdline']):
        try:
            if process.info['name'] == 'ChatGPT.exe' and any(data_dir.lower() in arg.lower() for arg in process.info['cmdline'] or []):
                raise RuntimeError('The .codex1 window is still running; close it before starting the candidate.')
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            continue


def other_local_proxy_ports(prepared, selected):
    ports = {int(port) for port in prepared.get('ProxyPorts', [])}
    values = [value for key, value in os.environ.items() if key.upper() in ('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY')]
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r'Software\Microsoft\Windows\CurrentVersion\Internet Settings') as key:
            values.append(winreg.QueryValueEx(key, 'ProxyServer')[0])
    except OSError:
        pass
    for value in values:
        for endpoint in value.split(';'):
            endpoint = endpoint.split('=', 1)[-1].strip()
            try:
                parsed = urlsplit(endpoint if '://' in endpoint else 'http://' + endpoint)
                if parsed.hostname in ('127.0.0.1', 'localhost', '::1') and parsed.port:
                    ports.add(parsed.port)
            except ValueError:
                continue
    return sorted(ports - {selected})


async def launch_in_package(request, job, session):
    request = dict(request, verify_only=False, suspended_job=job.name,
                   nonce=str(uuid.uuid4()), result_path=str(session / 'package-receipt.json'))
    request['env'] = [[key, value] for key, value in request['env'] if key != 'CODEX_ASSISTANT_STRICT_MODE']
    request['env'].append(['CODEX_ASSISTANT_STRICT_MODE', '1'])
    request['args'] = list(request['args']) + ['--disable-quic']
    payload = base64.b64encode(json.dumps(request).encode()).decode()
    process = await asyncio.create_subprocess_exec(
        str(POWERSHELL), '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        str(ROOT / 'invoke-package.ps1'), '-Family', request['family_name'],
        '-App', request['app_id'], '-Helper', str(ROOT / 'runtime/codex-instance-helper.exe'),
        '-Payload', payload, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        env=powershell_env(),
        creationflags=subprocess.CREATE_NO_WINDOW,
    )
    _, stderr = await asyncio.wait_for(process.communicate(), timeout=15)
    if process.returncode:
        raise RuntimeError('Package launch failed: ' + stderr.decode(errors='replace')[-1500:])
    receipt_path = Path(request['result_path'])
    async with asyncio.timeout(12):
        while not receipt_path.is_file():
            await asyncio.sleep(0.05)
    receipt = json.loads(receipt_path.read_text(encoding='utf-8'))
    if receipt.get('nonce') != request['nonce'] or receipt.get('reply', {}).get('status') != 'suspended':
        raise RuntimeError('The package helper did not return a suspended candidate process.')
    pid = receipt['reply']['pid']
    if not job.contains(pid):
        raise RuntimeError('The candidate process was not assigned to its guarded job.')
    return pid


async def main(request_path, status_path, session_nonce):
    prepared = json.loads(request_path.read_text(encoding='utf-8-sig'))
    session = status_path.parent
    report = {'status': 'preparing', 'session_nonce': session_nonce, 'broker_pid': os.getpid()}
    job = None
    guard = None
    activated = False
    previous_config = None
    config_written = False
    config_path = Path(prepared['RuntimeConfigPath'])
    try:
        expected_home = (Path(os.environ['USERPROFILE']) / '.codex1').resolve()
        if config_path.resolve() != expected_home / 'codex1-runtime.json':
            raise RuntimeError('Unexpected candidate runtime configuration path.')
        if Path(prepared['Request']['codex_home']).resolve() != expected_home:
            raise RuntimeError('Unexpected candidate profile directory.')
        proxy_url = urlsplit(prepared['RuntimeConfig']['all_proxy'])
        if proxy_url.scheme != 'socks5h' or proxy_url.hostname != '127.0.0.1' or not proxy_url.port:
            raise RuntimeError('The candidate requires the selected local SOCKS5 proxy.')
        with LaunchMutex():
            try:
                assert_profile_idle(prepared['DataDir'])
                publish(status_path, report)
                job = Job()
                guard = Guard(job, (proxy_url.hostname, proxy_url.port), session,
                              other_local_proxy_ports(prepared, proxy_url.port))
                report['guard'] = await guard.start()
                assert_not_cancelled(session)
                # Recheck immediately before any shared profile configuration is changed.
                assert_profile_idle(prepared['DataDir'])
                previous_config = config_path.read_bytes() if config_path.exists() else None
                pending = config_path.with_name(config_path.name + '.' + session_nonce + '.tmp')
                pending.write_text(json.dumps(prepared['RuntimeConfig']), encoding='utf-8')
                pending.replace(config_path)
                config_written = True
                pid = await launch_in_package(prepared['Request'], job, session)
                assert_not_cancelled(session)
                resume(pid)
                activated = True
                report.update(status='started', pid=pid, timezone=prepared['Timezone'],
                              proxy=prepared['Proxy'], job_name=job.name)
                publish(status_path, report)
            except BaseException:
                if config_written and not activated:
                    if previous_config is None:
                        config_path.unlink(missing_ok=True)
                    else:
                        config_path.write_bytes(previous_config)
                raise
        while job.active:
            assert_not_cancelled(session)
            if guard.closed.done():
                await guard.closed
                raise RuntimeError('The candidate packet filter stopped unexpectedly.')
            await asyncio.sleep(0.2)
        report['status'] = 'closed'
    except BaseException as error:
        report.update(status='failed', error=f'{type(error).__name__}: {error}')
    finally:
        if guard is not None:
            report['stats'] = dict(guard.stats)
            await guard.stop()
        if job is not None:
            job.close()
        publish(status_path, report)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--request', type=Path, required=True)
    parser.add_argument('--status', type=Path, required=True)
    parser.add_argument('--session-nonce', required=True)
    arguments = parser.parse_args()
    asyncio.run(main(arguments.request.resolve(), arguments.status.resolve(), arguments.session_nonce))
