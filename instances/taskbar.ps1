function Get-CodexTaskbarExecutable {
    $source=Join-Path $PSScriptRoot 'taskbar.cs'
    $key=(Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    $cache=Join-Path $env:LOCALAPPDATA 'SeerCodexAssistant\taskbar'
    $exe=Join-Path $cache ("taskbar-"+$key+".exe")
    if(Test-Path -LiteralPath $exe -PathType Leaf){return $exe}
    [void][IO.Directory]::CreateDirectory($cache)
    $temporary=Join-Path $cache (([guid]::NewGuid().ToString('N'))+'.exe')
    try {
        $compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
        $messages=& $compiler /nologo /target:winexe /platform:anycpu /optimize+ /codepage:65001 "/out:$temporary" $source
        if($LASTEXITCODE -ne 0){throw ($messages -join [Environment]::NewLine)}
        try{[IO.File]::Move($temporary,$exe)}catch [IO.IOException]{if(-not [IO.File]::Exists($exe)){throw}}
        return $exe
    } finally {if([IO.File]::Exists($temporary)){[IO.File]::Delete($temporary)}}
}

function Start-CodexInstanceTaskbar {
    param($Layout,[int]$ProcessId,[string]$Executable)
    try {
        $instances=@(Get-CodexAssistantPresetInstances)
        if($Layout -and $Layout.ProfileDir -notin $instances.ProfileDir){return}
        $session=[Diagnostics.Process]::GetCurrentProcess().SessionId
        $filter="Name='ChatGPT.exe' AND SessionId=$session"
        $clients=@(Get-CimInstance Win32_Process -Filter $filter -ErrorAction Stop)
        foreach($instance in $instances){
            try {
                # Reconcile both profiles before replacing their shared notification icon.
                $launched=$Layout -and $instance.ProfileDir -ieq $Layout.ProfileDir
                $target=if($launched){$Layout}else{Get-Codex1InstanceLayout -ProfileDir $instance.ProfileDir}
                foreach($client in $clients){
                    if($launched -and $ProcessId -and $client.ProcessId -ne $ProcessId){continue}
                    if(-not (Test-Codex1InstanceMainProcess $client $target)){continue}
                    $owner=Get-Process -Id $client.ProcessId -ErrorAction SilentlyContinue
                    if(-not $owner){continue}
                    try {
                        $started=$owner.StartTime.ToUniversalTime()
                        if([Math]::Abs(($started - $client.CreationDate.ToUniversalTime()).TotalMilliseconds) -ge 1){continue}
                        if(-not $Executable){$Executable=Get-CodexTaskbarExecutable}
                        $root=Split-Path -Parent $PSScriptRoot
                        Start-Process -FilePath $Executable -ArgumentList @($owner.Id,$started.Ticks,('"'+$root+'"'),$instance.Name) -WindowStyle Hidden
                    } finally {$owner.Dispose()}
                }
            } catch {Write-Warning ("$($instance.Name) 任务栏图标设置失败。"+$_.Exception.Message)}
        }
    } catch {Write-Warning ("实例任务栏图标设置失败。"+$_.Exception.Message)}
}
