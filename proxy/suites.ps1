function Invoke-ProxyEnvironmentRuntime {
    param([string[]]$Arguments, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    $ProfileDir = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $Arguments += @('--state-root', (Join-Path $ProfileDir 'clash-runtime'))
    $project = Split-Path -Parent $PSScriptRoot
    $python = Get-CodexAssistantPython
    # Windows PowerShell treats native stderr as ErrorRecord objects. Collect
    # the whole process output before interpreting its exit status.
    $nativeErrorPreference = $ErrorActionPreference
    $consoleEncoding = [Console]::OutputEncoding
    try {
        $ErrorActionPreference = 'Continue'
        [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
        $output = @(& $python -X utf8 -B (Join-Path $PSScriptRoot 'runtime.py') @Arguments 2>&1)
        $code = $LASTEXITCODE
    } finally {
        [Console]::OutputEncoding = $consoleEncoding
        $ErrorActionPreference = $nativeErrorPreference
    }
    $raw = ($output | ForEach-Object { [string]$_ }) -join "`n"
    try { $result = $raw | ConvertFrom-Json -ErrorAction Stop } catch {
        if ($code -ne 0 -and $raw.Trim()) { throw $raw.Trim() }
        throw ("线路组件未返回有效结果（退出码 $code）。`n" + $raw.Trim())
    }
    if ($code -ne 0 -or $result.Status -eq 'failed') { throw $result.Message }
    return $result
}

function Get-Codex1EnvironmentCandidates {
    param([string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'), [switch]$Refresh)
    $arguments = @('list')
    if ($Refresh) { $arguments += '--refresh' }
    $result = Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments $arguments
    return @($result.Candidates)
}

function Stop-Codex1Environment {
    param([string]$SessionId, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    if ($SessionId) { Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('stop', '--session', $SessionId) | Out-Null }
}

function New-Codex1Environment {
    param([Parameter(Mandatory = $true)][string]$EnvironmentId, [string]$TimeZone, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    $session = Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('start', '--environment', $EnvironmentId, '--owner-pid', [string]$PID)
    try {
        if (-not $session.Label -or -not $session.ExpectedCountry) { throw '所选套装未返回线路信息，请刷新后重试。' }
        $geo = Get-CodexProxyGeoInfo -Port $session.Port
        if (-not $geo) { throw '无法确认所选线路的出口和时区，请检查节点连通性后重试。' }
        if ($geo.Country -ne $session.ExpectedCountry) { throw "所选线路预期出口为 $($session.ExpectedCountry)，实际为 $($geo.Country)，请检查线路后重试。" }
        $zone = if ($TimeZone) { $TimeZone } else { $geo.TimeZone }
        if(-not $zone){throw '所选线路未返回时区。'}
        $location = (@($geo.City, $geo.Country) | Where-Object { $_ }) -join ', '
        Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('remember', '--session', $session.SessionId, '--owner-pid', [string]$PID, '--environment', $EnvironmentId, '--timezone', $zone, '--ip', $geo.Ip, '--location', $location) | Out-Null
        [pscustomobject]@{
            ProfileDir = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\'); EnvironmentId = $EnvironmentId; Label = $session.Label; Source = $session.Source; Region = $session.Region; ExpectedCountry = $session.ExpectedCountry
            SessionId = $session.SessionId; Port = $session.Port
            TimeZone = $zone; GeoIp = $geo.Ip; GeoLocation = $location
            EnginePid = $session.EnginePid; SupervisorPid = $session.SupervisorPid
        }
    } catch {
        Stop-Codex1Environment -ProfileDir $ProfileDir -SessionId $session.SessionId
        throw
    }
}

function Test-Codex1Environment {
    param([string]$EnvironmentId, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    $environment = New-Codex1Environment -ProfileDir $ProfileDir -EnvironmentId $EnvironmentId
    try {
        [pscustomobject]@{
            Status = 'validated'; ProfileDir = $environment.ProfileDir; EnvironmentId = $EnvironmentId; Label = $environment.Label
            TimeZone = $environment.TimeZone; GeoIp = $environment.GeoIp; GeoLocation = $environment.GeoLocation
        }
    } finally {
        Stop-Codex1Environment -ProfileDir $ProfileDir -SessionId $environment.SessionId
    }
}

function Connect-Codex1EnvironmentOwner {
    param([string]$SessionId, [int]$OwnerPid, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('attach', '--session', $SessionId, '--owner-pid', [string]$OwnerPid) | Out-Null
}
