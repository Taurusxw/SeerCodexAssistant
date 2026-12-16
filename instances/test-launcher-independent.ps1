param([string]$EnvironmentId, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'), [switch]$Enhanced)
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
. (Join-Path $project 'launcher-core.ps1')
$before = Get-Codex1InstanceLayout -ProfileDir $ProfileDir
$capture=[pscustomobject]@{CockpitContextRead=$false;StorageValues=@();Request=$null}
$previousSqliteHome=$env:CODEX_SQLITE_HOME
$env:CODEX_SQLITE_HOME=Join-Path $env:TEMP 'other-instance-sqlite-fixture'
$guard = Set-PSBreakpoint -Command Get-Codex1CockpitContext -Action ({$capture.CockpitContextRead=$true}.GetNewClosure())
$packageInvoker=Get-Command Invoke-CommandInDesktopPackage -CommandType Cmdlet
$interceptor={
    [CmdletBinding()]
    param([string]$PackageFamilyName,[string]$AppId,[switch]$PreventBreakaway,[string]$Command,[Alias('Args')][string]$LaunchArguments)
    $prefix='--codex-instance-launch '
    if(-not $LaunchArguments.StartsWith($prefix)){throw 'Unexpected package launch arguments.'}
    $packet=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($LaunchArguments.Substring($prefix.Length)))|ConvertFrom-Json
    $capture.Request=$packet
    $capture.StorageValues=@(foreach($pair in $packet.env){if($pair[0] -eq 'CODEX_SQLITE_HOME'){[string]$pair[1]}})
    $parameters=@{}+$PSBoundParameters
    $parameters.Remove('LaunchArguments')
    $parameters.Args=$LaunchArguments
    & $packageInvoker @parameters
}.GetNewClosure()
Set-Item -LiteralPath Function:\Invoke-CommandInDesktopPackage -Value $interceptor
try {
    $arguments = @{ ProfileDir = $ProfileDir }
    if ($Enhanced) { $arguments.Enhanced=$true }
    if ($EnvironmentId) { $arguments.EnvironmentId = $EnvironmentId }
    $result = & (Join-Path $project 'start-codex1.ps1') @arguments
    if ($capture.CockpitContextRead) { throw 'Desktop startup read Cockpit instance metadata.' }
    if ($capture.StorageValues.Count -ne 1 -or $capture.StorageValues[0] -ine [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')) {
        throw 'An inherited SQLite location was not replaced by the selected profile.'
    }
    $request=$capture.Request;$values=@{}
    foreach($pair in $request.env){$values[[string]$pair[0]]=[string]$pair[1]}
    if($request.codex_home -ine $before.ProfileDir -or $request.app_user_data_dir -ine $before.AppDataDir -or "--user-data-dir=$($before.AppDataDir)" -notin $request.args){throw 'The selected account and original Electron data mapping were not preserved.'}
    if ($Enhanced) {
        if ($result.LaunchMode -ne 'enhanced' -or $values.CODEX_TIMEZONE -ne $result.Timezone -or $values.TZ -ne $result.Timezone -or $values.CODEX_CLI_PATH -notlike '*codex-overload-backend.exe' -or $values.CODEX_ASSISTANT_REAL_CLI -notlike ($before.ProfileDir+'\adapters\*') -or $values.CODEX_NODE_REPL_PATH -notlike '*codex-node-repl-zone.exe') { throw 'Missing explicitly requested enhanced components.' }
        $proxyScheme='socks5h://'
    } else {
        if ($result.LaunchMode -ne 'basic' -or $values.TZ -or $values.CODEX_TIMEZONE -or $values.CODEX_NODE_REPL_PATH) { throw 'Default startup inherited enhanced settings.' }
        if ($before.Kind -eq 'standard' -and $result.AdapterStatus -eq 'official' -and ($values.CODEX_CLI_PATH -or $values.CODEX_ASSISTANT_REAL_CLI -ine (Get-CodexInstalledVersion).CliPath)) { throw 'The main client did not select its installed CLI.' }
        $proxyScheme='http://'
    }
    if ($values.CODEX_CAPACITY_RETRY) { throw 'Capacity retry remained active.' }
    foreach($key in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')){if($values[$key] -ne ($proxyScheme+$result.Proxy)){throw 'A proxy environment points outside the selected suite.'}}
    foreach($key in @('NODE_OPTIONS','NODE_REPL_UNTRUSTED_ENV_ALLOWLIST','NODE_REPL_NODE_PATH')){if(-not $values.ContainsKey($key) -or $values[$key] -ne ''){throw 'An inherited Node environment was not reset for the selected instance.'}}
    if ($result.Status -ne 'validated' -or $result.DataDir -ine $before.AppDataDir -or $result.InstanceConfig -ine $before.ConfigPath) {
        throw 'Independent launch validation returned an unexpected profile or status.'
    }
    $after = Get-Codex1InstanceLayout -ProfileDir $ProfileDir
    if ($after.Ready -ne $before.Ready) { throw 'Read-only launch validation initialized user data.' }
    [pscustomobject]@{ Status='passed'; Version=$result.Version; EnvironmentId=$result.EnvironmentId; DataDir=$result.DataDir; AdapterStatus=$result.AdapterStatus; Checks='no Cockpit metadata, selected profile and Electron mapping, SQLite binding, proxy and timezone, retry and Node features, no window or migration' }
} finally {
    $env:CODEX_SQLITE_HOME=$previousSqliteHome
    Remove-PSBreakpoint -Breakpoint $guard
    Remove-Item -LiteralPath Function:\Invoke-CommandInDesktopPackage
}
