$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
. (Join-Path $PSScriptRoot 'run-state.ps1')
$owner=Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\run-state-tests'
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
$profile=Join-Path $fixture 'profile'
$desktop=Join-Path $fixture 'desktop'
$session=Join-Path $profile ('clash-runtime\sessions\'+[guid]::NewGuid().ToString())
$script:checks=0
function Assert-State([bool]$Value,[string]$Message){$script:checks++;if(-not $Value){throw $Message}}
function Must-Reject([scriptblock]$Action){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-State $failed 'Invalid launch was accepted.'}
$originalAppData=$env:APPDATA
try {
    [void][IO.Directory]::CreateDirectory($session)
    # The runtime descriptor must reproduce Owl's native default profile without creating it.
    $package=Join-Path $fixture 'package'
    $resources=Join-Path $package 'app\resources'
    [void][IO.Directory]::CreateDirectory($resources)
    [IO.File]::WriteAllText((Join-Path $resources 'owl-app.ini'),"[Owl]`nUserDataDirectoryName=Codex`n")
    [IO.File]::WriteAllText((Join-Path $resources 'owl-electron-app.json'),'{"runtimeName":"owl"}')
    $script:fixturePackages=@([pscustomobject]@{Architecture='X64';Version='26.1.0.0';InstallLocation=$package})
    function Get-AppxPackage {param($Name) $script:fixturePackages}
    $env:APPDATA=Join-Path $fixture 'roaming'
    $script:CodexDefaultDesktopParts=$null
    Assert-State ((Get-CodexDefaultAppDataDirectory) -eq (Join-Path $env:APPDATA 'Codex\web\Codex')) 'Owl did not use the native notification profile.'
    Assert-State (-not (Test-Path -LiteralPath $env:APPDATA)) 'Reading the desktop layout initialized user data.'
    Remove-Item -LiteralPath (Join-Path $resources 'owl-app.ini')
    $script:CodexDefaultDesktopParts=$null
    Assert-State ((Get-CodexDefaultAppDataDirectory) -eq (Join-Path $env:APPDATA 'Codex')) 'Legacy Electron profile compatibility changed.'
    $updatedPackage=Join-Path $fixture 'package-update'
    $nestedCli=Join-Path $updatedPackage 'app\resources\bin\codex.exe'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $nestedCli))
    [IO.File]::WriteAllText($nestedCli,'fixture CLI')
    $script:fixturePackages+=@([pscustomobject]@{Architecture='X64';Version='26.2.0.0';InstallLocation=$updatedPackage})
    Assert-State ((Get-CodexDesktopPackage).InstallLocation -eq $updatedPackage -and (Get-CodexDesktopBundledCliPath) -eq $nestedCli) 'Package update or nested CLI selection used the old layout.'
    $update=@{desktop=@{pending='26.2.0.0'}}
    $before=Format-CodexDesktopVersion @{Package=$script:fixturePackages[0];Version='0.177.1'} $update
    $after=Format-CodexDesktopVersion @{Package=$script:fixturePackages[1];Version='0.177.3'} $update
    Assert-State ($before -match '26\.1\.0\.0.*26\.2\.0\.0.*0\.177\.1') 'The pending release hid the registered version.'
    Assert-State ($after -eq '桌面版 26.2.0.0 · 内置 CLI 0.177.3') 'A completed update still asks for exit.'
    $updatedResources=Join-Path $updatedPackage 'app\resources'
    [IO.File]::WriteAllText((Join-Path $updatedResources 'owl-app.ini'),"[Owl]`nUserDataDirectoryName=Updated Codex`n")
    [IO.File]::WriteAllText((Join-Path $updatedResources 'owl-electron-app.json'),' {"runtimeName":"owl"}')
    Assert-State ((Get-CodexDefaultAppDataDirectory) -eq (Join-Path $env:APPDATA 'Updated Codex\web\Updated Codex')) 'The cached default desktop directory survived a package update.'
    $newLayout=Get-Codex1InstanceLayout -ProfileDir (Join-Path $env:USERPROFILE '.codex') -DesktopPackage $script:fixturePackages[-1]
    Assert-State ($newLayout.AppDataDir -eq (Join-Path $env:APPDATA 'Updated Codex\web\Updated Codex')) 'The selected package reused an old desktop data directory.'
    $probe=Join-Path $fixture 'version %PATH% & check.cmd'
    [IO.File]::WriteAllLines($probe,@('@echo off','echo diagnostic banner','echo codex 0.167.0-alpha.fixture+2','echo diagnostic 1>&2','exit /b 0'))
    Assert-State ((Get-CodexCliVersion -CliPath $probe) -ceq '0.167.0-alpha.fixture+2') 'A diagnostic preceding the version prevented the version probe.'
    [IO.File]::WriteAllLines($probe,@('@echo off','echo codex-cli 0.167.0','echo codex 0.168.0','exit /b 0'))
    Assert-State (-not (Get-CodexCliVersion -CliPath $probe)) 'Conflicting CLI versions were accepted.'
    [IO.File]::WriteAllLines($probe,@('@echo off','echo codex-cli 0.167.0','exit /b 7'))
    Assert-State (-not (Get-CodexCliVersion -CliPath $probe)) 'A failed CLI probe was accepted.'
    [IO.File]::WriteAllLines($probe,@('@echo off','for /L %%I in (1,1,1200) do @echo version probe diagnostic 1>&2','echo codex-cli 0.167.0','exit /b 0'))
    Assert-State ((Get-CodexCliVersion -CliPath $probe) -ceq '0.167.0') 'The version probe stalled on a full diagnostic pipe.'
    [IO.File]::WriteAllLines($probe,@('@echo off','> "%~dp0probe-started" echo started','echo codex-cli 9.9.9',':wait','goto wait'))
    $probeTimer=[Diagnostics.Stopwatch]::StartNew()
    $unavailable=Get-CodexCliVersion -CliPath $probe -TimeoutMilliseconds 400
    Assert-State ([IO.File]::Exists((Join-Path $fixture 'probe-started')) -and -not $unavailable -and $probeTimer.Elapsed.TotalSeconds -lt 3) 'A stalled CLI bypassed the timeout or supplied a version before exit.'
    $env:APPDATA=$originalAppData

    $script:root=[pscustomobject]@{ProcessId=60001;Name='ChatGPT.exe';CommandLine=('ChatGPT.exe --user-data-dir="'+$desktop+'" --proxy-server=socks5://127.0.0.1:45123');CreationDate=[DateTime]::UtcNow.AddMinutes(-1)}
    $script:roots=@($script:root);$script:alive=@(60002,60003,60004);$script:singletons=@($desktop);$script:present=$true
    function Get-Codex1InstanceLayout {param($ProfileDir) [pscustomobject]@{Kind='isolated';AppDataDir=$desktop;LegacyAppDataDir=($desktop+'-old')}}
    $script:lifecycleReads=0;$script:processStamp='60001:first';$script:windowVisible=$true
    function Get-Codex1LifecycleStatus {param($ProfileDir) $script:lifecycleReads++;[pscustomobject]@{Running=($script:roots.Count -gt 0);MainProcesses=$script:roots;BackgroundOnly=(-not $script:windowVisible)}}
    function Get-CodexDesktopProcessStamp {$script:processStamp}
    function Test-Codex1VisibleMainWindow {param($Identity) $script:windowVisible}
    function Get-CimInstance {param($ClassName,$Filter) if($script:present){$script:root}}
    function Get-Codex1SingletonDirectories {param($ProcessId) $script:singletons}
    function Get-Process { [CmdletBinding()]param($Id) if($Id -in $script:alive){[pscustomobject]@{Id=$Id}} }
    $hash=(Get-FileHash -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'proxy\routing-rules.json') -Algorithm SHA256).Hash
    $ready=[ordered]@{Port=45123;EnginePid=60003;EnginePids=@(60003,60004);SupervisorPid=60002;Label='365VPN · 美国';RoutingSha256=$hash;RoutingVersion='fixture-v1'}
    $readyPath=Join-Path $session 'ready.json';$ackPath=Join-Path $session 'owner-ack.json'
    '{"timezone":"America/Los_Angeles"}'|Set-Content -LiteralPath (Join-Path $profile 'codex1-runtime.json') -Encoding UTF8
    $script:backendStatus='ready';$script:backendMode='enhanced'
    function Get-Codex1BackendEnvironment {param($RootProcessId,$ProfileDir,$ProxyPort,$TimeZone) [pscustomobject]@{Status=$script:backendStatus;Mode=$script:backendMode;BackendPids=@(60005)}}
    function Save-Ready {$ready|ConvertTo-Json|Set-Content -LiteralPath $readyPath -Encoding UTF8}
    Save-Ready
    '{"pid":60001}'|Set-Content -LiteralPath $ackPath -Encoding UTF8
    & {
        $ackTime=[IO.File]::GetLastWriteTimeUtc($ackPath)
        [IO.File]::SetLastWriteTimeUtc($ackPath,$script:root.CreationDate.AddMinutes(-1).ToUniversalTime())
        try {
            function Get-Content {
                param($LiteralPath,[switch]$Raw,$Encoding)
                if($LiteralPath -in @($ackPath,$readyPath)){$script:obsoleteReceiptReads++}
                Microsoft.PowerShell.Management\Get-Content @PSBoundParameters
            }
            $script:obsoleteReceiptReads=0
            $expired=Get-CodexAssistantRunState -ProfileDir $profile -InstanceName 'Codex'
            Assert-State ($expired.Status -eq 'unverified' -and $script:obsoleteReceiptReads -eq 0) 'Polling read or accepted a receipt older than the desktop process.'
        } finally {[IO.File]::SetLastWriteTimeUtc($ackPath,$ackTime)}
    }
    $value=Get-CodexAssistantRunState -ProfileDir $profile -InstanceName 'Codex'
    Assert-State ($value.Status -eq 'managed' -and $value.Kind -eq 'Success') 'A verified owner lost its selected route.'
    $cache=@{}
    $reads=$script:lifecycleReads
    $visible=Get-CodexAssistantRunState $profile 'Codex' -LifecycleCache $cache
    $script:windowVisible=$false
    $hidden=Get-CodexAssistantRunState $profile 'Codex' -LifecycleCache $cache
    Assert-State ($script:lifecycleReads -eq $reads+1 -and $hidden.Title -like '后台运行*' -and $hidden.Signature -cne $visible.Signature) 'Foreground polling repeated the process census or missed a window visibility change.'
    $script:windowVisible=$true
    $script:backendMode='basic'
    $visibleBasic=Get-CodexAssistantRunState $profile 'Codex' -LifecycleCache $cache
    $script:windowVisible=$false
    $hiddenBasic=Get-CodexAssistantRunState $profile 'Codex' -LifecycleCache $cache
    Assert-State ($visibleBasic.Title -like '运行中*保底模式*' -and $hiddenBasic.Title -like '后台运行*保底模式*' -and $hiddenBasic.Status -eq 'managed') 'Basic mode concealed the window visibility state.'
    $script:backendMode='enhanced';$script:windowVisible=$true
    $script:processStamp='60001:second'
    $null=Get-CodexAssistantRunState $profile 'Codex' -LifecycleCache $cache
    Assert-State ($script:lifecycleReads -eq $reads+2) 'A reused PID did not invalidate the lifecycle cache.'
    $cache.ObservedAt=[DateTime]::UtcNow.AddSeconds(-21)
    $null=Get-CodexAssistantRunState $profile 'Codex' -LifecycleCache $cache
    Assert-State ($script:lifecycleReads -eq $reads+3) 'The foreground cache outlived its refresh interval.'
    $script:processStamp=$null
    $null=Get-CodexAssistantRunState $profile 'Codex' -LifecycleCache $cache
    Assert-State ($script:lifecycleReads -eq $reads+4 -and -not $cache.Count) 'An incomplete desktop process stamp retained stale state.'
    $nested=Join-Path $session 'app'
    [void][IO.Directory]::CreateDirectory($nested)
    [IO.File]::Move($readyPath,(Join-Path $nested 'ready.json'))
    [IO.File]::Copy($ackPath,(Join-Path $nested 'owner-ack.json'))
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'unverified') 'A ready record under SDK data was accepted.'
    Save-Ready
    $script:backendMode='basic'
    $basic=Get-CodexAssistantRunState -ProfileDir $profile -InstanceName 'Codex'
    Assert-State ($basic.Status -eq 'managed' -and $basic.Title -match '保底模式' -and $basic.Detail -match '基础后台') 'Basic mode was misreported as enhanced startup.'
    $script:backendMode='enhanced'
    $script:backendStatus='mismatch'
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'outdated') 'A backend with stale proxy variables retained success status.'
    $script:backendStatus='pending'
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'initializing') 'A backend still starting was reported as verified.'
    $script:backendStatus='unreadable'
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'unverified') 'An unreadable backend was reported as verified.'
    $script:backendStatus='ready'
    $script:roots=@($script:root,[pscustomobject]@{ProcessId=60010;CommandLine='ChatGPT.exe'})
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'duplicate') 'Two roots were reported as one successful launch.'
    $script:roots=@([pscustomobject]@{ProcessId=60010;CommandLine='ChatGPT.exe'})
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'system') 'An official activation inherited saved route status.'
    $script:roots=@()
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'stopped') 'An exited instance retained its launch status.'
    $script:roots=@($script:root)
    $created=$script:root.CreationDate;$script:root.CreationDate=[DateTime]::UtcNow.AddSeconds(10)
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'unverified') 'A recycled process identifier took ownership of an old route.'
    $script:root.CreationDate=$created
    '{"pid":60010}'|Set-Content -LiteralPath $ackPath -Encoding UTF8
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'unverified') 'Another instance owner was accepted.'
    '{"pid":60001}'|Set-Content -LiteralPath $ackPath -Encoding UTF8
    $ready.RoutingSha256='old-policy';Save-Ready
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'outdated') 'A stale policy was reported as current.'
    $ready.RoutingSha256=$hash;Save-Ready
    $command=$script:root.CommandLine
    $script:root.CommandLine=$command.Replace($desktop,$desktop+'-old')
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'outdated') 'A legacy desktop root was reported as current.'
    $script:root.CommandLine=$command
    $script:alive=@(60002,60003)
    Assert-State ((Get-CodexAssistantRunState $profile 'Codex').Status -eq 'unverified') 'A dead routing worker retained success status.'
    $script:alive=@(60002,60003,60004)
    $identity=Assert-Codex1LaunchedProcess -ProfileDir $profile -ProcessId 60001 -ProxyPort 45123 -TimeoutSeconds 0
    Assert-State ($identity.ProcessId -eq 60001) 'The verified client identity was lost.'
    & {
        $requested=[datetime]::UtcNow
        $client=$script:root.PSObject.Copy()
        $client.CreationDate=$requested.AddMilliseconds(10)
        $client|Add-Member NoteProperty ExecutablePath 'C:\fixture\ChatGPT.exe'
        $incomplete=$client.PSObject.Copy()
        $incomplete.CommandLine=$null
        $samples=@{Reads=0}
        function Get-CimInstance {
            param($ClassName,$Filter)
            $samples.Reads++
            if($samples.Reads -eq 1){$incomplete}else{$client}
        }
        $identity=Assert-Codex1LaunchedProcess -ProfileDir $profile -ProcessId 60001 -ProxyPort 45123 -TimeoutSeconds 2 -LaunchRequestedAt $requested -ExpectedExecutable $client.ExecutablePath
        Assert-State ($samples.Reads -eq 2 -and $identity.ProcessId -eq 60001) 'A just-spawned client was rejected before its launch arguments became available.'
    }
    $script:present=$false
    Must-Reject {Assert-Codex1LaunchedProcess $profile 60001 45123 -TimeoutSeconds 0}
    $script:present=$true
    Must-Reject {Assert-Codex1LaunchedProcess $profile 60001 45124 -TimeoutSeconds 0}
    $script:singletons=@($desktop+'-other')
    Must-Reject {Assert-Codex1LaunchedProcess $profile 60001 45123 -TimeoutSeconds 0}
    $script:root|Add-Member NoteProperty ExecutablePath 'C:\fixture\ChatGPT.exe'
    $requested=[datetime]::UtcNow
    $rollback=$null
    $verification=@{ProfileDir=$profile;ProcessId=60001;ProxyPort=45123;TimeoutSeconds=0;
        RollbackIdentity=[ref]$rollback;LaunchRequestedAt=$requested;ExpectedExecutable=$script:root.ExecutablePath}
    Must-Reject {Assert-Codex1LaunchedProcess @verification}
    Assert-State ($null -eq $rollback) 'A pre-existing process authorized launch rollback.'
    $script:root.CreationDate=$requested.AddMilliseconds(10)
    $verification.ExpectedExecutable='C:\different\ChatGPT.exe'
    Must-Reject {Assert-Codex1LaunchedProcess @verification}
    Assert-State ($null -eq $rollback) 'A different package executable authorized launch rollback.'
    $verification.ExpectedExecutable=$script:root.ExecutablePath
    Must-Reject {Assert-Codex1LaunchedProcess @verification}
    Assert-State (Test-Codex1ProcessIdentity $script:root $rollback) 'The proven process identity was lost before a singleton timeout.'
    $rollback=$null
    $verification.ProxyPort=45124
    Must-Reject {Assert-Codex1LaunchedProcess @verification}
    Assert-State (Test-Codex1ProcessIdentity $script:root $rollback) 'A proven launch with a wrong proxy lost its rollback identity.'
    $verification.ProxyPort=45123
    $script:root.CreationDate=$requested.AddSeconds(1)
    $script:singletons=@($desktop)
    Must-Reject {Assert-Codex1LaunchedProcess @verification}
    Assert-State (-not (Test-Codex1ProcessIdentity $script:root $rollback)) 'A reused PID replaced the rollback identity.'
    Assert-State ((Get-Codex1CommandLineValue 'ChatGPT.exe --proxy-server=one --proxy-server=two' 'proxy-server') -eq $null) 'Ambiguous proxy arguments were accepted.'
    $specialDesktop=Join-Path $fixture 'profile --type=personal --user-data-dir=notes'
    $specialLayout=[pscustomobject]@{Kind='isolated';AppDataDir=$specialDesktop;LegacyAppDataDir=$desktop}
    $specialRoot=$script:root.PSObject.Copy()
    $specialRoot.CommandLine='ChatGPT.exe --user-data-dir="'+$specialDesktop+'"'
    Assert-State (Test-Codex1InstanceMainProcess $specialRoot $specialLayout) 'A switch-like directory name was misread as a child process.'
    Assert-State ((Get-Codex1LifecycleTree -Layout $specialLayout -Snapshot @($specialRoot)).Roots.Count -eq 1) 'The process tree rejected a main process with a switch-like directory name.'
    $specialRoot.CommandLine+=' --type=renderer'
    Assert-State (-not (Test-Codex1InstanceMainProcess $specialRoot $specialLayout)) 'An actual child switch was ignored.'
    [pscustomobject]@{Status='passed';Checks=$script:checks;Scope='native desktop layout, duplicate and route state, owner generations and verified startup'}
} finally {
    $env:APPDATA=$originalAppData
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($owner)){throw 'Fixture cleanup escaped its owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
