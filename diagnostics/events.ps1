function Write-AssistantErrorEvent {
    param([string]$ProfileDir,[string]$ErrorText,[ValidateSet('启动与线路','维护修复','Chat 接入')][string]$Source='启动与线路')
    # Persist category/time/source only; exception text may contain credentials.
    $category=if($ErrorText -match '(?i)\b(?:HTTP(?: status)?|status(?: code)?)\s*[=:]?\s*40[13]\b|unauthorized|forbidden'){'auth'}
        elseif($Source -eq 'Chat 接入'){'tunnel'}
        elseif($ErrorText -match '(?i)at[ _]capacity|model[ _]overloaded'){'capacity'}
        elseif($ErrorText -match '(?i)timed?\s*out|timeout|超时'){'timeout'}
        elseif($ErrorText -match '(?i)(?:HTTP|status)\s*[=:]?\s*429\b|quota|rate.?limit'){'quota'}
        elseif($ErrorText -match '(?i)tunnel|proxy|代理|隧道'){'tunnel'}
        elseif($ErrorText -match '(?i)connection|curl|TLS|EOF|连接'){'network'}
        elseif($ErrorText -match '(?i)cargo|git|adapter|build|编译|构建|后台'){'build'}
        elseif($ErrorText -match '(?i)sandbox|沙盒|工具'){'tool'}
        else{'other'}
    try{
        $path=Join-Path ([IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')) 'assistant-instance\error-events.jsonl'
        $cursor=$path
        while($cursor){$item=Get-Item -LiteralPath $cursor -Force -ErrorAction SilentlyContinue;if($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw '异常日志目录包含链接。'};$cursor=[IO.Path]::GetDirectoryName($cursor)}
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
        $row=[ordered]@{at=([datetime]::UtcNow-[datetime]'1970-01-01').TotalSeconds;category=$category;source=$Source}
        [IO.File]::AppendAllText($path,(($row|ConvertTo-Json -Compress)+[Environment]::NewLine),(New-Object Text.UTF8Encoding($false)))
    }catch{Write-Verbose '本次异常统计记录未能保存。'}
}
