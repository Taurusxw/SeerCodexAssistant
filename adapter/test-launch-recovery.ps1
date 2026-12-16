$ErrorActionPreference='Stop'
$owner=Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\adapter-native-tests'
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$jobs=@()
$previousTarget=$env:CARGO_TARGET_DIR
$env:CARGO_TARGET_DIR=$null
try{
    $source=Join-Path $PSScriptRoot 'build-adapter.ps1'
    $retention=Join-Path $PSScriptRoot 'cache-retention.ps1'
    $tokens=$null; $errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
    if($errors){throw 'The adapter builder failed to parse.'}
    $helpers=foreach($name in 'Read-AdapterManifest','Test-AdapterManifest','Get-ManifestPath','Copy-VerifiedAdapterCache','Publish-VerifiedAdapterCache','Get-VersionSafeName'){
        $node=$ast.Find({param($item) $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -eq $name},$true)
        if(-not $node){throw "Missing adapter helper $name."}
        $node.Extent.Text
    }
    $stubs=@'
$ErrorActionPreference='Stop'
. '__RETENTION__'
function Test-TimeZoneName {}
function Get-CodexAdapterBuildIdentity {
    param($Version,$PatchPath,$SandboxProfileDir)
    $hash=(Get-FileHash -LiteralPath $PatchPath -Algorithm SHA256).Hash
    $key=$hash.Substring(0,12).ToLowerInvariant()
    [pscustomobject]@{AdapterKey="$Version-p$key";PatchSha256=$hash;PatchId=$key;SandboxProfile=$SandboxProfileDir;SandboxNamespace='0123456789'}
}
function Ensure-SourceCheckout {return 'fixture'}
function Set-CodexSourceSandboxNamespace {}
function Apply-TimeZonePatch {}
function Get-CodexVersionLine {param($CliPath); [IO.File]::ReadAllText($CliPath)}
function Invoke-AdapterSmokeTest {
    if([IO.File]::Exists((Join-Path $PSScriptRoot 'smoke-fail'))){throw 'fixture smoke failure'}
}
function Invoke-CargoBuild {
    param($SourceDirectory,$LogPath,$CacheRoot)
    [IO.File]::AppendAllText((Join-Path $CacheRoot 'build-count'),"build`n")
    if($CacheRoot -eq (Join-Path $PSScriptRoot 'shared')){
        [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'shared-building'),'ready')
        $limit=[DateTime]::UtcNow.AddSeconds(30)
        while(-not [IO.File]::Exists((Join-Path $PSScriptRoot 'release-shared'))){
            if([DateTime]::UtcNow -gt $limit){throw 'Shared fixture build timed out.'}
            Start-Sleep -Milliseconds 50
        }
    }
    $bin=Join-Path $SourceDirectory 'codex-rs\target\debug'
    [void][IO.Directory]::CreateDirectory($bin)
    foreach($name in 'codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe'){
        [IO.File]::WriteAllText((Join-Path $bin $name),'codex-cli 9.9.9')
    }
    [IO.File]::WriteAllText($LogPath,'fixture build')
}
'@
    $stubs=$stubs.Replace('__RETENTION__',$retention.Replace("'","''"))
    $builder=Join-Path $fixture 'build-adapter.ps1'
    $body=[IO.File]::ReadAllText($source)
    $main=$body.Substring($body.IndexOf('if ($CacheOnly -and $Force)'))
    [IO.File]::WriteAllText($builder,(@($ast.ParamBlock.Extent.Text,$stubs,($helpers -join "`n"),$main) -join "`n"),[Text.UTF8Encoding]::new($true))
    $patch=Join-Path $fixture 'timezone-adapter.patch'
    [IO.File]::WriteAllText($patch,[Guid]::NewGuid().ToString('N'))
    $shared=Join-Path $fixture 'shared'
    $target=Join-Path $fixture 'target'
    $options=@{Version='9.9.9';TimeZone='UTC';SourceRoot=$fixture;SandboxProfileDir=$fixture;ReplaceInvalidCache=$true;CacheRoot=$target}
    $missing=$false
    try {$null=& $builder @options -CacheOnly}catch [Management.Automation.ItemNotFoundException] {
        $missing=$_.FullyQualifiedErrorId -like 'CodexAdapterCacheMiss*'
    }
    if(-not $missing){throw 'Cache absence lost its typed error and recovery identifier.'}
    $initial=& $builder @options
    if($initial.Status -ne 'built' -or -not [IO.File]::Exists($initial.CliPath)){throw 'The missing cache was not staged and built.'}
    $cached=& $builder @options
    if($cached.Status -ne 'cached' -or [IO.File]::ReadAllLines((Join-Path $target 'build-count')).Count -ne 1){throw 'A complete cached result was compiled again.'}
    $manifestPath=Join-Path $initial.AdapterRoot 'adapter.json'
    $savedManifest=[IO.File]::ReadAllText($manifestPath)
    $partialManifest=$savedManifest | ConvertFrom-Json
    $partialManifest.PSObject.Properties.Remove('command_runner_path')
    [IO.File]::WriteAllText($manifestPath,($partialManifest | ConvertTo-Json -Depth 4))
    $invalid=$false
    try {$null=& $builder @options -CacheOnly}catch [Management.Automation.ItemNotFoundException] {
        $invalid=$_.FullyQualifiedErrorId -like 'CodexAdapterCacheMiss*'
    }
    if(-not $invalid){throw 'A partially missing manifest did not report a typed recoverable cache miss.'}
    [IO.File]::WriteAllText($manifestPath,$savedManifest)
    [IO.File]::WriteAllText($initial.CliPath,'damaged cache')
    $failureMarker=Join-Path $fixture 'smoke-fail'
    [IO.File]::WriteAllText($failureMarker,'fail')
    $failed=$false
    try {$null=& $builder @options}catch{$failed=$_.Exception.Message -eq 'fixture smoke failure'}
    if(-not $failed -or [IO.File]::ReadAllText($initial.CliPath) -ne 'damaged cache'){throw 'Failed smoke validation overwrote the prior cache.'}
    [IO.File]::Delete($failureMarker)
    $replacement=& $builder @options
    $retired=Get-ChildItem -LiteralPath $target -Directory | Where-Object Name -like '*.retired-*'
    if($replacement.Status -ne 'built' -or [IO.File]::ReadAllText((Join-Path $retired.FullName 'bin\codex.exe')) -ne 'damaged cache'){throw 'Replacing the invalid cache lost its prior contents.'}

    $concurrent=Join-Path $fixture 'concurrent'
    $options.CacheRoot=$shared
    $jobs+=Start-Job -ScriptBlock {param($scriptPath,$arguments); & $scriptPath @arguments} -ArgumentList $builder,$options
    $limit=[DateTime]::UtcNow.AddSeconds(20)
    while(-not [IO.File]::Exists((Join-Path $fixture 'shared-building'))){
        if($jobs[0].State -in @('Completed','Failed','Stopped')){Receive-Job $jobs[0];throw 'Shared fixture build exited early.'}
        if([DateTime]::UtcNow -gt $limit){throw 'Shared fixture build never acquired its version mutex.'}
        Start-Sleep -Milliseconds 50
    }
    $options.CacheRoot=$concurrent
    $busy=$false
    try {$null=& $builder @options -CacheOnly}catch{$busy=$_.FullyQualifiedErrorId -like 'CodexAdapterCacheBusy*'}
    if(-not $busy){throw 'The competing cache-only request failed to identify the version mutex.'}
    $options.SeedCacheRoots=@($shared)
    $jobs+=Start-Job -ScriptBlock {param($scriptPath,$arguments);& $scriptPath @arguments} -ArgumentList $builder,$options
    $limit=[DateTime]::UtcNow.AddSeconds(20)
    while(-not @($jobs[1].ChildJobs[0].Progress | Where-Object {$_.PercentComplete -eq -1}).Count){
        if([DateTime]::UtcNow -gt $limit){throw 'The competing consumer never waited for the shared version lock.'}
        Start-Sleep -Milliseconds 50
    }
    [IO.File]::WriteAllText((Join-Path $fixture 'release-shared'),'release')
    foreach($job in $jobs){if(-not (Wait-Job $job -Timeout 25)){throw 'Timed out waiting for the recovery fixture.'}}
    $published=Receive-Job $jobs[0]
    $reused=Receive-Job $jobs[1]
    if($published.Status -ne 'built' -or $reused.Status -ne 'seeded' -or [IO.File]::Exists((Join-Path $concurrent 'build-count'))){throw 'Two concurrent callers duplicated compilation.'}

    $launchProject=Join-Path $fixture 'assistant'
    foreach($folder in 'adapter','repair'){[void][IO.Directory]::CreateDirectory((Join-Path $launchProject $folder))}
    Copy-Item -LiteralPath $builder,$patch -Destination (Join-Path $launchProject 'adapter')
    $recoverySource=Join-Path (Split-Path -Parent $PSScriptRoot) 'repair\launch-adapter.ps1'
    $recoveryModule=Join-Path $launchProject 'repair\launch-adapter.ps1'
    Copy-Item -LiteralPath $recoverySource -Destination $recoveryModule
    . $recoveryModule
    $registeredProfile=Join-Path $fixture 'owner-profile'
    $launchProfile=Join-Path $fixture 'launch-profile'
    function Get-CodexSandboxOwnership {[pscustomobject]@{ProfileDir=$registeredProfile}}
    function Get-CodexAdapterSeedRoots {return @()}
    function Invoke-CodexBuildWithProxy {
        param($Port,$EnvironmentId,$RouteProfileDir,$Action)
        if($Port -ne 0 -or $EnvironmentId -ne 'fixture-line' -or $RouteProfileDir -ne $launchProfile){throw 'Recovery build used the wrong route or profile.'}
        & $Action
    }
    $wrongTarget=$false
    try {$null=Repair-Codex1RequiredLaunchAdapter -ProfileDir $registeredProfile -Version '9.9.9' -TimeZone UTC -EnvironmentId fixture-line}
    catch {$wrongTarget=$true}
    if(-not $wrongTarget -or [IO.Directory]::Exists($registeredProfile)){throw 'Launch recovery modified the registered owner profile.'}
    $launched=Repair-Codex1RequiredLaunchAdapter -ProfileDir $launchProfile -Version '9.9.9' -TimeZone UTC -EnvironmentId fixture-line
    if($launched.Status -ne 'built' -or $launched.SandboxProfile -ne $launchProfile -or -not [IO.File]::Exists($launched.CliPath)){throw 'Launch recovery did not return its verified private backend.'}
    $profileContents=@(Get-ChildItem -LiteralPath $launchProfile -Force)
    if($profileContents.Count -ne 1 -or $profileContents[0].Name -ne 'adapters'){throw 'Launch recovery wrote outside the selected private adapter cache.'}
    [pscustomobject]@{Status='passed';Checks='launch helper and scope, typed cache miss, owner contention and reuse, staged build, prior cache preserved on failed and successful replacement'}
}finally{
    $env:CARGO_TARGET_DIR=$previousTarget
    foreach($job in $jobs){Remove-Job $job -Force}
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($owner)){throw 'Fixture cleanup escaped its owner.'}
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
