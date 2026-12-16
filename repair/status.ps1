function Get-CodexSharedRuntimeUsers {
    param([object[]]$ProcessSnapshot)
    if(-not $PSBoundParameters.ContainsKey('ProcessSnapshot')){
        $ProcessSnapshot=@(Get-CimInstance Win32_Process -ErrorAction Stop)
    }
    $shared=Join-Path $env:LOCALAPPDATA 'OpenAI\Codex'
    $bin=(Join-Path $shared 'bin')+'\'
    $node=(Join-Path $shared 'runtimes\cua_node')+'\'
    @($ProcessSnapshot|Where-Object {
        $path=[string]$_.ExecutablePath
        if($path.StartsWith('\\?\')){$path=$path.Substring(4)}
        $_.Name -eq 'ChatGPT.exe' -or
        $path.StartsWith($bin,[StringComparison]::OrdinalIgnoreCase) -or
        $path.StartsWith($node,[StringComparison]::OrdinalIgnoreCase) -or
        ($_.Name -eq 'codex.exe' -and (-not $path -or $path -match '\\adapters\\|\\OpenAI\.Codex_[^\\]+\\app\\'))
    })
}

function Get-Codex1RepairLifecycleStatus {
    param([Parameter(Mandatory)][string]$ProfileDir,[object[]]$ProcessSnapshot)
    if(-not $PSBoundParameters.ContainsKey('ProcessSnapshot')){
        $ProcessSnapshot=@(Get-Codex1ProcessSnapshot)
    }
    $state=Get-Codex1LifecycleStatus -ProfileDir $ProfileDir -ProcessSnapshot $ProcessSnapshot
    $sessionId=[Diagnostics.Process]::GetCurrentProcess().SessionId
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $adapterRoot=$profile+'\adapters\'
    $repairRuntimeRoot=$profile+'\assistant-instance\repair-runtime\'
    $unknown=@($ProcessSnapshot|Where-Object {
        if($_.SessionId -ne $sessionId -or -not [string]::IsNullOrWhiteSpace([string]$_.CommandLine)){return $false}
        $path=[string]$_.ExecutablePath
        if($path.StartsWith('\\?\')){$path=$path.Substring(4)}
        ($_.Name -in @('ChatGPT.exe','codex.exe') -and [string]::IsNullOrWhiteSpace($path)) -or
        $path -match '\\WindowsApps\\OpenAI\.Codex_[^\\]+\\app\\(?:ChatGPT\.exe|resources\\(?:bin\\)?codex\.exe)$' -or
        ($path.EndsWith('\codex.exe',[StringComparison]::OrdinalIgnoreCase) -and
            ($path.StartsWith($adapterRoot,[StringComparison]::OrdinalIgnoreCase) -or
                $path.StartsWith($repairRuntimeRoot,[StringComparison]::OrdinalIgnoreCase)))
    }|Select-Object -First 1)
    $reason=if($unknown.Count){
        'Windows 未提供本会话中疑似 Codex 进程的归属信息，无法确认所选实例已关闭。可先仅检查，关闭 Codex 及其后台后再修复。'
    }else{''}
    $state|Add-Member -NotePropertyMembers @{WriteBlocked=[bool]$unknown.Count;WriteBlockedReason=$reason} -PassThru
}

function Get-Codex1RepairHistory {
    param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),[ValidateRange(1,100)][int]$Limit=10,[ref]$LatestIncomplete)
    if($LatestIncomplete){$LatestIncomplete.Value=$false}
    $root=Join-Path ([IO.Path]::GetFullPath($ProfileDir)) 'assistant-instance\repair-reports'
    if(-not (Test-Path -LiteralPath $root -PathType Container)){return @()}
    $latest=$true
    $count=0
    foreach($directory in @(Get-ChildItem -LiteralPath $root -Directory|Sort-Object LastWriteTimeUtc -Descending)){
        $path=Join-Path $directory.FullName 'report.json'
        $textPath=Join-Path $directory.FullName '检查结果.txt'
        $report=$null
        if((Test-Path -LiteralPath $path -PathType Leaf) -and (Test-Path -LiteralPath $textPath -PathType Leaf)){
            try{$report=Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop}catch{}
        }
        $valid=$report -is [pscustomobject] -and $report.Status -in @('completed','attention','failed') -and $report.CheckedAt
        if($latest -and $LatestIncomplete){$LatestIncomplete.Value=-not $valid}
        $latest=$false
        if(-not $valid){continue}
        [pscustomobject]@{CheckedAt=$report.CheckedAt;InstanceName=$(if($report.PSObject.Properties['InstanceName']){$report.InstanceName}else{'Codex实例'});Status=$report.Status;FixedCount=$report.FixedCount;PendingCount=$report.PendingCount;ReportPath=$path;ReportTextPath=$textPath;ReportDirectory=$directory.FullName}
        if(++$count -ge $Limit){break}
    }
}
