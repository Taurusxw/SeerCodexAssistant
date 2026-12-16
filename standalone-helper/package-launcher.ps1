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
    $wireRequest=[ordered]@{}
    foreach($field in $Request.Keys){$wireRequest[$field]=$Request[$field]}
    if(-not $Request.verify_only){$wireRequest.launch_owner_pid=$PID}
    $payload=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($wireRequest|ConvertTo-Json -Depth 8 -Compress)))
    if($payload.Length -gt 30000){throw '应用包启动参数超出支持长度。'}
    $claim=@{}
    $confirming=$false
    $completed=$false
    try {
        $argument='--codex-instance-launch'
        if(-not $Request.verify_only){
            $argument='--codex-instance-launch-claimed'
            $prefix='Local\SeerCodexLaunch-'+$Request.nonce
            foreach($signal in @('Cancel','Accept','Complete')){
                $created=$false
                $claim[$signal]=[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,"$prefix-$signal",[ref]$created)
                if(-not $created){throw '应用包启动请求标识已被占用。'}
            }
            $created=$false
            $claim.Gate=[Threading.Mutex]::new($false,"$prefix-Gate",[ref]$created)
            if(-not $created){throw '应用包启动请求标识已被占用。'}
        }
        Invoke-CommandInDesktopPackage -PackageFamilyName $Request.family_name -AppId $Request.app_id -PreventBreakaway -Command $Helper -Args "$argument $payload" -ErrorAction Stop | Out-Null
        $deadline=[DateTime]::UtcNow.AddSeconds(10)
        while(-not [IO.File]::Exists($Request.result_path) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50}
        if(-not [IO.File]::Exists($Request.result_path)){throw '官方启动入口未返回回执。'}
        $receipt=Get-Content -LiteralPath $Request.result_path -Raw -Encoding UTF8 -ErrorAction Stop|ConvertFrom-Json -ErrorAction Stop
        if($receipt.nonce -cne $Request.nonce -or -not $receipt.reply.status){throw '应用包启动回执与本次请求不匹配。'}
        if($receipt.reply.status -eq 'entry_stale' -and $receipt.reply.PSObject.Properties['pid']){
            throw '应用包启动回执的状态和进程记录不一致。'
        }
        if(-not $Request.verify_only -and $receipt.reply.status -eq 'awaiting_claim'){
            if(($receipt.reply.pid -isnot [int] -and $receipt.reply.pid -isnot [long]) -or $receipt.reply.pid -le 0 -or $receipt.reply.pid -gt [uint32]::MaxValue){
                throw '应用包启动回执缺少有效的进程编号。'
            }
            $confirming=$true
            [void]$claim.Accept.Set()
            $completed=$claim.Complete.WaitOne(2000)
            if(-not $completed){
                # Check once more with the same gate the helper uses to resume.
                try { [void]$claim.Gate.WaitOne() } catch [Threading.AbandonedMutexException] {}
                try {
                    $completed=$claim.Complete.WaitOne(0)
                    if(-not $completed){[void]$claim.Cancel.Set()}
                } finally { $claim.Gate.ReleaseMutex() }
            }
            if(-not $completed){throw '应用包启动助手未确认恢复本次进程。'}
            $receipt.reply.status='spawned'
        } elseif ($receipt.reply.status -in @('awaiting_claim','spawned','suspended')){
            throw '应用包启动助手返回了不受支持的回执状态。'
        }
        $receipt.reply
    } finally {
        try {
            if($claim.Gate -and -not $completed){
                if($confirming){
                    try { [void]$claim.Gate.WaitOne() } catch [Threading.AbandonedMutexException] {}
                    try { [void]$claim.Cancel.Set() } finally { $claim.Gate.ReleaseMutex() }
                } else { [void]$claim.Cancel.Set() }
            }
        } finally {
            foreach($handle in $claim.Values){$handle.Dispose()}
        }
    }
}
