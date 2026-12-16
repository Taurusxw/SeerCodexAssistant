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

function Invoke-CodexBuildWithProxy {
    param([Parameter(Mandatory=$true)][scriptblock]$Action, [int]$Port, [string]$EnvironmentId, [string]$RouteProfileDir)
    $session = $null
    $previous = @{}
    try {
        if ($EnvironmentId) {
            $session = New-Codex1Environment -EnvironmentId $EnvironmentId -ProfileDir $RouteProfileDir
            $Port = $session.Port
        }
        if ($Port) {
            foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'CARGO_HTTP_PROXY')) {
                $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
                $value = if ($name -eq 'NO_PROXY') { 'localhost,127.0.0.1,::1' } else { "http://127.0.0.1:$Port" }
                [Environment]::SetEnvironmentVariable($name, $value, 'Process')
            }
        }
        & $Action
    } finally {
        foreach ($name in $previous.Keys) {
            $value = if ($null -eq $previous[$name]) { [NullString]::Value } else { $previous[$name] }
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        }
        if ($session) { Stop-Codex1Environment -SessionId $session.SessionId -ProfileDir $RouteProfileDir }
    }
}

function Get-Codex1EnvironmentGeography {
    param($Session, [string]$EnvironmentId, [string]$TimeZone, [string]$ProfileDir)
    if (-not $Session.Label -or -not $Session.ExpectedCountry) { throw '所选套装未返回线路信息，请刷新后重试。' }
    $geo = Get-CodexProxyGeoInfo -Port $Session.Port
    if (-not $geo) { throw '无法确认所选线路的出口和时区，请检查节点连通性后重试。' }
    if ($geo.Country -ne $Session.ExpectedCountry) { throw "所选线路预期出口为 $($Session.ExpectedCountry)，实际为 $($geo.Country)，请检查线路后重试。" }
    $zone = if ($TimeZone) { $TimeZone } else { $geo.TimeZone }
    if(-not $zone){throw '所选线路未返回时区。'}
    [pscustomobject]@{
        ProfileDir = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\'); EnvironmentId = $EnvironmentId; Label = $Session.Label; Source = $Session.Source; Region = $Session.Region; ExpectedCountry = $Session.ExpectedCountry
        SessionId = $Session.SessionId; Port = $Session.Port
        TimeZone = $zone; GeoIp = $geo.Ip; GeoLocation = (@($geo.City, $geo.Country) | Where-Object { $_ }) -join ', '
        EnginePid = $Session.EnginePid; SupervisorPid = $Session.SupervisorPid
    }
}

function Stop-Codex1EnvironmentAfterError {
    param([string]$ProfileDir, [string]$SessionId, [Management.Automation.ErrorRecord]$Failure)
    try {
        Stop-Codex1Environment -ProfileDir $ProfileDir -SessionId $SessionId
    } catch {
        throw [InvalidOperationException]::new("$($Failure.Exception.Message)`n独立代理清理失败。$($_.Exception.Message)", $Failure.Exception)
    }
    throw $Failure
}

function New-Codex1Environment {
    param([Parameter(Mandatory = $true)][string]$EnvironmentId, [string]$TimeZone, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    $session = Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('start', '--environment', $EnvironmentId, '--owner-pid', [string]$PID)
    try {
        $environment = Get-Codex1EnvironmentGeography -Session $session -EnvironmentId $EnvironmentId -TimeZone $TimeZone -ProfileDir $ProfileDir
        Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('remember', '--session', $session.SessionId, '--owner-pid', [string]$PID, '--environment', $EnvironmentId, '--timezone', $environment.TimeZone, '--ip', $environment.GeoIp, '--location', $environment.GeoLocation) | Out-Null
        return $environment
    } catch {
        Stop-Codex1EnvironmentAfterError -ProfileDir $ProfileDir -SessionId $session.SessionId -Failure $_
    }
}

function Test-Codex1Environment {
    param([string]$EnvironmentId, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    $session = Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('start', '--environment', $EnvironmentId, '--owner-pid', [string]$PID)
    try {
        $environment = Get-Codex1EnvironmentGeography -Session $session -EnvironmentId $EnvironmentId -ProfileDir $ProfileDir
        $probe = Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('probe-model', '--session', $session.SessionId, '--owner-pid', [string]$PID, '--environment', $EnvironmentId)
        $transport = $probe.TransportChecks
    } catch {
        Stop-Codex1EnvironmentAfterError -ProfileDir $ProfileDir -SessionId $session.SessionId -Failure $_
    }
    Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('finish-check', '--session', $session.SessionId, '--owner-pid', [string]$PID, '--environment', $EnvironmentId, '--timezone', $environment.TimeZone, '--ip', $environment.GeoIp, '--location', $environment.GeoLocation) | Out-Null
    $status = if ($transport.Http.Ok -and $transport.WebSocket.Ok) { 'validated' } elseif ($transport.Http.Ok -or $transport.WebSocket.Ok) { 'degraded' } else { 'failed' }
    [pscustomobject]@{
        Status = $status; GeoStatus = 'validated'; ProfileDir = $environment.ProfileDir; EnvironmentId = $EnvironmentId; Label = $environment.Label
        TimeZone = $environment.TimeZone; GeoIp = $environment.GeoIp; GeoLocation = $environment.GeoLocation; TransportChecks = $transport
    }
}

function Connect-Codex1EnvironmentOwner {
    param([string]$SessionId, [int]$OwnerPid, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    Invoke-ProxyEnvironmentRuntime -ProfileDir $ProfileDir -Arguments @('attach', '--session', $SessionId, '--owner-pid', [string]$OwnerPid) | Out-Null
}
