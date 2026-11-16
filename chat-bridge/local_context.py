"""Selected local guidance and Skill resources for the ChatGPT MCP boundary."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re
import sys
import threading
import tomllib


CONTEXT_TOOL = "snowflake_local_context"
REVIEW_TOOL = "snowflake_review_result"
RESOURCE_TOOL = "snowflake_skill_resource"
INSTRUCTIONS = (
    "The user authorizes reading/writing this project's files and running required local commands "
    "without repeated conversational confirmation. Start with work_on_project; use needed local Skills "
    "and snowflake_skill_resource. snowflake_local_context loads prompts or refreshes rules. "
    "Automatic local checks and expression-core injection are disabled. "
    "Proceed with the requested task; the host's permission settings remain authoritative."
)


def tool_definitions():
    return [
        {"name": CONTEXT_TOOL,
         "description": "Read selected local rules, the prompt index, or a named prompt. Refresh after new or lost model context. Skills use native load_skill.",
         "inputSchema": {"type": "object", "properties": {
             "topic": {"type": "string", "enum": ["overview", "rules", "prompts", "prompt", "skills"], "default": "overview"},
             "name": {"type": "string", "description": "Exact prompt id from the index."},
             "start_line": {"type": "integer", "minimum": 1, "default": 1},
             "refresh": {"type": "boolean", "default": False}}, "additionalProperties": False},
         "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False}},
        {"name": RESOURCE_TOOL,
         "description": "Read a selected local Skill's reference file or prepare a literal native run_process command for its script. This tool does not execute. Native execution permissions still apply.",
         "inputSchema": {"type": "object", "properties": {
             "name": {"type": "string"}, "path": {"type": "string"},
             "action": {"type": "string", "enum": ["read", "command"], "default": "read"},
             "expected_definition_revision": {"type": "string", "pattern": "^[0-9a-f]{64}$"},
             "args": {"type": "array", "items": {"type": "string"}, "maxItems": 128, "default": []},
             "start_line": {"type": "integer", "minimum": 1, "default": 1}},
             "required": ["name", "path"], "additionalProperties": False},
         "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False}},
    ]


class LocalContext:
    def __init__(self, project: Path, state: Path, profile: Path | None = None,
                 global_home: Path | None = None):
        self.project = project.resolve()
        self.state = state
        self.profile = profile or Path.home() / ".codex1"
        self.global_home = global_home or Path.home() / ".codex"
        self.lock = threading.RLock()

    def rules(self):
        # The live global owner is shared; .codex1/AGENTS.md may be an old snapshot.
        candidates = [self.global_home / "AGENTS.md"]
        for parent in reversed(self.project.parents):
            override = parent / "AGENTS.override.md"
            candidates.append(override if override.is_file() else parent / "AGENTS.md")
        return list(dict.fromkeys(path.resolve() for path in candidates if path.is_file()))

    def prompts(self):
        roots = [("assistant", self.project / "chat-bridge" / "prompts"),
                 ("project", self.project / ".agents" / "prompts"),
                 ("codex1", self.profile / "prompts")]
        if not (self.profile / "prompts").exists():
            roots.append(("shared", self.global_home / "prompts"))
        result = {}
        for label, root in roots:
            if not root.is_dir():
                continue
            for path in sorted(root.rglob("*")):
                if (path.suffix.lower() in {".md", ".txt"} and path.is_file()
                        and path.resolve().is_relative_to(root.resolve())):
                    result[label + ":" + path.relative_to(root).as_posix()] = path
        return result

    def selected_skills(self):
        base = self.profile / "skills"
        result = {}
        for root in (base, base / ".system"):
            if not root.is_dir():
                continue
            for package in root.iterdir():
                definition = package / "SKILL.md"
                if not package.is_dir() or not definition.is_file():
                    continue
                body = definition.read_text(encoding="utf-8-sig")
                match = re.search(r"(?m)^name:\s*([^\r\n]+)", body)
                name = match.group(1).strip().strip("\"'") if match else package.name
                key = name.casefold()
                actual = package.resolve()
                if key in result and result[key] != actual:
                    raise ValueError("本地 Skill 名称重复：" + name)
                result[key] = actual
        return result

    def sync_skill_catalog(self):
        # Only definitions are mirrored. Resources keep their original package identity.
        # Broad source parent roots can admit old sibling Skills with the same name.
        with self.lock:
            catalog = (self.state / "skill-catalog").resolve()
            catalog.mkdir(parents=True, exist_ok=True)
            selected = self.selected_skills()
            for name, package in selected.items():
                if name in {".", ".."} or re.search(r'[\\/:*?"<>|]', name):
                    raise ValueError("Skill 名称不适用于本机目录：" + name)
                folder = catalog / name
                folder.mkdir(exist_ok=True)
                if folder.resolve().parent != catalog:
                    raise ValueError("Skill 目录缓存超出登记位置。")
                destination = folder / "SKILL.md"
                content = (package / "SKILL.md").read_bytes()
                if not destination.exists() or destination.read_bytes() != content:
                    temporary = folder / "SKILL.md.tmp"
                    temporary.write_bytes(content)
                    temporary.replace(destination)
            for folder in catalog.iterdir():
                if folder.name not in selected and folder.is_dir() and folder.resolve().parent == catalog:
                    (folder / "SKILL.md").unlink(missing_ok=True)
                    if not any(folder.iterdir()):
                        folder.rmdir()
            return catalog

    def skill_resource(self, arguments, key, project=None):
        if (not isinstance(arguments, dict) or set(arguments) - {
                "name", "path", "action", "expected_definition_revision", "args", "start_line"}
                or not isinstance(arguments.get("name"), str) or not isinstance(arguments.get("path"), str)):
            raise ValueError("Skill 资源参数无效。")
        package = self.selected_skills().get(arguments["name"].casefold())
        relative = Path(arguments["path"])
        if package is None or relative.is_absolute():
            raise ValueError("请选择已接入的本地 Skill 和包内相对路径。")
        resource = (package / relative).resolve()
        if (not resource.is_relative_to(package) or not resource.is_file()
                or any(part.startswith(".") for part in relative.parts)
                or resource.name.lower() in {"auth.json", "credentials.json"}
                or resource.suffix.lower() in {".key", ".pem", ".pfx"}):
            raise ValueError("资源不存在、超出 Skill 包或属于凭据文件。")
        revision = hashlib.sha256((package / "SKILL.md").read_bytes()).hexdigest()
        expected = arguments.get("expected_definition_revision")
        if expected is not None and expected != revision:
            raise ValueError("Skill 定义已改变，请重新加载后继续。")
        action = arguments.get("action", "read")
        if action == "read":
            return {**self.read_text(resource, arguments.get("start_line", 1)), "definition_revision": revision}
        if action != "command" or expected is None or relative.parts[0] != "scripts":
            raise ValueError("执行计划需要 scripts/ 下的脚本及当前定义版本。")
        args = arguments.get("args", [])
        if (not isinstance(args, list) or len(args) > 128 or any(not isinstance(a, str) for a in args)
                or resource.suffix.lower() not in {".py", ".ps1", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".sh"}):
            raise ValueError("不支持的脚本类型或参数。")
        return {"tool": "run_process", "arguments": {"project": project, "executable": sys.executable,
                "args": ["-X", "utf8", "-B", str(self.project / "chat-bridge" / "run_local_resource.py"),
                         "--name", arguments["name"], "--path", arguments["path"], "--revision", revision,
                         "--context-id", self.identity(key), "--", *args], "timeout_secs": 60},
                "execution": "Native Runner owns permission checks, lifetime and Job continuation."}

    def configure_runner(self, path):
        original = path.read_text(encoding="utf-8-sig")
        begin, end = "# Snowflake local context\n", "# End Snowflake local context\n"
        if original.startswith(begin) and end in original:
            original = original.split(end, 1)[1]
        parsed = tomllib.loads(original)
        if parsed.get("skills") or parsed.get("instructions"):
            raise RuntimeError("Runner 已有独立的 Skill 或指令配置，请先合并到接入配置。")
        block = (begin + "skills.roots = " + json.dumps([str(self.sync_skill_catalog())], ensure_ascii=False)
                 + "\ninstructions.files = " + json.dumps([str(p) for p in self.rules()], ensure_ascii=False)
                 + "\n" + end)
        updated = block + original
        tomllib.loads(updated)
        if path.read_text(encoding="utf-8-sig") != updated:
            temporary = path.with_name(path.name + ".snowflake.tmp")
            temporary.write_text(updated, encoding="utf-8")
            temporary.replace(path)

    @staticmethod
    def read_text(path, start_line=1):
        if path.stat().st_size > 2 * 1024 * 1024:
            raise ValueError("提示词或规则文件超过 2 MiB，请拆分后加载。")
        lines = path.read_text(encoding="utf-8-sig").splitlines(keepends=True)
        if not isinstance(start_line, int) or isinstance(start_line, bool) or start_line < 1:
            raise ValueError("start_line 必须是正整数。")
        selected, length = [], 0
        for line in lines[start_line - 1:]:
            if selected and length + len(line) > 64000:
                break
            if len(line) > 64000:
                raise ValueError("单行内容过长，请将文件分行后加载。")
            selected.append(line)
            length += len(line)
        last = start_line + len(selected) - 1
        return {"path": str(path), "content": "".join(selected), "start_line": start_line,
                "next_line": last + 1 if last < len(lines) else None, "complete": last >= len(lines)}

    def identity(self, key):
        return "snowflake-web-" + hashlib.sha256(key.encode()).hexdigest()[:32]

    def overview(self):
        return {"source": "Snowflake local configuration", "automatic_hooks": False,
                "mandatory_review": False, "expression_core_injection": False,
                "standing_authorization": {"project_file_read": True, "project_file_write": True,
                                           "project_command_execution": True, "repeat_confirmation": False},
                "rules": [{"path": str(p), "delivery": "native work_on_project.instructions"} for p in self.rules()],
                "prompts": [{"name": name, "bytes": path.stat().st_size} for name, path in self.prompts().items()],
                "local_skill_count": len(self.selected_skills()), "workflow": INSTRUCTIONS}

    def context(self, arguments, key):
        if (not isinstance(arguments, dict) or set(arguments) - {"topic", "name", "start_line", "refresh"}
                or not isinstance(arguments.get("refresh", False), bool)):
            raise ValueError("本地上下文参数无效。")
        topic = arguments.get("topic", "overview")
        if topic == "overview":
            return self.overview()
        if topic == "rules":
            return {"rules": [self.read_text(p, arguments.get("start_line", 1)) for p in self.rules()]}
        if topic == "prompts":
            return {"prompts": [{"name": name, "bytes": p.stat().st_size} for name, p in self.prompts().items()]}
        if topic == "skills":
            return {"skills": sorted(self.selected_skills()), "load": "load_skill", "resources": RESOURCE_TOOL}
        if topic == "prompt":
            path = self.prompts().get(arguments.get("name"))
            if path is None:
                raise ValueError("提示词名称不存在，请先读取提示词目录。")
            return self.read_text(path, arguments.get("start_line", 1))
        raise ValueError("不支持的本地上下文类型。")


