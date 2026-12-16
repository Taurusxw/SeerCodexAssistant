"""One destination policy and Mihomo configuration for every assistant source."""
from __future__ import annotations

import copy
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import shutil

from clash import catalog


POLICY_PATH = Path(__file__).with_name("routing-rules.json")
OUTBOUND = "assistant-selected"


@dataclass(frozen=True)
class Policy:
    version: str
    rules: tuple[str, ...]
    digest: str

    def public(self) -> dict:
        return {"RoutingVersion": self.version, "RoutingSha256": self.digest,
                "RoutingRuleCount": len(self.rules)}


def load_policy(path: Path = POLICY_PATH) -> Policy:
    raw = path.read_bytes()
    value = json.loads(raw)
    rules = value.get("rules")
    if (value.get("schema_version") != 1 or not isinstance(value.get("version"), str)
            or not value["version"] or not isinstance(rules, list) or not rules):
        raise ValueError("助手统一分流规则格式不正确。")
    for rule in rules:
        if not isinstance(rule, str):
            raise ValueError("助手分流规则需要使用字符串。")
        fields = rule.split(",")
        target = 1 if fields[0] == "MATCH" else 2
        if len(fields) <= target or fields[target] not in {"DIRECT", "PROXY", "REJECT"}:
            raise ValueError("助手分流规则包含未定义的出口。")
    if sum(rule.startswith("MATCH,") for rule in rules) != 1 or not rules[-1].startswith("MATCH,"):
        raise ValueError("助手分流规则需要在最后保留一个兜底出口。")
    return Policy(value["version"], tuple(rules), hashlib.sha256(raw).hexdigest())


def geoip_source(source_root: Path) -> Path:
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        local_source = Path(local_app_data) / "SeerCodexAssistant" / "mihomo" / "Country.mmdb"
        if local_source.is_file() and source_root.resolve() == catalog.clash_root().resolve():
            return local_source
    source = source_root / "Country.mmdb"
    if not source.is_file():
        raise ValueError("未找到 Clash 的 Country.mmdb，无法核对国内 IP 分流。请在 Clash Verge 更新地理数据库。")
    return source


def stage_geoip(source_root: Path, session: Path) -> None:
    """Reuse the installed public country database; never download it per session."""
    source = geoip_source(source_root)
    shutil.copyfile(source, session / source.name)


def engine_config(node: dict, port: int, policy: Policy | None = None) -> dict:
    policy = policy or load_policy()
    selected = copy.deepcopy(node)
    selected["name"] = OUTBOUND
    rules = []
    dns_policy = {}
    direct_dns = ["https://dns.alidns.com/dns-query#DIRECT",
                  "https://doh.pub/dns-query#DIRECT"]
    local_dns = {name: ["system"] for name in
                 ["localhost", "+.localhost", "+.local", "+.lan", "+.home.arpa",
                  "host.docker.internal", "gateway.docker.internal"]}
    remote_dns = ["https://1.1.1.1/dns-query#" + OUTBOUND]
    for rule in policy.rules:
        fields = rule.split(",")
        target = 1 if fields[0] == "MATCH" else 2
        route = fields[target]
        if route == "PROXY":
            fields[target] = OUTBOUND
        rules.append(",".join(fields))
        if fields[0] in {"DOMAIN", "DOMAIN-SUFFIX"} and route != "REJECT":
            key = ("+." if fields[0] == "DOMAIN-SUFFIX" else "") + fields[1]
            dns_policy.setdefault(key, remote_dns if route == "PROXY" else direct_dns)
    dns_policy.update(local_dns)
    return {
        "mode": "rule", "log-level": "silent", "allow-lan": False,
        "mixed-port": 0, "port": 0, "socks-port": 0,
        "external-controller": "", "external-controller-pipe": "",
        "ipv6": True, "tun": {"enable": False},
        "geodata-mode": False, "geo-auto-update": False,
        "find-process-mode": "strict",
        "profile": {"store-selected": False, "store-fake-ip": False},
        "listeners": [{"name": "assistant-routing", "type": "mixed",
                       "listen": "127.0.0.1", "port": port, "udp": False}],
        "proxies": [selected], "proxy-groups": [], "rules": rules,
        "dns": {
            "enable": True, "listen": "", "ipv6": False, "enhanced-mode": "redir-host",
            "use-hosts": True, "use-system-hosts": True,
            "default-nameserver": ["223.5.5.5", "119.29.29.29"],
            "nameserver": direct_dns,
            "proxy-server-nameserver": direct_dns,
            "proxy-server-nameserver-policy": local_dns,
            "direct-nameserver": direct_dns, "direct-nameserver-follow-policy": True,
            "nameserver-policy": dns_policy,
        },
    }
