"""Compatibility entry point for the original Clash CLI and imports."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from proxy.runtime import (  # noqa: F401
    NO_WINDOW, alive, attach, daemon, remove_session, session_path, start, stop,
)
from proxy.runtime import main as _main


def main() -> int:
    return _main(legacy_clash=True)


if __name__ == "__main__":
    raise SystemExit(main())
