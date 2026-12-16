function Invoke-CodexAssistantCockpitAccountHelper {
    param([string]$Arguments)
    $root = Split-Path -Parent $PSScriptRoot
    $helper = Join-Path $root 'standalone-helper\seer-cockpit-accounts.exe'
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) {
        $helper = Join-Path $root '.runtime\cockpit-account-build\target\ci\seer-cockpit-accounts.exe'
    }
    $item = Get-Item -LiteralPath $helper -ErrorAction SilentlyContinue
    if (-not $item -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Cockpit 账号组件缺失，请更新雪花 Codex 助手。'
    }
    $info = [Diagnostics.ProcessStartInfo]::new($item.FullName, $Arguments)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $process = [Diagnostics.Process]::Start($info)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(5000)) {
            if (-not $process.HasExited) { $process.Kill() }
            throw 'Cockpit 账号组件响应超时，请稍后重试。'
        }
        $null = $errors.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw 'Cockpit 账号组件暂时不可用。' }
        $reply = $output.GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop
    } finally { $process.Dispose() }
    switch ($reply.status) {
        'ok'                  { return $reply }
        'index_unavailable'   { throw '无法读取 Cockpit 账号列表，请在 Cockpit 中检查账号。' }
        'account_missing'     { throw '该账号已从 Cockpit 移除，请重新选择。' }
        'account_unavailable' { throw '该账号的授权资料不可用，请在 Cockpit 中检查。' }
        'account_expired'     { throw '该账号的授权已过期或需要更新，请在 Cockpit 中更新后再选。' }
        'unsupported_account' { throw '请选择 Cockpit 中已授权的 ChatGPT 账号。' }
        'profile_auth_mode'   { throw '该实例配置为其他凭据存储或登录方式，需使用 ChatGPT 文件凭据。' }
        'profile_config'      { throw '无法读取此实例的配置，请先检查 config.toml。' }
        'unsafe_profile'      { throw '此实例的配置或凭据文件无法安全访问。' }
        'write_failed'        { throw '账号未应用，请检查此实例资料目录的写入权限。' }
        default               { throw 'Cockpit 账号组件未返回有效结果。' }
    }
}

function Get-CodexAssistantCockpitAccounts {
    $reply = Invoke-CodexAssistantCockpitAccountHelper 'list'
    $entries = @(
        foreach ($account in $reply.accounts) {
            if ($account.id -cmatch '^[A-Za-z0-9_-]{1,200}$' -and $account.label) {
                $plan = if ($account.plan -match '^[A-Za-z0-9 _-]{1,24}$') {
                    ' · ' + ([string]$account.plan).Replace('_',' ').ToUpperInvariant()
                }
                [pscustomobject]@{ Id = $account.id; Label = $account.label + $plan }
            }
        }
    )
    $entries | Group-Object -Property Label | ForEach-Object {
        $number = 0
        foreach ($entry in @($_.Group | Sort-Object Id)) {
            if ($_.Count -gt 1) { $entry.Label += ' · ' + (++$number) }
            $entry
        }
    }
}

function Set-CodexAssistantCockpitAccount {
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [Parameter(Mandatory)][string]$ExpectedProfile,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_-]{1,200}$')][string]$AccountId
    )
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'repair\status.ps1')
    $entries = @(Get-CodexAssistantInstances)
    $entry = $entries | Where-Object Id -CEQ $InstanceId
    if (-not $entry -or $entry.ProfileDir -ine $ExpectedProfile) {
        throw '所选实例的登记已变化，请重新选择。'
    }
    $profile = Get-CodexAssistantSafeProfilePath $entry.ProfileDir
    if ($entries | Where-Object { $_.Id -cne $InstanceId -and (Test-CodexAssistantPathOverlap $_.ProfileDir $profile) }) {
        throw '该资料目录与另一实例重叠，请检查实例登记。'
    }
    $lease = [Threading.Mutex]::new($false, (Get-CodexInstanceLockName -ProfileDir $profile))
    $held = $false
    try {
        try { $held = $lease.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw '所选实例正在启动或修复，请稍后再应用账号。' }
        $state = Get-Codex1RepairLifecycleStatus -ProfileDir $profile
        if ($state.Running -or $state.WriteBlocked) { throw "请先关闭 $($entry.Name) 及其后台，再应用账号。" }
        if (-not [IO.Directory]::Exists($profile)) { throw '此实例的资料目录不存在。' }
        $null = Assert-CodexInstanceStorage -ProfileDir $profile
        $null = Invoke-CodexAssistantCockpitAccountHelper ('apply "{0}" {1}' -f $profile, $AccountId)
    } finally {
        if ($held) { $lease.ReleaseMutex() }
        $lease.Dispose()
    }
}
