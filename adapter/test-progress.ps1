$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
$owner=[IO.Path]::GetFullPath((Join-Path $project '.runtime\adapter-progress-tests'))
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
$jobs=@()
try {
    [void][IO.Directory]::CreateDirectory($fixture)
    $version='fixture-'+[Guid]::NewGuid().ToString('N')
    $worker={
        param($Project,$Fixture,$Version,$Index)
        $ErrorActionPreference='Stop'
        $path=Join-Path $Project 'adapter\build-adapter.ps1'
        $source=[IO.File]::ReadAllText($path)
        $tokens=$null;$errors=$null
        $ast=[Management.Automation.Language.Parser]::ParseInput($source,$path,[ref]$tokens,[ref]$errors)
        if($errors.Count){throw 'Adapter parsing failed.'}
        # Keep the real cache, lock, build-loop and progress code. Replace external tools only.
        $names=@('Ensure-SourceCheckout','Apply-TimeZonePatch','Resolve-V8Artifacts','Enable-RustLldLinker','Get-CodexVersionLine','Invoke-AdapterSmokeTest')
        foreach($node in @($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $names},$true)|Sort-Object {$_.Extent.StartOffset} -Descending)) {
            $source=$source.Remove($node.Extent.StartOffset,$node.Extent.EndOffset-$node.Extent.StartOffset)
        }
        $ast=[Management.Automation.Language.Parser]::ParseInput($source,$path,[ref]$tokens,[ref]$errors)
        $script:fixtureRoot=$Fixture;$script:fixtureVersionLine='codex-cli '+$Version
        function Ensure-SourceCheckout {param($SourceDirectory,$SourceRoot,$SourceRepo,$Tag) [void][IO.Directory]::CreateDirectory((Join-Path $SourceDirectory 'codex-rs'));'fixture-revision'}
        function Apply-TimeZonePatch {param($SourceDirectory,$PatchPath)}
        function Resolve-V8Artifacts {param($SourceDirectory,$CacheRoot) $null}
        function Enable-RustLldLinker {param($WorkingDirectory) $null}
        function Get-CodexVersionLine {param($CliPath) $script:fixtureVersionLine}
        function Invoke-AdapterSmokeTest {param($CliPath,$TimeZone,$ProjectRoot,$LogPath)}
        function cargo {
            [IO.File]::AppendAllText((Join-Path $script:fixtureRoot 'compile-calls.txt'),"one component`n")
            $bin=Join-Path $PWD.Path 'target\debug'
            [void][IO.Directory]::CreateDirectory($bin)
            foreach($name in @('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe')) {[IO.File]::WriteAllText((Join-Path $bin $name),'fixture program')}
            Start-Sleep -Milliseconds 900
            $global:LASTEXITCODE=0
        }
        & ($ast.GetScriptBlock()) -Version $Version -TimeZone 'UTC' -CacheRoot (Join-Path $Fixture ('cache'+$Index)) -SourceRoot (Join-Path $Fixture 'source') -SeedCacheRoots @((Join-Path $Fixture 'cache1'),(Join-Path $Fixture 'cache2'))
    }
    $jobs+=Start-Job -ScriptBlock $worker -ArgumentList $project,$fixture,$version,1
    $deadline=[DateTime]::UtcNow.AddSeconds(15)
    while(-not (Test-Path -LiteralPath (Join-Path $fixture 'compile-calls.txt')) -and [DateTime]::UtcNow -lt $deadline -and $jobs[0].State -eq 'Running') {Start-Sleep -Milliseconds 50}
    if(-not (Test-Path -LiteralPath (Join-Path $fixture 'compile-calls.txt'))){throw 'The first fixture never reached the build lock.'}
    $jobs+=Start-Job -ScriptBlock $worker -ArgumentList $project,$fixture,$version,2
    $null=$jobs|Wait-Job -Timeout 30
    if(@($jobs|Where-Object State -ne 'Completed').Count){throw 'The parallel adapter fixture did not complete.'}
    $buildProgress=@($jobs[0].ChildJobs[0].Progress)
    $waitProgress=@($jobs[1].ChildJobs[0].Progress)
    $first=@(Receive-Job -Job $jobs[0] -ErrorAction Stop)[-1]
    $second=@(Receive-Job -Job $jobs[1] -ErrorAction Stop)[-1]
    if($first.Status -ne 'built' -or $second.Status -ne 'seeded'){throw 'The second profile failed to reuse the first build.'}
    if(@(Get-Content -LiteralPath (Join-Path $fixture 'compile-calls.txt')).Count -ne 3){throw 'The two profiles compiled duplicate components.'}
    if(@($buildProgress|Where-Object {$_.StatusDescription -like '正在编译*' -and $_.PercentComplete -eq -1}).Count -ne 3){throw 'Real background jobs did not carry all three compile stages.'}
    if(-not @($waitProgress|Where-Object StatusDescription -like '等待共享编译*').Count){throw 'The second profile did not report its shared-build wait.'}
    if($first.CliPath -eq $second.CliPath){throw 'The profiles unexpectedly shared a writable cache directory.'}
    [pscustomobject]@{Status='passed';Checks='two real background jobs, three compiler stages, one shared build, independent verified cache copies';ClientsStarted=0;NetworkRequests=0}
} finally {
    foreach($job in $jobs){Stop-Job -Job $job -ErrorAction SilentlyContinue;Remove-Job -Job $job -Force -ErrorAction SilentlyContinue}
    if(Test-Path -LiteralPath $fixture){
        if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine $owner){throw 'Progress fixture cleanup escaped its owner.'}
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
