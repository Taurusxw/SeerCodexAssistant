"""Real Windows mutex and WPF activation tests, isolated from the live assistant."""
import ctypes
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
FIXTURE = r"""
param([string]$Scope,[string]$Directory,[switch]$Tray,[switch]$StartMinimized)
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
. '__HELPER__'
. '__CORE__'
$lease=Enter-LauncherWindow -Scope $Scope
if($null -eq $lease){Write-Output 'existing';exit 0}
try {
    Start-Sleep -Milliseconds 400
    Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
    $window=New-Object Windows.Window
    $window.Title='Assistant single-window fixture'
    $window.Width=300;$window.Height=180;$window.ShowInTaskbar=[bool]$Tray;$window.Opacity=0
    if(-not $Tray -and -not $StartMinimized){$window.WindowState='Minimized'}
    Connect-LauncherWindow -Window $window -Lease $lease
    $lease.Tray.Preference=Join-Path $Directory 'start-hidden'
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
        $record=@{pid=$PID;state=$window.WindowState.ToString();active=$window.IsActive;visible=$window.IsVisible}
        if($Tray){
            $record.registered=$lease.Tray.Ready -and [SeerAssistant.Taskbar]::Registered($lease.TrayId)
            $record.handle=[Windows.Interop.WindowInteropHelper]::new($window).Handle.ToInt64()
            $record.message=[SeerAssistant.Taskbar]::TrayMessage
            $record.explorer=[SeerAssistant.Taskbar]::TaskbarCreated
            $record.preference=[IO.File]::Exists($lease.Tray.Preference)
        }
        $json=$record|ConvertTo-Json -Compress
        [IO.File]::WriteAllText((Join-Path $Directory 'status.json'),$json)
    })
    $window.Add_Closed({$timer.Stop()})
    $timer.Start()
    Show-LauncherWindow -Window $window -Lease $lease -StartMinimized:$StartMinimized
    if($Tray -and [SeerAssistant.Taskbar]::Registered($lease.TrayId)){throw 'Stale launcher icon after close'}
} finally {$lease.Dispose()}
"""


class WindowTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory(dir=ROOT / ".runtime", prefix="single-window-test-")
        self.directory = Path(self.folder.name)
        self.script = self.directory / "fixture.ps1"
        helper = str(ROOT / "instances/launcher-window.ps1").replace("'", "''")
        core = str(ROOT / "launcher-core.ps1").replace("'", "''")
        self.script.write_text(FIXTURE.replace("__HELPER__", helper).replace("__CORE__", core), encoding="utf-8-sig")
        self.processes = []

    def tearDown(self):
        for process in self.processes:
            if process.poll() is None:
                process.kill()
            process.communicate(timeout=5)
        self.folder.cleanup()

    def start(self, *options):
        process = subprocess.Popen(
            ["powershell.exe", "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File",
             str(self.script), "-Scope", str(self.directory), "-Directory", str(self.directory), *options],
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
        errors = [p.stderr.read().decode("utf-8", errors="replace") for p in self.processes
                  if p.poll() is not None and not p.stderr.closed]
        self.fail(f"Window state was not reached: {value}; {errors}")

    def duplicate(self):
        process = self.start()
        output, error = process.communicate(timeout=20)
        self.assertEqual(process.returncode, 0, error.decode("utf-8", errors="replace"))
        self.assertEqual(output.strip(), b"existing")

    def test_tray_only_start_hide_restore_and_exit(self):
        owner = self.start("-Tray", "-StartMinimized")

        def wait(visible, state):
            return self.wait_for(lambda v: v["pid"] == owner.pid and v["registered"]
                                 and v["visible"] == visible and v["state"] == state)

        initial = wait(False, "Minimized")
        hwnd = ctypes.c_void_p(initial["handle"])
        post = ctypes.windll.user32.PostMessageW
        self.assertFalse(ctypes.windll.user32.IsWindowVisible(hwnd))
        self.assertTrue(post(hwnd, initial["message"], 0, 0x10202))  # WM_LBUTTONUP
        wait(True, "Normal")
        self.assertFalse(ctypes.windll.user32.IsIconic(hwnd))
        self.assertTrue(post(hwnd, 0x112, 0xF020, 0))
        wait(False, "Minimized")
        self.duplicate()
        wait(True, "Normal")
        self.assertFalse(ctypes.windll.user32.IsIconic(hwnd), "Windows still has an off-screen minimized window")
        command = self.directory / "command.txt"
        command.write_text("maximize")
        wait(True, "Maximized")
        command.write_text("minimize")
        wait(False, "Minimized")
        self.assertFalse(ctypes.windll.user32.IsWindowVisible(hwnd))
        self.assertTrue(post(hwnd, initial["explorer"], 0, 0))
        self.assertTrue(post(hwnd, initial["message"], 0, 0x10401))  # NIN_KEYSELECT
        wait(True, "Maximized")
        self.assertTrue(ctypes.windll.user32.IsZoomed(hwnd))
        self.assertTrue(post(hwnd, 0x112, 0xF020, 0))  # WM_SYSCOMMAND / SC_MINIMIZE
        wait(False, "Minimized")
        self.duplicate()
        wait(True, "Maximized")
        self.assertTrue(ctypes.windll.user32.IsZoomed(hwnd))
        self.assertEqual(len(list(self.directory.glob("owner-*.json"))), 1)
        command.write_text("close")
        _, error = owner.communicate(timeout=10)
        self.assertEqual(owner.returncode, 0, error.decode("utf-8", errors="replace"))

    def test_startup_preference_requires_working_tray(self):
        (self.directory / "start-hidden").write_text("1")
        owner = self.start("-StartMinimized")
        self.wait_for(lambda v: v["pid"] == owner.pid and v["visible"] and v["state"] == "Normal")
        (self.directory / "command.txt").write_text("close")
        _, error = owner.communicate(timeout=10)
        self.assertEqual(owner.returncode, 0, error.decode("utf-8", errors="replace"))
        (self.directory / "command.txt").unlink()
        hidden = self.start("-Tray")
        self.wait_for(lambda v: v["pid"] == hidden.pid and v["registered"] and not v["visible"])
        (self.directory / "command.txt").write_text("close")
        _, error = hidden.communicate(timeout=10)
        self.assertEqual(hidden.returncode, 0, error.decode("utf-8", errors="replace"))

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
