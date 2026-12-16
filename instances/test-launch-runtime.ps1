$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
$owner=Join-Path $project '.runtime\startup-resilience'
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
function Assert-Runtime([bool]$Value,[string]$Message){if(-not $Value){throw $Message}}
try {
    $relative=@('instances\launch-runtime.ps1','adapter\build-adapter.ps1',
        'standalone-helper\target\release\node-runtime-v4\codex-node-repl-zone.exe',
        'standalone-helper\target\release\node-runtime-v4\node-repl-proxy.cjs',
        'standalone-helper\target\release\relay-runtime-v2\codex-overload-backend.exe',
        'standalone-helper\node_modules\undici\package.json','standalone-helper\node_modules\socks\package.json','standalone-helper\node_modules\socks-proxy-agent\package.json',
        'third_party\codex-overload-fix\relay\relay.py','cache\bin\codex.exe',
        'cache\bin\codex-code-mode-host.exe','cache\bin\codex-windows-sandbox-setup.exe','cache\bin\codex-command-runner.exe')
    foreach($name in $relative){$path=Join-Path $fixture $name;[void][IO.Directory]::CreateDirectory((Split-Path $path));[IO.File]::WriteAllText($path,'fixture')}
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'launch-runtime.ps1') -Destination (Join-Path $fixture 'instances\launch-runtime.ps1')
    $builder=Join-Path $fixture 'adapter\build-adapter.ps1'
    [IO.File]::WriteAllText($builder,@'
param($SeedCacheRoots,$Version,$TimeZone,$CacheRoot,$SourceRoot,[switch]$CacheOnly)
if(-not $CacheOnly){throw 'Startup attempted a full build.'}
[pscustomobject]@{Status='cached';CliPath=(Join-Path $PSScriptRoot '..\cache\bin\codex.exe')}
exit 0
'@)
    Copy-Item -LiteralPath (Join-Path $project 'adapter\sandbox-runtime.ps1') -Destination (Join-Path $fixture 'adapter\sandbox-runtime.ps1')
    . (Join-Path $fixture 'instances\launch-runtime.ps1')
    function Get-CodexSandboxOwnership {$null}
    $parameters=@{ProfileDir=(Join-Path $fixture 'profile');Version='fixture';TimeZone='UTC';BundledCli='official-cli.exe'}
    $value=Get-CodexLaunchRuntime @parameters
    Assert-Runtime ($value.Mode -eq 'enhanced' -and $value.LaunchCli -like '*codex-overload-backend.exe') 'A healthy cached runtime was not reused.'
    function Get-CodexSandboxOwnership {[pscustomobject]@{ProfileDir='C:\fixture-primary'}}
    [IO.File]::WriteAllText($builder,@'
param($SeedCacheRoots,$Version,$TimeZone,$CacheRoot,$SourceRoot,$SandboxProfileDir,[switch]$CacheOnly)
if(-not $CacheOnly -or -not $SandboxProfileDir){throw 'The required sandbox profile was not selected.'}
[pscustomobject]@{Status='cached';CliPath=(Join-Path $PSScriptRoot '..\cache\bin\codex.exe');SandboxNamespace='fixture-namespace'}
exit 0
'@)
    $isolated=Get-CodexLaunchRuntime @parameters
    Assert-Runtime ($isolated.Mode -eq 'enhanced' -and $isolated.SandboxNamespace -eq 'fixture-namespace') 'Enhanced startup lost the isolated sandbox.'
    $isolated=Get-CodexLaunchRuntime @parameters -Basic
    Assert-Runtime ($isolated.Mode -eq 'basic' -and $isolated.CliPath -ne $parameters.BundledCli -and $isolated.LaunchCli -eq $isolated.CliPath -and $isolated.SandboxNamespace -eq 'fixture-namespace') 'Basic startup reverted to the conflicting global sandbox.'
    & {
        $primary=$parameters.Clone()
        $primary.ProfileDir=Join-Path $env:USERPROFILE '.codex'
        function Get-CodexSandboxOwnership {[pscustomobject]@{ProfileDir=$primary.ProfileDir}}
        $wrapper=Join-Path $fixture $relative[2]
        [IO.File]::Move($wrapper,$wrapper+'.missing')
        try {
            $official=Get-CodexLaunchRuntime @primary
            Assert-Runtime ($official.Mode -eq 'basic' -and $official.LaunchCli -ceq '' -and -not $official.SandboxNamespace) 'An optional cached adapter displaced Desktop discovery during automatic fallback.'
        } finally {[IO.File]::Move($wrapper+'.missing',$wrapper)}
    }
    [IO.File]::WriteAllText($builder,"throw 'Fixture adapter unavailable.'")
    $blocked=$false
    try {$null=Get-CodexLaunchRuntime @parameters} catch {$blocked=$_.Exception.Message -match '独立沙盒后台未就绪'}
    Assert-Runtime $blocked 'A missing mandatory sandbox adapter fell back to the known broken runtime.'
    [IO.File]::WriteAllText($builder,"throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('fixture busy'),'CodexAdapterCacheBusy',[Management.Automation.ErrorCategory]::ResourceBusy,'fixture')")
    $whenBusy=Get-CodexLaunchRuntime @parameters -Basic
    Assert-Runtime ($whenBusy.CliPath -eq $parameters.BundledCli -and $whenBusy.LaunchCli -ceq '' -and $whenBusy.Mode -eq 'basic') 'A busy cache blocked the official backend.'
    $fixtureRecovery=@{Calls=0;Fails=$false;Code='';ExpectedPort=0}
    $repairScript=Join-Path $fixture 'repair\launch-adapter.ps1'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $repairScript))
    [IO.File]::WriteAllText($repairScript,@'
function Repair-Codex1RequiredLaunchAdapter {
    param($ProfileDir,$Version,$TimeZone,$EnvironmentId,[int]$Port)
    if($ProfileDir -ne $parameters.ProfileDir -or $Port -ne $fixtureRecovery.ExpectedPort -or
        ($Port -and $EnvironmentId) -or (-not $Port -and $EnvironmentId -cne '365vpn-us')){
        throw 'Wrong profile or route for recovery.'
    }
    $fixtureRecovery.Calls++
    if($fixtureRecovery.Fails){throw 'fixture build failure'}
}
'@)
    [IO.File]::WriteAllText($builder,@'
if($fixtureRecovery.Calls -eq 0){
    throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('fixture'),$fixtureRecovery.Code,[Management.Automation.ErrorCategory]::ResourceUnavailable,'fixture')
}
[pscustomobject]@{Status='cached';CliPath='fixture-isolated-cli.exe';SandboxNamespace='fixture-namespace'}
exit 0
'@)
    foreach($code in 'CodexAdapterCacheBusy','CodexAdapterCacheMiss'){
        $fixtureRecovery.Code=$code
        $fixtureRecovery.Calls=0
        $ready=Get-CodexLaunchRuntime @parameters -Basic -PrepareRequiredSandbox -EnvironmentId '365vpn-us'
        Assert-Runtime ($fixtureRecovery.Calls -eq 0 -and $ready.Mode -eq 'basic' -and $ready.CliPath -eq $parameters.BundledCli -and $ready.LaunchCli -ceq '' -and -not $ready.SandboxNamespace) 'Basic startup attempted a build or skipped the official package entry.'
    }
    function Get-CodexSandboxOwnership {$null}
    [IO.File]::WriteAllText($builder,"throw 'Fixture adapter unavailable.'")
    $value=Get-CodexLaunchRuntime @parameters
    Assert-Runtime ($value.Mode -eq 'basic' -and $value.CliPath -eq 'official-cli.exe' -and $value.Reason -match 'Fixture adapter') 'An adapter failure blocked fallback.'
    $value=Get-CodexLaunchRuntime @parameters -Basic
    Assert-Runtime ($value.Mode -eq 'basic' -and -not $value.Reason -and -not $value.NodeRepl) 'Explicit basic startup still depends on enhanced components.'
    $primary=$parameters.Clone()
    $primary.ProfileDir=Join-Path $env:USERPROFILE '.codex'
    function Get-CodexSandboxOwnership {[pscustomobject]@{ProfileDir=$primary.ProfileDir}}
    foreach($basicMode in $true,$false){
        $official=Get-CodexLaunchRuntime @primary -Basic:$basicMode
        Assert-Runtime ($official.Mode -eq 'basic' -and $official.LaunchCli -ceq '' -and $official.CliPath -eq $primary.BundledCli) 'The main desktop received an explicit official CLI override.'
    }
    $primary.Version=''
    $official=Get-CodexLaunchRuntime @primary
    Assert-Runtime ($official.Mode -eq 'basic' -and $official.LaunchCli -ceq '') 'A failed version probe blocked official CLI discovery for the main instance.'
    function Get-CodexSandboxOwnership {$null}
    $unknown=Get-CodexLaunchRuntime -ProfileDir $parameters.ProfileDir -Version '' -TimeZone UTC -BundledCli $parameters.BundledCli
    Assert-Runtime ($unknown.Mode -eq 'basic' -and $unknown.Reason -match 'CLI 版本' -and $unknown.CliPath -eq $parameters.BundledCli) 'An unknown CLI version tried to load an adapter.'
    Remove-Item -LiteralPath (Join-Path $fixture $relative[2])
    $value=Get-CodexLaunchRuntime @parameters
    Assert-Runtime ($value.Mode -eq 'basic' -and $value.Reason -match 'codex-node-repl-zone.exe') 'A missing Node wrapper blocked fallback.'
    # The real cache-only path must fail promptly without downloading or compiling.
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $miss=$false
    try { & (Join-Path $project 'adapter\build-adapter.ps1') -Version 'fixture-empty-cache' -TimeZone UTC -CacheRoot (Join-Path $fixture 'empty-cache') -SourceRoot (Join-Path $fixture 'missing-source') -CacheOnly | Out-Null }
    catch [Management.Automation.ItemNotFoundException] { $miss=$_.Exception.Message -match '通过校验的后台缓存' }
    Assert-Runtime ($miss -and $clock.Elapsed.TotalSeconds -lt 10) 'Cache-only startup waited for or attempted a full build.'
    & {
        $script:packageSequence=New-Object 'System.Collections.Generic.Queue[object]'
        foreach($version in 'old','new','new'){
            $script:packageSequence.Enqueue([pscustomobject]@{PackageFullName=$version})
        }
        function Get-CodexDesktopPackage {$script:packageSequence.Dequeue()}
        function Get-CodexInstalledVersion {
            param($Package,[switch]$AllowUnknownVersion)
            if($Package.PackageFullName -eq 'old'){throw 'Previous package was removed during update.'}
            [pscustomobject]@{Version='0.2.0';CliPath='new-official.exe'}
        }
        function Get-CodexDesktopApplication {
            param($Package)
            [pscustomobject]@{Id='App';Executable=($Package.PackageFullName+'-desktop.exe')}
        }
        $plan=Get-CodexLaunchPlan -ProfileDir $parameters.ProfileDir -TimeZone UTC -Basic
        Assert-Runtime ($plan.Package.PackageFullName -eq 'new' -and $plan.Application.Executable -eq 'new-desktop.exe' -and
            $plan.Runtime.CliPath -eq 'new-official.exe') 'A package update left the desktop and backend on different installation snapshots.'
        $script:packageSequence.Enqueue($plan.Package)
        $reused=Get-CodexLaunchPlan -ProfileDir $parameters.ProfileDir -TimeZone UTC -Basic -Package $plan.Package
        Assert-Runtime ($reused.Package -eq $plan.Package -and $script:packageSequence.Count -eq 0) 'The initial package was rediscovered or its freshness check was skipped.'
    }
    & {
        $newPackage=[pscustomobject]@{PackageFullName='new'}
        $oldPackage=[pscustomobject]@{PackageFullName='old'}
        $calls=[Collections.Generic.List[string]]::new()
        function Get-CodexDesktopPackage { $newPackage }
        function Get-CodexInstalledVersion {
            param($Package,[switch]$AllowUnknownVersion)
            [pscustomobject]@{Version=$Package.PackageFullName;CliPath='fixture-cli.exe'}
        }
        function Get-CodexDesktopApplication { @{Executable='fixture-desktop.exe';Id='App'} }
        function Get-CodexLaunchRuntime {
            param($ProfileDir,$Version,$TimeZone,$BundledCli,[switch]$Basic,[switch]$AllowBuild,[switch]$PrepareRequiredSandbox,$EnvironmentId,$ProxyPort)
            $calls.Add("$Version,$([bool]$PrepareRequiredSandbox),$EnvironmentId,$ProxyPort")
            if(-not $PrepareRequiredSandbox){throw 'Required sandbox preparation was disabled during a package update.'}
            @{Mode='basic'}
        }
        $plan=Get-CodexLaunchPlan -ProfileDir $parameters.ProfileDir -TimeZone UTC -Package $oldPackage -PrepareRequiredSandbox -EnvironmentId fixture -ProxyPort 45123
        Assert-Runtime ($plan.Package -eq $newPackage -and ($calls -join ';') -ceq 'old,True,fixture,45123;new,True,fixture,45123') 'The refreshed package did not inherit the sandbox preparation and route.'
    }
    $launchProfile=Join-Path $fixture 'profile'
    [void][IO.Directory]::CreateDirectory($launchProfile)
    $dotenv=Join-Path $launchProfile '.env'
    $original="KEEP=before`r`n# BEGIN CodexNetworkProxyHotpatch`r`nHTTP_PROXY=socks5h://127.0.0.1:54770`r`nHTTPS_PROXY=socks5h://127.0.0.1:54770`r`nALL_PROXY=socks5h://127.0.0.1:54770`r`nNO_PROXY=localhost,127.0.0.1,::1`r`nUSER_ADDITION=preserved`r`n# END CodexNetworkProxyHotpatch`r`nTAIL=after`r`n"
    [IO.File]::WriteAllText($dotenv,$original)
    $removed=Clear-CodexLaunchProxyOverrides -ProfileDir $launchProfile
    $expected="KEEP=before`r`nUSER_ADDITION=preserved`r`nTAIL=after`r`n"
    Assert-Runtime ([IO.File]::ReadAllText($dotenv) -ceq $expected) 'Legacy proxy removal changed unrelated environment entries.'
    Assert-Runtime ([IO.File]::ReadAllText($removed.BackupPath) -ceq $original) 'Legacy proxy removal did not preserve a backup.'
    Assert-Runtime ($null -eq (Clear-CodexLaunchProxyOverrides -ProfileDir $launchProfile)) 'Legacy proxy removal is not idempotent.'
    $custom="HTTPS_PROXY=http://127.0.0.1:45111`nKEEP=custom`n"
    [IO.File]::WriteAllText($dotenv,$custom)
    $null=Clear-CodexLaunchProxyOverrides -ProfileDir $launchProfile
    Assert-Runtime ([IO.File]::ReadAllText($dotenv) -ceq $custom) 'A custom proxy outside the repair block was changed.'
    $kept=@'
# Keep this comment and all non-proxy variables.
NOTES='Line one
HTTP_PROXY=literal text within NOTES
Line three'
VALUE="quotes \" and # stay intact" # comment
'@
    $kept += "`n"
    $overrides=@'
http_proxy=http://127.0.0.1:57777
export HTTPS_PROXY = "http://127.0.0.1:57777" # old desktop proxy
ALL_PROXY=http://127.0.0.1:57777
NO_PROXY=*
'@
    $basicEnv=$kept+$overrides
    [IO.File]::WriteAllText($dotenv,$basicEnv)
    $removed=Clear-CodexLaunchProxyOverrides -ProfileDir $launchProfile -Basic
    Assert-Runtime ([IO.File]::ReadAllText($dotenv) -ceq $kept) 'Basic mode did not remove exactly the proxy assignments.'
    Assert-Runtime ([IO.File]::ReadAllText($removed.BackupPath) -ceq $basicEnv) 'Basic mode did not back up the original dotenv file.'
    Assert-Runtime ($null -eq (Clear-CodexLaunchProxyOverrides -ProfileDir $launchProfile -Basic)) 'Basic mode rewrote an already-clean dotenv file.'
    $incomplete="# BEGIN CodexNetworkProxyHotpatch`nHTTP_PROXY=http://127.0.0.1:45111`n"
    [IO.File]::WriteAllText($dotenv,$incomplete)
    $rejected=$false
    try {$null=Clear-CodexLaunchProxyOverrides -ProfileDir $launchProfile} catch {$rejected=$true}
    Assert-Runtime ($rejected -and [IO.File]::ReadAllText($dotenv) -ceq $incomplete) 'An incomplete legacy block was overwritten.'
    [pscustomobject]@{Status='passed';Checks='cached backend, automatic and explicit basic mode, legacy cleanup, basic proxy cleanup, multiline values, backup, repeated launch'}
} finally {
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($owner)){throw 'Fixture escaped its owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
