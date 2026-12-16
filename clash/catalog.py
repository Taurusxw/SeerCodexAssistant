"""Read Clash nodes and persist public node/timezone associations."""

from __future__ import annotations

import copy
from datetime import datetime, timezone
import json
import msvcrt
import os
from pathlib import Path
import re
import winreg
from uuid import uuid4
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import yaml


PRESETS = Path(__file__).with_name("presets.json")
STABLE_CORE = "verge-mihomo"
ALPHA_CORE = "verge-mihomo-alpha"


def clash_root() -> Path:
    return Path(os.environ["APPDATA"]) / "io.github.clash-verge-rev.clash-verge-rev"


def state_root() -> Path:
    return Path(os.environ["USERPROFILE"]) / ".codex1" / "clash-runtime"


def read_yaml(path: Path) -> dict:
    value = yaml.safe_load(path.read_text(encoding="utf-8-sig"))
    if not isinstance(value, dict):
        raise ValueError("Clash 配置格式不正确。")
    return value


def presets() -> list[dict]:
    return json.loads(PRESETS.read_text(encoding="utf-8"))["environments"]


def read_state(root: Path) -> dict:
    path = root / "environments.json"
    if not path.exists():
        return {"environments": {}}
    value = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(value, dict) or not isinstance(value.get("environments"), dict):
        raise ValueError("套装记录格式不正确。")
    return value


def atomic_json(path: Path, value: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    pending = path.with_name(path.name + "." + uuid4().hex + ".pending")
    try:
        pending.write_text(json.dumps(value, ensure_ascii=False, indent=2), encoding="utf-8")
        pending.replace(path)
    finally:
        pending.unlink(missing_ok=True)


def engine_path() -> Path:
    try:
        selected = read_yaml(clash_root() / "verge.yaml").get("clash_core")
    except (OSError, ValueError, yaml.YAMLError):
        selected = None
    core = ALPHA_CORE if selected == ALPHA_CORE else STABLE_CORE
    local_app_data = os.environ.get("LOCALAPPDATA")
    if core == STABLE_CORE and local_app_data:
        local_engine = Path(local_app_data) / "SeerCodexAssistant" / "mihomo" / "mihomo.exe"
        if local_engine.is_file():
            return local_engine
    return installed_engine_path(core)


def installed_engine_path(core: str) -> Path:
    for hive in (winreg.HKEY_LOCAL_MACHINE, winreg.HKEY_CURRENT_USER):
        try:
            with winreg.OpenKey(hive, r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall") as root:
                for index in range(winreg.QueryInfoKey(root)[0]):
                    with winreg.OpenKey(root, winreg.EnumKey(root, index)) as key:
                        try:
                            name = winreg.QueryValueEx(key, "DisplayName")[0]
                            if "Clash Verge" not in name:
                                continue
                            directory = Path(winreg.QueryValueEx(key, "InstallLocation")[0].strip('"'))
                            engine = directory / f"{core}.exe"
                            if engine.is_file():
                                return engine
                        except OSError:
                            continue
        except OSError:
            continue
    raise ValueError(f"未找到 Clash Verge 所选的代理内核 {core}.exe，请检查 Clash Verge 安装。")


def normalize_name(value: str) -> str:
    # Country flag emoji are display decoration, not part of a preset's identity.
    return re.sub(r"\s+", " ", re.sub(r"^[^\w\u3400-\u9fff]+", "", value)).strip()


def find_node(preset: dict, root: Path) -> dict:
    document = read_yaml(root / "profiles.yaml")
    matching = [p for p in document.get("items", []) if p.get("name") == preset["profile"]]
    if len(matching) != 1:
        raise ValueError(f"Clash 中未找到唯一的 {preset['profile']} 配置。")
    profile = matching[0]
    if profile["uid"] == document.get("current"):
        source = root / "clash-verge.yaml"
    else:
        filename = profile.get("file", "")
        source = (root / "profiles" / filename).resolve()
        if source.parent != (root / "profiles").resolve():
            raise ValueError("Clash 配置文件位置不正确。")
    config = read_yaml(source)
    nodes = [p for p in config.get("proxies", [])
             if normalize_name(p.get("name", "")) == preset["node"]]
    if len(nodes) != 1:
        raise ValueError(f"Clash 配置中未找到唯一的 {preset['node']} 节点。")
    node = copy.deepcopy(nodes[0])
    if node.get("type", "").lower() != preset["protocol"].lower():
        raise ValueError("节点协议已变化，请重新核对套装配置。")
    if node.get("dialer-proxy"):
        raise ValueError("此节点依赖链式代理，当前套装只接入独立节点。")
    return node


def get_preset(identifier: str) -> dict:
    for preset in presets():
        if preset["id"] == identifier:
            return preset
    raise ValueError("未找到所选的启动套装。")


def candidates(root: Path, cache_root: Path) -> list[dict]:
    cache = read_state(cache_root)
    try:
        engine_path()
        engine_error = ""
    except ValueError as error:
        engine_error = str(error)
    rows = []
    for preset in presets():
        saved = cache["environments"].get(preset["id"], {})
        error = engine_error
        try:
            find_node(preset, root)
        except (OSError, ValueError, yaml.YAMLError) as failure:
            error = str(failure) if isinstance(failure, ValueError) else "Clash 节点配置读取失败。"
        zone = saved.get("timezone") or preset["initial_timezone"]
        rows.append({
            "Id": preset["id"], "EnvironmentId": preset["id"],
            "Label": preset["label"], "Source": "clash",
            "Description": error or f"{preset['node']} · {preset['protocol']} · 美国线路",
            "Summary": error or preset["summary"],
            "TimeZone": zone, "ExpectedCountry": preset["country"],
            "GeoIpText": saved.get("ip") or "待检测",
            "GeoLocation": saved.get("location") or "美国 · 待检测",
            "PortText": "启动时自动分配",
            "IsSelectable": not error,
            "StatusText": "配置不可用" if error else ("已关联时区" if saved else "待检测出口"),
            "StatusBrush": "#9A5700" if error else "#53657A",
            "IsPreferred": cache.get("selected_id", "ea-us") == preset["id"],
        })
    return rows


def remember(cache_root: Path, identifier: str, zone: str, ip: str, location: str) -> None:
    get_preset(identifier)
    save_association(cache_root, identifier, zone, ip, location)


class InvalidAssociationTimeZone(ValueError):
    pass


def save_association(cache_root: Path, identifier: str, zone: str, ip: str, location: str,
                     *, select: bool = True) -> None:
    """Store public geography under the existing per-profile state lock."""
    try:
        if not isinstance(zone, str) or not re.fullmatch(r"[A-Za-z0-9._+-]+(?:/[A-Za-z0-9._+-]+)*", zone):
            raise ValueError
        ZoneInfo(zone)
    except (ValueError, ZoneInfoNotFoundError):
        raise InvalidAssociationTimeZone("线路时区无效，请核对时区名称和 Python 的 tzdata。") from None
    cache_root.mkdir(parents=True, exist_ok=True)
    with (cache_root / "environments.lock").open("a+b") as lock:
        if not lock.tell():
            lock.write(b"\0")
            lock.flush()
        lock.seek(0)
        msvcrt.locking(lock.fileno(), msvcrt.LK_LOCK, 1)
        try:
            state = read_state(cache_root)
            if select:
                state["selected_id"] = identifier
            state["environments"][identifier] = {
                "timezone": zone, "ip": ip, "location": location,
                "verified_at": datetime.now(timezone.utc).isoformat(),
            }
            atomic_json(cache_root / "environments.json", state)
        finally:
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)


def engine_config(node: dict, port: int) -> dict:
    from proxy.routing import engine_config as routed_config
    return routed_config(node, port)
