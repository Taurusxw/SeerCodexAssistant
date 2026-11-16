"""Real Windows mutex and WPF activation tests, isolated from the live assistant."""
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
FIXTURE = r"""
param([string]$Scope,[string]$Directory)
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
. '__HELPER__'
$lease=Enter-LauncherWindow -Scope $Scope
if($null -eq $lease){Write-Output 'existing';exit 0}
try {
    Start-Sleep -Milliseconds 400
    Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
    $window=New-Object Windows.Window
    $window.Title='Assistant single-window fixture'
    $window.Width=300;$window.Height=180;$window.ShowInTaskbar=$false;$window.Opacity=0
    $window.WindowState='Minimized'
    Connect-LauncherWindow -Window $window -Lease $lease
    $window.Add_SourceInitialized({
        [IO.File]::WriteAllText((Join-Path $Directory ('owner-'+$PID+'.json')),('{}'))
    })
    $timer=New-Object Windows.Threading.DispatcherTimer
    $timer.Interval=[TimeSpan]::FromMilliseconds(100)
    $script:lastCommand=''
    $timer.Add_Tick({
        $commandPath=Join-Path $Directory 'command.txt'
        if(Test-Path -LiteralPath $commandPath){
            $command=[IO.File]::ReadAllText($commandPath)
            if($command -ne $script:lastCommand){
                $script:lastCommand=$command
                switch($command){
                    close {$window.Close();return}
                    maximize {$window.WindowState='Maximized'}
                    minimize {$window.WindowState='Minimized'}
                }
            }
        }
        $json=@{pid=$PID;state=$window.WindowState.ToString();active=$window.IsActive}|ConvertTo-Json -Compress
        [IO.File]::WriteAllText((Join-Path $Directory 'status.json'),$json)
    })
    $window.Add_Closed({$timer.Stop()})
    $timer.Start()
    $null=$window.ShowDialog()
} finally {$lease.Dispose()}
"""


class WindowTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory(dir=ROOT / ".runtime", prefix="single-window-test-")
        self.directory = Path(self.folder.name)
        self.script = self.directory / "fixture.ps1"
        helper = str(ROOT / "instances/launcher-window.ps1").replace("'", "''")
        self.script.write_text(FIXTURE.replace("__HELPER__", helper), encoding="utf-8-sig")
        self.processes = []

    def tearDown(self):
        for process in self.processes:
            if process.poll() is None:
                process.kill()
            process.communicate(timeout=5)
        self.folder.cleanup()

    def start(self):
        process = subprocess.Popen(
            ["powershell.exe", "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File",
             str(self.script), "-Scope", str(self.directory), "-Directory", str(self.directory)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.processes.append(process)
        return process

    def wait_for(self, predicate):
        deadline = time.monotonic() + 15
        value = None
        while time.monotonic() < deadline:
            try:
                value = json.loads((self.directory / "status.json").read_text(encoding="utf-8-sig"))
                if predicate(value):
                    return value
            except (OSError, ValueError):
                pass
            time.sleep(0.05)
        errors = [p.stderr.read().decode("utf-8", errors="replace") for p in self.processes if p.poll() is not None]
        self.fail(f"Window state was not reached: {value}; {errors}")

    def duplicate(self):
        process = self.start()
        output, error = process.communicate(timeout=20)
        self.assertEqual(process.returncode, 0, error.decode("utf-8", errors="replace"))
        self.assertEqual(output.strip(), b"existing")

    def test_restore_and_keep_existing_window_and_maximized_state(self):
        owner = self.start()
        self.wait_for(lambda value: value["pid"] == owner.pid and value["state"] == "Minimized")
        self.duplicate()
        self.wait_for(lambda value: value["pid"] == owner.pid and value["state"] == "Normal" and value["active"])
        (self.directory / "command.txt").write_text("maximize")
        self.wait_for(lambda value: value["state"] == "Maximized")
        self.duplicate()
        self.wait_for(lambda value: value["pid"] == owner.pid and value["state"] == "Maximized")
        self.assertEqual(len(list(self.directory.glob("owner-*.json"))), 1)

    def test_simultaneous_launches_create_one_owner(self):
        processes = [self.start() for _ in range(4)]
        state = self.wait_for(lambda value: value["pid"] in {p.pid for p in processes})
        for process in processes:
            if process.pid == state["pid"]:
                continue
            output, error = process.communicate(timeout=20)
            self.assertEqual(process.returncode, 0, error.decode("utf-8", errors="replace"))
            self.assertEqual(output.strip(), b"existing")
        self.assertEqual(len(list(self.directory.glob("owner-*.json"))), 1)

    def test_normal_close_and_crash_release_ownership(self):
        owner = self.start()
        self.wait_for(lambda value: value["pid"] == owner.pid)
        (self.directory / "command.txt").write_text("close")
        _, error = owner.communicate(timeout=10)
        self.assertEqual(owner.returncode, 0, error.decode("utf-8", errors="replace"))
        (self.directory / "command.txt").unlink()
        second = self.start()
        self.wait_for(lambda value: value["pid"] == second.pid)
        second.kill();second.communicate(timeout=5)
        third = self.start()
        self.wait_for(lambda value: value["pid"] == third.pid)
        self.assertEqual(len(list(self.directory.glob("owner-*.json"))), 3)


if __name__ == "__main__":
    unittest.main()
