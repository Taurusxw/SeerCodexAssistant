"""Read only the network and profile contract of one assistant backend tree."""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import time
from urllib.parse import urlsplit

import psutil


CONTRACT = "2026-11-02.1"


def same_path(left: str, right: str) -> bool:
    return os.path.normcase(os.path.abspath(left)) == os.path.normcase(os.path.abspath(right))


def verify_desktop_cli_copy(executable: str, bundled: str, root_created: float, previous: str) -> str:
    """Older Desktop builds run a byte-for-byte copy from their versioned CLI cache."""
    try:
        image = Path(executable).resolve(strict=True)
        cache = Path(os.environ["LOCALAPPDATA"]) / "OpenAI" / "Codex" / "bin"
        if (image.parent.parent != cache.resolve(strict=True) or not re.fullmatch(r"[0-9a-f]{16}", image.parent.name)
                or image.name.casefold() != "codex.exe"):
            return ""
        source = Path(bundled)
        stats = [path.stat() for path in (source, image)]
        if stats[0].st_size != stats[1].st_size:
            return ""
        # The run-state reader can reuse this comparison only for the same desktop
        # lifetime, paths and file identities. Keep the proof in its runspace.
        ids = [(s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns) for s in stats]
        proof = hashlib.sha256(repr((root_created, str(source), str(image), ids)).encode()).hexdigest()
        if proof == previous:
            return proof
        with source.open("rb") as original, image.open("rb") as candidate:
            same = hashlib.file_digest(original, "sha256").digest() == hashlib.file_digest(candidate, "sha256").digest()
        return proof if same else ""
    except (KeyError, OSError, RuntimeError):
        return ""


def has_legacy_plugin_sandbox(process: psutil.Process, launch_cli: str, profile: str,
                              cli: str, namespace: str) -> bool:
    """Check an already-running filtered plugin against the profile-built adapter."""
    try:
        wrapper = process.parent()
        if (not launch_cli or wrapper is None or not same_path(wrapper.exe(), launch_cli)
                or wrapper.create_time() > process.create_time() or 'app-server' not in wrapper.cmdline()):
            return False
        wrapper_env = {key.upper(): value for key, value in wrapper.environ().items()}
        wrapper_profile = wrapper_env.get('CODEX_HOME')
        if ('CODEX_ASSISTANT_REAL_CLI' in wrapper_env or not wrapper_profile
                or not same_path(wrapper_profile, profile)):
            return False
        profile_path = Path(profile).resolve(strict=True)
        executable = Path(cli).resolve(strict=True)
        adapter = executable.parent.parent
        if adapter.parent != profile_path / 'adapters':
            return False
        manifest = json.loads((adapter / 'adapter.json').read_text(encoding='utf-8-sig'))
        return (manifest['schema'] == 1 and manifest['sandbox_namespace'] == namespace
                and Path(manifest['sandbox_profile']).resolve(strict=True) == profile_path
                and Path(manifest['cli_path']).resolve(strict=True) == executable)
    except (KeyError, TypeError, ValueError, OSError, psutil.Error):
        return False


def inspect_backend(root_pid: int, profile: str, port: int, timezone: str, copy_proof: str = "") -> dict:
    result = {"Status": "pending", "BackendPids": [], "Mismatches": [], "Contract": CONTRACT}
    proxy = f"socks5h://127.0.0.1:{port}"
    expected = {
        "HTTP_PROXY": proxy, "HTTPS_PROXY": proxy, "ALL_PROXY": proxy,
        "NO_PROXY": "localhost,127.0.0.1,::1", "TZ": timezone,
        "CODEX_TIMEZONE": timezone, "CODEX_ASSISTANT_PROXY_PORT": str(port),
        "CODEX_ASSISTANT_ENV_CONTRACT": CONTRACT, "CODEX_CAPACITY_RETRY": "",
        "CODEX_HOME": profile, "CODEX_SQLITE_HOME": profile,
    }
    try:
        root = psutil.Process(root_pid)
        root_created = root.create_time()
        root_env = {key.upper(): value for key, value in root.environ().items()}
        mode = root_env.get("CODEX_ASSISTANT_LAUNCH_MODE", "enhanced")
        result["Mode"] = mode
        if mode == "basic":
            http_proxy = f"http://127.0.0.1:{port}"
            if root_env.get("HTTP_PROXY") == http_proxy:
                expected.update(HTTP_PROXY=http_proxy, HTTPS_PROXY=http_proxy, ALL_PROXY=http_proxy)
            expected.pop("CODEX_ASSISTANT_ENV_CONTRACT")
            expected.update(TZ="", CODEX_TIMEZONE="", CODEX_NODE_REPL_PATH="")
        elif mode != "enhanced":
            result["Status"] = "mismatch"
            result["Mismatches"] = [{"Pid": root_pid, "Fields": ["CODEX_ASSISTANT_LAUNCH_MODE"]}]
            return result
        namespace = root_env.get("CODEX_ASSISTANT_SANDBOX_NAMESPACE", "")
        if namespace:
            expected["CODEX_ASSISTANT_SANDBOX_NAMESPACE"] = namespace
            expected["CODEX_WINDOWS_REGISTERED_CORE"] = ""
            if mode == "basic":
                expected["CODEX_ASSISTANT_PROXY_PORT"] = ""
        cli = root_env.get("CODEX_ASSISTANT_REAL_CLI", "")
        discover_cli = mode == "basic" and not namespace and not root_env.get("CODEX_CLI_PATH")
        if not cli or not same_path(root_env.get("CODEX_HOME", ""), profile):
            result["Status"] = "mismatch"
            result["Mismatches"] = [{"Pid": root_pid, "Fields": ["CODEX_HOME", "CODEX_ASSISTANT_REAL_CLI"]}]
            return result
        for process in root.children(recursive=True):
            try:
                if process.name().casefold() != Path(cli).name.casefold():
                    continue
                if process.create_time() < root_created:
                    continue
                if "app-server" not in process.cmdline():
                    continue
                executable = process.exe()
                if not same_path(executable, cli):
                    if not discover_cli:
                        continue
                    proof = verify_desktop_cli_copy(executable, cli, root_created, copy_proof)
                    if not proof:
                        continue
                    result["VerifiedCopy"] = copy_proof = proof
                env = {key.upper(): value for key, value in process.environ().items()}
                if not process.is_running():
                    continue
            except psutil.NoSuchProcess:
                continue
            fields = []
            for key, value in expected.items():
                actual = env.get(key, "")
                matches = same_path(actual, value) if key in {"CODEX_HOME", "CODEX_SQLITE_HOME"} and actual else actual == value
                if not matches:
                    fields.append(key)
            relay = urlsplit(env.get("CODEX_ASSISTANT_RETRY_URL", ""))
            if mode == "enhanced" and (relay.scheme != "http" or relay.hostname != "127.0.0.1" or not relay.port or relay.path != "/backend-api/codex" or relay.username):
                fields.append("CODEX_ASSISTANT_RETRY_URL")
            if mode == "basic":
                if env.get("CODEX_ASSISTANT_RETRY_URL"):
                    fields.append("CODEX_ASSISTANT_RETRY_URL")
                override = env.get("CODEX_CLI_PATH", "")
                if override:
                    if not same_path(override, executable):
                        fields.append("CODEX_CLI_PATH")
                elif not discover_cli:
                    fields.append("CODEX_CLI_PATH")
            if (mode == "enhanced" and fields == ["CODEX_ASSISTANT_SANDBOX_NAMESPACE"]
                    and not env.get("CODEX_ASSISTANT_SANDBOX_NAMESPACE")
                    and has_legacy_plugin_sandbox(process, root_env.get("CODEX_CLI_PATH", ""), profile, cli, namespace)):
                fields.clear()
            result["BackendPids"].append(process.pid)
            if fields:
                result["Mismatches"].append({"Pid": process.pid, "Fields": fields})
        if not root.is_running():
            raise psutil.NoSuchProcess(root_pid)
        if result["BackendPids"]:
            result["Status"] = "mismatch" if result["Mismatches"] else "ready"
    except (psutil.Error, OSError, ValueError):
        result["Status"] = "unreadable"
    return result


def wait_backend(root_pid: int, profile: str, port: int, timezone: str, seconds: float,
                 copy_proof: str = "") -> dict:
    deadline = time.monotonic() + seconds
    while True:
        result = inspect_backend(root_pid, profile, port, timezone, copy_proof)
        remaining = deadline - time.monotonic()
        if result["Status"] in {"ready", "mismatch"} or remaining <= 0:
            return result
        time.sleep(min(0.2, remaining))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root-pid", type=int, required=True)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--timezone", required=True)
    parser.add_argument("--wait-seconds", type=float, default=0)
    parser.add_argument("--copy-proof", default="")
    args = parser.parse_args()
    if not 0 < args.port < 65536:
        parser.error("The instance proxy port is invalid.")
    if not math.isfinite(args.wait_seconds) or not 0 <= args.wait_seconds <= 300:
        parser.error("The backend wait must be between 0 and 300 seconds.")
    print(json.dumps(wait_backend(args.root_pid, str(Path(args.profile).resolve()),
                                  args.port, args.timezone, args.wait_seconds, args.copy_proof)))


if __name__ == "__main__":
    main()
