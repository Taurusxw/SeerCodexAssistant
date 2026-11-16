"""Run a selected installed Skill script under a native Runner-owned process."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

from local_context import LocalContext


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--name", required=True)
    parser.add_argument("--path", required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--context-id", required=True)
    parser.add_argument("args", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    project = Path(__file__).resolve().parent.parent
    context = LocalContext(project, Path(os.environ["LOCALAPPDATA"]) / "SeerCodexAssistant" / "chat-bridge")
    context.skill_resource({"name": args.name, "path": args.path, "action": "command",
                            "expected_definition_revision": args.revision, "args": []}, "execution")
    source = context.selected_skills()[args.name.casefold()] / args.path
    extension = source.suffix.lower()
    if extension == ".py":
        command = [sys.executable, "-X", "utf8", "-B"]
    elif extension == ".ps1":
        command = [shutil.which("pwsh") or shutil.which("powershell.exe"), "-NoProfile", "-File"]
    elif extension in {".js", ".mjs", ".cjs"}:
        command = [shutil.which("node")]
    elif extension in {".ts", ".tsx"}:
        runtime = shutil.which("bun")
        if runtime and Path(runtime).suffix.lower() in {".cmd", ".bat", ".ps1"}:
            native = Path(runtime).parent / "node_modules" / "bun" / "bin" / "bun.exe"
            runtime = str(native) if native.is_file() else None
        command = [runtime]
    else:
        command = [shutil.which("bash")]
    if not command[0]:
        raise RuntimeError("当前电脑没有该 Skill 脚本所需的运行程序。")
    environment = os.environ.copy()
    environment.update(CODEX_HOME=str(context.profile), CODEX_THREAD_ID=args.context_id,
                       PYTHONUTF8="1", PYTHONIOENCODING="utf-8")
    literal = args.args[1:] if args.args[:1] == ["--"] else args.args
    completed = subprocess.run([*command, source.as_posix(), *literal], env=environment,
                               stdin=sys.stdin, stdout=sys.stdout, stderr=sys.stderr,
                               creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    return completed.returncode


if __name__ == "__main__":
    raise SystemExit(run())
