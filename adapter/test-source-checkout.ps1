$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
$owner=[IO.Path]::GetFullPath((Join-Path $project '.runtime\source-checkout-tests'))
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
$repository=Join-Path $fixture 'repository'
$destination=Join-Path $fixture 'checkout'
try {
    [void][IO.Directory]::CreateDirectory((Join-Path $repository 'codex-rs\core\src'))
    [IO.File]::WriteAllText((Join-Path $repository 'codex-rs\Cargo.toml'),"[workspace]`nmembers=[]`n")
    [IO.File]::WriteAllText((Join-Path $repository 'codex-rs\core\src\lib.rs'),'// fixture source')
    & git init --quiet $repository
    & git -C $repository add .
    & git -C $repository -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet -m fixture
    & git -C $repository tag rust-vfixture
    if($LASTEXITCODE -ne 0){throw 'The local source fixture was not prepared.'}
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'build-adapter.ps1'),[ref]$tokens,[ref]$errors)
    foreach($name in @('Invoke-GitText','Invoke-GitQuiet','Ensure-SourceCheckout')) {
        $node=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
        . ([scriptblock]::Create($node.Extent.Text))
    }
    $revision=Ensure-SourceCheckout -SourceDirectory $destination -SourceRoot $repository -SourceRepo 'https://example.invalid/offline-fixture' -Tag 'rust-vfixture'
    if(-not (Test-Path -LiteralPath (Join-Path $destination 'codex-rs\Cargo.toml')) -or -not (Test-Path -LiteralPath (Join-Path $destination 'codex-rs\core\src\lib.rs'))){throw 'Matching clone HEAD skipped worktree checkout.'}
    $again=Ensure-SourceCheckout -SourceDirectory $destination -SourceRoot $repository -SourceRepo 'https://example.invalid/offline-fixture' -Tag 'rust-vfixture'
    if($again -ne $revision){throw 'The cached source revision changed.'}
    [pscustomobject]@{Status='passed';Checks='matching clone HEAD creates source files; existing checkout reuses the same local revision';NetworkRequests=0}
} finally {
    if(Test-Path -LiteralPath $fixture){
        if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine $owner){throw 'Source checkout fixture escaped its owner.'}
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
