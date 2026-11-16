"""Restore official model discovery while retaining unrelated TOML and user data."""
from __future__ import annotations

import argparse
import copy
import datetime
import json
from pathlib import Path
import re
import shutil
import tempfile
import tomllib
import uuid


OVERRIDES = {"model_catalog_json", "model_context_window", "model_auto_compact_token_limit"}
KEY = re.compile(r'^\s*(model_provider|model_providers|model_catalog_json|model_context_window|model_auto_compact_token_limit)\s*=')


def header_path(line: str) -> tuple[str, ...] | None:
    if not re.match(r'^\s*\[.+\]\s*(?:#.*)?$', line):
        return None
    try:
        data = tomllib.loads(line + '\n__assistant_header_probe = true\n')
    except tomllib.TOMLDecodeError:
        return None
    path = []
    while isinstance(data, dict):
        if '__assistant_header_probe' in data:
            return tuple(path)
        if len(data) != 1:
            return None
        key, data = next(iter(data.items()))
        path.append(key)
        if isinstance(data, list):
            data = data[-1]
    return None


def restore_text(text: str) -> str:
    before = tomllib.loads(text)
    expected = copy.deepcopy(before)
    targets = [expected] + [p for p in expected.get('profiles', {}).values() if isinstance(p, dict)]
    for target in targets:
        if 'model_provider' in target:
            target['model_provider'] = 'openai'
        for key in OVERRIDES | {'model_providers'}:
            target.pop(key, None)
    lines = text.splitlines(keepends=True)
    output = []
    section: tuple[str, ...] = ()
    skip = False
    index = 0
    while index < len(lines):
        line = lines[index]
        path = header_path(line)
        if path is not None:
            section = path
            skip = path[:1] == ('model_providers',) or len(path) >= 3 and path[0] == 'profiles' and path[2] == 'model_providers'
        if skip:
            index += 1
            continue
        root_or_profile = not section or len(section) == 2 and section[0] == 'profiles'
        match = KEY.match(line) if root_or_profile else None
        if match:
            start = index
            while index < len(lines):
                index += 1
                try:
                    statement = tomllib.loads(''.join(lines[start:index]))
                    if match[1] in statement:
                        break
                except tomllib.TOMLDecodeError:
                    continue
            else:
                raise ValueError('无法完整解析模型配置，原文件已保留。')
            if match[1] == 'model_provider':
                output.append('model_provider = "openai"\n')
            continue
        output.append(line)
        index += 1
    result = ''.join(output)
    if tomllib.loads(result) != expected:
        raise ValueError('模型配置格式尚不支持自动恢复，原文件已保留。')
    return result


def restore_profile(profile: Path) -> dict:
    profile = profile.resolve(strict=True)
    config = profile / 'config.toml'
    result = {'Status': 'unchanged', 'BackupDirectory': None}
    if not config.is_file():
        return result
    if config.is_symlink() or config.resolve().parent != profile:
        raise ValueError('实例配置路径超出了当前资料目录。')
    before = config.read_bytes()
    after = restore_text(before.decode('utf-8-sig')).encode('utf-8')
    if tomllib.loads(before.decode('utf-8-sig')) == tomllib.loads(after.decode('utf-8')):
        return result
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    backup = profile / 'assistant-model-backups' / (stamp + '-' + uuid.uuid4().hex)
    backup.mkdir(parents=True)
    shutil.copy2(config, backup / 'config.toml')
    cache = profile / 'models_cache.json'
    if cache.exists() and (cache.is_symlink() or cache.resolve().parent != profile):
        raise ValueError('模型缓存路径超出了当前资料目录。')
    if cache.is_file():
        shutil.copy2(cache, backup / 'models_cache.json')
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=profile, prefix='.official-models-', delete=False) as stream:
            temporary = Path(stream.name)
            stream.write(after)
        if config.read_bytes() != before:
            raise ValueError('模型配置在恢复期间已变更，请重试。')
        temporary.replace(config)
        temporary = None
        if cache.is_file():
            cache.unlink()
    except BaseException:
        if config.read_bytes() == after:
            config.write_bytes(before)
        raise
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    result.update(Status='restored', BackupDirectory=str(backup))
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument('--profile', type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(restore_profile(args.profile), ensure_ascii=False))


if __name__ == '__main__':
    main()
