"""Read-only task compatibility checks using the selected proxy and test profiles."""

import argparse
import asyncio
import ctypes
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import psutil

from broker import powershell_env, other_local_proxy_ports
from engine import Guard
from winjob import Job, resume

ROOT = Path(__file__).resolve().parent


async def child(job, args, env, timeout=35):
    process = job.launch_suspended(args, env=env, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
    resume(process.pid)
    try:
        stdout, stderr = await asyncio.to_thread(process.communicate, timeout=timeout)
    except BaseException:
        job.terminate()
        raise
    return process.returncode, stdout.strip(), stderr.strip()


async def main(output, proxy_account_id=None):
    command = "& '" + str(ROOT.parent / 'start-codex1.ps1') + "' -PrepareOnly | ConvertTo-Json -Depth 10"
    if proxy_account_id:
        command = command.replace(' -PrepareOnly', " -ProxyAccountId '" + proxy_account_id.replace("'", "''") + "' -PrepareOnly")
    powershell = Path(os.environ['WINDIR']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    preparation = subprocess.run([str(powershell), '-NoProfile', '-Command', command],
                                 env=powershell_env(), capture_output=True, text=True, errors='replace')
    if preparation.returncode:
        raise RuntimeError(preparation.stderr[-1600:])
    prepared = json.loads(preparation.stdout)
    proxy_port = int(prepared['Proxy'].rsplit(':', 1)[1])
    report = {'status': 'running', 'checks': [], 'results': {},
              'supervisor_admin': bool(ctypes.windll.shell32.IsUserAnAdmin())}
    job = Job()
    guard = None
    try:
        with tempfile.TemporaryDirectory(prefix='codex1-live-check-', ignore_cleanup_errors=True) as tmp:
            session = Path(tmp)
            guard = Guard(job, ('127.0.0.1', proxy_port), session,
                          other_local_proxy_ports(prepared, proxy_port))
            report['guard'] = await guard.start()
            env = {key: value for key, value in os.environ.items() if key.upper() not in {
                'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'NODE_OPTIONS',
                'OPENAI_API_KEY', 'CODEX_API_KEY', 'CODEX_ACCESS_TOKEN', 'CODEX_HOME',
            }}
            env.update(GIT_TERMINAL_PROMPT='0', GCM_INTERACTIVE='Never', TZ='America/Los_Angeles')

            dns_code = '''import socket,struct
query=struct.pack('!6H',0x7a31,0x100,1,0,0,0)+b'\\x07example\\x03com\\x00'+struct.pack('!2H',1,1)
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(20)
s.sendto(query,('1.1.1.1',53));reply=s.recv(65535);s.close()
ident,flags,questions,answers,_,_=struct.unpack('!6H',reply[:12])
assert ident==0x7a31 and flags & 0x8000 and flags & 15 == 0 and answers > 0
print('proxy-dns-ok')'''
            status, stdout, stderr = await child(job, [sys.executable, '-c', dns_code], env)
            assert status == 0 and stdout == 'proxy-dns-ok' and guard.stats['dns_proxied'] > 0, (stdout, stderr)
            report['checks'].append('process_udp_dns_uses_doh_inside_selected_proxy')

            code = 'import urllib.request;opener=urllib.request.build_opener(urllib.request.ProxyHandler({}));print(opener.open("https://api64.ipify.org?format=json",timeout=20).read().decode())'
            status, stdout, stderr = await child(job, [sys.executable, '-c', code], env)
            assert status == 0, stderr
            ip = json.loads(stdout)['ip']
            report['results']['python_ip'] = ip
            report['checks'].append('python_direct_https_uses_proxy')

            node_root = Path(os.environ['LOCALAPPDATA']) / 'OpenAI/Codex/runtimes/cua_node'
            node = max(node_root.glob('*/bin/node.exe'), key=lambda path: path.stat().st_mtime)
            node_code = 'require("node:https").get("https://api64.ipify.org?format=json",r=>{let t="";r.on("data",v=>t+=v);r.on("end",()=>console.log(t));}).on("error",e=>{console.error(e);process.exitCode=1})'
            status, stdout, stderr = await child(job, [str(node), '-e', node_code], env)
            assert status == 0, stderr
            report['results']['node_ip'] = json.loads(stdout)['ip']
            assert report['results']['node_ip'] == ip, report['results']
            report['checks'].append('node_without_preload_uses_same_proxy')

            status, stdout, stderr = await child(job, [shutil.which('git'), '-c', 'http.proxy=',
                '-c', 'credential.helper=', 'ls-remote', 'https://github.com/openai/codex.git', 'HEAD'], env)
            assert status == 0 and re.search(r'^[0-9a-f]{40}\s+HEAD$', stdout, re.M), (stdout, stderr)
            report['checks'].append('git_https_read_succeeds')

            cli = dict(prepared['Request']['env'])['CODEX_CLI_PATH']
            backend_env = dict(env, CODEX_CLI_PATH=cli)
            backend_env.update({key: value for key, value in prepared['Request']['env']
                                if key.startswith('CODEX_ASSISTANT_') or key == 'CODEX_CAPACITY_RETRY'})
            backend_env['CODEX_ASSISTANT_STRICT_MODE'] = '1'
            status, stdout, stderr = await child(job, [sys._base_executable, '-X', 'utf8',
                str(ROOT.parent / 'test-isolated.py')], backend_env, timeout=130)
            assert status == 0, (stdout[-1000:], stderr[-1800:])
            report['results']['backend'] = json.loads(stdout)
            report['checks'].append('codex_local_model_task_retains_los_angeles_context')

            edge = Path(os.environ.get('ProgramFiles(x86)', 'C:/Program Files (x86)')) / 'Microsoft/Edge/Application/msedge.exe'
            if not edge.is_file():
                edge = Path(os.environ['ProgramFiles']) / 'Microsoft/Edge/Application/msedge.exe'
            if edge.is_file():
                profile = session / 'edge-profile'
                browser_process = job.launch_suspended([str(edge), '--headless=new', '--no-first-run',
                    '--disable-sync', '--disable-default-apps', '--disable-background-networking',
                    '--disable-quic', '--remote-debugging-port=0', '--user-data-dir=' + str(profile),
                    'about:blank'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                resume(browser_process.pid)
                port_file = profile / 'DevToolsActivePort'
                async with asyncio.timeout(20):
                    while not port_file.is_file():
                        await asyncio.sleep(0.1)
                port = int(port_file.read_text().splitlines()[0])
                listeners = [connection for connection in psutil.net_connections('tcp')
                             if connection.status == psutil.CONN_LISTEN and connection.laddr.port == port]
                assert any(connection.pid and job.contains(connection.pid) for connection in listeners), 'Browser debugging listener escaped the candidate job.'
                playwright = str(node.parent / 'node_modules/playwright-core').replace('\\', '/')
                controller = '''(async()=>{
                  const {chromium}=require(PLAYWRIGHT);
                  const browser=await chromium.connectOverCDP(ENDPOINT);
                  try {
                    const context=browser.contexts()[0];
                    const page=context.pages()[0] || await context.newPage();
                    await page.goto('https://api64.ipify.org?format=json',{waitUntil:'domcontentloaded',timeout:20000});
                    console.log(await page.textContent('body'));
                  } finally { await browser.close(); }
                })().catch(e=>{console.error(e);process.exit(1)});'''
                controller = controller.replace('PLAYWRIGHT', json.dumps(playwright)).replace('ENDPOINT', json.dumps(f'http://127.0.0.1:{port}'))
                controller_process = await asyncio.create_subprocess_exec(str(node), '-e', controller, env=env,
                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                    creationflags=subprocess.CREATE_NO_WINDOW)
                try:
                    stdout, stderr = await asyncio.wait_for(controller_process.communicate(), timeout=30)
                except BaseException:
                    controller_process.kill()
                    await controller_process.wait()
                    raise
                assert controller_process.returncode == 0 and ip.encode() in stdout, (stdout[-700:], stderr[-1600:])
                report['results']['browser_ip'] = json.loads(stdout)['ip']
                report['checks'].append('headless_browser_and_external_cdp_controller_work')
            else:
                raise RuntimeError('The installed Edge browser was not found for the compatibility check.')
            report['stats'] = dict(guard.stats)
            report['status'] = 'passed'
    except BaseException as error:
        report.update(status='failed', error=f'{type(error).__name__}: {error}')
        if guard is not None:
            report['stats'] = dict(guard.stats)
        raise
    finally:
        if guard is not None:
            await guard.stop()
        job.close()
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(report, indent=2), encoding='utf-8')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--proxy-account-id')
    args = parser.parse_args()
    asyncio.run(main(args.output.resolve(), args.proxy_account_id))
