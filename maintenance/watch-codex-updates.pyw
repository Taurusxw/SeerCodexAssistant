"""Run the current user's Codex updater without keeping PowerShell resident."""

import msvcrt
import os
from pathlib import Path
import subprocess
import time

UPDATER = Path(__file__).with_name("update-codex.ps1")
DATA = Path(os.environ["LOCALAPPDATA"]) / "SeerCodexAssistant" / "updates"
ENGINE = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"


def watch():
    DATA.mkdir(parents=True, exist_ok=True)
    with (DATA / "watch.lock").open("a+b") as lock:
        try:
            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError:
            return
        while UPDATER.is_file():
            try:
                result = subprocess.run(
                    [ENGINE, "-NoLogo", "-NoProfile", "-NonInteractive",
                     "-File", UPDATER, "-Action", "Apply"],
                    cwd=UPDATER.parent, creationflags=subprocess.CREATE_NO_WINDOW,
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                success = result.returncode == 0
            except OSError:
                success = False
            time.sleep((6 if success else 1) * 3600)


if __name__ == "__main__":
    watch()
