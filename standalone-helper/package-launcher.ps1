function Get-CodexPackageHelper {
    $activation = Join-Path $PSScriptRoot 'package-launcher-active.json'
    if (-not (Test-Path -LiteralPath $activation -PathType Leaf)) {
        return Join-Path $PSScriptRoot 'target\release\codex-instance-helper.exe'
    }
    $state = Get-Content -LiteralPath $activation -Raw -Encoding UTF8 | ConvertFrom-Json
    $owner = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'package-launchers')).TrimEnd('\') + '\'
    $path = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $state.relative_path))
    if ($state.schema_version -ne 1 -or -not $path.StartsWith($owner,[StringComparison]::OrdinalIgnoreCase)) {
        throw '包启动助手的启用配置无效。'
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $state.sha256) {
        throw '已启用的包启动助手缺失或校验失败，请重新运行源码同步更新。'
    }
    return $path
}

function Invoke-CodexPackageRequest {
    param([Parameter(Mandatory=$true)]$Request,[Parameter(Mandatory=$true)][string]$Helper)
    $payload=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Request|ConvertTo-Json -Depth 8 -Compress)))
    if($payload.Length -gt 30000){throw '应用包启动参数超出支持长度。'}
    Invoke-CommandInDesktopPackage -PackageFamilyName $Request.family_name -AppId $Request.app_id -PreventBreakaway -Command $Helper -Args "--codex-instance-launch $payload" | Out-Null
    $deadline=[DateTime]::UtcNow.AddSeconds(10)
    while(-not [IO.File]::Exists($Request.result_path) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50}
    if(-not [IO.File]::Exists($Request.result_path)){throw '官方启动入口未返回回执，请先核对实例状态。'}
    $receipt=Get-Content -LiteralPath $Request.result_path -Raw -Encoding UTF8|ConvertFrom-Json
    if($receipt.nonce -cne $Request.nonce -or -not $receipt.reply.status){throw '应用包启动回执与本次请求不匹配。'}
    if($receipt.reply.status -eq 'entry_stale' -and $receipt.reply.PSObject.Properties['pid']){
        throw '应用包启动回执的状态和进程记录不一致。'
    }
    $receipt.reply
}
