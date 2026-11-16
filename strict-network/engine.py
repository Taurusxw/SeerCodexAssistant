"""Route streams from one Windows Job through its selected local SOCKS5 proxy."""

import asyncio
import base64
from contextlib import suppress
import ipaddress
import json
from pathlib import Path
import struct

import httpx
import mitmproxy_rs
import mitmproxy_windows

ROOT = Path(__file__).resolve().parent
REDIRECTOR = ROOT / 'runtime' / 'windows-redirector.exe'


async def socks_connect(proxy, destination):
    host, port = destination
    reader, writer = await asyncio.wait_for(asyncio.open_connection(*proxy), timeout=8)
    try:
        writer.write(b'\x05\x01\x00')
        await writer.drain()
        if await reader.readexactly(2) != b'\x05\x00':
            raise OSError('The selected SOCKS5 proxy requires unsupported authentication.')
        try:
            address = ipaddress.ip_address(host)
            encoded = bytes([1 if address.version == 4 else 4]) + address.packed
        except ValueError:
            name = host.encode('idna')
            if len(name) > 255:
                raise ValueError('SOCKS destination name is too long.')
            encoded = bytes([3, len(name)]) + name
        writer.write(b'\x05\x01\x00' + encoded + struct.pack('!H', port))
        await writer.drain()
        header = await reader.readexactly(4)
        if header[:3] != b'\x05\x00\x00':
            raise OSError(f'The selected SOCKS5 proxy rejected the connection ({header[1]}).')
        size = {1: 4, 4: 16}.get(header[3])
        if header[3] == 3:
            size = (await reader.readexactly(1))[0]
        if size is None:
            raise OSError('Invalid SOCKS5 response address type.')
        await reader.readexactly(size + 2)
        return reader, writer
    except BaseException:
        writer.close()
        await writer.wait_closed()
        raise


class Guard:
    def __init__(self, job, proxy, session, redirect_loopback_ports=()):
        self.job = job
        self.proxy = proxy
        self.session = Path(session)
        self.redirect_loopback_ports = sorted(set(redirect_loopback_ports) - {proxy[1]})
        self.server = None
        self.closed = None
        self.tasks = set()
        self.stopping = False
        self.stats = {'tcp_proxied': 0, 'proxy_relayed': 0, 'tcp_failed': 0, 'udp_blocked': 0, 'dns_proxied': 0}
        self.http = httpx.AsyncClient(
            proxy=f'socks5://{proxy[0]}:{proxy[1]}', trust_env=False, timeout=12,
        )

    async def start(self):
        if not REDIRECTOR.is_file():
            raise FileNotFoundError(f'The candidate packet filter has not been built: {REDIRECTOR}')
        self.session.mkdir(parents=True, exist_ok=True)
        ready = self.session / 'guard-ready.json'
        if ready.exists():
            raise RuntimeError('A new private session directory is required.')
        # Keep the receipt readable by the ordinary user after the elevated
        # helper publishes it. Truncating this existing file preserves its ACL.
        ready.with_suffix('.pending').write_bytes(b'')
        mitmproxy_windows.executable_path = lambda: REDIRECTOR
        self.server = await mitmproxy_rs.local.start_local_redirector(self.tcp, self.udp)
        self.closed = asyncio.ensure_future(self.server.wait_closed())
        self.closed.add_done_callback(lambda future: self.job.terminate())
        configuration = {'job_name': self.job.name, 'nonce': self.job.nonce, 'ready_path': str(ready),
                         'redirect_loopback_ports': self.redirect_loopback_ports}
        spec = 'job:' + base64.b64encode(json.dumps(configuration).encode()).decode()
        self.server.set_intercept(spec)
        try:
            async with asyncio.timeout(90):
                while not ready.exists():
                    if self.closed.done():
                        await self.closed
                        raise RuntimeError('The packet filter exited before becoming ready.')
                    await asyncio.sleep(0.05)
            receipt = json.loads(ready.read_text(encoding='utf-8'))
            if receipt.get('nonce') != self.job.nonce or receipt.get('job_name') != self.job.name:
                raise RuntimeError('Unexpected packet filter readiness receipt.')
            self.receipt = receipt
            return receipt
        except BaseException:
            await self.stop()
            raise

    def permitted_stream(self, stream):
        pid = stream.get_extra_info('pid')
        return pid is not None and self.job.contains(pid)

    async def tcp(self, stream):
        task = asyncio.current_task()
        self.tasks.add(task)
        writer = None
        try:
            if self.stopping:
                return
            if not self.permitted_stream(stream):
                raise RuntimeError('Intercepted stream does not belong to the candidate job.')
            destination = stream.get_extra_info('sockname')
            if not destination:
                raise RuntimeError('Intercepted TCP destination is unavailable.')
            if ipaddress.ip_address(destination[0]).is_loopback and destination[1] in self.redirect_loopback_ports:
                reader, writer = await asyncio.wait_for(asyncio.open_connection(*self.proxy), timeout=8)
                self.stats['proxy_relayed'] += 1
            else:
                reader, writer = await asyncio.wait_for(socks_connect(self.proxy, destination), timeout=12)
                self.stats['tcp_proxied'] += 1

            async def upstream():
                while data := await stream.read(65536):
                    writer.write(data)
                    await writer.drain()
                writer.write_eof()

            async def downstream():
                while data := await reader.read(65536):
                    stream.write(data)
                    await stream.drain()
                stream.write_eof()

            async with asyncio.TaskGroup() as group:
                group.create_task(upstream())
                group.create_task(downstream())
        except (Exception, asyncio.CancelledError):
            self.stats['tcp_failed'] += 1
        finally:
            if writer is not None:
                writer.close()
            with suppress(OSError):
                stream.close()
            self.tasks.discard(task)

    async def udp(self, stream):
        task = asyncio.current_task()
        self.tasks.add(task)
        try:
            if self.stopping:
                return
            destination = stream.get_extra_info('sockname')
            if not self.permitted_stream(stream) or not destination or destination[1] != 53:
                self.stats['udp_blocked'] += 1
                return
            while query := await stream.read(65535):
                result = await self.http.post('https://cloudflare-dns.com/dns-query',
                                              content=query, headers={'content-type': 'application/dns-message'})
                result.raise_for_status()
                stream.write(result.content)
                await stream.drain()
                self.stats['dns_proxied'] += 1
        except (Exception, asyncio.CancelledError):
            self.stats['udp_blocked'] += 1
        finally:
            with suppress(OSError):
                stream.close()
            self.tasks.discard(task)

    async def stop(self):
        self.stopping = True
        self.job.terminate()
        tasks = list(self.tasks)
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        if self.server is not None:
            self.server.close()
            try:
                await asyncio.wait_for(asyncio.shield(self.closed), timeout=8)
            except (Exception, asyncio.CancelledError):
                pass
            self.server = None
        await self.http.aclose()
