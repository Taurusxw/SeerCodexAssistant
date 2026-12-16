import calendar
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import errors
else:
    import errors


class ErrorStatisticsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.profile = self.root / ".codex"
        self.other = self.root / ".codex1"
        self.profile.mkdir()
        self.other.mkdir()
        self.now = 1793769000
        self.since = self.now - 10800

    def counts(self, data):
        return {row["Category"]: row["Count"] for row in data["Rows"]}

    def native(self, rows):
        with closing(sqlite3.connect(self.profile / "logs_2.sqlite")) as db:
            db.execute("CREATE TABLE logs(ts INTEGER,level TEXT,target TEXT,feedback_log_body TEXT)")
            db.executemany("INSERT INTO logs VALUES(?,?,?,?)", rows)
            db.commit()

    def relay(self, owner, body, *, offset=0, metadata=True, session=0):
        start = self.since + 100 + session
        folder = self.root / ".runtime" / "capacity" / f"{100 + session}-{start * 10**9}"
        folder.mkdir(parents=True)
        ready = {"pid": -1}
        if metadata:
            ready.update(profile_dir=str(owner), log_utc_offset_s=offset)
        (folder / "ready.json").write_text(json.dumps(ready))
        import datetime
        clock = datetime.datetime.fromtimestamp(start + offset, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        (folder / "relay.log").write_text(f"{clock} relay listening on 127.0.0.1\n" + "".join(f"{clock} {line}\n" for line in body), encoding="utf-8")
        return folder

    def test_classification_uses_explicit_status_not_uuid_numbers(self):
        for text, category in (
            ("Selected model is at capacity", "capacity"),
            ("turn.id=01a429abc something failed", "other"),
            ("HTTP 429 Too Many Requests", "quota"),
            ("status=401", "auth"),
            ("request timed out", "timeout"),
            ("TLS unexpected EOF", "network"),
            ("tunnel_control_plane_unreachable", "tunnel"),
            ("Cargo failed while building", "build"),
        ):
            self.assertEqual(errors.classify(text), category, text)

    def test_request_events_group_filter_and_preserve_original_http_status(self):
        ident, other = "a" * 32, "b" * 32
        def record(request, state, op, **fields):
            return "request_event " + json.dumps({"id": request, "op": op, "state": state,
                "attempt": 1, "elapsed_s": 32.1, "phase": "response_headers", **fields})
        lines = [record(ident, "waiting", "image_generation"), record(other, "retrying", "response", attempt=7),
                 "[42] POST status=502 image_outcome_unknown", record(ident, "unknown", "image_generation", status=502, upstream_id="img-example"),
                 record(other, "completed", "response", attempt=7, elapsed_s=238)]
        folder = self.relay(self.profile, lines)
        ready = folder / "ready.json"
        ready.write_text(json.dumps({**json.loads(ready.read_text()), "request_policy":"image-wait-request-events-v1"}))
        for term in ("生图", ident, "img-example", "HTTP 502"):
            result = errors.collect(self.profile, self.root, 3, now=self.now, query=term)
            self.assertEqual(result["RequestCount"], 1)
            row = result["Requests"][0]
            self.assertEqual(row["Id"], ident)
            self.assertIn("提交结果未确认", row["Summary"])
            self.assertIn("等待响应头", row["Detail"])
            self.assertIn("32.1 秒", row["Progress"])
        result = errors.collect(self.profile, self.root, 3, now=self.now)
        self.assertEqual(result["RequestCount"], 2)
        self.assertEqual(self.counts(result)["连接与断流"], 1)
        self.assertIn("7 次尝试  ·  3 分 58 秒", str(result["Requests"]))

    def test_legacy_http_failure_is_searchable_and_eof_does_not_claim_success(self):
        self.relay(self.profile, ["[7] POST /responses (12B)", "[7] attempt 2: ok, streaming",
            "[7] stream_closed bytes_sent=12", "[8] POST status=502 bytes=0", "[9] GET status=403 bytes=0"])
        result = errors.collect(self.profile, self.root, 3, now=self.now)
        self.assertEqual(result["RequestCount"], 3)
        self.assertIn("已结束，终态未记录", str(result["Requests"]))
        self.assertEqual(self.counts(result)["连接与断流"], 1)
        self.assertEqual(self.counts(result)["登录与权限"], 1)

    def test_native_time_level_and_source_isolation_read_only(self):
        self.native([
            (self.now - 10, "ERROR", "codex_core::client", "Selected model is at capacity SECRET"),
            (self.now - 11, "WARN", "codex_core::client", "status=429"),
            (self.now - 12, "INFO", "codex_core::client", "Selected model is at capacity"),
            (self.since - 1, "ERROR", "codex_core::client", "Selected model is at capacity"),
            (self.now + 1, "ERROR", "codex_core::client", "Selected model is at capacity"),
        ])
        before = (self.profile / "logs_2.sqlite").read_bytes()
        result = errors.collect(self.profile, self.root, 3, now=self.now)
        self.assertEqual(self.counts(result)["容量繁忙"], 1)
        self.assertEqual(self.counts(result)["限流与额度"], 1)
        self.assertEqual(result["Total"], 2)
        self.assertNotIn("SECRET", json.dumps(result))
        self.assertEqual(before, (self.profile / "logs_2.sqlite").read_bytes())
        self.assertEqual(errors.collect(self.other, self.root, 3, now=self.now)["Total"], 0)

    def test_relay_counts_canonical_events_and_preserves_instance_and_clock(self):
        body = ["[10] attempt 1: retryable (at capacity)",
                "[10] retry_wait attempt=1 kind=capacity delay_s=3",
                "[10] retry_wait_updated attempt=1 kind=capacity delay_s=4",
                '[10] network_failure {"exception":"ConnectionResetError","proxy":"127.0.0.1:1234"}',
                "[10] retry_wait attempt=2 kind=network delay_s=2",
                "[10] client_cancelled phase=sse",
                "[10] attempt 3: upstream 401, passthrough"]
        self.relay(self.profile, body, offset=8 * 3600)
        self.relay(self.other, body, session=1)
        result = errors.collect(self.profile, self.root, 3, now=self.now)
        self.assertEqual(result["Total"], 3)
        self.assertEqual(self.counts(result)["容量繁忙"], 1)
        self.assertEqual(self.counts(result)["登录与权限"], 1)
        self.assertEqual(self.counts(result)["连接与断流"], 1)

    def test_request_snapshot_keeps_searchable_rows_beyond_display_limit(self):
        self.native([(self.now - 10, "ERROR", "fixture", "ConnectionResetError")] * 25001)
        self.relay(self.profile, [f"[{port}] POST /responses (12B)" for port in range(81)] +
                   ["[81] POST status=502 bytes=0"])
        with patch.object(errors, "classify", wraps=errors.classify) as classify:
            result = errors.collect(self.profile, self.root, 3, now=self.now, request_snapshot=True)
        self.assertEqual(classify.call_count, 25002)
        self.assertEqual(result["Total"], 25002)
        self.assertEqual(len(result["Requests"]), 82)
        self.assertIn("HTTP 502", result["Requests"][-1]["SearchText"])

    def test_legacy_owner_and_unknown_sessions_are_not_guessed(self):
        self.relay(self.profile, ["[10] retry_wait attempt=1 kind=capacity delay_s=2"], metadata=False, offset=8 * 3600)
        with patch.object(errors, "_live_profile", return_value=str(self.profile)):
            self.assertEqual(errors.collect(self.profile, self.root, 3, now=self.now)["Total"], 1)
        with patch.object(errors, "_live_profile", return_value=""):
            result = errors.collect(self.profile, self.root, 3, now=self.now)
        self.assertEqual(result["Total"], 0)
        self.assertTrue(any("缺少实例标识" in note for note in result["Notes"]))

    def test_chained_tracebacks_count_once_and_analysis_is_not_a_tool_failure(self):
        folder = self.relay(self.profile, ["[10] POST /responses (800B) analyze-failed(ModuleNotFoundError)"])
        with (folder / "relay.log").open("a", encoding="utf-8") as log:
            log.write("""Traceback (most recent call last):
  File "http/client.py", line 551, in _read_next_chunk_size
ValueError: invalid literal for int() with base 16: b''
During handling of the above exception, another exception occurred:
Traceback (most recent call last):
  File "http/client.py", line 433, in _close_conn
    fp.close()
AttributeError: 'NoneType' object has no attribute 'close'
----------------------------------------
Traceback (most recent call last):
  File "http/client.py", line 551, in _read_next_chunk_size
ValueError: invalid literal for int() with base 16: b''
During handling of the above exception, another exception occurred:
Traceback (most recent call last):
http.client.IncompleteRead: SECRET partial bytes
""")
        result = errors.collect(self.profile, self.root, 3, now=self.now)
        self.assertEqual(result["Total"], 3)
        self.assertEqual(self.counts(result)["中转程序异常"], 1)
        self.assertEqual(self.counts(result)["连接与断流"], 1)
        self.assertEqual(self.counts(result)["请求日志解析"], 1)
        self.assertEqual(self.counts(result)["工具与沙盒"], 0)
        self.assertNotIn("SECRET", json.dumps(result))

    def test_environment_not_supported_warning_is_separate_from_tool_failures(self):
        self.assertEqual(errors.classify("Shell snapshot is not supported for Powershell",
                                        "codex_core::shell_snapshot"), "compat")
        self.assertEqual(errors.classify("shell command failed", "codex_core::tools"), "tool")
        self.assertEqual(errors.classify("upstream_http_failure status=502"), "network")
        self.assertEqual(errors.classify("upstream_http_failure status=504"), "timeout")

    def test_restart_note_only_for_a_live_relay_without_cleanup_fix(self):
        folder = self.relay(self.profile, [])
        with patch.object(errors, "_live_profile", return_value=str(self.profile)):
            self.assertTrue(any("重启此实例" in x for x in
                errors.collect(self.profile, self.root, 3, now=self.now)["Notes"]))
        with patch.object(errors, "_live_profile", return_value=""):
            self.assertFalse(any("重启此实例" in x for x in
                errors.collect(self.profile, self.root, 3, now=self.now)["Notes"]))
        ready = json.loads((folder / "ready.json").read_text())
        ready["cleanup_policy"] = "reader-owned-close-v1"
        (folder / "ready.json").write_text(json.dumps(ready))
        with patch.object(errors, "_live_profile", return_value=str(self.profile)):
            self.assertFalse(any("重启此实例" in x for x in
                errors.collect(self.profile, self.root, 3, now=self.now)["Notes"]))

    def test_build_one_failure_and_no_test_name_false_positive(self):
        folder = self.profile / "adapters" / "test"
        folder.mkdir(parents=True)
        log = folder / "build.log"
        log.write_text("test error_handling ... ok\nerror[E001]: failure\nerror: aborting\n")
        import os
        os.utime(log, (self.now - 1, self.now - 1))
        self.assertEqual(self.counts(errors.collect(self.profile, self.root, 3, now=self.now))["构建与启动"], 1)
        log.write_text("test error_handling ... ok\n")
        os.utime(log, (self.now - 1, self.now - 1))
        self.assertEqual(errors.collect(self.profile, self.root, 3, now=self.now)["Total"], 0)

    def test_bridge_one_event_per_failed_attempt_only_for_codex1(self):
        bridge = self.root / "bridge"
        folder = bridge / "codex1" / "managed"
        folder.mkdir(parents=True)
        failed = dict(at=self.now - 10, phase="tunnel_reconnecting", tunnel_attempt=1, retry_at=100, tunnel_last_failure="network")
        current = dict(at=self.now - 5, phase="tunnel_reconnecting", tunnel_attempt=1,
                       tunnel_retry_at=102, tunnel_last_failure="network")
        rows = [None, [], "invalid", dict(failed, at=10**500), dict(failed, tunnel_last_failure=[]),
                dict(failed, tunnel_attempt=[]), failed, failed, dict(failed, phase="tunnel_ready"),
                dict(failed, tunnel_attempt=2, retry_at=101), current, current, dict(current, tunnel_retry_at=103)]
        (folder / "tunnel-recovery.jsonl").write_text("\n".join(json.dumps(x) for x in rows))
        with patch.object(errors.Path, "home", return_value=self.root):
            self.assertEqual(errors.collect(self.profile, self.root, 3, now=self.now, bridge_root=bridge)["Total"], 0)
            self.assertEqual(self.counts(errors.collect(self.other, self.root, 3, now=self.now, bridge_root=bridge))["代理与隧道"], 4)

    def test_assistant_operations_are_persistent_and_instance_scoped(self):
        folder = self.profile / "assistant-instance"
        folder.mkdir()
        path = folder / "error-events.jsonl"
        path.write_text(json.dumps(dict(at=self.now - 10, category="network", source="启动与线路")) + "\npartial", encoding="utf-8")
        self.assertEqual(self.counts(errors.collect(self.profile, self.root, 3, now=self.now))["连接与断流"], 1)
        self.assertEqual(errors.collect(self.other, self.root, 3, now=self.now)["Total"], 0)

    def test_corrupt_database_is_visible_and_other_sources_still_count(self):
        (self.profile / "logs_2.sqlite").write_text("bad database")
        self.relay(self.profile, ["[10] retry_wait attempt=1 kind=capacity delay_s=2"])
        result = errors.collect(self.profile, self.root, 3, now=self.now)
        self.assertEqual(result["Total"], 1)
        self.assertTrue(any("原生日志读取失败" in x for x in result["Notes"]))


if __name__ == "__main__":
    unittest.main()
