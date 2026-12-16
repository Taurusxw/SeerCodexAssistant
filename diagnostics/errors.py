"""Read-only, instance-scoped error-log counts. Never return log bodies or secrets."""
from __future__ import annotations

import argparse
from contextlib import closing
import datetime as dt
import json
import os
from pathlib import Path
import re
import sqlite3
import time

if __package__:
    from .request_history import SessionRequests
else:
    from request_history import SessionRequests

CATEGORIES = {
    "capacity": "容量繁忙", "timeout": "请求超时", "network": "连接与断流",
    "auth": "登录与权限", "quota": "限流与额度", "tunnel": "代理与隧道",
    "build": "构建与启动", "tool": "工具与沙盒", "config": "配置与技能",
    "history": "历史与存储", "telemetry": "遥测上报", "other": "其他异常",
    "relay": "中转程序异常", "analysis": "请求日志解析", "compat": "兼容性提示",
}

DESCRIPTIONS = {
    "capacity": "上游报告模型容量不足。历史记录也包括旧版助手的容量重试。", "timeout": "连接、响应或后台请求等待超时。",
    "network": "连接重置、流中断、TLS 断开及上游网关错误。",
    "auth": "登录失效或访问权限不足。", "quota": "请求限流或账号额度不足。",
    "tunnel": "本地代理或 Chat 接入隧道异常。", "build": "后台构建或启动失败。",
    "tool": "工具调用或沙盒执行异常。", "config": "配置或技能加载异常。",
    "history": "会话历史或本地存储异常。", "telemetry": "遥测数据上报异常。",
    "other": "未归入上述类型的异常日志。",
    "relay": "中转程序内部异常，包括旧版连接清理错误。",
    "analysis": "请求大小等诊断信息解析失败；请求仍按原始内容转发。",
    "compat": "可选功能不受当前环境支持，例如 PowerShell 快照。",
}


def classify(message: str, target: str = "") -> str:
    # Trace spans contain UUIDs and user/model identifiers; never treat them as HTTP status.
    text = message.rsplit("}:", 1)[-1].lower()
    target = target.lower()
    if "shell_snapshot" in target and re.search(r"not supported|unsupported", text):
        return "compat"
    if re.search(r"\bat[ _]capacity\b|\b(model|server)[ _]overloaded\b|capacity[_ -]exhausted", text):
        return "capacity"
    if re.search(r"\b(?:http(?: status)?|status(?: code)?)[\s=:]+429\b|too many requests|rate.?limit|quota|usage.?limit", text):
        return "quota"
    if re.search(r"\b(?:http(?: status)?|status(?: code)?)[\s=:]+40[13]\b|unauthorized|forbidden|invalid.?api.?key|token.*expired|auth.*(?:fail|error)", text):
        return "auth"
    if "tunnel" in text or "proxy" in text or "remote_control" in target:
        return "tunnel"
    if "analytics" in target or "telemetry" in target:
        return "telemetry"
    if re.search(r"timed?\s*out|timeout|deadline.?exceeded", text):
        return "timeout"
    if re.search(r"\b(?:http(?: status)?|status(?: code)?)[\s=:]+(?:408|504)\b", text):
        return "timeout"
    if re.search(r"\b(?:http(?: status)?|status(?: code)?)[\s=:]+5\d\d\b", text):
        return "network"
    if re.search(r"connection|connect error|stream.*(?:closed|disconnect|error)|websocket|tls|ssl|eof|dns|socket|error sending request|network", text):
        return "network"
    if re.search(r"cargo|rustc|compil|build.*fail|failed.*build|failed.*start", text):
        return "build"
    if re.search(r"sandbox|tool|mcp|exec|shell_snapshot", target + " " + text):
        return "tool"
    if re.search(r"history|sqlite|database|storage|rollout", target + " " + text):
        return "history"
    if re.search(r"config|skill|manifest", target + " " + text):
        return "config"
    if "auth" in target:
        return "auth"
    return "other"


def traceback_category(lines: list[str]) -> str:
    """A chained traceback describes one incident, including any cleanup failure."""
    text = "".join(lines)
    if "AttributeError:" in text and ("_close_conn" in text or "connection.close()" in text):
        return "relay"
    if "IncompleteRead" in text or "_read_next_chunk_size" in text:
        return "network"
    return classify(text)


def _json(path: Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8-sig"))
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def _same_profile(first, second) -> bool:
    return os.path.normcase(os.path.abspath(str(first))) == os.path.normcase(os.path.abspath(str(second)))


def _live_profile(ready: dict, started: float) -> str:
    # Old relay receipts have no instance field. Match the live PID AND creation time.
    try:
        import psutil
    except ImportError:
        return ""
    try:
        process = psutil.Process(int(ready["pid"]))
        if abs(process.create_time() - started) > 120:
            return ""
        return process.environ().get("CODEX_HOME", "")
    except (KeyError, ValueError, OSError, psutil.Error):
        return ""


def native_events(profile: Path, since: float, now: float, notes: list[str]):
    path = profile / "logs_2.sqlite"
    if not path.is_file():
        notes.append("尚无此实例的原生日志。")
        return
    try:
        with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)) as db:
            db.execute("PRAGMA query_only=ON")
            for stamp, target, body in db.execute(
                "SELECT ts,target,feedback_log_body FROM logs WHERE ts>=? AND ts<=? "
                "AND UPPER(level) IN ('WARN','WARNING','ERROR') ORDER BY ts", (int(since), int(now))
            ):
                yield float(stamp), classify(str(body or ""), str(target or "")), "Codex 原生日志"
    except (OSError, sqlite3.Error):
        notes.append("原生日志读取失败；本次仅显示其他可读来源。")


def relay_events(project: Path, profile: Path, since: float, now: float, notes: list[str],
                 requests=None, query="", request_snapshot=False):
    root = project / ".runtime" / "capacity"
    unknown = 0
    if not root.is_dir():
        return
    for folder in root.iterdir():
        match = re.fullmatch(r"\d+-(\d{19})", folder.name)
        if not match or not folder.is_dir():
            continue
        started = int(match[1]) / 1e9
        log = folder / "relay.log"
        try:
            if started > now or not log.is_file() or log.stat().st_mtime < since:
                continue
            ready = _json(folder / "ready.json")
            live_owner = _live_profile(ready, started)
            owner = ready.get("profile_dir") or live_owner
            if not owner:
                unknown += 1
                continue
            if not _same_profile(owner, profile):
                continue
            detail = SessionRequests(folder.name, bool(live_owner), bool(ready.get("request_policy")))
            if live_owner and not ready.get("request_policy"):
                notes.append("此中转仍在使用旧版记录格式。通过助手重启该实例后，可查看生图等待和完整请求状态。")
            if live_owner and ready.get("cleanup_policy") != "reader-owned-close-v1":
                notes.append("当前中转尚未加载连接清理修复；正常重启此实例后生效。")
            offset = ready.get("log_utc_offset_s")
            last_stamp = started
            traceback_lines = []
            traceback_stamp = started
            # Stream the file; no request bodies or trace text leave this reader.
            with log.open(encoding="utf-8", errors="replace") as stream:
                for line_number, line in enumerate(stream, 1):
                    stamp_match = re.match(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (.*)", line)
                    if traceback_lines and (stamp_match or line.startswith("----------------------------------------")):
                        if since <= traceback_stamp <= now:
                            yield traceback_stamp, traceback_category(traceback_lines), "请求中转日志"
                        traceback_lines = []
                    if not stamp_match:
                        if line.startswith("Traceback (most recent call last)"):
                            if not traceback_lines:
                                traceback_stamp = last_stamp
                            traceback_lines.append(line)
                        elif traceback_lines:
                            traceback_lines.append(line)
                        continue
                    clock = dt.datetime.fromisoformat(stamp_match[1] + "+00:00").timestamp()
                    if offset is None:
                        # Legacy Windows relays used strftime with a process-local TZ.
                        # The first listening line and the session epoch identify that clock.
                        offset = round((clock - started) / 900) * 900
                    last_stamp = clock - float(offset)
                    body = stamp_match[2]
                    if not since <= last_stamp <= now:
                        continue
                    if requests is not None:
                        detail.observe(last_stamp, body, line_number)
                    if " retry_wait " in body and "kind=capacity" in body:
                        yield last_stamp, "capacity", "请求中转日志"
                    elif " network_failure " in body:
                        try:
                            fields = json.loads(body.split(" network_failure ", 1)[1])
                            category = classify(str(fields.get("exception", "")))
                            if fields.get("tunnel_status") or fields.get("phase") in ("proxy_connect", "proxy_tunnel"):
                                category = "tunnel"
                            elif category == "other":
                                category = "network"
                        except (ValueError, AttributeError):
                            category = "network"
                        yield last_stamp, category, "请求中转日志"
                    elif " upstream_http_failure " in body:
                        yield last_stamp, classify(body), "请求中转日志"
                    elif re.match(r"\[\d+\] (?:GET|POST|PUT|PATCH|DELETE) status=[45]\d\d\b", body):
                        yield last_stamp, classify(body), "请求中转日志"
                    elif re.search(r"attempt \d+: upstream [45]\d\d, passthrough", body):
                        yield last_stamp, classify(re.sub(r"upstream (\d+)", r"status=\1", body)), "请求中转日志"
                    elif "analyze-failed(" in body or "analysis-skipped(decoder-unavailable)" in body:
                        yield last_stamp, "analysis", "请求中转日志"
                if traceback_lines and since <= traceback_stamp <= now:
                    yield traceback_stamp, traceback_category(traceback_lines), "请求中转日志"
            if requests is not None:
                requests.extend(detail.result(now, query, request_snapshot))
        except (OSError, ValueError, OverflowError):
            notes.append("部分请求中转日志未能读取。")
    if unknown:
        notes.append(f"{unknown} 份旧中转日志缺少实例标识，未计入。")


def bridge_events(root: Path, profile: Path, since: float, now: float, notes: list[str]):
    if not _same_profile(profile, Path.home() / ".codex1"):
        return
    path = root / "codex1" / "managed" / "tunnel-recovery.jsonl"
    if not path.is_file():
        return
    seen = set()
    try:
        with path.open(encoding="utf-8-sig", errors="replace") as stream:
            for line in stream:
                try:
                    row = json.loads(line)
                    if not isinstance(row, dict):
                        continue
                    stamp = float(row.get("at", 0))
                    if not since <= stamp <= now or row.get("phase") not in ("tunnel_failed", "tunnel_reconnecting"):
                        continue
                    failure = row.get("tunnel_last_failure")
                    if not isinstance(failure, str) or not failure:
                        continue
                    key = (row.get("tunnel_attempt"), row.get("tunnel_retry_at", row.get("retry_at")), failure)
                    if key in seen:
                        continue
                    seen.add(key)
                    yield stamp, "tunnel", "Chat 接入日志"
                except (ValueError, TypeError, OverflowError, RecursionError):
                    continue
    except OSError:
        notes.append("Chat 接入日志读取失败。")


def build_events(profile: Path, since: float, now: float, notes: list[str]):
    root = profile / "adapters"
    if not root.is_dir():
        return
    for log in root.glob("*/build.log"):
        try:
            stamp = log.stat().st_mtime
            if since <= stamp <= now:
                with log.open(encoding="utf-8-sig", errors="replace") as stream:
                    # A compiler may emit many diagnostics for one failed build.
                    if any(re.match(r"^error(?:\[E\d+\])?:", line) for line in stream):
                        yield stamp, "build", "后台构建日志"
        except OSError:
            notes.append("部分后台构建日志未能读取。")


def assistant_events(profile: Path, since: float, now: float, notes: list[str]):
    path = profile / "assistant-instance" / "error-events.jsonl"
    if not path.is_file():
        return
    try:
        with path.open(encoding="utf-8-sig", errors="replace") as stream:
            for line in stream:
                try:
                    row = json.loads(line)
                    stamp = float(row["at"])
                    if since <= stamp <= now and row.get("category") in CATEGORIES:
                        yield stamp, row["category"], "助手操作日志"
                except (ValueError, KeyError, TypeError):
                    continue
    except OSError:
        notes.append("助手操作日志读取失败。")


def collect(profile: Path, project: Path, hours=24, *, now=None, bridge_root=None, query="", request_snapshot=False) -> dict:
    now = time.time() if now is None else now
    since = now - hours * 3600
    notes: list[str] = []
    requests = []
    bridge_root = bridge_root or Path(os.environ.get("LOCALAPPDATA", str(Path.home()))) / "SeerCodexAssistant" / "chat-bridge"
    rows = {key: {"Category": name, "Description": DESCRIPTIONS[key], "Count": 0, "Latest": "—", "Sources": "—", "_latest": 0, "_sources": set()} for key, name in CATEGORIES.items()}
    for reader, args in (
        (native_events, (profile, since, now, notes)),
        (relay_events, (project, profile, since, now, notes, requests, query.strip().casefold(), request_snapshot)),
        (bridge_events, (bridge_root, profile, since, now, notes)),
        (build_events, (profile, since, now, notes)),
        (assistant_events, (profile, since, now, notes)),
    ):
        for stamp, category, source in reader(*args):
            row = rows[category]
            row["Count"] += 1
            row["_latest"] = max(row["_latest"], stamp)
            row["_sources"].add(source)
    result = []
    for row in sorted(rows.values(), key=lambda x: -x["Count"]):
        stamp = row.pop("_latest")
        sources = row.pop("_sources")
        if stamp:
            row["Latest"] = dt.datetime.fromtimestamp(stamp, dt.timezone.utc).strftime("%m-%d %H:%M:%S")
            row["Sources"] = "、".join(sorted(sources))
        result.append(row)
    ordered_requests = sorted(requests, key=lambda x: x[:2], reverse=True)
    if not request_snapshot:
        ordered_requests = ordered_requests[:80]
    return {"ProfileDir": str(profile), "Hours": hours, "Total": sum(x["Count"] for x in result),
            "CheckedAt": dt.datetime.fromtimestamp(now, dt.timezone.utc).strftime("%m-%d %H:%M:%S"),
            "Rows": result, "Notes": list(dict.fromkeys(notes)),
            "RequestCount": len(requests), "Requests": [x[2] for x in ordered_requests]}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True, type=Path)
    parser.add_argument("--project", required=True, type=Path)
    parser.add_argument("--hours", type=int, choices=(3, 24), default=24)
    parser.add_argument("--request-filter", default="")
    parser.add_argument("--request-snapshot", action="store_true")
    args = parser.parse_args()
    result = collect(args.profile, args.project, args.hours, query=args.request_filter,
                     request_snapshot=args.request_snapshot)
    print(json.dumps(result, ensure_ascii=True))


if __name__ == "__main__":
    main()
