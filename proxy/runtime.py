"""Own one provider process through launch preparation and the instance lifetime."""

from __future__ import annotations

import _winapi
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import threading
import time
import uuid

import psutil

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from clash.catalog import InvalidAssociationTimeZone, atomic_json, clash_root, save_association, state_root
from proxy import providers
from proxy.sessions import prune_sessions, remove_session, session_path
from proxy.transport import model_transport

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "strict-network"))
from winjob import Job  # Existing kernel-owned, kill-on-close process boundary.


NO_WINDOW = subprocess.CREATE_NO_WINDOW


class ProxyStopTimeout(ValueError):
    pass


def alive(process: psutil.Process) -> bool:
    try:
        # psutil retains creation time, so a recycled PID cannot take over ownership.
        # Windows has no POSIX zombies; status() scans system thread state.
        return process.is_running()
    except psutil.Error:
        return False


def watch_owner(pid: int) -> tuple[int, float]:
    owner = psutil.Process(pid)
    created = owner.create_time()
    handle = _winapi.OpenProcess(_winapi.SYNCHRONIZE, False, pid)
    if not alive(owner):
        _winapi.CloseHandle(handle)
        raise ValueError("代理绑定的实例进程已退出。")
    return handle, created


def reserve_port(excluded: set[int]) -> int:
    for _ in range(128):
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        if port not in excluded:
            return port
    raise ValueError("无法分配独立代理端口。")


def daemon(args) -> None:
    path = session_path(args.state_root, args.session)
    identity = {
        "EnvironmentId": args.environment, "SessionId": args.session,
        "ProfileDir": str(args.state_root.resolve().parent),
        "Source": providers.source(args.environment),
        "SupervisorPid": os.getpid(), "LauncherPid": args.owner_pid,
    }
    engine_pids = []
    failed = {
        **identity, "Status": "failed", "EnginePids": engine_pids,
        "Message": "独立代理启动失败，请检查所选线路的配置和代理组件。",
    }
    job = None
    owner_handle = None
    published = False
    engines = []
    try:
        job = Job()
        owner_handle, _ = watch_owner(args.owner_pid)
        read_reserved = providers.watch_reserved_ports(args.environment)
        reserved = read_reserved()
        port = reserve_port(reserved)
        upstream = (reserve_port(reserved | {port})
                    if providers.source(args.environment) == "365vpn" else None)
        steps, public = providers.prepare(args.environment, args.clash_root, path, port,
                                         upstream_port=upstream)
        environment = {
            k: v for k, v in os.environ.items()
            if not k.startswith("CLASH_")
            and k.upper() not in {"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"}
        }
        # Bootstrap travels over stdin; the SDK keeps its encrypted account cache
        # only in this private session directory until the job is closed.
        deadline = time.monotonic() + 12
        for step in steps:
            engine = subprocess.Popen(
                step.command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, env=environment, creationflags=NO_WINDOW,
            )
            engines.append(engine)
            engine_pids.append(engine.pid)
            job.assign(engine.pid)
            engine.stdin.write(json.dumps(step.bootstrap, ensure_ascii=False).encode("utf-8"))
            engine.stdin.close()
            ready = False
            while time.monotonic() < deadline and _winapi.WaitForSingleObject(owner_handle, 0) == _winapi.WAIT_TIMEOUT:
                if (path / "stop.request").exists():
                    raise ValueError("独立代理启动已取消。")
                if any(process.poll() is not None for process in engines):
                    raise ValueError("独立代理内核启动失败，请检查节点配置。")
                sockets = psutil.Process(engine.pid).net_connections(kind="tcp")
                if any(s.status == psutil.CONN_LISTEN and s.laddr.ip == "127.0.0.1"
                       and s.laddr.port == step.port for s in sockets):
                    ready = True
                    break
                if _winapi.WaitForSingleObject(owner_handle, 50) == _winapi.WAIT_OBJECT_0:
                    break
            if not ready:
                raise ValueError("独立代理未能在本机端口就绪。")
        reserved = read_reserved()
        if port in reserved or upstream in reserved:
            raise ValueError("独立代理端口与全局服务冲突。")
        atomic_json(path / "ready.json", {
            **identity, "Status": "ready",
            **public,
            "Port": port, "EnginePid": engines[-1].pid,
            "EnginePids": engine_pids, "UpstreamPort": upstream,
        })
        published = True
        attached = False
        while all(process.poll() is None for process in engines):
            if (path / "stop.request").exists():
                break
            reserved = read_reserved()
            if port in reserved or (upstream is not None and upstream in reserved):
                break
            handover = path / "owner.json"
            if not attached and handover.exists():
                value = json.loads(handover.read_text(encoding="utf-8"))
                owner_pid = int(value["pid"])
                new_handle, created = watch_owner(owner_pid)
                if value.get("created", created) != created:
                    _winapi.CloseHandle(new_handle)
                    raise ValueError("代理绑定的实例进程已变化。")
                _winapi.CloseHandle(owner_handle)
                owner_handle = new_handle
                attached = True
                atomic_json(path / "owner-ack.json", {"pid": owner_pid, "created": created})
            if _winapi.WaitForSingleObject(owner_handle, 100) == _winapi.WAIT_OBJECT_0:
                break
    except Exception:
        # Startup failures expose no node credentials or source configuration.
        if not published:
            atomic_json(path / "failed.json", failed)
            time.sleep(0.5)
    finally:
        if owner_handle is not None:
            _winapi.CloseHandle(owner_handle)
        try:
            if job is not None:
                job.close()
            for engine in reversed(engines):
                if engine.poll() is None:
                    engine.kill()
                engine.wait(timeout=5)
            remove_session(args.state_root, path)
        except (OSError, subprocess.SubprocessError):
            if not published and session_path(args.state_root, args.session).is_dir() and not (path / "failed.json").exists():
                atomic_json(path / "failed.json", failed)
            raise


def start(args) -> dict:
    identifier = str(uuid.uuid4())
    path = session_path(args.state_root, identifier)
    path.mkdir(parents=True)
    command = [
        sys.executable, "-X", "utf8", "-B", str(Path(__file__).resolve()), "daemon",
        "--environment", args.environment, "--session", identifier,
        "--owner-pid", str(args.owner_pid),
        "--clash-root", str(args.clash_root), "--state-root", str(args.state_root),
    ]
    try:
        supervisor = subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, creationflags=NO_WINDOW,
        )
    except OSError:
        remove_session(args.state_root, path)
        raise
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        ready = path / "ready.json"
        if ready.exists():
            result = json.loads(ready.read_text(encoding="utf-8"))
            if result["SessionId"] != identifier or result["SupervisorPid"] != supervisor.pid:
                raise ValueError("独立代理返回了不匹配的就绪记录。")
            threading.Thread(target=supervisor.wait, daemon=True).start()
            return result
        failed = path / "failed.json"
        if failed.exists():
            message = json.loads(failed.read_text(encoding="utf-8"))["Message"]
            supervisor.wait(timeout=5)
            raise ValueError(message)
        if supervisor.poll() is not None:
            raise ValueError("独立代理准备进程已退出。")
        time.sleep(0.05)
    (path / "stop.request").write_text("stop", encoding="ascii")
    raise ValueError("独立代理准备超时。")


def stop(args) -> dict:
    path = session_path(args.state_root, args.session)
    if path.exists():
        (path / "stop.request").write_text("stop", encoding="ascii")
        deadline = time.monotonic() + 6
        while path.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        if path.exists():
            raise ProxyStopTimeout("独立代理尚未退出，请稍后重试。")
    return {"Status": "stopped"}


def get_check_session(args) -> dict:
    if not args.session or not args.environment:
        raise ValueError("缺少线路检测记录。")
    return providers.require_ready_association(args.state_root, args.environment, args.session, args.owner_pid)


def finish_check(args) -> dict:
    get_check_session(args)
    stop(args)
    save_association(args.state_root, args.environment, args.timezone, args.ip, args.location, select=False)
    return {"Status": "saved"}


def attach(args) -> dict:
    path = session_path(args.state_root, args.session)
    owner = psutil.Process(args.owner_pid)
    if not alive(owner):
        raise ValueError("当前实例已退出，无法绑定独立代理。")
    if not (path / "ready.json").exists():
        raise ValueError("独立代理会话已退出。")
    created = owner.create_time()
    atomic_json(path / "owner.json", {"pid": owner.pid, "created": created})
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        ack = path / "owner-ack.json"
        if ack.exists():
            value = json.loads(ack.read_text(encoding="utf-8"))
            if value.get("pid") == owner.pid and value.get("created", created) == created and alive(owner):
                return {"Status": "attached"}
        if not path.exists() or not alive(owner):
            break
        time.sleep(0.05)
    raise ValueError("独立代理未能绑定到当前实例。")


def main(*, legacy_clash: bool = False) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["list", "start", "daemon", "stop", "attach", "remember", "probe-model", "finish-check", "prune"])
    parser.add_argument("--environment")
    parser.add_argument("--session")
    parser.add_argument("--owner-pid", type=int)
    parser.add_argument("--clash-root", type=Path, default=clash_root())
    parser.add_argument("--state-root", type=Path, default=state_root())
    parser.add_argument("--timezone")
    parser.add_argument("--ip", default="")
    parser.add_argument("--location", default="")
    parser.add_argument("--refresh", action="store_true")
    args = parser.parse_args()
    try:
        if args.action == "daemon":
            daemon(args)
            return 0
        if args.action == "list":
            result = {"Status": "ok", "Candidates": providers.candidates(args.clash_root, args.state_root, clash_only=legacy_clash, refresh=args.refresh)}
        elif args.action == "start":
            result = start(args)
        elif args.action == "stop":
            result = stop(args)
        elif args.action == "finish-check":
            result = finish_check(args)
        elif args.action == "probe-model":
            ready = get_check_session(args)
            result = {"Status": "probed", "TransportChecks": model_transport(args.state_root.resolve().parent, ready.get("Port"))}
        elif args.action == "attach":
            result = attach(args)
        elif args.action == "prune":
            result = prune_sessions(args.state_root)
        else:
            providers.remember(args.state_root, args.environment, args.timezone, args.ip, args.location,
                               session=args.session, owner_pid=args.owner_pid)
            result = {"Status": "saved"}
        print(json.dumps(result, ensure_ascii=True))
        return 0
    except (InvalidAssociationTimeZone, ProxyStopTimeout) as error:
        print(json.dumps({"Status": "failed", "Message": str(error)}, ensure_ascii=True))
        return 1
    except (OSError, ValueError, psutil.Error):
        print(json.dumps({"Status": "failed", "Message": "套装准备失败，请确认所选线路配置及代理组件仍然有效。"}, ensure_ascii=True))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
