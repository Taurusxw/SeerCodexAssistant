"""Windows Job membership and suspended launches for the candidate instance."""

import ctypes
from ctypes import wintypes
import subprocess
import uuid

import psutil


kernel = ctypes.WinDLL('kernel32', use_last_error=True)
HANDLE = wintypes.HANDLE
kernel.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
kernel.CreateJobObjectW.restype = HANDLE
kernel.SetInformationJobObject.argtypes = [HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
kernel.SetInformationJobObject.restype = wintypes.BOOL
kernel.AssignProcessToJobObject.argtypes = [HANDLE, HANDLE]
kernel.AssignProcessToJobObject.restype = wintypes.BOOL
kernel.QueryInformationJobObject.argtypes = [HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD, ctypes.c_void_p]
kernel.QueryInformationJobObject.restype = wintypes.BOOL
kernel.IsProcessInJob.argtypes = [HANDLE, HANDLE, ctypes.POINTER(wintypes.BOOL)]
kernel.IsProcessInJob.restype = wintypes.BOOL
kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
kernel.OpenProcess.restype = HANDLE
kernel.OpenThread.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
kernel.OpenThread.restype = HANDLE
kernel.ResumeThread.argtypes = [HANDLE]
kernel.ResumeThread.restype = wintypes.DWORD
kernel.TerminateJobObject.argtypes = [HANDLE, wintypes.UINT]
kernel.TerminateJobObject.restype = wintypes.BOOL
kernel.CloseHandle.argtypes = [HANDLE]
kernel.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
kernel.CreateMutexW.restype = HANDLE
kernel.WaitForSingleObject.argtypes = [HANDLE, wintypes.DWORD]
kernel.WaitForSingleObject.restype = wintypes.DWORD
kernel.ReleaseMutex.argtypes = [HANDLE]


class BasicLimits(ctypes.Structure):
    _fields_ = [
        ('PerProcessUserTimeLimit', ctypes.c_int64), ('PerJobUserTimeLimit', ctypes.c_int64),
        ('LimitFlags', wintypes.DWORD), ('MinimumWorkingSetSize', ctypes.c_size_t),
        ('MaximumWorkingSetSize', ctypes.c_size_t), ('ActiveProcessLimit', wintypes.DWORD),
        ('Affinity', ctypes.c_size_t), ('PriorityClass', wintypes.DWORD),
        ('SchedulingClass', wintypes.DWORD),
    ]


class IoCounters(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint64) for name in (
        'ReadOperationCount', 'WriteOperationCount', 'OtherOperationCount',
        'ReadTransferCount', 'WriteTransferCount', 'OtherTransferCount',
    )]


class ExtendedLimits(ctypes.Structure):
    _fields_ = [('BasicLimitInformation', BasicLimits), ('IoInfo', IoCounters),
                ('ProcessMemoryLimit', ctypes.c_size_t), ('JobMemoryLimit', ctypes.c_size_t),
                ('PeakProcessMemoryUsed', ctypes.c_size_t), ('PeakJobMemoryUsed', ctypes.c_size_t)]


class Accounting(ctypes.Structure):
    _fields_ = [(name, ctypes.c_int64) for name in (
        'TotalUserTime', 'TotalKernelTime', 'ThisPeriodTotalUserTime', 'ThisPeriodTotalKernelTime',
    )] + [(name, wintypes.DWORD) for name in (
        'TotalPageFaultCount', 'TotalProcesses', 'ActiveProcesses', 'TotalTerminatedProcesses',
    )]


def checked(result):
    if not result:
        raise ctypes.WinError(ctypes.get_last_error())
    return result


class Job:
    def __init__(self):
        self.nonce = str(uuid.uuid4())
        self.name = 'Local\\Codex1Strict-' + self.nonce
        self.handle = checked(kernel.CreateJobObjectW(None, self.name))
        limits = ExtendedLimits()
        limits.BasicLimitInformation.LimitFlags = 0x2000  # KILL_ON_JOB_CLOSE, no breakaway.
        try:
            checked(kernel.SetInformationJobObject(self.handle, 9, ctypes.byref(limits), ctypes.sizeof(limits)))
        except BaseException:
            kernel.CloseHandle(self.handle)
            raise

    def assign(self, pid):
        process = checked(kernel.OpenProcess(0x0100 | 0x0001, False, pid))
        try:
            checked(kernel.AssignProcessToJobObject(self.handle, process))
        finally:
            kernel.CloseHandle(process)

    def contains(self, pid):
        if not self.handle:
            return False
        capacity = 1024
        while True:
            entries = (ctypes.c_size_t * capacity)()
            ok = kernel.QueryInformationJobObject(self.handle, 3, entries, ctypes.sizeof(entries), None)
            header = ctypes.cast(entries, ctypes.POINTER(wintypes.DWORD))
            assigned, listed = header[0], header[1]
            if ok:
                offset = 8 // ctypes.sizeof(ctypes.c_size_t)
                return pid in entries[offset:offset + listed]
            error = ctypes.get_last_error()
            if error == 234 and assigned < 65536:
                capacity = assigned + 2
            else:
                raise ctypes.WinError(error)

    @property
    def active(self):
        info = Accounting()
        checked(kernel.QueryInformationJobObject(self.handle, 1, ctypes.byref(info), ctypes.sizeof(info), None))
        return info.ActiveProcesses

    def terminate(self):
        if self.handle:
            checked(kernel.TerminateJobObject(self.handle, 74))

    def close(self):
        if self.handle:
            try:
                self.terminate()
            finally:
                kernel.CloseHandle(self.handle)
                self.handle = None

    def launch_suspended(self, args, **kwargs):
        process = subprocess.Popen(args, creationflags=0x00000004 | subprocess.CREATE_NO_WINDOW, **kwargs)
        try:
            self.assign(process.pid)
            return process
        except BaseException:
            process.kill()
            process.wait(timeout=5)
            raise


def resume(pid):
    threads = psutil.Process(pid).threads()
    if len(threads) != 1:
        raise RuntimeError('Expected one primary thread in the suspended candidate process.')
    thread = checked(kernel.OpenThread(0x0002, False, threads[0].id))
    try:
        result = kernel.ResumeThread(thread)
        if result == 0xFFFFFFFF:
            raise ctypes.WinError(ctypes.get_last_error())
        if result != 1:
            raise RuntimeError('Candidate primary thread was not suspended exactly once.')
    finally:
        kernel.CloseHandle(thread)


class LaunchMutex:
    def __enter__(self):
        self.handle = checked(kernel.CreateMutexW(None, False, 'Local\\Codex1-Timezone-Launch'))
        result = kernel.WaitForSingleObject(self.handle, 30000)
        if result not in (0, 0x80):
            kernel.CloseHandle(self.handle)
            raise RuntimeError('Another Codex1 launch is still in progress.')
        return self

    def __exit__(self, *args):
        kernel.ReleaseMutex(self.handle)
        kernel.CloseHandle(self.handle)
