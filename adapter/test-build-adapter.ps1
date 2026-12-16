$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cache-retention.ps1')
. (Join-Path $PSScriptRoot 'sandbox-runtime.ps1')
$patchPath=Join-Path $PSScriptRoot 'timezone-adapter.patch'
$old=Get-CodexAdapterBuildIdentity -Version '0.169.1' -PatchPath $patchPath
if($old.PatchSha256 -ne (Get-FileHash $patchPath).Hash){throw 'Legacy adapter cache identity changed.'}
$old=Get-CodexAdapterBuildIdentity -Version '0.171.0-alpha.13.2' -PatchPath $patchPath
if($old.TimeZonePatchVariants.Count -ne 1){throw 'The 0.171 adapter cache no longer uses its original patch.'}
foreach($version in '0.173.0-alpha.4.1','0.174.0-alpha.17','0.175.0'){
    $identity=Get-CodexAdapterBuildIdentity -Version $version -PatchPath $patchPath
    $sections=@($identity.TimeZonePatchVariants | ForEach-Object {[IO.Path]::GetFileName($_)})
    if(($sections -join ',') -ne 'timezone-world-state-0.171.0-alpha.13.2.patch,relay-provider.patch'){
        throw "Missing source compatibility patches for $version"
    }
}
$source = Join-Path $PSScriptRoot 'build-adapter.ps1'
$tokens=$null; $errors=$null
$ast = [Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
foreach($name in @('Invoke-GitText','Invoke-GitQuiet','Invoke-CargoBuild','Invoke-AdapterSmokeTest','Copy-VerifiedAdapterCache','Publish-VerifiedAdapterCache','Read-AdapterManifest','Test-AdapterManifest')) {
    $node = $ast.Find({param($item) $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -eq $name},$true)
    if(-not $node) { throw "Missing adapter function: $name" }
    . ([ScriptBlock]::Create($node.Extent.Text))
}
$owner = Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\adapter-native-tests'
$fixture = Join-Path $owner ([Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($fixture) | Out-Null
[IO.Directory]::CreateDirectory((Join-Path $fixture 'codex-rs')) | Out-Null
$script:fakeCargoExit = 0
$savedTestRustFlags = $env:RUSTFLAGS
$env:RUSTFLAGS = $null
$script:cargoFlagSnapshots = New-Object 'System.Collections.Generic.List[object]'
$script:fakeCargoFile = Join-Path $fixture 'fixture-cargo.py'
[IO.File]::WriteAllText($script:fakeCargoFile,'import sys; print("fixture compiler warning", file=sys.stderr); sys.exit(int(sys.argv[1]))')
function Resolve-V8Artifacts { return $null }
function Enable-RustLldLinker { return $null }
function Restore-RustLldLinker {}
function cargo {
    [void]$script:cargoFlagSnapshots.Add([pscustomobject]@{RustFlags=$env:RUSTFLAGS;Arguments=@($args)})
    & python $script:fakeCargoFile $script:fakeCargoExit
    $global:LASTEXITCODE = $LASTEXITCODE
}
try {
    & git -C $fixture init --quiet
    if(Invoke-GitQuiet -Arguments @('rev-parse','--verify','--quiet','refs/tags/missing') -WorkingDirectory $fixture) { throw 'Missing Git ref was accepted.' }
    if(-not (Invoke-GitQuiet -Arguments @('status','--porcelain') -WorkingDirectory $fixture)) { throw 'Successful Git command failed.' }
    $gitFailed=$false
    try { Invoke-GitText -Arguments @('rev-parse','--verify','refs/tags/missing') -WorkingDirectory $fixture | Out-Null } catch { $gitFailed=$_.Exception.Message -match 'failed in' }
    if(-not $gitFailed) { throw 'Git failure did not retain the command exit status.' }
    $log = Join-Path $fixture 'build.log'
    Invoke-CargoBuild -SourceDirectory $fixture -LogPath $log -CacheRoot $fixture
    if(@($script:cargoFlagSnapshots|Where-Object RustFlags).Count){throw 'Default adapter build overrides upstream target flags through RUSTFLAGS.'}
    foreach($snapshot in $script:cargoFlagSnapshots){
        if((Join-Path $fixture 'msvc-link-flags.toml') -notin $snapshot.Arguments){throw 'The additive MSVC flags were not passed to Cargo.'}
    }
    if(-not (Get-Content -LiteralPath $log -Raw -Encoding UTF8).Contains('fixture compiler warning')) { throw 'Compiler warning was lost from the log.' }
    $script:fakeCargoExit = 7
    $compileFailed=$false
    try { Invoke-CargoBuild -SourceDirectory $fixture -LogPath $log -CacheRoot $fixture } catch { $compileFailed=$_.Exception.Message -match 'Cargo failed' }
    if(-not $compileFailed) { throw 'Compiler failure was accepted.' }
    $testText = 'import sys; print("fixture test passed", file=sys.stderr)'
    [IO.File]::WriteAllText((Join-Path $fixture 'test-isolated.py'),$testText)
    [IO.Directory]::CreateDirectory((Join-Path $fixture 'overload')) | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixture 'overload\test_relay.py'),$testText)
    Invoke-AdapterSmokeTest -CliPath 'unused-fixture.exe' -TimeZone 'UTC' -ProjectRoot $fixture -LogPath $log
    # Simulate only the executable version probe; copy and manifest validation remain real.
    function Get-CodexVersionLine { param([string]$CliPath) return 'codex-cli fixture' }
    $key = 'fixture-p1234'
    $seed = Join-Path $fixture 'seed'
    $seedAdapter = Join-Path $seed $key
    $bin = Join-Path $seedAdapter 'bin'
    [IO.Directory]::CreateDirectory($bin) | Out-Null
    $manifest = [ordered]@{ schema=1; version='fixture'; version_line='codex-cli fixture'; timezone_support='CODEX_TIMEZONE'; patch_sha256='1234' }
    $programs = [ordered]@{cli_path='codex.exe'; code_mode_host_path='codex-code-mode-host.exe'; windows_sandbox_setup_path='codex-windows-sandbox-setup.exe'; command_runner_path='codex-command-runner.exe'}
    foreach ($field in $programs.Keys) {
        $manifest[$field] = Join-Path $bin $programs[$field]
        [IO.File]::WriteAllText($manifest[$field], ('fixture ' + $field))
    }
    $manifest | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $seedAdapter 'adapter.json') -Encoding UTF8
    foreach ($name in @('auth.json','config.toml','build.log','sessions','sources')) { [IO.File]::WriteAllText((Join-Path $seedAdapter $name),'do not copy') }
    $target = Join-Path (Join-Path $fixture 'target') $key
    $copyArgs = @{ SeedCacheRoots=@($seed); AdapterRoot=$target; AdapterKey=$key; ExpectedVersionLine='codex-cli fixture'; ExpectedPatchSha256='1234' }
    $validateArgs = @{ExpectedVersionLine='codex-cli fixture'; ExpectedPatchSha256='1234'}
    $legacyHash = (Get-FileHash -LiteralPath (Join-Path $seedAdapter 'adapter.json')).Hash
    if (-not (Test-AdapterManifest -Manifest $manifest @validateArgs)) { throw 'Legacy cache compatibility was lost.' }
    if (Copy-VerifiedAdapterCache @copyArgs) { throw 'Legacy cache without hashes was used as a seed.' }
    if ((Get-FileHash -LiteralPath (Join-Path $seedAdapter 'adapter.json')).Hash -ne $legacyHash) { throw 'Legacy seed manifest was modified.' }
    $manifest.file_sha256 = [ordered]@{}
    foreach ($field in $programs.Keys) { $manifest.file_sha256[$programs[$field]] = (Get-FileHash -LiteralPath $manifest[$field] -Algorithm SHA256).Hash }
    $manifest | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $seedAdapter 'adapter.json') -Encoding UTF8
    $sourceHash = (Get-FileHash -LiteralPath (Join-Path $seedAdapter 'adapter.json')).Hash
    $copied = Copy-VerifiedAdapterCache @copyArgs
    if (-not $copied -or $copied.cli_path -ine (Join-Path $target 'bin\codex.exe')) { throw 'Validated cache was not reused with local paths.' }
    if (-not (Test-AdapterManifest -Manifest $copied @validateArgs -RequireFileHashes)) { throw 'Published copy failed complete hash validation.' }
    foreach ($field in $programs.Keys) {
        if ((Get-FileHash -LiteralPath $copied.$field -Algorithm SHA256).Hash -ne $manifest.file_sha256[$programs[$field]]) { throw 'Copied program differs from its verified source.' }
    }
    $files = @(Get-ChildItem -LiteralPath $target -File -Recurse)
    if ($files.Count -ne 5) { throw 'Seed copy included files outside the code and manifest allowlist.' }
    if ((Get-FileHash -LiteralPath (Join-Path $seedAdapter 'adapter.json')).Hash -ne $sourceHash) { throw 'Seed manifest was modified.' }
    [IO.File]::WriteAllText((Join-Path $target 'bin\codex.exe'),'target must survive')
    if ([IO.File]::ReadAllText((Join-Path $bin 'codex.exe')) -ne 'fixture cli_path') { throw 'Target modification changed the source binary.' }
    if (Copy-VerifiedAdapterCache @copyArgs) { throw 'Existing target was overwritten.' }
    if ([IO.File]::ReadAllText((Join-Path $target 'bin\codex.exe')) -ne 'target must survive') { throw 'Existing target changed.' }
    $script:protectedAdapterRoot = $target
    function Get-AdapterRetentionConsumers {
        param([string[]]$Paths)
        if($script:protectedAdapterRoot -in $Paths){[pscustomobject]@{ProcessId=123456}}
    }
    $blocked = $false
    try { $null = Copy-VerifiedAdapterCache @copyArgs -ReplaceInvalidCache }
    catch { $blocked = $_.Exception.Message -match '正在被进程使用' }
    if (-not $blocked -or [IO.File]::ReadAllText((Join-Path $target 'bin\codex.exe')) -ne 'target must survive') { throw 'An in-use target was replaced.' }
    $script:protectedAdapterRoot = $null
    $recovered = Copy-VerifiedAdapterCache @copyArgs -ReplaceInvalidCache
    if (-not (Test-AdapterManifest -Manifest $recovered @validateArgs -RequireFileHashes -AdapterRoot $target)) { throw 'Repair did not recover the invalid cache from a verified seed.' }
    if ($recovered.cache_origin -ne 'reused') { throw 'Reused cache origin was not recorded.' }
    $backup = (Get-ChildItem -LiteralPath (Split-Path -Parent $target) -Directory | Where-Object Name -like '*.retired-*').FullName
    if ([IO.File]::ReadAllText((Join-Path $backup 'bin\codex.exe')) -ne 'target must survive') { throw 'Repair lost the original cache files.' }
    $copyArgs.AdapterRoot = Join-Path (Join-Path $fixture 'forced') $key
    if (Copy-VerifiedAdapterCache @copyArgs -Force) { throw 'Force reused a seed cache.' }
    if (Test-Path -LiteralPath $copyArgs.AdapterRoot) { throw 'Force created a copied target.' }
    $copyArgs.ExpectedPatchSha256 = 'wrong'
    if (Copy-VerifiedAdapterCache @copyArgs) { throw 'Wrong patch cache was accepted.' }
    $copyArgs.ExpectedPatchSha256 = '1234'
    $copyArgs.ExpectedVersionLine = 'codex-cli wrong'
    if (Copy-VerifiedAdapterCache @copyArgs) { throw 'Wrong version cache was accepted.' }
    $copyArgs.ExpectedVersionLine = 'codex-cli fixture'
    foreach ($field in $programs.Keys) {
        $name = $programs[$field]
        $originalHash = $manifest.file_sha256[$name]
        foreach ($replacement in @($null, 'invalid', ('0' * 64))) {
            if ($null -eq $replacement) { $manifest.file_sha256.Remove($name) } else { $manifest.file_sha256[$name] = $replacement }
            $manifest | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $seedAdapter 'adapter.json') -Encoding UTF8
            if (Test-AdapterManifest -Manifest $manifest @validateArgs) { throw "Missing or incorrect hash was accepted: $name" }
            if (Copy-VerifiedAdapterCache @copyArgs) { throw "Seed with missing or incorrect hash was copied: $name" }
        }
        $manifest.file_sha256[$name] = $originalHash
        $manifest | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $seedAdapter 'adapter.json') -Encoding UTF8
        $originalBytes = [IO.File]::ReadAllBytes($manifest[$field])
        foreach ($content in @('', 'damaged fixture executable')) {
            [IO.File]::WriteAllText($manifest[$field], $content)
            if (Test-AdapterManifest -Manifest $manifest @validateArgs) { throw "Damaged cached program was accepted: $name" }
            if (Copy-VerifiedAdapterCache @copyArgs) { throw "Damaged seed program was copied: $name" }
        }
        [IO.File]::WriteAllBytes($manifest[$field], $originalBytes)
    }
    # Corrupt the staged destination after each real copy to exercise the second hash check.
    function Copy-Item {
        param([string]$LiteralPath, [string]$Destination)
        Microsoft.PowerShell.Management\Copy-Item -LiteralPath $LiteralPath -Destination $Destination
        [IO.File]::WriteAllText($Destination, 'damaged during copy')
    }
    try {
        if (Copy-VerifiedAdapterCache @copyArgs) { throw 'Corrupted staged programs were published.' }
        if (Test-Path -LiteralPath $copyArgs.AdapterRoot) { throw 'Failed staged copy created a target cache.' }
        $pending = @(Get-ChildItem -LiteralPath (Split-Path -Parent $copyArgs.AdapterRoot) -Directory -Force | Where-Object { $_.Name -like '*.seed-*' })
        if ($pending.Count) { throw 'Failed copy left a staging directory.' }
        if (-not (Test-AdapterManifest -Manifest $manifest @validateArgs -RequireFileHashes)) { throw 'Failed copy changed its source programs.' }
    } finally {
        Remove-Item -LiteralPath Function:\Copy-Item
    }
    $manifest.cli_path = Join-Path $fixture 'outside.exe'
    [IO.File]::WriteAllText($manifest.cli_path,'outside')
    $manifest | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $seedAdapter 'adapter.json') -Encoding UTF8
    if (Copy-VerifiedAdapterCache @copyArgs) { throw 'Manifest outside its cache was accepted.' }
    # Execute the launcher's real network scope with both successful and failed builds.
    $launcherPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'start-codex1.ps1'
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'proxy\suites.ps1')
    $launcherAst = [Management.Automation.Language.Parser]::ParseFile($launcherPath, [ref]$tokens, [ref]$errors)
    $networkScope = $launcherAst.Find({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-CodexBuildWithProxy' }, $true)
    if (-not $networkScope) { throw 'The adapter build network scope was not found.' }
    $scopeAst = [Management.Automation.Language.Parser]::ParseInput($networkScope.Extent.Text, $launcherPath, [ref]$tokens, [ref]$errors)
    $scopeBlock = $scopeAst.GetScriptBlock()
    $port = 45123
    $version = 'fixture'; $TimeZone = 'UTC'; $profileDir = $fixture; $PrepareOnly=$true
    $networkNames = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'CARGO_HTTP_PROXY')
    $originalNetwork = @{}
    foreach ($name in $networkNames) { $originalNetwork[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
    function Get-CodexLaunchPlan {
        param($ProfileDir,$TimeZone,[switch]$Basic,[switch]$AllowBuild)
        if(-not $AllowBuild){throw 'Explicit prepare mode did not allow the adapter build.'}
        if($ProfileDir -ne $fixture -or $TimeZone -ne 'UTC'){throw 'Build lost its launch profile or time zone.'}
        foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'CARGO_HTTP_PROXY')) {
            if ([Environment]::GetEnvironmentVariable($name, 'Process') -cne 'http://127.0.0.1:45123') { throw 'The build did not use its selected proxy.' }
        }
        if ($env:NO_PROXY -cne 'localhost,127.0.0.1,::1') { throw 'The build inherited an unrelated proxy bypass.' }
        $script:networkObserved = $true
        if ($script:failBuild) { throw 'fixture build failure' }
    }
    foreach ($failure in @($false, $true)) {
        $script:failBuild = $failure; $script:networkObserved = $false
        $failed = $false
        try { & $scopeBlock } catch {
            if ($_.Exception.Message -ne 'fixture build failure') { throw }
            $failed = $true
        }
        if (-not $script:networkObserved -or $failed -ne $failure) { throw 'The selected build proxy was not checked on both outcomes.' }
        foreach ($name in $networkNames) {
            if ([Environment]::GetEnvironmentVariable($name, 'Process') -cne $originalNetwork[$name]) { throw "Build changed the parent network environment: $name" }
        }
    }
    [pscustomobject]@{Status='passed';Checks='Git/compiler/test stderr; verified code-only cache copy and failure preservation; selected build proxy and environment restoration after success/failure'}
} finally {
    $env:RUSTFLAGS = $savedTestRustFlags
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($owner)) { throw 'Fixture cleanup escaped its owner.' }
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
