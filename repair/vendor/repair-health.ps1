function Repair-CodexNativeProxy {
    param([string]$ConfigRoot,[bool]$AllowWrite,[Uri]$ProxyUri)
    $path = Join-Path $ConfigRoot '.env'
    $before = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) } else { '' }
    $begin = '# BEGIN Codex manual repair proxy'
    $end = '# END Codex manual repair proxy'
    $blockPattern = '(?ms)^' + [regex]::Escape($begin) + '\r?\n.*?^' + [regex]::Escape($end) + '(?:\r?\n|\z)'
    $blocks = [regex]::Matches($before,$blockPattern)
    if ($blocks.Count -gt 1 -or ($before.Contains($begin) -and $blocks.Count -eq 0)) { throw '.env 中的代理配置标记不完整，已保留原文件。' }
    $outside = [regex]::Replace($before,$blockPattern,'')
    if ($outside -match '(?im)^\s*(?:export\s+)?(?:http_proxy|https_proxy|all_proxy|no_proxy)\s*=') {
        Add-RepairResult '原生请求代理' attention '.env 已有自定义代理，已保留；请核对该代理是否可用。'
        return
    }
    if ($null -eq $ProxyUri) {
        $target = [Uri]'https://chatgpt.com/'
        $route = [Net.WebRequest]::GetSystemWebProxy().GetProxy($target)
        if ($route -ne $target) { $ProxyUri = $route }
    }
    if ($null -eq $ProxyUri) {
        if ($blocks.Count -eq 0) { Add-RepairResult '原生请求代理' ok '当前系统没有显式代理配置。'; return }
        $after = $outside
        $message = '系统已停用代理，已移除本工具此前写入的代理配置。'
    }
    else {
        if ($ProxyUri.Scheme -ne 'http' -or -not $ProxyUri.IsLoopback -or $ProxyUri.UserInfo -or $ProxyUri.AbsolutePath -ne '/' -or $ProxyUri.Query -or $ProxyUri.Fragment) {
            Add-RepairResult '原生请求代理' attention '当前代理不是本机 HTTP 入口，请按代理软件说明配置原生请求。'; return
        }
        $socket = New-Object Net.Sockets.TcpClient
        try {
            $pending = $socket.BeginConnect($ProxyUri.Host,$ProxyUri.Port,$null,$null)
            if (-not $pending.AsyncWaitHandle.WaitOne(1500)) { throw '本机代理端口连接超时，请先启动代理软件。' }
            $socket.EndConnect($pending)
        }
        finally { $socket.Close() }
        $url = $ProxyUri.GetLeftPart([UriPartial]::Authority)
        $block = $begin + "`nHTTP_PROXY=$url`nHTTPS_PROXY=$url`nALL_PROXY=$url`nNO_PROXY=localhost,127.0.0.1,::1`n" + $end + "`n"
        if ($blocks.Count -eq 1) { $after = [regex]::Replace($before,$blockPattern,[Text.RegularExpressions.MatchEvaluator]{ param($m) $block }) }
        else { $after = $before + $(if ($before.Length -gt 0 -and -not $before.EndsWith("`n")) { "`n" } else { '' }) + $block }
        $message = '已让 Codex 原生请求使用当前本机系统代理；正常退出并重新打开 Codex 后生效。'
    }
    if ($after -ceq $before) { Add-RepairResult '原生请求代理' ok '原生请求代理配置已与当前系统代理一致；是否仍超时需结合重启后的会话确认。'; return }
    if (-not $AllowWrite) { Add-RepairResult '原生请求代理' attention '原生请求尚未同步当前系统代理；请退出 Codex 后再次运行修复。'; return }
    if ([IO.File]::Exists($path)) { Write-RepairText -Path $path -Text $after -ExpectedText $before }
    else {
        $temporary = $path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [IO.File]::WriteAllText($temporary,$after,(New-Object Text.UTF8Encoding($false)))
            [IO.File]::Move($temporary,$path)
        }
        finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
        [void]$script:RepairBackups.Add([pscustomobject]@{Original=$path;Backup=$null;Kind='new_proxy_env'})
    }
    Add-RepairResult '原生请求代理' fixed $message
}

function Test-CodexRecentTransport {
    param([string]$ConfigRoot)
    $database = Join-Path $ConfigRoot 'logs_2.sqlite'
    if (-not [IO.File]::Exists($database)) {
        Add-RepairResult '会话长连接' attention '未找到本地连接日志，本次未完成模型连接诊断。'
        return
    }
    $since = [DateTimeOffset]::UtcNow.AddHours(-2).ToUnixTimeSeconds()
    # Use the indexed time window so unrelated log volume cannot hide recent failures.
    # Model retries and explicit HTTP fallback are separate from normal connection reuse
    # and the desktop remote-control WebSocket. Raw log text stays out of reports.
    $sql = "SELECT ts,target,feedback_log_body,thread_id FROM logs WHERE ts >= $since AND (target='codex_core::responses_retry' OR (target='codex_core::client' AND feedback_log_body LIKE '%falling back to HTTP%')) ORDER BY ts DESC,ts_nanos DESC,id DESC"
    $events = [CodexRepair.Sqlite]::Query($database,$sql)
    if ($events.Count -gt 0) {
        $counts = [ordered]@{ '连接超时'=0; 'TLS/EOF 提前关闭'=0; '连接重置'=0; 'WebSocket 提前关闭'=0; '其他连接重试'=0 }
        $threads = New-Object 'System.Collections.Generic.HashSet[string]'
        $retries = 0; $fallbacks = 0
        foreach ($event in $events) {
            if ($event['thread_id']) { [void]$threads.Add([string]$event['thread_id']) }
            if ($event['target'] -eq 'codex_core::client') { $fallbacks++; continue }
            $retries++
            $errorText = [string]$event['feedback_log_body']
            if ($errorText -match '(?s)sampling_error=(?<error>.*)$') { $errorText = $Matches['error'] }
            $category = if ($errorText -match '(?i)timed?\s*out|timeout|os error 10060|连接超时|请求超时') { '连接超时' }
                elseif ($errorText -match '(?i)close_notify|unexpected[ _-]*eof|TLS.*(?:closed|关闭)') { 'TLS/EOF 提前关闭' }
                elseif ($errorText -match '(?i)os error 10054|connection[ _-]*reset|远程主机强迫关闭') { '连接重置' }
                elseif ($errorText -match '(?i)web\s*socket.*(?:clos|disconnect|1006)|response\.completed') { 'WebSocket 提前关闭' }
                else { '其他连接重试' }
            $counts[$category]++
        }
        $details = @($counts.GetEnumerator() | Where-Object { $_.Value -gt 0 } | ForEach-Object { '{0} {1} 次' -f $_.Key,$_.Value })
        $retrySummary = if ($details.Count -gt 0) { '模型连接重试 {0} 次（{1}）' -f $retries,($details -join '、') } else { '模型连接重试 0 次' }
        $threadSummary = if ($threads.Count -gt 0) { '涉及 {0} 个会话，' -f $threads.Count } else { '' }
        $last = [DateTimeOffset]::FromUnixTimeSeconds([long]$events[0]['ts']).ToLocalTime().ToString('HH:mm:ss')
        Add-RepairResult '会话长连接' attention ('最近两小时发现{0}、退回 HTTP {1} 次；{2}最近一次 {3}。请结合出错时的代理状态，在新测试会话核对持续连接和自动重连。' -f $retrySummary,$fallbacks,$threadSummary,$last)
    }
    else { Add-RepairResult '会话长连接' ok '最近两小时的本地日志未发现模型连接重试或退回 HTTP。' }
}

function Test-CodexModelAvailability {
    param([string]$ConfigRoot)
    $database = Join-Path $ConfigRoot 'logs_2.sqlite'
    if (-not [IO.File]::Exists($database)) {
        Add-RepairResult '模型可用性' attention '未找到本地连接日志，本次未完成容量、模型列表和 429 诊断。'
        return
    }
    $since = [DateTimeOffset]::UtcNow.AddHours(-2).ToUnixTimeSeconds()
    # Keep raw bodies local. The indexed time window limits the read before classification.
    $sql = "SELECT ts,target,feedback_log_body,thread_id FROM logs WHERE ts >= $since ORDER BY ts DESC,ts_nanos DESC,id DESC"
    $events = [CodexRepair.Sqlite]::Query($database,$sql)
    $counts = [ordered]@{ 'at_capacity'=0; '模型列表刷新超时'=0; '模型列表刷新失败'=0; 'HTTP 429'=0 }
    $threads = New-Object 'System.Collections.Generic.HashSet[string]'
    $latest = $null
    foreach ($event in $events) {
        $target = [string]$event['target']
        if ($target -match '(?i)feedback') { continue }
        $errorText = [string]$event['feedback_log_body']
        if ([string]::IsNullOrWhiteSpace($errorText)) { continue }
        $isCapacity = $errorText -match '(?i)at[_ -]?capacity|selected model is at capacity'
        $isRefreshTimeout = $errorText -match '(?i)(?:failed to refresh available models|refresh available models|available models).*(?:timed?\s*out|timeout|超时)|(?:timed?\s*out|timeout|超时).*(?:available models|models_manager)'
        $isRefreshFailure = (-not $isRefreshTimeout) -and ($errorText -match '(?i)failed to refresh available models|refresh available models.*(?:failed|error)|available models.*(?:failed|error)')
        # Quota notifications, request IDs and timing values are not HTTP failures.
        $is429 = $errorText -match '(?i)\b(?:HTTP(?:/\d+(?:\.\d+)?)?|status(?:[ _-]?code)?)\b[^\r\n\d]{0,20}429\b|\btoo[ _-]+many[ _-]+requests\b|\brate[ _-]+limit[ _-]+exceeded\b'
        if (-not ($isCapacity -or $isRefreshTimeout -or $isRefreshFailure -or $is429)) { continue }
        if ($event['thread_id']) { [void]$threads.Add([string]$event['thread_id']) }
        if ($null -eq $latest) { $latest = [long]$event['ts'] }
        if ($isCapacity) { $counts['at_capacity']++ }
        if ($isRefreshTimeout) { $counts['模型列表刷新超时']++ }
        elseif ($isRefreshFailure) { $counts['模型列表刷新失败']++ }
        if ($is429) { $counts['HTTP 429']++ }
    }
    $hits = @($counts.GetEnumerator() | Where-Object { $_.Value -gt 0 })
    if ($hits.Count -eq 0) {
        Add-RepairResult '模型可用性' ok '最近两小时的本地日志未发现 at_capacity、模型列表刷新超时、模型列表刷新失败或 HTTP 429。'
        return
    }
    $details = @($hits | ForEach-Object { '{0} {1} 次' -f $_.Key,$_.Value })
    $threadSummary = if ($threads.Count -gt 0) { '涉及 {0} 个会话，' -f $threads.Count } else { '' }
    $last = [DateTimeOffset]::FromUnixTimeSeconds($latest).ToLocalTime().ToString('HH:mm:ss')
    Add-RepairResult '模型可用性' attention ('最近两小时本地日志记录：{0}；{1}最近一次 {2}。' -f ($details -join '、'),$threadSummary,$last)
}

function Test-CodexResourceUse {
    $all = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $ids = New-Object 'System.Collections.Generic.HashSet[uint32]'
    foreach ($p in $all) {
        if (($p.Name -eq 'ChatGPT.exe' -and $p.ExecutablePath -match '(?i)[\\/]OpenAI\.Codex_[^\\/]+[\\/]') -or ($p.Name -eq 'codex.exe' -and $p.ExecutablePath -match '(?i)[\\/]OpenAI[\\/]Codex[\\/]bin[\\/]')) { [void]$ids.Add([uint32]$p.ProcessId) }
    }
    do {
        $changed = $false
        foreach ($p in $all) { if ($ids.Contains([uint32]$p.ParentProcessId) -and $ids.Add([uint32]$p.ProcessId)) { $changed = $true } }
    } while ($changed)
    $owned = @($all | Where-Object { $ids.Contains([uint32]$_.ProcessId) })
    $bytes = ($owned | Measure-Object WorkingSetSize -Sum).Sum
    $nodes = @($owned | Where-Object { $_.Name -in @('node.exe','node_repl.exe') }).Count
    $state = if ($bytes -ge 4GB -or $nodes -ge 30) { 'attention' } else { 'ok' }
    $message = 'Codex 及子进程 {0} 个，工作集约 {1:N1} GB，其中 Node 工具进程 {2} 个。' -f $owned.Count,($bytes/1GB),$nodes
    if ($state -eq 'attention') { $message += '请等待正在运行的任务结束，再正常退出 Codex 并重开，释放累计的工具进程。' }
    Add-RepairResult '后台占用' $state $message
}
