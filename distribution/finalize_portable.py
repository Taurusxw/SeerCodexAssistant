"""Verify a portable ZIP before making it available under its versioned name."""
import argparse
from datetime import date
import json
from pathlib import Path
import re
import shutil
import stat
import tempfile
import zipfile

from build_portable import NAME, ROOT, WORK


EXCLUDED = {'.runtime', '__pycache__', '.git', '.pytest_cache'}
PRIVATE_NAMES = {'auth.json', '.env', 'tunnel.json', 'pending-tunnel.json', 'connection.json', 'user-token'}
PRIVATE_BYTES = tuple(
    value.encode(encoding)
    for value in (r'C:\Users\Administrator', r'C:/Users/Administrator', 'ADMINI~1',
                  r'E:\Codex', r'E:/Codex', r'D:\Anaconda', 'ea-果冻', 'YToo')
    for encoding in ('utf-8', 'utf-16-le')
)
PRIVATE_TEXT = re.compile(r'\bsk-[A-Za-z0-9_-]{24,}|https?://[^\s/@]+:[^\s/@]+@')
REQUIRED = {'雪花Codex助手.exe', '使用说明.md', 'app/launcher-ui.ps1', 'app/runtime/python/python.exe',
            'app/standalone-helper/seer-cockpit-accounts.exe'}


def read_stage(work: Path) -> Path:
    stage = Path((work / 'stage-path.txt').read_text(encoding='utf-8').strip())
    if (stage.parent.parent != work or stage.name != NAME
            or not re.fullmatch(r'stage-[0-9a-f]{32}', stage.parent.name)
            or stage.resolve(strict=True) != stage or not stage.is_dir()):
        raise RuntimeError('Invalid portable staging directory')
    return stage


def raise_walk_error(error: OSError) -> None:
    raise error


def distributable_files(stage: Path) -> list[Path]:
    files = []
    for folder, directories, names in stage.walk(on_error=raise_walk_error):
        directories[:] = [name for name in directories if name.lower() not in EXCLUDED]
        for name in directories + names:
            if name.lower() in EXCLUDED:
                continue
            path = folder / name
            info = path.lstat()
            if (stat.S_ISLNK(info.st_mode)
                    or getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
                    or name.lower() in PRIVATE_NAMES):
                raise RuntimeError(f'Privacy review needed for: {path.relative_to(stage).as_posix()}')
            if stat.S_ISREG(info.st_mode):
                files.append(path.relative_to(stage))
    if not REQUIRED.issubset(path.as_posix() for path in files):
        raise RuntimeError('Portable staging directory is missing required files')
    return sorted(files)


def write_archive(archive: zipfile.ZipFile, stage: Path, files: list[Path]) -> None:
    for relative in files:
        path = stage / relative
        info = zipfile.ZipInfo(f'{NAME}/{relative.as_posix()}')
        info.compress_type = zipfile.ZIP_DEFLATED
        info.create_system = 3
        info.external_attr = 0o100644 << 16
        # Public vendor runtimes ship verbatim. Stream them without an extra privacy read.
        if relative.parts[:3] == ('app', 'runtime', 'python') or relative.parts[:4] == (
            'app', 'third_party', 'webcodex', 'runtime'
        ):
            info.file_size = path.stat().st_size
            with path.open('rb') as source, archive.open(info, 'w') as target:
                shutil.copyfileobj(source, target, length=1024 * 1024)
        else:
            data = path.read_bytes()
            if (any(value in data for value in PRIVATE_BYTES)
                    or (path.suffix.lower() in {'.ps1', '.py', '.json', '.md', '.mjs', '.xaml'}
                        and PRIVATE_TEXT.search(data.decode('utf-8-sig')))):
                raise RuntimeError(f'Privacy review needed for: {relative.as_posix()}')
            archive.writestr(info, data, compresslevel=6)


def finalize(version: str, output_dir: Path, *, work: Path = WORK) -> dict:
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]{0,63}', version):
        raise ValueError('Use 1–64 version characters, starting with a letter or number')
    work = work.resolve(strict=True)
    stage = read_stage(work)
    files = distributable_files(stage)
    output_dir = output_dir.resolve()
    if output_dir.is_relative_to(stage):
        raise ValueError('Write the ZIP outside the portable staging directory')
    output_dir.mkdir(parents=True, exist_ok=True)
    output = output_dir / f'{NAME}_Windows-x64_{version}.zip'
    if output.exists():
        raise FileExistsError(output)
    pending = None
    try:
        with tempfile.NamedTemporaryFile(dir=output.parent, suffix='.pending', delete=False) as stream:
            pending = Path(stream.name)
            with zipfile.ZipFile(stream, 'w') as archive:
                write_archive(archive, stage, files)
        with tempfile.TemporaryDirectory(prefix='解压验证 With Spaces ', dir=work) as folder:
            relocation = Path(folder)
            if relocation.resolve(strict=True) != relocation or relocation.parent != work:
                raise RuntimeError('Invalid portable verification directory')
            with zipfile.ZipFile(pending) as archive:
                if archive.namelist() != [f'{NAME}/{path.as_posix()}' for path in files]:
                    raise RuntimeError('Portable ZIP file list changed')
                # A full extraction verifies every member's CRC and exercises Unicode paths.
                archive.extractall(relocation)
            if not all((relocation / NAME / path).is_file() for path in REQUIRED):
                raise RuntimeError('Portable ZIP verification is missing required files')
        size = pending.stat().st_size
        pending.rename(output)  # Windows rename fails if another publisher already owns this name.
    finally:
        if pending is not None:
            pending.unlink(missing_ok=True)
    return {'status': 'passed', 'version': version, 'zip': str(output), 'bytes': size,
            'files': len(files), 'privacy_findings': [], 'zip_crc': 'passed', 'relocation': 'passed'}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version', default=date.today().isoformat())
    parser.add_argument('--output-dir', type=Path, default=ROOT / 'dist')
    args = parser.parse_args()
    print(json.dumps(finalize(args.version, args.output_dir), ensure_ascii=False))
