$script:CodexAssistantPortableRoot=$PSScriptRoot

function Get-PortableSettings {
    try {
        $value=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'portable-settings.json')) | ConvertFrom-Json -ErrorAction Stop
    } catch { throw '无法读取 app\portable-settings.json，请检查文件和 JSON 格式。' }
    if (($value.schema_version -isnot [int] -and $value.schema_version -isnot [long]) -or $value.schema_version -ne 1) {
        throw 'app\portable-settings.json 的 schema_version 无效，应为 1。'
    }
    $proxy=[string]$value.proxy_url
    if($proxy){
        $uri=$null
        if(-not [Uri]::TryCreate($proxy,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -notin @('http','https','socks5','socks5h') -or $uri.UserInfo -or $uri.Port -lt 1){throw '代理地址须为无账号密码的 HTTP 或 SOCKS5 地址。'}
    }
    $value
}

function Get-PortableNetworkCandidate {
    $settings=$null
    $settingsError=''
    try { $settings=Get-PortableSettings } catch { $settingsError=$_.Exception.Message }
    $custom=[bool]$settings.proxy_url
    [pscustomobject]@{
        Id='portable-native';EnvironmentId='portable-native';Label=$(if($settingsError){'本机网络配置'}elseif($custom){'自定义代理'}else{'当前网络'});Source='system';Region='本机'
        Description=$(if($settingsError){$settingsError}else{'使用本机官方 Codex 后端'})
        Summary=$(if($settingsError){$settingsError}else{'登录与聊天使用当前 Windows 用户的资料'})
        ExpectedCountry='';TimeZone='系统时区';GeoIpText='由当前网络决定';GeoLocation='本机网络设置';PortText=$(if($custom){'使用本人配置'}else{'沿用系统设置'})
        IsSelectable=(-not $settingsError);IsPreferred=(-not $settingsError)
        StatusText=$(if($settingsError){'配置不可用'}else{'启动时核验'});StatusBrush=$(if($settingsError){'#9A5700'}else{'#53657A'})
    }
}

$script:portableOriginalCandidates=${function:Get-Codex1EnvironmentCandidates}
function Get-Codex1EnvironmentCandidates {
    param([string]$ProfileDir,[switch]$Refresh)
    $rows=@(& $script:portableOriginalCandidates -ProfileDir $ProfileDir -Refresh:$Refresh)
    Get-PortableNetworkCandidate
    $rows
}

function Get-PortableLauncherView {
    param([string]$ProfileDir)
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $root=Join-Path $profile 'clash-runtime'
    $viewPath=Join-Path $root 'launcher-view.json'
    $view=Read-CodexLauncherJson $viewPath
    $validView=$view.schema_version -eq 1 -and $view.profile_dir -ieq $profile -and $view.source -in @('system','clash','365vpn')
    $viewError=''
    if (-not $validView) {
        if ([IO.File]::Exists($viewPath)) { $viewError='无法读取上次保存的线路选择，请重新选择。' }
        $view=$null
    }
    $source=if($view){[string]$view.source}else{'system'}
    $selected=if($source -eq 'system' -and -not $viewError){'portable-native'}else{[string]$view.selected_id}
    $clashId=if($source -eq 'clash' -and $selected){$selected}else{[string]$view.clash_id}
    $regionId=if($source -eq '365vpn' -and $selected){$selected}else{[string]$view.region_id}

    $catalog=Read-CodexLauncherJson (Join-Path $root 'catalog-cache.json')
    $state=Read-CodexLauncherJson (Join-Path $root 'environments.json')
    $native=Get-PortableNetworkCandidate
    $native.IsPreferred=$native.IsSelectable -and $selected -eq $native.Id
    $rows=@($native)
    if ($catalog.schema -eq 1) {
        $rows+=@(foreach($row in $catalog.candidates) {
            $id=[string]$row.EnvironmentId
            if (-not $id -or -not $row.Label -or $row.IsSelectable -isnot [bool] -or $row.Source -notin @('clash','365vpn')) { continue }
            $saved=if($state.environments){$state.environments.PSObject.Properties[$id].Value}
            [pscustomobject]@{
                Id=$id;EnvironmentId=$id;Label=$row.Label;Source=$row.Source;Region=$row.Region
                Description=$row.Description;Summary=$row.Summary;ExpectedCountry=$row.ExpectedCountry
                TimeZone=$(if($saved.timezone){$saved.timezone}else{$row.TimeZone})
                GeoIpText=$(if($saved.ip){$saved.ip}else{$row.GeoIpText})
                GeoLocation=$(if($saved.location){$saved.location}else{$row.GeoLocation})
                PortText=$row.PortText;IsSelectable=$row.IsSelectable;IsPreferred=($row.Source -eq $source -and $id -eq $selected)
                StatusText=$(if($row.IsSelectable -and $saved.timezone){'已关联时区'}else{$row.StatusText});StatusBrush=$row.StatusBrush
            }
        })
    }
    $requested=$rows | Where-Object { $_.Source -eq $source -and $_.Id -eq $selected } | Select-Object -First 1
    $catalogError=$viewError
    if (-not $catalogError -and -not $requested) {
        $catalogError=if($selected){'上次选择的线路在本地目录中不可用，请刷新线路或选择其他线路。'}else{'请刷新线路并选择要使用的线路。'}
    }
    if ($requested -and -not $requested.IsSelectable) {
        $catalogError=if($requested.Summary){$requested.Summary}else{'上次选择的线路不可用，请刷新线路或选择其他线路。'}
    }
    $version=if($view.version -match '^[0-9][A-Za-z0-9._+-]*$'){[string]$view.version}else{''}
    [pscustomobject]@{
        Candidates=$rows;SelectedId=$selected;Source=$source;RegionId=$regionId;ClashId=$clashId
        Version=$version;HasSavedCatalog=($rows.Count -gt 1);CatalogError=$catalogError
        RequiresSelection=(-not $requested.IsSelectable)
    }
}

function Start-PortableNativeCodex {
    param([string]$ProfileDir,[switch]$Start)
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $instance=Get-CodexAssistantInstances | Where-Object ProfileDir -eq $profile
    if(-not $instance){throw '请先在雪花助手中登记这个实例。'}
    if($instance.Id -notin @('codex','codex1')){
        $profile=Get-CodexAssistantSafeProfilePath $profile
        if(-not (Get-Codex1InstanceLayout -ProfileDir $profile).Ready){throw '此实例的独立资料目录未就绪。'}
    }
    $settings=Get-PortableSettings
    $plan=Get-CodexLaunchPlan -ProfileDir $profile -Basic
    $layout=Get-Codex1InstanceLayout -ProfileDir $profile -DesktopPackage $plan.Package
    if(-not ($Start -and $layout.ConfigSync)){Assert-CodexInstanceStorage -ProfileDir $profile}
    $lease=$null;$held=$false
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
            $pairs=@(@('CODEX_CLI_PATH',$plan.Runtime.LaunchCli),@('CODEX_SQLITE_HOME',$profile),@('CODEX_ASSISTANT_REAL_CLI',$cli),@('CODEX_ASSISTANT_ROOT',$PSScriptRoot),@('CODEX_ASSISTANT_LAUNCH_MODE','portable'),@('CODEX_TIMEZONE',''),@('TZ',''),@('CODEX_CAPACITY_RETRY',''),@('CODEX_ASSISTANT_RETRY_URL',''),@('CODEX_NODE_REPL_PATH',''))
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
            if($Start){Start-CodexInstanceTaskbar -Layout $layout -ProcessId $reply.pid}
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
            $background=-not (Test-Codex1VisibleMainWindow ([pscustomobject]@{ProcessId=$native.Pid}))
            $activity=if($background){'后台运行'}else{'运行中'}
            return [pscustomobject]@{
                ProfileDir=$ProfileDir; Status='portable'; Kind='Success'; RootCount=1; Running=$true; BackgroundOnly=$background
                Title="$activity · $InstanceName · 官方后台"
                Detail=$(if($native.CustomProxy){'当前窗口使用本人配置的代理。'}else{'当前窗口沿用本机网络设置。'})
                Signature=('portable:'+$native.Pid+':'+$native.CustomProxy+':'+$background)
            }
        }
    } catch { }
    & $script:portableOriginalRunState -ProfileDir $ProfileDir -InstanceName $InstanceName -LifecycleCache $LifecycleCache
}
