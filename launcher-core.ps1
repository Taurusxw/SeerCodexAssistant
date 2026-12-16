$ErrorActionPreference = 'Stop'

# Desktop workers may inherit PowerShell 7's module paths while running on 5.1.
# Load the utility module from this host so file-integrity checks are available.
$hostModules = [IO.Path]::Combine($PSHOME, 'Modules')
$env:PSModulePath = (@($hostModules) + @($env:PSModulePath -split ';' | Where-Object { $_ -and $_ -ine $hostModules })) -join ';'
Import-Module ([IO.Path]::Combine($hostModules, 'Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1')) -ErrorAction Stop

. (Join-Path $PSScriptRoot 'diagnostics\events.ps1')
$script:CodexAssistantPortableRoot=$null

function Get-CodexAssistantPython {
    if($script:CodexAssistantPortableRoot){
        $python=Join-Path $script:CodexAssistantPortableRoot 'runtime\python\python.exe'
        if(-not [IO.File]::Exists($python)){throw '便携版的 Python 运行文件缺失。'}
        return $python
    }
    $configuration=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'strict-network\.venv\pyvenv.cfg')
    $python=($configuration|Where-Object {$_ -like 'executable = *'}|Select-Object -First 1) -replace '^executable = ',''
    if(-not $python -or -not (Test-Path -LiteralPath $python -PathType Leaf)){throw '助手的 Python 运行环境不可用。'}
    return $python
}

function Restore-CodexOfficialModels {
    param([string]$ProfileDir)
    $python=Get-CodexAssistantPython
    $raw=& $python -X utf8 -B (Join-Path $PSScriptRoot 'instances\official_models.py') --profile $ProfileDir
    if($LASTEXITCODE -ne 0){throw '恢复官方模型目录未完成，原配置已保留；请核对模型配置。'}
    $raw|ConvertFrom-Json
}

function Sync-Codex1LaunchSettings {
    param($Layout)
    $python = [string]$Layout.ConfigSync.python
    $owner = [string]$Layout.ConfigSync.owner
    if (-not [IO.Path]::IsPathRooted($python) -or -not (Test-Path -LiteralPath $python -PathType Leaf)) {
        throw 'Codex1 配置同步的 Python 环境不可用。'
    }
    if (-not [IO.Path]::IsPathRooted($owner) -or -not (Test-Path -LiteralPath (Join-Path $owner 'AGENTS.md') -PathType Leaf)) {
        throw '找不到 Codex1 配置同步所用的 SeerAgentMD 项目。'
    }
    Write-Progress -Id 10 -Activity '启动环境' -Status '从 Codex 主实例同步配置' -PercentComplete 92
    Push-Location -LiteralPath $owner
    try {
        $result = & $python -I -B -X utf8 (Join-Path $PSScriptRoot 'instances\config_sync.py') --profile $Layout.ProfileDir
        if ($LASTEXITCODE -ne 0) {
            $detail = try { ($result | ConvertFrom-Json -ErrorAction Stop).error } catch { '' }
            if (-not $detail) { $detail = '配置同步程序未能完成。' }
            throw "Codex1 配置同步失败。$detail"
        }
    } finally {
        Pop-Location
    }
    Assert-CodexInstanceStorage -ProfileDir $Layout.ProfileDir
}

function Assert-Codex1TimeZone {
    param([Parameter(Mandatory = $true)][string]$Value)
    if ($Value -notmatch '^[A-Za-z0-9._+-]+(?:/[A-Za-z0-9._+-]+)*$') {
        throw 'TimeZone must be an IANA name such as America/Los_Angeles or UTC.'
    }
    $probe = @'
import sys
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
try:
    ZoneInfo(sys.argv[1])
except (ZoneInfoNotFoundError, ValueError):
    sys.exit(1)
'@
    $python=Get-CodexAssistantPython
    & $python -c $probe $Value
    if ($LASTEXITCODE -ne 0) { throw "Unknown IANA timezone: $Value. Check the timezone name and Python tzdata installation." }
}

function Get-Codex1CockpitContext {
    param([string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'), [switch]$AllowMissingProxyPorts)

    $profileFull = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $cockpitDir = Join-Path $env:USERPROFILE '.cockpit_tools'
    $instancesPath = Join-Path $cockpitDir 'codex_instances.json'
    $portsPath = Join-Path $cockpitDir 'codex-proxy-desktop-ports.json'
    if (-not (Test-Path -LiteralPath $instancesPath -PathType Leaf)) {
        throw "Cockpit instance configuration was not found: $instancesPath"
    }
    if (-not $AllowMissingProxyPorts -and -not (Test-Path -LiteralPath $portsPath -PathType Leaf)) {
        throw "Cockpit proxy port configuration was not found: $portsPath"
    }

    $store = Get-Content -LiteralPath $instancesPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $instances = @($store.instances | Where-Object {
        [IO.Path]::GetFullPath($_.userDataDir).TrimEnd('\') -ieq $profileFull
    })
    if ($instances.Count -ne 1) {
        throw "Expected exactly one Cockpit instance using $profileFull."
    }
    $portMap = @{}
    if (Test-Path -LiteralPath $portsPath -PathType Leaf) {
        $portsDocument = Get-Content -LiteralPath $portsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($property in $portsDocument.ports.PSObject.Properties) {
            $port = 0
            if ([int]::TryParse([string]$property.Value, [ref]$port)) {
                $portMap[[string]$property.Name] = $port
            }
        }
    }
    [pscustomobject]@{
        CockpitDir = $cockpitDir
        ProfileDir = $profileFull
        Store = $store
        CurrentInstance = $instances[0]
        DefaultAccountId = [string]$store.defaultSettings.bindAccountId
        PortMap = $portMap
    }
}

function Test-CodexProxyPortListening {
    param([int]$Port)
    if ($Port -lt 1 -or $Port -gt 65535) { return $false }
    return @(
        Get-NetTCPConnection -LocalAddress 127.0.0.1 -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    ).Count -gt 0
}

function Get-CodexProxyGeoInfo {
    param([int]$Port)
    if ($Port -lt 1 -or $Port -gt 65535) { return $null }
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) { return $null }
    # A listening worker may still be establishing its first upstream connection.
    # Share the original eight seconds across two attempts on the same listener.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    foreach ($attempt in 1,2) {
        if ($attempt -eq 2) { Start-Sleep -Milliseconds 250 }
        $timeout = [Math]::Floor(8 - $clock.Elapsed.TotalSeconds)
        if ($timeout -lt 1) { break }
        if ($attempt -eq 1) { $timeout = 5 }
        try {
            # An empty list with a separator survives native argument binding on Windows PowerShell.
            $raw = (& $curl.Source --disable --max-time $timeout --fail --silent --noproxy ',' --socks5-hostname "127.0.0.1:$Port" 'https://ipinfo.io/json' 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or -not $raw) { continue }
            $data = $raw | ConvertFrom-Json -ErrorAction Stop
            $address = $null
            if (-not [Net.IPAddress]::TryParse([string]$data.ip,[ref]$address) -or
                [string]$data.country -cnotmatch '^[A-Z]{2}$' -or
                [string]::IsNullOrWhiteSpace([string]$data.timezone)) { continue }
            return [pscustomobject]@{
                Ip = [string]$data.ip
                City = [string]$data.city
                Region = [string]$data.region
                Country = [string]$data.country
                TimeZone = [string]$data.timezone
                Organization = [string]$data.org
            }
        } catch { continue }
    }
    return $null
}

function Get-Codex1ProxyCandidates {
    param([string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))

    $context = Get-Codex1CockpitContext -ProfileDir $ProfileDir
    $currentAccountId = [string]$context.CurrentInstance.bindAccountId
    $defaultAccountId = [string]$context.DefaultAccountId
    $definitions = @(
        [pscustomobject]@{
            Id = 'native'
            Label = '本实例代理'
            Description = '沿用 .codex1 当前绑定的 Cockpit 代理'
            AccountId = $currentAccountId
            TimeZone = 'America/Los_Angeles'
            Kind = 'native'
        }
        [pscustomobject]@{
            Id = 'singapore'
            Label = '默认账号代理'
            Description = '使用 Cockpit 当前默认账号对应的代理'
            AccountId = $defaultAccountId
            TimeZone = 'Asia/Singapore'
            Kind = 'alternate'
        }
    )
    $seen = @{}
    foreach ($definition in $definitions) {
        if ([string]::IsNullOrWhiteSpace($definition.AccountId) -or $seen.ContainsKey($definition.AccountId)) { continue }
        $seen[$definition.AccountId] = $true
        $port = 0
        if ($context.PortMap.ContainsKey($definition.AccountId)) { $port = [int]$context.PortMap[$definition.AccountId] }
        $online = Test-CodexProxyPortListening -Port $port
        $geo = if ($online) { Get-CodexProxyGeoInfo -Port $port } else { $null }
        $timeZone = if ($geo) { $geo.TimeZone } else { $definition.TimeZone }
        $label = $definition.Label
        $description = $definition.Description
        if ($geo) {
            $location = @($geo.City, $geo.Region, $geo.Country) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
            $description = "$description · 出口 $($geo.Ip) · $($location -join ', ') · $($geo.TimeZone)"
        } elseif ($online) {
            $description = "$description · 出口地区检测失败，保留预设时区 $($definition.TimeZone)"
        }
        [pscustomobject]@{
            Id = $definition.Id
            Label = $label
            Description = $description
            Summary = if ($online -and -not $geo) { "$($definition.Description)；出口地区检测失败，使用预设时区 $($definition.TimeZone)" } else { $definition.Description }
            AccountId = $definition.AccountId
            TimeZone = $timeZone
            ExpectedTimeZone = $definition.TimeZone
            GeoIp = if ($geo) { $geo.Ip } else { $null }
            GeoTimeZone = if ($geo) { $geo.TimeZone } else { $null }
            GeoLocation = if ($geo) { (@($geo.City, $geo.Country) | Where-Object { $_ }) -join ', ' } elseif ($online) { '地区检测失败' } else { '待检测' }
            GeoIpText = if ($geo) { $geo.Ip } elseif ($online) { '未获取' } else { '待检测' }
            Kind = $definition.Kind
            Port = $port
            PortText = if ($port -gt 0) { "127.0.0.1:$port" } else { '未分配端口' }
            Online = $online
            IsSelectable = $online
            StatusText = if ($online) { '代理在线' } else { '代理未监听' }
            StatusBrush = if ($online) { '#14734E' } else { '#9A5700' }
        }
    }
}

. (Join-Path $PSScriptRoot 'proxy\suites.ps1')
. (Join-Path $PSScriptRoot 'instances\lifecycle.ps1')
. (Join-Path $PSScriptRoot 'instances\run-state.ps1')
. (Join-Path $PSScriptRoot 'instances\registry.ps1')
. (Join-Path $PSScriptRoot 'instances\taskbar.ps1')
. (Join-Path $PSScriptRoot 'standalone-helper\package-launcher.ps1')

. (Join-Path $PSScriptRoot 'instances\launch-runtime.ps1')
