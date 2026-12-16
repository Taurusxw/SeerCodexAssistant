"""Copy the primary Codex settings into Codex1 before the assistant starts it."""

from __future__ import annotations

import argparse
from collections.abc import Mapping, MutableMapping
from contextlib import contextmanager
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
from uuid import uuid4

import tomlkit


SETTINGS = (
    "AGENTS.md", "AGENTS.override.md", "hooks.json", "keybindings.json",
    "requirements.toml",
)
SHARED_DIRS = ("skills", "rules", "vendor_imports/skills")
NODE_BINDINGS = (
    "CODEX_CLI_PATH", "CODEX_HOME", "NODE_REPL_TRUSTED_CODE_PATHS",
    "NODE_REPL_TRUSTED_SERVICES", "SKY_CUA_NATIVE_PIPE",
    "SKY_CUA_NATIVE_PIPE_DIRECTORY",
)
TRUST_KEYS = ("trusted_hash", "trusted_content_hash")
LOCAL_MARKETS = {
    "openai-bundled", "openai-primary-runtime", "openai-curated", "openai-api-curated",
}
CREDENTIAL_KEYS = {
    "api_key", "access_token", "refresh_token", "bearer_token",
    "experimental_bearer_token", "client_secret", "password", "http_headers",
}
CREDENTIAL_ENV = re.compile(r"(?:^|_)(?:API_KEY|TOKEN|PASSWORD|SECRET|CREDENTIALS?)(?:_|$)")
IDENTIFIER = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*\Z")


class SyncError(ValueError):
    pass


@contextmanager
def step(action, relative):
    try:
        yield
    except (OSError, ValueError, KeyError, TypeError, AttributeError, tomlkit.exceptions.ParseError,
            subprocess.SubprocessError) as exc:
        line = getattr(exc, "lineno", None) or getattr(exc, "line", None)
        location = f"（第 {line} 行）" if isinstance(line, int) else ""
        raise SyncError(f"{action} {Path(relative).as_posix()}{location} 失败（{type(exc).__name__}）") from exc


def preserve_credentials(config: MutableMapping, local: Mapping, in_env: bool = False) -> None:
    for key in list(config.keys() | local.keys()):
        if key in CREDENTIAL_KEYS or (in_env and CREDENTIAL_ENV.search(key.upper())):
            if key in local:
                config[key] = local[key]
            else:
                config.pop(key, None)
        elif isinstance(config.get(key), MutableMapping):
            local_value = local.get(key)
            preserve_credentials(
                config[key], local_value if isinstance(local_value, Mapping) else {}, key == "env",
            )


def project_hook_state(config: MutableMapping, local: Mapping, primary: Path, profile: Path) -> None:
    hooks = config.get("hooks", {})
    state = {}
    for key, decision in local.get("hooks", {}).get("state", {}).items():
        trust = {field: decision[field] for field in TRUST_KEYS if field in decision}
        if trust:
            state[key] = trust
    for key, decision in hooks.get("state", {}).items():
        if "enabled" not in decision:
            continue
        if key.replace("/", "\\").casefold().startswith(str(primary).casefold() + "\\"):
            key = str(profile) + key[len(str(primary)):].replace("/", "\\")
        state.setdefault(key, {})["enabled"] = decision["enabled"]
    if state:
        config.setdefault("hooks", {})["state"] = state
    elif "state" in hooks:
        del hooks["state"]
        if not hooks:
            del config["hooks"]


def project_config(source: bytes, previous: bytes | None, primary: Path, profile: Path) -> bytes:
    config = tomlkit.parse(source.decode("utf-8-sig"))
    local = tomllib.loads(previous.decode("utf-8-sig")) if previous is not None else {}
    preserve_credentials(config, local)
    # Sandbox isolation is an instance decision, independent of shared preferences.
    if "sandbox" in local.get("windows", {}):
        config.setdefault("windows", {})["sandbox"] = local["windows"]["sandbox"]
    project_hook_state(config, local, primary, profile)

    for key, target in (("sqlite_home", profile), ("log_dir", profile / "log")):
        if key in config:
            config[key] = str(target)

    servers = config.get("mcp_servers", {})
    node = servers.get("node_repl")
    local_node = local.get("mcp_servers", {}).get("node_repl", {})
    if node is not None:
        env = node.get("env", {})
        if not local_node and any(key in env for key in NODE_BINDINGS):
            # The desktop provisions its native helper when this profile first opens.
            del servers["node_repl"]
        elif local_node:
            if "command" in local_node:
                node["command"] = local_node["command"]
            local_env = local_node.get("env", {})
            for key in NODE_BINDINGS:
                if key in local_env:
                    node.setdefault("env", {})[key] = local_env[key]
                elif key in env:
                    del env[key]
    return config.as_string().encode("utf-8")


def safe_path(profile: Path, relative: Path | str) -> Path:
    path = profile / relative
    resolved = path.resolve()
    if resolved == profile or not resolved.is_relative_to(profile):
        raise ValueError(f"Profile path escapes its directory: {relative}")
    return path


def original_path(profile: Path, relative: Path | str) -> Path:
    return safe_path(profile, Path("assistant-instance/config-sync-original") / relative)


def target_file(primary: Path, profile: Path, relative: Path | str) -> Path:
    path = profile / relative
    if path.is_symlink() and path.parent.resolve().is_relative_to(profile):
        if path.resolve() == (primary / relative).resolve():
            return path
    return safe_path(profile, relative)


def read_file(path: Path) -> bytes | None:
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None


def write_atomic(path: Path, data: bytes, *, compare: bool = False, previous: bytes | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    file = tempfile.NamedTemporaryFile(dir=path.parent, prefix=".config-sync-", delete=False)
    pending = Path(file.name)
    try:
        with file:
            file.write(data)
        if compare and read_file(path) != previous:
            raise OSError(f"Profile file changed during sync: {path.name}")
        pending.replace(path)
    finally:
        pending.unlink(missing_ok=True)


def sync_file(primary: Path, profile: Path, relative: Path | str, data: bytes | None, previous: bytes | None) -> bool:
    target = target_file(primary, profile, relative)
    if data == previous and not target.is_symlink():
        return False
    if previous is not None:
        backup = original_path(profile, relative)
        if not backup.exists():
            write_atomic(backup, previous)
    if data is None:
        if read_file(target) != previous:
            raise OSError(f"Profile file changed during sync: {relative}")
        target.unlink()
    else:
        write_atomic(target, data, compare=True, previous=previous)
    return True


def settings_files(home: Path) -> set[Path]:
    return {Path(name) for name in SETTINGS}.union(
        p.relative_to(home)
        for pattern in ("*.config.toml", "agents/*.toml", "prompts/*.md")
        for p in home.glob(pattern)
        if p.is_file()
    )


def ensure_shared_directory(primary: Path, profile: Path, relative: str, undo: list) -> bool:
    source = primary / relative
    if not source.is_dir():
        return False
    target = profile / relative
    if target.resolve() == source.resolve():
        return False
    target = safe_path(profile, relative)
    target.parent.mkdir(parents=True, exist_ok=True)
    backup = None
    if target.exists():
        backup = original_path(profile, relative)
        if backup.exists():
            backup = original_path(profile, relative + "-" + uuid4().hex)
        backup.parent.mkdir(parents=True, exist_ok=True)
        target.rename(backup)
    try:
        subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
             "$ErrorActionPreference='Stop'; $null = New-Item -ItemType Junction "
             "-Path $env:SEER_SYNC_TARGET -Target $env:SEER_SYNC_SOURCE"],
            env={**os.environ, "SEER_SYNC_TARGET": str(target), "SEER_SYNC_SOURCE": str(source)},
            creationflags=subprocess.CREATE_NO_WINDOW, check=True, capture_output=True,
        )
    except BaseException:
        if target.is_junction() and target.resolve() == source.resolve():
            target.rmdir()
        if backup is not None and not target.exists():
            backup.rename(target)
        raise
    parent_id = target.parent.stat().st_ino
    def restore():
        if (not target.parent.resolve().is_relative_to(profile) or target.parent.stat().st_ino != parent_id
                or not target.is_junction() or target.resolve() != source.resolve()):
            raise OSError("Shared directory changed")
        if backup is not None:
            safe_path(profile, backup.relative_to(profile))
        target.rmdir()
        if backup is not None:
            backup.rename(target)
    undo.append((relative, restore))
    return True


def sync_installed_plugins(primary: Path, profile: Path, config: Mapping, undo: list) -> list[str]:
    installed = []
    for plugin, policy in config.get("plugins", {}).items():
        name, _, market = plugin.partition("@")
        if not policy.get("enabled") or market not in LOCAL_MARKETS or not IDENTIFIER.fullmatch(name):
            continue
        relative = Path("plugins/cache") / market / name
        for version in (primary / relative).glob("*"):
            if version.name == "latest" or not IDENTIFIER.fullmatch(version.name):
                continue
            if not version.resolve().is_relative_to(primary / relative):
                continue
            manifests = (".codex-plugin/plugin.json", "plugin.json")
            if not any((version / file).is_file() for file in manifests):
                continue
            with step("安装插件", relative / version.name):
                target = safe_path(profile, relative / version.name)
                if target.exists():
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                stage = target.with_name(".config-sync-" + uuid4().hex)
                try:
                    shutil.copytree(version, stage)
                    identity = stage.stat().st_ino
                    stage.rename(target)
                finally:
                    if stage.is_dir() and stage.resolve().is_relative_to(profile):
                        shutil.rmtree(stage)
                def restore(path=target, inode=identity):
                    if safe_path(profile, path.relative_to(profile)).stat().st_ino != inode or path.resolve() != path:
                        raise OSError("Plugin directory changed")
                    # Keep the removed cache in the instance backup, including any later edits.
                    backup = original_path(profile, Path("rollback-plugins") / uuid4().hex / path.name)
                    backup.parent.mkdir(parents=True, exist_ok=True)
                    path.rename(backup)
                undo.append(((relative / version.name).as_posix(), restore))
            installed.append(plugin)
    return installed


@dataclass
class FileChange:
    relative: Path
    target: Path
    previous: bytes | None
    link: Path | None
    expected: bytes | None

    def restore(self, primary, profile, parent_id):
        target_file(primary, profile, self.relative)
        if (not self.target.parent.resolve().is_relative_to(profile)
                or self.target.parent.stat().st_ino != parent_id or self.target.is_symlink()
                or read_file(self.target) != self.expected):
            raise OSError("File changed after sync")
        if self.link is not None:
            stage = self.target.with_name(".config-sync-" + uuid4().hex)
            try:
                stage.symlink_to(self.link)
                stage.replace(self.target)
            finally:
                stage.unlink(missing_ok=True)
        elif self.previous is None:
            self.target.unlink()
        else:
            write_atomic(self.target, self.previous, compare=True, previous=self.expected)


def plan_file(primary, profile, relative, source):
    with step("校验", relative):
        target = target_file(primary, profile, relative)
        link = target.readlink() if target.is_symlink() else None
        previous = read_file(target)
        expected = source
        if source is not None:
            if relative.name == "config.toml" or relative.name.endswith(".config.toml"):
                expected = project_config(source, None if link is not None else previous, primary, profile)
                tomllib.loads(expected.decode("utf-8"))
            elif relative.suffix == ".toml":
                tomllib.loads(source.decode("utf-8-sig"))
            elif relative.suffix == ".json":
                json.loads(source)
        return FileChange(relative, target, previous, link, expected)


@contextmanager
def sync_lock(profile):
    import msvcrt
    path = safe_path(profile, "assistant-instance/config-sync.lock")
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+b") as stream:
        stream.seek(0)
        try:
            msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError as exc:
            raise SyncError("此实例已有配置同步正在进行，请稍后启动。") from exc
        try:
            yield
        finally:
            stream.seek(0)
            msvcrt.locking(stream.fileno(), msvcrt.LK_UNLCK, 1)


def sync_profile(primary: Path, profile: Path, source: bytes, settings: Mapping) -> list[str]:
    with sync_lock(profile):
        main_file = plan_file(primary, profile, Path("config.toml"), source)
        files = [plan_file(primary, profile, name, settings.get(name))
                 for name in sorted(settings.keys() | settings_files(profile))]
        return apply_settings(primary, profile, files, main_file)


def apply_settings(primary, profile, files, main_file):
    changed, undo = [], []
    projected = tomllib.loads(main_file.expected.decode("utf-8"))
    try:
        for name in SHARED_DIRS:
            with step("同步共享目录", name):
                if ensure_shared_directory(primary, profile, name, undo):
                    changed.append(name)
        changed.extend(sync_installed_plugins(primary, profile, projected, undo))
        for item in [*files, main_file]:
            with step("写入", item.relative):
                path = target_file(primary, profile, item.relative)
                link = path.readlink() if path.is_symlink() else None
                if link != item.link or read_file(path) != item.previous:
                    raise OSError("File changed during sync")
                if sync_file(primary, profile, item.relative, item.expected, item.previous):
                    parent_id = item.target.parent.stat().st_ino
                    undo.append((item.relative.as_posix(), lambda file=item, parent=parent_id:
                                 file.restore(primary, profile, parent)))
                    changed.append(item.relative.as_posix())
    except Exception as exc:
        conflicts = []
        for name, restore in reversed(undo):
            try:
                restore()
            except (OSError, ValueError):
                conflicts.append(name)
        if conflicts:
            raise SyncError(f"{exc}。以下项目未能恢复，请核对：{'、'.join(conflicts)}") from exc
        if undo:
            raise SyncError(f"{exc}。本轮已更改的配置已恢复。") from exc
        raise
    return changed


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", type=Path, required=True)
    args = parser.parse_args()
    try:
        user_dir = Path(os.environ["USERPROFILE"]).resolve(strict=True)
        primary = (user_dir / ".codex").resolve(strict=True)
        profile = args.profile.resolve(strict=True)
        if (profile != user_dir / ".codex1" or profile != args.profile
                or primary.is_relative_to(profile) or profile.is_relative_to(primary)):
            raise ValueError("The source and target must be separate Codex and Codex1 profiles.")
        identity = safe_path(profile, "assistant-instance/instance.json")
        instance = json.loads(identity.read_text(encoding="utf-8-sig"))
        if instance.get("schema_version") != 1 or Path(instance.get("profile_dir", "")) != profile:
            raise ValueError("Codex1 is not initialized for this profile.")
        with step("读取", "config.toml"):
            source = (primary / "config.toml").read_bytes()
        settings = {}
        for relative in settings_files(primary):
            with step("读取", relative):
                settings[relative] = read_file(primary / relative)
        changes = sync_profile(primary, profile, source, settings)
    except SyncError as exc:
        print(json.dumps({"error": str(exc)}, ensure_ascii=True))
        sys.exit(1)
    except (OSError, ValueError, tomlkit.exceptions.ParseError, subprocess.SubprocessError) as exc:
        print(json.dumps({"error": f"读取实例目录或标识失败（{type(exc).__name__}）"}, ensure_ascii=True))
        sys.exit(1)
    print(json.dumps({"changes": changes}, ensure_ascii=True))


if __name__ == "__main__":
    main()
