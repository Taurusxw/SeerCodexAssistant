"""Provider selection; process ownership stays in runtime.py."""

import json
import os
from dataclasses import dataclass
from pathlib import Path
import time

from clash import catalog as clash
from vpn365 import catalog as vpn365
from proxy import routing
from proxy.sessions import read_owned_ready


@dataclass(frozen=True)
class ProcessSpec:
    command: list[str]
    bootstrap: dict
    port: int


def source(identifier: str) -> str:
    return "365vpn" if identifier.startswith("365vpn-") else "clash"


def _catalog_signature(root: Path) -> list:
    files = [
        Path(__file__), Path(clash.__file__), Path(vpn365.__file__), clash.PRESETS,
        Path(routing.__file__), routing.POLICY_PATH,
        Path(vpn365.__file__).with_name("sdk.py"), Path(vpn365.__file__).with_name("worker.py"),
        Path(vpn365.__file__).with_name("compatibility.json"),
        root / "profiles.yaml", root / "clash-verge.yaml",
        Path(os.environ["APPDATA"]) / "365VPN/.config.dat",
        Path(os.environ.get("ProgramW6432", r"C:\Program Files")) / "365VPN/core.dll",
    ]
    files.extend(sorted((root / "profiles").glob("*")))
    try:
        files.append(clash.engine_path())
    except ValueError:
        pass
    result = []
    for path in files:
        try:
            value = path.stat()
            result.append([str(path), value.st_dev, value.st_ino, value.st_size, value.st_mtime_ns, value.st_ctime_ns])
        except OSError:
            result.append([str(path), None])
    return result


def _associate(rows: list[dict], state: dict) -> list[dict]:
    defaults = {preset["id"]: preset["initial_timezone"] for preset in clash.presets()}
    for row in rows:
        identifier = row["EnvironmentId"]
        saved = state["environments"].get(identifier, {})
        row["TimeZone"] = saved.get("timezone") or defaults.get(identifier, "")
        row["GeoIpText"] = saved.get("ip") or "待检测"
        row["GeoLocation"] = saved.get("location") or (row.get("Region") or "美国") + " · 待检测"
        if row.get("IsSelectable"):
            row["StatusText"] = "已关联时区" if saved else "待检测出口"
            row["StatusBrush"] = "#53657A"
        row["IsPreferred"] = state.get("selected_id", "ea-us") == identifier
    return rows


def candidates(clash_root: Path, state_root: Path, *, clash_only: bool = False, refresh: bool = False) -> list[dict]:
    if clash_only:
        return clash.candidates(clash_root, state_root)
    signature = _catalog_signature(clash_root)
    cache = state_root / "catalog-cache.json"
    if not refresh:
        try:
            saved = json.loads(cache.read_text(encoding="utf-8"))
            age = time.time() - saved["saved_at"]
            rows = saved["candidates"]
            if (saved["schema"] == 1 and saved["signature"] == signature and 0 <= age < 60
                    and isinstance(rows, list) and all(isinstance(row, dict) and "EnvironmentId" in row for row in rows)):
                return _associate(rows, clash.read_state(state_root))
        except (OSError, ValueError, KeyError, TypeError):
            pass
    rows = list(clash.candidates(clash_root, state_root))
    rows.extend(vpn365.candidates(state_root))
    _associate(rows, {"environments": {}})
    if _catalog_signature(clash_root) == signature:
        # This file contains the same public fields shown by the launcher, never node bootstrap.
        try:
            clash.atomic_json(cache, {"schema": 1, "saved_at": time.time(), "signature": signature, "candidates": rows})
        except OSError:
            pass  # A display cache must not prevent reading an otherwise valid source.
    return _associate(rows, clash.read_state(state_root))


def remember(root: Path, identifier: str, zone: str, ip: str, location: str,
             *, session: str | None = None, owner_pid: int | None = None) -> None:
    if not isinstance(identifier, str) or not identifier:
        raise ValueError("缺少待保存的线路编号。")
    if session is not None:
        ready = read_owned_ready(root, session, owner_pid)
        if ready.get("EnvironmentId") != identifier or ready.get("Source") != source(identifier):
            raise ValueError("本次线路与待保存的记录不一致。")
    elif source(identifier) == "365vpn":
        vpn365.get_region(identifier)
    else:
        clash.get_preset(identifier)
    clash.save_association(root, identifier, zone, ip, location)


def watch_reserved_ports(identifier: str):
    if source(identifier) == "365vpn":
        from vpn365 import sdk
        watch = sdk.ReservedPortWatch()
        return lambda: watch.ports() | {57777}
    return lambda: {57777}


def reserved_ports(identifier: str) -> set[int]:
    return watch_reserved_ports(identifier)()


def prepare(identifier: str, clash_root: Path, path: Path, port: int,
            *, upstream_port: int | None = None) -> tuple[list[ProcessSpec], dict]:
    policy = routing.load_policy()
    engine = clash.engine_path()
    routing.stage_geoip(clash_root, path)
    steps = []
    if source(identifier) == "365vpn":
        from vpn365 import sdk
        if upstream_port is None or upstream_port == port:
            raise ValueError("365VPN 分流入口需要独立的上游端口。")
        region = vpn365.get_region(identifier)
        bootstrap = sdk.prepare_worker(region["Tag"], upstream_port)
        public = {"Label": "365VPN · " + region["Label"], "Region": region["Label"], "ExpectedCountry": region["Country"]}
        steps.append(ProcessSpec(sdk.worker_command(path) + ["--job-supervised"], bootstrap, upstream_port))
        node = {"type": "socks5", "server": "127.0.0.1", "port": upstream_port, "udp": False}
    else:
        preset = clash.get_preset(identifier)
        node = clash.find_node(preset, clash_root)
        public = {"Label": preset["label"], "Region": "美国", "ExpectedCountry": preset["country"]}
    steps.append(ProcessSpec([str(engine), "-d", str(path), "-f", "-"],
                             routing.engine_config(node, port, policy), port))
    return steps, {**public, **policy.public()}
