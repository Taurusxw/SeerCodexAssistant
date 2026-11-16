"""Copy the primary Codex settings into Codex1 before the assistant starts it."""

from __future__ import annotations

import argparse
from collections.abc import Mapping, MutableMapping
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


def ensure_shared_directory(primary: Path, profile: Path, relative: str) -> bool:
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
        if backup is not None and not target.exists():
            backup.rename(target)
        raise
    return True


def sync_installed_plugins(primary: Path, profile: Path, config: Mapping) -> list[str]:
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
            target = safe_path(profile, relative / version.name)
            if target.exists():
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            stage = target.with_name(".config-sync-" + uuid4().hex)
            try:
                shutil.copytree(version, stage)
                stage.rename(target)
            finally:
                if stage.is_dir() and stage.resolve().is_relative_to(profile):
                    shutil.rmtree(stage)
            installed.append(plugin)
    return installed


def sync_profile(primary: Path, profile: Path, source: bytes, settings: Mapping) -> list[str]:
    target = target_file(primary, profile, "config.toml")
    previous = read_file(target)
    local = None if target.resolve() == (primary / "config.toml").resolve() else previous
    data = project_config(source, local, primary, profile)
    projected = tomllib.loads(data.decode("utf-8"))
    changed = [name for name in SHARED_DIRS if ensure_shared_directory(primary, profile, name)]
    for relative in sorted(settings.keys() | settings_files(profile)):
        target = target_file(primary, profile, relative)
        previous_file = read_file(target)
        expected = settings.get(relative)
        if expected is not None and relative.name.endswith(".config.toml"):
            local = None if target.resolve() == (primary / relative).resolve() else previous_file
            expected = project_config(expected, local, primary, profile)
        if sync_file(primary, profile, relative, expected, previous_file):
            changed.append(relative.as_posix())
    changed.extend(sync_installed_plugins(primary, profile, projected))
    if sync_file(primary, profile, "config.toml", data, previous):
        changed.append("config.toml")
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
        source = (primary / "config.toml").read_bytes()
        settings = {relative: read_file(primary / relative) for relative in settings_files(primary)}
        changes = sync_profile(primary, profile, source, settings)
    except (OSError, ValueError, tomlkit.exceptions.ParseError, subprocess.SubprocessError) as exc:
        print(type(exc).__name__)
        sys.exit(1)
    print(json.dumps({"changes": changes}, ensure_ascii=True))


if __name__ == "__main__":
    main()
