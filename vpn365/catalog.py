"""Public 365VPN regions; bootstrap credentials remain inside the SDK boundary."""

from pathlib import Path
import re

from clash.catalog import read_state


def _regions() -> list[dict]:
    from vpn365 import sdk
    result = []
    seen = set()
    for region in sdk.read_regions():
        country = str(region["Country"]).upper()
        if not re.fullmatch(r"[A-Z]{2}", country) or country in seen:
            continue
        result.append({"Tag": region["Tag"], "Label": str(region["Label"]), "Country": country})
        seen.add(country)
    if not result:
        raise ValueError("365VPN 未提供可用地区，请先登录并刷新线路。")
    return result


def get_region(identifier: str) -> dict:
    if not re.fullmatch(r"365vpn-[a-z]{2}", identifier):
        raise ValueError("365VPN 地区编号不正确。")
    for region in _regions():
        if identifier == "365vpn-" + region["Country"].lower():
            return region
    raise ValueError("365VPN 中未找到所选地区，请刷新线路后重试。")


def candidates(state_root: Path) -> list[dict]:
    error = ""
    try:
        regions = _regions()
    except ValueError as failure:
        regions = []
        error = str(failure)
    except ImportError:
        regions = []
        error = "365VPN 代理组件尚未安装。"
    except Exception:
        regions = []
        error = "365VPN 地区目录读取失败，请检查安装、登录状态和线路缓存。"
    if not regions:
        regions = [{"Label": "美国", "Country": "US"}, {"Label": "新加坡", "Country": "SG"}, {"Label": "日本", "Country": "JP"}]
    state = read_state(state_root)
    rows = []
    for region in regions:
        identifier = "365vpn-" + region["Country"].lower()
        saved = state["environments"].get(identifier, {})
        label = region["Label"]
        rows.append({
            "Id": identifier, "EnvironmentId": identifier, "Source": "365vpn",
            "Label": "365VPN · " + label, "Region": label,
            "ExpectedCountry": region["Country"], "TimeZone": saved.get("timezone", ""),
            "Description": error or (label + " · 独立代理"),
            "Summary": error or "独立端口与进程，随当前实例退出",
            "GeoIpText": saved.get("ip") or "待检测",
            "GeoLocation": saved.get("location") or (label + " · 待检测"),
            "PortText": "启动时自动分配", "IsSelectable": not error,
            "StatusText": "配置不可用" if error else ("已关联时区" if saved else "待检测出口"),
            "StatusBrush": "#9A5700" if error else "#53657A",
            "IsPreferred": state.get("selected_id") == identifier,
        })
    return rows
