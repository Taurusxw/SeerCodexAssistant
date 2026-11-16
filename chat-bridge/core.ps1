function Get-ChatBridgePaths {
    $root=Split-Path -Parent $PSScriptRoot
    [pscustomobject]@{
        Root=$root
        Manager=(Join-Path $PSScriptRoot 'manager.py')
        State=(Join-Path $env:LOCALAPPDATA 'SeerCodexAssistant\chat-bridge\codex1\managed')
    }
}

function Invoke-ChatBridgeCommand {
    param([ValidateSet('start','restore','stop','status','verify','reconnect','save-tunnel')][string]$Action,[string]$InputJson='',[ValidateRange(1,300)][int]$TimeoutSeconds=90)
    $paths=Get-ChatBridgePaths
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=Get-CodexAssistantPython
    $info.Arguments='-X utf8 -B "'+$paths.Manager+'" '+$Action
    $info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true;$info.RedirectStandardInput=$true
    $info.StandardOutputEncoding=New-Object Text.UTF8Encoding($false)
    $info.StandardErrorEncoding=New-Object Text.UTF8Encoding($false)
    $process=New-Object Diagnostics.Process
    $process.StartInfo=$info
    try{
        $null=$process.Start()
        if($InputJson){$process.StandardInput.WriteLine($InputJson)}
        $process.StandardInput.Close()
        $outputTask=$process.StandardOutput.ReadToEndAsync()
        $errorTask=$process.StandardError.ReadToEndAsync()
        if(-not $process.WaitForExit($TimeoutSeconds*1000)){
            $process.Kill()
            $null=$process.WaitForExit(5000)
            throw '本次接入操作等待超时，请检查连接状态后重试。'
        }
        $output=$outputTask.GetAwaiter().GetResult()
        $null=$errorTask.GetAwaiter().GetResult()
        try{$result=$output|ConvertFrom-Json}catch{throw '接入服务未返回有效状态，请查看本地服务日志。'}
        if($process.ExitCode -ne 0){throw $(if($result.error){[string]$result.error}else{'接入服务操作未完成。'})}
        return $result
    }finally{$process.Dispose()}
}

function Read-ChatBridgeState {
    param([string]$StateDirectory=(Get-ChatBridgePaths).State)
    $value=[pscustomobject]@{phase='stopped';local_ready=$false;tunnel_ready=$false;running=$false;error='';tunnel_id='';tunnel_configured=$false;chat_verified=$false}
    $path=Join-Path $StateDirectory 'status.json'
    if(Test-Path -LiteralPath $path){
        try{
            $saved=Get-Content -LiteralPath $path -Raw -Encoding UTF8|ConvertFrom-Json
            foreach($field in @('pid','created','phase','local_ready','tunnel_ready','error')){
                if(-not $saved.PSObject.Properties[$field]){throw '接入状态字段不完整。'}
            }
            $process=Get-Process -Id $saved.pid -ErrorAction SilentlyContinue
            $created=if($process){($process.StartTime.ToUniversalTime()-[datetime]'1970-01-01').TotalSeconds}else{0}
            $live=$process -and [math]::Abs($created-[double]$saved.created) -lt 0.01
            $saved|Add-Member -NotePropertyName running -NotePropertyValue ([bool]$live) -Force
            if(-not $live){$saved.local_ready=$false;$saved.tunnel_ready=$false;$saved.phase=if($saved.error){'failed'}else{'stopped'}}
            $value=$saved
        }catch{$value.phase='unreadable';$value.error='接入状态暂时无法读取，请点击“检查连接”。'}
    }
    $value|Add-Member -NotePropertyName tunnel_configured -NotePropertyValue $false -Force
    $value|Add-Member -NotePropertyName chat_verified -NotePropertyValue $false -Force
    $tunnel=Join-Path $StateDirectory 'tunnel.json'
    $pending=Join-Path $StateDirectory 'pending-tunnel.json'
    if(-not (Test-Path -LiteralPath $tunnel) -and (Test-Path -LiteralPath $pending)){
        try{$draft=Get-Content -LiteralPath $pending -Raw -Encoding UTF8|ConvertFrom-Json;$value|Add-Member -NotePropertyName tunnel_id -NotePropertyValue ([string]$draft.tunnel_id) -Force}catch{}
    }
    if(Test-Path -LiteralPath $tunnel){
        try{$id=[string](Get-Content -LiteralPath $tunnel -Raw -Encoding UTF8|ConvertFrom-Json).tunnel_id}catch{$id=''}
        $value|Add-Member -NotePropertyName tunnel_configured -NotePropertyValue $true -Force
        $value|Add-Member -NotePropertyName tunnel_id -NotePropertyValue $id -Force
    }
    $value|Add-Member -NotePropertyName resume_on_launch -NotePropertyValue ([bool]$value.tunnel_configured) -Force
    $startup=Join-Path $StateDirectory 'startup.json'
    if(Test-Path -LiteralPath $startup){
        try{
            $preference=Get-Content -LiteralPath $startup -Raw -Encoding UTF8|ConvertFrom-Json
            $value.resume_on_launch=$preference.enabled -is [bool] -and $preference.enabled
        }catch{}
    }
    $proofPath=Join-Path $StateDirectory 'chat-verification.json'
    if($value.tunnel_configured -and (Test-Path -LiteralPath $proofPath)){
        try{
            $proof=Get-Content -LiteralPath $proofPath -Raw -Encoding UTF8|ConvertFrom-Json
            $valid=$proof.tunnel_id -ceq $value.tunnel_id -and $proof.project -ieq (Get-ChatBridgePaths).Root -and $proof.marker_matches -eq $true -and $proof.openai_read_files_success -eq $true
            $value|Add-Member -NotePropertyName chat_verified -NotePropertyValue ([bool]$valid) -Force
        }catch{}
    }
    return $value
}
