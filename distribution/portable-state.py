"""Identify only the official client launched by this portable copy."""
import json
import os
from pathlib import Path
import sys

import psutil


def same(left, right):
    return bool(left) and os.path.normcase(os.path.abspath(left)) == os.path.normcase(os.path.abspath(right))


profile = sys.argv[1]
app = Path(__file__).resolve().parent
matches = []
for process in psutil.process_iter(['name']):
    try:
        if process.info['name'].lower() != 'chatgpt.exe':
            continue
        args = process.cmdline()
        if any(a.startswith('--type') for a in args):
            continue
        env = {k.upper(): v for k, v in process.environ().items()}
        if (env.get('CODEX_ASSISTANT_LAUNCH_MODE') == 'portable'
                and same(env.get('CODEX_HOME'), profile)
                and same(env.get('CODEX_ASSISTANT_ROOT'), app)):
            matches.append({'Pid': process.pid, 'CustomProxy': any(a.startswith('--proxy-server=') for a in args)})
    except (psutil.Error, AttributeError):
        continue
print(json.dumps({'Matched': len(matches) == 1, **(matches[0] if len(matches) == 1 else {})}))
