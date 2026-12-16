"""Keep candidate activation tied to the build that passed its compatibility checks."""

import argparse
import hashlib
import importlib.metadata
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent
RECEIPT = ROOT / '.runtime' / 'compatibility.json'


def fingerprint():
    paths = [ROOT / name for name in (
        'engine.py', 'broker.py', 'winjob.py', 'invoke-package.ps1',
        'start-codex1-candidate.ps1', 'compatibility.py', 'requirements.txt',
        'runtime/windows-redirector.exe', 'runtime/WinDivert.dll',
        'runtime/WinDivert64.sys', 'runtime/codex-instance-helper.exe',
    )]
    paths.extend((ROOT.parent / 'start-codex1.ps1', ROOT.parent / 'standalone-helper/src/main.rs'))
    paths.extend(ROOT.parent / name for name in (
        'adapter/timezone-adapter.patch', 'adapter/timezone-world-state-0.171.0-alpha.13.2.patch',
        'adapter/build-adapter.ps1', 'adapter/sandbox-runtime.ps1',
        'standalone-helper/src/bin/codex-overload-backend.rs',
        'standalone-helper/target/release/relay-runtime-v2/codex-overload-backend.exe',
        'third_party/codex-overload-fix/relay/relay.py',
    ))
    paths.extend(ROOT / 'vendor/mitmproxy_rs/mitmproxy-windows/redirector' / name
                 for name in ('src/main2.rs', 'src/job_scope.rs', 'Cargo.toml'))
    paths.append(ROOT / 'vendor/mitmproxy_rs/Cargo.lock')
    digest = hashlib.sha256()
    for path in paths:
        digest.update(str(path.relative_to(ROOT.parent)).encode())
        digest.update(path.read_bytes())
    for requirement in (ROOT / 'requirements.txt').read_text().splitlines():
        name, expected = requirement.split('==')
        actual = importlib.metadata.version(name)
        if actual != expected:
            raise RuntimeError(f'Candidate dependency {name} must be {expected}; found {actual}.')
        digest.update(f'{name}=={actual}\n'.encode())
    return digest.hexdigest()


def check(version, proxy):
    if not RECEIPT.is_file():
        raise RuntimeError('Candidate compatibility checks are required. Run strict-network/validate.py first.')
    receipt = json.loads(RECEIPT.read_text(encoding='utf-8'))
    if receipt.get('status') != 'passed' or receipt.get('fingerprint') != fingerprint():
        raise RuntimeError('The candidate build changed after validation. Run strict-network/validate.py again.')
    if (receipt.get('codex_version'), receipt.get('proxy')) != (version, proxy):
        raise RuntimeError('This Codex version or proxy has not passed candidate compatibility checks.')
    return receipt


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--version', required=True)
    parser.add_argument('--proxy', required=True)
    args = parser.parse_args()
    try:
        receipt = check(args.version, args.proxy)
        print(json.dumps({'status': 'compatibility_passed', 'tested_at': receipt['tested_at']}))
    except (OSError, ValueError, RuntimeError) as error:
        parser.exit(1, str(error) + '\n')
