. (Join-Path (Split-Path -Parent $PSScriptRoot) 'adapter\sandbox-runtime.ps1')
# Select the backend before opening a window. Optional components never own
# the profile, proxy, package-integrity checks or the launch transaction.
function Remove-CodexDotenvProxyAssignments {
    param([AllowEmptyString()][string]$Text)
    $proxyKey = '^[^\S\r\n]*(?:export[^\S\r\n]+)?(?i:HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY)[^\S\r\n]*='
    if (-not [regex]::IsMatch($Text, '(?m)' + $proxyKey)) { return $Text }

    # Keep each quoted value in one record, even when it contains line breaks.
    $records = @'
(?x)\G
(?:
    [^\S\r\n]* \# [^\r\n]*
  | (?>
        [^"'\\\#\r\n]
      | \\ [^\r\n]?
      | " (?:[^"\\]|\\[\s\S])* "
      | ' (?:[^'\\]|\\[\s\S])* '
      | (?<![^\S\r\n]) \#
    )* (?:\#[^\r\n]*)?
)
(?:\r?\n|\z)
'@
    $filtered = New-Object Text.StringBuilder
    $end = 0
    foreach ($record in [regex]::Matches($Text, $records)) {
        $end = $record.Index + $record.Length
        if ($record.Value -cnotmatch $proxyKey) { [void]$filtered.Append($record.Value) }
    }
    if ($end -ne $Text.Length) { throw '无法识别 .env 中的跨行变量，请核对引号后再启动。' }
    $filtered.ToString()
}

function Clear-CodexLaunchProxyOverrides {
    param([string]$ProfileDir, [switch]$Basic)
    $path=Join-Path $ProfileDir '.env'
    if(-not [IO.File]::Exists($path)){return}
    $before=[IO.File]::ReadAllText($path)
    $begin='# BEGIN CodexNetworkProxyHotpatch'
    $end='# END CodexNetworkProxyHotpatch'
    $after=$before
    if($before.Contains($begin) -or $before.Contains($end)){
        $pattern='(?ms)^'+[regex]::Escape($begin)+'\r?\n(?<body>.*?)^'+[regex]::Escape($end)+'(?:\r?\n|\z)'
        $after=[regex]::Replace($before,$pattern,[Text.RegularExpressions.MatchEvaluator]{
            param($match)
            Remove-CodexDotenvProxyAssignments -Text $match.Groups['body'].Value
        })
        if($after.Contains($begin) -or $after.Contains($end)){throw '.env 中的旧代理修复标记不完整，请核对该配置。'}
    }
    # The official backend applies .env after inheriting the launch environment.
    if($Basic){$after=Remove-CodexDotenvProxyAssignments -Text $after}
    if($after -ceq $before){return}
    if((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){
        throw '实例的 .env 指向链接，无法安全清理代理覆盖项。'
    }
    $backupRoot=Join-Path $ProfileDir 'assistant-instance\launch-backups'
    [void][IO.Directory]::CreateDirectory($backupRoot)
    $backup=Join-Path $backupRoot ('dotenv-before-launch-proxy-'+[Guid]::NewGuid().ToString('N')+'.bak')
    $temporary=$path+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
    try {
        [IO.File]::WriteAllText($temporary,$after,(New-Object Text.UTF8Encoding($false)))
        if([IO.File]::ReadAllText($path) -cne $before){throw '.env 在启动期间发生变化，请重新启动。'}
        [IO.File]::Replace($temporary,$path,$backup)
    } finally {
        if([IO.File]::Exists($temporary)){Remove-Item -LiteralPath $temporary -Force}
    }
    [pscustomobject]@{Status='removed';BackupPath=$backup}
}

function Get-CodexAdapterSeedRoots {
    Join-Path $env:USERPROFILE '.codex\adapters'
    Join-Path $env:USERPROFILE '.codex1\adapters'
    if(Get-Command Get-CodexAssistantRegisteredInstances -ErrorAction SilentlyContinue){
        Get-CodexAssistantRegisteredInstances | ForEach-Object { Join-Path $_.ProfileDir 'adapters' }
    }
}

function Get-CodexLaunchRuntime {
    param([string]$ProfileDir,[string]$Version,[string]$TimeZone,[string]$BundledCli,
          [switch]$Basic,[switch]$AllowBuild,[switch]$PrepareRequiredSandbox,[string]$EnvironmentId,[int]$ProxyPort)
    $project=Split-Path -Parent $PSScriptRoot
    $isPrimary=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\') -ieq (Join-Path $env:USERPROFILE '.codex')
    # An empty override lets Desktop select its packaged Core, including after updates.
    # Keep the bundled path separately to verify the app-server that actually starts.
    $fallback=[pscustomobject]@{Mode='basic';CliPath=$BundledCli;LaunchCli=$(if($isPrimary){''}else{$BundledCli});NodeRepl='';AdapterStatus='official';Reason='';SandboxNamespace=''}
    $ownership=Get-CodexSandboxOwnership
    $secondary=$ownership -and [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\') -ine $ownership.ProfileDir
    if(($Basic -or ($script:CodexAssistantPortableRoot -and -not $AllowBuild)) -and -not $secondary){return $fallback}
    if ($script:CodexAssistantPortableRoot -and $secondary) {
        throw "本机 Windows 沙盒已绑定 $($ownership.ProfileDir)。此实例需要独立沙盒后台，请使用已适配的本机版，或选择绑定的实例。"
    }
    $builder=Join-Path $project 'adapter\build-adapter.ps1'
    $arguments=@{SeedCacheRoots=@(Get-CodexAdapterSeedRoots);Version=$Version;TimeZone=$TimeZone;CacheRoot=(Join-Path $ProfileDir 'adapters');SourceRoot=(Join-Path $project 'upstream');CacheOnly=($Basic -or -not $AllowBuild)}
    $adapter=$null
    if($ownership){
        $arguments.SandboxProfileDir=$ProfileDir
        if($secondary -and $PrepareRequiredSandbox -and -not $Basic){$arguments.ReplaceInvalidCache=$true}
        $prepared=$false
        while($true){
            try {
                if(-not $Version){throw '无法识别当前 Codex 版本，独立沙盒后台尚未就绪。'}
                $adapter=& $builder @arguments
                if($LASTEXITCODE -ne 0 -or -not $adapter.CliPath -or -not $adapter.SandboxNamespace){
                    throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('独立沙盒后台未通过校验。'),'CodexAdapterCacheMiss',[Management.Automation.ErrorCategory]::InvalidData,$ProfileDir)
                }
                break
            } catch {
                if($Basic -and $secondary){
                    # Let the packaged Core enforce the sandbox policy for this profile.
                    $fallback.LaunchCli=''
                    $fallback.Reason='使用官方后台。Windows 高权限沙盒目前登记在另一个实例。'
                    return $fallback
                }
                $code=$_.FullyQualifiedErrorId.Split(',')[0]
                if($PrepareRequiredSandbox -and $secondary -and -not $prepared -and $code -in @('CodexAdapterCacheMiss','CodexAdapterCacheBusy')){
                    $prepared=$true
                    $name=(Split-Path -Leaf $ProfileDir).TrimStart('.')
                    if($name -ieq 'codex1'){$name='Codex1'}
                    Write-Progress -Id 11 -Activity '启动环境' -Status "正在准备 $name 的独立沙盒，完成后将自动启动。" -PercentComplete -1
                    try {
                        . (Join-Path $project 'repair\launch-adapter.ps1')
                        $repairRoute=if(-not $ProxyPort){$EnvironmentId}
                        $null=Repair-Codex1RequiredLaunchAdapter -ProfileDir $ProfileDir -Version $Version -TimeZone $TimeZone -EnvironmentId $repairRoute -Port $ProxyPort
                    } catch {
                        throw ('当前版本的独立沙盒后台未就绪。自动修复失败：'+$_.Exception.Message)
                    } finally {Write-Progress -Id 11 -Activity '启动环境' -Completed}
                    continue
                }
                if($secondary -or $AllowBuild){
                    if($_.FullyQualifiedErrorId -like 'CodexAdapterCacheBusy*'){
                        throw '当前版本的独立沙盒后台正在准备，完成后请再启动此实例。'
                    }
                    throw ('当前版本的独立沙盒后台未就绪。请进入“修复”页，点击“检查并修复”以准备此实例所需的后台。'+$_.Exception.Message)
                }
                $fallback.Reason=$_.Exception.Message
                return $fallback
            }
        }
        if($secondary -or -not $isPrimary){
            $fallback.CliPath=$adapter.CliPath
            $fallback.LaunchCli=$adapter.CliPath
            $fallback.AdapterStatus='sandbox-compatible'
            $fallback.SandboxNamespace=$adapter.SandboxNamespace
        }
        if($Basic -or ($script:CodexAssistantPortableRoot -and -not $AllowBuild)){return $fallback}
    }
    try {
        if(-not $Version){throw '无法识别官方 CLI 版本，当前使用安装包自带的后端。'}
        $node=Join-Path $project 'standalone-helper\target\release\node-runtime-v4\codex-node-repl-zone.exe'
        $retry=Join-Path $project 'standalone-helper\target\release\relay-runtime-v2\codex-overload-backend.exe'
        foreach($path in @($node,$retry,$builder,(Join-Path (Split-Path $node) 'node-repl-proxy.cjs'),
            (Join-Path $project 'third_party\codex-overload-fix\relay\relay.py'))){
            if(-not [IO.File]::Exists($path)){throw ('增强组件缺失：'+[IO.Path]::GetFileName($path))}
        }
        foreach($dependency in @('undici','socks','socks-proxy-agent')){
            if(-not [IO.File]::Exists((Join-Path $project "standalone-helper\node_modules\$dependency\package.json"))){throw ('Node 代理组件缺失：'+$dependency)}
        }
        if(-not $adapter){$adapter=& $builder @arguments}
        if($LASTEXITCODE -ne 0 -or -not $adapter.CliPath){throw '增强组件准备未完成。'}
        foreach($name in @('codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe')){
            if(-not [IO.File]::Exists((Join-Path (Split-Path $adapter.CliPath) $name))){throw ('增强组件缺失：'+$name)}
        }
        [pscustomobject]@{Mode='enhanced';CliPath=$adapter.CliPath;LaunchCli=$retry;NodeRepl=$node;AdapterStatus=$adapter.Status;Reason='';SandboxNamespace=$adapter.SandboxNamespace}
    } catch {
        if($AllowBuild){throw}
        $fallback.Reason=$_.Exception.Message
        Write-Progress -Id 10 -Activity '启动环境' -Status '增强组件未就绪，使用基础后台启动' -PercentComplete 85
        $fallback
    }
}

function Get-CodexLaunchPlan {
    param([string]$ProfileDir,[string]$TimeZone,[switch]$Basic,[switch]$AllowBuild,$Package=(Get-CodexDesktopPackage),[switch]$PrepareRequiredSandbox,[string]$EnvironmentId,[int]$ProxyPort)
    for($attempt=0;$attempt -lt 2;$attempt++){
        $failure=$null
        try{
            $installed=Get-CodexInstalledVersion -Package $package -AllowUnknownVersion:(-not $AllowBuild)
            $application=Get-CodexDesktopApplication -Package $package
            $runtime=Get-CodexLaunchRuntime -ProfileDir $ProfileDir -Version $installed.Version -TimeZone $TimeZone -BundledCli $installed.CliPath -Basic:$Basic -AllowBuild:$AllowBuild -PrepareRequiredSandbox:$PrepareRequiredSandbox -EnvironmentId $EnvironmentId -ProxyPort $ProxyPort
        }catch{$failure=$_}
        $latest=Get-CodexDesktopPackage
        if($latest.PackageFullName -ceq $package.PackageFullName){
            if($failure){throw $failure}
            return [pscustomobject]@{Package=$package;Application=$application;Version=$installed.Version;Runtime=$runtime}
        }
        if($AllowBuild){break}
        $package=$latest
    }
    throw 'Codex 安装包仍在切换。请等更新完成后重新启动。'
}
