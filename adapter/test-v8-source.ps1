$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
$owner = [IO.Path]::GetFullPath((Join-Path $project '.runtime\v8-source-tests'))
$fixture = Join-Path $owner ([Guid]::NewGuid().ToString('N'))
$oldCargoHome = $env:CARGO_HOME
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'build-adapter.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Adapter parsing failed.' }
foreach ($name in @('Invoke-GitText', 'Invoke-GitQuiet', 'Resolve-V8SourceConfig')) {
    $node = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    . ([scriptblock]::Create($node.Extent.Text))
}
try {
    $env:CARGO_HOME = Join-Path $fixture 'cargo'
    $repository = Join-Path $env:CARGO_HOME 'git\db\rusty_v8-fixture'
    [void][IO.Directory]::CreateDirectory((Join-Path $repository 'src'))
    [IO.File]::WriteAllText((Join-Path $repository 'Cargo.toml'), "[package]`nname = `"v8`"`nversion = `"152.2.0`"`nedition = `"2021`"`n")
    [IO.File]::WriteAllText((Join-Path $repository 'src\lib.rs'), 'pub fn ping() {}')
    $null = Invoke-GitText -WorkingDirectory $repository -Arguments @('init', '--quiet')
    $null = Invoke-GitText -WorkingDirectory $repository -Arguments @('add', '.')
    $null = Invoke-GitText -WorkingDirectory $repository -Arguments @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '--quiet', '-m', 'crate')
    $submodule = Invoke-GitText -WorkingDirectory $repository -Arguments @('rev-parse', 'HEAD')
    [IO.File]::WriteAllText((Join-Path $repository '.gitmodules'), "[submodule `"chromium`"]`npath = chromium`nurl = https://example.invalid/never-fetch.git`n")
    $null = Invoke-GitText -WorkingDirectory $repository -Arguments @('add', '.gitmodules')
    $null = Invoke-GitText -WorkingDirectory $repository -Arguments @('update-index', '--add', '--cacheinfo', "160000,$submodule,chromium")
    $null = Invoke-GitText -WorkingDirectory $repository -Arguments @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '--quiet', '-m', 'unavailable Chromium submodule')
    $revision = Invoke-GitText -WorkingDirectory $repository -Arguments @('rev-parse', 'HEAD')
    $source = Join-Path $fixture 'source'
    $workspace = Join-Path $source 'codex-rs'
    [void][IO.Directory]::CreateDirectory((Join-Path $workspace 'src'))
    $manifest = @"
[package]
name = "adapter-v8-fixture"
version = "0.1.0"
edition = "2021"
[dependencies]
v8 = "=152.2.0"
[patch.crates-io]
v8 = { git = "https://github.com/fixture/rusty_v8.git", rev = "$revision" }
"@
    $lock = @"
version = 4

[[package]]
name = "adapter-v8-fixture"
version = "0.1.0"
dependencies = ["v8"]

[[package]]
name = "v8"
version = "152.2.0"
source = "git+https://github.com/fixture/rusty_v8.git?rev=$revision#$revision"
"@
    $manifestPath = Join-Path $workspace 'Cargo.toml'
    [IO.File]::WriteAllText($manifestPath, $manifest)
    [IO.File]::WriteAllText((Join-Path $workspace 'Cargo.lock'), $lock)
    [IO.File]::WriteAllText((Join-Path $workspace 'src\main.rs'), 'fn main() { v8::ping(); }')
    $null = Invoke-GitText -WorkingDirectory $source -Arguments @('init', '--quiet')
    $null = Invoke-GitText -WorkingDirectory $source -Arguments @('add', '.')
    $null = Invoke-GitText -WorkingDirectory $source -Arguments @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '--quiet', '-m', 'locked workspace')
    $cache = Join-Path $fixture 'adapters'
    $config = Resolve-V8SourceConfig -SourceDirectory $source -CacheRoot $cache
    $checkout = Join-Path $cache "v8\source-$revision"
    if ((Invoke-GitText -WorkingDirectory $checkout -Arguments @('rev-parse', 'HEAD')) -cne $revision) { throw 'The V8 pin changed.' }
    if (Test-Path -LiteralPath (Join-Path $checkout 'chromium\.git')) { throw 'A Chromium submodule was initialized.' }
    $nativeError = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& cargo check --quiet --offline --manifest-path $manifestPath --config $config 2>&1)
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $nativeError }
    if ($code -ne 0) { throw "Offline V8 source override failed: $($output -join [char]10)" }
    if ([IO.File]::ReadAllText($manifestPath) -cne $manifest) { throw 'The upstream manifest was edited.' }
    if ((Resolve-V8SourceConfig -SourceDirectory $source -CacheRoot $cache) -cne $config) { throw 'The pin was lost after Cargo rewrote its lock file.' }
    [IO.File]::AppendAllText((Join-Path $checkout 'src\lib.rs'), '// modified')
    $rejected = $false
    try { $null = Resolve-V8SourceConfig -SourceDirectory $source -CacheRoot $cache } catch { $rejected = $_.Exception.Message -match 'differs from the locked commit' }
    if (-not $rejected) { throw 'A modified V8 checkout was accepted.' }
    [pscustomobject]@{ Status = 'passed'; Checks = 'exact locked commit; offline Cargo compile without Chromium; upstream manifest preserved; lock rewrite reuse; modified checkout rejected'; NetworkRequests = 0 }
} finally {
    $env:CARGO_HOME = $oldCargoHome
    if (Test-Path -LiteralPath $fixture) {
        if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine $owner) { throw 'V8 fixture cleanup escaped its owner.' }
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
