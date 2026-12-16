"""Build and activate a verified, versioned Cockpit package launcher."""
from __future__ import annotations

import hashlib
import base64
from contextlib import contextmanager
import json
import os
import shutil
import subprocess
import uuid
from datetime import datetime, timezone
from pathlib import Path

# The package activation process cannot rely on a runtime DLL from the desktop's PATH.
MSVC_CRT = 'target.x86_64-pc-windows-msvc.rustflags=["-Ctarget-feature=+crt-static"]'


class ReviewRequired(ValueError):
    pass


@contextmanager
def update_guard(helper: Path):
    lock_path = helper.parent / ".runtime/cockpit-sync/update.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+b") as lock:
        if not lock_path.stat().st_size:
            lock.write(b"0")
            lock.flush()
        lock.seek(0)
        if os.name == "nt":
            import msvcrt
            try:
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            except OSError as error:
                raise ReviewRequired("另一个源码同步正在运行，请等待完成后重试。") from error
        try:
            yield
        finally:
            if os.name == "nt":
                lock.seek(0)
                msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)


def recover_pending(helper: Path) -> None:
    journal = helper / "package-launcher-update.pending.json"
    if not journal.exists():
        return
    entries = json.loads(journal.read_text(encoding="utf-8"))["files"]
    decoded = []
    for entry in entries:
        path = (helper / entry["path"]).resolve()
        if helper.resolve() not in path.parents:
            raise ReviewRequired("更新恢复记录的目标超出了启动助手目录。")
        old = base64.b64decode(entry["old"]) if entry["old"] is not None else None
        new = base64.b64decode(entry["new"])
        current = path.read_bytes() if path.exists() else None
        if current not in (old, new):
            raise ReviewRequired("中断更新后发现新的本地改动，请保留并核对：" + str(path))
        decoded.append((path, old, new, current))
    committed = any(path.name == "package-launcher-active.json" and current == new for path, old, new, current in decoded)
    if not committed:
        for path, old, new, current in reversed(decoded):
            if old is None:
                path.unlink(missing_ok=True)
            else:
                atomic_write(path, old)
    journal.unlink()


def atomic_write(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    pending = path.with_name(path.name + "." + uuid.uuid4().hex + ".tmp")
    try:
        pending.write_bytes(data)
        os.replace(pending, path)
    finally:
        if pending.exists():
            pending.unlink()


def run_logged(args: list[str], cwd: Path, log: Path) -> bytes:
    result = subprocess.run(
        args, cwd=cwd, capture_output=True,
        creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
    )
    log.write_bytes(result.stdout + result.stderr)
    if result.returncode:
        raise ValueError("构建或预检失败，当前启动器已保留。详情：" + str(log))
    return result.stdout


def apply_patch(crate: Path, patch: Path, log: Path) -> None:
    try:
        command = ["git", "-c", "core.autocrlf=false", "-c", "core.eol=lf", "apply"]
        run_logged(command + ["--check", str(patch)], crate, log)
        run_logged(command + [str(patch)], crate, log)
    except ValueError as error:
        raise ReviewRequired("本地适配补丁与上游源码冲突，需要合并后重试。详情：" + str(log)) from error


def fingerprint(helper: Path, manifest: dict, source: bytes, license_text: bytes) -> str:
    digest = hashlib.sha256()
    digest.update(MSVC_CRT.encode("ascii") + b"\0")
    for relative in manifest["recipe_files"]:
        digest.update(relative.encode("utf-8") + b"\0")
        digest.update((helper / relative).read_bytes())
        digest.update(b"\0")
    digest.update(source + b"\0" + license_text)
    return digest.hexdigest()


def active_is_current(helper: Path, commit: str, recipe: str) -> bool:
    active = helper / "package-launcher-active.json"
    if not active.is_file():
        return False
    state = json.loads(active.read_text(encoding="utf-8"))
    if state.get("schema_version") != 1 or state.get("upstream_commit") != commit or state.get("recipe_sha256") != recipe:
        return False
    binary = (helper / state["relative_path"]).resolve()
    owner = (helper / "package-launchers").resolve()
    if owner not in binary.parents or not binary.is_file():
        return False
    return hashlib.sha256(binary.read_bytes()).hexdigest() == state["sha256"]


def check_local_source(helper: Path, manifest: dict, stage: Path) -> None:
    current_source = (stage / "baseline" / manifest["imported_module"]).read_bytes()
    if (helper / manifest["vendored_module"]).read_bytes() != current_source:
        raise ReviewRequired("已保存的上游源码与基线不同，请先核对本地改动。")
    if (helper / "cockpit-upstream/README.upstream.md").read_bytes() != (stage / "baseline/README.md").read_bytes():
        raise ReviewRequired("上游 README 副本含有本地改动，请先保留并核对。")
    check = stage / "check-local"
    target = check / manifest["generated_module"]
    target.parent.mkdir(parents=True)
    target.write_bytes(current_source)
    apply_patch(check, helper / manifest["patch"], stage / "check-local-patch.log")
    if target.read_bytes() != (helper / manifest["generated_module"]).read_bytes():
        raise ReviewRequired("生成的启动模块含有补丁之外的本地改动，请先保存到适配补丁。")


def publish(helper: Path, manifest: dict, report: dict, crate: Path, stage: Path,
            binary: Path, source: bytes, license_text: bytes, recipe: str,
            expected: dict[Path, bytes], verification: bytes) -> dict:
    for path, data in expected.items():
        if path.read_bytes() != data:
            raise ReviewRequired("构建期间本地文件发生变化，请保留改动后重新同步。")
    name = report["Latest"][:12] + "-" + recipe[:12]
    runtime = helper / "package-launchers" / name
    if runtime.exists():
        runtime = runtime.with_name(name + "-" + uuid.uuid4().hex[:8])
    runtime.mkdir(parents=True)
    installed = runtime / "codex-instance-helper.exe"
    shutil.copy2(binary, installed)
    for relative in manifest["recipe_files"] + [manifest["generated_module"]]:
        target = runtime / "source" / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(crate / relative, target)
    original = runtime / "source" / manifest["vendored_module"]
    original.parent.mkdir(parents=True, exist_ok=True)
    original.write_bytes(source)
    (original.parent / "README.upstream.md").write_bytes(license_text)
    (runtime / "verification.json").write_bytes(verification)
    state = {
        "schema_version": 1,
        "upstream_commit": report["Latest"],
        "recipe_sha256": recipe,
        "relative_path": installed.relative_to(helper).as_posix(),
        "sha256": hashlib.sha256(installed.read_bytes()).hexdigest(),
        "validated_at": datetime.now(timezone.utc).isoformat(),
    }
    next_manifest = dict(manifest)
    next_manifest["baseline_commit"] = report["Latest"]
    next_manifest["baseline_release"] = report["Release"].removeprefix("release: ")
    changes = {
        helper / manifest["vendored_module"]: source,
        helper / manifest["generated_module"]: (crate / manifest["generated_module"]).read_bytes(),
        helper / "cockpit-upstream/README.upstream.md": license_text,
        helper / "cockpit-upstream.json": (json.dumps(next_manifest, ensure_ascii=False, indent=2) + "\n").encode(),
    }
    active = helper / "package-launcher-active.json"
    if active.exists():
        changes[helper / "package-launcher-previous.json"] = active.read_bytes()
    changes[active] = (json.dumps(state, indent=2) + "\n").encode()
    previous = {path: path.read_bytes() if path.exists() else None for path in changes}
    journal = helper / "package-launcher-update.pending.json"
    entries = [{"path": path.relative_to(helper).as_posix(),
                "old": base64.b64encode(previous[path]).decode() if previous[path] is not None else None,
                "new": base64.b64encode(data).decode()} for path, data in changes.items()]
    atomic_write(journal, json.dumps({"schema_version": 1, "files": entries}).encode())
    try:
        for path, data in changes.items():
            atomic_write(path, data)
    except OSError:
        recover_pending(helper)
        raise
    journal.unlink()
    return {**report, "Status": "updated", "HelperPath": str(installed), "Verification": "passed"}


def update(helper: Path, manifest: dict, report: dict, stage: Path, *, review: dict | None = None) -> dict:
    imported = manifest["imported_module"]
    blocked = [path for path in report["ChangedFiles"] if path != imported]
    if review is not None:
        paths = review.get("reviewed_paths") if isinstance(review, dict) else None
        if (
            not isinstance(paths, dict)
            or review.get("baseline_commit") != report["Baseline"]
            or review.get("upstream_commit") != report["Latest"]
            or paths.keys() != set(blocked)
            or not all(isinstance(reason, str) and reason.strip() for reason in paths.values())
        ):
            raise ReviewRequired("审核记录须对应当前基线和目标，并为每个关联文件填写核对结论。")
        (stage / "review.json").write_text(json.dumps(review, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    elif blocked:
        raise ReviewRequired("注册入口、实例管理或许可文件有变化，请先对照候选完成适配：" + ", ".join(blocked))
    source = (stage / "upstream" / imported).read_bytes()
    license_text = (stage / "upstream/README.md").read_bytes()
    recipe = fingerprint(helper, manifest, source, license_text)
    check_local_source(helper, manifest, stage)
    if active_is_current(helper, report["Latest"], recipe):
        return {**report, "Status": "current", "Verification": "cached"}
    expected_paths = manifest["recipe_files"] + [
        manifest["generated_module"], manifest["vendored_module"],
        "cockpit-upstream/README.upstream.md", "cockpit-upstream.json",
    ]
    expected = {helper / relative: (helper / relative).read_bytes() for relative in expected_paths}
    crate = stage / "build"
    for relative in manifest["recipe_files"]:
        target = crate / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(helper / relative, target)
    generated = crate / manifest["generated_module"]
    generated.parent.mkdir(parents=True, exist_ok=True)
    generated.write_bytes(source)
    apply_patch(crate, crate / manifest["patch"], stage / "apply-patch.log")
    target_dir = stage / "target"
    run_logged(
        ["cargo", "test", "--locked", "--bin", "codex-instance-helper", "--target-dir", str(target_dir)],
        crate, stage / "cargo-test.log",
    )
    run_logged(
        ["cargo", "build", "--locked", "--release", "--config", MSVC_CRT,
         "--bin", "codex-instance-helper", "--target-dir", str(target_dir)],
        crate, stage / "cargo-build.log",
    )
    binary = target_dir / "release/codex-instance-helper.exe"
    verification = run_logged(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
         "-File", str(helper / "test-package-helper.ps1"), "-HelperPath", str(binary)],
        helper, stage / "package-preflight.log",
    )
    validated = json.loads(verification.decode("utf-8-sig"))
    if validated.get("Status") != "passed" or validated.get("NoWindow") is not True:
        raise ValueError("包身份预检结果无效，当前启动器已保留。")
    return publish(helper, manifest, report, crate, stage, binary, source, license_text, recipe, expected, verification)
