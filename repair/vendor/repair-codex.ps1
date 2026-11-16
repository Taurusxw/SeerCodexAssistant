[CmdletBinding()]
param(
    [switch]$NoPause,
    [switch]$SkipNetwork,
    [string]$ConfigRoot = $(if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }),
    [string]$ReportRoot = (Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\repair-reports')
)

$ErrorActionPreference = 'Stop'
$toolVersion = '1.1.6'
$script:RepairResults = New-Object 'System.Collections.Generic.List[object]'
$script:RepairBackups = New-Object 'System.Collections.Generic.List[object]'
$script:RepairRunRoot = Join-Path $ReportRoot ((Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0,6))
$ConfigRoot = [IO.Path]::GetFullPath($ConfigRoot)
$mutex = New-Object Threading.Mutex($false, 'Local\CodexManualRepair')
$acquired = $false; $package = $null; $runtime = $null; $cli = $null; $sandbox = $null; $history = $null; $projection = $null; $exitCode = 0; $fatalError = $null

try {
    try { $acquired = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) { throw '另一个修复窗口正在运行，请等待它完成。' }
    New-Item -ItemType Directory -Path $script:RepairRunRoot -Force | Out-Null
    . (Join-Path $PSScriptRoot 'repair-support.ps1')
    . (Join-Path $PSScriptRoot 'repair-history.ps1')
    . (Join-Path $PSScriptRoot 'repair-database.ps1')
    . (Join-Path $PSScriptRoot 'repair-health.ps1')
    . (Join-Path $PSScriptRoot 'repair-sandbox.ps1')
    . (Join-Path $PSScriptRoot 'runtime-cache.ps1')
    Write-Host ('Codex 一键检查与修复 v{0}' -f $toolVersion) -ForegroundColor Cyan
    Write-Host '正在检查当前安装版本。运行结束后即可关闭本窗口。'
    Write-Host ''
    $running = @(Get-RunningCodexDesktop)
    $allowWrite = $running.Count -eq 0
    if (-not $allowWrite) { Add-RepairResult '运行状态' ok 'Codex 正在运行，将保留会话文件和用户配置；需要修改时会提示先关闭 Codex。' }
    else { Add-RepairResult '运行状态' ok 'Codex 已关闭，可修复运行文件、配置路径和已确认的会话错误。' }

    try {
        $package = Get-CodexDesktopPackage
        $cli = Get-CodexDesktopBundledCliPath -Package $package
        if (-not $cli) { throw '当前版本的官方运行文件位置已变化，需要适配。' }
        $resources = Split-Path -Parent $cli
        $contract = Get-CodexResolverContract -Resources (Join-Path $package.InstallLocation 'app\resources')
        Add-RepairResult '安装版本' ok ('已识别 Codex {0}，按该版本的官方文件清单校验。' -f $package.Version)
        $options = @{ SourceDirectory = $resources; CliNames = $contract.CliNames }
        if (Test-Path -LiteralPath (Join-Path $resources 'cua_node\manifest.json')) { $options.IncludeNode = $true }
        if (Test-Path -LiteralPath (Join-Path $resources 'rg.exe')) { $options.IncludeRipgrep = $true }
        $runtime = Repair-CodexDesktopRuntimeCache @options
        $repaired = $runtime.RepairedFiles
        if ($null -ne $runtime.NodeRuntime) { $repaired += $runtime.NodeRuntime.RepairedFiles }
        if ($null -ne $runtime.RipgrepRuntime) { $repaired += $runtime.RipgrepRuntime.RepairedFiles }
        $state = if ($repaired -gt 0) { 'fixed' } else { 'ok' }
        Add-RepairResult '官方运行文件' $state ('已校验 CLI、Node/CUA 和搜索组件，补齐 {0} 个缺失或不一致的文件。' -f $repaired)
    }
    catch { Add-RepairResult '官方运行文件' attention $_.Exception.Message }

    try {
        $sandboxCli = if ($null -ne $runtime) { $runtime.Path } else { $cli }
        $sandbox = Repair-CodexSandbox -CliPath $sandboxCli -ConfigRoot $ConfigRoot -StateRoot (Join-Path $PSScriptRoot 'sandbox-state') -RunRoot $script:RepairRunRoot
    }
    catch { Add-RepairResult 'Windows 沙盒' failed $_.Exception.Message }

    try { Repair-NodeReplPaths -ConfigRoot $ConfigRoot -Runtime $runtime -AllowWrite ($allowWrite -and @(Get-RunningCodexDesktop).Count -eq 0) }
    catch { Add-RepairResult '用户配置' attention $_.Exception.Message }

    try {
        Disable-BrokenProviderSync -SettingsPath (Join-Path $env:USERPROFILE '.codex-session-delete\settings.json')
        $history = Repair-CodexHistory -ConfigRoot $ConfigRoot -AllowWrite $allowWrite
    }
    catch { Add-RepairResult '会话历史' attention $_.Exception.Message }
    try { $projection = Repair-CodexProjection -ConfigRoot $ConfigRoot -AllowWrite ($allowWrite -and @(Get-RunningCodexDesktop).Count -eq 0) }
    catch { Add-RepairResult '聊天分支缓存' attention $_.Exception.Message }
    try { Repair-CodexNativeProxy -ConfigRoot $ConfigRoot -AllowWrite $allowWrite }
    catch { Add-RepairResult '原生请求代理' attention $_.Exception.Message }
    try { Test-CodexRecentTransport -ConfigRoot $ConfigRoot }
    catch { Add-RepairResult '会话长连接' attention ('无法读取当前版本的连接日志：' + $_.Exception.Message) }
    try { Test-CodexModelAvailability -ConfigRoot $ConfigRoot }
    catch { Add-RepairResult '模型可用性' attention ('无法读取当前版本的容量和模型列表日志：' + $_.Exception.Message) }
    try { Test-CodexResourceUse }
    catch { Add-RepairResult '后台占用' attention $_.Exception.Message }

    try {
        $authPath = Join-Path $ConfigRoot 'auth.json'
        if ([IO.File]::Exists($authPath)) {
            $auth = [IO.File]::ReadAllText($authPath) | ConvertFrom-Json
            if ($auth.PSObject.Properties['tokens'] -and $auth.tokens) { Add-RepairResult '登录信息' ok '本地账号凭据存在，已保留；账号是否有效需在客户端确认。' }
            elseif ($auth.PSObject.Properties['OPENAI_API_KEY'] -and $auth.OPENAI_API_KEY) { Add-RepairResult '登录信息' ok '本地 API 凭据存在，已保留。' }
            else { Add-RepairResult '登录信息' attention '未识别到本地登录凭据，请通过原有入口登录。' }
        }
        else { Add-RepairResult '登录信息' attention '没有本地 auth.json；请通过 Cockpit 或 Codex 原有登录入口确认账号。' }
    }
    catch { Add-RepairResult '登录信息' attention '本地登录文件无法解析，已保留原文件，请通过原有入口重新登录。' }

    if (-not $SkipNetwork) {
        try { Test-CodexConnection } catch { Add-RepairResult '网络入口' attention $_.Exception.Message }
    }
    $remaining = @($script:RepairResults | Where-Object { $_.State -in @('attention','failed') }).Count
    $exitCode = if ($remaining -gt 0) { 2 } else { 0 }
}
catch {
    $exitCode = 1
    $fatalError = $_.Exception.Message
    Write-Host ('修复未完成：{0}' -f $fatalError) -ForegroundColor Red
}
finally {
    if ($acquired -and [IO.Directory]::Exists($script:RepairRunRoot)) {
        $report = [ordered]@{
            ToolVersion = $toolVersion; CheckedAt = [DateTime]::Now.ToString('o'); ConfigRoot = $ConfigRoot
            PackageVersion = $(if ($null -ne $package) { [string]$package.Version } else { $null })
            Results = @($script:RepairResults.ToArray()); Backups = @($script:RepairBackups.ToArray()); History = $history; Projection = $projection; Sandbox = $sandbox; ExitCode = $exitCode; FatalError = $fatalError
        }
        $encoding = New-Object Text.UTF8Encoding($true)
        [IO.File]::WriteAllText((Join-Path $script:RepairRunRoot 'report.json'), ($report | ConvertTo-Json -Depth 10), $encoding)
        $lines = @('Codex 检查与修复记录', ('检查时间：' + $report.CheckedAt), ('Codex 版本：' + $report.PackageVersion), '')
        $labels = @{ok='正常';fixed='已修复';attention='待处理';failed='失败'}
        foreach ($item in $script:RepairResults) { $lines += '[{0}] {1}：{2}' -f $labels[$item.State],$item.Name,$item.Message }
        if ($fatalError) { $lines += '修复未完成：' + $fatalError }
        $lines += ''; $lines += '修改前的配置和会话备份与本记录保存在同一目录。'
        [IO.File]::WriteAllLines((Join-Path $script:RepairRunRoot '检查结果.txt'), [string[]]$lines, $encoding)
        Write-Host ''; Write-Host ('检查记录：{0}' -f (Join-Path $script:RepairRunRoot '检查结果.txt'))
        $fixedCount = @($script:RepairResults | Where-Object { $_.State -eq 'fixed' }).Count
        $pendingCount = @($script:RepairResults | Where-Object { $_.State -in @('attention','failed') }).Count
        Write-Host ('检查结束：已修复 {0} 项，待处理 {1} 项。' -f $fixedCount,$pendingCount)
        Write-Host '关闭本窗口后，可通过 Cockpit 或原有入口打开 Codex。'
    }
    if ($acquired) { $mutex.ReleaseMutex() }; $mutex.Dispose()
    if (-not $NoPause) { $null = Read-Host '按回车关闭窗口' }
}
exit $exitCode
