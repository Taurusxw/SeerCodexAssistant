function Assert-Codex1LaunchedProcess {
    param(
        [string]$ProfileDir, [int]$ProcessId, [int]$ProxyPort, [double]$TimeoutSeconds=10, [string]$ExpectedDesktop,
        [ref]$RollbackIdentity, [datetime]$LaunchRequestedAt, [string]$ExpectedExecutable
    )
    $layout=Get-Codex1InstanceLayout -ProfileDir $ProfileDir
    if (-not $ExpectedDesktop) {$ExpectedDesktop=$layout.AppDataDir}
    if ($ExpectedDesktop -ine $layout.AppDataDir -and $ExpectedDesktop -ine $layout.LegacyAppDataDir) {throw '启动验证目录不属于所选实例。'}
    $deadline=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $process=Get-CimInstance Win32_Process -Filter ('ProcessId='+$ProcessId)
        if (-not $process) { throw '新启动进程已退出，尚未确认实例窗口；请检查是否已有同目录窗口。' }
        $data=Get-Codex1UserDataDirectory $process.CommandLine
        $proxy=Get-Codex1CommandLineValue -CommandLine $process.CommandLine -Argument 'proxy-server'
        $newClient=$ExpectedExecutable -and $LaunchRequestedAt -and $process.CreationDate -and
            $process.ExecutablePath -ieq $ExpectedExecutable -and
            ([datetime]$process.CreationDate).ToUniversalTime() -ge $LaunchRequestedAt
        $ownsDesktop=$data -ieq $ExpectedDesktop -and (Test-Codex1InstanceMainProcess $process $layout)
        if ($RollbackIdentity) {
            if ($RollbackIdentity.Value -and -not (Test-Codex1ProcessIdentity $process $RollbackIdentity.Value)) {
                throw '启动期间进程已变化，请刷新实例状态。'
            }
            # A receipt PID alone cannot authorize closing an instance.
            if (-not $RollbackIdentity.Value -and $newClient -and $ownsDesktop) {
                $RollbackIdentity.Value=Get-Codex1ProcessIdentity $process
            }
        }
        if (-not $ownsDesktop -or $proxy -cne "socks5://127.0.0.1:$ProxyPort") {
            # During logon the spawned process can appear before WMI exposes its full launch arguments.
            if ($newClient -and [DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 80
                continue
            }
            throw '启动进程的实例目录或代理与所选套装不一致。'
        }
        if (@(Get-Codex1SingletonDirectories $ProcessId | Where-Object { $_ -ieq $ExpectedDesktop }).Count) {
            return Get-Codex1ProcessIdentity $process
        }
        Start-Sleep -Milliseconds 80
    } while ([DateTime]::UtcNow -lt $deadline)
    throw '实例进程尚未注册对应的桌面窗口，启动验证未完成。'
}

function Get-Codex1BackendEnvironment {
    param([int]$RootProcessId,[string]$ProfileDir,[int]$ProxyPort,[string]$TimeZone,
        [ValidateRange(0,300)][double]$WaitSeconds=0)
    $python=Get-CodexAssistantPython
    $wait=$WaitSeconds.ToString([Globalization.CultureInfo]::InvariantCulture)
    $copyArgs=if($script:CodexVerifiedCliCopy){@('--copy-proof',$script:CodexVerifiedCliCopy)}
    $raw=& $python -X utf8 -B (Join-Path $PSScriptRoot 'backend_env.py') --root-pid $RootProcessId --profile $ProfileDir --port $ProxyPort --timezone $TimeZone --wait-seconds $wait @copyArgs
    if($LASTEXITCODE -ne 0){throw '无法读取当前实例的后台环境。'}
    $state=$raw|ConvertFrom-Json
    $script:CodexVerifiedCliCopy=if($state.Status -eq 'ready'){$state.VerifiedCopy}
    $state
}

function Assert-Codex1BackendEnvironment {
    param([int]$RootProcessId,[string]$ProfileDir,[int]$ProxyPort,[string]$TimeZone,[double]$TimeoutSeconds=15)
    $state=Get-Codex1BackendEnvironment -RootProcessId $RootProcessId -ProfileDir $ProfileDir -ProxyPort $ProxyPort -TimeZone $TimeZone -WaitSeconds $TimeoutSeconds
    if($state.Status -eq 'ready'){return}
    if($state.Status -eq 'mismatch'){throw '实例后台的代理、时区或资料目录与所选环境不一致。'}
    if($state.Status -eq 'pending'){
        throw [Management.Automation.ErrorRecord]::new([TimeoutException]::new('窗口已打开，后台尚未就绪，可在助手中刷新状态。'),'CodexBackendPending',[Management.Automation.ErrorCategory]::OperationTimeout,$RootProcessId)
    }
    throw '无法核验实例后台环境。'
}

function Get-CodexDesktopProcessStamp {
    $processes=@()
    try {
        $processes=[Diagnostics.Process]::GetProcessesByName('ChatGPT')
        $identities=@(foreach($process in $processes){
            '{0}:{1}' -f $process.Id,$process.StartTime.ToUniversalTime().Ticks
        })
        return (($identities | Sort-Object) -join ',')
    } catch {
        return $null
    } finally {
        foreach($process in $processes){$process.Dispose()}
    }
}

function Get-CodexForegroundLifecycleStatus {
    param([string]$ProfileDir,[hashtable]$Cache)
    if($null -eq $Cache){return (Get-Codex1LifecycleStatus -ProfileDir $ProfileDir)}
    $stamp=Get-CodexDesktopProcessStamp
    $now=[DateTime]::UtcNow
    if($Cache.State -and $null -ne $stamp -and $Cache.Stamp -ceq $stamp -and $Cache.ProfileDir -ieq $ProfileDir -and
        $now -ge $Cache.ObservedAt -and ($now-$Cache.ObservedAt).TotalSeconds -lt 20){
        $roots=$Cache.State.MainProcesses
        $visible=$false
        foreach($root in $roots){
            if(Test-Codex1VisibleMainWindow (Get-Codex1ProcessIdentity $root)){$visible=$true;break}
        }
        return [pscustomobject]@{Running=$Cache.State.Running;MainProcesses=$roots;BackgroundOnly=($roots.Count -gt 0 -and -not $visible)}
    }
    $state=Get-Codex1LifecycleStatus -ProfileDir $ProfileDir
    $Cache.Clear()
    if($null -ne $stamp -and $stamp -ceq (Get-CodexDesktopProcessStamp)){
        $Cache.Stamp=$stamp
        $Cache.ProfileDir=$ProfileDir
        $Cache.ObservedAt=$now
        $Cache.State=$state
    }
    $state
}

function Get-CodexAssistantRunState {
    param([string]$ProfileDir, [string]$InstanceName, [hashtable]$LifecycleCache)
    $lifecycle=Get-CodexForegroundLifecycleStatus -ProfileDir $ProfileDir -Cache $LifecycleCache
    $roots=@($lifecycle.MainProcesses|Where-Object {$_}|Sort-Object ProcessId)
    $result=[ordered]@{
        ProfileDir=$ProfileDir; Status='stopped'; Kind='Neutral'; RootCount=$roots.Count
        Running=([bool]$lifecycle.Running -or $roots.Count -gt 0); BackgroundOnly=([bool]$lifecycle.BackgroundOnly -or ($lifecycle.Running -and -not $roots.Count))
        Title="$InstanceName 已关闭"; Detail='选择线路后即可启动。'; Signature='stopped'
    }
    if ($roots.Count -gt 1) {
        $routes=@(foreach ($root in $roots) {
            $proxy=Get-Codex1CommandLineValue -CommandLine $root.CommandLine -Argument 'proxy-server'
            "PID $($root.ProcessId) · $(if($proxy){$proxy}else{'系统代理'})"
        })
        $result.Status='duplicate';$result.Kind='Error'
        $result.Title="发现重复实例 · $InstanceName（$($roots.Count) 个）"
        $result.Detail=($routes -join "`n")+"`n"+('请关闭 {0} 后重新启动。' -f $InstanceName)
        $result.Signature='duplicate:'+($roots.ProcessId -join ',')
        return [pscustomobject]$result
    }
    if (-not $roots.Count) {
        if ($lifecycle.Running) {
            $result.Status='residual';$result.Kind='Error';$result.Title="$InstanceName 仍有后台进程";$result.Detail='请先退出此实例的后台，再重新启动。';$result.Signature='residual'
        }
        return [pscustomobject]$result
    }
    $root=$roots[0]
    $result.Signature='system:'+$root.ProcessId
    $activity=if($result.BackgroundOnly){'后台运行'}else{'运行中'}
    $result.Status='system';$result.Title="$activity · $InstanceName · 系统代理"
    $result.Detail="PID $($root.ProcessId) · 当前窗口未使用助手的独立线路。"
    $proxy=Get-Codex1CommandLineValue -CommandLine $root.CommandLine -Argument 'proxy-server'
    if (-not $proxy) { return [pscustomobject]$result }
    $uri=$null
    if (-not [Uri]::TryCreate($proxy,[UriKind]::Absolute,[ref]$uri) -or $uri.Host -ne '127.0.0.1' -or $uri.UserInfo) {
        $result.Kind='Error';$result.Status='unverified';$result.Title="运行中 · $InstanceName · 代理待核对";return [pscustomobject]$result
    }
    $ready=$null
    $rootStarted=([datetime]$root.CreationDate).ToUniversalTime()
    $sessions=Get-Item -LiteralPath (Join-Path $ProfileDir 'clash-runtime\sessions') -Force -ErrorAction SilentlyContinue
    $folders=if($sessions -and $sessions.PSIsContainer -and -not ($sessions.Attributes -band [IO.FileAttributes]::ReparsePoint)){
        Get-ChildItem -LiteralPath $sessions.FullName -Directory -ErrorAction SilentlyContinue
    }
    foreach ($folder in $folders) {
        $identifier=[guid]::Empty
        if(($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not [guid]::TryParseExact($folder.Name,'D',[ref]$identifier)){continue}
        try {
            $ackFile=Get-Item -LiteralPath (Join-Path $folder.FullName 'owner-ack.json') -Force -ErrorAction Stop
            if($ackFile.PSIsContainer -or ($ackFile.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $ackFile.LastWriteTimeUtc -lt $rootStarted){continue}
            $ack=Get-Content -LiteralPath $ackFile.FullName -Raw -Encoding UTF8|ConvertFrom-Json
            if($ack.pid -ne $root.ProcessId){continue}
            $file=Get-Item -LiteralPath (Join-Path $folder.FullName 'ready.json') -Force -ErrorAction Stop
            if($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){continue}
            $value=Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8|ConvertFrom-Json
            if($value.Port -ne $uri.Port){continue}
            $engineIds=if($value.EnginePids){@($value.EnginePids)}else{@($value.EnginePid)}
            if (-not (Get-Process -Id $value.SupervisorPid -ErrorAction SilentlyContinue) -or @($engineIds|Where-Object {-not (Get-Process -Id $_ -ErrorAction SilentlyContinue)}).Count) { continue }
            $ready=$value;break
        } catch { continue }
    }
    if (-not $ready) {
        $result.Status='unverified';$result.Kind='Error';$result.Title="运行中 · $InstanceName · 线路归属待核对";$result.Detail="PID $($root.ProcessId) · $proxy";$result.Signature='unverified:'+$root.ProcessId;return [pscustomobject]$result
    }
    $layout=Get-Codex1InstanceLayout -ProfileDir $ProfileDir
    $data=Get-Codex1UserDataDirectory $root.CommandLine
    $policy=Join-Path (Split-Path -Parent $PSScriptRoot) 'proxy\routing-rules.json'
    $latest=(Get-FileHash -LiteralPath $policy -Algorithm SHA256).Hash
    $current=$ready.RoutingSha256 -and $ready.RoutingSha256 -ieq $latest
    $runtime=Get-Content -LiteralPath (Join-Path $ProfileDir 'codex1-runtime.json') -Raw -Encoding UTF8|ConvertFrom-Json
    $backend=Get-Codex1BackendEnvironment -RootProcessId $root.ProcessId -ProfileDir $ProfileDir -ProxyPort $ready.Port -TimeZone $runtime.timezone
    $backendCurrent=$backend.Status -eq 'ready'
    $result.Status='managed';$result.Kind='Success';$result.Title="运行中 · $InstanceName · $($ready.Label)"
    $result.Detail="PID $($root.ProcessId) · 127.0.0.1:$($ready.Port) · 分流 $($ready.RoutingVersion)"
    $result.Signature="managed:$($root.ProcessId):$($ready.Port):$($ready.RoutingSha256):$data"
    if (-not $current -or $data -ine $layout.AppDataDir -or $backend.Status -eq 'mismatch') {
        $result.Status='outdated';$result.Kind='Error';$result.Title="需要重新启动 · $InstanceName"
        $result.Detail+=if(-not $backendCurrent){"`n后台代理、时区或隔离环境尚未通过校验，请退出实例后重新启动。"}else{"`n当前进程使用旧的启动目录或分流配置，请关闭后从助手重新启动。"}
    } elseif(-not $backendCurrent) {
        $result.Status=if($backend.Status -eq 'pending'){'initializing'}else{'unverified'}
        $result.Kind=if($backend.Status -eq 'pending'){'Busy'}else{'Error'}
        $result.Title=if($backend.Status -eq 'pending'){"后台初始化中 · $InstanceName"}else{"后台环境待核对 · $InstanceName"}
        $result.Detail+="`n请稍后刷新，后台校验完成后会显示运行状态。"
    } elseif ($lifecycle.BackgroundOnly) {
        $result.Title="后台运行 · $InstanceName · $($ready.Label)"
    }
    if ($result.Status -eq 'managed' -and $backend.Mode -eq 'basic') {
        $activity=if($lifecycle.BackgroundOnly){'后台运行'}else{'运行中'}
        $result.Title="$activity · $InstanceName · 保底模式 · $($ready.Label)"
        $result.Detail+="`n使用基础后台和系统时区。"
    }
    $result.Signature+=':'+$result.Status+':'+$latest+':'+$backend.Status+':'+$backend.Mode+':'+[bool]$lifecycle.BackgroundOnly
    [pscustomobject]$result
}
