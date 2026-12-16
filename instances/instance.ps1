function Get-CodexInstanceLockName {
    param(
        [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'),
        [ValidateSet('Launch', 'Initialize')][string]$Purpose = 'Launch'
    )
    $profile = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $defaultProfile = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.codex1')).TrimEnd('\')
    if ($profile -ieq $defaultProfile) {
        if ($Purpose -eq 'Initialize') { return 'Local\SeerCodexAssistant-Instance-Initialize' }
        return 'Local\Codex1-Timezone-Launch'
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $digest = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($profile.ToLowerInvariant())) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
    return ('Local\SeerCodexAssistant-' + $Purpose + '-' + $digest)
}
. (Join-Path $PSScriptRoot 'desktop.ps1')

function Assert-CodexInstanceStorage {
    param([string]$ProfileDir)
    $nativeErrorPreference=$ErrorActionPreference
    try {
        $ErrorActionPreference='Continue'
        $python=Get-CodexAssistantPython
        $details = @(& $python -X utf8 -B (Join-Path $PSScriptRoot 'storage.py') --profile $ProfileDir 2>&1)
        $exitCode=$LASTEXITCODE
    } finally { $ErrorActionPreference=$nativeErrorPreference }
    if ($exitCode -ne 0) { throw ($details -join "`n") }
}

function Get-Codex1InstanceLayout {
    param(
        [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'),
        [string]$LegacyRoot = (Join-Path $env:USERPROFILE '.cockpit_tools'),
        $DesktopPackage
    )
    $profile = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    if ($profile -ieq [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.codex')).TrimEnd('\')) {
        return [pscustomobject]@{
            ProfileDir=$profile;OwnedRoot=(Join-Path $profile 'assistant-instance');ConfigPath=(Join-Path $profile 'config.toml')
            AppDataDir=(Get-CodexDefaultAppDataDirectory -Package $DesktopPackage);LegacyAppDataDir=(Join-Path $env:APPDATA 'Codex');Ready=$true;Kind='standard'
            SessionId=[Diagnostics.Process]::GetCurrentProcess().SessionId;ConfigSync=$null
            ClientExecutablePattern=('(?i)^'+[regex]::Escape((Join-Path $env:ProgramFiles 'WindowsApps'))+'\\OpenAI\.Codex_[^\\]+\\app\\ChatGPT\.exe$')
        }
    }
    $owned = Join-Path $profile 'assistant-instance'
    $configPath = Join-Path $owned 'instance.json'
    $dataDir = Join-Path $owned 'desktop'
    $normalized = ('\\?\' + $profile).ToLowerInvariant()
    $md5 = [Security.Cryptography.MD5]::Create()
    try { $digest = -join ($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized)) | ForEach-Object { $_.ToString('x2') }) } finally { $md5.Dispose() }
    $legacyData = Join-Path ([IO.Path]::GetFullPath($LegacyRoot)) ('instances\codex-app-data\' + $digest)
    $ready = Test-Path -LiteralPath $configPath -PathType Leaf
    $configSync = $null
    if ($ready) {
        $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($config.schema_version -ne 1 -or $config.profile_dir -ine $profile -or $config.electron_data_dir -ine $dataDir) {
            throw '助手实例配置与当前目录不一致，请检查 instance.json。'
        }
        if (-not (Test-Path -LiteralPath $dataDir -PathType Container)) { throw '助手的独立应用资料目录缺失。' }
        if ($profile -ieq (Join-Path $env:USERPROFILE '.codex1') -and $config.PSObject.Properties['config_sync']) {
            $configSync = $config.config_sync
        }
    } elseif (Test-Path -LiteralPath $owned) {
        throw '发现未完成的助手实例目录，请保留现场并检查后再启动。'
    }
    [pscustomobject]@{
        ProfileDir = $profile; OwnedRoot = $owned; ConfigPath = $configPath
        AppDataDir = $dataDir; LegacyAppDataDir = $legacyData; Ready = $ready; Kind='isolated'; ConfigSync = $configSync
    }
}

function Get-Codex1CommandLineValue {
    param([string]$CommandLine, [string]$Argument, [switch]$Present)
    if (-not $CommandLine) { return $null }
    if (-not ('Codex1.CommandLine' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace Codex1 {
    public static class CommandLine {
        [DllImport("shell32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
        public static extern IntPtr CommandLineToArgvW(string commandLine, out int count);
        [DllImport("kernel32.dll")] public static extern IntPtr LocalFree(IntPtr memory);
    }
}
"@
    }
    $count = 0
    $memory = [Codex1.CommandLine]::CommandLineToArgvW($CommandLine, [ref]$count)
    if ($memory -eq [IntPtr]::Zero) { return $null }
    try {
        $arguments = @()
        for ($i = 0; $i -lt $count; $i++) {
            $arguments += [Runtime.InteropServices.Marshal]::PtrToStringUni([Runtime.InteropServices.Marshal]::ReadIntPtr($memory, $i * [IntPtr]::Size))
        }
        $values = @()
        for ($i = 1; $i -lt $arguments.Count; $i++) {
            if ($arguments[$i] -ieq ('--'+$Argument)) {
                if ($Present) { return $true }
                if ($i + 1 -ge $arguments.Count) { return $null }
                $i++; $values += $arguments[$i]
            } elseif ($arguments[$i].StartsWith(('--'+$Argument+'='), [StringComparison]::OrdinalIgnoreCase)) {
                if ($Present) { return $true }
                $values += $arguments[$i].Substring($Argument.Length+3)
            }
        }
        if ($Present) { return $false }
        if ($values.Count -ne 1) { return $null }
        return $values[0]
    } finally { [void][Codex1.CommandLine]::LocalFree($memory) }
}

function Get-Codex1UserDataDirectory {
    param([string]$CommandLine)
    $value = Get-Codex1CommandLineValue -CommandLine $CommandLine -Argument 'user-data-dir'
    if (-not $value -or -not [IO.Path]::IsPathRooted($value)) { return $null }
    try { [IO.Path]::GetFullPath($value).TrimEnd('\') } catch { return $null }
}

function Test-Codex1InstanceProcess {
    param($Process, $Layout)
    if ($Process.Name -ine 'ChatGPT.exe') { return $false }
    if (-not $Process.CommandLine) { return $false }
    $directory = Get-Codex1UserDataDirectory -CommandLine $Process.CommandLine
    if ($Layout.Kind -eq 'standard') {
        if ($null -eq $Process.SessionId -or $Process.SessionId -ne $Layout.SessionId) { return $false }
        $executable=[string]$Process.ExecutablePath
        if (-not $executable -and $Process.CommandLine -match '^\s*"([^"]+)"') { $executable=$Matches[1] }
        if (-not $executable -or $executable -notmatch $Layout.ClientExecutablePattern) { return $false }
        if ($directory) {
            return ($directory -ieq $Layout.AppDataDir -or $directory.StartsWith($Layout.AppDataDir.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) -or ($Layout.LegacyAppDataDir -and ($directory -ieq $Layout.LegacyAppDataDir -or $directory.StartsWith($Layout.LegacyAppDataDir.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase))))
        }
        return (-not (Get-Codex1CommandLineValue $Process.CommandLine 'type' -Present) -and
            -not (Get-Codex1CommandLineValue $Process.CommandLine 'user-data-dir' -Present))
    }
    return [bool]($directory -and ($directory -ieq $Layout.AppDataDir -or $directory -ieq $Layout.LegacyAppDataDir))
}

function Test-Codex1InstanceMainProcess {
    param($Process,$Layout)
    return ((Test-Codex1InstanceProcess $Process $Layout) -and -not (Get-Codex1CommandLineValue $Process.CommandLine 'type' -Present))
}

function Get-Codex1InstanceProcesses {
    param($Layout)
    @(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe'" | Where-Object {
        Test-Codex1InstanceProcess -Process $_ -Layout $Layout
    })
}
function Assert-Codex1InstanceStopped {
    param($Layout)
    if (@(Get-Codex1InstanceProcesses -Layout $Layout).Count) {
        throw '当前实例正在运行。请先正常关闭该窗口，再从助手启动。'
    }
}

function Assert-Codex1OwnedPath {
    param([string]$Path, [string]$ProfileDir)
    $root = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\') + '\'
    $target = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        throw '实例资料操作目标超出了当前账号目录。'
    }
}

function Initialize-Codex1IndependentInstance {
    param(
        [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'),
        [string]$LegacyRoot = (Join-Path $env:USERPROFILE '.cockpit_tools')
    )
    $mutex = New-Object Threading.Mutex($false, (Get-CodexInstanceLockName -ProfileDir $ProfileDir -Purpose Initialize))
    $held = $false
    $stage = $null
    try {
        try { $held = $mutex.WaitOne([TimeSpan]::FromSeconds(30)) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw '另一个启动器正在准备实例资料，请稍后重试。' }
        $layout = Get-Codex1InstanceLayout -ProfileDir $ProfileDir -LegacyRoot $LegacyRoot
        Assert-Codex1InstanceStopped -Layout $layout
        if ($layout.Ready) { return $layout }
        if (-not (Test-Path -LiteralPath $layout.ProfileDir -PathType Container)) { throw '当前实例资料目录不存在，请先通过助手新增实例。' }
        $stage = Join-Path $layout.ProfileDir ('assistant-instance.pending-' + [Guid]::NewGuid().ToString('N'))
        Assert-Codex1OwnedPath -Path $stage -ProfileDir $layout.ProfileDir
        Assert-Codex1OwnedPath -Path $layout.OwnedRoot -ProfileDir $layout.ProfileDir
        $stageData = Join-Path $stage 'desktop'
        [IO.Directory]::CreateDirectory($stageData) | Out-Null
        $mode = 'fresh'
        if (Test-Path -LiteralPath $layout.LegacyAppDataDir -PathType Container) {
            # Copy user data only after the old instance is closed. Never move the source.
            $null = & robocopy.exe $layout.LegacyAppDataDir $stageData /E /COPY:DAT /DCOPY:DAT /R:1 /W:1 /XJ /XF lockfile SingletonLock SingletonSocket SingletonCookie /NFL /NDL /NJH /NJS /NP 2>&1
            if ($LASTEXITCODE -ge 8) { throw "原应用资料复制失败，旧目录已保留（代码 $LASTEXITCODE）。" }
            Assert-Codex1InstanceStopped -Layout $layout
            $mode = 'copied'
        }
        $config = [ordered]@{
            schema_version = 1; name = 'Codex1'
            profile_dir = $layout.ProfileDir; electron_data_dir = $layout.AppDataDir
            initialization = $mode; initialized_at = [DateTime]::UtcNow.ToString('o')
        }
        [IO.File]::WriteAllText((Join-Path $stage 'instance.json'), ($config | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
        # Both resolved paths are inside this account directory; publish the directory atomically.
        Assert-Codex1OwnedPath -Path $stage -ProfileDir $layout.ProfileDir
        Assert-Codex1OwnedPath -Path $layout.OwnedRoot -ProfileDir $layout.ProfileDir
        Move-Item -LiteralPath $stage -Destination $layout.OwnedRoot
        $stage = $null
        return Get-Codex1InstanceLayout -ProfileDir $ProfileDir -LegacyRoot $LegacyRoot
    } finally {
        if ($stage -and (Test-Path -LiteralPath $stage)) {
            Assert-Codex1OwnedPath -Path $stage -ProfileDir $ProfileDir
            Remove-Item -LiteralPath $stage -Recurse -Force
        }
        if ($held) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}
