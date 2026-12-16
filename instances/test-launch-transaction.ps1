$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
$owner=[IO.Path]::GetFullPath((Join-Path $project '.runtime'))
$fixture=Join-Path $owner ('launch-transaction-'+[guid]::NewGuid().ToString('N'))
if([IO.Path]::GetDirectoryName($fixture) -ine $owner){throw 'Fixture escaped its owner.'}
[void][IO.Directory]::CreateDirectory($fixture)
$entry=Join-Path $fixture 'start-codex1.ps1'
$checks=0
$originalUserProfile=$env:USERPROFILE
$legacyProfile=Join-Path $fixture '.codex1'
function Assert-Transaction([bool]$Condition,[string]$Message){
    if(-not $Condition){throw $Message}
    $script:checks++
}
try{
    Copy-Item -LiteralPath (Join-Path $project 'start-codex1.ps1') -Destination $entry
    $stub=@'
function Get-CodexDesktopPackage { [pscustomobject]@{PackageFullName='fixture';InstallLocation=$fixture;Version='1.0';PackageFamilyName='demo'} }
function Get-Codex1InstanceLayout { param($ProfileDir,$DesktopPackage); [pscustomobject]@{Kind='standard';AppDataDir=$fixture;LegacyAppDataDir=$fixture;Ready=$true;ConfigSync=$null} }
function Assert-CodexInstanceStorage {}
function Assert-Codex1TimeZone {}
function Get-Codex1CockpitContext { @{CurrentInstance=@{bindAccountId='fixture'};PortMap=@{fixture=43123}} }
function Test-CodexProxyPortListening { return $true }
function Invoke-CodexBuildWithProxy { param($Port,$Action) & $Action }
function Get-CodexPackageHelper { $entry }
function Get-CodexInstanceLockName { 'Local\SeerLaunchTransaction-'+$case }
function Assert-Codex1InstanceStopped {}
function Get-CodexLaunchPlan {
    param($ProfileDir,$TimeZone,[switch]$Basic,$Package,[switch]$PrepareRequiredSandbox,$EnvironmentId,$ProxyPort)
    [void]$trace.Add("plan:$([bool]$PrepareRequiredSandbox):$($EnvironmentId):$ProxyPort")
    [pscustomobject]@{Package=$Package;Version='1.0';Application=@{Executable=$entry;Id='App'};Runtime=@{Mode='basic';CliPath='fixture.exe';LaunchCli='fixture.exe'}}
}
function New-Codex1Environment { param($EnvironmentId,$ProfileDir) [pscustomobject]@{ProfileDir=$ProfileDir;Label='fixture';Port=43123;SessionId='fixture';TimeZone='UTC';GeoIp='192.0.2.3'} }
function Stop-Codex1Environment { param($ProfileDir,$SessionId) [void]$trace.Add("stop:$SessionId") }
function Restore-CodexOfficialModels {}
function Clear-CodexLaunchProxyOverrides {}
function Invoke-CodexPackageRequest {
    param($Request,$Helper)
    $counts.Request++
    [void]$trace.Add('request')
    if($counts.Request -eq 1 -and $scenario -in @('stale','stale-change')){
        if($scenario -eq 'stale-change'){[IO.File]::WriteAllText($config,'external edit')}
        return @{status='entry_stale'}
    }
    if($scenario -eq 'external-edit'){
        [IO.File]::WriteAllText($config,'external edit')
        return @{status='error'}
    }
    if($scenario -eq 'external-delete'){
        [IO.File]::Delete($config)
        return @{status='error'}
    }
    if($scenario -in @('external-race','external-race-twice')){ return @{status='error'} }
    return @{status='spawned';pid=789123}
}
function Get-FileHash {
    param($LiteralPath)
    $result=Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath
    if($scenario -in @('external-race','external-race-twice') -and $LiteralPath -eq $config){
        $counts.Reads++
        if($counts.Reads -eq 1){[IO.File]::WriteAllText($config,'external edit')}
        if($scenario -eq 'external-race-twice' -and $counts.Reads -eq 2){
            [IO.File]::WriteAllText($config,'newest external edit')
        }
    }
    if($scenario -in @('external-race','external-race-twice') -and $LiteralPath -match '\.displaced\.restore-\d+$'){
        if(-not [IO.File]::Exists($config) -or -not [IO.File]::ReadAllText($config)){
            throw 'The config path was unavailable while restoring the displaced content.'
        }
        $counts.AtomicRestores++
    }
    if($scenario -eq 'stale' -and $LiteralPath.EndsWith('.displaced')){
        if(-not [IO.File]::Exists($config)){throw 'The usual config path disappeared during retry.'}
        [void]$trace.Add('atomic-replace')
    }
    $result
}
function Assert-Codex1LaunchedProcess {
    param($ProfileDir,$ProcessId,$ProxyPort,$ExpectedDesktop,[ref]$RollbackIdentity,$LaunchRequestedAt,$ExpectedExecutable)
    if($scenario -in @('unproven','legacy-unproven')){throw 'fixture: existing or unrelated process'}
    $RollbackIdentity.Value=[pscustomobject]@{ProcessId=$ProcessId;CreationTime='2026-01-01T00:00:00.000000Z'}
    if($scenario -in @('wrong-proxy','legacy-wrong-proxy')){throw 'fixture: proxy mismatch'}
}
function Start-CodexInstanceTaskbar { [void]$trace.Add('taskbar') }
function Connect-Codex1EnvironmentOwner { [void]$trace.Add('attach'); if($scenario -eq 'attach-fail'){throw 'fixture: attach failed'} }
function Stop-Codex1LaunchedProcess { param($Layout,$Identity) [void]$trace.Add("close:$($Identity.ProcessId)"); return $true }
function Assert-Codex1BackendEnvironment {
    [void]$trace.Add('backend')
    if($scenario -eq 'backend-pending'){
        throw [Management.Automation.ErrorRecord]::new([TimeoutException]::new('fixture: backend pending'),'CodexBackendPending',[Management.Automation.ErrorCategory]::OperationTimeout,789123)
    }
    if($scenario -in @('backend-fail','new-config-fail','legacy-backend-fail')){throw 'fixture: backend mismatch'}
}
'@
    [IO.File]::WriteAllText((Join-Path $fixture 'launcher-core.ps1'),$stub)
    [void][IO.Directory]::CreateDirectory($legacyProfile)
    [IO.File]::WriteAllLines((Join-Path $legacyProfile '.env'),@(
        'HTTP_PROXY=socks5h://127.0.0.1:43123'
        'HTTPS_PROXY=socks5h://127.0.0.1:43123'
        'ALL_PROXY=socks5h://127.0.0.1:43123'
    ))
    $env:USERPROFILE=$fixture
    foreach($scenario in @('stale','backend-pending','backend-fail','new-config-fail','external-edit','external-race','external-race-twice','external-delete','stale-change','attach-fail','wrong-proxy','unproven','legacy-backend-fail','legacy-wrong-proxy','legacy-unproven')){
        $legacy=$scenario -like 'legacy-*'
        $options=if($legacy){@{ProfileDir=$legacyProfile;ProxyAccountId='fixture'}}else{@{ProfileDir=$fixture;EnvironmentId='fixture'}}
        $config=Join-Path $options.ProfileDir 'codex1-runtime.json'
        $case=[guid]::NewGuid().ToString('N')
        $trace=[Collections.Generic.List[string]]::new()
        $counts=@{Request=0;Reads=0;AtomicRestores=0}
        if($scenario -ne 'new-config-fail'){[IO.File]::WriteAllText($config,'previous config')}
        else{[IO.File]::Delete($config)}
        $errorMessage=$null
        $reply=$null
        try {$reply=& $entry @options -Start} catch {$errorMessage=$_.Exception.Message}
        $current=if([IO.File]::Exists($config)){[IO.File]::ReadAllText($config)}
        if($legacy){
            Assert-Transaction ($counts.Request -eq 1 -and $trace.Contains('request')) "$scenario did not reach the package launcher."
            Assert-Transaction ($trace.Contains('backend') -eq ($scenario -eq 'legacy-backend-fail')) "$scenario did not exercise the intended verification stage."
        }
        if($scenario -eq 'stale'){
            Assert-Transaction (-not $errorMessage -and $counts.Request -eq 2 -and $trace.Contains('plan:True:fixture:43123') -and $trace.Contains('atomic-replace')) 'A stale entry did not retry with sandbox preparation and the existing route.'
            Assert-Transaction ($trace.Contains('taskbar') -and -not $trace.Contains('stop:fixture') -and ($current | ConvertFrom-Json).environment_id -eq 'fixture') 'A successful retry did not commit the new instance.'
            continue
        }
        if($scenario -eq 'backend-pending'){
            Assert-Transaction (-not $errorMessage -and $reply.Status -eq 'pending' -and $reply.Pid -eq 789123 -and $reply.Version -eq '1.0' -and $reply.EnvironmentId -eq 'fixture') 'Pending launch lost its usable response and identity.'
            Assert-Transaction ($trace.Contains('taskbar') -and -not $trace.Contains('stop:fixture') -and -not $trace.Contains('close:789123')) 'A pending backend was treated as a definitive failure.'
            Assert-Transaction (($current|ConvertFrom-Json).environment_id -eq 'fixture') 'A pending backend lost the attached route configuration.'
            continue
        }
        Assert-Transaction ([bool]$errorMessage -and ($trace.Contains('stop:fixture') -eq (-not $legacy)) -and -not $trace.Contains('taskbar')) "$scenario did not respect ownership of the route."
        if($scenario -in @('external-race','external-race-twice')){
            $expected=if($scenario -eq 'external-race'){'external edit'}else{'newest external edit'}
            $expectedRestores=if($scenario -eq 'external-race'){1}else{2}
            Assert-Transaction ($current -ceq $expected) "$scenario discarded the newest concurrent file update."
            Assert-Transaction ($counts.AtomicRestores -eq $expectedRestores) "$scenario did not keep the config readable at the usual path during recovery."
        }elseif($scenario -in @('external-edit','stale-change')){
            Assert-Transaction ($current -ceq 'external edit') "$scenario discarded a concurrent file update."
            if($scenario -eq 'stale-change'){Assert-Transaction ($counts.Request -eq 1) 'A concurrent update did not stop the retry.'}
        }elseif($scenario -in @('external-delete','new-config-fail')){
            Assert-Transaction (-not [IO.File]::Exists($config)) "$scenario did not preserve an absent config."
        }else{
            Assert-Transaction ($current -ceq 'previous config') "$scenario did not restore the previous config."
        }
        $closeExpected=$scenario -in @('backend-fail','new-config-fail','attach-fail','wrong-proxy','legacy-backend-fail','legacy-wrong-proxy')
        Assert-Transaction ($trace.Contains('close:789123') -eq $closeExpected) "$scenario did not respect the acquired process identity."
    }
    [pscustomobject]@{Status='passed';Checks=$checks;Scope='stale entry, backend or proxy failure, exact rollback identity, and concurrent writes'}
}finally{
    $env:USERPROFILE=$originalUserProfile
    if([IO.Path]::GetDirectoryName($fixture) -ine $owner){throw 'Fixture cleanup escaped its owner.'}
    if([IO.Directory]::Exists($legacyProfile)){
        foreach($item in [IO.Directory]::GetFiles($legacyProfile)){[IO.File]::Delete($item)}
        [IO.Directory]::Delete($legacyProfile)
    }
    foreach($item in [IO.Directory]::GetFiles($fixture)){[IO.File]::Delete($item)}
    [IO.Directory]::Delete($fixture)
}
