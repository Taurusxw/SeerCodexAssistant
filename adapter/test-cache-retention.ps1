$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'cache-retention.ps1')
$owner=Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\adapter-retention-tests'
$fixture=Join-Path $owner ([guid]::NewGuid().ToString('N'))
$cache=Join-Path $fixture 'adapters'
$report=Join-Path $fixture 'reports'
$outside=Join-Path $fixture 'outside'
$script:checks=0
function Assert-Retention([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
function New-RuntimeFixture([string]$Key){
    $path=Join-Path $cache $Key
    [void][IO.Directory]::CreateDirectory((Join-Path $path 'bin'))
    $m=[ordered]@{schema=1;version=$Key}
    $programs=@{cli_path='codex.exe';code_mode_host_path='codex-code-mode-host.exe';windows_sandbox_setup_path='codex-windows-sandbox-setup.exe';command_runner_path='codex-command-runner.exe'}
    foreach($field in $programs.Keys){$m[$field]=Join-Path $path ('bin\'+$programs[$field]);[IO.File]::WriteAllText($m[$field],'fixture program')}
    [IO.File]::WriteAllText((Join-Path $path 'adapter.json'),($m|ConvertTo-Json))
    $path
}
function New-SourceFixture([string]$Key,[string]$Tag){
    $path=Join-Path $cache ('sources\rust-v'+$Key)
    [void][IO.Directory]::CreateDirectory((Join-Path $path 'codex-rs'))
    [IO.File]::WriteAllText((Join-Path $path '.gitignore'),'codex-rs/target/')
    [IO.File]::WriteAllText((Join-Path $path 'codex-rs\Cargo.toml'),'fixture source')
    $null=Invoke-AdapterRetentionGit $path @('init','--quiet')
    $null=Invoke-AdapterRetentionGit $path @('add','.')
    $null=Invoke-AdapterRetentionGit $path @('-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','--quiet','-m','fixture')
    $null=Invoke-AdapterRetentionGit $path @('tag',$Tag)
    $null=Invoke-AdapterRetentionGit $path @('remote','add','origin','https://github.com/openai/codex.git')
    $path
}
$script:activeKeys=@()
function Get-AdapterRetentionConsumers {
    param([string[]]$Paths)
    foreach($key in $script:activeKeys){if($Paths -contains (Join-Path $cache $key)){[pscustomobject]@{ProcessId=123456;Name='fixture-active'}}}
}
$junctions=@()
try{
    [void][IO.Directory]::CreateDirectory($outside)
    [IO.File]::WriteAllText((Join-Path $outside 'sentinel.txt'),'outside-preserved')
    $keep=New-RuntimeFixture '0.2-p000000000000'
    [void][IO.Directory]::CreateDirectory((Join-Path $cache 'sources\rust-v0.2-p000000000000'))
    $old=New-RuntimeFixture '0.1-p111111111111'
    $source=New-SourceFixture '0.1-p111111111111' 'rust-v0.1'
    [IO.File]::WriteAllText((Join-Path $source 'codex-rs\Cargo.toml'),'staged source')
    $null=Invoke-AdapterRetentionGit $source @('add','codex-rs/Cargo.toml')
    [IO.File]::WriteAllText((Join-Path $source 'codex-rs\Cargo.toml'),'working source')
    $targetLink=Join-Path $source 'codex-rs\target'
    $null=New-Item -ItemType Junction -Path $targetLink -Target $outside
    $junctions+=$targetLink
    $active=New-RuntimeFixture '0.0-p222222222222'
    $script:activeKeys=@('0.0-p222222222222')
    $unknown=New-RuntimeFixture '0.3-p333333333333'
    [IO.File]::WriteAllText((Join-Path $unknown 'user-notes.txt'),'keep local work')
    $unknownSource=New-SourceFixture '0.4-p444444444444' 'rust-v0.4'
    [IO.File]::WriteAllText((Join-Path $unknownSource 'work.txt'),'untracked local work')
    $plan=New-AdapterRetentionPlan -CacheRoot $cache -KeepKey '0.2-p000000000000'
    Assert-Retention ($plan.Candidates.Count -eq 2 -and $plan.Deferred.Count -eq 3) 'Selection included a live version or local work.'
    $result=Invoke-AdapterRetentionPlan -Plan $plan -ReportRoot $report
    Assert-Retention ($result.Removed.Count -eq 2 -and -not (Test-Path -LiteralPath $source)) 'Obsolete runtime/source not removed.'
    Assert-Retention ((Test-Path -LiteralPath $keep) -and (Test-Path -LiteralPath $active) -and (Test-Path -LiteralPath $unknownSource)) 'Protected contents removed.'
    Assert-Retention ([IO.File]::ReadAllText((Join-Path $outside 'sentinel.txt')) -eq 'outside-preserved') 'Junction target was traversed.'
    $changes=@(Get-ChildItem -LiteralPath (Join-Path $report 'source-changes') -Directory)[0].FullName
    Assert-Retention ([IO.File]::ReadAllText((Join-Path $changes 'staged.patch')).Contains('staged source') -and [IO.File]::ReadAllText((Join-Path $changes 'working.patch')).Contains('working source')) 'Source edits not preserved.'
    $base=@(Get-ChildItem -LiteralPath (Join-Path $report 'source-bases') -Directory)[0].FullName
    Assert-Retention ((Invoke-AdapterRetentionGit $base @('show','HEAD:codex-rs/Cargo.toml')) -eq 'fixture source') 'Saved Git baseline cannot recover source.'
    $failedSource=New-SourceFixture '0.2-p000000000000' 'rust-v0.2'
    $failedTarget=Join-Path $failedSource 'codex-rs\target'
    [void][IO.Directory]::CreateDirectory($failedTarget)
    [IO.File]::WriteAllText((Join-Path $failedTarget 'failed-build.exe'),'failed build output')
    $retired=New-RuntimeFixture ('0.2-p000000000000.retired-'+[Guid]::NewGuid().ToString('N'))
    $stage=New-RuntimeFixture ('.0.2-p000000000000.seed-'+[Guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText((Join-Path $retired 'build.log'),'failed acceptance log')
    $manifestPath=Join-Path $keep 'adapter.json'
    $manifest=Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $manifest | Add-Member -NotePropertyName cache_origin -NotePropertyValue 'reused'
    $manifest | ConvertTo-Json | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    $script:activeKeys+=@('0.2-p000000000000')
    $plan=New-AdapterRetentionPlan -CacheRoot $cache -KeepKey '0.2-p000000000000'
    Assert-Retention (@($plan.Deferred|Where-Object Path -in @($failedSource,$retired,$stage)).Count -eq 3) 'In-use version did not protect its local source and retired copies.'
    $script:activeKeys=@('0.0-p222222222222')
    $plan=New-AdapterRetentionPlan -CacheRoot $cache -KeepKey '0.2-p000000000000'
    $result=Invoke-AdapterRetentionPlan -Plan $plan -ReportRoot $report
    Assert-Retention ($result.Removed.Count -eq 3 -and -not (Test-Path -LiteralPath $failedTarget) -and (Test-Path -LiteralPath $keep)) 'Failed build and copies were not cleared after verified reuse.'
    Assert-Retention ($result.ArchivedLogs.Count -eq 1 -and [IO.File]::ReadAllText($result.ArchivedLogs[0].Archive) -eq 'failed acceptance log') 'Failed build log was lost during cleanup.'
    $changed=New-RuntimeFixture '0.5-p555555555555'
    $plan=New-AdapterRetentionPlan -CacheRoot $cache -KeepKey '0.2-p000000000000'
    [IO.File]::WriteAllText((Join-Path $changed 'bin\codex.exe'),'changed after planning')
    $result=Invoke-AdapterRetentionPlan -Plan $plan -ReportRoot $report
    Assert-Retention ((Test-Path -LiteralPath $changed) -and @($result.Deferred|Where-Object Path -eq $changed).Count -eq 1) 'Changed target was deleted.'
    $alias=Join-Path $cache '0.6-p666666666666'
    $null=New-Item -ItemType Junction -Path $alias -Target $outside
    $junctions+=$alias
    $plan=New-AdapterRetentionPlan -CacheRoot $cache -KeepKey '0.2-p000000000000'
    Assert-Retention (@($plan.Deferred|Where-Object Path -eq $alias).Count -eq 1) 'Linked cache root accepted.'
    $refused=$false
    try{$null=Assert-AdapterRetentionPath $outside $cache}catch{$refused=$true}
    Assert-Retention $refused 'Outside target accepted.'
    $ready=Join-Path $fixture 'lease-ready.txt'
    $job=Start-Job -ScriptBlock {
        param($Module,$Cache,$Ready)
        . $Module
        $lease=Enter-AdapterCacheLease $Cache
        try{[IO.File]::WriteAllText($Ready,'ready');Start-Sleep -Seconds 2}finally{$lease.ReleaseMutex();$lease.Dispose()}
    } -ArgumentList (Join-Path $PSScriptRoot 'cache-retention.ps1'),$cache,$ready
    try{
        $timer=[Diagnostics.Stopwatch]::StartNew()
        while(-not (Test-Path -LiteralPath $ready)){
            if($timer.Elapsed.TotalSeconds -gt 15){throw 'Cache lease fixture did not start.'}
            Start-Sleep -Milliseconds 20
        }
        $refused=$false
        try{$unexpected=Enter-AdapterCacheLease $cache;$unexpected.ReleaseMutex();$unexpected.Dispose()}catch{$refused=$true}
        Assert-Retention $refused 'A second process acquired a cache being maintained.'
    }finally{$null=Wait-Job $job;Remove-Job $job}
    $plan.ExpiresUtc=[datetime]::UtcNow.AddMinutes(-1).ToString('o')
    $refused=$false
    try{$null=Invoke-AdapterRetentionPlan -Plan $plan -ReportRoot $report}catch{$refused=$true}
    Assert-Retention $refused 'Expired plan executed.'
    $cache=Join-Path $fixture 'linked-profile\adapters'
    $null=New-RuntimeFixture '0.2-p000000000000'
    $disposable=New-RuntimeFixture '0.1-p111111111111'
    $sourceAlias=Join-Path $cache 'sources'
    $null=New-Item -ItemType Junction -Path $sourceAlias -Target $outside
    $junctions+=$sourceAlias
    $plan=New-AdapterRetentionPlan -CacheRoot $cache -KeepKey '0.2-p000000000000'
    $result=Invoke-AdapterRetentionPlan -Plan $plan -ReportRoot $report
    Assert-Retention ($disposable -in $result.Removed -and $sourceAlias -in $result.Deferred.Path -and
        [IO.File]::ReadAllText((Join-Path $outside 'sentinel.txt')) -eq 'outside-preserved') 'A linked source root blocked safe runtime cleanup or touched outside files.'
    $tokens=$null;$errors=$null
    $null=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'build-adapter.ps1'),[ref]$tokens,[ref]$errors)
    Assert-Retention (-not $errors.Count) 'Build integration syntax error.'
    [pscustomobject]@{Status='passed';Checks=$script:checks;Scope='temporary caches; active version, source recovery, identity drift and no-follow deletion'}
}finally{
    foreach($link in $junctions){if(Test-Path -LiteralPath $link){[IO.Directory]::Delete($link)}}
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($owner)){throw 'Fixture cleanup escaped owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
