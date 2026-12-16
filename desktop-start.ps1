param([switch]$StartMinimized)

$ErrorActionPreference = 'Stop'
try {
    $ui = Join-Path $PSScriptRoot 'launcher-ui.ps1'
    if (-not (Test-Path -LiteralPath $ui -PathType Leaf)) { throw 'The launcher UI was not found.' }
    if ([Threading.Thread]::CurrentThread.ApartmentState -eq 'STA') {
        & $ui -StartMinimized:$StartMinimized
    } else {
        $options=@()
        if($StartMinimized){$options+='-StartMinimized'}
        & powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File $ui @options
        if ($LASTEXITCODE -ne 0) { throw "The launcher UI exited with code $LASTEXITCODE." }
    }
} catch {
    $reason = $_.Exception.Message
    if ($reason -match 'window is still running') {
        $message = 'Codex1 已经在运行。请先关闭 Codex1，再使用此图标启动。'
    } elseif ($reason -match 'proxy is not listening') {
        $message = 'Codex1 的代理未运行。请先打开 Cockpit，确保账号代理已启动。'
    } elseif ($reason -match 'adapter|source tag|Cargo|候选|启动环境') {
        $message = "Codex 版本适配器准备失败：`n$reason"
    } else {
        $message = "雪花Codex助手启动失败：`n$reason"
    }
    Add-Type -AssemblyName PresentationFramework
    [System.Windows.MessageBox]::Show($message, '雪花Codex助手', 'OK', 'Error') | Out-Null
    exit 1
}
