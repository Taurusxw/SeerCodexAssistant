param(
    [switch]$Start,
    [string]$TimeZone = 'America/Los_Angeles',
    [string]$ProxyAccountId,
    [switch]$PrepareOnly,
    [switch]$Basic,
    [Alias('Enhanced')][switch]$UseEnhanced,
    [string]$EnvironmentId,
    [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1')
)

$ErrorActionPreference = 'Stop'
if ($Start -and $PrepareOnly) { throw 'Start and PrepareOnly cannot be combined.' }
if ($Basic -and $PrepareOnly) { throw 'Basic and PrepareOnly cannot be combined.' }
if ($UseEnhanced -or $PrepareOnly) { throw '当前启动入口使用保底模式。请省略增强启动和编译准备参数。' }
$preferBasic = $true
. (Join-Path $PSScriptRoot 'launcher-core.ps1')
if ($script:CodexAssistantPortableRoot -and $UseEnhanced) { throw '便携版使用官方基础后台。' }
if($script:CodexAssistantPortableRoot -and ($EnvironmentId -eq 'portable-native' -or (-not $EnvironmentId -and -not $PrepareOnly -and -not $ProxyAccountId))){
    Start-PortableNativeCodex -ProfileDir $ProfileDir -Start:$Start
    return
}

function Remove-CodexPublishedRuntimeConfig {
    param([string]$Path,[string]$ExpectedHash,[string]$Displaced)
    try {
        [IO.File]::Move($Path,$Displaced)
    } catch [IO.FileNotFoundException] {
        return $false
    }
    $owned=$false
    try {
        $owned=(Get-FileHash -LiteralPath $Displaced).Hash -ceq $ExpectedHash
        return $owned
    } finally {
        if($owned){
            [IO.File]::Delete($Displaced)
        }else{
            try {
                [IO.File]::Move($Displaced,$Path)
            } catch [IO.IOException] {
                if(-not [IO.File]::Exists($Path)){throw}
                Write-Warning "运行配置在发布期间被更新，移出的文件保存在 $Displaced。" -WarningAction Continue
            }
        }
    }
}

function Update-CodexPublishedRuntimeConfig {
    param([string]$Path,[string]$ExpectedHash,[string]$Replacement,[string]$Displaced)
    if(-not [IO.File]::Exists($Path) -or (Get-FileHash -LiteralPath $Path).Hash -cne $ExpectedHash){return $false}
    if(-not $Replacement){return (Remove-CodexPublishedRuntimeConfig $Path $ExpectedHash $Displaced)}
    $prepared=$Displaced+'.replacement'
    [IO.File]::Copy($Replacement,$prepared)
    try {
        $incoming=$prepared
        $replacementHash=(Get-FileHash -LiteralPath $prepared).Hash
        $incomingHash=$replacementHash
        for($attempt=0;$attempt -lt 3;$attempt++){
            $saved=if($attempt){$Displaced+'.restore-'+$attempt}else{$Displaced}
            try {
                [IO.File]::Replace($incoming,$Path,$saved)
            } catch [IO.FileNotFoundException] {
                if([IO.File]::Exists($Path)){throw}
                if($attempt){Write-Warning "并发修改的运行配置保存在 $incoming。" -WarningAction Continue}
                return $false
            }
            $savedHash=(Get-FileHash -LiteralPath $saved).Hash
            if($savedHash -ceq $ExpectedHash){
                if(-not $attempt -or $savedHash -ceq $replacementHash){[IO.File]::Delete($saved)}
                if(-not $attempt){[IO.File]::Delete($Replacement)}
                return (-not $attempt)
            }
            # A writer raced the comparison. Restore what the replacement actually saved
            # only while the current contents are still the ones this operation published.
            if(-not [IO.File]::Exists($Path) -or (Get-FileHash -LiteralPath $Path).Hash -cne $incomingHash){
                Write-Warning "并发修改的运行配置保存在 $saved。" -WarningAction Continue
                return $false
            }
            $ExpectedHash=$incomingHash
            $incoming=$saved
            $incomingHash=$savedHash
        }
        Write-Warning "运行配置仍有并发修改，最近一次取代的版本保存在 $incoming。" -WarningAction Continue
        return $false
    } finally {
        if([IO.File]::Exists($prepared)){[IO.File]::Delete($prepared)}
    }
}

$explicitZone = $PSBoundParameters.ContainsKey('TimeZone') -and $TimeZone
if ($explicitZone) { Assert-Codex1TimeZone -Value $TimeZone }
$initialPackage=Get-CodexDesktopPackage
$profileDir = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
$layout = Get-Codex1InstanceLayout -ProfileDir $profileDir -DesktopPackage $initialPackage
if (-not ($Start -and $layout.ConfigSync)) { Assert-CodexInstanceStorage -ProfileDir $profileDir }
$helper = Get-CodexPackageHelper
$runtimeConfigPath = Join-Path $profileDir 'codex1-runtime.json'
if ($EnvironmentId -and $ProxyAccountId) { throw '线路套装与 Cockpit 兼容代理参数不能同时使用。' }
# The supported desktop/default path owns its instance configuration and proxy.
# Only explicit legacy proxy / strict candidate preparation reads Cockpit metadata.
$legacyMode = [bool]($ProxyAccountId -or $PrepareOnly)
if ($legacyMode -and $profileDir -ine [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.codex1')).TrimEnd('\')) { throw '兼容代理参数仅适用于默认 Codex1；当前实例请使用线路套装。' }
$context = $null
$selectedProxyAccountId = $null
if ($legacyMode) {
    $context = Get-Codex1CockpitContext -ProfileDir $profileDir
    $instance = $context.CurrentInstance
    if ($instance.extraArgs) { throw 'The Cockpit instance has extra launch arguments that this launcher cannot safely reproduce.' }
    $currentProxyAccountId = [string]$instance.bindAccountId
    $selectedProxyAccountId = if ($ProxyAccountId) { $ProxyAccountId } else { $currentProxyAccountId }
    $dataDir = $layout.LegacyAppDataDir
    if (-not (Test-Path -LiteralPath $dataDir -PathType Container)) { throw 'Cockpit Electron profile was not found.' }
} else {
    if (-not $EnvironmentId) {
        $preferred = Get-Codex1EnvironmentCandidates -ProfileDir $profileDir | Where-Object { $_.IsPreferred } | Select-Object -First 1
        if (-not $preferred) { throw '请选择一个线路套装后再启动。' }
        $EnvironmentId = $preferred.EnvironmentId
    }
    $dataDir = $layout.AppDataDir
}
$suiteSession = $null
$runtimeCommitted=$false
$launchMutex = $null
$hasLaunchMutex = $false
if ($Start) {
    $launchMutex = New-Object System.Threading.Mutex($false, (Get-CodexInstanceLockName -ProfileDir $profileDir -Purpose Launch))
    try {
        try {
            $hasLaunchMutex = $launchMutex.WaitOne([TimeSpan]::FromSeconds(30))
        } catch [System.Threading.AbandonedMutexException] {
            $hasLaunchMutex = $true
        }
    } catch {
        $launchMutex.Dispose()
        throw
    }
    if (-not $hasLaunchMutex) {
        $launchMutex.Dispose()
        throw '当前实例正在启动、关闭或修复，请稍后重试。'
    }
}
try {
if ($Start) { Assert-Codex1InstanceStopped -Layout $layout }
$initialPlan=$null
if ($EnvironmentId -and -not $PrepareOnly) {
    # Normal launches only read the adapter cache. Check it before opening a VPN session.
    $initialPlan=Get-CodexLaunchPlan -ProfileDir $profileDir -TimeZone $TimeZone -Basic:$preferBasic -Package $initialPackage -PrepareRequiredSandbox:$Start -EnvironmentId $EnvironmentId
}
Write-Progress -Id 10 -Activity '启动环境' -Status '核验独立线路与出口时区' -PercentComplete -1
if ($EnvironmentId) {
    if ($PrepareOnly) { throw 'Clash 套装使用桌面启动入口；严格网络候选入口仍沿用原有兼容检查。' }
    $suiteArguments = @{ EnvironmentId = $EnvironmentId; ProfileDir = $profileDir }
    if ($PSBoundParameters.ContainsKey('TimeZone')) { $suiteArguments.TimeZone = $TimeZone }
    $suiteSession = New-Codex1Environment @suiteArguments
    $port = [int]$suiteSession.Port
    $TimeZone = $suiteSession.TimeZone
} else {
    $port = 0
    if ($context.PortMap.ContainsKey($selectedProxyAccountId)) { $port = [int]$context.PortMap[$selectedProxyAccountId] }
    if (-not $port -or $port -lt 1 -or $port -gt 65535) { throw 'No Cockpit proxy port is assigned to this account.' }
    if (-not (Test-CodexProxyPortListening -Port $port)) { throw 'The Cockpit proxy is not listening; start Cockpit first.' }
    $envLines = Get-Content -LiteralPath (Join-Path $profileDir '.env') -Encoding UTF8
    $profileProxy = if ($context.PortMap.ContainsKey($currentProxyAccountId)) { "socks5h://127.0.0.1:$($context.PortMap[$currentProxyAccountId])" } else { $null }
    foreach ($key in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')) {
        $matching = @($envLines | Where-Object { $_ -match "^$key=" })
        if ($matching.Count -ne 1 -or ($profileProxy -and $matching[0].Substring($key.Length + 1).Trim() -ine $profileProxy)) { throw "$key in the instance .env does not match its Cockpit proxy." }
    }
}
if(-not $suiteSession -and -not $explicitZone){Assert-Codex1TimeZone -Value $TimeZone}
if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'Standalone package launcher was not found.' }
$transactionId=[Guid]::NewGuid().ToString('N')
$receiptDir=Join-Path ([IO.Path]::GetTempPath()) ('codex1-zone-'+$transactionId)
[void][IO.Directory]::CreateDirectory($receiptDir)
$receiptPaths=[Collections.Generic.List[string]]::new()
$runtimeConfigTemp=if($Start){"$runtimeConfigPath.$transactionId.tmp"}else{Join-Path $receiptDir 'codex1-runtime.json'}
$runtimeBackup=$runtimeConfigTemp+'.previous'
$runtimeDisplaced=$runtimeConfigTemp+'.displaced'
$runtimePublishedHash=$null
$reply=$null
$rollbackIdentity=$null
$backendPending=$false
$layoutPackage=$initialPackage
try {
    for($attempt=0;$attempt -lt 2;$attempt++){
        if ($attempt -eq 0 -and $initialPlan) {
            $launchPlan=$initialPlan
        } elseif ($suiteSession) {
            $launchPlan = Get-CodexLaunchPlan -ProfileDir $profileDir -TimeZone $TimeZone -Basic:$preferBasic -Package $initialPackage -PrepareRequiredSandbox:$Start -EnvironmentId $EnvironmentId -ProxyPort $port
        } else {
            $launchPlan = Invoke-CodexBuildWithProxy -Port $port -Action {
                Get-CodexLaunchPlan -ProfileDir $profileDir -TimeZone $TimeZone -Basic:$preferBasic -AllowBuild:$PrepareOnly -Package $initialPackage
            }
        }
        $package=$launchPlan.Package
        if($layout.Kind -eq 'standard' -and $package.PackageFullName -cne $layoutPackage.PackageFullName){
            $layout=Get-Codex1InstanceLayout -ProfileDir $profileDir -DesktopPackage $package
            $layoutPackage=$package
            $dataDir=$layout.AppDataDir
        }
        $app=$launchPlan.Application
        $exe=$app.Executable
        $version=$launchPlan.Version
        $launchRuntime=$launchPlan.Runtime
        $cli = $launchRuntime.CliPath
        $enhanced = $launchRuntime.Mode -eq 'enhanced'
        $managedBasic = -not $legacyMode -and $launchRuntime.Mode -eq 'basic'
        # The bundled backend uses HTTP on the managed mixed port. The desktop uses SOCKS.
        $expectedProxy = if ($managedBasic) { "http://127.0.0.1:$port" } else { "socks5h://127.0.0.1:$port" }
        $token=[Guid]::NewGuid().ToString('N')
        $receiptPath=Join-Path $receiptDir ('receipt-'+$token+'.json')
        $receiptPaths.Add($receiptPath)
        Write-Progress -Id 10 -Activity '启动环境' -Status '准备实例资料与独立环境' -PercentComplete 90
        if($Start){
            Assert-Codex1InstanceStopped -Layout $layout
            if($attempt -eq 0){
                if(-not $legacyMode -and $layout.Kind -ne 'standard'){
                    $layout=Initialize-Codex1IndependentInstance -ProfileDir $profileDir
                    $dataDir=$layout.AppDataDir
                }
                if($layout.ConfigSync){
                    Sync-Codex1LaunchSettings -Layout $layout
                }else{
                    Write-Progress -Id 10 -Activity '启动环境' -Status '恢复官方模型目录' -PercentComplete 92
                    $null=Restore-CodexOfficialModels -ProfileDir $profileDir
                }
            }
            if(-not $legacyMode){
                $null=Clear-CodexLaunchProxyOverrides -ProfileDir $profileDir -Basic:$managedBasic
            }
        }
        $runtimeConfig = [ordered]@{
            schema_version = 1
            launch_mode = $launchRuntime.Mode
            backend_cli = $cli
            sandbox_namespace = [string]$launchRuntime.SandboxNamespace
            assistant_root = $PSScriptRoot
            timezone = $TimeZone
            http_proxy = $expectedProxy
            https_proxy = $expectedProxy
            all_proxy = $expectedProxy
            no_proxy = 'localhost,127.0.0.1,::1'
        }
        if ($suiteSession) {
            $runtimeConfig.environment_id = $EnvironmentId
            $runtimeConfig.environment_label = $suiteSession.Label
            $runtimeConfig.exit_ip = $suiteSession.GeoIp
        }
        $runtimeJson = ConvertTo-Json -InputObject $runtimeConfig -Depth 4
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($runtimeConfigTemp, $runtimeJson, $utf8)
        if($Start){
            $nextHash=(Get-FileHash -LiteralPath $runtimeConfigTemp).Hash
            if($runtimePublishedHash){
                if(-not (Update-CodexPublishedRuntimeConfig $runtimeConfigPath $runtimePublishedHash $runtimeConfigTemp $runtimeDisplaced)){
                    throw '运行配置在启动期间已被修改，请检查配置后重试。'
                }
            }elseif([IO.File]::Exists($runtimeConfigPath)){
                [IO.File]::Replace($runtimeConfigTemp,$runtimeConfigPath,$runtimeBackup)
            }else{
                [IO.File]::Move($runtimeConfigTemp,$runtimeConfigPath)
            }
            $runtimePublishedHash=$nextHash
        }
        $envPairs = @(
            ,@('CODEX_SQLITE_HOME',$profileDir)
            ,@('CODEX_TIMEZONE',$(if($enhanced){$TimeZone}else{''}))
            ,@('CODEX_CAPACITY_RETRY','')
            ,@('TZ',$(if($enhanced){$TimeZone}else{''}))
            ,@('CODEX_CLI_PATH',$launchRuntime.LaunchCli)
            ,@('CODEX_ASSISTANT_LAUNCH_MODE',$launchRuntime.Mode)
            ,@('CODEX_ASSISTANT_REAL_CLI',$cli)
            ,@('CODEX_ASSISTANT_ROOT',$PSScriptRoot)
            ,@('CODEX_ASSISTANT_PROXY_PORT',$(if($enhanced -or -not $launchRuntime.SandboxNamespace){[string]$port}else{''}))
            ,@('CODEX_ASSISTANT_SANDBOX_NAMESPACE',[string]$launchRuntime.SandboxNamespace)
            ,@('CODEX_ASSISTANT_TEST_UPSTREAM','')
            ,@('CODEX_ASSISTANT_RETRY_URL','')
            ,@('CODEX_ASSISTANT_STRICT_MODE','0')
            ,@('CODEX_NODE_REPL_PATH',$launchRuntime.NodeRepl)
            ,@('HTTP_PROXY',$expectedProxy)
            ,@('HTTPS_PROXY',$expectedProxy)
            ,@('ALL_PROXY',$expectedProxy)
            ,@('NO_PROXY','localhost,127.0.0.1,::1')
            ,@('NODE_OPTIONS','')
            ,@('NODE_REPL_UNTRUSTED_ENV_ALLOWLIST','')
            ,@('NODE_REPL_NODE_PATH','')
        )
        if($launchRuntime.SandboxNamespace){$envPairs+=,@('CODEX_WINDOWS_REGISTERED_CORE','')}
        $clientArgs = @("--proxy-server=socks5://127.0.0.1:$port", '--proxy-bypass-list=localhost;127.0.0.1;[::1]', "--user-data-dir=$dataDir")
        $officeNode = Join-Path $package.InstallLocation 'app\resources\cua_node\bin\node.exe'
        $officeWatcher = Join-Path $PSScriptRoot 'repair\office-attachments.mjs'
        $fixOfficeCache = $Start -and $enhanced -and -not $legacyMode -and
            [string]$package.Version -in @('26.1027.3384.0','26.1029.7803.0') -and
            (Test-Path -LiteralPath $officeNode -PathType Leaf) -and (Test-Path -LiteralPath $officeWatcher -PathType Leaf)
        if ($fixOfficeCache) {
            $clientArgs += @('--remote-debugging-address=127.0.0.1','--remote-debugging-port=0')
        }
        $request = [ordered]@{
            family_name = $package.PackageFamilyName; app_id = $app.Id; executable = $exe
            args = $clientArgs
            env = $envPairs; codex_home = $profileDir; app_user_data_dir = $dataDir
            result_path = $receiptPath; nonce = $token; verify_only = (-not $Start)
        }
        Write-Progress -Id 10 -Activity '启动环境' -Status '打开 Codex 窗口' -PercentComplete 95
        $launchRequestedAt=[datetime]::UtcNow
        $reply=Invoke-CodexPackageRequest -Request $request -Helper $helper
        if($reply.status -eq 'entry_stale'){
            if($attempt -or $PrepareOnly){throw 'Codex 安装入口在启动期间已变化，请刷新后重试。'}
            $initialPackage=Get-CodexDesktopPackage
            continue
        }
        $expected=if($Start){'spawned'}else{'validated'}
        if($reply.status -ne $expected){throw "Package helper failed: $($reply.status) $($reply.message)"}
        break
    }
    if ($Start) {
        Write-Progress -Id 10 -Activity '启动环境' -Status '确认实际进程、资料目录与代理' -PercentComplete 98
        $null=Assert-Codex1LaunchedProcess -ProfileDir $profileDir -ProcessId $reply.pid -ProxyPort $port -ExpectedDesktop $dataDir -RollbackIdentity ([ref]$rollbackIdentity) -LaunchRequestedAt $launchRequestedAt -ExpectedExecutable $exe
        if ($suiteSession) {
            Connect-Codex1EnvironmentOwner -ProfileDir $suiteSession.ProfileDir -SessionId $suiteSession.SessionId -OwnerPid $reply.pid
        }
        Write-Progress -Id 10 -Activity '启动环境' -Status '核对模型后台与工具环境' -PercentComplete 99
        try {
            Assert-Codex1BackendEnvironment -RootProcessId $reply.pid -ProfileDir $profileDir -ProxyPort $port -TimeZone $TimeZone
        } catch {
            if($_.FullyQualifiedErrorId -notlike 'CodexBackendPending*'){throw}
            $backendPending=$true
        }
        $runtimeCommitted=$true
        Start-CodexInstanceTaskbar -Layout $layout -ProcessId $reply.pid
    }
    if ($fixOfficeCache) {
        try {
            $officeState = Join-Path $profileDir 'assistant-instance\office-attachment-cache.json'
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $officeState))
            $officeArgs = '"{0}" {1} "{2}" "{3}"' -f $officeWatcher,$reply.pid,$dataDir,$officeState
            Start-Process -FilePath $officeNode -ArgumentList $officeArgs -WindowStyle Hidden -ErrorAction Stop
        } catch {
            Write-Warning ("Office 附件缓存修复启动失败：" + $_.Exception.Message)
        }
    }
    $launchStatus=if($backendPending){'pending'}else{$reply.status}
    Write-Progress -Id 10 -Activity '启动环境' -Completed
    if ($PrepareOnly) {
        [pscustomobject]@{
            Status = 'validated'; Timezone = $TimeZone; Version = $version
            ProfileDir = $profileDir
            Proxy = "127.0.0.1:$port"; ProxyAccountId = $selectedProxyAccountId
            Request = $request; RuntimeConfig = $runtimeConfig
            RuntimeConfigPath = $runtimeConfigPath; DataDir = $dataDir
            ProxyPorts = @($context.PortMap.Values | Sort-Object -Unique)
        }
        return
    }
        [pscustomobject]@{
            Status=$launchStatus; Timezone=$TimeZone; Version=$version
            AdapterStatus=$launchRuntime.AdapterStatus; LaunchMode=$launchRuntime.Mode; FallbackReason=$launchRuntime.Reason
            ProfileDir=$profileDir
            ProxyAccountId=$selectedProxyAccountId; Proxy="127.0.0.1:$port"; Pid=$reply.pid
            EnvironmentId=$EnvironmentId
            InstanceConfig=if ($legacyMode) { $null } else { $layout.ConfigPath }
            DataDir=$dataDir
            InstanceReady=if ($legacyMode) { $true } else { $layout.Ready }
            GeoIp=if ($suiteSession) { $suiteSession.GeoIp } else { $null }
            GeoLocation=if ($suiteSession) { $suiteSession.GeoLocation } else { $null }
        }
} finally {
    try {
        if ($Start -and -not $runtimeCommitted -and $reply -and $reply.status -eq 'spawned') {
            $closed=$false
            if ($rollbackIdentity) {
                try {
                    $closed=Stop-Codex1LaunchedProcess -Layout $layout -Identity $rollbackIdentity
                } catch {
                    # Continue restoring the runtime and releasing this launch's proxy.
                }
            }
            if (-not $closed) { Write-Warning '未能确认本次启动的进程已退出，请刷新实例状态。' -WarningAction Continue }
        }
        if($runtimePublishedHash -and -not $runtimeCommitted){
            $replacement=if([IO.File]::Exists($runtimeBackup)){$runtimeBackup}
            try {
                if(-not (Update-CodexPublishedRuntimeConfig $runtimeConfigPath $runtimePublishedHash $replacement $runtimeDisplaced)){
                    $backupNote=if($replacement){" 启动前配置保存在 $replacement。"}
                    Write-Warning ('运行配置已被外部修改，保留当前状态。'+$backupNote) -WarningAction Continue
                }
            } catch {
                Write-Warning ("无法恢复启动前的运行配置："+$_.Exception.Message) -WarningAction Continue
            }
        }
    } finally {
        if($runtimeCommitted -and [IO.File]::Exists($runtimeBackup)){[IO.File]::Delete($runtimeBackup)}
        if([IO.File]::Exists($runtimeConfigTemp)){[IO.File]::Delete($runtimeConfigTemp)}
        foreach($receiptPath in $receiptPaths){
            foreach($file in @($receiptPath,[IO.Path]::ChangeExtension($receiptPath,'pending'))){
                if([IO.File]::Exists($file)){[IO.File]::Delete($file)}
            }
        }
        if([IO.Directory]::Exists($receiptDir) -and [IO.Directory]::GetFileSystemEntries($receiptDir).Length -eq 0){
            [IO.Directory]::Delete($receiptDir)
        }
    }
}
} finally {
    try {
        if ($suiteSession -and -not $runtimeCommitted) {
            try { Stop-Codex1Environment -ProfileDir $suiteSession.ProfileDir -SessionId $suiteSession.SessionId }
            catch { Write-Warning ('无法停止本次启动的线路：'+$_.Exception.Message) -WarningAction Continue }
        }
    } finally {
        if ($hasLaunchMutex) {
            try { $launchMutex.ReleaseMutex() } catch { }
        }
        if ($null -ne $launchMutex) { $launchMutex.Dispose() }
    }
}
