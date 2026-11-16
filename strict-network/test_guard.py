"""Candidate-only packet-filter checks. Requires Windows administrator rights."""

import argparse
import asyncio
import ctypes
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import psutil

from engine import Guard
from winjob import Job, resume

ROOT = Path(__file__).resolve().parent
TARGET = ('203.0.113.77', 4567)


async def fake_proxy(reader, writer):
    try:
        version, count = await reader.readexactly(2)
        await reader.readexactly(count)
        writer.write(b'\x05\x00')
        await writer.drain()
        header = await reader.readexactly(4)
        length = {1: 4, 4: 16}.get(header[3])
        if header[3] == 3:
            length = (await reader.readexactly(1))[0]
        address = await reader.readexactly(length)
        port = struct.unpack('!H', await reader.readexactly(2))[0]
        if header[3] == 1 and socket.inet_ntop(socket.AF_INET, address) == TARGET[0] and port == TARGET[1]:
            writer.write(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
            await writer.drain()
            if await reader.readexactly(12) == b'raw-tcp-test':
                writer.write(b'strict-proxy-ok')
                await writer.drain()
    except (Exception, asyncio.CancelledError):
        pass
    finally:
        writer.close()


def fixture_env():
    removed = {'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'NODE_OPTIONS',
               'OPENAI_API_KEY', 'CODEX_API_KEY', 'CODEX_ACCESS_TOKEN'}
    return {key: value for key, value in os.environ.items() if key.upper() not in removed}


async def run_child(job, code, *args):
    process = job.launch_suspended([sys.executable, '-c', code, *args],
                                   env=fixture_env(), stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True)
    assert job.contains(process.pid)
    resume(process.pid)
    stdout, stderr = await asyncio.to_thread(process.communicate, timeout=18)
    return process, stdout.strip(), stderr.strip()


async def main(output):
    if not ctypes.windll.shell32.IsUserAnAdmin():
        raise PermissionError('The candidate kernel-filter tests require administrator rights.')
    report = {'status': 'running', 'checks': []}
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(report), encoding='utf-8')
    proxy = await asyncio.start_server(fake_proxy, '127.0.0.1', 0)
    proxy_address = proxy.sockets[0].getsockname()[:2]
    job = Job()
    guard = None
    other_hits = []
    async def local_echo(reader, writer):
        other_hits.append(True)
        writer.write(await reader.read(64));await writer.drain();writer.close()
    other_proxy = await asyncio.start_server(local_echo, '127.0.0.1', 0)
    forbidden_port = other_proxy.sockets[0].getsockname()[1]
    try:
        with tempfile.TemporaryDirectory(prefix='codex1-strict-test-') as tmp:
            guard = Guard(job, proxy_address, Path(tmp), redirect_loopback_ports=[forbidden_port])
            report['guard'] = await guard.start()
            output.write_text(json.dumps(report), encoding='utf-8')
            code = 'import socket;s=socket.create_connection(("203.0.113.77",4567),8);s.sendall(b"raw-tcp-test");data=s.recv(64);assert data==b"strict-proxy-ok",data;print(data.decode());s.close()'
            process, stdout, stderr = await run_child(job, code)
            assert process.returncode == 0 and stdout == 'strict-proxy-ok', (stdout, stderr, guard.stats)
            report['checks'].append('raw_tcp_uses_selected_proxy')

            child = 'import subprocess,sys;subprocess.run([sys.executable,"-c",' + repr(code) + '],check=True)'
            process, stdout, stderr = await run_child(job, child)
            assert process.returncode == 0 and stdout == 'strict-proxy-ok', (stdout, stderr)
            report['checks'].append('new_child_inherits_job_before_network')

            node_root = Path(os.environ['LOCALAPPDATA']) / 'OpenAI/Codex/runtimes/cua_node'
            node = max(node_root.glob('*/bin/node.exe'), key=lambda path: path.stat().st_mtime)
            node_code = 'const s=require("node:net").connect({host:"203.0.113.77",port:4567},()=>s.write("raw-tcp-test"));s.on("data",v=>{console.log(v.toString());s.end()});s.on("error",()=>process.exitCode=1)'
            node_process = job.launch_suspended([str(node), '-e', node_code], env=fixture_env(),
                                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            resume(node_process.pid)
            node_out, node_err = await asyncio.to_thread(node_process.communicate, timeout=15)
            assert node_process.returncode == 0 and node_out.strip() == 'strict-proxy-ok', node_err
            report['checks'].append('node_raw_tcp_requires_no_http_patch')

            async def local_echo(reader, writer):
                writer.write(await reader.read(64));await writer.drain();writer.close()
            local = await asyncio.start_server(local_echo, '127.0.0.1', 0)
            port = local.sockets[0].getsockname()[1]
            local_code = f'import socket;s=socket.create_connection(("127.0.0.1",{port}),4);s.sendall(b"local-ok");print(s.recv(64).decode());s.close()'
            before = guard.stats['tcp_proxied']
            process, stdout, stderr = await run_child(job, local_code)
            assert process.returncode == 0 and stdout == 'local-ok', (stdout, stderr)
            assert guard.stats['tcp_proxied'] == before
            control = await asyncio.create_subprocess_exec(sys.executable, '-c', local_code,
                                                          stdout=asyncio.subprocess.PIPE,
                                                          stderr=asyncio.subprocess.PIPE,
                                                          creationflags=subprocess.CREATE_NO_WINDOW)
            control_out, _ = await control.communicate()
            assert control.returncode == 0 and control_out.strip() == b'local-ok'
            local.close();await local.wait_closed()
            report['checks'].append('loopback_and_unrelated_process_remain_usable')

            relay_code = 'import asyncio\nfrom engine import socks_connect\nasync def main():\n r,w=await socks_connect(("127.0.0.1",'+str(forbidden_port)+'),("203.0.113.77",4567));w.write(b"raw-tcp-test");await w.drain();data=await r.read(64);assert data==b"strict-proxy-ok",data;print(data.decode());w.close()\nasyncio.run(main())'
            before_other = len(other_hits)
            process, stdout, stderr = await run_child(job, relay_code)
            assert process.returncode == 0 and stdout == 'strict-proxy-ok', (stdout, stderr)
            assert len(other_hits) == before_other
            control_code = f'import socket;s=socket.create_connection(("127.0.0.1",{forbidden_port}),2);s.sendall(b"control-ok");assert s.recv(64)==b"control-ok"'
            control = await asyncio.create_subprocess_exec(sys.executable, '-c', control_code,
                                                          creationflags=subprocess.CREATE_NO_WINDOW)
            assert await control.wait() == 0
            report['checks'].append('other_local_proxy_is_redirected_only_for_candidate_job')

            udp_code = 'import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(1);s.sendto(b"blocked-udp",("203.0.113.77",4568));\ntry:s.recv(64);raise SystemExit(1)\nexcept OSError:print("udp-blocked")'
            process, stdout, stderr = await run_child(job, udp_code)
            assert process.returncode == 0 and stdout == 'udp-blocked', (stdout, stderr)
            assert guard.stats['udp_blocked'] > 0
            report['checks'].append('unsupported_udp_is_blocked')

            proxy.close();await proxy.wait_closed()
            process, stdout, stderr = await run_child(job, code)
            assert process.returncode != 0 and 'strict-proxy-ok' not in stdout, (process.returncode, stdout, stderr)
            assert guard.stats['tcp_failed'] > 0
            report['checks'].append('proxy_failure_does_not_connect_directly')

            sleeper = job.launch_suspended([sys.executable, '-c', 'import time;time.sleep(30)'], env=fixture_env())
            resume(sleeper.pid)
            psutil.Process(guard.receipt['guard_pid']).kill()
            await asyncio.to_thread(sleeper.wait, timeout=6)
            assert sleeper.returncode != 0
            report['checks'].append('filter_failure_terminates_candidate_job')
            report['stats'] = guard.stats
            report['status'] = 'passed'
    except BaseException as error:
        report.update(status='failed', error=f'{type(error).__name__}: {error}')
        if guard is not None:
            report['stats'] = guard.stats
        raise
    finally:
        if guard is not None:
            await guard.stop()
        job.close()
        proxy.close();await proxy.wait_closed()
        other_proxy.close();await other_proxy.wait_closed()
        output.write_text(json.dumps(report, indent=2), encoding='utf-8')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    asyncio.run(main(args.output.resolve()))
