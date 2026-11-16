$script:CodexAssistantPortableRoot=$PSScriptRoot

function Get-PortableSettings {
    $value=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'portable-settings.json') -Raw -Encoding UTF8|ConvertFrom-Json
    if($value.schema_version -ne 1){throw '便携版环境配置版本无效。'}
    $proxy=[string]$value.proxy_url
    if($proxy){
        $uri=$null
        if(-not [Uri]::TryCreate($proxy,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -notin @('http','https','socks5','socks5h') -or $uri.UserInfo -or $uri.Port -lt 1){throw '代理地址须为无账号密码的 HTTP 或 SOCKS5 地址。'}
    }
    $value
}

function Get-PortableNetworkCandidate {
    $settings=Get-PortableSettings
    $custom=[bool]$settings.proxy_url
    [pscustomobject]@{
        Id='portable-native';EnvironmentId='portable-native';Label=$(if($custom){'自定义代理'}else{'当前网络'});Source='system';Region='本机'
        Description='使用本机官方 Codex 后端';Summary='登录与聊天使用当前 Windows 用户的资料'
        ExpectedCountry='';TimeZone='系统时区';GeoIpText='由当前网络决定';GeoLocation='本机网络设置';PortText=$(if($custom){'使用本人配置'}else{'沿用系统设置'})
        IsSelectable=$true;IsPreferred=$true;StatusText='开箱可用';StatusBrush='#14734E'
    }
}

$script:portableOriginalCandidates=${function:Get-Codex1EnvironmentCandidates}
function Get-Codex1EnvironmentCandidates {
    param([string]$ProfileDir,[switch]$Refresh)
    Get-PortableNetworkCandidate
    try { & $script:portableOriginalCandidates -ProfileDir $ProfileDir -Refresh:$Refresh } catch { }
}

function Get-PortableLauncherView {
    param([string]$ProfileDir)
    $view=Read-CodexLauncherJson (Join-Path $ProfileDir 'clash-runtime\launcher-view.json')
    $rows=@(Get-PortableNetworkCandidate)
    $source='system';$selected='portable-native'
    if($view.source -in @('clash','365vpn')){
        try {
            $rows+=@(& $script:portableOriginalCandidates -ProfileDir $ProfileDir)
            if(@($rows|Where-Object EnvironmentId -eq $view.selected_id).Count){$source=$view.source;$selected=$view.selected_id}
        } catch { }
    }
    [pscustomobject]@{Candidates=$rows;SelectedId=$selected;Source=$source;RegionId=$view.region_id;Version=$view.version;HasSavedCatalog=$false}
}

function Start-PortableNativeCodex {
    param([string]$ProfileDir,[switch]$Start)
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $allowed=@((Join-Path $env:USERPROFILE '.codex'),(Join-Path $env:USERPROFILE '.codex1'))
    if($profile -notin $allowed){throw '便携版入口只使用当前用户的 .codex 或 .codex1。'}
    $plan=Get-CodexLaunchPlan -ProfileDir $profile -Basic
    $layout=Get-Codex1InstanceLayout -ProfileDir $profile -DesktopPackage $plan.Package
    if(-not ($Start -and $layout.ConfigSync)){Assert-CodexInstanceStorage -ProfileDir $profile}
    $lease=$null;$held=$false
    $settings=Get-PortableSettings
    $temporary=Join-Path $PSScriptRoot ('.runtime\native-'+[Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($temporary)
    $receiptPaths=[Collections.Generic.List[string]]::new()
    $saved=@{}
    try {
        if($Start){
            $lease=New-Object Threading.Mutex($false,(Get-CodexInstanceLockName -ProfileDir $profile -Purpose Launch))
            try{$held=$lease.WaitOne([TimeSpan]::FromSeconds(10))}catch [Threading.AbandonedMutexException]{$held=$true}
            if(-not $held){throw '此实例正在启动，请稍后重试。'}
            Assert-Codex1InstanceStopped -Layout $layout
            if(-not [IO.Directory]::Exists($profile)){[void][IO.Directory]::CreateDirectory($profile)}
            if($layout.Kind -ne 'standard'){$layout=Initialize-Codex1IndependentInstance -ProfileDir $profile}
            if($layout.ConfigSync){Sync-Codex1LaunchSettings -Layout $layout}
        }
        # Drop assistant-private overrides inherited from another running instance.
        $keys=@('CODEX_CLI_PATH','CODEX_NODE_REPL_PATH','CODEX_SQLITE_HOME','CODEX_TIMEZONE','CODEX_CAPACITY_RETRY','TZ','HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','NODE_OPTIONS','NODE_REPL_NODE_PATH','NODE_REPL_UNTRUSTED_ENV_ALLOWLIST')+@([Environment]::GetEnvironmentVariables('Process').Keys|Where-Object {$_ -like 'CODEX_ASSISTANT_*'})
        foreach($key in @($keys|Select-Object -Unique)){
            $saved[$key]=[Environment]::GetEnvironmentVariable($key,'Process')
            $value=[Environment]::GetEnvironmentVariable($key,'User')
            if($null -eq $value){$value=[Environment]::GetEnvironmentVariable($key,'Machine')}
            [Environment]::SetEnvironmentVariable($key,$value,'Process')
        }
        for($attempt=0;$attempt -lt 2;$attempt++){
            if($attempt){
                $plan=Get-CodexLaunchPlan -ProfileDir $profile -Basic
                $layout=Get-Codex1InstanceLayout -ProfileDir $profile -DesktopPackage $plan.Package
                if($Start){Assert-Codex1InstanceStopped -Layout $layout}
            }
            $app=$plan.Application
            $cli=$plan.Runtime.CliPath
            $nonce=[Guid]::NewGuid().ToString('N')
            $receiptPath=Join-Path $temporary ('receipt-'+$nonce+'.json')
            $receiptPaths.Add($receiptPath)
            $pairs=@(@('CODEX_CLI_PATH',$cli),@('CODEX_SQLITE_HOME',$profile),@('CODEX_ASSISTANT_REAL_CLI',$cli),@('CODEX_ASSISTANT_ROOT',$PSScriptRoot),@('CODEX_ASSISTANT_LAUNCH_MODE','portable'),@('CODEX_TIMEZONE',''),@('TZ',''),@('CODEX_CAPACITY_RETRY',''),@('CODEX_ASSISTANT_RETRY_URL',''),@('CODEX_NODE_REPL_PATH',''))
            $launchArguments=@("--user-data-dir=$($layout.AppDataDir)")
            if($settings.proxy_url){
                $proxy=[string]$settings.proxy_url
                $browserProxy=$proxy -replace '^socks5h:','socks5:'
                $launchArguments+=@("--proxy-server=$browserProxy",'--proxy-bypass-list=localhost;127.0.0.1;[::1]')
                $pairs+=@(@('HTTP_PROXY',$proxy),@('HTTPS_PROXY',$proxy),@('ALL_PROXY',$proxy),@('NO_PROXY','localhost,127.0.0.1,::1'))
            }
            $request=[ordered]@{family_name=$plan.Package.PackageFamilyName;app_id=$app.Id;executable=$app.Executable;args=$launchArguments;env=$pairs;codex_home=$profile;app_user_data_dir=$layout.AppDataDir;result_path=$receiptPath;nonce=$nonce;verify_only=(-not $Start)}
            $reply=Invoke-CodexPackageRequest -Request $request -Helper (Get-CodexPackageHelper)
            if($reply.status -eq 'entry_stale'){
                if($attempt){throw 'Codex 安装入口在启动期间已变化，请刷新后重试。'}
                continue
            }
            $expected=if($Start){'spawned'}else{'validated'}
            if($reply.status -ne $expected){throw ('官方启动入口未完成：'+$reply.status)}
            [pscustomobject]@{Status=$expected;ProfileDir=$profile;Pid=$reply.pid;Version=$plan.Version;LaunchMode='portable';TimeZone='系统时区';GeoIp='当前网络';GeoLocation='本机网络设置';Proxy=$(if($settings.proxy_url){'本人配置的代理'}else{'系统网络'})}
            break
        }
    } finally {
        foreach($key in $saved.Keys){[Environment]::SetEnvironmentVariable($key,$saved[$key],'Process')}
        if($held){$lease.ReleaseMutex()};if($lease){$lease.Dispose()}
        foreach($receiptPath in $receiptPaths){
            foreach($file in @($receiptPath,[IO.Path]::ChangeExtension($receiptPath,'pending'))){
                if([IO.File]::Exists($file)){[IO.File]::Delete($file)}
            }
        }
        if([IO.Directory]::Exists($temporary) -and [IO.Directory]::GetFileSystemEntries($temporary).Length -eq 0){[IO.Directory]::Delete($temporary)}
    }
}

$script:portableOriginalTest=${function:Test-Codex1Environment}
function Test-Codex1Environment {
    param([string]$EnvironmentId,[string]$ProfileDir)
    if($EnvironmentId -eq 'portable-native'){return Start-PortableNativeCodex -ProfileDir $ProfileDir}
    & $script:portableOriginalTest -EnvironmentId $EnvironmentId -ProfileDir $ProfileDir
}

$script:portableOriginalRunState=${function:Get-CodexAssistantRunState}
function Get-CodexAssistantRunState {
    param([string]$ProfileDir,[string]$InstanceName,[hashtable]$LifecycleCache)
    try {
        $python=Get-CodexAssistantPython
        $raw=& $python -X utf8 -B (Join-Path $PSScriptRoot 'portable-state.py') $ProfileDir
        $native=$raw|ConvertFrom-Json
        if($LASTEXITCODE -eq 0 -and $native.Matched){
            return [pscustomobject]@{ProfileDir=$ProfileDir;Status='portable';Kind='Success';RootCount=1;Title="运行中 · $InstanceName · 官方后端";Detail=$(if($native.CustomProxy){'当前窗口使用本人配置的代理。'}else{'当前窗口沿用本机网络设置。'});Signature=('portable:'+$native.Pid+':'+$native.CustomProxy)}
        }
    } catch { }
    & $script:portableOriginalRunState -ProfileDir $ProfileDir -InstanceName $InstanceName -LifecycleCache $LifecycleCache
}
