$ErrorActionPreference='Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'launcher-core.ps1')

function Assert-Detection($Condition,[string]$Message) {if(-not $Condition){throw $Message}}
function Get-Command {
    param([string]$Name)
    if($Name -ne 'curl.exe'){throw "Unexpected command lookup $Name"}
    [pscustomobject]@{Source='Invoke-FixtureCurl'}
}
function Invoke-FixtureCurl {
    $script:curlArgs=@($args)
    $script:curlCount++
    $global:LASTEXITCODE=0
    if($script:curlCount -le $script:transientFailures){$global:LASTEXITCODE=28;return}
    if($script:invalidGeo){return '{"country":"US","timezone":"America/New_York"}'}
    ConvertTo-Json -InputObject @{ip='192.0.2.9';country=$script:country;timezone='America/New_York';city='Fixture'} -Compress
}
function Invoke-ProxyEnvironmentRuntime {
    param([string[]]$Arguments,[string]$ProfileDir)
    Assert-Detection ($ProfileDir -eq $script:profile) 'Wrong instance profile.'
    $action=$Arguments[0]
    $script:calls.Add($action)
    if($action -eq 'start'){
        return [pscustomobject]@{SessionId='owned-fixture';Port=45678;Label='Fixture';ExpectedCountry='US'}
    }
    Assert-Detection ($Arguments[2] -eq 'owned-fixture') 'Wrong session.'
    switch($action){
        'probe-model' {return [pscustomobject]@{TransportChecks=$script:probes}}
        'finish-check' {if($script:failStop){throw 'fixture cleanup timeout'}}
        'stop' {if($script:failStop){throw 'fixture cleanup timeout'}}
        'remember' {}
        default {throw "Unexpected runtime action $action"}
    }
}

$script:profile=Join-Path $PSScriptRoot 'fixture-profile-not-created'
$script:calls=[Collections.Generic.List[string]]::new()
$script:country='US'
$script:failStop=$false
$script:curlCount=0
$script:transientFailures=1
$retry=New-Codex1Environment -ProfileDir $script:profile -EnvironmentId 'ea-us'
Assert-Detection ($script:curlCount -eq 2 -and $retry.Port -eq 45678 -and ($script:calls -join ',') -eq 'start,remember') 'A transient failure did not recover on the original proxy.'
$script:curlCount=0
$script:transientFailures=0
$script:invalidGeo=$true
$script:calls.Clear()
$rejected=$false
try {New-Codex1Environment -ProfileDir $script:profile -EnvironmentId 'ea-us'|Out-Null} catch {$rejected=$true}
Assert-Detection ($rejected -and $script:curlCount -eq 2 -and ($script:calls -join ',') -eq 'start,stop') 'An incomplete geography result was saved or retried without a bound.'
$script:invalidGeo=$false
foreach($case in @(
    @{Http=$true;WebSocket=$true;Status='validated'},
    @{Http=$true;WebSocket=$false;Status='degraded'},
    @{Http=$false;WebSocket=$true;Status='degraded'},
    @{Http=$false;WebSocket=$false;Status='failed'}
)){
    $script:calls.Clear()
    $script:probes=[pscustomobject]@{Http=[pscustomobject]@{Ok=$case.Http};WebSocket=[pscustomobject]@{Ok=$case.WebSocket}}
    $reply=Test-Codex1Environment -ProfileDir $script:profile -EnvironmentId 'ytoo-us-02'
    Assert-Detection ($reply.Status -eq $case.Status -and $reply.GeoStatus -eq 'validated') 'Wrong overall status.'
    Assert-Detection ($reply.TransportChecks.Http.Ok -eq $case.Http -and $reply.TransportChecks.WebSocket.Ok -eq $case.WebSocket) 'A transport result was lost.'
    Assert-Detection (($script:calls -join ',') -eq 'start,probe-model,finish-check') 'Manual detection changed preference or cleaned up out of sequence.'
}
$index=[Array]::IndexOf($script:curlArgs,'--noproxy')
Assert-Detection ($script:curlArgs[0] -eq '--disable' -and $index -ge 0 -and $script:curlArgs[$index+1] -eq ',' -and $script:curlArgs -contains '127.0.0.1:45678') 'Geography can inherit curl configuration or proxy bypass.'

$script:calls.Clear()
$launch=New-Codex1Environment -ProfileDir $script:profile -EnvironmentId 'ea-us'
Assert-Detection ($launch.Port -eq 45678 -and ($script:calls -join ',') -eq 'start,remember') 'Startup ran a model probe or stopped the launch session.'

$script:country='JP'
$script:curlCount=0
$script:failStop=$true
$script:calls.Clear()
$message=$null
try {Test-Codex1Environment -ProfileDir $script:profile -EnvironmentId 'ea-us'} catch {$message=$_.Exception.Message}
Assert-Detection ($message -match 'US.*JP' -and $message -match 'fixture cleanup timeout') 'Cleanup hid the original geography error.'
Assert-Detection (($script:calls -join ',') -eq 'start,stop') 'Mismatched geography continued testing or saving.'
Assert-Detection ($script:curlCount -eq 1) 'A mismatching country must be rejected immediately.'

$script:country='US'
$items=[Collections.Generic.List[object]]::new()
$script:calls.Clear()
$message=$null
try {Test-Codex1Environment -ProfileDir $script:profile -EnvironmentId 'ea-us' | ForEach-Object {$items.Add($_)}} catch {$message=$_.Exception.Message}
Assert-Detection ($items.Count -eq 0 -and $message -match 'fixture cleanup timeout') 'Detection published a result before cleanup.'
Assert-Detection (($script:calls -join ',') -eq 'start,probe-model,finish-check') 'Failed cleanup attempted a separate save.'
[pscustomobject]@{Status='passed';Checks='overall and transport states, session scope, startup parity, curl bypass, failure ordering'}
