$ErrorActionPreference='Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'launcher-core.ps1')
. (Join-Path $PSScriptRoot 'status.ps1')
if(('CodexRepair.Sqlite' -as [type]) -or (Get-Command Invoke-Codex1Repair -ErrorAction SilentlyContinue)){
    throw 'Refreshing repair status loaded SQLite helpers or modifying operations.'
}
. (Join-Path $PSScriptRoot 'core.ps1')
function Get-CodexSandboxOwnership {if($script:registeredProfile){[pscustomobject]@{ProfileDir=$script:registeredProfile}}}
$script:checks=0
function Assert-Repair([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
$fixtureParent=Join-Path $PSScriptRoot '.test-fixtures'
$fixture=Join-Path $fixtureParent ([Guid]::NewGuid().ToString('N'))
$sourceLink=$null
$oldUser=$env:USERPROFILE;$oldLocal=$env:LOCALAPPDATA
[void][IO.Directory]::CreateDirectory($fixture)
try{
    $env:USERPROFILE=Join-Path $fixture 'user';$env:LOCALAPPDATA=Join-Path $fixture 'local'
    $profile=Join-Path $env:USERPROFILE '.codex1'
    $ordinary=Join-Path $env:USERPROFILE '.codex'
    $settings=Join-Path $env:USERPROFILE '.codex-session-delete\settings.json'
    $shared=Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
    foreach($directory in @($profile,$ordinary,(Split-Path $settings),$shared)){[void][IO.Directory]::CreateDirectory($directory)}
    $oldSqliteHome=$env:CODEX_SQLITE_HOME
    try {
        $env:CODEX_SQLITE_HOME=$ordinary
        $info=New-Codex1SandboxRepairStartInfo -CliPath (Join-Path $fixture 'never-started.exe') -ConfigRoot $profile -WorkingDirectory $fixture
        Assert-Repair ($info.EnvironmentVariables['CODEX_HOME'] -eq $profile -and $info.EnvironmentVariables['CODEX_SQLITE_HOME'] -eq $profile) 'Sandbox setup inherited another profile storage directory.'
        Assert-Repair ($env:CODEX_SQLITE_HOME -eq $ordinary) 'Sandbox environment preparation changed the parent process.'
        Assert-Repair (-not $info.UseShellExecute -and $info.CreateNoWindow -and $info.Arguments -match 'sandbox_mode=workspace-write') 'Sandbox managed process contract changed.'
    } finally {$env:CODEX_SQLITE_HOME=$oldSqliteHome}
    [IO.File]::WriteAllText((Join-Path $ordinary 'config.toml'),'ordinary-preserved')
    [IO.File]::WriteAllText($settings,'global-settings-preserved')
    [IO.File]::WriteAllText((Join-Path $shared 'sentinel.txt'),'shared-preserved')
    # Invalid JSON must be reported without displaying or changing credentials.
    [IO.File]::WriteAllText((Join-Path $profile 'auth.json'),'not-json-never-read')
    $script:resources=Join-Path $fixture 'package\app\resources'
    [void][IO.Directory]::CreateDirectory((Join-Path $script:resources 'cua_node\bin'))
    [void][IO.Directory]::CreateDirectory((Join-Path $script:resources 'cua_node\dependencies'))
    foreach($name in @('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe','rg.exe','cua_node\manifest.json','cua_node\bin\node.exe','cua_node\bin\node_repl.exe','cua_node\dependencies\nested.js')){[IO.File]::WriteAllText((Join-Path $script:resources $name),('fixture-'+$name))}
    $script:packageName='fixture-package';$script:switchDuringVersion=$false;$script:versionReads=0
    function Get-CodexDesktopPackage {[pscustomobject]@{InstallLocation=(Split-Path (Split-Path $script:resources));Version='fixture';PackageFullName=$script:packageName}}
    $script:resolverChanged=$false
    $script:resolverReads=0
    function Get-Codex1SharedRuntimeContract {
        param($Package)
        $script:resolverReads++
        if($script:resolverChanged){throw '模拟桌面加载规则变化。'}
        [pscustomobject]@{Resources=(Join-Path $Package.InstallLocation 'app\resources');CliNames=@('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe')}
    }
    $script:fakeProject=Join-Path $fixture 'assistant-project'
    foreach($relative in @('adapter','upstream','standalone-helper\target\release\node-runtime-v4','standalone-helper\target\release\relay-runtime-v2','standalone-helper\node_modules\undici','standalone-helper\node_modules\socks','standalone-helper\node_modules\socks-proxy-agent','third_party\codex-overload-fix\relay','strict-network\.venv')){[void][IO.Directory]::CreateDirectory((Join-Path $script:fakeProject $relative))}
    foreach($relative in @('adapter\timezone-adapter.patch','standalone-helper\package-helper.exe','standalone-helper\target\release\node-runtime-v4\codex-node-repl-zone.exe','standalone-helper\target\release\node-runtime-v4\node-repl-proxy.cjs','standalone-helper\target\release\relay-runtime-v2\codex-overload-backend.exe','standalone-helper\node_modules\undici\package.json','standalone-helper\node_modules\socks\package.json','standalone-helper\node_modules\socks-proxy-agent\package.json','third_party\codex-overload-fix\relay\relay.py','strict-network\.venv\pyvenv.cfg')){[IO.File]::WriteAllText((Join-Path $script:fakeProject $relative),'fixture-valid-component')}
    function Get-Codex1RepairProjectRoot {$script:fakeProject}
    foreach($variant in 'timezone-world-state-0.171.0-alpha.13.2.patch','relay-provider.patch'){
        [IO.File]::WriteAllText((Join-Path $script:fakeProject ('adapter\'+$variant)),'fixture patch')
    }
    function Get-CodexInstalledVersion {
        param($Package=(Get-CodexDesktopPackage))
        $script:versionReads++
        if($script:switchDuringVersion){$script:packageName='fixture-update'}
        [pscustomobject]@{Version='9.9.9';Package=$Package}
    }
    Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'adapter\cache-retention.ps1') -Destination (Join-Path $script:fakeProject 'adapter\cache-retention.ps1')
    $script:helperFails=$false
    function Get-CodexPackageHelper {if($script:helperFails){throw '模拟活动启动助手校验失败。'};Join-Path $script:fakeProject 'standalone-helper\package-helper.exe'}
    $fakeBuilder=@'
param([string]$Version,[string]$TimeZone,[string]$CacheRoot,[string]$SourceRoot,[switch]$Force,[switch]$CacheOnly,[string[]]$SeedCacheRoots,[switch]$ReplaceInvalidCache,[string]$SandboxProfileDir)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'builder-calls.txt'),"$CacheOnly $CacheRoot`n")
if($CacheOnly){
    if($Force -or $SeedCacheRoots -notcontains (Join-Path $env:USERPROFILE '.codex1\adapters') -or -not $ReplaceInvalidCache){throw 'Invalid cache reuse contract'}
    if($SandboxProfileDir -and (Test-Path -LiteralPath (Join-Path $SourceRoot 'cached-with-bad-identity'))){return [pscustomobject]@{Status='cached'}}
    throw [Management.Automation.ItemNotFoundException]::new('Fixture has no matching seed.')
}
if(-not $Force -or $TimeZone -ne 'UTC' -or $Version -ne '9.9.9'){throw 'Invalid rebuild contract'}
[IO.File]::WriteAllText((Join-Path $SourceRoot 'last-build-proxy'), [string]$env:CARGO_HTTP_PROXY)
$fail=Test-Path -LiteralPath (Join-Path $SourceRoot 'fail-rebuild')
$patch=Join-Path $PSScriptRoot 'timezone-adapter.patch'
$identity=Get-CodexAdapterBuildIdentity -Version $Version -PatchPath $patch -SandboxProfileDir $SandboxProfileDir
$root=Join-Path $CacheRoot $identity.AdapterKey
[void][IO.Directory]::CreateDirectory((Join-Path $root 'bin'))
foreach($name in @('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe')){[IO.File]::WriteAllText((Join-Path $root ('bin\'+$name)),$(if($fail){'unverified-'+$name}else{'rebuilt-'+$name}))}
$manifest=[ordered]@{schema=1;version=$Version;version_line=('codex-cli '+$Version);timezone_support='CODEX_TIMEZONE';patch_sha256=$identity.PatchSha256;file_sha256=@{};sandbox_profile=$identity.SandboxProfile;sandbox_namespace=$identity.SandboxNamespace}
if(Test-Path -LiteralPath (Join-Path $SourceRoot 'bad-build-receipt')){$manifest.sandbox_namespace='wrong'}
$programs=[ordered]@{cli_path='codex.exe';code_mode_host_path='codex-code-mode-host.exe';windows_sandbox_setup_path='codex-windows-sandbox-setup.exe';command_runner_path='codex-command-runner.exe'}
foreach($field in $programs.Keys){$name=$programs[$field];$path=Join-Path $root ('bin\'+$name);$manifest[$field]=$path;$manifest.file_sha256[$name]=(Get-FileHash -LiteralPath $path).Hash}
[IO.File]::WriteAllText((Join-Path $root 'adapter.json'),$(if($fail){'unverified-manifest'}else{$manifest|ConvertTo-Json -Depth 5}))
if($fail){throw '模拟后台验收失败。'}
[pscustomobject]@{Status='built';AdapterRoot=$root}
'@
    [IO.File]::WriteAllText((Join-Path $script:fakeProject 'adapter\build-adapter.ps1'),$fakeBuilder,(New-Object Text.UTF8Encoding($true)))
    $script:running=$true;$script:ready=$true;$script:sandboxCalls=@();$script:networkCalls=@()
    $script:buildRouteStarts=0;$script:buildRouteStops=0
    function New-Codex1Environment {
        param($EnvironmentId,$ProfileDir)
        if($EnvironmentId -ne 'fixture-line' -or $ProfileDir -ne $profile){throw 'Wrong build route or profile.'}
        $script:buildRouteStarts++
        [pscustomobject]@{SessionId='build-fixture';Port=45124}
    }
    function Stop-Codex1Environment {
        param($SessionId,$ProfileDir)
        if($SessionId -ne 'build-fixture' -or $ProfileDir -ne $profile){throw 'Wrong build route cleanup.'}
        $script:buildRouteStops++
    }
    $script:allowedProfiles=@($profile)
    function Get-Codex1LifecycleStatus {param($ProfileDir,$ProcessSnapshot) if($ProfileDir -notin $script:allowedProfiles){throw 'Wrong lifecycle target'};[pscustomobject]@{Running=$script:running;ProcessCount=0}}
    function Get-Codex1ProcessSnapshot {@($script:fixtureSnapshot)}
    function Get-Codex1InstanceLayout {param($ProfileDir) [pscustomobject]@{Ready=$script:ready}}
    function Repair-CodexSandbox {param($CliPath,$ConfigRoot,$StateRoot,$RunRoot,$Adapter) $script:sandboxCalls+=@{ConfigRoot=$ConfigRoot;StateRoot=$StateRoot;RunRoot=$RunRoot;Adapter=$Adapter};Add-RepairResult 'Windows 沙盒' fixed '模拟沙盒修复完成。'}
    function Test-Codex1Environment {
        param($EnvironmentId,$ProfileDir)
        $script:networkCalls+=[pscustomobject]@{EnvironmentId=$EnvironmentId;ProfileDir=$ProfileDir}
        if($script:fixtureTransportProbe){return $script:fixtureTransportProbe}
        [pscustomobject]@{Status='validated';GeoIp='192.0.2.10';TimeZone='America/Los_Angeles'}
    }
    function Test-Codex1ResourceUse {param($ConfigRoot);Add-RepairResult '后台占用' ok '模拟当前实例资源检查。'}
    $sharedNode=Join-Path (Split-Path $shared) 'runtimes\cua_node'
    $fixtures=@(
        [pscustomobject]@{Name='ChatGPT.exe';ExecutablePath=$null;ProcessId=1}
        [pscustomobject]@{Name='codex.exe';ExecutablePath=$null;ProcessId=2}
        [pscustomobject]@{Name='codex.exe';ExecutablePath=(Join-Path $shared 'cache\codex.exe');ProcessId=3}
        [pscustomobject]@{Name='codex.exe';ExecutablePath='C:\fixture\adapters\v1\codex.exe';ProcessId=4}
        [pscustomobject]@{Name='codex.exe';ExecutablePath='C:\Program Files\WindowsApps\OpenAI.Codex_1.2.3.4_x64__test\app\resources\codex.exe';ProcessId=5}
        [pscustomobject]@{Name='codex.exe';ExecutablePath='C:\fixture\package\codex.exe';ProcessId=6}
        [pscustomobject]@{Name='unrelated.exe';ExecutablePath=$null;ProcessId=7}
        [pscustomobject]@{Name='codex-code-mode-host.exe';ExecutablePath=(Join-Path $shared 'cache\codex-code-mode-host.exe');ProcessId=8}
        [pscustomobject]@{Name='node.exe';ExecutablePath=('\\?\'+(Join-Path $sharedNode 'cache\bin\node.exe'));ProcessId=9}
        [pscustomobject]@{Name='rg.exe';ExecutablePath=(Join-Path $shared 'cache\rg.exe');ProcessId=10}
        [pscustomobject]@{Name='node.exe';ExecutablePath=(Join-Path ($sharedNode+'-other') 'cache\bin\node.exe');ProcessId=11}
        [pscustomobject]@{Name='rg.exe';ExecutablePath=(Join-Path ($shared+'-other') 'rg.exe');ProcessId=12}
        [pscustomobject]@{Name='node.exe';ExecutablePath='C:\Program Files\nodejs\node.exe';ProcessId=13}
    )
    Assert-Repair (((Get-CodexSharedRuntimeUsers -ProcessSnapshot $fixtures).ProcessId -join ',') -eq '1,2,3,4,5,8,9,10' -and
        -not @(Get-CodexSharedRuntimeUsers -ProcessSnapshot @()).Count) 'Shared repair missed an active or uninspectable consumer, or re-queried an empty snapshot.'
    $enhancedFiles=@('standalone-helper\target\release\node-runtime-v4\codex-node-repl-zone.exe','standalone-helper\target\release\relay-runtime-v2\codex-overload-backend.exe')
    foreach($relative in $enhancedFiles){[IO.File]::Delete((Join-Path $script:fakeProject $relative))}
    try{
        $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
        Test-Codex1LaunchComponents
        Assert-Repair (@($script:RepairResults|Where-Object {$_.State -eq 'skipped' -and $_.Name -in @('Node 时区包装器','请求中转组件')}).Count -eq 2) 'Basic launch required optional enhanced components.'
        $script:RepairResults.Clear()
        $script:helperFails=$true
        Test-Codex1LaunchComponents -CheckEnhanced
        Assert-Repair (@($script:RepairResults|Where-Object State -eq 'attention').Count -eq 3) 'An explicit enhanced check missed an unavailable component or package helper.'
    }finally{
        $script:helperFails=$false
        foreach($relative in $enhancedFiles){[IO.File]::WriteAllText((Join-Path $script:fakeProject $relative),'fixture-valid-component')}
    }
    $script:sharedInUse=$false
    function Get-CodexSharedRuntimeUsers {if($script:sharedInUse){[pscustomobject]@{Name='ChatGPT.exe'}}}
    $script:realLockName=${function:Get-CodexInstanceLockName}
    $script:lockCalls=@()
    function Get-CodexInstanceLockName {
        param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),[string]$Purpose='Launch')
        $script:lockCalls+=$ProfileDir
        & $script:realLockName -ProfileDir $ProfileDir -Purpose $Purpose
    }
    $result=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    Assert-Repair ($result.Status -eq 'attention' -and $result.ReadOnly -and $result.Results.Count -ge 8 -and $result.FixedCount -eq 0 -and -not $result.ReportPath -and -not (Test-Path -LiteralPath (Join-Path $profile 'assistant-instance'))) 'Running checks did not remain read-only or omitted diagnostics.'
    $script:running=$false;$script:ready=$false
    $result=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    Assert-Repair ($result.Status -eq 'failed' -and -not (Test-Path -LiteralPath (Join-Path $profile 'assistant-instance'))) 'Uninitialized instance directory was created.'
    $script:ready=$true
    $sessionId=[Diagnostics.Process]::GetCurrentProcess().SessionId
    $officialPath='C:\Program Files\WindowsApps\OpenAI.Codex_1.2.3.4_x64__test\app\ChatGPT.exe'
    $script:fixtureSnapshot=@([pscustomobject]@{SessionId=$sessionId;CommandLine=$null;ExecutablePath=$officialPath})
    $unknown=Invoke-Codex1Repair -ProfileDir $profile -BuildAdapter -RepairSandbox -RepairSharedRuntime -EnvironmentId 'fixture-line'
    $unknownState=$unknown.Results|Where-Object Name -eq '运行状态'
    Assert-Repair ($unknown.ReadOnly -and $unknown.Status -eq 'attention' -and $unknownState.State -eq 'attention' -and
        $unknownState.Message -match '无法确认' -and -not $unknown.ReportDirectory -and -not $script:sandboxCalls.Count -and
        -not $script:networkCalls.Count -and -not (Test-Path -LiteralPath (Join-Path $profile 'assistant-instance'))) 'A running Codex with unreadable ownership allowed profile writes.'
    $unreadable=@(
        [pscustomobject]@{SessionId=$sessionId;Name='ChatGPT.exe';CommandLine=$null;ExecutablePath=$null}
        [pscustomobject]@{SessionId=$sessionId;Name='codex.exe';CommandLine=$null;ExecutablePath=$null}
        [pscustomobject]@{SessionId=$sessionId;Name='codex.exe';CommandLine=$null;ExecutablePath=(Join-Path (Split-Path $officialPath) 'resources\bin\codex.exe')}
        [pscustomobject]@{SessionId=$sessionId;Name='codex.exe';CommandLine=$null;ExecutablePath=('\\?\'+(Join-Path $profile 'adapters\cache\bin\codex.exe'))}
        [pscustomobject]@{SessionId=$sessionId;Name='codex.exe';CommandLine=$null;ExecutablePath=(Join-Path $profile 'assistant-instance\repair-runtime\bin\cache\codex.exe')}
    )
    foreach($process in $unreadable){
        $writeState=Get-Codex1RepairLifecycleStatus -ProfileDir $profile -ProcessSnapshot @($process)
        Assert-Repair ($writeState.WriteBlocked -and $writeState.WriteBlockedReason -match '无法确认') 'An unreadable desktop process or a legacy official Core did not block repair writes.'
        $process.SessionId++
        $otherSession=Get-Codex1RepairLifecycleStatus -ProfileDir $profile -ProcessSnapshot @($process)
        Assert-Repair (-not $otherSession.WriteBlocked) 'An uninspectable process from another session blocked repair.'
    }
    $ignored=@(
        [pscustomobject]@{SessionId=$sessionId+1;CommandLine=$null;ExecutablePath=$officialPath}
        [pscustomobject]@{SessionId=$sessionId+1;Name='ChatGPT.exe';CommandLine=$null;ExecutablePath=$null}
        [pscustomobject]@{SessionId=$sessionId;CommandLine=$null;ExecutablePath='C:\Program Files\ChatGPT\ChatGPT.exe'}
        [pscustomobject]@{SessionId=$sessionId;CommandLine='ChatGPT.exe --user-data-dir=C:\other';ExecutablePath=$officialPath}
        [pscustomobject]@{SessionId=$sessionId;Name='codex.exe';CommandLine=$null;ExecutablePath=(Join-Path ($profile+'-other') 'adapters\cache\bin\codex.exe')}
        [pscustomobject]@{SessionId=$sessionId;Name='codex.exe';CommandLine=$null;ExecutablePath=(Join-Path $profile 'assistant-instance\repair-runtime-old\bin\cache\codex.exe')}
    )
    $known=Get-Codex1RepairLifecycleStatus -ProfileDir $profile -ProcessSnapshot $ignored
    $empty=Get-Codex1RepairLifecycleStatus -ProfileDir $profile -ProcessSnapshot @()
    Assert-Repair (-not $known.WriteBlocked -and -not $empty.WriteBlocked) 'Unrelated software, known ownership, another session, or a supplied empty snapshot blocked repair.'
    $script:fixtureSnapshot=@()
    $result=Invoke-Codex1Repair -ProfileDir $profile -ReadOnly -BuildAdapter -RepairSandbox -RepairSharedRuntime -EnvironmentId 'fixture-line'
    Assert-Repair ($result.ReadOnly -and $result.FixedCount -eq 0 -and -not $result.ReportDirectory -and -not $script:sandboxCalls.Count -and -not $script:networkCalls.Count -and -not (Test-Path -LiteralPath (Join-Path $profile 'assistant-instance'))) 'A queued read-only check began writing after the instance exited.'
    # Upstream source links are inputs, not repair destinations.
    $sourceRoot=Join-Path $profile 'adapters\sources\fixture'
    [void][IO.Directory]::CreateDirectory($sourceRoot)
    $sourceTarget=Join-Path $fixture 'upstream-license'
    [void][IO.Directory]::CreateDirectory($sourceTarget)
    [IO.File]::WriteAllText((Join-Path $sourceTarget 'LICENSE'),'upstream-source-preserved')
    $sourceLink=Join-Path $sourceRoot 'license-link'
    $python=Join-Path (Split-Path -Parent $PSScriptRoot) 'strict-network\.venv\Scripts\python.exe'
    & $python -B -c 'import os,sys; os.symlink(sys.argv[1],sys.argv[2])' (Join-Path $sourceTarget 'LICENSE') $sourceLink
    if($LASTEXITCODE -ne 0){throw 'File symlink regression fixture could not be created.'}
    $directoryLink=Join-Path $sourceRoot 'linked-directory'
    $null=New-Item -ItemType Junction -Path $directoryLink -Target $sourceTarget
    $wrapper=Join-Path $fixture 'timezone-node-wrapper.exe';[IO.File]::WriteAllText($wrapper,'valid-wrapper')
    $config="[mcp_servers.node_repl]`ncommand = '$wrapper'`n[mcp_servers.node_repl.env]`nCODEX_CLI_PATH = '$wrapper'`nTZ = 'America/Los_Angeles'`nALL_PROXY = 'socks5h://127.0.0.1:61234'`n"
    [IO.File]::WriteAllText((Join-Path $profile 'config.toml'),$config)
    $proxy="HTTP_PROXY=socks5h://127.0.0.1:61234`nALL_PROXY=socks5h://127.0.0.1:61234`n"
    [IO.File]::WriteAllText((Join-Path $profile '.env'),$proxy)
    try{
        $stream=@(Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork -BuildAdapter 6>&1)
        Assert-Repair ([IO.Directory]::Exists($directoryLink)) 'Repair touched an unrelated linked source cache.'
    }finally{[IO.Directory]::Delete($directoryLink)}
    $summaries=@($stream|Where-Object {$_ -isnot [Management.Automation.InformationRecord]})
    $logs=@($stream|Where-Object {$_ -is [Management.Automation.InformationRecord]})
    Assert-Repair ($summaries.Count -eq 1 -and $logs.Count -gt 14 -and ($logs.MessageData -join "`n") -match '步骤 14/14' -and ($logs.MessageData -join "`n") -match '\[已修复\] 实际时区后台') 'Repair logs polluted the structured return value or omitted live stages.'
    $result=$summaries[0]
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $sourceTarget 'LICENSE')) -eq 'upstream-source-preserved') 'Repair changed linked source inputs.'
    Assert-Repair ($result.Status -eq 'attention' -and $result.FixedCount -eq 2) 'Runtime repair did not produce structured counts.'
    Assert-Repair ($result.ReportDirectory.StartsWith((Join-Path $profile 'assistant-instance\repair-reports\'),[StringComparison]::OrdinalIgnoreCase)) 'Report escaped the target profile.'
    Assert-Repair ((Test-Path -LiteralPath $result.ReportPath) -and (Test-Path -LiteralPath $result.ReportTextPath)) 'Reports missing.'
    $report=Get-Content -LiteralPath $result.ReportPath -Raw -Encoding UTF8|ConvertFrom-Json
    Assert-Repair ($report.PendingCount -eq @($report.Results|Where-Object {$_.State -in @('attention','failed')}).Count) 'Skipped checks counted as pending.'
    Assert-Repair (@($result.Results|Where-Object {$_.Name -eq 'Windows 沙盒' -and $_.State -eq 'skipped'}).Count -eq 1 -and -not $script:sandboxCalls.Count) 'Sandbox ran without explicit selection.'
    Assert-Repair (-not $script:networkCalls.Count) 'Network ran when skipped.'
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $profile 'config.toml')) -ceq $config) 'Valid wrapper, timezone or proxy was overwritten.'
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $profile '.env')) -ceq $proxy) 'Managed SOCKS proxy was overwritten.'
    Assert-Repair (@($result.Results|Where-Object {$_.Name -eq '登录信息' -and $_.State -eq 'attention'}).Count -eq 1 -and [IO.File]::ReadAllText((Join-Path $profile 'auth.json')) -eq 'not-json-never-read') 'Corrupt login information was accepted or modified.'
    $runtimeRoot=Join-Path $profile 'assistant-instance\repair-runtime'
    Assert-Repair (@(Get-ChildItem -LiteralPath (Join-Path $runtimeRoot 'bin') -Recurse -Filter codex.exe).Count -eq 1) 'CLI not cached privately.'
    Assert-Repair (@(Get-ChildItem -LiteralPath (Join-Path $runtimeRoot 'runtimes\cua_node') -Recurse -Filter nested.js).Count -eq 1) 'Recursive Node dependencies not cached privately.'
    Assert-Repair (@($result.Results|Where-Object {$_.Name -eq '官方备用组件'}).Count -eq 1 -and @($result.Results|Where-Object {$_.Name -eq '实际时区后台' -and $_.State -eq 'fixed'}).Count -eq 1) 'Backup components were confused with the active backend.'
    Assert-Repair (@($result.Results|Where-Object {$_.Name -eq '原生请求代理' -and $_.State -eq 'skipped'}).Count -eq 1) 'Missing runtime configuration was falsely validated.'
    $activeRoot=@(Get-ChildItem -LiteralPath (Join-Path $profile 'adapters') -Directory|Where-Object Name -ne 'sources')[0].FullName
    $savedManifest=[IO.File]::ReadAllText((Join-Path $activeRoot 'adapter.json'))
    $oldCache=Join-Path $profile 'adapters\9.9.8-p111111111111'
    [void][IO.Directory]::CreateDirectory($oldCache)
    [IO.File]::WriteAllText((Join-Path $oldCache 'build.log'),'fixture build failure')
    $script:running=$true
    $readOnlyResult=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    Assert-Repair ($readOnlyResult.ReadOnly -and (Test-Path -LiteralPath $oldCache)) 'Running check removed an obsolete adapter.'
    $script:running=$false
    $script:switchDuringVersion=$true
    $switched=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    Assert-Repair (@($switched.Results|Where-Object {$_.Name -eq '增强后台缓存清理' -and $_.State -eq 'skipped' -and $_.Message -match '切换安装包'}).Count -eq 1 -and (Test-Path -LiteralPath $oldCache)) 'A package switch let repair remove caches for another installation.'
    $script:switchDuringVersion=$false;$script:packageName='fixture-package'
    $cachedResult=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    Assert-Repair (@($cachedResult.Results|Where-Object {$_.Name -eq '实际时区后台' -and $_.State -eq 'ok'}).Count -eq 1 -and [IO.File]::ReadAllText((Join-Path $activeRoot 'adapter.json')) -ceq $savedManifest) 'Valid active adapter was unnecessarily rebuilt.'
    Assert-Repair (@($cachedResult.Results|Where-Object {$_.Name -eq '增强后台缓存清理' -and $_.State -eq 'fixed'}).Count -eq 1 -and -not (Test-Path -LiteralPath $oldCache)) 'Normal repair with a valid cache did not clear an obsolete adapter.'
    Assert-Repair ($script:resolverReads -eq 0) 'Private repairs parsed the desktop shared resolver.'
    $realProgress=${function:Write-Codex1RepairProgress}
    function Write-Codex1RepairProgress {
        param([int]$Step,[string]$Title)
        & $realProgress -Step $Step -Title $Title
        if($Step -eq 14){[void][IO.Directory]::CreateDirectory((Join-Path $script:RepairRunRoot '检查结果.txt'))}
    }
    try {
        $failedReport=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
        Assert-Repair ($failedReport.Status -eq 'failed' -and @($failedReport.Results|Where-Object {$_.Name -eq '修复报告' -and $_.State -eq 'failed'}).Count -eq 1) 'Report output failure was reported as a completed repair.'
        Assert-Repair (-not [IO.File]::Exists($failedReport.ReportPath)) 'An incomplete report was published as a complete history entry.'
    } finally {Set-Item -LiteralPath Function:\Write-Codex1RepairProgress -Value $realProgress}
    $activeHost=Join-Path $activeRoot 'bin\codex-code-mode-host.exe'
    [IO.File]::WriteAllText($activeHost,'corrupt-active-host')
    $runtimeConfigPath=Join-Path $profile 'codex1-runtime.json'
    $validRuntime='{"schema_version":1,"timezone":"America/Los_Angeles","http_proxy":"socks5h://127.0.0.1:61234","https_proxy":"socks5h://127.0.0.1:61234","all_proxy":"socks5h://127.0.0.1:61234"}'
    [IO.File]::WriteAllText($runtimeConfigPath,$validRuntime)
    $firstReport=$result.ReportDirectory
    # Corrupt only the synthetic private cache; the vendor adapter must retain a backup.
    $privateCli=@(Get-ChildItem -LiteralPath (Join-Path $runtimeRoot 'bin') -Recurse -Filter codex.exe)[0].FullName
    [IO.File]::WriteAllText($privateCli,'corrupt-fixture')
    $oldCli=Join-Path $fixture 'OpenAI\Codex\bin\aaaaaaaaaaaaaaaa\codex.exe'
    $oldNode=Join-Path $fixture 'OpenAI\Codex\runtimes\cua_node\aaaaaaaaaaaaaaaa'
    $stale="[mcp_servers.node_repl]`ncommand = '$oldNode\bin\node.exe'`n[mcp_servers.node_repl.env]`nCODEX_CLI_PATH = '$oldCli'`nTZ = 'America/Los_Angeles'`n"
    [IO.File]::WriteAllText((Join-Path $profile 'config.toml'),$stale)
    $result=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line' -RepairSandbox -BuildAdapter
    Assert-Repair ($script:buildRouteStarts -eq 1 -and $script:buildRouteStops -eq 1 -and [IO.File]::ReadAllText((Join-Path $script:fakeProject 'upstream\last-build-proxy')) -eq 'http://127.0.0.1:45124') 'Repair build did not use and release the selected instance route.'
    Assert-Repair ([IO.File]::ReadAllText($activeHost) -eq 'rebuilt-codex-code-mode-host.exe') 'A corrupt but existing active host was not rebuilt.'
    Assert-Repair ([IO.File]::ReadAllText($runtimeConfigPath) -ceq $validRuntime) 'Backend smoke timezone overwrote the actual launch configuration.'
    Assert-Repair (@($result.Results|Where-Object {$_.Name -eq '原生请求代理' -and $_.State -eq 'ok'}).Count -eq 1) 'Valid runtime configuration was not checked.'
    $after=[IO.File]::ReadAllText((Join-Path $profile 'config.toml'))
    Assert-Repair ($after -ne $stale -and $after.Contains($privateCli) -and $after.Contains($runtimeRoot) -and $after.Contains("TZ = 'America/Los_Angeles'")) 'Stale paths were not repaired privately.'
    $report=Get-Content -LiteralPath $result.ReportPath -Raw -Encoding UTF8|ConvertFrom-Json
    $activeBackups=@($report.Backups|Where-Object {$_.Original.StartsWith($activeRoot+'\')})
    $hostBackup=@($activeBackups|Where-Object Original -eq $activeHost)
    Assert-Repair ($activeBackups.Count -eq 5 -and $hostBackup.Count -eq 1 -and [IO.File]::ReadAllText($hostBackup[0].Backup) -eq 'corrupt-active-host') 'Active manifest and four binaries were not backed up before rebuild.'
    $configBackup=@($report.Backups|Where-Object Original -eq (Join-Path $profile 'config.toml'))
    $runtimeBackup=@($report.Backups|Where-Object Original -eq $privateCli)
    Assert-Repair ($configBackup.Count -eq 1 -and [IO.File]::ReadAllText($configBackup[0].Backup) -ceq $stale) 'Original configuration backup missing.'
    Assert-Repair ($runtimeBackup.Count -eq 1 -and [IO.File]::ReadAllText($runtimeBackup[0].Backup) -eq 'corrupt-fixture') 'Runtime overwrite backup missing.'
    Assert-Repair ($result.ReportDirectory -ne $firstReport -and (Test-Path -LiteralPath $firstReport)) 'Repair reports overwrote earlier runs.'
    Assert-Repair ($script:sandboxCalls.Count -eq 1 -and $script:sandboxCalls[0].StateRoot.StartsWith((Join-Path $profile 'assistant-instance\')) -and $script:sandboxCalls[0].RunRoot -eq $result.ReportDirectory) 'Explicit sandbox paths escaped instance ownership.'
    Assert-Repair ($script:networkCalls.Count -eq 1 -and $script:networkCalls[0].EnvironmentId -eq 'fixture-line' -and $script:networkCalls[0].ProfileDir -eq $profile) 'Selected environment or profile was not used for network.'
    $history=@(Get-Codex1RepairHistory -ProfileDir $profile -Limit 1)
    Assert-Repair ($history.Count -eq 1 -and $history[0].ReportDirectory -eq $result.ReportDirectory) 'Recent repair history failed.'
    $historyProfile=Join-Path $fixture 'history-fixture'
    $historyRoot=Join-Path $historyProfile 'assistant-instance\repair-reports'
    $complete=Join-Path $historyRoot 'complete'
    $missing=Join-Path $historyRoot 'missing'
    $malformed=Join-Path $historyRoot 'malformed'
    [void][IO.Directory]::CreateDirectory($complete)
    [void][IO.Directory]::CreateDirectory($missing)
    [void][IO.Directory]::CreateDirectory($malformed)
    foreach($leaf in @('report.json','检查结果.txt')){
        Copy-Item -LiteralPath (Join-Path $result.ReportDirectory $leaf) -Destination (Join-Path $complete $leaf)
    }
    [IO.File]::WriteAllText((Join-Path $malformed 'report.json'),'{')
    [IO.File]::WriteAllText((Join-Path $malformed '检查结果.txt'),'fixture')
    [IO.Directory]::SetLastWriteTimeUtc($complete,[datetime]::UtcNow.AddMinutes(-3))
    [IO.Directory]::SetLastWriteTimeUtc($malformed,[datetime]::UtcNow.AddMinutes(-2))
    [IO.Directory]::SetLastWriteTimeUtc($missing,[datetime]::UtcNow.AddMinutes(-1))
    $incomplete=$false
    $history=@(Get-Codex1RepairHistory -ProfileDir $historyProfile -Limit 1 -LatestIncomplete ([ref]$incomplete))
    Assert-Repair ($incomplete -and $history.Count -eq 1 -and $history[0].ReportDirectory -eq $complete) 'Incomplete runs hid the latest valid report.'
    [IO.Directory]::SetLastWriteTimeUtc($complete,[datetime]::UtcNow)
    $history=@(Get-Codex1RepairHistory -ProfileDir $historyProfile -Limit 2 -LatestIncomplete ([ref]$incomplete))
    Assert-Repair (-not $incomplete -and $history.Count -eq 1) 'Older incomplete reports raised a latest-run warning or counted toward the limit.'
    # Failed rebuild and invalid launch config must report attention without replacing wrappers.
    [IO.File]::WriteAllText($activeHost,'corrupt-active-host-again')
    [IO.File]::WriteAllText((Join-Path $script:fakeProject 'upstream\fail-rebuild'),'simulate failure')
    [IO.File]::WriteAllText($runtimeConfigPath,'{"schema_version":1,"timezone":"bad zone","http_proxy":"socks5h://127.0.0.1:0","https_proxy":"socks5h://127.0.0.1:61234","all_proxy":"socks5h://127.0.0.1:61234"}')
    $script:helperFails=$true
    $proxyModule=Join-Path $script:fakeProject 'standalone-helper\target\release\node-runtime-v4\node-repl-proxy.cjs'
    Remove-Item -LiteralPath $proxyModule
    $preservedConfig=[IO.File]::ReadAllText((Join-Path $profile 'config.toml'))
    $result=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line' -SkipNetwork -BuildAdapter
    Assert-Repair ($script:buildRouteStarts -eq 2 -and $script:buildRouteStops -eq 2) 'Failed build left the selected route running.'
    Assert-Repair ($result.Status -eq 'attention' -and @($result.Results|Where-Object {$_.Name -eq '实际时区后台' -and $_.State -eq 'attention'}).Count -eq 1 -and [IO.File]::ReadAllText($activeHost) -eq 'corrupt-active-host-again') 'Failed active rebuild reported success.'
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $activeRoot 'adapter.json')) -ceq $savedManifest) 'Failed rebuild left a previous manifest pointing at unverified files.'
    Assert-Repair (@($result.Results|Where-Object {$_.Name -eq '原生请求代理' -and $_.State -eq 'attention'}).Count -eq 1) 'Invalid runtime configuration was falsely validated.'
    Assert-Repair (@($result.Results|Where-Object {$_.Name -eq '包启动助手' -and $_.State -eq 'attention'}).Count -eq 1 -and @($result.Results|Where-Object {$_.Name -eq 'Node 时区包装器' -and $_.State -eq 'attention'}).Count -eq 1) 'Missing or invalid launch components were not reported.'
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $profile 'config.toml')) -ceq $preservedConfig -and [IO.File]::ReadAllText($wrapper) -eq 'valid-wrapper') 'Valid wrappers were overwritten during failed repair.'
    foreach($mutation in @('port','remote','mismatch','timezone','schema')){
        $data=$validRuntime|ConvertFrom-Json
        switch($mutation){port {$data.http_proxy='socks5h://127.0.0.1:0';$data.https_proxy=$data.http_proxy;$data.all_proxy=$data.http_proxy};remote {$data.http_proxy='socks5h://example.com:61234';$data.https_proxy=$data.http_proxy;$data.all_proxy=$data.http_proxy};mismatch {$data.https_proxy='socks5h://127.0.0.1:61235'};timezone {$data.timezone='bad zone'};schema {$data.schema_version=2}}
        [IO.File]::WriteAllText($runtimeConfigPath,($data|ConvertTo-Json))
        $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
        Repair-CodexNativeProxy -ConfigRoot $profile -AllowWrite $false
        Assert-Repair ($script:RepairResults.Count -eq 1 -and $script:RepairResults[0].State -eq 'attention') ('Invalid runtime field passed: '+$mutation)
    }
    $proxyProfile=Join-Path $fixture 'native-proxy'
    [void][IO.Directory]::CreateDirectory($proxyProfile)
    $proxyConfigPath=Join-Path $proxyProfile 'codex1-runtime.json'
    $proxyCases=@(
        @{Label='basic loopback HTTP'; Mode='basic'; Address='http://127.0.0.1:61234'; State='ok'}
        @{Label='legacy SOCKS'; Mode=$null; Address='socks5h://127.0.0.1:61234'; State='ok'}
        @{Label='legacy HTTP'; Mode=$null; Address='http://127.0.0.1:61234'; State='attention'}
        @{Label='enhanced HTTP'; Mode='enhanced'; Address='http://127.0.0.1:61234'; State='attention'}
        @{Label='basic remote HTTP'; Mode='basic'; Address='http://192.0.2.10:61234'; State='attention'}
        @{Label='basic HTTP with an implicit port'; Mode='basic'; Address='http://127.0.0.1'; State='attention'}
        @{Label='basic HTTP with an explicit default port'; Mode='basic'; Address='http://127.0.0.1:80'; State='ok'}
    )
    foreach($case in $proxyCases){
        $data=$validRuntime|ConvertFrom-Json
        if($null -ne $case.Mode){$data|Add-Member -NotePropertyName launch_mode -NotePropertyValue $case.Mode}
        $data.http_proxy=$data.https_proxy=$data.all_proxy=$case.Address
        $runtimeText=$data|ConvertTo-Json
        [IO.File]::WriteAllText($proxyConfigPath,$runtimeText)
        $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
        Repair-CodexNativeProxy -ConfigRoot $proxyProfile -AllowWrite $false
        Assert-Repair ($script:RepairResults.Count -eq 1 -and $script:RepairResults[0].State -eq $case.State -and
            [IO.File]::ReadAllText($proxyConfigPath) -ceq $runtimeText) ('Unexpected native proxy check: '+$case.Label)
    }
    # Custom profiles have independent locks, backups, reports, adapters and route ownership.
    $alpha=Join-Path $env:USERPROFILE 'instances\alpha'
    $beta=Join-Path $env:USERPROFILE 'instances\beta'
    $script:allowedProfiles+=@($alpha,$beta)
    $script:helperFails=$false
    Remove-Item -LiteralPath (Join-Path $script:fakeProject 'upstream\fail-rebuild')
    [IO.File]::WriteAllText($proxyModule,'fixture-valid-component')
    foreach($custom in @($alpha,$beta)){
        [void][IO.Directory]::CreateDirectory($custom)
        [IO.File]::WriteAllText((Join-Path $custom 'config.toml'),$stale)
        [IO.File]::WriteAllText((Join-Path $custom 'auth.json'),'not-json-never-read')
    }
    $defaultReportCount=@(Get-Codex1RepairHistory -ProfileDir $profile -Limit 100).Count
    $script:networkCalls=@();$script:lockCalls=@()
    $alphaResult=Invoke-Codex1Repair -ProfileDir $alpha -InstanceName '研究实例' -EnvironmentId 'alpha-route'
    $betaResult=Invoke-Codex1Repair -ProfileDir $beta -InstanceName '开发实例' -EnvironmentId 'beta-route'
    Assert-Repair ((Get-CodexInstanceLockName) -eq 'Local\Codex1-Timezone-Launch') 'Default repair lock compatibility failed.'
    Assert-Repair ((Get-CodexInstanceLockName -ProfileDir $alpha) -ne (Get-CodexInstanceLockName -ProfileDir $beta)) 'Custom repair locks overlap.'
    Assert-Repair ($script:lockCalls[0] -eq $alpha -and $script:lockCalls[1] -eq $beta) 'Repair did not request each selected profile lock.'
    Assert-Repair ($alphaResult.ReportDirectory.StartsWith($alpha+'\') -and $betaResult.ReportDirectory.StartsWith($beta+'\') -and $alphaResult.ReportDirectory -ne $betaResult.ReportDirectory) 'Custom reports crossed profile boundaries.'
    Assert-Repair ($script:networkCalls.Count -eq 2 -and $script:networkCalls[0].ProfileDir -eq $alpha -and $script:networkCalls[0].EnvironmentId -eq 'alpha-route' -and $script:networkCalls[1].ProfileDir -eq $beta -and $script:networkCalls[1].EnvironmentId -eq 'beta-route') 'Custom routes were tested under another profile.'
    foreach($entry in @(@{Profile=$alpha;Name='研究实例';Result=$alphaResult},@{Profile=$beta;Name='开发实例';Result=$betaResult})){
        $customReport=Get-Content -LiteralPath $entry.Result.ReportPath -Raw -Encoding UTF8|ConvertFrom-Json
        $text=[IO.File]::ReadAllText($entry.Result.ReportTextPath)
        Assert-Repair ($customReport.ProfileDir -eq $entry.Profile -and $customReport.InstanceName -eq $entry.Name -and $text.StartsWith($entry.Name+' 检查与修复记录')) 'Custom report title or profile was lost.'
        Assert-Repair (@($customReport.Backups|Where-Object {-not $_.Original.StartsWith($entry.Profile+'\') -or -not $_.Backup.StartsWith($entry.Result.ReportDirectory+'\')}).Count -eq 0 -and $customReport.Backups.Count -gt 0) 'Custom backups crossed profile boundaries.'
        $customHistory=@(Get-Codex1RepairHistory -ProfileDir $entry.Profile)
        Assert-Repair ($customHistory.Count -eq 1 -and $customHistory[0].InstanceName -eq $entry.Name) 'Custom report history was not independent.'
        Assert-Repair (@($entry.Result.Results|Where-Object {$_.Message -match 'Codex1'}).Count -eq 0) 'Custom report called its target Codex1.'
    }
    Assert-Repair (@(Get-Codex1RepairHistory -ProfileDir $profile -Limit 100).Count -eq $defaultReportCount) 'Custom repair modified default report history.'
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $ordinary 'config.toml')) -eq 'ordinary-preserved') 'Ordinary Codex configuration changed.'
    Assert-Repair ([IO.File]::ReadAllText($settings) -eq 'global-settings-preserved') 'Global session-delete settings changed.'
    Assert-Repair (@(Get-ChildItem -LiteralPath $shared -Recurse -File).Count -eq 1 -and [IO.File]::ReadAllText((Join-Path $shared 'sentinel.txt')) -eq 'shared-preserved') 'Shared runtime cache changed.'
    $script:allowedProfiles+=$ordinary
    $before=@(Get-ChildItem -LiteralPath $ordinary -Recurse -File).Count
    $script:running=$true
    $result=Invoke-Codex1Repair -ProfileDir $ordinary -InstanceName Codex -SkipNetwork
    Assert-Repair ($result.Status -eq 'attention' -and @(Get-ChildItem -LiteralPath $ordinary -Recurse -File).Count -eq $before) 'A running default profile was modified.'
    $script:running=$false
    [IO.File]::WriteAllText((Join-Path $ordinary 'config.toml'),$stale)
    [IO.File]::WriteAllText((Join-Path $ordinary 'auth.json'),'ordinary-login-preserved')
    $defaultReports=@(Get-Codex1RepairHistory -ProfileDir $profile -Limit 100).Count
    $result=Invoke-Codex1Repair -ProfileDir $ordinary -InstanceName Codex -EnvironmentId default-route -RepairSandbox
    Assert-Repair ($result.Status -ne 'failed' -and $result.ReportDirectory.StartsWith((Join-Path $ordinary 'assistant-instance\repair-reports\'))) 'Default Codex cannot use full repair within its own profile.'
    $adapterResult=$result.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair ($adapterResult.State -eq 'skipped' -and -not (Test-Path -LiteralPath (Join-Path $ordinary 'adapters'))) 'A default repair attempted to rebuild a missing enhanced backend.'
    $lastNetwork=$script:networkCalls|Select-Object -Last 1
    $lastSandbox=$script:sandboxCalls|Select-Object -Last 1
    Assert-Repair ($lastNetwork.ProfileDir -eq $ordinary -and $lastNetwork.EnvironmentId -eq 'default-route' -and $lastSandbox.ConfigRoot -eq $ordinary) 'Default Codex repair used another instance network or sandbox.'
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $ordinary 'auth.json')) -eq 'ordinary-login-preserved' -and @(Get-Codex1RepairHistory -ProfileDir $profile -Limit 100).Count -eq $defaultReports) 'Default repair changed login or Codex1 reports.'
    $defaultReport=Get-Content -LiteralPath $result.ReportPath -Raw -Encoding UTF8|ConvertFrom-Json
    Assert-Repair ($defaultReport.InstanceName -eq 'Codex' -and $defaultReport.ProfileDir -eq $ordinary -and @($defaultReport.Backups|Where-Object {-not $_.Original.StartsWith($ordinary+'\') -or -not $_.Backup.StartsWith($result.ReportDirectory+'\')}).Count -eq 0) 'Default repair report or backups crossed instance boundaries.'
    $script:registeredProfile=$ordinary
    $sandboxCount=$script:sandboxCalls.Count
    $versionReads=$script:versionReads
    $builderLog=Join-Path $script:fakeProject 'adapter\builder-calls.txt'
    $buildLogBefore=[IO.File]::ReadAllText($builderLog)
    $logsDb=Join-Path $ordinary 'logs_2.sqlite'
    [CodexRepair.Sqlite]::Execute($logsDb,'PRAGMA journal_mode=WAL; CREATE TABLE logs (id INTEGER);',$true)
    $onlyCheck=Invoke-Codex1Repair -ProfileDir $ordinary -ReadOnly -BuildAdapter -RepairSandbox -RepairSharedRuntime -EnvironmentId 'fixture-line'
    $onlyResult=$onlyCheck.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair ($onlyCheck.ReadOnly -and $onlyResult.State -eq 'skipped' -and -not $onlyResult.RequiredForLaunch -and
        $script:versionReads -eq $versionReads -and $script:sandboxCalls.Count -eq $sandboxCount -and $script:resolverReads -eq 0 -and
        [IO.File]::ReadAllText($builderLog) -ceq $buildLogBefore) 'Read-only primary check reported an optional backend fault or performed a write operation.'
    Assert-Repair (@($onlyCheck.Results|Where-Object {$_.Name -in @('会话长连接','模型可用性') -and $_.State -eq 'skipped' -and $_.Message -match 'WAL'}).Count -eq 2 -and
        -not [IO.File]::Exists($logsDb+'-wal') -and -not [IO.File]::Exists($logsDb+'-shm')) 'A read-only check created SQLite WAL sidecars or hid the skipped diagnostics.'
    $null=[CodexRepair.Sqlite]::Query($logsDb,'SELECT id FROM logs')
    $walStatus=Invoke-Codex1ReadOnlyDatabaseCheck -Paths @($logsDb) -Action {
        foreach($suffix in @('-wal','-shm')){
            $locked=$false
            try{[IO.File]::Delete($logsDb+$suffix)}catch [IO.IOException]{$locked=$true}
            Assert-Repair $locked 'Another client could delete a WAL sidecar during a read-only diagnostic.'
        }
        $rows=[CodexRepair.Sqlite]::Query($logsDb,'SELECT id FROM logs')
        Assert-Repair ($rows.Count -eq 0) 'Holding existing WAL sidecars blocked a read-only query.'
    }
    Assert-Repair ($walStatus -eq 'checked') 'Read-only checks could not use existing WAL sidecars.'
    foreach($suffix in @('-wal','-shm','')){[IO.File]::Delete($logsDb+$suffix)}
    $missing=Invoke-Codex1Repair -ProfileDir $ordinary -SkipNetwork
    $missingResult=$missing.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair ($missingResult.State -eq 'skipped' -and -not $missingResult.RequiredForLaunch -and
        $script:versionReads -eq $versionReads -and [IO.File]::ReadAllText($builderLog) -ceq $buildLogBefore) 'Default repair invoked the builder or probed a version for a missing optional backend.'
    $ordinaryCache=Join-Path $ordinary 'adapters'
    [void][IO.Directory]::CreateDirectory($ordinaryCache)
    $missing=Invoke-Codex1Repair -ProfileDir $ordinary -SkipNetwork
    $missingResult=$missing.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair ($missingResult.State -eq 'skipped' -and -not $missingResult.RequiredForLaunch -and
        [IO.File]::ReadAllText($builderLog) -ceq $buildLogBefore) 'Default repair attempted to seed or rebuild an optional backend in an existing cache.'
    $requiredCheck=Invoke-Codex1Repair -ProfileDir $profile -ReadOnly -BuildAdapter -RepairSandbox -RepairSharedRuntime -EnvironmentId 'fixture-line'
    $requiredResult=$requiredCheck.Results | Where-Object { $_.Name -eq 'Windows 沙盒' -and $_.State -eq 'attention' }
    Assert-Repair ($requiredCheck.ReadOnly -and $requiredResult.State -eq 'attention' -and -not $requiredResult.RequiredForLaunch -and
        $script:sandboxCalls.Count -eq $sandboxCount -and $script:resolverReads -eq 0 -and
        [IO.File]::ReadAllText($builderLog) -ceq $buildLogBefore) 'Read-only Codex1 check failed to report its required backend or invoked a write operation.'
    $basicRepair=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    $sandboxNote=$basicRepair.Results | Where-Object { $_.Name -eq 'Windows 沙盒' -and $_.State -eq 'attention' }
    Assert-Repair ($sandboxNote -and -not $sandboxNote.RequiredForLaunch -and
        [IO.File]::ReadAllText($builderLog) -ceq $buildLogBefore -and $script:sandboxCalls.Count -eq $sandboxCount) 'Basic repair started a build or reconfigured the registered sandbox.'
    $script:switchDuringVersion=$true
    $packageChanged=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line' -SkipNetwork -BuildAdapter
    $script:switchDuringVersion=$false;$script:packageName='fixture-package'
    $changedAdapter=$packageChanged.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair ($changedAdapter.State -eq 'attention' -and $changedAdapter.RequiredForLaunch -and $changedAdapter.Message -match '切换了安装包' -and
        [IO.File]::ReadAllText($builderLog) -ceq $buildLogBefore) 'Repair attempted to prepare a required backend for an outdated installation.'
    $badReceipt=Join-Path $script:fakeProject 'upstream\bad-build-receipt'
    [IO.File]::WriteAllText($badReceipt,'fixture')
    $buildStarts=$script:buildRouteStarts
    $result=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line' -SkipNetwork -BuildAdapter
    $failedRequired=$result.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair ($result.Status -eq 'attention' -and $failedRequired.RequiredForLaunch -and $failedRequired.State -eq 'attention' -and $script:buildRouteStarts -eq ($buildStarts+1)) 'A successful compiler report without a matching sandbox identity was accepted.'
    [IO.File]::Delete($badReceipt)
    $invalidCached=Join-Path $script:fakeProject 'upstream\cached-with-bad-identity'
    [IO.File]::WriteAllText($invalidCached,'fixture')
    $result=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line' -SkipNetwork -BuildAdapter
    [IO.File]::Delete($invalidCached)
    $readyRequired=$result.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair ($readyRequired.RequiredForLaunch -and $readyRequired.State -eq 'fixed' -and $script:buildRouteStarts -eq ($buildStarts+2) -and $script:sandboxCalls.Count -eq $sandboxCount) 'Explicit adapter repair failed to prepare the requested sandbox.'
    $result=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line' -SkipNetwork -RepairSandbox
    $cachedRequired=$result.Results | Where-Object Name -eq '实际时区后台'
    Assert-Repair (-not $cachedRequired.RequiredForLaunch -and $cachedRequired.State -eq 'ok' -and $script:buildRouteStarts -eq ($buildStarts+2) -and ($script:sandboxCalls | Select-Object -Last 1).Adapter.SandboxNamespace -match '^[0-9a-f]{10}$') 'An explicit sandbox repair failed to reuse the verified independent adapter.'
    $primarySandbox=Invoke-Codex1Repair -ProfileDir $ordinary -SkipNetwork -BuildAdapter -RepairSandbox
    $primaryAdapter=$primarySandbox.Results|Where-Object Name -eq '实际时区后台'
    Assert-Repair ($primaryAdapter.State -eq 'fixed' -and -not $primaryAdapter.RequiredForLaunch -and
        -not ($script:sandboxCalls|Select-Object -Last 1).Adapter) 'Primary sandbox repair selected the optional enhanced backend instead of the registered official backend.'
    $script:registeredProfile=$null
    $script:Codex1RepairProfile=$profile
    $rollout=Join-Path $profile 'rollout.jsonl'
    $rolloutText='{"type":"session_meta","payload":{"id":"fixture-rollout"}}'+"`n"
    [IO.File]::WriteAllText($rollout,$rolloutText)
    $prefixedRollout='\\?\'+$rollout
    $meta=Get-LineageMetadata $prefixedRollout
    Assert-Repair ($meta.Id -eq 'fixture-rollout' -and $meta.Path -ceq $rollout -and [IO.File]::ReadAllText($rollout) -ceq $rolloutText) 'A drive-prefixed rollout path was rejected or modified.'
    $denied=$false
    try {$null=Get-LineageMetadata ('\\?\'+(Join-Path $ordinary 'config.toml'))}catch{$denied=$_.Exception.Message -eq '修复目标超出了当前实例资料目录。'}
    Assert-Repair $denied 'A drive-prefixed reference to a different profile was accepted.'
    # Shared runtime repair is explicit, checks both instances, and keeps scoped backups.
    $sharedBefore=@(Get-ChildItem -LiteralPath $shared -Recurse -File).Count
    $script:sharedInUse=$true
    $blocked=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork -RepairSharedRuntime
    Assert-Repair (@($blocked.Results|Where-Object {$_.Name -eq '桌面共享运行文件' -and $_.State -eq 'attention'}).Count -eq 1 -and @(Get-ChildItem -LiteralPath $shared -Recurse -File).Count -eq $sharedBefore -and
        $script:resolverReads -eq 0) 'An active shared runtime was scanned or modified.'
    $script:sharedInUse=$false
    $sharedResult=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork -RepairSharedRuntime
    Assert-Repair (@($sharedResult.Results|Where-Object {$_.Name -eq '桌面共享运行文件' -and $_.State -eq 'fixed'}).Count -eq 1) 'Explicit shared runtime repair did not run.'
    Assert-Repair ($script:resolverReads -gt 0) 'Explicit shared repair skipped the installed resolver contract.'
    $sharedHost=@(Get-ChildItem -LiteralPath $shared -Recurse -Filter codex-code-mode-host.exe)[0].FullName
    [IO.File]::WriteAllText($sharedHost,'corrupt-shared-host')
    $sharedResult=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork -RepairSharedRuntime
    $sharedReport=Get-Content -LiteralPath $sharedResult.ReportPath -Raw -Encoding UTF8|ConvertFrom-Json
    $sharedBackup=@($sharedReport.Backups|Where-Object Original -eq $sharedHost)
    Assert-Repair ($sharedBackup.Count -eq 1 -and [IO.File]::ReadAllText($sharedBackup[0].Backup) -eq 'corrupt-shared-host' -and [IO.File]::ReadAllText($sharedHost) -eq 'fixture-codex-code-mode-host.exe') 'Shared replacement did not preserve or restore the expected component.'
    Assert-Repair ([IO.File]::ReadAllText($settings) -eq 'global-settings-preserved' -and [IO.File]::ReadAllText((Join-Path $shared 'sentinel.txt')) -eq 'shared-preserved') 'Shared repair changed unrelated settings or files.'
    foreach($login in @('{"tokens":{"access_token":"fixture-secret"}}','{"OPENAI_API_KEY":"fixture-secret"}')){
        [IO.File]::WriteAllText((Join-Path $profile 'auth.json'),$login)
        $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
        Test-Codex1Authentication -ConfigRoot $profile
        Assert-Repair ($script:RepairResults[0].State -eq 'ok' -and $script:RepairResults[0].Message -notmatch 'fixture-secret') 'Valid login failed validation or credentials leaked.'
    }
    $binaryLink=Join-Path $activeRoot 'linked-bin'
    $null=New-Item -ItemType Junction -Path $binaryLink -Target $sourceTarget
    try {
        $refused=$false
        try {Assert-Codex1RepairPath (Join-Path $binaryLink 'codex.exe')}catch{$refused=$_.Exception.Message.Contains($binaryLink)}
        Assert-Repair $refused 'A linked binary destination was accepted or its path was omitted.'
    }finally{[IO.Directory]::Delete($binaryLink)}
    Assert-Repair ([IO.File]::ReadAllText((Join-Path $sourceTarget 'LICENSE')) -eq 'upstream-source-preserved') 'Target guard modified an outside link destination.'
    $script:resolverChanged=$true
    $unknownResolver=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork -RepairSharedRuntime
    Assert-Repair (@($unknownResolver.Results|Where-Object {$_.Name -eq '官方备用组件' -and $_.State -eq 'ok'}).Count -eq 1 -and
        @($unknownResolver.Results|Where-Object {$_.Name -eq '桌面共享运行文件' -and $_.State -eq 'attention'}).Count -eq 1) 'An unknown shared resolver blocked the private official runtime or enabled a shared write.'
    $script:fixtureTransportProbe=[pscustomobject]@{
        Status='degraded';GeoIp='192.0.2.10';TimeZone='America/Los_Angeles'
        TransportChecks=[pscustomobject]@{
            Http=[pscustomobject]@{Ok=$true;Status='ok';Detail='官方模型端点可达（HTTP 401，仅验证传输）。'}
            WebSocket=[pscustomobject]@{Ok=$false;Status='unavailable';Detail='当前实例没有可用于本次探测的登录凭据。'}
        }
    }
    try{
        $lineResult=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line'
        $line=$lineResult.Results|Where-Object Name -eq '线路连接'
        $savedLine=(Get-Content -LiteralPath $lineResult.ReportPath -Raw -Encoding UTF8|ConvertFrom-Json).Results|Where-Object Name -eq '线路连接'
        Assert-Repair ($line.State -eq 'attention' -and $line.Message -match 'HTTP 通过.+仅验证传输.+WebSocket 未能验证.+登录凭据' -and $line.Message -ceq $savedLine.Message) 'Partial transport results were lost or reported as fully verified.'
        $script:fixtureTransportProbe.Status='failed'
        $script:fixtureTransportProbe.TransportChecks.Http=[pscustomobject]@{Ok=$false;Status='fail';Detail='连接超时。'}
        $script:fixtureTransportProbe.TransportChecks.WebSocket=[pscustomobject]@{Ok=$false;Status='fail';Detail='TLS 握手或证书验证失败。'}
        $lineResult=Invoke-Codex1Repair -ProfileDir $profile -EnvironmentId 'fixture-line'
        $line=$lineResult.Results|Where-Object Name -eq '线路连接'
        Assert-Repair ($line.State -eq 'attention' -and $line.Message -match 'HTTP 失败.+连接超时.+WebSocket 失败.+证书验证失败') 'Failed transport probes omitted or changed their distinct diagnostics.'
    }finally{$script:fixtureTransportProbe=$null}
    [void][IO.Directory]::CreateDirectory((Join-Path $profile 'clash-runtime\sessions'))
    $script:proxyPruneCalls=0
    function Invoke-ProxyEnvironmentRuntime {
        param([string[]]$Arguments,[string]$ProfileDir)
        if($ProfileDir -ne $profile -or ($Arguments -join ' ') -ne 'prune'){throw 'Unexpected proxy maintenance scope.'}
        $script:proxyPruneCalls++
        [pscustomobject]@{Status='ok';Removed=@('fixture-orphan');Deferred=@()}
    }
    $script:running=$true
    $check=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    Assert-Repair ($check.ReadOnly -and $script:proxyPruneCalls -eq 0) 'Running checks performed proxy session cleanup.'
    $script:running=$false
    $pruned=Invoke-Codex1Repair -ProfileDir $profile -SkipNetwork
    Assert-Repair ($script:proxyPruneCalls -eq 1 -and @($pruned.Results|Where-Object {$_.Name -eq '代理会话清理' -and $_.State -eq 'fixed'}).Count -eq 1) 'Closed repair omitted the scoped proxy cleanup.'
    $cacheProfile=Join-Path $fixture 'cache-profile'
    $script:allowedProfiles+=@($cacheProfile)
    $privateRoot=Join-Path $cacheProfile 'assistant-instance\repair-runtime\bin'
    [void][IO.Directory]::CreateDirectory($privateRoot)
    function New-PrivateBackupFixture([string]$Label,[int]$Hours,[string]$Name='codex.exe'){
        $staged=Join-Path $privateRoot $Label
        [void][IO.Directory]::CreateDirectory($staged)
        [IO.File]::WriteAllText((Join-Path $staged $Name),$Label)
        $manifest=Get-CodexDesktopRuntimeManifest -SourceDirectory $staged -Names @($Name)
        $dir=Join-Path $privateRoot $manifest.Hash
        [IO.Directory]::Move($staged,$dir)
        [IO.File]::SetLastWriteTimeUtc((Join-Path $dir $Name),[DateTime]::UtcNow.AddHours(-$Hours))
        [IO.Directory]::SetLastWriteTimeUtc($dir,[DateTime]::UtcNow.AddHours(-$Hours))
        $dir
    }
    $current=New-PrivateBackupFixture 'current' 0
    $previous=New-PrivateBackupFixture 'previous' 26
    $obsolete=New-PrivateBackupFixture 'obsolete' 48
    $configured=New-PrivateBackupFixture 'configured' 60
    $consumed=New-PrivateBackupFixture 'consumed' 72
    $locked=New-PrivateBackupFixture 'locked' 84
    $changed=New-PrivateBackupFixture 'changed' 96
    $rg=New-PrivateBackupFixture 'current-rg' 0 'rg.exe'
    $previousRg=New-PrivateBackupFixture 'previous-rg' 26 'rg.exe'
    $obsoleteRg=New-PrivateBackupFixture 'obsolete-rg' 48 'rg.exe'
    function Move-BackupFixtureToRetired([string]$Path){
        $owner=Split-Path -Parent $Path
        $retired=Join-Path $owner ('.retired-'+(Split-Path -Leaf $Path)+'-'+[Guid]::NewGuid().ToString('N'))
        Assert-Codex1RepairPath $Path
        Assert-Codex1RepairPath $retired
        [IO.Directory]::Move($Path,$retired)
        [IO.Directory]::SetLastWriteTimeUtc($retired,[DateTime]::UtcNow.AddDays(-3))
        $retired
    }
    $nodeGroup=Join-Path $cacheProfile 'assistant-instance\repair-runtime\runtimes\cua_node\1111111111111111'
    [void][IO.Directory]::CreateDirectory($nodeGroup)
    [IO.File]::WriteAllText((Join-Path $ordinary '.env'),('CODEX_CLI_PATH='+$configured+'\codex.exe'))
    [IO.File]::WriteAllText((Join-Path $changed 'codex.exe'),'changed-after-verification')
    [IO.File]::SetLastWriteTimeUtc((Join-Path $changed 'codex.exe'),[DateTime]::UtcNow.AddHours(-96))
    [IO.Directory]::SetLastWriteTimeUtc($changed,[DateTime]::UtcNow.AddHours(-96))
    function Get-Codex1ProcessSnapshot {[pscustomobject]@{ExecutablePath=(Join-Path $consumed 'codex.exe');CommandLine='fixture running in another instance'}}
    $script:Codex1RepairProfile=$cacheProfile
    $retiredCli=Move-BackupFixtureToRetired (New-PrivateBackupFixture 'complete-retired' 75)
    $retiredPartial=Move-BackupFixtureToRetired (New-PrivateBackupFixture 'partial-retired' 75)
    [IO.File]::Delete((Join-Path $retiredPartial 'codex.exe'))
    [IO.Directory]::SetLastWriteTimeUtc($retiredPartial,[DateTime]::UtcNow.AddDays(-3))
    $targetRuntime=[pscustomobject]@{Path=(Join-Path $current 'codex.exe');RipgrepRuntime=[pscustomobject]@{Path=(Join-Path $rg 'rg.exe')}}
    $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
    $file=[IO.File]::Open((Join-Path $locked 'codex.exe'),[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{Clear-CodexPrivateRuntimeCache -ProfileDir $cacheProfile -Runtime $targetRuntime -Package (Get-CodexDesktopPackage)}finally{$file.Dispose()}
    Assert-Repair (-not [IO.Directory]::Exists($obsolete) -and -not [IO.Directory]::Exists($obsoleteRg)) 'A verified, unused older private backup was retained.'
    Assert-Repair (-not [IO.Directory]::Exists($retiredCli) -and [IO.Directory]::Exists($retiredPartial)) 'Interrupted CLI cleanup did not distinguish complete and partial groups.'
    Assert-Repair (-not @(@($current,$previous,$configured,$consumed,$locked,$changed,$rg,$previousRg,$nodeGroup)|Where-Object {-not [IO.Directory]::Exists($_)}).Count) 'Private cache cleanup touched a kept, active, locked or unverifiable group.'
    Assert-Repair ($script:RepairResults[0].State -eq 'attention') 'Protected or unverified groups were omitted from the cleanup report.'
    Clear-CodexPrivateRuntimeCache -ProfileDir $cacheProfile -Runtime $targetRuntime -Package ([pscustomobject]@{PackageFullName='old-package'})
    Assert-Repair ([IO.Directory]::Exists($locked) -and ($script:RepairResults|Select-Object -Last 1).State -eq 'skipped') 'A package switch allowed private cache cleanup.'
    Clear-CodexPrivateRuntimeCache -ProfileDir $cacheProfile -Runtime $targetRuntime -Package (Get-CodexDesktopPackage)
    Assert-Repair (-not [IO.Directory]::Exists($locked)) 'A released backup file was not removed on retry.'
    $nodeRoot=Split-Path -Parent $nodeGroup
    function New-NodeBackupFixture([string]$Label,[int]$Hours){
        $source=Join-Path $fixture ('node-source-'+$Label)
        [void][IO.Directory]::CreateDirectory((Join-Path $source 'bin\node_modules\example'))
        foreach($name in 'manifest.json','bin\node.exe','bin\node_repl.exe','bin\node_modules\example\index.js'){
            [IO.File]::WriteAllText((Join-Path $source $name),($Label+' '+$name))
        }
        $record=Repair-CodexDesktopRuntimeCache -RuntimeKind Node -SourceDirectory $source -DestinationRoot $nodeRoot
        $group=Split-Path -Parent (Split-Path -Parent $record.Path)
        [IO.Directory]::SetLastWriteTimeUtc($group,[DateTime]::UtcNow.AddHours(-$Hours))
        [pscustomobject]@{Runtime=$record;Path=$group;Receipt=(Join-Path $nodeRoot ($record.Hash+'.node-cache.json'));Source=$source}
    }
    $oldNode=New-NodeBackupFixture 'old' 72
    $changedNode=New-NodeBackupFixture 'changed' 60
    $previousNode=New-NodeBackupFixture 'previous' 48
    $currentNode=New-NodeBackupFixture 'current' 0
    $retiredNode=New-NodeBackupFixture 'retired' 75
    $detachedNode=Move-BackupFixtureToRetired $retiredNode.Path
    $retiredChanged=New-NodeBackupFixture 'retired-changed' 80
    $detachedChanged=Move-BackupFixtureToRetired $retiredChanged.Path
    [IO.File]::WriteAllText((Join-Path $detachedChanged 'bin\node_modules\example\index.js'),'changed detached dependency')
    $duplicateNode=Join-Path $nodeRoot ('.retired-'+$currentNode.Runtime.Hash+'-'+[Guid]::NewGuid().ToString('N'))
    Assert-Codex1RepairPath $duplicateNode
    Copy-Item -LiteralPath $currentNode.Path -Destination $duplicateNode -Recurse
    [IO.Directory]::SetLastWriteTimeUtc($duplicateNode,[DateTime]::UtcNow.AddDays(-3))
    [IO.File]::WriteAllText((Join-Path $changedNode.Path 'bin\node_modules\example\index.js'),'changed dependency')
    [IO.Directory]::SetLastWriteTimeUtc($nodeGroup,[DateTime]::UtcNow.AddDays(-4))
    $receiptStamp=(Get-Item -LiteralPath $currentNode.Receipt).LastWriteTimeUtc
    $warm=Repair-CodexDesktopRuntimeCache -RuntimeKind Node -SourceDirectory $currentNode.Source -DestinationRoot $nodeRoot
    Assert-Repair ($warm.RepairedFiles -eq 0 -and (Get-Item -LiteralPath $currentNode.Receipt).LastWriteTimeUtc -eq $receiptStamp) 'An unchanged Node backup rewrote its receipt.'
    $relative='bin\node_modules\example\index.js'
    $damaged=Join-Path $currentNode.Path $relative
    $expectedBytes=[IO.File]::ReadAllBytes((Join-Path $currentNode.Source $relative))
    $modified=[byte[]]$expectedBytes.Clone()
    $modified[0]=$modified[0] -bxor 1
    [IO.File]::WriteAllBytes($damaged,$modified)
    $script:RepairRunRoot=Join-Path $cacheProfile 'fixture-backups'
    [void][IO.Directory]::CreateDirectory($script:RepairRunRoot)
    $script:RepairBackups=[Collections.Generic.List[object]]::new()
    $patched=Repair-CodexDesktopRuntimeCache -RuntimeKind Node -SourceDirectory $currentNode.Source -DestinationRoot $nodeRoot
    Assert-Repair ($patched.RepairedFiles -eq 1 -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($damaged)) -ceq [Convert]::ToBase64String($expectedBytes)) 'The warm check accepted a same-size changed dependency.'
    $extra=Join-Path (Split-Path $damaged -Parent) 'extra.js'
    [IO.File]::WriteAllText($extra,'preserve this extra dependency')
    [IO.File]::Delete($currentNode.Receipt)
    $withExtra=Repair-CodexDesktopRuntimeCache -RuntimeKind Node -SourceDirectory $currentNode.Source -DestinationRoot $nodeRoot
    $extraBackup=@($script:RepairBackups | Where-Object Original -eq $extra)
    Assert-Repair ($withExtra.RepairedFiles -eq 1 -and -not [IO.File]::Exists($extra) -and $extraBackup.Count -eq 1 -and [IO.File]::ReadAllText($extraBackup[0].Backup) -ceq 'preserve this extra dependency') 'An extra Node dependency was ignored or could not be recovered.'
    $sourceTree=Read-CodexNodeCacheTree -Root $currentNode.Source
    $targetTree=Read-CodexNodeCacheTree -Root $currentNode.Path -ExpectedFiles $sourceTree.Files
    $receipt=Get-Content -LiteralPath $currentNode.Receipt -Raw | ConvertFrom-Json
    Assert-Repair ($targetTree.Hash -ceq $sourceTree.Hash -and $receipt.tree_sha256 -ceq $targetTree.Hash) 'The receipt was published without an exact matching file tree.'
    $linkedExtra=Join-Path $currentNode.Path 'linked-extra'
    $null=New-Item -ItemType Junction -Path $linkedExtra -Target $sourceTarget
    [IO.File]::Delete($currentNode.Receipt)
    $refused=$false
    try{
        $null=Repair-CodexDesktopRuntimeCache -RuntimeKind Node -SourceDirectory $currentNode.Source -DestinationRoot $nodeRoot
    }catch{
        $refused=$_.Exception.Message -match '包含链接'
    }finally{
        $linkPreserved=[IO.Directory]::Exists($linkedExtra)
        if($linkPreserved){[IO.Directory]::Delete($linkedExtra)}
    }
    Assert-Repair ($refused -and $linkPreserved -and -not [IO.File]::Exists($currentNode.Receipt)) 'An unverified linked Node tree was modified or published.'
    $null=Repair-CodexDesktopRuntimeCache -RuntimeKind Node -SourceDirectory $currentNode.Source -DestinationRoot $nodeRoot
    $completeDuplicate=Read-CodexNodeCacheTree -Root $duplicateNode -Retiring
    Assert-Repair ($completeDuplicate.Hash -ceq (Read-CodexNodeCacheTree -Root $currentNode.Path -Retiring).Hash) 'The retired duplicate fixture was not complete.'
    $targetRuntime|Add-Member NoteProperty NodeRuntime $currentNode.Runtime
    Clear-CodexPrivateRuntimeCache -ProfileDir $cacheProfile -Runtime $targetRuntime -Package (Get-CodexDesktopPackage)
    Assert-Repair (-not [IO.Directory]::Exists($oldNode.Path) -and -not [IO.File]::Exists($oldNode.Receipt)) 'A complete, unreferenced old Node backup was retained.'
    Assert-Repair (-not [IO.Directory]::Exists($detachedNode) -and -not [IO.File]::Exists($retiredNode.Receipt) -and
        [IO.Directory]::Exists($detachedChanged) -and [IO.File]::Exists($retiredChanged.Receipt)) 'Interrupted Node cleanup did not distinguish verified and changed groups.'
    Assert-Repair (-not [IO.Directory]::Exists($duplicateNode) -and [IO.File]::Exists($currentNode.Receipt)) 'Clearing a retired duplicate removed the current Node inventory.'
    Assert-Repair ([IO.Directory]::Exists($changedNode.Path) -and [IO.Directory]::Exists($previousNode.Path) -and [IO.Directory]::Exists($currentNode.Path) -and [IO.Directory]::Exists($nodeGroup)) 'Node cleanup touched a changed, recent, current or unrecorded backup.'
    [pscustomobject]@{Status='passed';Checks=$script:checks;PowerShell=$PSVersionTable.PSVersion.ToString();Scope='temporary synthetic profile and simulated lifecycle, package, network and sandbox boundaries'}
}finally{
    if($sourceLink -and [IO.File]::Exists($sourceLink)){[IO.File]::Delete($sourceLink)}
    $env:USERPROFILE=$oldUser;$env:LOCALAPPDATA=$oldLocal
    if([IO.Path]::GetFullPath((Split-Path $fixture)) -ine [IO.Path]::GetFullPath($fixtureParent)){throw 'Fixture cleanup escaped owner.'}
    Remove-Item -LiteralPath $fixture -Recurse -Force
    if(-not @(Get-ChildItem -LiteralPath $fixtureParent -Force).Count){Remove-Item -LiteralPath $fixtureParent}
}
