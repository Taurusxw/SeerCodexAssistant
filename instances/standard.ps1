# Official Codex profile: keep its data and launch environment separate from Codex1.
if (-not (Get-Command Get-CodexInstalledVersion -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot '..\launcher-core.ps1')
}

function Get-CodexStandardLaunchTarget {
    param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex'))
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    if($profile -ine [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.codex')).TrimEnd('\')){throw '普通 Codex 入口仅使用 .codex 目录。'}
    $installed=Get-CodexInstalledVersion -AllowUnknownVersion
    $app=Get-CodexDesktopApplication -Package $installed.Package
    [pscustomobject]@{ProfileDir=$profile;Version=$installed.Version;Package=$installed.Package;AppId=$app.Id;Executable=$app.Executable}
}

function Get-CodexStandardEnvironmentKeys {
    @('CODEX_CLI_PATH','CODEX_NODE_REPL_PATH','CODEX_ELECTRON_USER_DATA_PATH','CODEX_SQLITE_HOME','CODEX_TIMEZONE','CODEX_CAPACITY_RETRY','TZ','HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','NODE_OPTIONS','NODE_REPL_UNTRUSTED_ENV_ALLOWLIST','NODE_REPL_NODE_PATH')+
        @([Environment]::GetEnvironmentVariables('Process').Keys|Where-Object {$_ -like 'CODEX_ASSISTANT_*'})
}

function Invoke-CodexStandardPackageRequest {
    param($Target,[switch]$ValidateOnly)
    $project=Split-Path -Parent $PSScriptRoot
    $helper=Get-CodexPackageHelper
    if(-not [IO.File]::Exists($helper)){throw 'Codex 应用包启动组件缺失。'}
    $owner=[IO.Path]::GetFullPath((Join-Path $project '.runtime\standard-launch'))
    $root=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($root)
    $receiptPath=Join-Path $root 'receipt.json'
    $nonce=[Guid]::NewGuid().ToString('N')
    $request=[ordered]@{
        family_name=$Target.Package.PackageFamilyName;app_id=$Target.AppId;executable=$Target.Executable
        args=@();env=@();codex_home=$Target.ProfileDir;app_user_data_dir=$null
        result_path=$receiptPath;nonce=$nonce;verify_only=[bool]$ValidateOnly
    }
    $saved=@{}
    try {
        # This runs in the action job. Restore user/machine defaults instead of inheriting Codex1's private overrides.
        foreach($key in @(Get-CodexStandardEnvironmentKeys|Select-Object -Unique)){
            $saved[$key]=[Environment]::GetEnvironmentVariable($key,'Process')
            $value=[Environment]::GetEnvironmentVariable($key,'User')
            if($null -eq $value){$value=[Environment]::GetEnvironmentVariable($key,'Machine')}
            [Environment]::SetEnvironmentVariable($key,$value,'Process')
        }
        $reply=Invoke-CodexPackageRequest -Request $request -Helper $helper
        $expected=if($ValidateOnly){'validated'}else{'spawned'}
        if($reply.status -eq 'entry_stale'){
            $failure=[InvalidOperationException]::new('Codex 安装入口在启动期间已变化，请刷新后重试。')
            $failure.Data['CodexEntryStale']=$true
            throw $failure
        }
        if($reply.status -ne $expected){throw '普通 Codex 官方入口校验或启动未完成。'}
        [pscustomobject]@{Status=$(if($ValidateOnly){'validated'}else{'opened'});Kind='standard';ProfileDir=$Target.ProfileDir;Version=$Target.Version;Pid=$reply.pid}
    } finally {
        foreach($key in $saved.Keys){[Environment]::SetEnvironmentVariable($key,$saved[$key],'Process')}
        if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($root)) -ine $owner){throw '普通启动临时目录超出范围。'}
        foreach($file in @($receiptPath,[IO.Path]::ChangeExtension($receiptPath,'pending'))){if([IO.File]::Exists($file)){[IO.File]::Delete($file)}}
        if([IO.Directory]::Exists($root)){[IO.Directory]::Delete($root)}
    }
}

function Start-CodexStandardInstance {
    param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex'),[switch]$ValidateOnly)
    for($attempt=0;$attempt -lt 2;$attempt++){
        $target=Get-CodexStandardLaunchTarget -ProfileDir $ProfileDir
        try{return (Invoke-CodexStandardPackageRequest -Target $target -ValidateOnly:$ValidateOnly)}
        catch{if($attempt -or -not $_.Exception.Data['CodexEntryStale']){throw}}
    }
}

function Test-CodexStandardInstance {
    param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex'))
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    if($profile -ine [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.codex')).TrimEnd('\')){throw '普通 Codex 检查仅使用 .codex 目录。'}
    $results=New-Object 'System.Collections.Generic.List[object]'
    try {
        $target=Start-CodexStandardInstance -ProfileDir $profile -ValidateOnly
        $results.Add([pscustomobject]@{Name='官方启动入口';State='ok';Message=('应用包与启动入口有效，Codex '+$target.Version+'。')})
    } catch {$results.Add([pscustomobject]@{Name='官方启动入口';State='attention';Message=$_.Exception.Message})}
    $exists=[IO.Directory]::Exists($profile)
    $results.Add([pscustomobject]@{Name='账号与聊天资料';State=$(if($exists){'ok'}else{'attention'});Message=$(if($exists){$profile}else{'资料目录尚未建立，请先打开普通 Codex。'})})
    try {
        $status=Get-Codex1LifecycleStatus -ProfileDir $profile
        $message=if($status.BackgroundOnly){'普通 Codex 窗口已关闭，后台仍在运行。'}elseif($status.Running){'普通 Codex 正在运行。'}else{'普通 Codex 当前未运行。'}
        $results.Add([pscustomobject]@{Name='实例运行状态';State='ok';Message=$message})
    } catch {$results.Add([pscustomobject]@{Name='实例运行状态';State='attention';Message=$_.Exception.Message})}
    $results.Add([pscustomobject]@{Name='启动环境';State='ok';Message='沿用官方应用与普通资料目录，线路和时区由原环境管理。'})
    $pending=@($results|Where-Object State -ne 'ok').Count
    [pscustomobject]@{Status=$(if($pending){'attention'}else{'completed'});FixedCount=0;PendingCount=$pending;Results=$results.ToArray();ReportDirectory=$null}
}
