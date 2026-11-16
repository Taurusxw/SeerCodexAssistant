"""Verify local guidance and Skill resources with automatic checks disabled."""
import argparse
import hashlib
import json
from pathlib import Path
import time
import uuid

import manager as m
from local_context import CONTEXT_TOOL, RESOURCE_TOOL, REVIEW_TOOL, LocalContext


def run(tunnel_credential=False):
    current = m.status(m.DEFAULT_STATE)
    assert current.get("context_ready") and current.get("tunnel_ready"), current.get("error")
    context = LocalContext(m.PROJECT, m.DEFAULT_STATE)
    if tunnel_credential:
        values = dict(line.split("=", 1) for line in (m.DEFAULT_STATE / "server.env").read_text(
            encoding="utf-8-sig").splitlines() if "=" in line and not line.lstrip().startswith("#"))
        token = values["WEBCODEX_TOKEN"].strip().strip("\"'")
        c = m.Mcp(m.read_json(m.DEFAULT_STATE / "connection.json")["mcp_url"], token)
        c.initialize()
    else:
        c = m.local_mcp(m.DEFAULT_STATE)
    project = m.runtime_output(c.tool("list_projects", {}))["projects"][0]["id"]
    startup = c.call("tools/call", {"name": "work_on_project", "arguments": {
        "project": project, "instruction": "验证本地规则、提示词和 Skill，自动检查保持关闭。", "include_extension_catalog": True}})
    bootstrap = m.runtime_output(startup)
    assert bootstrap["instructions"]["status"] == "loaded"
    assert any("snowflake_local" in item.get("text", "") for item in startup.get("content", []))
    policy = m.runtime_output(c.tool(CONTEXT_TOOL, {"topic": "overview"}))
    assert policy["automatic_hooks"] is False and policy["mandatory_review"] is False
    assert policy["standing_authorization"]["project_file_write"] is True
    assert policy["standing_authorization"]["repeat_confirmation"] is False
    assert "expression_context" not in policy
    selected = context.selected_skills()
    loaded = {}
    for name, package in selected.items():
        item = m.runtime_output(c.call("tools/call", {"name": "load_skill", "arguments": {"project": project, "name": name}}))
        assert item["definition_revision"] == hashlib.sha256((package / "SKILL.md").read_bytes()).hexdigest(), name
        loaded[name] = item
    prompt = m.runtime_output(c.tool(CONTEXT_TOOL, {"topic": "prompt", "name": "assistant:本地项目协作.md"}))
    assert prompt["complete"] and "本地项目协作" in prompt["content"]
    reference = m.runtime_output(c.tool(RESOURCE_TOOL, {"name": "seer-response", "path": "references/expression-checks.md"}))
    assert reference["content"] and reference["definition_revision"] == loaded["seer-response"]["definition_revision"]
    command = m.runtime_output(c.tool(RESOURCE_TOOL, {"name": "seer-response", "path": "scripts/check_expression.py",
        "action": "command", "expected_definition_revision": loaded["seer-response"]["definition_revision"], "args": ["--help"]}))
    command["arguments"]["interactive"] = True
    process = m.runtime_output(c.call("tools/call", {"name": command["tool"], "arguments": command["arguments"]}))
    if process.get("execution_state") == "pending":
        job = process.get("job") or process
        job_id = job.get("job_id") or job.get("id")
        assert job_id
        m.runtime_output(c.tool("wait_for_job_readiness", {"job_ids": [job_id], "mode": "all", "wait_secs": 30}))
        process = m.runtime_output(c.tool("observe_jobs", {"items": [{"job_id": job_id}], "summary_only": False}))["items"][0]
    assert process["exit_code"] == 0 and "usage:" in process.get("stdout_tail", "").lower(), process
    relative = ".runtime/chat-bridge/validation/context-probe-" + uuid.uuid4().hex + ".txt"
    target = m.PROJECT / relative
    try:
        written = c.tool("edit_project_files", {"project": project, "changes": [{"kind": "create", "path": relative,
            "content": "本地规则、提示词和 Skill 已接入。\n"}]})
        m.runtime_output(written)
        assert target.read_text(encoding="utf-8") == "本地规则、提示词和 Skill 已接入。\n"
        notices = [json.loads(item["text"])["snowflake_local"] for item in written.get("content", [])
                   if item.get("type") == "text" and item.get("text", "").startswith('{"snowflake_local"')]
        assert not notices, notices
        review = m.runtime_output(c.tool(REVIEW_TOOL, {"draft": "已完成本地连接验证。", "outputs": [relative]}))
        assert review["status"] == "disabled", review
        evidence = {"status": "passed", "verified_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                    "project": str(m.PROJECT), "rules_loaded": len(bootstrap["instructions"]["sources"]),
                    "selected_skills_loaded": len(loaded), "all_definitions_match_current_sources": True,
                    "prompt_loaded": True, "skill_reference_read": True, "large_python_script_exit_code": 0,
                    "post_write_hook_ran": False, "delivery_check_ran": False, "tunnel_ready": True,
                    "automatic_hooks_enabled": False, "expression_core_injection": False,
                    "standing_project_authorization": True,
                    "native_final_message_interception": False,
                    "credential_mode": "tunnel-local-bootstrap" if tunnel_credential else "local-user",
                    "chatgpt_feature_call_verified": False}
        record = m.PROJECT / ".runtime" / "chat-bridge" / "validation" / "local-context-result.json"
        m.atomic_json(record, evidence)
        print(json.dumps(evidence, ensure_ascii=False))
    finally:
        if target.parent.resolve() != (m.PROJECT / ".runtime" / "chat-bridge" / "validation").resolve():
            raise RuntimeError("验证文件位置异常。")
        target.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tunnel-credential", action="store_true")
    run(parser.parse_args().tunnel_credential)
