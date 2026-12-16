"""Compare Cockpit launch sources without changing its checkout or live launcher."""
from __future__ import annotations

import argparse
import fnmatch
import json
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from cockpit_update import ReviewRequired, recover_pending, update, update_guard

HELPER_ROOT = Path(__file__).resolve().parent
PROJECT_ROOT = HELPER_ROOT.parent
MANIFEST_PATH = HELPER_ROOT / "cockpit-upstream.json"


def git(repo: Path, *args: str) -> bytes:
    result = subprocess.run(
        ["git", "-C", str(repo), *args], capture_output=True, check=False
    )
    if result.returncode:
        raise ValueError(result.stderr.decode("utf-8", errors="replace").strip() or "Git command failed.")
    return result.stdout


def inspect(repo: Path, manifest: dict, target: str) -> dict:
    baseline = git(repo, "rev-parse", "--verify", manifest["baseline_commit"] + "^{commit}").decode().strip()
    latest = git(repo, "rev-parse", "--verify", target + "^{commit}").decode().strip()
    paths = manifest["tracked_paths"]
    changed = git(repo, "diff", "--name-only", baseline, latest, "--", *paths).decode("utf-8").splitlines()
    return {
        "Status": "needs_review" if changed else "current",
        "Baseline": baseline,
        "Latest": latest,
        "Release": git(repo, "show", "-s", "--format=%s", latest).decode("utf-8").strip(),
        "ChangedFiles": changed,
        "BaselineAdvanceAvailable": baseline != latest,
    }


def prepare(repo: Path, project: Path, manifest: dict, report: dict, output: Path) -> Path:
    owner = (project / ".runtime" / "cockpit-sync").resolve()
    output = output.resolve()
    if output == owner or owner not in output.parents:
        raise ValueError("Update staging must stay inside .runtime/cockpit-sync.")
    output.mkdir(parents=True, exist_ok=False)
    revisions = {"baseline": report["Baseline"], "upstream": report["Latest"]}
    for name, revision in revisions.items():
        files = git(repo, "ls-tree", "-r", "--name-only", revision).decode("utf-8").splitlines()
        for relative in files:
            if not any(fnmatch.fnmatchcase(relative, pattern) for pattern in manifest["tracked_paths"]):
                continue
            target = output / name / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(git(repo, "show", revision + ":" + relative))
    for relative in manifest["local_files"]:
        source = project / relative
        if not source.is_file():
            raise ValueError("Local launch component is missing: " + relative)
        target = output / "local" / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(source.read_bytes())
    diff = git(repo, "diff", report["Baseline"], report["Latest"], "--", *manifest["tracked_paths"])
    (output / "upstream.diff").write_bytes(diff)
    (output / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    (output / "README.md").write_text(
        "# Cockpit 启动机制更新候选\n\n"
        "baseline 保存已接入版本，upstream 保存目标版本，local 保存本地适配。"
        "对照 upstream.diff 合并启动逻辑，保留本地请求格式、清单路径校验、"
        "严格网络候选的 Job 支持及助手实例目录。\n\n"
        "使用 --update 可应用本地适配补丁、编译、测试并启用版本化启动助手。"
        "涉及注册入口、实例管理或许可的变化需要先合并适配。"
        "预检不会替代实际窗口启动验收。\n",
        encoding="utf-8",
    )
    return output


def run(args) -> int:
    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    repo = PROJECT_ROOT / "cockpit-source"
    remote = git(repo, "remote", "get-url", "origin").decode().strip().rstrip("/")
    if remote != manifest["repository"].rstrip("/"):
        raise ValueError("Cockpit source origin does not match the pinned repository.")
    target = "FETCH_HEAD"
    if args.tag:
        tag_ref = "refs/tags/" + args.tag
        git(repo, "check-ref-format", tag_ref)
        if args.offline:
            target = tag_ref
    if not args.offline:
        git(repo, "fetch", "--no-tags", "origin", tag_ref if args.tag else "HEAD")
    report = inspect(repo, manifest, target)
    if args.tag:
        report["Release"] = args.tag
    if args.prepare or args.update:
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
        output = PROJECT_ROOT / ".runtime" / "cockpit-sync" / (stamp + "-" + report["Latest"][:12])
        report["CandidateDir"] = str(prepare(repo, PROJECT_ROOT, manifest, report, output))
        if args.update:
            try:
                review = json.loads(args.review.read_text(encoding="utf-8")) if args.review else None
                report = update(HELPER_ROOT, manifest, report, output, review=review)
            except ReviewRequired as error:
                report.update(Status="needs_review", Message=str(error))
                print(json.dumps(report, ensure_ascii=False, indent=2))
                return 3
    print(json.dumps(report, ensure_ascii=False, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="检查、准备或同步 Cockpit 多实例包启动模块。")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--prepare", action="store_true", help="将上游差异和源码快照保存为更新候选")
    mode.add_argument("--update", action="store_true", help="应用补丁、构建、预检并启用源码更新")
    parser.add_argument("--offline", action="store_true", help="比较本地 FETCH_HEAD，省略网络获取")
    parser.add_argument("--tag", help="比较上游发布标签，与 --offline 一同使用时读取本地标签")
    parser.add_argument("--review", type=Path, help="使用绑定基线及目标提交的逐文件审核记录")
    args = parser.parse_args()
    if args.review and not args.update:
        parser.error("--review requires --update")
    if args.update:
        with update_guard(HELPER_ROOT):
            recover_pending(HELPER_ROOT)
            return run(args)
    if (HELPER_ROOT / "package-launcher-update.pending.json").exists():
        raise ReviewRequired("上次源码更新中断，请先执行 --update 恢复更新状态。")
    return run(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ReviewRequired as error:
        print(json.dumps({"Status": "needs_review", "Message": str(error)}, ensure_ascii=False))
        sys.exit(3)
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(json.dumps({"Status": "failed", "Message": str(error)}, ensure_ascii=False))
        sys.exit(1)
