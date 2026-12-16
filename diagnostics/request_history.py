"""Build the request list from privacy-limited relay events and older HTTP logs."""
from datetime import datetime, timezone
import json
import re

OPS = {"response": "聊天", "compact": "上下文压缩", "image_generation": "生图",
       "image_edit": "改图", "models": "模型目录", "other": "其他接口"}
STATES = {"waiting": "等待响应", "retrying": "正在重试", "streaming": "已开始返回",
          "completed": "已完成", "failed": "最终失败", "cancelled": "已取消",
          "ended": "已结束，终态未记录", "incomplete": "回复未完成", "unknown": "提交结果未确认",
          "unconfirmed": "终态未记录"}
ACTIVE = {"waiting", "retrying", "streaming"}
PHASES = {"read_request": "接收请求", "connect": "连接上游", "send_request": "发送请求",
          "response_headers": "等待响应头", "response_body": "接收响应体", "error_body": "读取错误响应",
          "stream_head": "等待首次输出", "stream_read": "接收回复", "client_write": "向客户端返回",
          "retry_wait": "等待重试"}
SAFE = re.compile(r"[A-Za-z0-9_.:-]{1,128}\Z")


class SessionRequests:
    def __init__(self, session, live, structured):
        self.session, self.live, self.structured = session, live, structured
        self.rows = {}
        self.ports = {}

    def observe(self, stamp, body, line_number):
        if body.startswith("request_event "):
            try:
                item = json.loads(body[14:])
                if (not isinstance(item, dict) or not isinstance(item.get("id"), str)
                        or not re.fullmatch(r"[0-9a-f]{32}", item["id"])
                        or not isinstance(item.get("op"), str) or item["op"] not in OPS
                        or not isinstance(item.get("state"), str) or item["state"] not in STATES
                        or type(item.get("attempt")) is not int or not 0 <= item["attempt"] <= 10**9
                        or type(item.get("elapsed_s")) not in (int, float)
                        or not 0 <= item["elapsed_s"] <= 10**9):
                    return
                self.rows[item["id"]] = (stamp, item)
            except (ValueError, OverflowError, RecursionError):
                pass
        elif not self.structured:
            self.observe_legacy(stamp, body, line_number)

    def observe_legacy(self, stamp, body, line_number):
        match = re.match(r"\[(\d+)\] (.*)", body)
        if not match:
            return
        port, line = match.groups()
        start = re.match(r"POST /(responses(?:/compact)?)(?:[? ]|$)", line)
        orphan = re.match(r"(?:GET|POST|PUT|PATCH|DELETE) status=([45]\d\d)\b", line)
        if start or orphan:
            ident = f"{self.session}/{port}/{line_number}"
            op = ("response" if start[1] == "responses" else "compact") if start else "other"
            item = {"id": ident, "op": op, "state": "waiting", "phase": "", "attempt": 1,
                    "elapsed_s": 0, "start": stamp}
            self.ports[port] = item
        item = self.ports.get(port)
        if item is None:
            return
        attempt = re.search(r"\battempt[ =](\d+)", line)
        if attempt:
            item["attempt"] = int(attempt[1])
        if orphan:
            item.update(state="failed", status=int(orphan[1]))
        elif "network_failure " in line:
            try:
                values = json.loads(line.partition("network_failure ")[2])
                if isinstance(values, dict):
                    item.update(phase=values.get("phase"), error=values.get("exception"))
                    if values.get("committed"):
                        item["state"] = "failed"
            except (ValueError, RecursionError):
                pass
        elif "retry_wait " in line or ": retryable (" in line:
            item["state"] = "retrying"
        elif ": ok, streaming" in line:
            item.update(state="streaming", phase="stream_read")
        elif "stream_closed " in line:
            item["state"] = "ended"
        elif "client_cancelled " in line:
            item["state"] = "cancelled"
        elif status := re.search(r": upstream (\d{3}), passthrough", line):
            item.update(state="failed" if int(status[1]) >= 400 else "ended", status=int(status[1]))
        elif not start:
            return
        item["elapsed_s"] = max(0, stamp - item["start"])
        self.rows[item["id"]] = (stamp, item)
        if item["state"] not in ACTIVE:
            self.ports.pop(port, None)

    def result(self, now, query, request_snapshot):
        for stamp, item in self.rows.values():
            state, elapsed = item["state"], item["elapsed_s"]
            if state in ACTIVE:
                if self.live:
                    elapsed += max(0, now - stamp)
                else:
                    state = "unconfirmed"
            ident, operation, title = item["id"], OPS[item["op"]], STATES[state]
            phase = item.get("phase")
            phase = PHASES.get(phase, "未记录") if isinstance(phase, str) else "未记录"
            upstream = item.get("upstream_id")
            upstream = upstream if isinstance(upstream, str) and SAFE.fullmatch(upstream) else ""
            error = item.get("error")
            error = error if isinstance(error, str) and SAFE.fullmatch(error) else ""
            status = item.get("status")
            status = f"HTTP {status}" if type(status) is int and 100 <= status <= 599 else ""
            when = datetime.fromtimestamp(stamp, timezone.utc).strftime("%m-%d %H:%M:%S")
            search_text = " ".join((ident, operation, title, upstream, status, error, when))
            if query and query not in search_text.casefold():
                continue
            details = [f"请求编号  {ident}", f"阶段  {phase}"]
            source = "增强中转日志" if self.structured else "旧版中转日志"
            details.append(f"来源  {source}")
            if status or error:
                details.append("响应  " + " · ".join(filter(None, (status, error))))
            if upstream:
                details.append("上游编号  " + upstream)
            duration = f"{elapsed:.1f} 秒" if elapsed < 60 else f"{int(elapsed)//60} 分 {int(elapsed)%60} 秒"
            row = {"Id": ident, "Summary": f"{when}  ·  {operation}  ·  {title}",
                   "Progress": f"{item['attempt']} 次尝试  ·  {duration}", "Detail": "\n".join(details)}
            if request_snapshot:
                row["SearchText"] = search_text
            yield state in ACTIVE, stamp, row
