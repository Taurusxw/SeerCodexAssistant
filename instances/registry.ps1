. (Join-Path $PSScriptRoot 'instance.ps1')

function Get-CodexAssistantStorePath {
    param([string]$StorePath)
    if (-not $StorePath) { $StorePath = Join-Path $env:LOCALAPPDATA 'SeerCodexAssistant\instances.json' }
    [IO.Path]::GetFullPath($StorePath)
}

function Get-CodexAssistantPresetInstances {
    @(
        [pscustomobject]@{Id='codex';Name='Codex';ProfileDir=(Join-Path $env:USERPROFILE '.codex');Kind='standard'},
        [pscustomobject]@{Id='codex1';Name='Codex1';ProfileDir=(Join-Path $env:USERPROFILE '.codex1');Kind='isolated'}
    )
}

function Get-CodexAssistantRegistry {
    param([string]$StorePath)
    $path = Get-CodexAssistantStorePath $StorePath
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ schema_version=1; selected_id='codex'; instances=@(Get-CodexAssistantPresetInstances) }
    }
    $registry = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($registry.schema_version -ne 1 -or -not @($registry.instances).Count) { throw '实例登记文件无效，请检查 instances.json。' }
    $ids = @{}; $names = @{}
    foreach ($entry in $registry.instances) {
        if (-not $entry.Id -or -not $entry.Name -or -not $entry.ProfileDir -or $ids.ContainsKey([string]$entry.Id) -or $names.ContainsKey([string]$entry.Name)) { throw '实例登记包含缺失或重复的资料。' }
        $ids[[string]$entry.Id] = $true; $names[[string]$entry.Name] = $true
    }
    $registry.instances = @(Get-CodexAssistantPresetInstances) + @(foreach ($entry in $registry.instances) {
        if ($entry.Id -notin @('codex','codex1')) {
            [pscustomobject]@{Id=$entry.Id;Name=$entry.Name;ProfileDir=$entry.ProfileDir;Kind='isolated'}
        }
    })
    if ($registry.selected_id -notin @($registry.instances.Id)) { throw '实例登记中找不到上次选择，请检查 instances.json。' }
    return $registry
}

function Get-CodexAssistantInstances {
    param([string]$StorePath)
    (Get-CodexAssistantRegistry $StorePath).instances
}

function Get-CodexAssistantRegisteredInstances {
    param([string]$StorePath)
    (Get-CodexAssistantRegistry $StorePath).instances | ForEach-Object { [pscustomobject]@{ Id=$_.Id; Name=$_.Name; ProfileDir=$_.ProfileDir } }
}

function Get-CodexAssistantSelectedInstance {
    param([string]$StorePath)
    $registry = Get-CodexAssistantRegistry $StorePath
    $registry.instances | Where-Object Id -eq $registry.selected_id
}

function Invoke-CodexAssistantRegistryWrite {
    param([string]$StorePath, [scriptblock]$Action, [switch]$NoWait)
    $path = Get-CodexAssistantStorePath $StorePath
    $mutex = New-Object Threading.Mutex($false, (Get-CodexInstanceLockName -ProfileDir $path -Purpose Initialize))
    $held = $false
    try {
        $wait=if($NoWait){[TimeSpan]::Zero}else{[TimeSpan]::FromSeconds(30)}
        try { $held = $mutex.WaitOne($wait) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw '另一个窗口正在更新实例登记，请稍后重试。' }
        & $Action $path
    } finally { if ($held) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
}

function Save-CodexAssistantRegistry {
    param($Registry, [string]$StorePath)
    $directory = Split-Path -Parent $StorePath
    [IO.Directory]::CreateDirectory($directory) | Out-Null
    $pending = Join-Path $directory ('instances.pending-' + [Guid]::NewGuid().ToString('N'))
    $backup = $pending + '.backup'
    try {
        $entries = @($Registry.instances | ForEach-Object { [ordered]@{ Id=$_.Id; Name=$_.Name; ProfileDir=$_.ProfileDir } })
        $json = [ordered]@{ schema_version=1; selected_id=$Registry.selected_id; instances=$entries } | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($pending, $json, (New-Object Text.UTF8Encoding($false)))
        if ([IO.File]::Exists($StorePath)) { [IO.File]::Replace($pending, $StorePath, $backup) } else { [IO.File]::Move($pending, $StorePath) }
    } finally { if ([IO.File]::Exists($pending)) { [IO.File]::Delete($pending) }; if ([IO.File]::Exists($backup)) { [IO.File]::Delete($backup) } }
}

function Assert-CodexAssistantInstanceName {
    param([string]$Name, $Registry, [string]$ExceptId)
    if (-not $Name -or $Name.Length -gt 32 -or $Name.Trim().Length -ne $Name.Length -or $Name -match '\p{Cc}') { throw '实例名称须为 1–32 个字符，不能包含控制字符或首尾空格。' }
    if (@($Registry.instances | Where-Object { $_.Id -ne $ExceptId -and $_.Name -ieq $Name }).Count) { throw '该实例名称已使用，请换一个名称。' }
}

function Get-CodexAssistantSafeProfilePath {
    param([string]$ProfileDir)
    if ($ProfileDir -notmatch '^[A-Za-z]:\\' -or $ProfileDir -match '[~/]' -or $ProfileDir -match '[\x00-\x1f]') { throw '请选择本机磁盘上的完整资料目录。' }
    foreach ($part in $ProfileDir.Substring(3).Split('\')) {
        if ($part -and ($part -match '[. ]$' -or $part -match '[:*?"<>|]' -or $part -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)')) { throw '资料目录包含路径别名或无效名称。' }
    }
    $full = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    if ($full.Length -le 3) { throw '资料目录不能是磁盘根目录。' }
    if (-not ('CodexAssistant.NativePaths' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
namespace CodexAssistant {
 public static class NativePaths {
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] public static extern uint QueryDosDevice(string name, StringBuilder target, int length);
 }
}
"@
    }
    $device = New-Object Text.StringBuilder 1024
    if ([CodexAssistant.NativePaths]::QueryDosDevice($full.Substring(0,2), $device, $device.Capacity) -eq 0 -or $device.ToString() -notmatch '^\\Device\\HarddiskVolume') { throw '资料目录须位于本机磁盘，不能使用映射或替代盘符。' }
    $current = $full
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '资料路径必须是普通目录，不能经过链接或联接点。' }
        }
        $current = Split-Path -Parent $current
    }
    return $full
}

function Test-CodexAssistantPathOverlap {
    param([string]$First, [string]$Second)
    $a = [IO.Path]::GetFullPath($First).TrimEnd('\')
    $b = [IO.Path]::GetFullPath($Second).TrimEnd('\')
    return ($a -ieq $b -or $a.StartsWith($b + '\', [StringComparison]::OrdinalIgnoreCase) -or $b.StartsWith($a + '\', [StringComparison]::OrdinalIgnoreCase))
}

function Get-CodexAssistantInstanceDefaults {
    param([string]$StorePath)
    $registry = Get-CodexAssistantRegistry $StorePath
    $number = 2
    do {
        $name = 'Codex' + $number
        $profile = Join-Path $env:USERPROFILE ('.codex' + $number)
        $used = @( $registry.instances | Where-Object { $_.Name -ieq $name -or (Test-CodexAssistantPathOverlap $_.ProfileDir $profile) } ).Count -or (Test-Path -LiteralPath $profile)
        $number++
    } while ($used)
    [pscustomobject]@{ Name=$name; ProfileDir=$profile }
}

function Select-CodexAssistantInstance {
    param([Parameter(Mandatory=$true)][string]$Id, [string]$StorePath)
    Invoke-CodexAssistantRegistryWrite -NoWait $StorePath {
        param($path)
        $registry = Get-CodexAssistantRegistry $path
        $entry = $registry.instances | Where-Object Id -eq $Id
        if (-not $entry) { throw '找不到要切换的实例。' }
        $registry.selected_id = $entry.Id
        Save-CodexAssistantRegistry $registry $path
        $entry
    }
}

function Rename-CodexAssistantInstance {
    param([Parameter(Mandatory=$true)][string]$Id, [Parameter(Mandatory=$true)][string]$Name, [string]$StorePath)
    Invoke-CodexAssistantRegistryWrite $StorePath {
        param($path)
        $registry = Get-CodexAssistantRegistry $path
        $entry = @($registry.instances | Where-Object { $_.Id -eq $Id })
        if ($entry.Count -ne 1) { throw '找不到要命名的实例。' }
        Assert-CodexAssistantInstanceName $Name $registry $Id
        $entry[0].Name = $Name
        Save-CodexAssistantRegistry $registry $path
        $entry[0]
    }
}

function New-CodexAssistantInstance {
    param([Parameter(Mandatory=$true)][string]$Name, [Parameter(Mandatory=$true)][string]$ProfileDir, [string]$StorePath, [switch]$NoWait)
    Invoke-CodexAssistantRegistryWrite -StorePath $StorePath -NoWait:$NoWait -Action {
        param($path)
        $registry = Get-CodexAssistantRegistry $path
        Assert-CodexAssistantInstanceName $Name $registry
        $profile = Get-CodexAssistantSafeProfilePath $ProfileDir
        if (Test-CodexAssistantPathOverlap $profile (Join-Path $env:USERPROFILE '.codex')) { throw '资料目录不能与普通 Codex 的目录重叠。' }
        foreach ($entry in $registry.instances) {
            if (Test-CodexAssistantPathOverlap $profile $entry.ProfileDir) { throw '资料目录不能与已有实例相同或相互嵌套。' }
        }
        if ((Test-Path -LiteralPath $profile) -and @(Get-ChildItem -LiteralPath $profile -Force).Count) { throw '新实例需要新的或空的资料目录。' }
        $mutex = New-Object Threading.Mutex($false, (Get-CodexInstanceLockName $profile -Purpose Initialize))
        $held = $false; $createdDirectories = @(); $configPath = $null; $configText = $null
        try {
            $wait=if($NoWait){[TimeSpan]::Zero}else{[TimeSpan]::FromSeconds(30)}
            try { $held = $mutex.WaitOne($wait) } catch [Threading.AbandonedMutexException] { $held = $true }
            if (-not $held) { throw '另一个窗口正在创建此实例，请稍后重试。' }
            $null = Get-CodexAssistantSafeProfilePath $profile
            if ((Test-Path -LiteralPath $profile) -and @(Get-ChildItem -LiteralPath $profile -Force).Count) { throw '新实例需要新的或空的资料目录。' }
            $missing = @(); $cursor = $profile
            while (-not (Test-Path -LiteralPath $cursor)) { $missing += $cursor; $cursor = Split-Path -Parent $cursor }
            for ($i=$missing.Count-1; $i -ge 0; $i--) { [IO.Directory]::CreateDirectory($missing[$i]) | Out-Null; $createdDirectories += $missing[$i] }
            $owned = Join-Path $profile 'assistant-instance'
            $stage = Join-Path $profile ('assistant-instance.pending-' + [Guid]::NewGuid().ToString('N'))
            $data = Join-Path $stage 'desktop'
            [IO.Directory]::CreateDirectory($stage) | Out-Null; $createdDirectories += $stage
            [IO.Directory]::CreateDirectory($data) | Out-Null; $createdDirectories += $data
            $configText = [ordered]@{ schema_version=1; name=$Name; profile_dir=$profile; electron_data_dir=(Join-Path $owned 'desktop'); initialization='fresh'; initialized_at=[DateTime]::UtcNow.ToString('o') } | ConvertTo-Json
            $configPath = Join-Path $stage 'instance.json'
            [IO.File]::WriteAllText($configPath, $configText, (New-Object Text.UTF8Encoding($false)))
            [IO.Directory]::Move($stage, $owned)
            $createdDirectories = @($createdDirectories | ForEach-Object { if ($_ -eq $stage) { $owned } elseif ($_ -eq $data) { Join-Path $owned 'desktop' } else { $_ } })
            $configPath = Join-Path $owned 'instance.json'
            $entry = [pscustomobject]@{ Id=[Guid]::NewGuid().ToString('N'); Name=$Name; ProfileDir=$profile }
            $registry.instances = @($registry.instances) + $entry
            $registry.selected_id = $entry.Id
            Save-CodexAssistantRegistry $registry $path
            $createdDirectories = @(); $configPath = $null
            return $entry
        } finally {
            if ($configPath -and [IO.File]::Exists($configPath) -and [IO.File]::ReadAllText($configPath) -ceq $configText) { [IO.File]::Delete($configPath) }
            for ($i=$createdDirectories.Count-1; $i -ge 0; $i--) {
                $directory = $createdDirectories[$i]
                if ([IO.Directory]::Exists($directory) -and -not @(Get-ChildItem -LiteralPath $directory -Force).Count) { [IO.Directory]::Delete($directory) }
            }
            if ($held) { $mutex.ReleaseMutex() }; $mutex.Dispose()
        }
    }
}
