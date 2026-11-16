"""Fetch pinned public wheels from PyPI with bounded, integrity-checked ranges."""
import concurrent.futures
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1] / '.runtime/portable-build'
WHEELS = ROOT / 'wheels'
WHEELS.mkdir(parents=True, exist_ok=True)


def curl(*arguments):
    value = subprocess.run(['curl.exe', '--fail', '--location', '--silent', '--show-error',
                            '--retry', '1', '--max-time', '100', *map(str, arguments)],
                           capture_output=True, creationflags=subprocess.CREATE_NO_WINDOW)
    if value.returncode:
        raise RuntimeError('Public runtime download did not complete')
    return value.stdout


def fetch(package):
    name, version, tag = package
    metadata = json.loads(curl(f'https://pypi.org/pypi/{name}/{version}/json'))
    files = [item for item in metadata['urls'] if item['filename'].endswith(tag)]
    if len(files) != 1:
        raise RuntimeError(f'Ambiguous Windows wheel for {name}')
    item = files[0]
    target = WHEELS / item['filename']
    if target.is_file() and hashlib.file_digest(target.open('rb'), 'sha256').hexdigest() == item['digests']['sha256']:
        return item['filename']
    size = item['size']
    if size < 512 * 1024:
        curl('--output', target, item['url'])
    else:
        chunk = 1024 * 1024
        parts = [(i, start, min(size - 1, start + chunk - 1)) for i, start in enumerate(range(0, size, chunk))]
        def part(entry):
            index, start, end = entry
            path = ROOT / 'downloads' / f'{name}.part-{index}'
            curl('--range', f'{start}-{end}', '--output', path, item['url'])
            if path.stat().st_size != end - start + 1:
                raise RuntimeError(f'Incomplete {name} segment')
            return path
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            paths = list(pool.map(part, parts))
        with target.open('wb') as output:
            for path in paths:
                output.write(path.read_bytes())
    if target.stat().st_size != size or hashlib.file_digest(target.open('rb'), 'sha256').hexdigest() != item['digests']['sha256']:
        raise RuntimeError(f'{name} integrity check failed')
    return item['filename']


if __name__ == '__main__':
    packages = [('psutil', '7.2.2', 'cp37-abi3-win_amd64.whl'),
                ('PyYAML', '6.0.3', 'cp313-cp313-win_amd64.whl'),
                ('numpy', '2.3.5', 'cp313-cp313-win_amd64.whl'),
                ('tzdata', '2026.2', 'py2.py3-none-any.whl'),
                ('zstandard', '0.25.0', 'cp313-cp313-win_amd64.whl')]
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        for name in pool.map(fetch, packages):
            print(name, flush=True)
