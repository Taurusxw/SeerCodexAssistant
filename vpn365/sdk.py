"""The installed 365VPN SDK boundary: private profiles and explicit proxy ports."""

from __future__ import annotations

import base64
import ctypes
from ctypes import wintypes
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from types import SimpleNamespace
import uuid

from vpn365 import core_paths

ROOT=Path(__file__).resolve().parent
PROJECT=ROOT.parent
COMPATIBILITY=json.loads((ROOT/'compatibility.json').read_text(encoding='utf-8'))
RESULT_PREFIX='VPN365_RESULT '


class _CredentialCache:
    """The kernel removes the input cache even when its worker is terminated."""
    def __init__(self,path: Path,data: bytes):
        self.kernel=ctypes.WinDLL('kernel32',use_last_error=True)
        self.kernel.CreateFileW.argtypes=[wintypes.LPCWSTR,wintypes.DWORD,wintypes.DWORD,ctypes.c_void_p,wintypes.DWORD,wintypes.DWORD,ctypes.c_void_p]
        self.kernel.CreateFileW.restype=ctypes.c_void_p
        self.kernel.WriteFile.argtypes=[ctypes.c_void_p,ctypes.c_void_p,wintypes.DWORD,ctypes.POINTER(wintypes.DWORD),ctypes.c_void_p]
        self.kernel.WriteFile.restype=wintypes.BOOL
        self.kernel.CloseHandle.argtypes=[ctypes.c_void_p]
        self.handle=self.kernel.CreateFileW(str(path),0xC0010000,7,None,1,0x04000100,None)
        if self.handle in (None,ctypes.c_void_p(-1).value):
            self.handle=None
            raise ValueError('无法创建 365VPN 私有登录缓存。')
        written=wintypes.DWORD()
        buffer=ctypes.create_string_buffer(data)
        if not self.kernel.WriteFile(self.handle,buffer,len(data),ctypes.byref(written),None) or written.value!=len(data):
            self.close()
            raise ValueError('365VPN 私有登录缓存写入失败。')

    def close(self):
        if self.handle is not None:
            self.kernel.CloseHandle(self.handle)
            self.handle=None


def _verified_core() -> tuple[Path, str]:
    for path in core_paths():
        if path.is_symlink() or path.is_junction():
            raise ValueError('365VPN 内核位置需要核对，请恢复正常安装目录。')
        if path.exists():
            break
    else:
        raise ValueError('未检测到 365VPN 内核，请先安装并登录 365VPN。')
    if not path.is_file():
        raise ValueError('365VPN 内核位置需要核对，请恢复正常安装目录。')
    with path.open('rb') as stream:
        digest=hashlib.file_digest(stream,'sha256').hexdigest().upper()
    if digest not in _startup_versions(path):
        raise ValueError('365VPN 内核版本已变化，需要完成兼容验证后再使用此来源。')
    return path, digest


def _startup_versions(path: Path) -> dict[str, str]:
    key = 'app_version_by_bridge_sha256' if path.name == '365vpn.dll' else 'app_version_by_core_sha256'
    return COMPATIBILITY.get(key, {})


def installed_core(expected_sha256: str | None = None) -> Path:
    path, digest = _verified_core()
    if expected_sha256 is not None and digest != expected_sha256:
        raise ValueError('365VPN 内核在准备线路时已更新，请刷新线路后重试。')
    return path


def global_data_root() -> Path:
    return Path(os.environ.get('PROGRAMDATA',r'C:\ProgramData'))/'365VPN'


class ReservedPortWatch:
    """Keep checking the shared port without rereading an unchanged record."""

    def __init__(self, data_root: Path | None = None):
        self.path = (data_root or global_data_root()) / 'port'
        self.identity = None
        self.port = None

    def ports(self) -> set[int]:
        # The installed helper monitors this shared port and may alter system routing.
        result = {int(COMPATIBILITY['global_default_port'])}
        try:
            try:
                info = self.path.stat()
            except FileNotFoundError:
                self.identity = self.port = None
                return result
            identity = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
            if identity != self.identity:
                port = int(self.path.read_text(encoding='utf-8-sig').strip())
                if not 1 <= port <= 65535:
                    raise ValueError
                self.identity, self.port = identity, port
        except (OSError, ValueError) as error:
            raise ValueError('365VPN 全局服务端口记录无效，请先在原客户端检查配置。') from error
        if self.port is not None:
            result.add(self.port)
        return result


def reserved_ports(data_root: Path | None = None) -> set[int]:
    return ReservedPortWatch(data_root).ports()


def _bootstrap() -> dict:
    _, digest = _verified_core()
    cache=Path(os.environ['APPDATA'])/'365VPN/.config.dat'
    try:data=cache.read_bytes()
    except OSError as error:
        raise ValueError('未找到 365VPN 登录缓存，请先在原客户端登录并刷新线路。') from error
    if not data or len(data)>8*1024*1024:
        raise ValueError('365VPN 登录缓存无效，请在原客户端刷新后重试。')
    return {'cache_b64':base64.b64encode(data).decode('ascii'),
            'global_data_root':str(global_data_root().resolve()),'core_sha256':digest}


def prepare_worker(tag: str,port: int) -> dict:
    if not isinstance(tag,str) or not tag or len(tag)>128 or any(ord(character)<32 for character in tag):
        raise ValueError('365VPN 地区名称无效，请刷新后重新选择。')
    if not isinstance(port,int) or not 1<=port<=65535 or port in reserved_ports():
        raise ValueError('独立端口与 365VPN 全局服务冲突，请重新启动此套装。')
    return dict(_bootstrap(),tag=tag,port=port)


def worker_command(session_path: Path) -> list[str]:
    return [sys.executable,'-X','utf8','-B',str(ROOT/'worker.py'),'--data-dir',str(session_path)]


def private_environment(root: Path) -> dict[str,str]:
    environment={key:value for key,value in os.environ.items() if key.upper() not in {'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY'}}
    environment.update(APPDATA=str(root/'appdata'),LOCALAPPDATA=str(root/'localappdata'),PROGRAMDATA=str(root/'programdata'))
    return environment


def remove_query(root: Path) -> None:
    owner=PROJECT/'.runtime/vpn365-query'
    if root.resolve().parent!=owner.resolve() or not re.fullmatch(r'[0-9a-f]{32}',root.name):
        raise ValueError('365VPN 临时查询目录超出范围。')
    def onexc(function,filename,error):
        # The worker and its caller may both finish the same query cleanup.
        if not isinstance(error,FileNotFoundError):raise error
    shutil.rmtree(root,onexc=onexc)


def read_regions() -> list[dict]:
    packet=_bootstrap()
    owner=PROJECT/'.runtime/vpn365-query'
    root=owner/uuid.uuid4().hex
    root.mkdir(parents=True)
    try:
        command=worker_command(root)+['--catalog']
        result=subprocess.run(command,input=json.dumps(packet).encode(),stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                              cwd=root,env=private_environment(root),creationflags=subprocess.CREATE_NO_WINDOW,timeout=12)
        replies=[line[len(RESULT_PREFIX):] for line in result.stdout.decode('utf-8',errors='replace').splitlines() if line.startswith(RESULT_PREFIX)]
        if result.returncode or not replies:
            raise ValueError('365VPN 地区读取失败，请检查原客户端的登录状态和线路缓存。')
        response=json.loads(replies[-1])
        if response.get('Status')!='ok':raise ValueError(response.get('Message','365VPN 地区读取失败。'))
        return response['Regions']
    except subprocess.TimeoutExpired as error:
        raise ValueError('读取 365VPN 地区超时，请检查客户端安装和登录状态。') from error
    finally:
        remove_query(root)


def _decode_cache(value: str) -> bytes:
    try:data=base64.b64decode(value,validate=True)
    except (ValueError,TypeError) as error:raise ValueError('365VPN 登录缓存传输失败，请重试。') from error
    if not data or len(data)>8*1024*1024:raise ValueError('365VPN 登录缓存无效。')
    return data


class NativeCore:
    def __init__(self,root: Path,packet: dict):
        root=root.resolve()
        if not root.is_dir() or root.is_symlink() or root.is_junction():raise ValueError('365VPN 私有资料目录无效。')
        data=_decode_cache(packet.get('cache_b64'))
        self.root=root
        self.global_root=Path(packet['global_data_root'])
        self._port_watch=ReservedPortWatch(self.global_root)
        self.port=None
        self._configure_environment()
        digest = packet['core_sha256']
        path = installed_core(digest)
        library = ctypes.CDLL(str(path))
        bridge = path.name == '365vpn.dll'
        if bridge:
            self.core = SimpleNamespace(
                Startup=library.v365_Startup, Connect=library.v365_StartProxy,
                GetCachedAppData=library.v365_GetCachedAppData, GetState=library.v365_GetProxyState,
                Stop=library.v365_StopProxy, FreeCString=library.v365_FreeCString,
                SetAllowLAN=library.v365_SetProxyAllowLAN, SetAllowIPv6=library.v365_SetProxyAllowIPv6,
            )
            library.v365_SetAppDirectory.argtypes = [ctypes.c_char_p]
            library.v365_SetAppDirectory.restype = None
        else:
            self.core = library
        self.core.Startup.argtypes=[ctypes.c_char_p] if bridge else [ctypes.c_char_p,ctypes.c_char_p]
        self.core.Startup.restype=None
        self.core.Connect.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_uint32]
        self.core.Connect.restype=ctypes.c_void_p
        for name in ('GetCachedAppData','GetState'):
            function=getattr(self.core,name)
            function.argtypes=[]
            function.restype=ctypes.c_void_p
        self.core.Stop.argtypes = []
        self.core.Stop.restype = None if bridge else ctypes.c_void_p
        self.core.FreeCString.argtypes=[ctypes.c_void_p]
        self.core.FreeCString.restype=None
        for name in ('SetAllowLAN','SetAllowIPv6'):
            function=getattr(self.core,name)
            function.argtypes=[ctypes.c_bool]
            function.restype=None
        self._cache=_CredentialCache(root/'.config.dat',data)
        options={'screenWidth':100,'screenHeight':100,'appVersion':_startup_versions(path)[digest],'language':'zh'}
        encoded = base64.b64encode(json.dumps(options).encode())[::-1]
        root_utf8 = str(root).encode()
        try:
            if bridge:
                library.v365_SetAppDirectory(root_utf8)
                self.core.Startup(encoded)
            else:
                self.core.Startup(root_utf8, encoded)
            self.core.SetAllowLAN(False)
            self.core.SetAllowIPv6(False)
        except Exception:
            self._cache.close()
            raise

    def _configure_environment(self):
        for name in list(os.environ):
            if name.upper() in {'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY'}:os.environ.pop(name,None)
        os.environ.update(APPDATA=str(self.root/'appdata'),LOCALAPPDATA=str(self.root/'localappdata'),PROGRAMDATA=str(self.root/'programdata'))

    def _take_string(self,pointer):
        if not pointer:return b''
        try:return ctypes.string_at(pointer)
        finally:self.core.FreeCString(pointer)

    def regions(self) -> list[dict]:
        raw=self._take_string(self.core.GetCachedAppData())
        try:data=json.loads(raw)
        except (ValueError,UnicodeError) as error:raise ValueError('365VPN 缓存无法读取，请在原客户端刷新后重试。') from error
        user=data.get('user',{})
        if not data.get('access_token') or user.get('is_expired') or user.get('is_vip_expired'):
            raise ValueError('请先在 365VPN 客户端登录，并确认账号线路可用。')
        rows=[]
        for tag,value in data.get('servers',{}).items():
            if not isinstance(value,dict):continue
            country=str(value.get('iso_code','')).upper()
            if isinstance(tag,str) and tag and re.fullmatch(r'[A-Z]{2}',country):
                rows.append({'Tag':tag,'Label':str(value.get('name') or tag),'Country':country})
        if not rows:raise ValueError('365VPN 缓存中没有地区，请先在原客户端刷新线路。')
        return rows

    def connect(self,tag: str,port: int):
        if tag not in {region['Tag'] for region in self.regions()}:raise ValueError('365VPN 地区已变化，请刷新后重新选择。')
        if not isinstance(port,int) or not 1<=port<=65535 or port in self._port_watch.ports():
            raise ValueError('365VPN 独立端口与全局服务冲突，已停止启动。')
        error=self._take_string(self.core.Connect(tag.encode(),b'global',port))
        if error:raise ValueError('365VPN 独立代理连接失败，请确认原客户端账号和所选地区可用。')
        state=json.loads(self._take_string(self.core.GetState()))
        if not state.get('connected') or state.get('selectTag')!=tag or state.get('mode')!='global':
            raise ValueError('365VPN 未能应用所选独立线路，已停止启动。')
        self.port=port

    def check_reserved_port(self):
        if self.port in self._port_watch.ports():raise ValueError('365VPN 全局服务端口已变化，独立代理已停止。')

    def close(self):
        try:
            if self.port is not None:
                self._take_string(self.core.Stop())
                self.port=None
        finally:self._cache.close()
