$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
# Every process and action below is simulated. No application is started or closed.
$script:layout = [pscustomobject]@{ AppDataDir='C:\fixture account\assistant-instance\desktop'; LegacyAppDataDir='C:\fixture legacy\codex'; Ready=$true }
$script:layouts=@{}
function Get-Codex1InstanceLayout { param($ProfileDir, $LegacyRoot) if($ProfileDir -and $script:layouts.ContainsKey($ProfileDir)){$script:layouts[$ProfileDir]}else{$script:layout} }
$script:realLockName=${function:Get-CodexInstanceLockName}
$script:lockCalls=@()
function Get-CodexInstanceLockName {
    param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),[string]$Purpose='Launch')
    $script:lockCalls+=$ProfileDir
    & $script:realLockName -ProfileDir $ProfileDir -Purpose $Purpose
}
function New-FixtureProcess {
    param([int]$Id, [int]$Parent=0, [string]$Data='', [string]$Name='ChatGPT.exe', [int]$Generation=0)
    [pscustomobject]@{ ProcessId=$Id; ParentProcessId=$Parent; Name=$Name; ExecutablePath='C:\fixture\ChatGPT.exe';SessionId=7;CreationDate=([datetime]'2026-01-01T00:00:00Z').AddSeconds($Id+$Generation); CommandLine=if ($Data) { '"C:\fixture\ChatGPT.exe" --user-data-dir="' + $Data + '"' } else { 'fixture' } }
}
function Reset-Fixture {
    $script:processes = @(
        (New-FixtureProcess 100 0 $script:layout.AppDataDir)
        (New-FixtureProcess 101 100 '' 'codex.exe')
        (New-FixtureProcess 200 0 'C:\ordinary codex')
        (New-FixtureProcess 201 200 '' 'codex.exe')
        (New-FixtureProcess 300 0 ($script:layout.AppDataDir+'-other'))
        (New-FixtureProcess 400 100 'C:\other child codex')
        (New-FixtureProcess 401 400 '' 'codex.exe')
        (New-FixtureProcess 500 0 '' 'clash-verge.exe')
        (New-FixtureProcess 600 0 '' 'cockpit.exe')
    )
    $script:actions = @(); $script:exitNormally = $false; $script:spawnOnForce = $false;$script:visible=$true;$script:spawnDescendantOnForce=$false
}
function Get-Codex1ProcessSnapshot { @($script:processes) }
function Test-Codex1VisibleMainWindow {param($Identity) $script:visible}
function Invoke-Codex1ProcessAction {
    param($Identity, [switch]$Force)
    $script:actions += [pscustomobject]@{ Id=$Identity.ProcessId; Force=[bool]$Force }
    if($Force -and $script:spawnDescendantOnForce -and $Identity.ProcessId -eq 100){$script:processes+=New-FixtureProcess 112 101 '' 'conhost.exe';$script:spawnDescendantOnForce=$false}
    if ($Force -or $script:exitNormally) {
        $script:processes = @($script:processes | Where-Object { $_.ProcessId -ne $Identity.ProcessId -and -not ($script:exitNormally -and -not $Force -and $_.ParentProcessId -eq $Identity.ProcessId -and $_.Name -ne 'ChatGPT.exe') })
    }
    if ($Force -and $script:spawnOnForce) { $script:processes += New-FixtureProcess 110 0 $script:layout.AppDataDir; $script:spawnOnForce=$false }
}
$script:checks = 0
function Assert-Fixture([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }; $script:checks++
}
function Assert-Protected {
    Assert-Fixture (@($script:actions | Where-Object { $_.Id -notin @(100,101,110) }).Count -eq 0) 'An unrelated process received an action.'
}
Reset-Fixture
$launchIdentity=Get-Codex1ProcessIdentity $script:processes[0]
$script:processes+=New-FixtureProcess 102 0 $script:layout.AppDataDir
$script:processes+=New-FixtureProcess 103 102 '' 'codex.exe'
$script:spawnDescendantOnForce=$true
Assert-Fixture (Stop-Codex1LaunchedProcess -Layout $script:layout -Identity $launchIdentity -TimeoutSeconds 1) 'The launch rollback did not stop the proven root.'
Assert-Fixture (@($script:processes|Where-Object ProcessId -in @(100,101,112)).Count -eq 0) 'The launch rollback left a member of the proven tree.'
Assert-Fixture (@($script:processes|Where-Object ProcessId -in @(102,103)).Count -eq 2) 'The launch rollback affected the other root using the same profile.'
Assert-Fixture (@($script:actions|Where-Object Id -notin @(100,101,112)).Count -eq 0) 'The launch rollback targeted an unrelated process.'
Reset-Fixture
$owned=$script:layout.AppDataDir
foreach ($command in @(
    ('ChatGPT.exe --user-data-dir="'+$owned+'"'),
    ('ChatGPT.exe "--user-data-dir='+$owned+'"'),
    ('ChatGPT.exe --user-data-dir "'+$owned+'"'),
    ('ChatGPT.exe --user-data-dir="'+$owned.ToUpperInvariant()+'"')
)) { Assert-Fixture ((Get-Codex1UserDataDirectory $command) -ieq $owned) 'Exact Windows argument parsing failed.' }
foreach ($command in @(
    ('ChatGPT.exe --user-data-dir="'+$owned+'-other"'),
    ('ChatGPT.exe --other="'+$owned+'"'),
    ('ChatGPT.exe --user-data-dir="'+$owned+'" --user-data-dir=C:\other')
)) { Assert-Fixture (-not (Test-Codex1InstanceProcess ([pscustomobject]@{Name='ChatGPT.exe';CommandLine=$command}) $script:layout)) 'A non-owned argument matched.' }
Assert-Fixture (Test-Codex1InstanceProcess (New-FixtureProcess 700 0 $script:layout.LegacyAppDataDir) $script:layout) 'Legacy profile failed.'
$status=Get-Codex1LifecycleStatus
Assert-Fixture ($status.Running -and $status.ProcessCount -eq 2) 'Status included other process trees.'
$script:exitNormally=$true
$result=Close-Codex1Instance -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'closed' -and -not $result.RemainingProcessCount) 'Normal close failed.'
Assert-Fixture (@($script:actions | Where-Object Force).Count -eq 0) 'Normal close forced a process.'
Assert-Protected
$result=Close-Codex1Instance -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'not_running') 'Stopped instance status failed.'
Reset-Fixture
$result=Close-Codex1Instance -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'needs_force' -and $result.ForceTargets.Count -eq 2) 'Timeout did not return a receipt.'
Assert-Fixture (@($script:actions | Where-Object Force).Count -eq 0) 'Timeout forced a process.'
# Round trip through CLIXML, as Start-Job does.
$records=[Management.Automation.PSSerializer]::Deserialize([Management.Automation.PSSerializer]::Serialize($result.ForceTargets))
$script:actions=@()
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'closed' -and @($script:actions | Where-Object Force).Count -eq 2) 'Explicit force failed.'
Assert-Protected
Reset-Fixture
$records=(Close-Codex1Instance -TimeoutSeconds 0).ForceTargets
$script:processes=@($script:processes | Where-Object { $_.ProcessId -ne 100 }) + (New-FixtureProcess 100 0 $owned 'ChatGPT.exe' 1000)
$script:actions=@()
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'needs_force' -and -not $script:actions.Count) 'PID reuse was not rejected.'
Reset-Fixture
$records=(Close-Codex1Instance -TimeoutSeconds 0).ForceTargets
$script:processes=@($script:processes | Where-Object { $_.ProcessId -notin @(100,101) }) + (New-FixtureProcess 110 0 $owned)
$script:actions=@()
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'needs_force' -and -not $script:actions.Count) 'A new instance generation was forced.'
Reset-Fixture
$records=(Close-Codex1Instance -TimeoutSeconds 0).ForceTargets
$records[0].ProcessId=200
$script:actions=@()
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'needs_force' -and -not $script:actions.Count) 'A modified record acted on an unrelated process.'
$rejected=$false
try { Close-Codex1Instance -Force -TimeoutSeconds 0 | Out-Null } catch { $rejected=$true }
Assert-Fixture $rejected 'Force without a receipt was accepted.'
Reset-Fixture
$records=(Close-Codex1Instance -TimeoutSeconds 0).ForceTargets
$script:processes=@($script:processes | Where-Object { $_.ProcessId -ne 100 })
$script:actions=@()
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'needs_force' -and -not $script:actions.Count -and $result.RemainingProcessCount -eq 1 -and -not $result.ForceTargets.Count) 'Unverifiable orphan child was forced.'
Assert-Protected
Reset-Fixture
$records=(Close-Codex1Instance -TimeoutSeconds 0).ForceTargets
$script:actions=@(); $script:spawnOnForce=$true
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'needs_force' -and @($script:actions | Where-Object {$_.Id -eq 110}).Count -eq 0) 'A newly spawned generation was forced.'
Reset-Fixture
$script:visible=$false
$clock=[Diagnostics.Stopwatch]::StartNew()
$result=Close-Codex1Instance
Assert-Fixture ($result.Status -eq 'needs_force' -and $result.Message -match '窗口已关闭，后台仍在运行' -and $clock.Elapsed.TotalSeconds -lt 2 -and -not $script:actions.Count) 'A hidden background root waited through the normal timeout.'
Assert-Fixture ($result.RootTargets.Count -eq 1 -and $result.RootTargets[0].ProcessId -eq 100 -and $result.ForceTargets[0].Role -eq 'root') 'Confirmation did not anchor the main process.'
$status=Get-Codex1LifecycleStatus
Assert-Fixture ($status.Running -and -not $status.HasVisibleMainWindow -and $status.BackgroundOnly -and $status.RootProcessIds[0] -eq 100 -and $status.RootCount -eq 1 -and $status.Message -match '后台仍在运行') 'Background status was reported as closed.'
# Helpers can churn while the same confirmed main root remains alive.
$records=$result.ForceTargets
$script:processes=@($script:processes|Where-Object ProcessId -ne 101)+@((New-FixtureProcess 111 100 '' 'codex-overload-backend.exe'),(New-FixtureProcess 112 111 '' 'codex.exe'),(New-FixtureProcess 113 112 '' 'conhost.exe'))
$utility=New-FixtureProcess 114 100 $owned;$utility.CommandLine+=' --type=utility';$script:processes+=$utility
$script:actions=@()
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'closed' -and @($script:actions|Where-Object {$_.Id -in @(100,111,112,113,114)}).Count -eq 5 -and @($script:actions|Where-Object {$_.Id -in @(200,201,300,400,401,500,600)}).Count -eq 0) 'Churn under a confirmed root prevented shutdown or crossed an instance boundary.'
Assert-Fixture ($script:actions[0].Id -eq 100) 'Children were terminated before their confirmed root.'
# A new child of an already verified live descendant is still provable after root exit.
Reset-Fixture
$records=(Close-Codex1Instance -TimeoutSeconds 0).ForceTargets
$script:actions=@();$script:spawnDescendantOnForce=$true
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'closed' -and @($script:actions|Where-Object Id -eq 112).Count -eq 1) 'A child of a pinned descendant escaped cleanup during root exit.'
# Reused child PIDs outside the current tree never inherit the old receipt.
Reset-Fixture
$records=(Close-Codex1Instance -TimeoutSeconds 0).ForceTargets
$script:processes=@($script:processes|Where-Object ProcessId -ne 101)+(New-FixtureProcess 101 200 '' 'codex.exe' 1000)
$script:actions=@()
$result=Close-Codex1Instance -Force -ForceTargets $records -TimeoutSeconds 0
Assert-Fixture ($result.Status -eq 'closed' -and @($script:actions|Where-Object Id -eq 101).Count -eq 0) 'An unrelated reused child PID was terminated.'
# Two selected custom profiles use their own layout and launch lock.
$alpha='C:\fixture profiles\alpha'
$beta='C:\fixture profiles\beta'
$script:layouts[$alpha]=[pscustomobject]@{AppDataDir=($alpha+'\assistant-instance\desktop');LegacyAppDataDir=($alpha+'\legacy');Ready=$true}
$script:layouts[$beta]=[pscustomobject]@{AppDataDir=($beta+'\assistant-instance\desktop');LegacyAppDataDir=($beta+'\legacy');Ready=$true}
Assert-Fixture ((Get-CodexInstanceLockName) -eq 'Local\Codex1-Timezone-Launch') 'Default Codex1 lock compatibility failed.'
Assert-Fixture ((Get-CodexInstanceLockName -ProfileDir $alpha) -ne (Get-CodexInstanceLockName -ProfileDir $beta)) 'Custom instances share a launch lock.'
$script:processes=@((New-FixtureProcess 100 0 $script:layouts[$alpha].AppDataDir),(New-FixtureProcess 101 100 '' 'codex.exe'),(New-FixtureProcess 200 0 $script:layouts[$beta].AppDataDir),(New-FixtureProcess 201 200 '' 'codex.exe'))
$script:actions=@();$script:exitNormally=$false;$script:spawnOnForce=$false
$alphaResult=Close-Codex1Instance -ProfileDir $alpha -TimeoutSeconds 0
Assert-Fixture ($alphaResult.Status -eq 'needs_force' -and $alphaResult.ForceTargets.Count -eq 2 -and @($script:actions|Where-Object {$_.Id -notin @(100,101)}).Count -eq 0 -and $script:lockCalls[-1] -eq $alpha) 'Custom alpha close escaped its layout or lock.'
$script:actions=@()
$wrongSelection=Close-Codex1Instance -ProfileDir $beta -Force -ForceTargets $alphaResult.ForceTargets -TimeoutSeconds 0
Assert-Fixture ($wrongSelection.Status -eq 'needs_force' -and -not $script:actions.Count) 'Force records crossed the selected instance boundary.'
$script:actions=@()
$alphaForced=Close-Codex1Instance -ProfileDir $alpha -Force -ForceTargets $alphaResult.ForceTargets -TimeoutSeconds 0
Assert-Fixture ($alphaForced.Status -eq 'closed' -and @($script:processes|Where-Object {$_.ProcessId -in @(200,201)}).Count -eq 2) 'Forcing alpha affected beta.'
$script:actions=@();$script:exitNormally=$true
$betaClosed=Close-Codex1Instance -ProfileDir $beta -TimeoutSeconds 0
Assert-Fixture ($betaClosed.Status -eq 'closed' -and $script:lockCalls[-1] -eq $beta -and @($script:actions|Where-Object {$_.Id -notin @(200,201)}).Count -eq 0) 'Closing beta escaped its layout or lock.'
Assert-Fixture ($betaClosed.Message -notmatch 'Codex1') 'Custom instance message used the default instance name.'
# Standard Codex has no --user-data-dir. It remains a distinct root even below an isolated root.
$standardProfile='C:\fixture home\.codex';$isolatedProfile='C:\fixture home\.codex1'
$script:layouts[$isolatedProfile]=[pscustomobject]@{Kind='isolated';AppDataDir=$owned;LegacyAppDataDir='C:\fixture old';Ready=$true}
$script:layouts[$standardProfile]=[pscustomobject]@{Kind='standard';AppDataDir='C:\fixture roaming\Codex';LegacyAppDataDir=$null;SessionId=7;ClientExecutablePattern='(?i)^C:\\fixture\\ChatGPT\.exe$';Ready=$true}
$standard=New-FixtureProcess 200 100;$standard.CommandLine='"C:\fixture\ChatGPT.exe"'
$renderer=New-FixtureProcess 202 200;$renderer.CommandLine='"C:\fixture\ChatGPT.exe" --type=renderer'
$crashpad=New-FixtureProcess 300;$crashpad.CommandLine='"C:\fixture\ChatGPT.exe" --type=crashpad'
$script:processes=@((New-FixtureProcess 100 0 $owned),(New-FixtureProcess 101 100 '' 'codex.exe'),$standard,(New-FixtureProcess 201 200 '' 'codex.exe'),$renderer,$crashpad)
$isolatedStatus=Get-Codex1LifecycleStatus -ProfileDir $isolatedProfile
$standardStatus=Get-Codex1LifecycleStatus -ProfileDir $standardProfile
Assert-Fixture ($isolatedStatus.ProcessCount -eq 2 -and $isolatedStatus.RootProcessIds[0] -eq 100 -and $standardStatus.ProcessCount -eq 3 -and $standardStatus.RootProcessIds[0] -eq 200) 'Standard and isolated roots or orphan crashpad were mixed.'
$script:actions=@();$script:exitNormally=$false
$receipt=Close-Codex1Instance -ProfileDir $standardProfile -TimeoutSeconds 0
$closed=Close-Codex1Instance -ProfileDir $standardProfile -Force -ForceTargets $receipt.ForceTargets -TimeoutSeconds 0
Assert-Fixture ($closed.Status -eq 'closed' -and @($script:actions|Where-Object {$_.Id -in @(100,101,300)}).Count -eq 0 -and @($script:processes|Where-Object {$_.ProcessId -in @(100,101)}).Count -eq 2) 'Closing standard Codex affected isolated Codex or orphan crashpad.'
# Configured default Codex keeps the original Electron directory explicitly.
$standard.CommandLine='"C:\fixture\ChatGPT.exe" --proxy-server=socks5://127.0.0.1:45000 --user-data-dir="C:\fixture roaming\Codex"'
$script:processes=@((New-FixtureProcess 100 0 $owned),(New-FixtureProcess 101 100 '' 'codex.exe'),$standard,(New-FixtureProcess 201 200 '' 'codex.exe'),$renderer,$crashpad)
$standardStatus=Get-Codex1LifecycleStatus -ProfileDir $standardProfile
$isolatedStatus=Get-Codex1LifecycleStatus -ProfileDir $isolatedProfile
Assert-Fixture ($standardStatus.RootProcessIds[0] -eq 200 -and $standardStatus.ProcessCount -eq 3 -and $isolatedStatus.RootProcessIds[0] -eq 100 -and $isolatedStatus.ProcessCount -eq 2) 'Configured default and isolated process ownership overlap.'
$script:actions=@()
$receipt=Close-Codex1Instance -ProfileDir $isolatedProfile -TimeoutSeconds 0
$closed=Close-Codex1Instance -ProfileDir $isolatedProfile -Force -ForceTargets $receipt.ForceTargets -TimeoutSeconds 0
Assert-Fixture ($closed.Status -eq 'closed' -and @($script:processes|Where-Object {$_.ProcessId -in @(200,201,202)}).Count -eq 3 -and @($script:actions|Where-Object {$_.Id -in @(200,201,202,300)}).Count -eq 0) 'Closing Codex1 affected configured default Codex.'
$script:processes+=@((New-FixtureProcess 100 0 $owned),(New-FixtureProcess 101 100 '' 'codex.exe'))
$script:actions=@()
$receipt=Close-Codex1Instance -ProfileDir $standardProfile -TimeoutSeconds 0
$closed=Close-Codex1Instance -ProfileDir $standardProfile -Force -ForceTargets $receipt.ForceTargets -TimeoutSeconds 0
Assert-Fixture ($closed.Status -eq 'closed' -and @($script:processes|Where-Object {$_.ProcessId -in @(100,101)}).Count -eq 2 -and @($script:actions|Where-Object {$_.Id -in @(100,101,300)}).Count -eq 0) 'Closing configured default Codex affected Codex1.'
# A legacy helper process and an official Owl activation are both default Codex.
$script:layouts[$standardProfile].AppDataDir='C:\fixture roaming\Codex\web\Codex'
$script:layouts[$standardProfile].LegacyAppDataDir='C:\fixture roaming\Codex'
$notification=New-FixtureProcess 220
$notification.CommandLine='"C:\fixture\ChatGPT.exe" type=click&tag=fixture'
$script:processes=@((New-FixtureProcess 100 0 $owned),(New-FixtureProcess 101 100 '' 'codex.exe'),$standard,(New-FixtureProcess 201 200 '' 'codex.exe'),$notification,(New-FixtureProcess 221 220 '' 'codex.exe'))
$standardStatus=Get-Codex1LifecycleStatus -ProfileDir $standardProfile
Assert-Fixture ($standardStatus.RootCount -eq 2 -and $standardStatus.ProcessCount -eq 4 -and (Get-Codex1LifecycleStatus -ProfileDir $isolatedProfile).RootCount -eq 1) 'The legacy and native default roots were not separated from Codex1.'
$script:actions=@()
$receipt=Close-Codex1Instance -ProfileDir $standardProfile -TimeoutSeconds 0
$closed=Close-Codex1Instance -ProfileDir $standardProfile -Force -ForceTargets $receipt.ForceTargets -TimeoutSeconds 0
Assert-Fixture ($closed.Status -eq 'closed' -and @($script:actions|Where-Object {$_.Id -in @(200,201,220,221) -and $_.Force}).Count -eq 4 -and @($script:processes|Where-Object {$_.ProcessId -in @(100,101)}).Count -eq 2 -and @($script:actions|Where-Object {$_.Id -in @(100,101)}).Count -eq 0) 'Closing duplicate default Codex roots affected Codex1 or left a duplicate behind.'
# Record construction must preserve identity fields, including unverified orphans.
$orphan=New-FixtureProcess 700 999 $owned
$orphan.CommandLine+=' --type=utility'
$tree=Get-Codex1LifecycleTree -Layout $script:layouts[$isolatedProfile] -Snapshot @($orphan)
$identity=Get-Codex1ProcessIdentity $orphan
Assert-Fixture ($tree.Roots.Count -eq 0 -and $tree.Records.Count -eq 1 -and $tree.Records[0].Role -eq 'unverified' -and $tree.Records[0].RootProcessId -eq 0 -and $tree.Records[0].RootCreationTime -ceq '') 'An orphan acquired a root authorization record.'
Assert-Fixture ($tree.Records[0].ProcessId -eq $identity.ProcessId -and $tree.Records[0].CreationTime -ceq $identity.CreationTime) 'Orphan identity changed during record construction.'
Reset-Fixture
$expectedTree=Get-Codex1LifecycleTree -Layout $script:layout -Snapshot $script:processes
$reversed=@($script:processes)
[array]::Reverse($reversed)
$actualTree=Get-Codex1LifecycleTree -Layout $script:layout -Snapshot $reversed
Assert-Fixture (($expectedTree.Records|ConvertTo-Json -Compress) -ceq ($actualTree.Records|ConvertTo-Json -Compress)) 'Record identities depend on snapshot order.'
[pscustomobject]@{ Status='passed'; Checks=$script:checks; Scope='simulated process metadata and actions only'; PowerShell=$PSVersionTable.PSVersion.ToString() }
