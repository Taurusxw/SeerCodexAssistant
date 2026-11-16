"""Exercise the PowerShell process boundary without accounts or live services."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

import psutil


ROOT = Path(__file__).resolve().parents[1]


def quote(value):
    return "'" + str(value).replace("'", "''") + "'"


class CommandTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(dir=ROOT / ".runtime", prefix="chat-command-")
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.worker = self.directory / "fixture worker.py"
        self.script = self.directory / "invoke.ps1"

    def invoke(self, worker, *, timeout=3, body=None):
        self.worker.write_text(worker, encoding="utf-8")
        prelude = (
            "$ErrorActionPreference='Stop'\n"
            "[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)\n"
            f". {quote(ROOT / 'chat-bridge/core.ps1')}\n"
            f"function Get-CodexAssistantPython {{ {quote(sys.executable)} }}\n"
            f"function Get-ChatBridgePaths {{ [pscustomobject]@{{Manager={quote(self.worker)}}} }}\n"
        )
        body = body or f"""
try {{
    $value=Invoke-ChatBridgeCommand -Action status -TimeoutSeconds {timeout}
    [pscustomobject]@{{Ok=$true;Value=$value}}|ConvertTo-Json -Depth 4 -Compress
}} catch {{
    [pscustomobject]@{{Ok=$false;Message=$_.Exception.Message}}|ConvertTo-Json -Compress
}}
"""
        self.script.write_text(prelude + body, encoding="utf-8-sig")
        result = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(self.script)],
            capture_output=True, timeout=20, creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
        return json.loads(result.stdout)

    def test_large_stderr_does_not_block_the_json_result(self):
        result = self.invoke("import sys\nsys.stderr.write('x' * 262144)\nsys.stderr.flush()\nprint('{\"phase\":\"ready\"}')\n")
        self.assertTrue(result["Ok"])
        self.assertEqual(result["Value"]["phase"], "ready")

    def test_timeout_reaps_the_command_process(self):
        pid_file = self.directory / "worker.pid"
        started = time.monotonic()
        result = self.invoke(
            "import os, time\nfrom pathlib import Path\n"
            f"Path({str(pid_file)!r}).write_text(str(os.getpid()))\ntime.sleep(60)\n",
            timeout=1,
        )
        self.assertFalse(result["Ok"])
        self.assertIn("超时", result["Message"])
        self.assertLess(time.monotonic() - started, 10)
        self.assertFalse(psutil.pid_exists(int(pid_file.read_text())))

    def test_failed_result_is_preserved(self):
        result = self.invoke("import sys\nprint('{\"error\":\"fixture failure\"}')\nsys.exit(2)\n")
        self.assertFalse(result["Ok"])
        self.assertEqual(result["Message"], "fixture failure")

    def test_incomplete_status_returns_a_read_error_and_preserves_the_file(self):
        status = self.directory / "status.json"
        original = b'{"pid":2147483647,"created":0}'
        status.write_bytes(original)
        result = self.invoke("", body=f"""
Read-ChatBridgeState -StateDirectory {quote(self.directory)} | ConvertTo-Json -Depth 4 -Compress
""")
        self.assertFalse(result["running"])
        self.assertFalse(result["local_ready"])
        self.assertIn("读取", result["error"])
        self.assertEqual(status.read_bytes(), original)

    def test_saved_startup_preference_is_available_without_a_live_service(self):
        states = self.invoke("", body=f"""
$states=@((Read-ChatBridgeState -StateDirectory {quote(self.directory)}).resume_on_launch)
[IO.File]::WriteAllText({quote(self.directory / 'tunnel.json')}, '{{"tunnel_id":"tunnel_fixture01234567"}}')
$states+=(Read-ChatBridgeState -StateDirectory {quote(self.directory)}).resume_on_launch
[IO.File]::WriteAllText({quote(self.directory / 'startup.json')}, '{{"enabled":false}}')
$states+=(Read-ChatBridgeState -StateDirectory {quote(self.directory)}).resume_on_launch
[IO.File]::WriteAllText({quote(self.directory / 'startup.json')}, '{{"enabled":true}}')
$states+=(Read-ChatBridgeState -StateDirectory {quote(self.directory)}).resume_on_launch
ConvertTo-Json -InputObject $states -Compress
""")
        self.assertEqual(states, [False, True, False, True])

    def test_repeated_commands_release_process_handles(self):
        result = self.invoke("print('{\"phase\":\"ready\"}')\n", body="""
for($i=0;$i -lt 3;$i++){$null=Invoke-ChatBridgeCommand -Action status -TimeoutSeconds 3}
[GC]::Collect();[GC]::WaitForPendingFinalizers()
$current=[Diagnostics.Process]::GetCurrentProcess()
$current.Refresh();$before=$current.HandleCount
for($i=0;$i -lt 20;$i++){$null=Invoke-ChatBridgeCommand -Action status -TimeoutSeconds 3}
[GC]::Collect();[GC]::WaitForPendingFinalizers()
$current.Refresh();$after=$current.HandleCount
$current.Dispose()
[pscustomobject]@{Before=$before;After=$after}|ConvertTo-Json -Compress
""")
        self.assertLessEqual(result["After"], result["Before"] + 6, result)


if __name__ == "__main__":
    unittest.main()
