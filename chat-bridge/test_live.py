"""Exercise the real local MCP without sending requests to a model."""
import argparse
import json
from pathlib import Path
import sys
import time
import uuid

import manager as m


def recover_tunnel(current):
    assert current.get("tunnel_ready") and current.get("tunnel_proxy_owned")
    owner = m.psutil.Process(current["pid"])

    def workers():
        return sorted((p.pid, p.create_time()) for p in owner.children(recursive=True)
                      if p.name().lower() in ("webcodex-server.exe", "webcodex-runner.exe"))

    original_workers = workers()
    assert len(original_workers) == 2
    files = [m.DEFAULT_STATE / name for name in ("tunnel.json", "server.env", "server.json")]
    original_files = [(p.stat().st_size, p.stat().st_mtime_ns) for p in files]
    engine = m.psutil.Process(current["tunnel_proxy_engine_pid"])
    assert current["tunnel_proxy_supervisor_pid"] in [p.pid for p in engine.parents()]
    started = time.monotonic()
    # Interrupt only this bridge's private engine; the instance proxy stays untouched.
    engine.terminate()
    deadline = started + 100
    while time.monotonic() < deadline:
        restored = m.status(m.DEFAULT_STATE)
        if (restored.get("tunnel_ready")
                and restored.get("tunnel_proxy_supervisor_pid") != current["tunnel_proxy_supervisor_pid"]
                and restored.get("tunnel_pid") != current["tunnel_pid"]):
            break
        time.sleep(.5)
    else:
        raise RuntimeError("Private proxy interruption did not recover: " + m.redact(json.dumps(restored)))
    assert restored["pid"] == current["pid"] and workers() == original_workers
    assert restored["url"] == current["url"]
    assert [(p.stat().st_size, p.stat().st_mtime_ns) for p in files] == original_files
    return {"private_proxy_recreated": True, "tunnel_reconnected": True,
            "local_server_runner_preserved": True, "fixed_endpoint_and_saved_configuration_preserved": True,
            "recovery_seconds": round(time.monotonic() - started, 2)}


def run(recover=False):
    current = m.status(m.DEFAULT_STATE)
    if not current.get("local_ready"):
        raise RuntimeError("先启动本地接入服务。")
    c = m.local_mcp(m.DEFAULT_STATE)
    project = m.runtime_output(c.tool("list_projects", {}))["projects"][0]["id"]
    name = f"mcp-probe-{uuid.uuid4().hex}.txt"
    relative = ".runtime/chat-bridge/validation/" + name
    target = m.PROJECT / relative
    content = "Snowflake MCP 本地读写验证\n"
    evidence = {"project": project, "chat_verified": False}
    record = m.PROJECT / ".runtime" / "chat-bridge" / "validation" / "live-tools.json"
    job_id = None
    input_sent = False
    try:
        create = c.tool("edit_project_files", {"project": project,
                        "changes": [{"kind": "create", "path": relative, "content": content}]})
        evidence["create"] = m.runtime_output(create)
        assert target.read_text(encoding="utf-8") == content
        read = c.tool("read_files", {"project": project, "items": [{"path": relative}]})
        evidence["read"] = m.runtime_output(read)
        assert "Snowflake MCP" in json.dumps(evidence["read"], ensure_ascii=False)
        process = c.tool("run_process", {"project": project, "executable": sys.executable,
                         "args": ["-c", "import sys;sys.stdin.readline();print('snowflake-mcp-process-ok')"],
                         "interactive": True, "timeout_secs": 180 if recover else 30})
        evidence["process"] = m.runtime_output(process)
        m.atomic_json(record, evidence)
        reused = m.start(m.DEFAULT_STATE)
        assert reused["pid"] == current["pid"], "重复启动替换了正在运行的接入服务。"
        evidence["duplicate_start_preserved_pid"] = True
        job = evidence["process"].get("job") or evidence["process"]
        job_id = job.get("job_id") or job.get("id") or evidence["process"].get("job_id")
        if not job_id:
            raise RuntimeError("执行结果缺少可继续观察的任务编号：" + json.dumps(evidence["process"], ensure_ascii=False))
        token = evidence["process"].get("continuation", {}).get("arguments", {}).get("items", [{}])[0].get("after_observation_token")
        for _ in range(8):
            snapshot = m.runtime_output(c.tool("observe_jobs", {"items": [{"job_id": job_id,
                "after_observation_token": token}], "wait_secs": 5, "wake_on": "meaningful_change"}))
            observed = snapshot["items"][0]
            token = observed.get("observation_token")
            if observed.get("status") == "running":
                break
            if observed.get("terminal"):
                raise RuntimeError("验证任务在输入前退出。")
        else:
            raise RuntimeError("验证任务未进入运行状态。")
        evidence["running"] = observed
        if recover:
            evidence["tunnel_recovery"] = recover_tunnel(m.status(m.DEFAULT_STATE))
            after = m.runtime_output(c.tool("observe_jobs", {"items": [{"job_id": job_id}]}))["items"][0]
            assert after["status"] == "running" and not after["terminal"]
            evidence["tunnel_recovery"]["running_job_preserved"] = True
        evidence["input"] = m.runtime_output(c.tool("write_job_input", {"project": project, "job_id": job_id,
            "input_id": uuid.uuid4().hex, "data": "complete\n", "close": True}))
        input_sent = True
        ready = c.tool("wait_for_job_readiness", {"job_ids": [job_id], "mode": "all", "wait_secs": 15})
        evidence["readiness"] = m.runtime_output(ready)
        evidence["terminal"] = m.runtime_output(c.tool("observe_jobs", {"items": [{"job_id": job_id}], "summary_only": False}))
        terminal = evidence["terminal"]["items"][0]
        assert terminal["terminal"] and terminal["exit_code"] == 0
        assert "snowflake-mcp-process-ok" in terminal.get("stdout_tail", "")
        evidence["status"] = "passed"
        m.atomic_json(record, evidence)
        print(json.dumps(evidence, ensure_ascii=False))
    finally:
        if job_id and not input_sent:
            try:
                m.runtime_output(c.tool("write_job_input", {"project": project, "job_id": job_id,
                    "input_id": uuid.uuid4().hex, "data": "probe-cleanup\n", "close": True}))
            except RuntimeError as error:
                print("Probe cleanup: " + m.redact(str(error)), file=sys.stderr)
        if target.parent.resolve() != (m.PROJECT / ".runtime" / "chat-bridge" / "validation").resolve():
            raise RuntimeError("验证文件位置异常。")
        if target.exists() and target.read_text(encoding="utf-8") == content:
            target.unlink()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--recover-tunnel", action="store_true")
    run(parser.parse_args().recover_tunnel)
