"""Build the local account picker against the pinned Cockpit implementation."""

import ctypes
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[1]
# cockpit-core 1.6.2 shares these modules with the desktop crate even with
# default features disabled. Keep their revision identical to the account store.
SOURCE_PATHS = (
    "Cargo.toml", "Cargo.lock", "crates", "vendor", "src-tauri/Cargo.toml", "src/locales",
    "src-tauri/src/modules/process_timeout.rs", "src-tauri/src/modules/vscode_inject.rs",
    "src-tauri/src/modules/vscode_paths.rs",
)


def cockpit_revision() -> str:
    manifest = Path(__file__).with_name("cockpit-upstream.json")
    revision = json.loads(manifest.read_text(encoding="utf-8"))["baseline_commit"]
    if not isinstance(revision, str) or not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("Invalid Cockpit source revision.")
    return revision


def compiler_flags() -> str:
    # CMake sometimes uses an 8.3 alias when compiling the dependencies.
    get_short_path = ctypes.windll.kernel32.GetShortPathNameW
    paths = {str(Path.home()), str(ROOT)}
    for value in tuple(paths):
        destination = ctypes.create_unicode_buffer(32768)
        size = get_short_path(value, destination, len(destination))
        if 0 < size < len(destination):
            paths.add(destination.value)
    flags = ["/experimental:deterministic"]
    flags.extend(f"/pathmap:{path}=\\build\\source" for path in sorted(paths, key=len, reverse=True))
    return subprocess.list2cmdline(flags)


def build() -> Path:
    work = ROOT / ".runtime" / "cockpit-account-build"
    revision = cockpit_revision()
    checkout = work / revision
    ready = checkout / ".seer-source-ready"
    work.mkdir(parents=True, exist_ok=True)
    if not ready.is_file() or not all((checkout / name).exists() for name in SOURCE_PATHS):
        with TemporaryDirectory(dir=work) as temporary:
            archive = Path(temporary) / "source.zip"
            subprocess.run(
                ["git", "-C", str(ROOT / "cockpit-source"), "-c", "gc.auto=0", "archive",
                 "--format=zip", f"--output={archive}", revision, *SOURCE_PATHS],
                check=True,
            )
            with ZipFile(archive) as source:
                source.extractall(checkout)
        # Cargo validates the desktop member manifest while building cockpit-core.
        desktop = checkout / "src-tauri" / "src"
        desktop.mkdir(parents=True, exist_ok=True)
        (desktop / "lib.rs").write_text("", encoding="utf-8")
        ready.touch()

    core = checkout / "crates" / "cockpit-core" / "src"
    module = core / "modules" / "codex_account.rs"
    include = '\ninclude!("seer_profile_accounts.rs");\n'
    if include.strip() not in module.read_text(encoding="utf-8"):
        with module.open("a", encoding="utf-8") as stream:
            stream.write(include)
    (core / "bin").mkdir(exist_ok=True)
    shutil.copyfile(ROOT / "standalone-helper" / "cockpit-profile-accounts.rs",
                    core / "modules" / "seer_profile_accounts.rs")
    shutil.copyfile(ROOT / "standalone-helper" / "cockpit-profile-accounts-main.rs",
                    core / "bin" / "seer-cockpit-accounts.rs")
    flags = [f"--remap-path-prefix={Path.home()}=/build/user",
             f"--remap-path-prefix={ROOT}=/build/workspace", "-C", "strip=symbols"]
    target = work / "target"
    env = dict(os.environ, CARGO_ENCODED_RUSTFLAGS="\x1f".join(flags))
    native_flags = compiler_flags()
    env["CFLAGS"] = (env.get("CFLAGS", "") + " " + native_flags).strip()
    env["CXXFLAGS"] = (env.get("CXXFLAGS", "") + " " + native_flags).strip()
    subprocess.run(
        ["cargo", "build", "--locked", "--profile", "ci", "-p", "cockpit-core",
         "--no-default-features", "--bin", "seer-cockpit-accounts", "--target-dir", str(target)],
        cwd=checkout, env=env, check=True,
    )
    return target / "ci" / "seer-cockpit-accounts.exe"


if __name__ == "__main__":
    print(build())
