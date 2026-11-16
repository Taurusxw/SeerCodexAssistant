"""Start an external desktop app with the Windows user environment."""

import ctypes
from ctypes import wintypes
import json
from pathlib import Path
import subprocess
import sys


class StartupInfo(ctypes.Structure):
    _fields_ = [('cb', wintypes.DWORD), ('reserved', wintypes.LPWSTR),
        ('desktop', wintypes.LPWSTR), ('title', wintypes.LPWSTR),
        ('x', wintypes.DWORD), ('y', wintypes.DWORD), ('width', wintypes.DWORD),
        ('height', wintypes.DWORD), ('x_chars', wintypes.DWORD), ('y_chars', wintypes.DWORD),
        ('fill', wintypes.DWORD), ('flags', wintypes.DWORD), ('show', wintypes.WORD),
        ('reserved_size', wintypes.WORD), ('reserved_bytes', ctypes.c_void_p),
        ('stdin', wintypes.HANDLE), ('stdout', wintypes.HANDLE), ('stderr', wintypes.HANDLE)]


class StartupInfoEx(ctypes.Structure):
    _fields_ = [('startup', StartupInfo), ('attributes', ctypes.c_void_p)]


class ProcessInfo(ctypes.Structure):
    _fields_ = [('process', wintypes.HANDLE), ('thread', wintypes.HANDLE),
        ('pid', wintypes.DWORD), ('thread_id', wintypes.DWORD)]


def system_environment():
    """Rebuild from the user token, without inheriting the caller's overrides."""
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    advapi = ctypes.WinDLL('advapi32', use_last_error=True)
    userenv = ctypes.WinDLL('userenv', use_last_error=True)
    kernel.GetCurrentProcess.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    advapi.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    userenv.CreateEnvironmentBlock.argtypes = [ctypes.POINTER(ctypes.c_void_p), wintypes.HANDLE, wintypes.BOOL]
    userenv.DestroyEnvironmentBlock.argtypes = [ctypes.c_void_p]
    token = wintypes.HANDLE()
    if not advapi.OpenProcessToken(kernel.GetCurrentProcess(), 0x0008 | 0x0002, ctypes.byref(token)):
        raise ctypes.WinError(ctypes.get_last_error())
    block = ctypes.c_void_p()
    try:
        if not userenv.CreateEnvironmentBlock(ctypes.byref(block), token, False):
            raise ctypes.WinError(ctypes.get_last_error())
        result = {}
        cursor = block.value
        while True:
            entry = ctypes.wstring_at(cursor)
            if not entry:
                break
            if not entry.startswith('='):
                key, value = entry.split('=', 1)
                result[key] = value
            cursor += len(entry.encode('utf-16-le', 'surrogatepass')) + 2
        return result
    finally:
        if block.value:
            userenv.DestroyEnvironmentBlock(block)
        kernel.CloseHandle(token)


def launch(executable, arguments):
    target = Path(executable).resolve(strict=True)
    if not target.is_file() or target.suffix.lower() != '.exe':
        raise ValueError('请选择有效的应用程序 EXE 文件。')
    api = ctypes.WinDLL('kernel32', use_last_error=True)
    api.InitializeProcThreadAttributeList.argtypes = [ctypes.c_void_p, wintypes.DWORD,
        wintypes.DWORD, ctypes.POINTER(ctypes.c_size_t)]
    api.UpdateProcThreadAttribute.argtypes = [ctypes.c_void_p, wintypes.DWORD,
        ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_void_p]
    api.DeleteProcThreadAttributeList.argtypes = [ctypes.c_void_p]
    api.CreateProcessW.argtypes = [wintypes.LPCWSTR, wintypes.LPWSTR, ctypes.c_void_p,
        ctypes.c_void_p, wintypes.BOOL, wintypes.DWORD, ctypes.c_void_p, wintypes.LPCWSTR,
        ctypes.POINTER(StartupInfoEx), ctypes.POINTER(ProcessInfo)]
    api.GetPackageFullName.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.UINT), wintypes.LPWSTR]
    api.ResumeThread.argtypes = [wintypes.HANDLE]
    api.ResumeThread.restype = wintypes.DWORD
    api.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
    api.CloseHandle.argtypes = [wintypes.HANDLE]
    size = ctypes.c_size_t()
    api.InitializeProcThreadAttributeList(None, 1, 0, ctypes.byref(size))
    attributes = ctypes.create_string_buffer(size.value)
    if not api.InitializeProcThreadAttributeList(attributes, 1, 0, ctypes.byref(size)):
        raise ctypes.WinError(ctypes.get_last_error())
    info = ProcessInfo()
    resumed = False
    try:
        # Override inherited Desktop Bridge policy for this process and its descendants.
        # PROC_THREAD_ATTRIBUTE_DESKTOP_APP_POLICY / BREAKAWAY_ENABLE_PROCESS_TREE.
        policy = wintypes.DWORD(1)
        if not api.UpdateProcThreadAttribute(attributes, 0, 0x00020012, ctypes.byref(policy),
                ctypes.sizeof(policy), None, None):
            raise ctypes.WinError(ctypes.get_last_error())
        environment = system_environment()
        block = ctypes.create_unicode_buffer('\0'.join(f'{key}={value}' for key, value
            in sorted(environment.items(), key=lambda pair: pair[0].upper()))+'\0')
        command = ctypes.create_unicode_buffer(subprocess.list2cmdline([str(target), *arguments]))
        startup = StartupInfoEx()
        startup.startup.cb = ctypes.sizeof(startup)
        startup.attributes = ctypes.cast(attributes, ctypes.c_void_p)
        # Hidden console, Unicode environment, extended startup attributes, initially suspended.
        flags = 0x08000000 | 0x00000400 | 0x00080000 | 0x00000004
        if not api.CreateProcessW(str(target), command, None, None, False, flags, block,
                str(target.parent), ctypes.byref(startup), ctypes.byref(info)):
            raise ctypes.WinError(ctypes.get_last_error())
        length = wintypes.UINT()
        if api.GetPackageFullName(info.process, ctypes.byref(length), None) != 15700:
            raise OSError('应用仍带有调用方的应用包身份，已停止启动。')
        if api.ResumeThread(info.thread) == 0xFFFFFFFF:
            raise ctypes.WinError(ctypes.get_last_error())
        resumed = True
        return {'pid': info.pid, 'executable': str(target),
                'environment': 'Windows user', 'package_identity': 'none'}
    finally:
        if info.process and not resumed:
            api.TerminateProcess(info.process, 1)
        if info.thread:
            api.CloseHandle(info.thread)
        if info.process:
            api.CloseHandle(info.process)
        api.DeleteProcThreadAttributeList(attributes)


if __name__ == '__main__':
    try:
        if len(sys.argv) < 2:
            raise ValueError('请指定要启动的应用程序。')
        receipt = launch(sys.argv[1], sys.argv[2:])
        if sys.stdout is not None:
            print(json.dumps(receipt, ensure_ascii=False))
    except (OSError, ValueError) as error:
        if sys.stderr is not None:
            print(str(error), file=sys.stderr)
        else:
            ctypes.windll.user32.MessageBoxW(None, str(error), '应用启动未完成', 0x10)
        sys.exit(1)
