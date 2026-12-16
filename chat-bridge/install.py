"""Install the verified Windows release without compiling WebCodex."""
from __future__ import annotations

import concurrent.futures
from contextlib import contextmanager
import hashlib
import json
import msvcrt
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile

import psutil

PROJECT = Path(__file__).resolve().parent.parent
VERSION = "0.5.1"
ARCHIVE = f"webcodex-v{VERSION}-win32-x64.tar.gz"
URL = f"https://github.com/yyjeqhc/webcodex/releases/download/v{VERSION}/{ARCHIVE}"
SIZE = 41_019_768
SHA256 = "9416a60fcbdb55fbad0e9a7ff7a8f97356a2ebef4cf826dc01879d22b917079c"
PREVIOUS_VERSION = "0.5.0"
RELEASES = {VERSION: SHA256, PREVIOUS_VERSION: "59dfd9309ce8bbd830b3354544ee4ff498ff9510ca1c1a7b7fcf4b800fc8c97a"}
PROGRAMS = ("webcodex.exe", "webcodex-server.exe", "webcodex-runner.exe")


def digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def archive_members(archive: tarfile.TarFile):
    for member in archive.getmembers():
        name = PurePosixPath(member.name.replace("\\", "/"))
        if name.is_absolute() or ".." in name.parts or ":" in member.name:
            raise RuntimeError("发布包包含超出安装目录的路径。")
        if not (member.isfile() or member.isdir()):
            raise RuntimeError("发布包包含不支持的链接或设备。")
        yield member


def read_release(runtime: Path, *, verify_hashes: bool = False) -> dict | None:
    try:
        data = json.loads((runtime / "release.json").read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            return None
        version = data.get("version")
        if not isinstance(version, str) or version not in RELEASES or data.get("archive_sha256") != RELEASES[version]:
            return None
        files = data.get("files")
        if not isinstance(files, dict):
            return None
        for name in PROGRAMS:
            component = runtime / name
            expected = files.get(name)
            if not isinstance(expected, str) or not re.fullmatch(r"[0-9a-f]{64}", expected) or not component.is_file():
                return None
            if verify_hashes and digest(component) != expected:
                return None
    except (OSError, ValueError):
        return None
    return data


def installed(runtime: Path) -> bool:
    return read_release(runtime, verify_hashes=True) is not None


@contextmanager
def runtime_lock():
    lock_path = PROJECT / ".runtime" / "chat-bridge" / "runtime.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+b") as stream:
        stream.seek(0)
        try:
            msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError as error:
            raise RuntimeError("WebCodex 运行组件正在更新或启动，请稍后重试。") from error
        yield


def runtime_in_use(runtime: Path) -> bool:
    paths = {str(runtime.resolve() / name).casefold() for name in PROGRAMS}
    for process in psutil.process_iter(("name", "exe")):
        if (process.info["name"] or "").casefold() in PROGRAMS:
            executable = process.info["exe"]
            if not executable or str(Path(executable).resolve()).casefold() in paths:
                return True
    return False


def download(target: Path) -> None:
    if target.is_file() and target.stat().st_size == SIZE and digest(target) == SHA256:
        return
    command = ["curl.exe", "--fail", "--location", "--silent", "--show-error", "--retry", "1"]
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    result = subprocess.run([*command, "--max-time", "150", "--output", str(target), URL],
                            capture_output=True, creationflags=flags)
    if result.returncode == 0 and target.is_file() and target.stat().st_size == SIZE:
        if digest(target) != SHA256:
            raise RuntimeError("WebCodex 发布包校验失败。")
        return
    # Bounded ranges keep downloads usable on a connection with low per-stream throughput.
    chunk_size = 4 * 1024 * 1024
    chunks = [(index, start, min(SIZE - 1, start + chunk_size - 1))
              for index, start in enumerate(range(0, SIZE, chunk_size))]

    def fetch(chunk):
        index, start, end = chunk
        part = target.with_name(target.name + f".part-{index}")
        result = subprocess.run([*command, "--max-time", "150", "--range", f"{start}-{end}",
                                 "--output", str(part), URL], capture_output=True, creationflags=flags)
        if result.returncode or not part.is_file() or part.stat().st_size != end - start + 1:
            raise RuntimeError(f"WebCodex 下载未完成（分段 {index + 1}）。")
        return part

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        parts = list(pool.map(fetch, chunks))
    with target.open("wb") as output:
        for part in parts:
            with part.open("rb") as source:
                shutil.copyfileobj(source, output)
    if digest(target) != SHA256:
        raise RuntimeError("WebCodex 发布包校验失败。")
    for part in parts:
        part.unlink()


def install(vendor: Path, downloads: Path) -> dict:
    runtime = vendor / "runtime"
    previous = vendor / f".install-backup-{PREVIOUS_VERSION}"
    target = downloads / ARCHIVE
    vendor.mkdir(parents=True, exist_ok=True)
    if not runtime.exists() and previous.exists():
        saved = read_release(previous, verify_hashes=True)
        if not saved or saved["version"] != PREVIOUS_VERSION:
            raise RuntimeError(f"WebCodex 备份目录校验失败：{previous}")
        previous.rename(runtime)
    current = read_release(runtime, verify_hashes=True)
    receipt = {"status": "installed", "version": VERSION, "runtime": str(runtime)}
    if current and current["version"] == VERSION:
        return receipt
    if runtime.exists() and current is None:
        raise RuntimeError("已有 WebCodex 运行目录需要核对，未覆盖现有文件。")
    if runtime_in_use(runtime):
        raise RuntimeError("请先停止此安装目录的 WebCodex 服务再更新。")
    downloads.mkdir(parents=True, exist_ok=True)
    download(target)
    staging = Path(tempfile.mkdtemp(prefix=".install-stage-", dir=vendor))
    backup = None
    try:
        with tarfile.open(target, "r:gz") as archive:
            archive.extractall(staging, members=list(archive_members(archive)), filter="data")
        candidates = list(staging.rglob("webcodex.exe"))
        if len(candidates) != 1:
            raise RuntimeError("发布包的运行目录不明确。")
        payload = candidates[0].parent
        if not all((payload / name).is_file() for name in PROGRAMS):
            raise RuntimeError("WebCodex 发布包缺少运行组件。")
        for name in PROGRAMS:
            result = subprocess.run([str(payload / name), "--version"],
                                    capture_output=True, text=True, timeout=15,
                                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            if result.returncode or VERSION not in result.stdout.split():
                raise RuntimeError(f"{name} 版本验证失败。")
        manifest = {"version": VERSION, "source": URL, "archive_sha256": SHA256,
                    "files": {name: digest(payload / name) for name in PROGRAMS}}
        (payload / "release.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
        if runtime_in_use(runtime):
            raise RuntimeError("WebCodex 已启动，请停止服务后重试。")
        if current:
            backup = previous
            if backup.exists():
                raise RuntimeError(f"已有备份目录 {backup}，请先保留到其他位置。")
            runtime.rename(backup)
        try:
            payload.rename(runtime)
        except (OSError, KeyboardInterrupt):
            if backup is not None and not runtime.exists():
                backup.rename(runtime)
            raise
    finally:
        if staging.resolve().parent != vendor.resolve() or not staging.name.startswith(".install-"):
            raise RuntimeError("安装临时目录不在预期位置。")
        if staging.exists():
            shutil.rmtree(staging)
    target.unlink()
    if backup is not None:
        receipt["backup"] = str(backup)
    return receipt


def main() -> None:
    if os.name != "nt" or os.environ.get("PROCESSOR_ARCHITECTURE", "").upper() != "AMD64":
        raise RuntimeError("当前安装包适用于 Windows x64。")
    with runtime_lock():
        receipt = install(PROJECT / "third_party" / "webcodex", PROJECT / ".runtime" / "chat-bridge" / "downloads")
    print(json.dumps(receipt))


if __name__ == "__main__":
    main()
