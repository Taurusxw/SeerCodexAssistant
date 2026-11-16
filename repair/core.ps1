# Vendor modules are retained verbatim. Scope adapters below own all write decisions.
$script:Codex1RepairRoot = $PSScriptRoot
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
    param([string]$Name, [ValidateSet('ok','fixed','attention','failed','skipped')][string]$State, [string]$Message)
    [void]$script:RepairResults.Add([pscustomobject]@{ Name=$Name; State=$State; Message=$Message })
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
    Assert-Codex1RepairPath $Path
    & $script:Codex1VendorLineageMetadata -Path $Path
}

function Get-RunningCodexDesktop {
    $state = Get-Codex1LifecycleStatus -ProfileDir $script:Codex1RepairProfile
    if ($state.Running) { [pscustomobject]@{ Name='当前实例'; ProcessCount=$state.ProcessCount } }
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
        if(-not $config.http_proxy -or $config.http_proxy -cne $config.https_proxy -or $config.http_proxy -cne $config.all_proxy){throw 'invalid'}
        $proxy=$null
        if(-not [Uri]::TryCreate([string]$config.http_proxy,[UriKind]::Absolute,[ref]$proxy)){throw 'invalid'}
        if($proxy.Scheme -notin @('socks5','socks5h') -or -not $proxy.IsLoopback -or $proxy.Host -notin @('localhost','127.0.0.1','[::1]','::1') -or $proxy.Port -lt 1 -or $proxy.Port -gt 65535 -or $proxy.UserInfo -or $proxy.Query -or $proxy.Fragment -or $proxy.AbsolutePath -notin @('','/')){throw 'invalid'}
        Add-RepairResult '原生请求代理' ok '本实例运行配置的时区格式与本地 Socks 代理地址有效。'
    }catch{Add-RepairResult '原生请求代理' attention '本实例的启动运行配置无效，下次选择线路启动时将重新生成。'}
}

function Get-Codex1RepairProjectRoot {
    Split-Path -Parent $script:Codex1RepairRoot
}

function Repair-Codex1ActiveAdapter {
    param([string]$ConfigRoot,[bool]$AllowWrite=$true,[switch]$BuildAdapter,$Package)
    if($script:CodexAssistantPortableRoot){
        Add-RepairResult '实际时区后台' skipped '便携版使用官方后端。'
        return
    }
    $project=Get-Codex1RepairProjectRoot
    if($Package){$installed=Get-CodexInstalledVersion -Package $Package}else{$installed=Get-CodexInstalledVersion}
    $version=[string]$installed.Version
    if($version -notmatch '^[A-Za-z0-9._+-]+$'){throw '当前 Codex 版本号无效，无法重建时区后台。'}
    $builder=Join-Path $project 'adapter\build-adapter.ps1'
    $patch=Join-Path $project 'adapter\timezone-adapter.patch'
    $source=Join-Path $project 'upstream'
    foreach($file in @($builder,$patch)){if(-not (Test-Path -LiteralPath $file -PathType Leaf)){throw '实际后台的构建脚本或时区补丁缺失，请恢复助手项目文件。'}}
    $cache=Join-Path $ConfigRoot 'adapters'
    Assert-Codex1RepairPath $cache
    $sandboxProfile=if(Get-CodexSandboxOwnership){$ConfigRoot}else{''}
    $identity=Get-CodexAdapterBuildIdentity -Version $version -PatchPath $patch -SandboxProfileDir $sandboxProfile
    $keepKey=$identity.AdapterKey
    $adapterRoot=Join-Path $cache $keepKey
    Assert-Codex1RepairPath $adapterRoot
    $lease=$null
    if($AllowWrite){
        . (Join-Path $project 'adapter\cache-retention.ps1')
        $lease=Enter-AdapterCacheLease -CacheRoot $cache
    }
    try{
        $ready=Test-Codex1ActiveAdapterCache -AdapterRoot $adapterRoot -Version $version -Patch $patch -SandboxProfileDir $sandboxProfile
        if($ready){
            Add-RepairResult '实际时区后台' ok '当前版本的增强后台已通过完整性校验。'
        }elseif(-not $AllowWrite){
            Add-RepairResult '实际时区后台' attention '当前版本的增强后台缺失或校验失败。关闭实例后可在修复页准备增强后台。'
        }else{
            $ready=Repair-Codex1AdapterFiles -AdapterRoot $adapterRoot -Version $version -Builder $builder -SourceRoot $source -SandboxProfileDir $sandboxProfile -BuildAdapter:$BuildAdapter
        }
        if(-not $AllowWrite){return}
        if(-not $ready){
            Add-RepairResult '增强后台缓存清理' skipped '当前版本的增强后台尚未通过校验。'
            return
        }
        try{
            if($installed.Package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $installed.Package.PackageFullName){
                Add-RepairResult '增强后台缓存清理' skipped 'Codex 已切换安装包，本次保留各版本缓存。'
                return
            }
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
    }finally{
        if($lease){$lease.ReleaseMutex();$lease.Dispose()}
    }
}

function Repair-Codex1AdapterFiles {
    param([string]$AdapterRoot,[string]$Version,[string]$Builder,[string]$SourceRoot,[switch]$BuildAdapter,[string]$SandboxProfileDir)
    $cache=Split-Path -Parent $AdapterRoot
    $builderArgs=@{Version=$Version;TimeZone='UTC';CacheRoot=$cache;SourceRoot=$SourceRoot}
    if($SandboxProfileDir){$builderArgs.SandboxProfileDir=$SandboxProfileDir}
    $reuse=$null
    try {
        $reuse=& $Builder @builderArgs -CacheOnly -SeedCacheRoots @(Get-CodexAdapterSeedRoots) -ReplaceInvalidCache
    } catch [Management.Automation.ItemNotFoundException] {}
    if($reuse -and $reuse.Status -eq 'seeded'){
        Add-RepairResult '实际时区后台' fixed '已复用其他实例通过验证的同版本增强后台。'
        return $true
    }
    if($reuse -and $reuse.Status -eq 'cached'){
        Add-RepairResult '实际时区后台' ok '当前版本的增强后台已通过完整性校验。'
        return $true
    }
    if(-not $BuildAdapter){
        if($SandboxProfileDir){Add-RepairResult '实际时区后台' attention '当前版本缺少独立沙盒后台，请勾选“Windows 沙盒”执行修复。'}
        else{Add-RepairResult '实际时区后台' skipped '当前版本没有可用缓存，可用官方后端启动。需要增强功能时，可勾选“编译增强后台”。'}
        return $false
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
    # Force runs the existing build, isolated timezone smoke test, and capacity acceptance test.
    # UTC belongs only to the local smoke test; the user's runtime configuration is untouched.
    try{
        $result=& $Builder @builderArgs -Force
        if($null -eq $result -or $result.Status -ne 'built'){throw '实际时区后台重建未通过，请查看构建日志。'}
        foreach($name in @('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe')){
            $path=Join-Path $adapterRoot ('bin\'+$name)
            Assert-Codex1RepairPath $path
            if(-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -eq 0){throw '实际时区后台重建后的组件不完整，请查看构建日志。'}
        }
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
    Add-RepairResult '实际时区后台' fixed '已重建实际启动使用的 CLI 和辅助程序，并通过时区与容量重试验收。'
    return $true
}

function Test-Codex1ActiveAdapterCache {
    param([string]$AdapterRoot,[string]$Version,[string]$Patch,[string]$SandboxProfileDir)
    try{
        $manifestPath=Join-Path $AdapterRoot 'adapter.json'
        Assert-Codex1RepairPath $manifestPath
        $manifest=Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8|ConvertFrom-Json
        $identity=Get-CodexAdapterBuildIdentity -Version $Version -PatchPath $Patch -SandboxProfileDir $SandboxProfileDir
        if($SandboxProfileDir -and $manifest.sandbox_profile -ine $identity.SandboxProfile){return $false}
        if($manifest.schema -ne 1 -or $manifest.version -ne $Version -or $manifest.version_line -ne ('codex-cli '+$Version) -or $manifest.timezone_support -ne 'CODEX_TIMEZONE' -or $manifest.capacity_retry_support -ne 'CODEX_CAPACITY_RETRY' -or $manifest.patch_sha256 -ine $identity.PatchSha256){return $false}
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
    if(-not [IO.File]::Exists($path)){Add-RepairResult '登录信息' attention '未找到 auth.json，请通过原有入口登录。';return}
    try{
        $auth=[IO.File]::ReadAllText($path)|ConvertFrom-Json -ErrorAction Stop
        $key=$auth.PSObject.Properties['OPENAI_API_KEY'];$tokens=$auth.PSObject.Properties['tokens']
        $valid=($key -and $key.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($key.Value))
        if($tokens -and $tokens.Value){foreach($name in @('access_token','refresh_token')){$value=$tokens.Value.PSObject.Properties[$name];if($value -and $value.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($value.Value)){$valid=$true}}}
        if($valid){Add-RepairResult '登录信息' ok '登录文件可读取，包含账号凭据。'}
        else{Add-RepairResult '登录信息' attention '登录文件中未找到可用的账号凭据，请重新登录。'}
    }catch{Add-RepairResult '登录信息' attention '登录文件格式损坏，请通过原有入口重新登录。'}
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

function Get-CodexSharedRuntimeUsers {
    @(Get-CimInstance Win32_Process -ErrorAction Stop|Where-Object {$_.Name -eq 'ChatGPT.exe' -or ($_.Name -eq 'codex.exe' -and $_.ExecutablePath -match '(?i)\\(?:OpenAI\\Codex|adapters)\\')})
}

function Repair-Codex1SharedRuntime {
    param([string]$SourceDirectory,[string[]]$CliNames)
    if(@(Get-CodexSharedRuntimeUsers).Count){throw '共享运行文件仍被 Codex 使用；请关闭 Codex、Codex1 及其后台后重试。'}
    $shared=Join-Path $env:LOCALAPPDATA 'OpenAI\Codex'
    # Import locally so vendor recursive Node/rg calls stay inside the shared repair.
    . (Join-Path $script:Codex1RepairRoot 'vendor\runtime-cache.ps1')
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
    $options=@{SourceDirectory=$SourceDirectory;DestinationRoot=(Join-Path $shared 'bin');CliNames=$CliNames;IncludeNode=(Test-Path -LiteralPath (Join-Path $node 'manifest.json'));IncludeRipgrep=(Test-Path -LiteralPath (Join-Path $SourceDirectory 'rg.exe'))}
    $result=Repair-CodexDesktopRuntimeCache @options
    $count=$result.RepairedFiles
    if($result.NodeRuntime){$count+=$result.NodeRuntime.RepairedFiles};if($result.RipgrepRuntime){$count+=$result.RipgrepRuntime.RepairedFiles}
    Add-RepairResult '桌面共享运行文件' $(if($count){'fixed'}else{'ok'}) ("已校验桌面共用的 CLI、Node 和搜索组件，补齐 $count 个文件。")
}

function Invoke-Codex1ReadOnlyChecks {
    param([string]$ConfigRoot)
    Add-RepairResult '运行状态' ok '当前实例运行中，本次仅检查。'
    foreach($operation in @('adapter','components','config','history','projection','proxy','transport','models','auth','resources')){
        try{
            switch($operation){
                adapter {Repair-Codex1ActiveAdapter -ConfigRoot $ConfigRoot -AllowWrite $false}
                components {Test-Codex1LaunchComponents}
                config {Repair-NodeReplPaths -ConfigRoot $ConfigRoot -Runtime $null -AllowWrite $false}
                history {$null=Repair-CodexHistory -ConfigRoot $ConfigRoot -AllowWrite $false}
                projection {$null=Repair-CodexProjection -ConfigRoot $ConfigRoot -AllowWrite $false}
                proxy {Repair-CodexNativeProxy -ConfigRoot $ConfigRoot -AllowWrite $false}
                transport {Test-CodexRecentTransport -ConfigRoot $ConfigRoot}
                models {Test-CodexModelAvailability -ConfigRoot $ConfigRoot}
                auth {Test-Codex1Authentication -ConfigRoot $ConfigRoot}
                resources {Test-Codex1ResourceUse -ConfigRoot $ConfigRoot}
            }
        }catch{Add-RepairResult (@{adapter='实际时区后台';components='启动组件';config='用户配置';history='会话历史';projection='聊天分支缓存';proxy='原生请求代理';transport='会话长连接';models='模型可用性';auth='登录信息';resources='后台占用'}[$operation]) attention $_.Exception.Message}
    }
}

function Test-Codex1LaunchComponents {
    $project=Get-Codex1RepairProjectRoot
    try{
        $helper=Get-CodexPackageHelper
        if(-not $helper -or -not (Test-Path -LiteralPath $helper -PathType Leaf)){throw '包启动助手缺失，请恢复助手项目文件。'}
        Add-RepairResult '包启动助手' ok '活动包启动助手已通过现有启用配置校验。'
    }catch{Add-RepairResult '包启动助手' attention $_.Exception.Message}
    if($script:CodexAssistantPortableRoot){
        Add-RepairResult '官方后端' ok '便携版使用已安装的官方后端。'
        return
    }
    $groups=@(
        @{Name='Node 时区包装器';Files=@('standalone-helper\target\release\node-runtime-v4\codex-node-repl-zone.exe','standalone-helper\target\release\node-runtime-v4\node-repl-proxy.cjs','standalone-helper\node_modules\undici\package.json','standalone-helper\node_modules\socks\package.json')},
        @{Name='容量重试包装器';Files=@('standalone-helper\target\release\capacity-runtime-v1\codex-overload-backend.exe','third_party\codex-overload-fix\relay\relay.py','strict-network\.venv\pyvenv.cfg')}
    )
    foreach($group in $groups){
        $missing=@($group.Files|Where-Object {-not (Test-Path -LiteralPath (Join-Path $project $_) -PathType Leaf)})
        if($missing.Count){Add-RepairResult $group.Name attention ('缺少所需组件：'+($missing -join '、')+'。请恢复助手项目文件。')}
        else{Add-RepairResult $group.Name ok '所需启动组件文件齐全。'}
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
    param([string]$CliPath,[string]$ConfigRoot,[string]$StateRoot,[string]$RunRoot)
    $sandboxNamespace=''
    if(-not $CliPath -or -not [IO.File]::Exists($CliPath)){throw '未找到可用的官方 CLI，需先修复官方运行文件。'}
    foreach($path in @($ConfigRoot,$StateRoot,$RunRoot)){Assert-Codex1RepairPath $path}
    if(Get-CodexSandboxOwnership){
        $project=Get-Codex1RepairProjectRoot
        $installed=Get-CodexInstalledVersion
        $adapter=& (Join-Path $project 'adapter\build-adapter.ps1') -Version $installed.Version -TimeZone UTC -CacheRoot (Join-Path $ConfigRoot 'adapters') -SourceRoot (Join-Path $project 'upstream') -SandboxProfileDir $ConfigRoot -CacheOnly
        if($LASTEXITCODE -ne 0 -or -not $adapter.SandboxNamespace){throw '独立沙盒后台尚未通过校验。'}
        $CliPath=$adapter.CliPath
        $sandboxNamespace=[string]$adapter.SandboxNamespace
    }
    Write-Information '正在核对 Windows 沙盒的持续维护权限。' -Tags 'CodexRepairLog' -InformationAction Continue
    $access=Repair-Codex1SandboxAccess -ConfigRoot $ConfigRoot
    $probeRoot=Join-Path $RunRoot 'sandbox-probe'
    Assert-Codex1RepairPath $probeRoot
    [void][IO.Directory]::CreateDirectory($probeRoot)
    $result=Invoke-CodexSandboxRepairSession -CliPath $CliPath -ConfigRoot $ConfigRoot -ProbeRoot $probeRoot
    if((Get-CodexSandboxBinOwnerSid (Join-Path $ConfigRoot '.sandbox-bin')) -ne 'S-1-5-18'){throw '官方初始化后，沙盒持续维护权限核对失败。'}
    $isolation=Test-Codex1SandboxIsolation -CliPath $CliPath -ConfigRoot $ConfigRoot -ProbeRoot $probeRoot -SandboxNamespace $sandboxNamespace
    Add-RepairResult 'Windows 沙盒' fixed '沙盒初始化、文件读写、只读限制和本机网络策略检查通过。'
    [pscustomobject]@{MaintenanceOwnerSid=$access.OwnerSid;AclBackupPath=$access.BackupPath;Mode=$result.Mode;SetupCompleted=$result.SetupCompleted;ReadWriteVerified=$result.ReadWriteVerified;ReadOnlyVerified=$isolation.ReadOnlyVerified;NetworkIsolationVerified=$isolation.NetworkIsolationVerified;ProbeRoot=$probeRoot}
}

function Invoke-Codex1Repair {
    param(
        [string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),
        [string]$EnvironmentId, [switch]$SkipNetwork, [switch]$RepairSandbox, [switch]$RepairSharedRuntime,
        [ValidateNotNullOrEmpty()][string]$InstanceName='Codex实例',
        [switch]$BuildAdapter
    )
    $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
    $script:RepairBackups=New-Object 'System.Collections.Generic.List[object]'
    $script:Codex1RepairProfile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $script:RepairRunRoot=$null
    $script:Codex1RepairReadOnly=$false
    $mutex=New-Object Threading.Mutex($false,(Get-CodexInstanceLockName -ProfileDir $script:Codex1RepairProfile))
    $held=$false; $fatal=$false; $runtime=$null; $reportPath=$null; $textPath=$null
    try {
    try {
        Write-Codex1RepairProgress 1 '核对运行状态与资料目录'
        try {$held=$mutex.WaitOne([TimeSpan]::FromSeconds(30))} catch [Threading.AbandonedMutexException] {$held=$true}
        if(-not $held){throw '当前实例正在启动、关闭或修复，请稍后重试。'}
        if(-not (Test-Path -LiteralPath $script:Codex1RepairProfile -PathType Container)){throw '当前实例资料目录不存在。'}
        Assert-Codex1RepairPath $script:Codex1RepairProfile
        if((Get-Codex1LifecycleStatus -ProfileDir $script:Codex1RepairProfile).Running){
            $script:Codex1RepairReadOnly=$true
            Invoke-Codex1ReadOnlyChecks -ConfigRoot $script:Codex1RepairProfile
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
                    if($cliDirectory -ine $resources){throw '当前安装包的共享运行文件布局需要适配。'}
                    $contract=Get-CodexResolverContract -Resources $resources
                    if(@($contract.CliNames | Where-Object {-not [IO.File]::Exists((Join-Path $resources $_))}).Count){
                        throw '当前安装包缺少共享运行文件清单中的组件。'
                    }
                    if($package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $package.PackageFullName){
                        throw 'Codex 已切换安装包，请重新检查共享运行文件。'
                    }
                    Repair-Codex1SharedRuntime -SourceDirectory $resources -CliNames $contract.CliNames
                }catch{Add-RepairResult '桌面共享运行文件' attention $_.Exception.Message}
            }
        } catch {Add-RepairResult '官方备用组件' attention $_.Exception.Message}
        Write-Codex1RepairProgress 3 '维护增强后台缓存'
        try{Repair-Codex1ActiveAdapter -ConfigRoot $script:Codex1RepairProfile -BuildAdapter:($BuildAdapter -or ($RepairSandbox -and [bool](Get-CodexSandboxOwnership))) -Package $package}catch{Add-RepairResult '实际时区后台' attention $_.Exception.Message}
        Write-Codex1RepairProgress 4 '检查启动组件'
        Test-Codex1LaunchComponents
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
                if(-not $runtime){throw '请先恢复官方运行文件，再修复 Windows 沙盒。'}
                $null=Repair-CodexSandbox -CliPath $runtime.Path -ConfigRoot $script:Codex1RepairProfile -StateRoot (Join-Path $owned 'repair-sandbox-state') -RunRoot $script:RepairRunRoot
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
                if($network.Status -ne 'validated'){throw '所选线路未通过连接检查。'}
                Add-RepairResult '线路连接' ok ('所选线路出口：{0}；时区：{1}。' -f $network.GeoIp,$network.TimeZone)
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

function Get-Codex1RepairHistory {
    param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),[ValidateRange(1,100)][int]$Limit=10)
    $root=Join-Path ([IO.Path]::GetFullPath($ProfileDir)) 'assistant-instance\repair-reports'
    if(-not (Test-Path -LiteralPath $root -PathType Container)){return @()}
    foreach($directory in @(Get-ChildItem -LiteralPath $root -Directory|Sort-Object LastWriteTimeUtc -Descending|Select-Object -First $Limit)){
        $path=Join-Path $directory.FullName 'report.json'
        if(-not (Test-Path -LiteralPath $path -PathType Leaf)){continue}
        try{$report=Get-Content -LiteralPath $path -Raw -Encoding UTF8|ConvertFrom-Json}catch{continue}
        [pscustomobject]@{CheckedAt=$report.CheckedAt;InstanceName=$(if($report.PSObject.Properties['InstanceName']){$report.InstanceName}else{'Codex实例'});Status=$report.Status;FixedCount=$report.FixedCount;PendingCount=$report.PendingCount;ReportPath=$path;ReportTextPath=(Join-Path $directory.FullName '检查结果.txt');ReportDirectory=$directory.FullName}
    }
}
