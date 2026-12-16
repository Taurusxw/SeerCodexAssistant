# Adapter cache ownership and one-generation retention. No processes are stopped here.
function Enter-AdapterCacheLease {
    param([string]$CacheRoot,[int]$WaitSeconds=0)
    $key=Get-AdapterRetentionHash ([IO.Path]::GetFullPath($CacheRoot).TrimEnd('\').ToLowerInvariant())
    $mutex=New-Object Threading.Mutex($false,('Local\SeerCodexAdapterCache-'+$key.Substring(0,24)))
    $held=$false
    try{
        try{$held=$mutex.WaitOne([TimeSpan]::FromSeconds($WaitSeconds))}catch [Threading.AbandonedMutexException]{$held=$true}
        if(-not $held){
            $errorRecord=[Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('实例后台缓存正在编译或维护，请稍后重试。'),'CodexAdapterCacheBusy',[Management.Automation.ErrorCategory]::ResourceBusy,$CacheRoot)
            throw $errorRecord
        }
        $mutex
    }catch{$mutex.Dispose();throw}
}

function Invoke-AdapterRetentionGit {
    param([string]$Path,[string[]]$Arguments)
    $nativeErrorPreference=$ErrorActionPreference
    try{
        $ErrorActionPreference='Continue'
        $text=@(& git -C $Path @Arguments 2>&1)
        $exitCode=$LASTEXITCODE
    }finally{$ErrorActionPreference=$nativeErrorPreference}
    if($exitCode -ne 0){throw ('Git 状态核对失败：'+$Path)}
    # Keep Git warnings out of the patch text and the working-tree checks.
    (($text | Where-Object {$_ -is [string]}) -join [char]10).TrimEnd([char]10,[char]13)
}

function Get-AdapterRetentionHash {
    param([string]$Text)
    $sha=[Security.Cryptography.SHA256]::Create()
    try{([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
}

function Assert-AdapterRetentionPath {
    param([string]$Path,[string]$Root)
    $base=[IO.Path]::GetFullPath($Root).TrimEnd('\')
    $full=[IO.Path]::GetFullPath($Path).TrimEnd('\')
    if($full -ieq $base -or -not $full.StartsWith($base+'\',[StringComparison]::OrdinalIgnoreCase)){throw ('清理目标超出允许目录：'+$full)}
    for($cursor=$full;$cursor;$cursor=[IO.Path]::GetDirectoryName($cursor)){
        $item=Get-Item -LiteralPath $cursor -Force -ErrorAction SilentlyContinue
        if($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw ('清理目标路径包含链接：'+$cursor)}
    }
    $full
}

function Get-AdapterRetentionIdentity {
    param([string]$Path)
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $raw=@(& fsutil.exe file queryfileid $Path 2>&1) -join ' '
    if($LASTEXITCODE -ne 0 -or $raw -notmatch '0x[0-9a-fA-F]+'){throw ('无法核对清理目标身份：'+$Path)}
    [pscustomobject]@{Id=$Matches[0].ToLowerInvariant();Created=$item.CreationTimeUtc.Ticks;Written=$item.LastWriteTimeUtc.Ticks}
}

function Get-AdapterRetentionConsumers {
    param([string[]]$Paths,$Processes=(Get-CimInstance Win32_Process -ErrorAction Stop))
    @($Processes | Where-Object {
        if($_.ProcessId -eq $PID){return $false}
        $process=$_
        foreach($path in $Paths){
            if(($process.ExecutablePath -and $process.ExecutablePath.StartsWith($path+'\',[StringComparison]::OrdinalIgnoreCase)) -or
               ($process.CommandLine -and $process.CommandLine.IndexOf($path,[StringComparison]::OrdinalIgnoreCase) -ge 0)){return $true}
        }
        $false
    } | Select-Object ProcessId,Name)
}

function Get-AdapterRetentionSourceState {
    param([string]$Path)
    $gitDir=Assert-AdapterRetentionPath (Join-Path $Path '.git') $Path
    if(-not [IO.Directory]::Exists($gitDir)){throw '源码缓存缺少独立 Git 元数据。'}
    if(@(Get-ChildItem -LiteralPath $gitDir -Recurse -Force -Attributes ReparsePoint).Count){throw '源码的 Git 元数据包含链接。'}
    if(Test-Path -LiteralPath (Join-Path $Path '.git\objects\info\alternates')){throw '源码缓存依赖外部 Git 对象库，需单独核对。'}
    $tag=([IO.Path]::GetFileName($Path) -replace '-p[0-9a-f]{12}$','')
    $head=Invoke-AdapterRetentionGit $Path @('rev-parse','HEAD')
    try{$tagHead=Invoke-AdapterRetentionGit $Path @('rev-parse',("refs/tags/$tag"+'^{commit}'))}
    catch{throw "无法核对源码版本标签 $tag，已保留该目录。"}
    if($head -cne $tagHead){throw '源码缓存存在偏离版本标签的提交。'}
    $unknown=Invoke-AdapterRetentionGit $Path @('ls-files','--others','--exclude-standard')
    if($unknown){throw '源码缓存存在未跟踪工作文件。'}
    if(Invoke-AdapterRetentionGit $Path @('stash','list')){throw '源码缓存存在暂存工作记录。'}
    if(Invoke-AdapterRetentionGit $Path @('log','--branches','--not','--remotes','--tags','--oneline')){throw '源码缓存存在仅本地保存的提交。'}
    if((Invoke-AdapterRetentionGit $Path @('ls-files','--stage')) -match '(?m)^160000 '){throw '源码缓存包含子模块，需单独核对。'}
    $staged=Invoke-AdapterRetentionGit $Path @('diff','--cached','--binary')
    $working=Invoke-AdapterRetentionGit $Path @('diff','--binary')
    $origin=Invoke-AdapterRetentionGit $Path @('remote','get-url','origin')
    if($origin -notmatch '(?i)github\.com[:/]openai/codex(?:\.git)?$'){throw '源码缓存的上游归属需要核对。'}
    [pscustomobject]@{Head=$head;Tag=$tag;Origin=$origin;Staged=$staged;Working=$working;Hash=(Get-AdapterRetentionHash ($head+$staged+$working))}
}

function Get-AdapterRetentionRuntimeState {
    param([string]$Path)
    foreach($entry in @(Get-ChildItem -LiteralPath $Path -Force)){
        if($entry.Name -notin @('bin','adapter.json','build.log')){throw '适配器目录存在运行组件以外的文件。'}
        if($entry.Attributes -band [IO.FileAttributes]::ReparsePoint){throw '适配器目录包含链接。'}
        if($entry.PSIsContainer -ne ($entry.Name -eq 'bin')){throw '适配器目录结构不符合预期。'}
        if($entry.Name -eq 'bin'){
            foreach($program in @(Get-ChildItem -LiteralPath $entry.FullName -Force)){
                if($program.PSIsContainer -or ($program.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $program.Name -notin @('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe')){throw '适配器程序目录存在额外内容或链接。'}
            }
        }
    }
    $state=@(Get-ChildItem -LiteralPath $Path -File -Recurse -Force | Sort-Object FullName | ForEach-Object {$_.FullName+'|'+$_.Length+'|'+$_.LastWriteTimeUtc.Ticks})
    Get-AdapterRetentionHash ($state -join [char]10)
}

function New-AdapterRetentionPlan {
    param([string]$CacheRoot,[string]$KeepKey)
    $root=[IO.Path]::GetFullPath($CacheRoot).TrimEnd('\')
    if([IO.Path]::GetFileName($root) -ine 'adapters' -or $KeepKey -notmatch '^\d[A-Za-z0-9._+-]*$'){throw '适配器清理目录或保留版本无效。'}
    $keep=Assert-AdapterRetentionPath (Join-Path $root $KeepKey) $root
    $manifest=Get-Content -LiteralPath (Join-Path $keep 'adapter.json') -Raw -Encoding UTF8|ConvertFrom-Json
    foreach($field in @('cli_path','code_mode_host_path','windows_sandbox_setup_path','command_runner_path')){
        $program=Assert-AdapterRetentionPath ([string]$manifest.$field) $keep
        if(-not (Test-Path -LiteralPath $program -PathType Leaf)){throw '保留版本的运行组件不完整。'}
    }
    $items=New-Object 'System.Collections.Generic.List[object]'
    $deferred=New-Object 'System.Collections.Generic.List[object]'
    $candidates=@(Get-ChildItem -LiteralPath $root -Directory -Force | Where-Object {
        $_.Name -ine $KeepKey -and $_.Name -match '^(?:\d[A-Za-z0-9._+-]*|\.\d[A-Za-z0-9._+-]*\.seed-[0-9a-f]{32})$'
    })
    $sources=Join-Path $root 'sources'
    if(Test-Path -LiteralPath $sources){
        try{
            $null=Assert-AdapterRetentionPath $sources $root
            # A reused runtime has no dependency on this profile's previous checkout.
            $reused=$manifest.PSObject.Properties['cache_origin'] -and $manifest.cache_origin -eq 'reused'
            $candidates+=@(Get-ChildItem -LiteralPath $sources -Directory -Force -ErrorAction Stop|Where-Object {
                $_.Name -match '^rust-v\d[A-Za-z0-9._+-]*$' -and ($reused -or $_.Name -ine ('rust-v'+$KeepKey))
            })
        }catch{$deferred.Add([pscustomobject]@{Path=$sources;Reason=$_.Exception.Message})}
    }
    $processes=if($candidates.Count){@(Get-CimInstance Win32_Process -ErrorAction Stop)}
    foreach($candidate in $candidates){
        try{
            $path=Assert-AdapterRetentionPath $candidate.FullName $root
            $kind=if($candidate.Parent.FullName -ieq $sources){'source'}else{'runtime'}
            $key=if($kind -eq 'source'){$candidate.Name.Substring(6)}else{$candidate.Name.TrimStart('.') -replace '\.(?:seed|retired)-[0-9a-f]{32}$',''}
            $protect=@($path,(Join-Path $root $key),(Join-Path $sources ('rust-v'+$key)))
            if(@(Get-AdapterRetentionConsumers $protect -Processes $processes).Count){throw '版本仍被运行进程或编译任务使用。'}
            $state=if($kind -eq 'source'){Get-AdapterRetentionSourceState $path}else{Get-AdapterRetentionRuntimeState $path}
            $items.Add([pscustomobject]@{Path=$path;Kind=$kind;Identity=(Get-AdapterRetentionIdentity $path);State=$state;Protect=$protect})
        }catch{$deferred.Add([pscustomobject]@{Path=$candidate.FullName;Reason=$_.Exception.Message})}
    }
    [pscustomobject]@{Schema=1;Root=$root;KeepKey=$KeepKey;KeepIdentity=(Get-AdapterRetentionIdentity $keep);CreatedUtc=[datetime]::UtcNow.ToString('o');ExpiresUtc=[datetime]::UtcNow.AddMinutes(30).ToString('o');Candidates=@($items.ToArray());Deferred=@($deferred.ToArray())}
}

function Invoke-AdapterRetentionPlan {
    param($Plan,[string]$ReportRoot)
    $lease=Enter-AdapterCacheLease $Plan.Root
    try {
    if([datetime]::UtcNow -gt [datetime]::Parse($Plan.ExpiresUtc).ToUniversalTime()){throw '清理清单已过期，请重新核对。'}
    $report=[IO.Path]::GetFullPath($ReportRoot).TrimEnd('\')
    if($report.StartsWith($Plan.Root+'\',[StringComparison]::OrdinalIgnoreCase)){throw '清理记录不能保存在待清理缓存内。'}
    $keep=Join-Path $Plan.Root $Plan.KeepKey
    if((Get-AdapterRetentionIdentity $keep|ConvertTo-Json -Compress) -cne ($Plan.KeepIdentity|ConvertTo-Json -Compress)){throw '保留版本身份已变化，停止清理。'}
    [void][IO.Directory]::CreateDirectory($report)
    $record=Join-Path $report ((Get-AdapterRetentionHash $Plan.Root).Substring(0,12)+'-'+[datetime]::UtcNow.ToFileTimeUtc()+'-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'-plan.json')
    [IO.File]::WriteAllText($record,($Plan|ConvertTo-Json -Depth 8),(New-Object Text.UTF8Encoding($false)))
    $removed=New-Object 'System.Collections.Generic.List[string]'
    $deferred=New-Object 'System.Collections.Generic.List[object]'
    $archivedLogs=New-Object 'System.Collections.Generic.List[object]'
    foreach($item in $Plan.Candidates){
        try{
            $path=Assert-AdapterRetentionPath $item.Path $Plan.Root
            if(@(Get-AdapterRetentionConsumers $item.Protect).Count){throw '执行前发现版本正在使用，已保留。'}
            if((Get-AdapterRetentionIdentity $path|ConvertTo-Json -Compress) -cne ($item.Identity|ConvertTo-Json -Compress)){throw '清理目标身份或目录状态已变化。'}
            if($item.Kind -eq 'source'){
                $state=Get-AdapterRetentionSourceState $path
                if($state.Hash -cne $item.State.Hash){throw '源码修改在核对后发生变化，已保留。'}
                $base=Join-Path $report ('source-bases\'+$state.Head)
                $null=Assert-AdapterRetentionPath $base $report
                if(-not (Test-Path -LiteralPath (Join-Path $base '.git'))){
                    [void][IO.Directory]::CreateDirectory($base)
                    Copy-Item -LiteralPath (Join-Path $path '.git') -Destination (Join-Path $base '.git') -Recurse -Force -ErrorAction Stop
                }
                $restored=Invoke-AdapterRetentionGit $base @('rev-parse','HEAD')
                if($restored -cne $state.Head){throw '源码恢复基线校验失败，已保留。'}
                $delta=Join-Path $report ('source-changes\'+(Get-AdapterRetentionHash $path).Substring(0,12)+'-'+$state.Hash.Substring(0,12))
                $null=Assert-AdapterRetentionPath $delta $report
                [void][IO.Directory]::CreateDirectory($delta)
                [IO.File]::WriteAllText((Join-Path $delta 'staged.patch'),$state.Staged+[char]10,(New-Object Text.UTF8Encoding($false)))
                [IO.File]::WriteAllText((Join-Path $delta 'working.patch'),$state.Working+[char]10,(New-Object Text.UTF8Encoding($false)))
                [IO.File]::WriteAllText((Join-Path $delta 'source.json'),(@{Path=$path;Tag=$state.Tag;Head=$state.Head;Base=$base;StateHash=$state.Hash}|ConvertTo-Json),(New-Object Text.UTF8Encoding($false)))
                if((Get-AdapterRetentionSourceState $path).Hash -cne $state.Hash -or @(Get-AdapterRetentionConsumers $item.Protect).Count){throw '保存恢复记录后发现源码或占用状态变化，已保留。'}
                # Unlink aliases themselves. Never recurse into a junction's destination.
                foreach($link in @(Get-ChildItem -LiteralPath $path -Recurse -Force -Attributes ReparsePoint)){
                    $parent=[IO.Path]::GetDirectoryName($link.FullName)
                    $null=Assert-AdapterRetentionPath $parent $Plan.Root
                    if($link.PSIsContainer){[IO.Directory]::Delete($link.FullName)}else{[IO.File]::Delete($link.FullName)}
                }
            }else{
                if((Get-AdapterRetentionRuntimeState $path) -cne $item.State){throw '运行缓存文件在核对后发生变化，已保留。'}
                $log=Join-Path $path 'build.log'
                if([IO.File]::Exists($log)){
                    $logDir=Join-Path $report ('build-logs\'+[IO.Path]::GetFileNameWithoutExtension($record))
                    $archive=Assert-AdapterRetentionPath (Join-Path $logDir ([IO.Path]::GetFileName($path)+'.log')) $report
                    [void][IO.Directory]::CreateDirectory($logDir)
                    Copy-Item -LiteralPath $log -Destination $archive -ErrorAction Stop
                    $archivedLogs.Add([pscustomobject]@{Original=$log;Archive=$archive})
                }
                if(@(Get-AdapterRetentionConsumers $item.Protect).Count){throw '缓存正在被进程使用，已保留。'}
            }
            # Exact frozen target, checked against the cache root immediately above.
            Write-Information ('正在清理旧适配缓存：'+$path) -InformationAction Continue
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
            $removed.Add($path)
        }catch{$deferred.Add([pscustomobject]@{Path=$item.Path;Reason=$_.Exception.Message})}
    }
    $resultPath=$record -replace '-plan.json$','-result.json'
    $result=[pscustomobject]@{KeepKey=$Plan.KeepKey;Removed=@($removed.ToArray());Deferred=@($Plan.Deferred)+@($deferred.ToArray());ArchivedLogs=@($archivedLogs.ToArray());PlanPath=$record;ResultPath=$resultPath}
    [IO.File]::WriteAllText($resultPath,($result|ConvertTo-Json -Depth 5),(New-Object Text.UTF8Encoding($false)))
    $result
    } finally {$lease.ReleaseMutex();$lease.Dispose()}
}

function Invoke-AdapterCacheRetention {
    param([string]$CacheRoot,[string]$KeepKey)
    $report=Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\adapter-retention'
    $plan=New-AdapterRetentionPlan -CacheRoot $CacheRoot -KeepKey $KeepKey
    if($plan.Candidates.Count -or $plan.Deferred.Count){
        Invoke-AdapterRetentionPlan -Plan $plan -ReportRoot $report
    }
}

