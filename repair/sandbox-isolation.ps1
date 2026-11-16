function Invoke-Codex1SandboxIsolationProbe {
    param([string]$CliPath,[string]$ConfigRoot,[string]$ProbeRoot,[string]$PermissionProfile,[string]$Code,[string]$Expected)
    $powershell=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code))
    $info=New-Codex1SandboxRepairStartInfo -CliPath $CliPath -ConfigRoot $ConfigRoot -WorkingDirectory $ProbeRoot
    $info.Arguments='sandbox -P '+$PermissionProfile+' -C "'+$ProbeRoot+'" -- "'+$powershell+'" -NoLogo -NoProfile -NonInteractive -EncodedCommand '+$encoded
    $process=New-Object Diagnostics.Process
    $process.StartInfo=$info
    try {
        if(-not $process.Start()){throw '无法启动沙盒隔离检查。'}
        $stdout=$process.StandardOutput.ReadToEndAsync()
        $stderr=$process.StandardError.ReadToEndAsync()
        if(-not $process.WaitForExit(45000)){
            $process.Kill()
            throw '沙盒隔离检查超时。'
        }
        $output=$stdout.GetAwaiter().GetResult()
        $errorText=$stderr.GetAwaiter().GetResult()
        if($process.ExitCode -ne 0 -or $output.Trim() -cne $Expected){
            throw ('沙盒隔离检查失败：'+$Expected+'；'+$errorText.Trim())
        }
    } finally {$process.Dispose()}
}

function Test-Codex1SandboxIsolation {
    param([string]$CliPath,[string]$ConfigRoot,[string]$ProbeRoot,[string]$SandboxNamespace)
    $markerName=if($SandboxNamespace){'setup_marker_'+$SandboxNamespace+'.json'}else{'setup_marker.json'}
    $marker=Get-Content -LiteralPath (Join-Path (Join-Path $ConfigRoot '.sandbox') $markerName) -Raw -Encoding UTF8|ConvertFrom-Json
    $allowLoopback=[bool]$marker.allow_local_binding
    $arguments=@{CliPath=$CliPath;ConfigRoot=$ConfigRoot;ProbeRoot=$ProbeRoot}
    $target=Join-Path $ProbeRoot ('readonly-probe-'+[Guid]::NewGuid().ToString('N')+'.tmp')
    $escaped=$target.Replace("'","''")
    $code='$ErrorActionPreference=''Stop''; $denied=$false; try {[IO.File]::WriteAllText(''{TARGET}'',''probe'')}catch{$denied=$true}; if(-not $denied){throw ''Read-only sandbox permitted a write''}; ''READONLY_BLOCKED'''
    try {
        Invoke-Codex1SandboxIsolationProbe @arguments -PermissionProfile ':read-only' -Code ($code.Replace('{TARGET}',$escaped)) -Expected 'READONLY_BLOCKED'
    } finally {
        if([IO.File]::Exists($target)){[IO.File]::Delete($target)}
    }
    $addresses=@([Net.IPAddress]::Loopback)
    if([Net.Sockets.Socket]::OSSupportsIPv6){$addresses+=,[Net.IPAddress]::IPv6Loopback}
    foreach($address in $addresses){
        $listener=[Net.Sockets.TcpListener]::new($address,0)
        try {
            $listener.Start()
            $port=$listener.LocalEndpoint.Port
            # Confirm the controlled listener is reachable before testing denial.
            $control=[Net.Sockets.TcpClient]::new($address.AddressFamily)
            try {$control.Connect($address,$port)} finally {$control.Dispose()}
            $code='$ErrorActionPreference=''Stop''; $client=[Net.Sockets.TcpClient]::new([Net.Sockets.AddressFamily]::{FAMILY}); try {$task=$client.ConnectAsync(''{ADDRESS}'',{PORT}); try{[void]$task.Wait(2200)}catch{}; if($client.Connected -ne {EXPECTED}){throw ''Sandbox loopback policy was not applied''}; ''NETWORK_POLICY_OK''}finally{$client.Dispose()}'
            $code=$code.Replace('{ADDRESS}',$address.ToString()).Replace('{PORT}',[string]$port).Replace('{FAMILY}',[string]$address.AddressFamily).Replace('{EXPECTED}',('$'+$allowLoopback.ToString().ToLowerInvariant()))
            Invoke-Codex1SandboxIsolationProbe @arguments -PermissionProfile ':workspace' -Code $code -Expected 'NETWORK_POLICY_OK'
        } finally {$listener.Stop()}
    }
    [pscustomobject]@{ReadOnlyVerified=$true;NetworkIsolationVerified=(-not $allowLoopback);LoopbackPolicyVerified=$true;LocalBindingAllowed=$allowLoopback;NetworkFamilies=$addresses.Count}
}