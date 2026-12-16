$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'standard.ps1')
$owner=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\.runtime\standard-tests'))
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory((Join-Path $fixture 'package\app'))
[IO.File]::WriteAllText((Join-Path $fixture 'package\app\ChatGPT.exe'),'fixture')
$script:helper=Join-Path $fixture 'helper.exe';[IO.File]::WriteAllText($script:helper,'fixture')
$script:fixtureRoot=$fixture;$script:checks=0;$script:requests=@();$script:failLaunch=$false
$script:replyQueue=[Collections.Generic.Queue[string]]::new()
$oldUser=$env:USERPROFILE;$oldApp=$env:APPDATA
$keys=@('HTTP_PROXY','TZ','CODEX_ASSISTANT_FIXTURE','NODE_OPTIONS','NODE_REPL_UNTRUSTED_ENV_ALLOWLIST','NODE_REPL_NODE_PATH');$original=@{}
foreach($key in $keys){$original[$key]=[Environment]::GetEnvironmentVariable($key,'Process')}
function Assert-Standard([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
function Get-CodexInstalledVersion {[pscustomobject]@{Version='0.166.0-alpha.fixture';Package=[pscustomobject]@{PackageFullName='fixture';PackageFamilyName='fixture';InstallLocation=(Join-Path $script:fixtureRoot 'package')}}}
function Get-AppxPackageManifest {param($Package);[pscustomobject]@{Package=[pscustomobject]@{Applications=[pscustomobject]@{Application=@([pscustomobject]@{Id='App';Executable='app/ChatGPT.exe'})}}}}
function Get-CodexPackageHelper {$script:helper}
function Get-Codex1LifecycleStatus {param($ProfileDir);if($ProfileDir -ine (Join-Path $env:USERPROFILE '.codex')){throw 'Wrong status profile'};[pscustomobject]@{Running=$true;BackgroundOnly=$false}}
function Invoke-CommandInDesktopPackage {
    param($PackageFamilyName,$AppId,[switch]$PreventBreakaway,$Command,[Alias('Args')][string]$LaunchArguments)
    $request=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($LaunchArguments -split ' ',2)[1]))|ConvertFrom-Json
    $node=@{}
    foreach($key in @('NODE_OPTIONS','NODE_REPL_UNTRUSTED_ENV_ALLOWLIST','NODE_REPL_NODE_PATH')){$node[$key]=[Environment]::GetEnvironmentVariable($key,'Process')}
    $script:requests+=,[pscustomobject]@{Data=$request;Proxy=[Environment]::GetEnvironmentVariable('HTTP_PROXY','Process');Zone=[Environment]::GetEnvironmentVariable('TZ','Process');Private=[Environment]::GetEnvironmentVariable('CODEX_ASSISTANT_FIXTURE','Process');Node=$node}
    if($script:failLaunch){throw 'fixture package failure'}
    $status=if($script:replyQueue.Count){$script:replyQueue.Dequeue()}elseif($request.verify_only){'validated'}else{'awaiting_claim'}
    $nonce=if($status -eq 'foreign'){'wrong-receipt'}else{$request.nonce}
    $reply=@{nonce=$nonce;reply=@{status=$status}}
    if($status -in @('awaiting_claim','spawned')){$reply.reply.pid=123}
    if($status -eq 'awaiting_claim'){
        Assert-Standard ($LaunchArguments.StartsWith('--codex-instance-launch-claimed ') -and $request.launch_owner_pid -eq $PID) 'Missing launch claim owner.'
        $complete=[Threading.EventWaitHandle]::OpenExisting("Local\SeerCodexLaunch-$($request.nonce)-Complete")
        try{[void]$complete.Set()}finally{$complete.Dispose()}
    }
    [IO.File]::WriteAllText($request.result_path,($reply|ConvertTo-Json -Depth 5))
}
try {
    $env:USERPROFILE=Join-Path $fixture 'user';$env:APPDATA=Join-Path $fixture 'roaming'
    $profile=Join-Path $env:USERPROFILE '.codex';[void][IO.Directory]::CreateDirectory($profile)
    [IO.File]::WriteAllText((Join-Path $profile 'account-marker.txt'),'preserve')
    $env:HTTP_PROXY='http://127.0.0.1:59999';$env:TZ='Asia/Tokyo';$env:CODEX_ASSISTANT_FIXTURE='private-fixture'
    $env:NODE_OPTIONS='--require=fixture-private-proxy.cjs';$env:NODE_REPL_UNTRUSTED_ENV_ALLOWLIST='fixture-private';$env:NODE_REPL_NODE_PATH='C:\fixture-private-node.exe'
    $result=Start-CodexStandardInstance -ValidateOnly
    $request=$script:requests[-1]
    Assert-Standard ($result.Status -eq 'validated' -and $result.Kind -eq 'standard' -and $request.Data.codex_home -eq $profile) 'Official profile binding failed.'
    Assert-Standard (@($request.Data.args).Count -eq 0 -and @($request.Data.env).Count -eq 0 -and $null -eq $request.Data.app_user_data_dir) 'Standard launch inherited an isolated app directory, proxy or adapter override.'
    $expectedProxy=[Environment]::GetEnvironmentVariable('HTTP_PROXY','User');if($null -eq $expectedProxy){$expectedProxy=[Environment]::GetEnvironmentVariable('HTTP_PROXY','Machine')}
    Assert-Standard ($request.Proxy -ceq $expectedProxy -and $request.Private -ne 'private-fixture') 'Isolated process overrides reached ordinary Codex.'
    foreach($key in @('NODE_OPTIONS','NODE_REPL_UNTRUSTED_ENV_ALLOWLIST','NODE_REPL_NODE_PATH')){
        $expected=[Environment]::GetEnvironmentVariable($key,'User');if($null -eq $expected){$expected=[Environment]::GetEnvironmentVariable($key,'Machine')}
        Assert-Standard ($request.Node[$key] -ceq $expected) 'A private Node preload reached ordinary Codex.'
    }
    Assert-Standard ($env:HTTP_PROXY -eq 'http://127.0.0.1:59999' -and $env:TZ -eq 'Asia/Tokyo' -and $env:CODEX_ASSISTANT_FIXTURE -eq 'private-fixture') 'Caller environment was not restored.'
    Assert-Standard ((Start-CodexStandardInstance).Status -eq 'opened' -and -not $script:requests[-1].Data.verify_only) 'Open did not use the official package request.'
    $script:replyQueue.Enqueue('spawned')
    $failed=$false
    try{Start-CodexStandardInstance|Out-Null}catch{$failed=$true}
    Assert-Standard $failed 'An old helper must not skip launch confirmation.'
    $requestsBefore=$script:requests.Count
    $script:replyQueue.Enqueue('entry_stale')
    $script:replyQueue.Enqueue('validated')
    Assert-Standard ((Start-CodexStandardInstance -ValidateOnly).Status -eq 'validated' -and $script:requests.Count -eq $requestsBefore+2) 'A verified stale package was not retried once.'
    Assert-Standard ($script:requests[-1].Data.nonce -cne $script:requests[-2].Data.nonce -and $script:requests[-1].Data.result_path -cne $script:requests[-2].Data.result_path) 'A retry reused the prior native request identity.'
    $requestsBefore=$script:requests.Count
    $script:replyQueue.Enqueue('foreign')
    $failed=$false
    try{Start-CodexStandardInstance -ValidateOnly|Out-Null}catch{$failed=$true}
    Assert-Standard ($failed -and $script:requests.Count -eq $requestsBefore+1) 'An unrelated native receipt authorized a retry.'
    $script:failLaunch=$true;$failed=$false
    try{Start-CodexStandardInstance|Out-Null}catch{$failed=$true}
    Assert-Standard ($failed -and $env:TZ -eq 'Asia/Tokyo' -and $env:CODEX_ASSISTANT_FIXTURE -eq 'private-fixture') 'Launch failure did not restore process overrides.'
    Assert-Standard ($env:NODE_OPTIONS -eq '--require=fixture-private-proxy.cjs' -and $env:NODE_REPL_UNTRUSTED_ENV_ALLOWLIST -eq 'fixture-private' -and $env:NODE_REPL_NODE_PATH -eq 'C:\fixture-private-node.exe') 'Launch failure did not restore Node overrides to the caller.'
    $script:failLaunch=$false;$rejected=$false
    try{Start-CodexStandardInstance -ProfileDir (Join-Path $env:USERPROFILE '.codex1') -ValidateOnly|Out-Null}catch{$rejected=$true}
    Assert-Standard $rejected 'The standard entry accepted Codex1.'
    $check=Test-CodexStandardInstance
    Assert-Standard ($check.Status -eq 'completed' -and $check.FixedCount -eq 0 -and $check.Results.Count -eq 4) 'Read-only standard inspection failed.'
    Assert-Standard (-not (Test-Path -LiteralPath (Join-Path $profile 'assistant-instance')) -and -not (Test-Path -LiteralPath (Join-Path $profile 'clash-runtime')) -and [IO.File]::ReadAllText((Join-Path $profile 'account-marker.txt')) -eq 'preserve') 'Ordinary data was initialized or modified.'
    $layout=Get-Codex1InstanceLayout -ProfileDir $profile
    $exe=Join-Path $env:ProgramFiles 'WindowsApps\OpenAI.Codex_fixture__publisher\app\ChatGPT.exe'
    $normal=[pscustomobject]@{Name='ChatGPT.exe';SessionId=$layout.SessionId;ExecutablePath=$exe;CommandLine=('"'+$exe+'"')}
    Assert-Standard (Test-Codex1InstanceMainProcess $normal $layout) 'The standard main process was not identified.'
    $isolated=$normal.PSObject.Copy();$isolated.CommandLine+=' --user-data-dir="'+(Join-Path $env:USERPROFILE '.codex1\assistant-instance\desktop')+'"'
    Assert-Standard (-not (Test-Codex1InstanceProcess $isolated $layout)) 'Codex1 was matched as standard Codex.'
    $unknown=$normal.PSObject.Copy();$unknown.CommandLine=$null
    Assert-Standard (-not (Test-Codex1InstanceProcess $unknown $layout)) 'An unreadable command line was treated as standard.'
    $foreign=$normal.PSObject.Copy();$foreign.SessionId++
    Assert-Standard (-not (Test-Codex1InstanceProcess $foreign $layout)) 'Another Windows session was matched.'
    [pscustomobject]@{Status='passed';Checks=$script:checks;PackageRequestsMocked=$script:requests.Count;RealClientsStarted=0;PowerShell=$PSVersionTable.PSVersion.ToString()}
} finally {
    $env:USERPROFILE=$oldUser;$env:APPDATA=$oldApp
    foreach($key in $keys){[Environment]::SetEnvironmentVariable($key,$original[$key],'Process')}
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine $owner){throw 'Fixture cleanup escaped its owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
