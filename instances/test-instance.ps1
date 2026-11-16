$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'instance.ps1')
$fixtureParent = Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\instance-tests'
$fixture = Join-Path $fixtureParent ([Guid]::NewGuid().ToString('N'))
$profile = Join-Path $fixture 'account'
$legacy = Join-Path $fixture 'legacy'
$oldUser=$env:USERPROFILE;$oldApp=$env:APPDATA
[IO.Directory]::CreateDirectory($profile) | Out-Null
$script:simulateRunning = $false
function Get-Codex1InstanceProcesses {
    param($Layout)
    if ($script:simulateRunning) { [pscustomobject]@{ ProcessId=123; CommandLine='fixture' } }
}
function Assert-Instance([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
try {
    $layout = Get-Codex1InstanceLayout -ProfileDir $profile -LegacyRoot $legacy
    Assert-Instance (-not $layout.Ready -and -not (Test-Path -LiteralPath $layout.OwnedRoot)) 'Read-only layout created files.'
    [IO.Directory]::CreateDirectory((Join-Path $layout.LegacyAppDataDir 'Default')) | Out-Null
    [IO.File]::WriteAllText((Join-Path $layout.LegacyAppDataDir 'Local State'), '{"fixture":"retained"}')
    [IO.File]::WriteAllText((Join-Path $layout.LegacyAppDataDir 'Default\Preferences'), '{"fixture":"settings"}')
    [IO.File]::WriteAllText((Join-Path $layout.LegacyAppDataDir 'lockfile'), 'transient')
    [IO.File]::WriteAllText((Join-Path $profile 'account-fixture.txt'), 'keep-account')
    $script:simulateRunning = $true
    $blocked = $false
    try { Initialize-Codex1IndependentInstance -ProfileDir $profile -LegacyRoot $legacy | Out-Null } catch { $blocked = $_.Exception.Message -match '正在运行' }
    Assert-Instance ($blocked -and -not (Test-Path -LiteralPath $layout.OwnedRoot)) 'A running instance was copied.'
    $script:simulateRunning = $false
    $ready = Initialize-Codex1IndependentInstance -ProfileDir $profile -LegacyRoot $legacy
    Assert-Instance ($ready.Ready -and (Test-Path -LiteralPath (Join-Path $ready.AppDataDir 'Default\Preferences'))) 'App data was not copied.'
    Assert-Instance (-not (Test-Path -LiteralPath (Join-Path $ready.AppDataDir 'lockfile'))) 'Transient lock was copied.'
    Assert-Instance ((Test-Path -LiteralPath $layout.LegacyAppDataDir) -and (Test-Path -LiteralPath (Join-Path $profile 'account-fixture.txt'))) 'Source or account data was modified.'
    Assert-Codex1OwnedPath -Path $legacy -ProfileDir $fixture
    Remove-Item -LiteralPath $legacy -Recurse -Force
    $again = Get-Codex1InstanceLayout -ProfileDir $profile -LegacyRoot $legacy
    Assert-Instance $again.Ready 'Independent layout still required Cockpit data.'
    $again = Initialize-Codex1IndependentInstance -ProfileDir $profile -LegacyRoot $legacy
    Assert-Instance $again.Ready 'Independent instance could not be reused.'
    $freshProfile = Join-Path $fixture 'fresh-account'
    [IO.Directory]::CreateDirectory($freshProfile) | Out-Null
    $fresh = Initialize-Codex1IndependentInstance -ProfileDir $freshProfile -LegacyRoot $legacy
    $freshConfig = Get-Content -LiteralPath $fresh.ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Instance ($fresh.Ready -and $freshConfig.initialization -eq 'fresh') 'A new independent profile required legacy data.'
    $failedProfile = Join-Path $fixture 'failed-account'
    [IO.Directory]::CreateDirectory($failedProfile) | Out-Null
    $failedLayout = Get-Codex1InstanceLayout -ProfileDir $failedProfile -LegacyRoot $legacy
    [IO.Directory]::CreateDirectory($failedLayout.LegacyAppDataDir) | Out-Null
    [IO.File]::WriteAllText((Join-Path $failedLayout.LegacyAppDataDir 'original.txt'), 'keep-source')
    function robocopy.exe { $global:LASTEXITCODE = 8 }
    $copyFailed = $false
    try { Initialize-Codex1IndependentInstance -ProfileDir $failedProfile -LegacyRoot $legacy | Out-Null } catch { $copyFailed = $_.Exception.Message -match '复制失败' }
    Remove-Item -LiteralPath Function:\robocopy.exe
    Assert-Instance ($copyFailed -and -not (Test-Path -LiteralPath $failedLayout.OwnedRoot)) 'Failed copy published an instance.'
    Assert-Instance ((Test-Path -LiteralPath (Join-Path $failedLayout.LegacyAppDataDir 'original.txt')) -and @(Get-ChildItem -LiteralPath $failedProfile -Filter 'assistant-instance.pending-*').Count -eq 0) 'Failed copy damaged source data or retained staging.'
    $rejected = $false
    try { Assert-Codex1OwnedPath -Path (Split-Path -Parent $fixture) -ProfileDir $profile } catch { $rejected = $true }
    Assert-Instance $rejected 'An outside cleanup target was accepted.'
    $env:USERPROFILE=Join-Path $fixture 'user';$env:APPDATA=Join-Path $fixture 'roaming'
    $ordinary=Join-Path $env:USERPROFILE '.codex';$desktop=Get-CodexDefaultAppDataDirectory
    [void][IO.Directory]::CreateDirectory($ordinary);[void][IO.Directory]::CreateDirectory($desktop)
    [IO.File]::WriteAllText((Join-Path $ordinary 'auth.json'),'ordinary-account-preserved')
    [IO.File]::WriteAllText((Join-Path $desktop 'Preferences'),'ordinary-desktop-preserved')
    $defaultLayout=Get-Codex1InstanceLayout -ProfileDir $ordinary
    Assert-Instance ($defaultLayout.Kind -eq 'standard' -and $defaultLayout.Ready -and $defaultLayout.AppDataDir -eq $desktop -and $defaultLayout.OwnedRoot -eq (Join-Path $ordinary 'assistant-instance')) 'The default profile lost its original Electron data mapping.'
    $script:simulateRunning=$true;$blocked=$false
    try{Initialize-Codex1IndependentInstance -ProfileDir $ordinary|Out-Null}catch{$blocked=$_.Exception.Message -match '正在运行'}
    Assert-Instance $blocked 'A running default profile accepted configured relaunch.'
    $script:simulateRunning=$false
    $defaultReady=Initialize-Codex1IndependentInstance -ProfileDir $ordinary
    Assert-Instance ($defaultReady.Ready -and $defaultReady.AppDataDir -eq $desktop -and -not (Test-Path -LiteralPath $defaultReady.OwnedRoot)) 'Default initialization migrated or replaced its existing desktop data.'
    Assert-Instance ([IO.File]::ReadAllText((Join-Path $ordinary 'auth.json')) -eq 'ordinary-account-preserved' -and [IO.File]::ReadAllText((Join-Path $desktop 'Preferences')) -eq 'ordinary-desktop-preserved') 'Default account or desktop data changed.'
    [pscustomobject]@{ Status='passed'; Checks='read-only layout, active guard, copy, lock exclusion, source preservation, independent reuse, fresh profile, failed-copy rollback, path boundary, default profile data reuse and running guard' }
} finally {
    $env:USERPROFILE=$oldUser;$env:APPDATA=$oldApp
    if ([IO.Path]::GetFullPath((Split-Path -Parent $fixture)) -ine [IO.Path]::GetFullPath($fixtureParent)) { throw 'Fixture cleanup escaped its owner.' }
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
