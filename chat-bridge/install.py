"""Install the verified Windows release without compiling WebCodex."""
from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
import tempfile

PROJECT = Path(__file__).resolve().parent.parent
VERSION = "0.5.0"
ARCHIVE = f"webcodex-v{VERSION}-win32-x64.tar.gz"
URL = f"https://github.com/yyjeqhc/webcodex/releases/download/v{VERSION}/{ARCHIVE}"
SIZE = 40_624_440
SHA256 = "59dfd9309ce8bbd830b3354544ee4ff498ff9510ca1c1a7b7fcf4b800fc8c97a"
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


def installed(runtime: Path) -> bool:
    manifest = runtime / "release.json"
    if not manifest.exists():
        return False
    data = json.loads(manifest.read_text(encoding="utf-8"))
    return (
        data.get("version") == VERSION
        and data.get("archive_sha256") == SHA256
        and all((runtime / name).is_file() and digest(runtime / name) == data.get("files", {}).get(name)
                for name in PROGRAMS)
    )


def download(target: Path) -> None:
    if target.is_file() and target.stat().st_size == SIZE and digest(target) == SHA256:
        return
    # Bounded ranges keep downloads usable on a connection with low per-stream throughput.
    chunk_size = 4 * 1024 * 1024
    chunks = [(index, start, min(SIZE - 1, start + chunk_size - 1))
              for index, start in enumerate(range(0, SIZE, chunk_size))]

    def fetch(chunk):
        index, start, end = chunk
        part = target.with_name(target.name + f".part-{index}")
        command = ["curl.exe", "--fail", "--location", "--silent", "--show-error",
                   "--retry", "1", "--max-time", "150", "--range", f"{start}-{end}",
                   "--output", str(part), URL]
        result = subprocess.run(command, capture_output=True, text=True,
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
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


def main() -> None:
    if os.name != "nt" or os.environ.get("PROCESSOR_ARCHITECTURE", "").upper() != "AMD64":
        raise RuntimeError("当前安装包适用于 Windows x64。")
    vendor = PROJECT / "third_party" / "webcodex"
    runtime = vendor / "runtime"
    downloads = PROJECT / ".runtime" / "chat-bridge" / "downloads"
    target = downloads / ARCHIVE
    vendor.mkdir(parents=True, exist_ok=True)
    if installed(runtime):
        if target.is_file() and digest(target) == SHA256:
            target.unlink()
        print(json.dumps({"status": "installed", "version": VERSION, "runtime": str(runtime)}))
        return
    if runtime.exists():
        raise RuntimeError("已有 WebCodex 运行目录需要核对，未覆盖现有文件。")
    downloads.mkdir(parents=True, exist_ok=True)
    download(target)
    staging = Path(tempfile.mkdtemp(prefix=".install-", dir=vendor))
    try:
        with tarfile.open(target, "r:gz") as archive:
            archive.extractall(staging, members=list(archive_members(archive)), filter="data")
        candidates = list(staging.rglob("webcodex.exe"))
        if len(candidates) != 1:
            raise RuntimeError("发布包的运行目录不明确。")
        payload = candidates[0].parent
        if not all((payload / name).is_file() for name in PROGRAMS):
            raise RuntimeError("WebCodex 发布包缺少运行组件。")
        result = subprocess.run([str(payload / "webcodex.exe"), "--version"],
                                capture_output=True, text=True, timeout=15,
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        if result.returncode or VERSION not in result.stdout:
            raise RuntimeError("WebCodex 版本验证失败。")
        manifest = {"version": VERSION, "source": URL, "archive_sha256": SHA256,
                    "files": {name: digest(payload / name) for name in PROGRAMS}}
        (payload / "release.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
        payload.rename(runtime)
    finally:
        if staging.resolve().parent != vendor.resolve() or not staging.name.startswith(".install-"):
            raise RuntimeError("安装临时目录不在预期位置。")
        if staging.exists():
            shutil.rmtree(staging)
    target.unlink()
    print(json.dumps({"status": "installed", "version": VERSION, "runtime": str(runtime)}))


if __name__ == "__main__":
    main()
