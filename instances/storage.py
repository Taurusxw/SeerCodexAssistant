"""Check the SQLite location before launching or repairing an owned profile."""

import argparse
import os
from pathlib import Path
import sys
import tomllib


def validate_storage(profile: Path) -> None:
    config_path = profile / 'config.toml'
    if not config_path.is_file():
        return
    with config_path.open('rb') as stream:
        config = tomllib.load(stream)
    configured = config.get('sqlite_home')
    if configured is None:
        return
    if not isinstance(configured, str) or not os.path.isabs(configured):
        raise ValueError('sqlite_home 须使用当前实例资料目录的完整路径，或删除此项。')
    if os.path.normcase(os.path.abspath(configured)) != os.path.normcase(os.path.abspath(profile)):
        raise ValueError(f'sqlite_home 与实例资料目录不一致，请设为 {profile} 或删除此项。')


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('--profile', required=True, type=Path)
    args = parser.parse_args()
    try:
        validate_storage(args.profile)
    except (OSError, ValueError) as error:
        print(f'实例存储配置检查失败：{error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
