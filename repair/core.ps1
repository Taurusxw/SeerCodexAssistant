# Vendor modules are retained verbatim. Scope adapters below own all write decisions.
$script:Codex1RepairRoot = $PSScriptRoot
. (Join-Path $PSScriptRoot 'status.ps1')
. (Join-Path $PSScriptRoot 'shared-contract.ps1')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'instances\lifecycle.ps1')
. (Join-Path $PSScriptRoot 'sandbox-access.ps1')
. (Join-Path $PSScriptRoot 'sandbox-isolation.ps1')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'adapter\sandbox-runtime.ps1')
foreach ($name in @('repair-support.ps1','repair-history.ps1','repair-database.ps1','repair-health.ps1','repair-sandbox.ps1')) {
    . (Join-Path $PSScriptRoot ('vendor\' + $name))
}
# Keep the vendor's strict-mode setting local to its loader.
function Import-Codex1RuntimeRepair {
    . (Join-Path $script:Codex1RepairRoot 'vendor\runtime-cache.ps1')
    foreach ($name in @('Get-CodexDesktopRuntimeManifest','Test-CodexDesktopRuntimeFile')) {
        Set-Item -Path ('Function:script:' + $name) -Value (Get-Item ('Function:' + $name)).ScriptBlock
    }
}
Import-Codex1RuntimeRepair
. (Join-Path $PSScriptRoot 'runtime-cache.ps1')
$script:Codex1VendorLineageMetadata = ${function:Get-LineageMetadata}

function Add-RepairResult {
    param([string]$Name, [ValidateSet('ok','fixed','attention','failed','skipped')][string]$State, [string]$Message, [switch]$RequiredForLaunch)
    $item=[pscustomobject]@{ Name=$Name; State=$State; Message=$Message }
    if($RequiredForLaunch){$item | Add-Member -NotePropertyName RequiredForLaunch -NotePropertyValue $true}
    [void]$script:RepairResults.Add($item)
    $labels=@{ok='正常';fixed='已修复';attention='待处理';failed='失败';skipped='未执行'}
    Write-Information -MessageData ('[{0}] {1}：{2}' -f $labels[$State],$Name,$Message) -Tags 'CodexRepairLog' -InformationAction Continue
}

function Write-Codex1RepairProgress {
    param([int]$Step,[string]$Title)
    $phase="步骤 $Step/14 · $Title"
    Write-Progress -Id 20 -Activity '检查与修复' -Status $phase -PercentComplete ([int](100*($Step-1)/14))
    Write-Information -MessageData $phase -Tags 'CodexRepairLog' -InformationAction Continue
}

function Assert-Codex1RepairPath {
    param([string]$Path)
    $root = [IO.Path]::GetFullPath($script:Codex1RepairProfile).TrimEnd('\')
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($full -ine $root -and -not $full.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)) { throw '修复目标超出了当前实例资料目录。' }
    $cursor = $full
    while ($cursor) {
        $item = Get-Item -LiteralPath $cursor -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw ('修复目标是目录链接，已停止处理：'+$cursor) }
        $parent = [IO.Path]::GetDirectoryName($cursor)
        if ($parent -eq $cursor) { break }; $cursor=$parent
    }
}

function Backup-RepairFile {
    param([string]$Path)
    Assert-Codex1RepairPath $Path
    $destination = Join-Path $script:RepairRunRoot ([Guid]::NewGuid().ToString('N')+'-'+[IO.Path]::GetFileName($Path))
    Copy-Item -LiteralPath $Path -Destination $destination -ErrorAction Stop
    [void]$script:RepairBackups.Add([pscustomobject]@{Original=$Path;Backup=$destination})
    $destination
}

function Get-LineageMetadata {
    param([string]$Path)
    # Desktop stores some rollout paths with a Windows extended-length drive prefix.
    if($Path -match '^\\\\\?\\[A-Za-z]:\\'){$Path=$Path.Substring(4)}
    Assert-Codex1RepairPath $Path
    & $script:Codex1VendorLineageMetadata -Path $Path
}

function Get-RunningCodexDesktop {
    $state = Get-Codex1RepairLifecycleStatus -ProfileDir $script:Codex1RepairProfile
    if ($state.Running -or $state.WriteBlocked) { [pscustomobject]@{ Name='当前实例'; ProcessCount=$state.ProcessCount } }
}

function Repair-NodeReplPaths {
    param([string]$ConfigRoot, $Runtime, [bool]$AllowWrite)
    $path=Join-Path $ConfigRoot 'config.toml'
    if (-not [IO.File]::Exists($path)) { Add-RepairResult '用户配置' attention '未找到 config.toml，请通过原有启动入口检查配置。'; return }
    $before=[IO.File]::ReadAllText($path)
    if ([string]::IsNullOrWhiteSpace($before)) { Add-RepairResult '用户配置' attention '配置文件为空，请核对备份后恢复。'; return }
    if ($null -eq $Runtime) { Add-RepairResult '用户配置' ok '现有配置已保留。'; return }
    $after=$before
    foreach ($blockMatch in [regex]::Matches($before,'(?ms)^\[mcp_servers\.node_repl(?:\.env)?\][^\r\n]*\r?\n.*?(?=^\[|\z)')) {
        $block=$blockMatch.Value
        foreach ($escaped in @($false,$true)) {
            $plain=if($escaped){$block.Replace('\\','\')}else{$block}
            if ($null -ne $Runtime.NodeRuntime) {
                $nodeRoot=Split-Path -Parent (Split-Path -Parent $Runtime.NodeRuntime.Path)
                foreach($match in [regex]::Matches($plain,'(?i)[A-Z]:\\[^"''\r\n;]*?\\OpenAI\\Codex\\runtimes\\cua_node\\[0-9a-f]{16}')) {
                    if (-not (Test-Path -LiteralPath $match.Value -PathType Container)) {
                        $old=if($escaped){$match.Value.Replace('\','\\')}else{$match.Value}
                        $new=if($escaped){$nodeRoot.Replace('\','\\')}else{$nodeRoot}
                        $block=$block.Replace($old,$new)
                    }
                }
            }
        }
        $cli=[regex]::Match($block,'(?m)^(CODEX_CLI_PATH\s*=\s*)(?<value>"[^"\r\n]*"|''[^''\r\n]*'')')
        if ($cli.Success) {
            $raw=$cli.Groups['value'].Value
            $old=if($raw.StartsWith('"')){$raw|ConvertFrom-Json}else{$raw.Substring(1,$raw.Length-2)}
            if ($old -match '(?i)\\OpenAI\\Codex\\bin\\[0-9a-f]{16}\\codex\.exe$' -and -not (Test-Path -LiteralPath $old -PathType Leaf)) {
                $new=if($raw.StartsWith('"')){'"'+$Runtime.Path.Replace('\','\\')+'"'}else{"'"+$Runtime.Path+"'"}
                $block=$block.Replace($cli.Value,$cli.Groups[1].Value+$new)
            }
        }
        $after=$after.Replace($blockMatch.Value,$block)
    }
    if ($after -ceq $before) { Add-RepairResult '用户配置' ok '现有时区、代理和有效运行路径已保留。'; return }
    if (-not $AllowWrite) { Add-RepairResult '用户配置' attention '旧运行路径需要修复，请先关闭当前实例。'; return }
    Write-RepairText -Path $path -Text $after -ExpectedText $before
    Add-RepairResult '用户配置' fixed '已将失效的旧运行路径更新到实例专用运行目录，原配置已备份。'
}

function Repair-CodexNativeProxy {
    param([string]$ConfigRoot,[bool]$AllowWrite)
    $path=Join-Path $ConfigRoot 'codex1-runtime.json'
    if(-not (Test-Path -LiteralPath $path -PathType Leaf)){Add-RepairResult '原生请求代理' skipped '未执行，尚无本实例的启动运行配置。';return}
    try{
        $config=Get-Content -LiteralPath $path -Raw -Encoding UTF8|ConvertFrom-Json -ErrorAction Stop
        if($config.schema_version -ne 1 -or $config.timezone -notmatch '^[A-Za-z0-9._+-]+(?:/[A-Za-z0-9._+-]+)*$'){throw 'invalid'}
        if($config.PSObject.Properties['launch_mode'] -and $config.launch_mode -cnotin @('basic','enhanced')){throw 'invalid'}
        if(-not $config.http_proxy -or $config.http_proxy -cne $config.https_proxy -or $config.http_proxy -cne $config.all_proxy){throw 'invalid'}
        $proxy=$null
        if(-not [Uri]::TryCreate([string]$config.http_proxy,[UriKind]::Absolute,[ref]$proxy)){throw 'invalid'}
        $schemes=@('socks5','socks5h')
        if($config.launch_mode -ceq 'basic'){$schemes+='http'}
        if($proxy.Scheme -notin $schemes -or -not $proxy.IsLoopback -or $proxy.Host -notin @('localhost','127.0.0.1','[::1]','::1') -or $proxy.Port -lt 1 -or $proxy.Port -gt 65535 -or $proxy.UserInfo -or $proxy.Query -or $proxy.Fragment -or $proxy.AbsolutePath -notin @('','/') -or $proxy.OriginalString -notmatch ':[0-9]+/?$'){throw 'invalid'}
        $protocol=if($proxy.Scheme -eq 'http'){'HTTP'}else{'SOCKS'}
        Add-RepairResult '原生请求代理' ok ("本实例运行配置的时区格式和本地 $protocol 代理地址有效。")
    }catch{Add-RepairResult '原生请求代理' attention '本实例的启动运行配置无效，下次选择线路启动时将重新生成。'}
}

function Get-Codex1RepairProjectRoot {
    Split-Path -Parent $script:Codex1RepairRoot
}

function Repair-Codex1ActiveAdapter {
    param([string]$ConfigRoot,[bool]$AllowWrite=$true,[switch]$BuildAdapter,$Package,[string]$EnvironmentId)
    $required=$false
    $lease=$null
    try{
        $ownership=Get-CodexSandboxOwnership
        $profile=[IO.Path]::GetFullPath($ConfigRoot).TrimEnd('\')
        $required=[bool]($ownership -and $profile -ine $ownership.ProfileDir)
        if($script:CodexAssistantPortableRoot){
            if($required){
                Add-RepairResult '实际时区后台' attention 'Windows 沙盒已绑定到另一实例。请使用支持独立沙盒的本机版，或选择已绑定的实例。' -RequiredForLaunch
            }else{
                if(-not $Package){$Package=Get-CodexDesktopPackage}
                if(-not (Get-CodexDesktopBundledCliPath -Package $Package)){throw '当前安装包缺少可用的官方后端。'}
                Add-RepairResult '实际时区后台' skipped '便携版使用官方后端。'
                Add-RepairResult '官方后端' ok '已找到当前安装包的官方后端。'
            }
            return
        }
        $prepare=$AllowWrite -and $BuildAdapter
        $optionalMessage='保底模式使用安装包自带的官方后台。'
        $cache=Join-Path $profile 'adapters'
        Assert-Codex1RepairPath $cache
        if(-not ($required -or $prepare) -and -not [IO.Directory]::Exists($cache)){
            Add-RepairResult '实际时区后台' skipped $optionalMessage
            return
        }
        $sandboxProfile=if($ownership){$profile}else{''}
        $project=Get-Codex1RepairProjectRoot
        if($Package){$installed=Get-CodexInstalledVersion -Package $Package}else{$installed=Get-CodexInstalledVersion}
        $version=[string]$installed.Version
        if($version -notmatch '^[A-Za-z0-9._+-]+$'){throw '当前 Codex 版本号无效，无法准备后台。'}
        $builder=Join-Path $project 'adapter\build-adapter.ps1'
        $patch=Join-Path $project 'adapter\timezone-adapter.patch'
        $source=Join-Path $project 'upstream'
        if(-not [IO.File]::Exists($patch)){throw '实际后台的时区补丁缺失，请恢复助手项目文件。'}
        $identity=Get-CodexAdapterBuildIdentity -Version $version -PatchPath $patch -SandboxProfileDir $sandboxProfile
        $keepKey=$identity.AdapterKey
        $adapterRoot=Join-Path $cache $keepKey
        Assert-Codex1RepairPath $adapterRoot
        if($AllowWrite){
            . (Join-Path $project 'adapter\cache-retention.ps1')
            $lease=Enter-AdapterCacheLease -CacheRoot $cache
        }
        $status='cached'
        if(-not (Test-Codex1ActiveAdapterCache -AdapterRoot $adapterRoot -Version $version -Identity $identity)){
            if(-not $prepare){
                if($required){
                    Add-RepairResult 'Windows 沙盒' attention '保底模式使用官方后台。当前高权限沙盒登记在另一个实例，本实例没有匹配版本的独立沙盒。'
                }else{
                    Add-RepairResult '实际时区后台' skipped $optionalMessage
                }
                return
            }
            if(-not [IO.File]::Exists($builder)){throw '实际后台的构建脚本缺失，请恢复助手项目文件。'}
            if($installed.Package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $installed.Package.PackageFullName){
                throw '开始准备后台前 Codex 切换了安装包，请对当前版本重新检查。'
            }
            $status=Repair-Codex1AdapterFiles -AdapterRoot $adapterRoot -Version $version -Builder $builder -SourceRoot $source -SandboxProfileDir $sandboxProfile -Identity $identity -RequiredForLaunch:$required -EnvironmentId $EnvironmentId
        }
        if($installed.Package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $installed.Package.PackageFullName){
            Add-RepairResult '实际时区后台' attention '修复期间 Codex 切换了安装包，请对当前版本重新检查。' -RequiredForLaunch:$required
            if($AllowWrite){Add-RepairResult '增强后台缓存清理' skipped 'Codex 已切换安装包，本次保留各版本缓存。'}
            return
        }
        $message=if($required){
            switch($status){
                'built' {'已构建当前版本所需的独立沙盒后台，并通过完整性校验。'}
                'seeded' {'已复用通过校验且匹配当前实例和版本的独立沙盒后台。'}
                'cached' {'当前版本所需的独立沙盒后台已通过完整性校验。'}
            }
        }else{
            switch($status){
                'built' {'已重建实际启动使用的 CLI 和辅助程序，并通过完整性校验。'}
                'seeded' {'已复用通过校验且匹配当前实例和版本的增强后台。'}
                'cached' {'当前版本的增强后台已通过完整性校验。'}
            }
        }
        Add-RepairResult '实际时区后台' $(if($status -eq 'cached'){'ok'}else{'fixed'}) $message -RequiredForLaunch:($required -and $BuildAdapter)
        if(-not $AllowWrite){return}
        if($required -and -not $BuildAdapter){
            return [pscustomobject]@{CliPath=(Join-Path $adapterRoot 'bin\codex.exe');SandboxNamespace=$identity.SandboxNamespace}
        }
        try{
            Write-Progress -Id 10 -ParentId 20 -Activity '增强后台缓存' -Status '清理旧版本和失败产物' -PercentComplete -1
            $cleanup=Invoke-AdapterCacheRetention -CacheRoot $cache -KeepKey $keepKey
            if($cleanup){
                $state=if($cleanup.Deferred.Count){'attention'}else{'fixed'}
                $message="已清理 $($cleanup.Removed.Count) 项，保留 $($cleanup.Deferred.Count) 项。清理记录 $($cleanup.ResultPath)"
                Add-RepairResult '增强后台缓存清理' $state $message
            }else{
                Add-RepairResult '增强后台缓存清理' ok '没有需要清理的旧缓存。'
            }
        }catch{Add-RepairResult '增强后台缓存清理' attention $_.Exception.Message}
        if($required){
            [pscustomobject]@{CliPath=(Join-Path $adapterRoot 'bin\codex.exe');SandboxNamespace=$identity.SandboxNamespace}
        }
    }catch{
        Add-RepairResult '实际时区后台' attention $_.Exception.Message -RequiredForLaunch:$required
    }finally{
        if($lease){$lease.ReleaseMutex();$lease.Dispose()}
    }
}

function Repair-Codex1AdapterFiles {
    param([string]$AdapterRoot,[string]$Version,[string]$Builder,[string]$SourceRoot,[string]$SandboxProfileDir,$Identity,[switch]$RequiredForLaunch,[string]$EnvironmentId)
    $cache=Split-Path -Parent $AdapterRoot
    $builderArgs=@{Version=$Version;TimeZone='UTC';CacheRoot=$cache;SourceRoot=$SourceRoot}
    if($SandboxProfileDir){$builderArgs.SandboxProfileDir=$SandboxProfileDir}
    $reuse=$null
    try {
        $reuse=& $Builder @builderArgs -CacheOnly -SeedCacheRoots @(Get-CodexAdapterSeedRoots) -ReplaceInvalidCache
    } catch [Management.Automation.ItemNotFoundException] {}
    if($reuse){
        if($reuse.Status -notin @('cached','seeded')){throw '后台缓存检查返回了无法识别的结果。'}
        if(Test-Codex1ActiveAdapterCache -AdapterRoot $AdapterRoot -Version $Version -Identity $Identity){return [string]$reuse.Status}
    }
    if(-not (Test-Path -LiteralPath $SourceRoot -PathType Container)){throw '实际后台的本地源码缺失，请恢复助手项目文件。'}
    if(@(Get-AdapterRetentionConsumers @($AdapterRoot)).Count){throw '当前增强后台正在被进程使用，已保留原缓存。'}
    Assert-Codex1RepairPath (Join-Path $AdapterRoot 'build.log')
    $checkout=Join-Path $cache ('sources\rust-v'+(Split-Path -Leaf $AdapterRoot))
    foreach($tree in @($checkout,(Join-Path $cache 'v8'))){
        Assert-Codex1RepairPath $tree
        if(-not [IO.Directory]::Exists($tree)){continue}
        foreach($link in @(Get-ChildItem -LiteralPath $tree -Recurse -Force -Attributes ReparsePoint)){
            if($tree -eq $checkout -and -not $link.PSIsContainer){continue}
            Assert-Codex1RepairPath $link.FullName
        }
    }
    $originals=New-Object 'System.Collections.Generic.List[object]'
    foreach($relative in @('adapter.json','bin\codex.exe','bin\codex-code-mode-host.exe','bin\codex-windows-sandbox-setup.exe','bin\codex-command-runner.exe')){
        $path=Join-Path $adapterRoot $relative
        Assert-Codex1RepairPath $path
        $exists=Test-Path -LiteralPath $path -PathType Leaf
        $backup=if($exists){Backup-RepairFile $path}else{$null}
        [void]$originals.Add([pscustomobject]@{Path=$path;Existed=$exists;Backup=$backup})
    }
    # Force replaces the invalid cache and runs the builder's existing smoke tests.
    # UTC belongs only to the local smoke test; the user's runtime configuration is untouched.
    try{
        if($RequiredForLaunch){Write-Information '正在编译当前版本启动所需的独立沙盒后台。' -Tags 'CodexRepairLog' -InformationAction Continue}
        $result=Invoke-CodexBuildWithProxy -EnvironmentId $EnvironmentId -RouteProfileDir (Split-Path -Parent $cache) -Action {
            & $Builder @builderArgs -Force
        }
        if($null -eq $result -or $result.Status -ne 'built'){throw '实际时区后台重建未通过，请查看构建日志。'}
        if(-not (Test-Codex1ActiveAdapterCache -AdapterRoot $AdapterRoot -Version $Version -Identity $Identity)){throw '重建的后台未通过完整性校验。'}
    }catch{
        $failure=$_.Exception.Message
        $restoreFailures=New-Object 'System.Collections.Generic.List[string]'
        foreach($original in $originals){
            try{
                Assert-Codex1RepairPath $original.Path
                if($original.Existed){Copy-Item -LiteralPath $original.Backup -Destination $original.Path -Force -ErrorAction Stop}
                elseif(Test-Path -LiteralPath $original.Path -PathType Leaf){Remove-Item -LiteralPath $original.Path -Force -ErrorAction Stop}
            }catch{[void]$restoreFailures.Add([IO.Path]::GetFileName($original.Path))}
        }
        if($restoreFailures.Count){
            $manifestPath=Join-Path $adapterRoot 'adapter.json'
            Assert-Codex1RepairPath $manifestPath
            if(Test-Path -LiteralPath $manifestPath -PathType Leaf){Remove-Item -LiteralPath $manifestPath -Force -ErrorAction Stop}
            throw ('后台重建失败，部分原文件需要从本次备份恢复：'+($restoreFailures -join '、')+'。'+$failure)
        }
        throw ('后台重建未完成，原后台文件与清单已恢复。'+$failure)
    }
    return 'built'
}

function Test-Codex1ActiveAdapterCache {
    param([string]$AdapterRoot,[string]$Version,$Identity)
    try{
        $manifestPath=Join-Path $AdapterRoot 'adapter.json'
        Assert-Codex1RepairPath $manifestPath
        $manifest=Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8|ConvertFrom-Json
        if($identity.SandboxProfile -and ($manifest.sandbox_profile -ine $identity.SandboxProfile -or $manifest.sandbox_namespace -cne $identity.SandboxNamespace)){return $false}
        if($manifest.schema -ne 1 -or $manifest.version -ne $Version -or $manifest.version_line -ne ('codex-cli '+$Version) -or $manifest.timezone_support -ne 'CODEX_TIMEZONE' -or $manifest.patch_sha256 -ine $identity.PatchSha256){return $false}
        $programs=[ordered]@{cli_path='codex.exe';code_mode_host_path='codex-code-mode-host.exe';windows_sandbox_setup_path='codex-windows-sandbox-setup.exe';command_runner_path='codex-command-runner.exe'}
        foreach($field in $programs.Keys){
            $name=$programs[$field];$expected=Join-Path $AdapterRoot ('bin\'+$name)
            Assert-Codex1RepairPath $expected
            if([IO.Path]::GetFullPath([string]$manifest.$field) -ine [IO.Path]::GetFullPath($expected) -or $manifest.file_sha256.$name -notmatch '^[0-9A-Fa-f]{64}$' -or (Get-Item -LiteralPath $expected -ErrorAction Stop).Length -eq 0 -or (Get-FileHash -LiteralPath $expected -Algorithm SHA256).Hash -ine $manifest.file_sha256.$name){return $false}
        }
        return $true
    }catch{return $false}
}

function Test-Codex1Authentication {
    param([string]$ConfigRoot)
    $path=Join-Path $ConfigRoot 'auth.json'
    if(-not [IO.File]::Exists($path)){Add-RepairResult '登录信息' attention '未找到 auth.json。使用 Cockpit 账号时，可在“启动与运行”页应用账号。';return}
    try{
        $auth=[IO.File]::ReadAllText($path)|ConvertFrom-Json -ErrorAction Stop
        $key=$auth.PSObject.Properties['OPENAI_API_KEY'];$tokens=$auth.PSObject.Properties['tokens']
        $valid=($key -and $key.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($key.Value))
        if($tokens -and $tokens.Value){foreach($name in @('access_token','refresh_token')){$value=$tokens.Value.PSObject.Properties[$name];if($value -and $value.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($value.Value)){$valid=$true}}}
        if($valid){Add-RepairResult '登录信息' ok '登录文件可读取，包含账号凭据。'}
        else{Add-RepairResult '登录信息' attention '登录文件缺少账号凭据。使用 Cockpit 账号时，请在“启动与运行”页重新应用。'}
    }catch{Add-RepairResult '登录信息' attention '登录文件格式损坏。使用 Cockpit 账号时，请在“启动与运行”页重新应用。'}
}

function Test-Codex1ResourceUse {
    param([string]$ConfigRoot)
    $layout=Get-Codex1InstanceLayout -ProfileDir $ConfigRoot
    $tree=Get-Codex1LifecycleTree $layout @(Get-Codex1ProcessSnapshot)
    $bytes=0L;$nodes=0;$count=0
    foreach($record in $tree.Processes){
        $process=Get-Process -Id $record.ProcessId -ErrorAction SilentlyContinue
        if(-not $process -or -not (Test-Codex1ProcessIdentity $record (Get-Codex1ProcessIdentity ([pscustomobject]@{ProcessId=$process.Id;CreationDate=$process.StartTime})))){continue}
        $bytes+=$process.WorkingSet64;$count++
        if($process.ProcessName -in @('node','node_repl')){$nodes++}
    }
    Add-RepairResult '后台占用' $(if($bytes -ge 4GB -or $nodes -ge 30){'attention'}else{'ok'}) ('当前实例及子进程 {0} 个，工作集约 {1:N1} GB，Node 工具进程 {2} 个。' -f $count,($bytes/1GB),$nodes)
}

function Repair-Codex1SharedRuntime {
    param($Package)
    if(@(Get-CodexSharedRuntimeUsers).Count){throw '共享运行文件仍被 Codex 使用。退出占用这些文件的实例及其后台后重试。'}
    $contract=Get-Codex1SharedRuntimeContract -Package $Package
    $SourceDirectory=$contract.Resources
    $CliNames=$contract.CliNames
    if(@($CliNames | Where-Object {-not [IO.File]::Exists((Join-Path $SourceDirectory $_))}).Count){
        throw '当前安装包缺少共享运行文件清单中的组件。'
    }
    if($Package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $Package.PackageFullName){
        throw 'Codex 已切换安装包，请重新检查共享运行文件。'
    }
    $shared=Join-Path $env:LOCALAPPDATA 'OpenAI\Codex'
    $groups=@(@{Source=$SourceDirectory;Names=$CliNames;Root=(Join-Path $shared 'bin')})
    if(Test-Path -LiteralPath (Join-Path $SourceDirectory 'rg.exe')){$groups+=@{Source=$SourceDirectory;Names=@('rg.exe');Root=(Join-Path $shared 'bin')}}
    $node=Join-Path $SourceDirectory 'cua_node'
    if(Test-Path -LiteralPath (Join-Path $node 'manifest.json')){$groups+=@{Source=$node;Names=@('manifest.json','bin/node.exe','bin/node_repl.exe');Root=(Join-Path $shared 'runtimes\cua_node')}}
    foreach($group in $groups){
        $manifest=Get-CodexDesktopRuntimeManifest -SourceDirectory $group.Source -Names $group.Names
        $destination=Join-Path $group.Root $manifest.Hash
        $files=if($group.Source -eq $node){@(Get-ChildItem -LiteralPath $group.Source -Recurse -File -ErrorAction Stop)}else{@($group.Names|ForEach-Object {Get-Item -LiteralPath (Join-Path $group.Source $_) -ErrorAction Stop})}
        foreach($file in $files){
            $relative=$file.FullName.Substring($group.Source.TrimEnd('\').Length).TrimStart('\')
            $target=Join-Path $destination $relative
            $cursor=$target
            while($cursor){$item=Get-Item -LiteralPath $cursor -Force -ErrorAction SilentlyContinue;if($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw '共享运行目录包含链接，已停止修复。'};$cursor=[IO.Path]::GetDirectoryName($cursor)}
            if((Test-Path -LiteralPath $target -PathType Leaf) -and (Get-FileHash -LiteralPath $target).Hash -ine (Get-FileHash -LiteralPath $file.FullName).Hash){
                $backup=Join-Path $script:RepairRunRoot ([guid]::NewGuid().ToString('N')+'-'+$file.Name)
                Copy-Item -LiteralPath $target -Destination $backup -ErrorAction Stop
                [void]$script:RepairBackups.Add([pscustomobject]@{Original=$target;Backup=$backup})
            }
        }
    }
    if(@(Get-CodexSharedRuntimeUsers).Count){throw 'Codex 已开始使用共享运行文件，本次未替换文件。'}
    if($Package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $Package.PackageFullName){
        throw 'Codex 已切换安装包，请重新检查共享运行文件。'
    }
    $options=@{SourceDirectory=$SourceDirectory;DestinationRoot=(Join-Path $shared 'bin');CliNames=$CliNames;IncludeNode=(Test-Path -LiteralPath (Join-Path $node 'manifest.json'));IncludeRipgrep=(Test-Path -LiteralPath (Join-Path $SourceDirectory 'rg.exe'))}
    $result=& {
        # Keep vendor functions and strict mode local to the recursive shared writes.
        . (Join-Path $script:Codex1RepairRoot 'vendor\runtime-cache.ps1')
        Repair-CodexDesktopRuntimeCache @options
    }
    $count=$result.RepairedFiles
    if($result.NodeRuntime){$count+=$result.NodeRuntime.RepairedFiles};if($result.RipgrepRuntime){$count+=$result.RipgrepRuntime.RepairedFiles}
    Add-RepairResult '桌面共享运行文件' $(if($count){'fixed'}else{'ok'}) ("已校验桌面共用的 CLI、Node 和搜索组件，补齐 $count 个文件。")
}

function Invoke-Codex1ReadOnlyDatabaseCheck {
    param([string[]]$Paths,[scriptblock]$Action)
    $handles=[Collections.Generic.List[IO.FileStream]]::new()
    try{
        foreach($path in $Paths){
            Assert-Codex1RepairPath $path
            try{
                $file=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
            }catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException]{
                return 'missing'
            }
            $handles.Add($file)
            # A read-only SQLite connection can create WAL sidecars if a concurrent close removes them.
            # Keep the existing files open without sharing delete until the diagnostic finishes.
            $file.Position=18
            if($file.ReadByte() -eq 2 -or $file.ReadByte() -eq 2){
                foreach($suffix in @('-wal','-shm')){
                    $sidecar=$path+$suffix
                    Assert-Codex1RepairPath $sidecar
                    try{
                        $handles.Add([IO.File]::Open($sidecar,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite))
                    }catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException]{
                        return 'incompleteWal'
                    }
                }
            }
        }
        $null=& $Action
        return 'checked'
    }finally{
        foreach($handle in $handles){$handle.Dispose()}
    }
}

function Invoke-Codex1ReadOnlyChecks {
    param([string]$ConfigRoot,[switch]$Running,[string]$WriteBlockedReason)
    if($WriteBlockedReason){Add-RepairResult '运行状态' attention $WriteBlockedReason}
    elseif($Running){Add-RepairResult '运行状态' ok '当前实例运行中，本次仅检查。'}
    else{Add-RepairResult '运行状态' ok '当前实例已退出，继续按所选操作仅检查。'}
    $labels=@{adapter='实际时区后台';components='启动组件';config='用户配置';history='会话历史';projection='聊天分支缓存';proxy='原生请求代理';transport='会话长连接';models='模型可用性';auth='登录信息';resources='后台占用'}
    $logsDb=Join-Path $ConfigRoot 'logs_2.sqlite'
    $dbChecks=@{
        projection=@{Paths=@((Join-Path $ConfigRoot 'thread_history_1.sqlite'),(Join-Path $ConfigRoot 'state_5.sqlite'));Action={Repair-CodexProjection -ConfigRoot $ConfigRoot -AllowWrite $false};MissingState='ok';MissingMessage='当前版本没有此历史投影缓存。'}
        transport=@{Paths=@($logsDb);Action={Test-CodexRecentTransport -ConfigRoot $ConfigRoot};MissingState='attention';MissingMessage='未找到本地连接日志，本次未完成模型连接诊断。'}
        models=@{Paths=@($logsDb);Action={Test-CodexModelAvailability -ConfigRoot $ConfigRoot};MissingState='attention';MissingMessage='未找到本地连接日志，本次未完成容量、模型列表和 429 诊断。'}
    }
    foreach($operation in @('adapter','components','config','history','projection','proxy','transport','models','auth','resources')){
        try{
            if($dbChecks.ContainsKey($operation)){
                $check=$dbChecks[$operation]
                switch(Invoke-Codex1ReadOnlyDatabaseCheck -Paths $check.Paths -Action $check.Action){
                    missing {Add-RepairResult $labels[$operation] $check.MissingState $check.MissingMessage}
                    incompleteWal {Add-RepairResult $labels[$operation] skipped 'SQLite 的 WAL 辅助文件不齐，读取可能创建新文件。关闭实例后，可用“检查并修复”完成此项。'}
                }
                continue
            }
            switch($operation){
                adapter {Repair-Codex1ActiveAdapter -ConfigRoot $ConfigRoot -AllowWrite $false}
                components {Test-Codex1LaunchComponents}
                config {Repair-NodeReplPaths -ConfigRoot $ConfigRoot -Runtime $null -AllowWrite $false}
                history {$null=Repair-CodexHistory -ConfigRoot $ConfigRoot -AllowWrite $false}
                proxy {Repair-CodexNativeProxy -ConfigRoot $ConfigRoot -AllowWrite $false}
                auth {Test-Codex1Authentication -ConfigRoot $ConfigRoot}
                resources {Test-Codex1ResourceUse -ConfigRoot $ConfigRoot}
            }
        }catch{Add-RepairResult $labels[$operation] attention $_.Exception.Message}
    }
}

function Test-Codex1LaunchComponents {
    param([switch]$CheckEnhanced)
    $project=Get-Codex1RepairProjectRoot
    try{
        $helper=Get-CodexPackageHelper
        if(-not $helper -or -not (Test-Path -LiteralPath $helper -PathType Leaf)){throw '包启动助手缺失，请恢复助手项目文件。'}
        Add-RepairResult '包启动助手' ok '活动包启动助手已通过现有启用配置校验。'
    }catch{Add-RepairResult '包启动助手' attention $_.Exception.Message}
    if($script:CodexAssistantPortableRoot){return}
    $groups=@(
        @{Name='Node 时区包装器';Files=@('standalone-helper\target\release\node-runtime-v4\codex-node-repl-zone.exe','standalone-helper\target\release\node-runtime-v4\node-repl-proxy.cjs','standalone-helper\node_modules\undici\package.json','standalone-helper\node_modules\socks\package.json','standalone-helper\node_modules\socks-proxy-agent\package.json')},
        @{Name='请求中转组件';Files=@('standalone-helper\target\release\relay-runtime-v2\codex-overload-backend.exe','third_party\codex-overload-fix\relay\relay.py','strict-network\.venv\pyvenv.cfg')}
    )
    foreach($group in $groups){
        $missing=@($group.Files|Where-Object {-not (Test-Path -LiteralPath (Join-Path $project $_) -PathType Leaf)})
        if(-not $missing.Count){Add-RepairResult $group.Name ok '增强启动组件文件齐全。'}
        elseif($CheckEnhanced){Add-RepairResult $group.Name attention ('缺少增强启动组件：'+($missing -join '、')+'。请恢复助手项目文件。')}
        else{Add-RepairResult $group.Name skipped '基础启动无需此增强组件。'}
    }
}
function New-Codex1RepairSummary {
    param([string]$Status,[string]$ReportPath,[string]$ReportTextPath,[string]$ReportDirectory)
    [pscustomobject]@{
        Status=$Status
        ReadOnly=[bool]$script:Codex1RepairReadOnly
        FixedCount=@($script:RepairResults | Where-Object State -eq 'fixed').Count
        PendingCount=@($script:RepairResults | Where-Object {$_.State -in @('attention','failed')}).Count
        Results=@($script:RepairResults.ToArray()); ReportPath=$ReportPath; ReportTextPath=$ReportTextPath; ReportDirectory=$ReportDirectory
    }
}

function New-Codex1SandboxRepairStartInfo {
    param([string]$CliPath,[string]$ConfigRoot,[string]$WorkingDirectory)
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=$CliPath
    $info.Arguments='app-server --stdio -c sandbox_mode=workspace-write -c default_permissions=:workspace -c sandbox_workspace_write.network_access=false'
    $info.WorkingDirectory=$WorkingDirectory
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardInput=$true
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    $info.StandardOutputEncoding=New-Object Text.UTF8Encoding($false)
    $info.StandardErrorEncoding=New-Object Text.UTF8Encoding($false)
    $info.EnvironmentVariables['CODEX_HOME']=$ConfigRoot
    $info.EnvironmentVariables['CODEX_SQLITE_HOME']=$ConfigRoot
    $info.EnvironmentVariables.Remove('CODEX_WINDOWS_REGISTERED_CORE')
    return $info
}

# Override the vendor process boundary to keep sandbox setup inside this profile.
function Start-CodexSandboxRepairProcess {
    param([string]$CliPath,[string]$ConfigRoot,[string]$WorkingDirectory)
    $process=New-Object Diagnostics.Process
    $process.StartInfo=New-Codex1SandboxRepairStartInfo -CliPath $CliPath -ConfigRoot $ConfigRoot -WorkingDirectory $WorkingDirectory
    try {
        if(-not $process.Start()){throw '无法启动官方沙盒修复接口。'}
        return $process
    } catch {$process.Dispose();throw}
}

function Repair-CodexSandbox {
    param([string]$CliPath,[string]$ConfigRoot,[string]$StateRoot,[string]$RunRoot,$Adapter)
    $sandboxNamespace=''
    foreach($path in @($ConfigRoot,$StateRoot,$RunRoot)){Assert-Codex1RepairPath $path}
    $ownership=Get-CodexSandboxOwnership
    if($ownership -and $ConfigRoot -ine $ownership.ProfileDir){
        if(-not $Adapter -or -not $Adapter.SandboxNamespace){throw '高权限沙盒已登记在另一个实例，当前实例没有可单独初始化的沙盒。'}
        $CliPath=$Adapter.CliPath
        Assert-Codex1RepairPath $CliPath
        $sandboxNamespace=[string]$Adapter.SandboxNamespace
    }
    if(-not $CliPath -or -not [IO.File]::Exists($CliPath)){throw '未找到可用的 CLI，需先修复运行文件。'}
    Write-Information '正在核对 Windows 沙盒的持续维护权限。' -Tags 'CodexRepairLog' -InformationAction Continue
    $access=Repair-Codex1SandboxAccess -ConfigRoot $ConfigRoot
    $probeRoot=Join-Path $RunRoot 'sandbox-probe'
    Assert-Codex1RepairPath $probeRoot
    [void][IO.Directory]::CreateDirectory($probeRoot)
    $result=Invoke-CodexSandboxRepairSession -CliPath $CliPath -ConfigRoot $ConfigRoot -ProbeRoot $probeRoot
    if(-not $result.SetupCompleted -or -not $result.ReadWriteVerified -or ($sandboxNamespace -and $result.Mode -ne 'elevated')){throw '沙盒初始化或工作区读写验证未完成。'}
    if((Get-CodexSandboxBinOwnerSid (Join-Path $ConfigRoot '.sandbox-bin')) -ne 'S-1-5-18'){throw '官方初始化后，沙盒持续维护权限核对失败。'}
    $isolation=Test-Codex1SandboxIsolation -CliPath $CliPath -ConfigRoot $ConfigRoot -ProbeRoot $probeRoot -SandboxNamespace $sandboxNamespace
    if(-not $isolation.ReadOnlyVerified -or -not $isolation.LoopbackPolicyVerified){throw '沙盒只读限制或本机网络策略验证未完成。'}
    Add-RepairResult 'Windows 沙盒' fixed '沙盒初始化、文件读写、只读限制和本机网络策略检查通过。'
    [pscustomobject]@{MaintenanceOwnerSid=$access.OwnerSid;AclBackupPath=$access.BackupPath;Mode=$result.Mode;SetupCompleted=$result.SetupCompleted;ReadWriteVerified=$result.ReadWriteVerified;ReadOnlyVerified=$isolation.ReadOnlyVerified;NetworkIsolationVerified=$isolation.NetworkIsolationVerified;ProbeRoot=$probeRoot}
}

function Invoke-Codex1Repair {
    param(
        [string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),
        [string]$EnvironmentId, [switch]$SkipNetwork, [switch]$RepairSandbox, [switch]$RepairSharedRuntime,
        [ValidateNotNullOrEmpty()][string]$InstanceName='Codex实例',
        [switch]$BuildAdapter, [switch]$ReadOnly
    )
    $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
    $script:RepairBackups=New-Object 'System.Collections.Generic.List[object]'
    $script:Codex1RepairProfile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $script:RepairRunRoot=$null
    $script:Codex1RepairReadOnly=[bool]$ReadOnly
    $mutex=New-Object Threading.Mutex($false,(Get-CodexInstanceLockName -ProfileDir $script:Codex1RepairProfile))
    $held=$false; $fatal=$false; $runtime=$null; $reportPath=$null; $textPath=$null
    try {
    try {
        Write-Codex1RepairProgress 1 '核对运行状态与资料目录'
        try {$held=$mutex.WaitOne([TimeSpan]::FromSeconds(30))} catch [Threading.AbandonedMutexException] {$held=$true}
        if(-not $held){throw '当前实例正在启动、关闭或修复，请稍后重试。'}
        if(-not (Test-Path -LiteralPath $script:Codex1RepairProfile -PathType Container)){throw '当前实例资料目录不存在。'}
        Assert-Codex1RepairPath $script:Codex1RepairProfile
        $lifecycle=Get-Codex1RepairLifecycleStatus -ProfileDir $script:Codex1RepairProfile
        if($ReadOnly -or $lifecycle.Running -or $lifecycle.WriteBlocked){
            $script:Codex1RepairReadOnly=$true
            Invoke-Codex1ReadOnlyChecks -ConfigRoot $script:Codex1RepairProfile -Running:$lifecycle.Running -WriteBlockedReason $lifecycle.WriteBlockedReason
            $status=if(@($script:RepairResults|Where-Object State -eq 'attention').Count){'attention'}else{'completed'}
            return New-Codex1RepairSummary $status
        }
        if(-not (Get-Codex1InstanceLayout -ProfileDir $script:Codex1RepairProfile).Ready){throw '请先从助手启动一次当前实例，完成独立实例初始化后再修复。'}
        Assert-CodexInstanceStorage -ProfileDir $script:Codex1RepairProfile
        $owned=Join-Path $script:Codex1RepairProfile 'assistant-instance'
        # Vendor history checks traverse these trees. Cache owners guard their own targets.
        foreach($relative in @('assistant-instance','adapters','sessions','archived_sessions','backups_state','config.toml','.env','codex1-runtime.json','thread_history_1.sqlite','state_5.sqlite','logs_2.sqlite','.sandbox','.sandbox-bin')){
            $target=Join-Path $script:Codex1RepairProfile $relative
            Assert-Codex1RepairPath $target
            if($relative -notin @('assistant-instance','adapters') -and [IO.Directory]::Exists($target)){
                foreach($link in @(Get-ChildItem -LiteralPath $target -Recurse -Force -Attributes ReparsePoint)){
                    Assert-Codex1RepairPath $link.FullName
                }
            }
        }
        $script:RepairRunRoot=Join-Path $owned ('repair-reports\'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[Guid]::NewGuid().ToString('N'))
        Assert-Codex1RepairPath $script:RepairRunRoot
        [void][IO.Directory]::CreateDirectory($script:RepairRunRoot)
        Add-RepairResult '运行状态' ok '当前实例已关闭。'
        Write-Codex1RepairProgress 2 '校验官方备用组件'
        $package=$null
        try {
            $package=Get-CodexDesktopPackage
            $cli=Get-CodexDesktopBundledCliPath -Package $package
            if(-not $cli){throw '未识别到当前版本的官方运行文件。'}
            $resources=Join-Path $package.InstallLocation 'app\resources'
            $cliDirectory=Split-Path -Parent $cli
            $cliNames=@(
                [IO.Path]::GetFileName($cli)
                'codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe' |
                    Where-Object {[IO.File]::Exists((Join-Path $cliDirectory $_))}
            )
            $options=@{SourceDirectory=$cliDirectory;ResourceDirectory=$resources;DestinationRoot=(Join-Path $owned 'repair-runtime\bin');CliNames=$cliNames}
            if(Test-Path -LiteralPath (Join-Path $resources 'cua_node\manifest.json')){$options.IncludeNode=$true}
            if(Test-Path -LiteralPath (Join-Path $resources 'rg.exe')){$options.IncludeRipgrep=$true}
            $runtime=Repair-CodexDesktopRuntimeCache @options
            $count=$runtime.RepairedFiles
            if($runtime.NodeRuntime){$count+=$runtime.NodeRuntime.RepairedFiles}
            if($runtime.RipgrepRuntime){$count+=$runtime.RipgrepRuntime.RepairedFiles}
            Add-RepairResult '官方备用组件' $(if($count -gt 0){'fixed'}else{'ok'}) ('已校验实例专用运行目录，补齐 {0} 个文件。' -f $count)
            if($RepairSharedRuntime){
                try{
                    Repair-Codex1SharedRuntime -Package $package
                }catch{Add-RepairResult '桌面共享运行文件' attention $_.Exception.Message}
            }
        } catch {Add-RepairResult '官方备用组件' attention $_.Exception.Message}
        Write-Codex1RepairProgress 3 '检查启动后台与缓存'
        $adapter=Repair-Codex1ActiveAdapter -ConfigRoot $script:Codex1RepairProfile -BuildAdapter:$BuildAdapter -Package $package -EnvironmentId $EnvironmentId
        Write-Codex1RepairProgress 4 '检查启动组件'
        Test-Codex1LaunchComponents -CheckEnhanced:$BuildAdapter
        $step=4
        foreach($operation in @('config','history','projection','proxy','transport','models')){
            $step++
            Write-Codex1RepairProgress $step (@{config='检查用户配置';history='检查会话历史';projection='检查聊天分支缓存';proxy='检查原生请求代理';transport='检查会话长连接';models='检查模型可用性'}[$operation])
            try {
                switch($operation){
                    config {Repair-NodeReplPaths -ConfigRoot $script:Codex1RepairProfile -Runtime $runtime -AllowWrite $true}
                    history {$null=Repair-CodexHistory -ConfigRoot $script:Codex1RepairProfile -AllowWrite $true}
                    projection {$null=Repair-CodexProjection -ConfigRoot $script:Codex1RepairProfile -AllowWrite $true}
                    proxy {Repair-CodexNativeProxy -ConfigRoot $script:Codex1RepairProfile -AllowWrite $false}
                    transport {Test-CodexRecentTransport -ConfigRoot $script:Codex1RepairProfile}
                    models {Test-CodexModelAvailability -ConfigRoot $script:Codex1RepairProfile}
                }
            } catch {Add-RepairResult (@{config='用户配置';history='会话历史';projection='聊天分支缓存';proxy='原生请求代理';transport='会话长连接';models='模型可用性'}[$operation]) attention $_.Exception.Message}
        }
        Write-Codex1RepairProgress 11 '检查登录信息'
        Test-Codex1Authentication -ConfigRoot $script:Codex1RepairProfile
        try{Test-Codex1ResourceUse -ConfigRoot $script:Codex1RepairProfile}catch{Add-RepairResult '后台占用' attention $_.Exception.Message}
        Write-Codex1RepairProgress 12 '检查 Windows 沙盒选项'
        if($RepairSandbox){
            try {
                $state=Get-Codex1RepairLifecycleStatus -ProfileDir $script:Codex1RepairProfile
                if($state.WriteBlocked){throw $state.WriteBlockedReason}
                if($state.Running){throw '当前实例已启动，请关闭实例及其后台后再修复 Windows 沙盒。'}
                if($package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $package.PackageFullName){throw '修复期间 Codex 切换了安装包，请重新检查后再初始化沙盒。'}
                $null=Repair-CodexSandbox -CliPath $runtime.Path -ConfigRoot $script:Codex1RepairProfile -StateRoot (Join-Path $owned 'repair-sandbox-state') -RunRoot $script:RepairRunRoot -Adapter $adapter
            } catch {Add-RepairResult 'Windows 沙盒' attention $_.Exception.Message}
        }else{Add-RepairResult 'Windows 沙盒' skipped '未执行。'}
        Write-Codex1RepairProgress 13 '检查独立线路'
        try{Clear-CodexPrivateRuntimeCache -ProfileDir $script:Codex1RepairProfile -Runtime $runtime -Package $package}
        catch{Add-RepairResult '官方备用缓存' attention $_.Exception.Message}
        $sessions=Join-Path $script:Codex1RepairProfile 'clash-runtime\sessions'
        if([IO.Directory]::Exists($sessions)){
            try{
                Assert-Codex1RepairPath $sessions
                $pruned=Invoke-ProxyEnvironmentRuntime -ProfileDir $script:Codex1RepairProfile -Arguments @('prune')
                if($pruned.Deferred.Count){
                    Add-RepairResult '代理会话清理' attention "已清理 $($pruned.Removed.Count) 份旧会话，保留 $($pruned.Deferred.Count) 份无法核实的会话。"
                }elseif($pruned.Removed.Count){
                    Add-RepairResult '代理会话清理' fixed "已清理 $($pruned.Removed.Count) 份已退出的旧会话。"
                }
            }catch{Add-RepairResult '代理会话清理' attention $_.Exception.Message}
        }
        if($SkipNetwork -or -not $EnvironmentId){Add-RepairResult '线路连接' skipped '未执行。'}else{
            try {
                if(-not (Get-Command Test-Codex1Environment -ErrorAction SilentlyContinue)){throw '线路检测接口尚未加载。'}
                $network=Test-Codex1Environment -EnvironmentId $EnvironmentId -ProfileDir $script:Codex1RepairProfile
                $state=if($network.Status -eq 'validated'){'ok'}else{'attention'}
                $location='所选线路出口 {0}，时区 {1}。' -f $network.GeoIp,$network.TimeZone
                if($network.TransportChecks){
                    $checks=foreach($protocol in @('Http','WebSocket')){
                        $check=$network.TransportChecks.$protocol
                        $name=if($protocol -eq 'Http'){'HTTP'}else{$protocol}
                        $status=if($check.Ok){'通过'}elseif($check.Status -eq 'fail'){'失败'}else{'未能验证'}
                        if($check.Detail){"$name $status · $($check.Detail)"}else{"$name $status"}
                    }
                    Add-RepairResult '线路连接' $state ((@($location)+$checks) -join ' ')
                }elseif($state -eq 'ok'){
                    Add-RepairResult '线路连接' ok $location
                }else{
                    Add-RepairResult '线路连接' attention '所选线路未通过连接检查。'
                }
            }catch{Add-RepairResult '线路连接' attention $_.Exception.Message}
        }
    } catch {$fatal=$true;Add-RepairResult '修复执行' failed $_.Exception.Message}
    $status=if($fatal){'failed'}elseif(@($script:RepairResults|Where-Object {$_.State -in @('attention','failed')}).Count){'attention'}else{'completed'}
    if($script:RepairRunRoot){
        Write-Codex1RepairProgress 14 '保存检查报告与备份记录'
        $reportPath=Join-Path $script:RepairRunRoot 'report.json';$textPath=Join-Path $script:RepairRunRoot '检查结果.txt'
        $summary=New-Codex1RepairSummary $status $reportPath $textPath $script:RepairRunRoot
        $report=[ordered]@{CheckedAt=[datetime]::Now.ToString('o');ProfileDir=$script:Codex1RepairProfile;InstanceName=$InstanceName;SourceVersion='1.1.6';Status=$status;FixedCount=$summary.FixedCount;PendingCount=$summary.PendingCount;Results=$summary.Results;Backups=@($script:RepairBackups.ToArray());ReportPath=$reportPath;ReportTextPath=$textPath;ReportDirectory=$script:RepairRunRoot}
        try {
            $labels=@{ok='正常';fixed='已修复';attention='待处理';failed='失败';skipped='未执行'}
            $lines=@(($InstanceName+' 检查与修复记录'),('检查时间：'+$report.CheckedAt),'')
            foreach($item in $summary.Results){$lines+='[{0}] {1}：{2}' -f $labels[$item.State],$item.Name,$item.Message}
            if($script:RepairBackups.Count){$lines+='';$lines+='修改前的备份保存在本报告目录。'}
            [IO.File]::WriteAllLines($textPath,[string[]]$lines,(New-Object Text.UTF8Encoding($true)))
            [IO.File]::WriteAllText($reportPath,($report|ConvertTo-Json -Depth 8),(New-Object Text.UTF8Encoding($true)))
        }catch{Add-RepairResult '修复报告' failed ('报告保存失败：'+$_.Exception.Message);return New-Codex1RepairSummary 'failed' $reportPath $textPath $script:RepairRunRoot}
    }
    New-Codex1RepairSummary $status $reportPath $textPath $script:RepairRunRoot
    } finally {if($held){$mutex.ReleaseMutex()};$mutex.Dispose()}
}
