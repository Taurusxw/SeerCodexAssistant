"""Use the locally installed 365VPN SDK through isolated worker processes."""

import os
from pathlib import Path


def core_paths() -> tuple[Path, Path]:
    install = Path(os.environ.get('ProgramW6432', r'C:\Program Files')) / '365VPN'
    return install / '365vpn.dll', install / 'core.dll'
