"""Proxy session paths and cleanup for finished instance-owned sessions."""

from __future__ import annotations

import json
from pathlib import Path
import shutil
import stat
import time
import uuid

import psutil


SESSION_FILES = {
    "ready.json", "failed.json", "owner.json", "owner-ack.json", "stop.request",
    "config.json", ".config.dat", "Country.mmdb",
}
SDK_DIRECTORIES = {"app", "appdata", "localappdata", "programdata"}
RETIRE_AFTER_SECONDS = 3600


def session_parent(root: Path) -> Path:
    if root.is_symlink() or root.is_junction():
        raise ValueError("独立代理资料目录指向链接。")
    parent = root.resolve() / "sessions"
    if parent.resolve() != parent:
        raise ValueError("独立代理会话目录指向链接。")
    return parent


def session_path(root: Path, identifier: str) -> Path:
    if str(uuid.UUID(identifier)) != identifier:
        raise ValueError("独立代理会话编号不正确。")
    path = session_parent(root) / identifier
    if path.resolve() != path:
        raise ValueError("独立代理会话位置不正确。")
    return path


def remove_session(root: Path, path: Path) -> None:
    if session_path(root, path.name) != path:
        raise ValueError("独立代理清理位置不正确。")

    def onexc(function, filename, error):
        # Windows may finish deleting the worker's cache after enumeration.
        if not isinstance(error, FileNotFoundError):
            raise error

    if path.exists():
        shutil.rmtree(path, onexc=onexc)


def _checked_stat(path: Path):
    info = path.lstat()
    if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
        raise ValueError("会话目录内存在链接。")
    return info


def _tree_state(path: Path, source: str) -> dict[Path, tuple]:
    """Fingerprint owned files without following links or reading account data."""
    state = {}
    pending = [path]
    while pending:
        item = pending.pop()
        info = _checked_stat(item)
        directory = stat.S_ISDIR(info.st_mode)
        if item.parent == path:
            allowed = SDK_DIRECTORIES if directory else SESSION_FILES
            if item.name not in allowed or (directory and source != "365vpn"):
                raise ValueError("会话目录含无法识别的文件。")
        if not directory and not stat.S_ISREG(info.st_mode):
            raise ValueError("会话目录含无法识别的文件类型。")
        state[item] = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
        if directory:
            pending.extend(item.iterdir())
    return state


def _receipt(path: Path) -> dict:
    info = _checked_stat(path)
    if not stat.S_ISREG(info.st_mode) or info.st_size > 65536:
        raise ValueError("会话记录格式无效。")
    value = json.loads(path.read_text(encoding="utf-8-sig"))
    if not isinstance(value, dict):
        raise ValueError("会话记录格式无效。")
    return value


def read_owned_ready(root: Path, session: str, owner_pid: int | None) -> dict:
    ready = _receipt(session_path(root, session) / "ready.json")
    profile = ready.get("ProfileDir")
    engines = ready.get("EnginePids")
    if (ready.get("Status") != "ready" or ready.get("SessionId") != session
            or ready.get("LauncherPid") != owner_pid or not isinstance(profile, str)
            or not Path(profile).is_absolute() or Path(profile).resolve() != root.resolve().parent
            or not isinstance(engines, list) or not engines):
        raise ValueError("无法核对本次线路的就绪记录。")
    pids = [owner_pid, ready.get("SupervisorPid"), *engines]
    if any(type(pid) is not int or pid < 1 or not psutil.pid_exists(pid) for pid in pids):
        raise ValueError("本次线路的关联进程已退出或无法核对。")
    return ready


def _retired_session(root: Path, path: Path, cutoff: float) -> bool:
    status = "ready"
    receipt = path / "ready.json"
    try:
        source = _receipt(receipt).get("Source")
    except FileNotFoundError:
        status = "failed"
        receipt = path / "failed.json"
        source = _receipt(receipt).get("Source")
    if source not in ("clash", "365vpn"):
        raise ValueError("无法核对会话的线路来源。")
    state = _tree_state(path, source)
    if any(stamp[3] / 1e9 > cutoff for stamp in state.values()):
        return False
    recorded = _receipt(receipt)
    profile = Path(recorded.get("ProfileDir", ""))
    if (recorded.get("Status") != status or recorded.get("SessionId") != path.name
            or recorded.get("Source") != source or not profile.is_absolute()
            or profile.resolve() != root.resolve().parent):
        raise ValueError("无法核对会话所属实例。")
    engines = recorded.get("EnginePids")
    if not isinstance(engines, list) or (status == "ready" and recorded.get("EnginePid") not in engines):
        raise ValueError("无法核对会话的代理进程。")
    owners = []
    for name in ("owner.json", "owner-ack.json"):
        try:
            owners.append(_receipt(path / name).get("pid"))
        except FileNotFoundError:
            continue
    if len(owners) == 2 and owners[0] != owners[1]:
        raise ValueError("会话绑定记录不一致。")
    if status == "failed" and (owners or "LauncherPid" not in recorded):
        raise ValueError("失败会话缺少可核对的启动记录。")
    if "LauncherPid" in recorded:
        owners.append(recorded["LauncherPid"])
    elif len(owners) != 2 or owners[0] != owners[1]:
        raise ValueError("旧会话缺少可核对的实例绑定记录。")
    pids = [recorded.get("SupervisorPid"), *engines, *owners]
    if any(type(pid) is not int or pid < 1 for pid in pids):
        raise ValueError("会话进程记录无效。")
    if any(psutil.pid_exists(pid) for pid in pids):
        return False
    if state != _tree_state(path, source) or any(psutil.pid_exists(pid) for pid in pids):
        return False
    return True


def prune_sessions(root: Path, now: float | None = None) -> dict:
    parent = session_parent(root)
    cutoff = (time.time() if now is None else now) - RETIRE_AFTER_SECONDS
    removed, deferred = [], []
    if not parent.is_dir():
        return {"Status": "ok", "Removed": removed, "Deferred": deferred}
    for entry in parent.iterdir():
        try:
            if str(uuid.UUID(entry.name)) != entry.name:
                continue
        except ValueError:
            continue
        try:
            path = session_path(root, entry.name)
            info = _checked_stat(path)
            if not stat.S_ISDIR(info.st_mode) or info.st_mtime > cutoff:
                continue
            if _retired_session(root, path, cutoff):
                remove_session(root, path)
                removed.append(path.name)
        except (OSError, ValueError, TypeError, psutil.Error) as error:
            deferred.append({"SessionId": entry.name, "Reason": str(error)})
    return {"Status": "ok", "Removed": removed, "Deferred": deferred}
