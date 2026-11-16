"""Validate the candidate with temporary profiles, then permit that build to start."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import uuid

from broker import POWERSHELL, powershell_env, publish
from compatibility import ROOT, RECEIPT, fingerprint


def run(args, timeout=180):
    result = subprocess.run(args, cwd=ROOT, env=powershell_env(), capture_output=True,
                            text=True, encoding='utf-8', errors='replace', timeout=timeout)
    if result.returncode:
        raise RuntimeError((result.stdout + result.stderr)[-3000:])
    return result.stdout


def quote_ps(value):
    return "'" + str(value).replace("'", "''") + "'"


def main(proxy_account_id):
    before = fingerprint()
    session = ROOT / 'test-results' / str(uuid.uuid4())
    session.mkdir(parents=True)
    command = '& ' + quote_ps(ROOT.parent / 'start-codex1.ps1') + ' -PrepareOnly'
    if proxy_account_id:
        command += ' -ProxyAccountId ' + quote_ps(proxy_account_id)
    prepared = json.loads(run([str(POWERSHELL), '-NoProfile', '-Command', command + ' | ConvertTo-Json -Depth 10']))
    run([sys.executable, '-m', 'unittest', 'test_broker', '-v'])
    package = json.loads(run([sys.executable, 'test_package_gate.py']))
    if package.get('package_gate') != 'passed' or package.get('primary_thread') != 'kept suspended':
        raise RuntimeError('The packaged-process startup gate did not pass.')
    guard_path = session / 'guard.json'
    guard_path.write_text('{}', encoding='utf-8')
    arguments = subprocess.list2cmdline([str(ROOT / 'test_guard.py'), '--output', str(guard_path)])
    command = ('$taskProcess = Start-Process -FilePath ' + quote_ps(sys.executable)
               + ' -ArgumentList ' + quote_ps(arguments)
               + ' -Verb RunAs -WindowStyle Hidden -PassThru -Wait; exit $taskProcess.ExitCode')
    run([str(POWERSHELL), '-NoProfile', '-Command', command], timeout=200)
    guard = json.loads(guard_path.read_text(encoding='utf-8'))
    if guard.get('status') != 'passed':
        raise RuntimeError('Candidate kernel-filter checks failed: ' + guard.get('error', 'no result'))
    workflow_path = session / 'workflow.json'
    args = [sys.executable, 'test_live_workflow.py', '--output', str(workflow_path)]
    if proxy_account_id:
        args.extend(('--proxy-account-id', proxy_account_id))
    run(args, timeout=240)
    workflow = json.loads(workflow_path.read_text(encoding='utf-8'))
    if workflow.get('status') != 'passed':
        raise RuntimeError('Candidate task compatibility checks failed.')
    if fingerprint() != before:
        raise RuntimeError('The candidate changed during validation; no activation receipt was written.')
    receipt = {
        'status': 'passed', 'fingerprint': before,
        'tested_at': datetime.now(timezone.utc).isoformat(),
        'codex_version': prepared['Version'], 'proxy': prepared['Proxy'],
        'broker_checks': 4, 'package_gate': package,
        'guard_result': str(guard_path.relative_to(ROOT)),
        'workflow_result': str(workflow_path.relative_to(ROOT)),
        'results': workflow['results'],
    }
    RECEIPT.parent.mkdir(parents=True, exist_ok=True)
    publish(RECEIPT, receipt)
    print(json.dumps(receipt, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--proxy-account-id')
    args = parser.parse_args()
    main(args.proxy_account_id)
