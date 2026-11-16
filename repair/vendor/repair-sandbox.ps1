function Start-CodexSandboxRepairProcess {
    param([string]$CliPath, [string]$ConfigRoot, [string]$WorkingDirectory)
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $CliPath
    # Setup requires a managed profile, independent of the user's active Full Access mode.
    $info.Arguments = 'app-server --stdio -c sandbox_mode=workspace-write -c default_permissions=:workspace -c sandbox_workspace_write.network_access=false'
    $info.WorkingDirectory = $WorkingDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = New-Object Text.UTF8Encoding($false)
    $info.StandardErrorEncoding = New-Object Text.UTF8Encoding($false)
    $info.EnvironmentVariables['CODEX_HOME'] = $ConfigRoot
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $info
    try {
        if (-not $process.Start()) { throw '无法启动官方沙盒修复接口。' }
        return $process
    }
    catch { $process.Dispose(); throw }
}

function Send-CodexSandboxRepairMessage {
    param($Session, $Message)
    $Session.Input.WriteLine((ConvertTo-Json -InputObject $Message -Depth 12 -Compress))
    $Session.Input.Flush()
}

function Receive-CodexSandboxRepairMessage {
    param($Session, [int]$Id = 0, [string]$Method, [int]$TimeoutSeconds = 15)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        for ($i = 0; $i -lt $Session.Messages.Count; $i++) {
            $message = $Session.Messages[$i]
            $matches = if ($Method) { $message.ContainsKey('method') -and $message.method -eq $Method }
                else { $message.ContainsKey('id') -and $message.id -eq $Id }
            if ($matches) {
                $Session.Messages.RemoveAt($i)
                if ($message.ContainsKey('error')) { throw ('官方沙盒接口返回错误：{0}' -f $message.error.message) }
                return $message
            }
        }
        if ($null -eq $Session.PendingRead) { $Session.PendingRead = $Session.Process.StandardOutput.ReadLineAsync() }
        if (-not $Session.PendingRead.Wait(200)) { continue }
        $line = $Session.PendingRead.Result
        $Session.PendingRead = $null
        if ($null -eq $line) { throw '官方沙盒修复接口提前退出，请查看 Codex 的 Windows 设置记录。' }
        # Newer app-server builds emit unrelated notifications with large millisecond timestamps.
        # Ignore notifications before JavaScriptSerializer sees them; PS 5.1 cannot deserialize those integers.
        if ($line -notmatch '"id"\s*:' -and $line -notmatch '"method"\s*:\s*"windowsSandbox/setupCompleted"') { continue }
        try { $message = $Session.Json.DeserializeObject($line) }
        catch { throw '官方沙盒接口返回了无法识别的数据，当前版本需要适配。' }
        if ($message.ContainsKey('id') -or ($message.ContainsKey('method') -and $message.method -eq 'windowsSandbox/setupCompleted')) {
            [void]$Session.Messages.Add($message)
        }
    }
    throw ('等待官方沙盒接口超时（{0} 秒）。请完成 Windows 授权窗口后重试。' -f $TimeoutSeconds)
}

function Invoke-CodexSandboxRepairSession {
    param([string]$CliPath, [string]$ConfigRoot, [string]$ProbeRoot, [int]$SetupTimeoutSeconds = 120)
    # PS 5.1 ConvertFrom-Json rejects project keys that differ only in case.
    Add-Type -AssemblyName System.Web.Extensions
    $json = New-Object Web.Script.Serialization.JavaScriptSerializer
    $json.MaxJsonLength = 16777216
    $process = Start-CodexSandboxRepairProcess -CliPath $CliPath -ConfigRoot $ConfigRoot -WorkingDirectory $ProbeRoot
    # Drain stderr independently so a full error pipe cannot block JSON-RPC replies.
    $stderr = $process.StandardError.ReadToEndAsync()
    # Windows PowerShell 5.1 has no ProcessStartInfo.StandardInputEncoding property.
    $inputWriter = New-Object IO.StreamWriter($process.StandardInput.BaseStream,(New-Object Text.UTF8Encoding($false)))
    $session = [pscustomobject]@{ Process = $process; Input = $inputWriter; Json=$json; PendingRead = $null; Messages = (New-Object 'System.Collections.Generic.List[object]') }
    try {
        Send-CodexSandboxRepairMessage $session @{ id=1; method='initialize'; params=@{ clientInfo=@{ name='codex_manual_sandbox_repair'; title='Codex Sandbox Repair'; version='1.1.5' }; capabilities=@{ experimentalApi=$true } } }
        $null = Receive-CodexSandboxRepairMessage $session -Id 1
        Send-CodexSandboxRepairMessage $session @{ method='initialized' }
        Send-CodexSandboxRepairMessage $session @{ id=2; method='config/read'; params=@{ includeLayers=$false; cwd=$ProbeRoot } }
        $configReply = Receive-CodexSandboxRepairMessage $session -Id 2
        $config = $configReply.result.config
        if (($config.ContainsKey('default_permissions') -and $config.default_permissions -and $config.default_permissions -ne ':workspace') -or
            ($config.ContainsKey('sandbox_mode') -and $config.sandbox_mode -and $config.sandbox_mode -ne 'workspace-write')) {
            throw '修复子进程未使用受管理的工作区权限，已停止初始化；请检查当前版本的权限配置兼容性。'
        }
        $mode = 'elevated'
        if ($config.ContainsKey('windows') -and $null -ne $config.windows -and $config.windows.ContainsKey('sandbox') -and $config.windows.sandbox) {
            $mode = [string]$config.windows.sandbox
        }
        if ($mode -notin @('elevated','unelevated')) { throw '当前 Windows 沙盒模式需要适配，已保留原设置。' }
        Send-CodexSandboxRepairMessage $session @{ id=3; method='windowsSandbox/setupStart'; params=@{ mode=$mode; cwd=$ProbeRoot } }
        $started = Receive-CodexSandboxRepairMessage $session -Id 3
        if (-not $started.result.started) { throw '官方 Windows 沙盒初始化未启动。' }
        $completed = Receive-CodexSandboxRepairMessage $session -Method 'windowsSandbox/setupCompleted' -TimeoutSeconds $SetupTimeoutSeconds
        if (-not $completed.params.success) { throw ('官方 Windows 沙盒初始化失败：{0}' -f $completed.params.error) }

        $probe = @'
$ErrorActionPreference = 'Stop'
$probe = Join-Path (Get-Location).Path ('.codex-sandbox-probe-' + [Guid]::NewGuid().ToString('N') + '.tmp')
$created = $false
try {
    $stream = [IO.File]::Open($probe,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    $created = $true
    try { $bytes = [Text.Encoding]::UTF8.GetBytes('codex-sandbox-write-probe'); $stream.Write($bytes,0,$bytes.Length) }
    finally { $stream.Dispose() }
    if ([IO.File]::ReadAllText($probe) -cne 'codex-sandbox-write-probe') { throw '沙盒探针读回内容不一致。' }
}
finally {
    if ($created) { [IO.File]::Delete($probe) }
    if ([IO.File]::Exists($probe)) { throw '沙盒探针清理未完成。' }
}
Write-Output 'CODEX_SANDBOX_RW_OK'
'@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe))
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        Send-CodexSandboxRepairMessage $session @{ id=4; method='command/exec'; params=@{
            command=@($powershell,'-NoLogo','-NoProfile','-NonInteractive','-EncodedCommand',$encoded)
            cwd=$ProbeRoot; sandboxPolicy=@{ type='workspaceWrite'; writableRoots=@($ProbeRoot); networkAccess=$false }; timeoutMs=15000
        } }
        $executed = Receive-CodexSandboxRepairMessage $session -Id 4 -TimeoutSeconds 45
        if ($executed.result.exitCode -ne 0 -or ([string]$executed.result.stdout).Trim() -cne 'CODEX_SANDBOX_RW_OK') {
            throw ('沙盒文件读写验证失败（退出码 {0}）：{1}' -f $executed.result.exitCode,([string]$executed.result.stderr).Trim())
        }
        return [pscustomobject]@{ Mode=$mode; SetupPermissionProfile=':workspace'; SetupCompleted=$true; ReadWriteVerified=$true; ProbeRoot=$ProbeRoot }
    }
    finally {
        try { $inputWriter.Dispose(); $process.StandardInput.Close() } catch { }
        # Only the helper created above belongs to this tool; active Codex tasks stay running.
        if (-not $process.WaitForExit(3000)) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose()
    }
}

function Repair-CodexSandbox {
    param([string]$CliPath, [string]$ConfigRoot, [string]$StateRoot, [string]$RunRoot)
    if (-not $CliPath -or -not [IO.File]::Exists($CliPath)) { throw '未找到可用的官方 CLI，需先修复官方运行文件。' }
    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $aclResult = 'failed'
    try {
        $raw = & $powershell -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'sandbox-repair.ps1') -Mode Repair -ConfigRoot $ConfigRoot -StateRoot $StateRoot
        if ($LASTEXITCODE -eq 0) { $acl = ($raw -join "`n") | ConvertFrom-Json; $aclResult = [string]$acl.Result }
    }
    catch { $aclResult = 'failed' }
    # Official setup can create a missing directory or request elevation after a limited ACL attempt.
    $probeRoot = Join-Path $RunRoot 'sandbox-probe'
    $null = New-Item -ItemType Directory -Path $probeRoot -Force
    $result = Invoke-CodexSandboxRepairSession -CliPath $CliPath -ConfigRoot $ConfigRoot -ProbeRoot $probeRoot
    $state = if ($aclResult -eq 'healthy') { 'ok' } else { 'fixed' }
    Add-RepairResult 'Windows 沙盒' $state '官方初始化完成，沙盒测试目录的文件创建、读回和清理验证通过。'
    # Codex may lock helper ACLs again during setup. Success follows the native setup event and execution probe.
    return [pscustomobject]@{ AclResult=$aclResult; Mode=$result.Mode; SetupPermissionProfile=$result.SetupPermissionProfile; SetupCompleted=$result.SetupCompleted; ReadWriteVerified=$result.ReadWriteVerified; ProbeRoot=$probeRoot }
}
