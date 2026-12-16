$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'registry.ps1')
function Assert-Registry([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Rejected([scriptblock]$Action) { $rejected=$false; try { & $Action | Out-Null } catch { $rejected=$true }; Assert-Registry $rejected 'Expected rejection.' }
$fixtureParent = Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\registry-tests'
$fixture = Join-Path $fixtureParent ([Guid]::NewGuid().ToString('N'))
$oldUser = $env:USERPROFILE; $oldLocal = $env:LOCALAPPDATA
[IO.Directory]::CreateDirectory($fixture) | Out-Null
try {
    $env:USERPROFILE = Join-Path $fixture '用户'; $env:LOCALAPPDATA = Join-Path $fixture 'local'
    [IO.Directory]::CreateDirectory($env:USERPROFILE) | Out-Null
    $store = Get-CodexAssistantStorePath
    $defaults = @(Get-CodexAssistantInstances)
    Assert-Registry ($defaults.Count -eq 2 -and $defaults[0].Id -eq 'codex' -and $defaults[0].Kind -eq 'standard' -and $defaults[1].Id -eq 'codex1' -and $defaults[1].Kind -eq 'isolated') 'The two fixed profiles are not distinct.'
    Assert-Registry (-not (Test-Path -LiteralPath $store)) 'Read created registry.'
    Assert-Registry ((Get-CodexAssistantSelectedInstance).Id -eq 'codex') 'A fresh installation did not select the main instance.'
    $suggestion = Get-CodexAssistantInstanceDefaults
    Assert-Registry ($suggestion.Name -eq 'Codex2') 'Wrong suggestion.'
    $profile = Join-Path $fixture '独立 账号二'
    $second = New-CodexAssistantInstance -Name '工作账号' -ProfileDir $profile
    $layout = Get-Codex1InstanceLayout -ProfileDir $profile -LegacyRoot (Join-Path $fixture 'unused')
    $config = Get-Content -LiteralPath $layout.ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Registry ($layout.Ready -and $config.name -eq '工作账号' -and $config.initialization -eq 'fresh') 'Fresh initialization failed.'
    Assert-Registry (@(Get-ChildItem -LiteralPath $profile -Force).Count -eq 1 -and @(Get-ChildItem -LiteralPath $layout.AppDataDir -Force).Count -eq 0) 'Fresh profile contains unexpected data.'
    Assert-Registry ((Get-CodexAssistantSelectedInstance).Id -eq $second.Id) 'New instances are not selected after creation.'
    Assert-Registry (@(Get-CodexAssistantInstances).Count -eq 3 -and (Get-CodexAssistantSelectedInstance).Kind -eq 'isolated') 'The new instance is unavailable through the selector.'
    $null = Rename-CodexAssistantInstance -Id $second.Id -Name '研发账号'
    Assert-Registry (@(Get-CodexAssistantRegisteredInstances|Where-Object {$_.Id -eq $second.Id -and $_.Name -eq '研发账号'}).Count -eq 1) 'Internal profile metadata was not preserved.'
    $null=Select-CodexAssistantInstance -Id codex
    Assert-Registry ((Get-CodexAssistantSelectedInstance).Id -eq 'codex' -and -not (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.codex'))) 'Selecting Codex initialized or confused its profile.'
    $null = Select-CodexAssistantInstance -Id codex1
    Assert-Registry ((Get-CodexAssistantSelectedInstance).Id -eq 'codex1') 'Selection did not persist.'
    $null = Select-CodexAssistantInstance -Id $second.Id
    Assert-Registry ((Get-CodexAssistantSelectedInstance).Name -eq '研发账号') 'A registered instance could not be selected.'
    # Interactive selection must return promptly while a separate writer owns the registry.
    $locked=Join-Path $fixture 'registry-lock-ready'
    $lockName=Get-CodexInstanceLockName -ProfileDir $store -Purpose Initialize
    $writer=Start-Job -ScriptBlock {
        param($Name,$Ready)
        $mutex=New-Object Threading.Mutex($false,$Name)
        $held=$false
        try{
            $held=$mutex.WaitOne(5000)
            if(-not $held){throw 'Fixture registry lock was not acquired.'}
            [IO.File]::WriteAllText($Ready,'ready')
            Start-Sleep -Seconds 3
        }finally{if($held){$mutex.ReleaseMutex()};$mutex.Dispose()}
    } -ArgumentList $lockName,$locked
    try{
        $deadline=[datetime]::UtcNow.AddSeconds(5)
        while(-not [IO.File]::Exists($locked) -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 20}
        Assert-Registry ([IO.File]::Exists($locked)) 'Fixture writer did not acquire the lock.'
        $beforeSelection=[IO.File]::ReadAllText($store)
        $watch=[Diagnostics.Stopwatch]::StartNew();$selectionRejected=$false
        try{$null=Select-CodexAssistantInstance -Id codex}catch{$selectionRejected=$_.Exception.Message -match '实例登记'}
        $watch.Stop();$contendedSelectMs=$watch.Elapsed.TotalMilliseconds
        Assert-Registry ($selectionRejected -and $contendedSelectMs -lt 500) ("Interactive selection waited behind the registry writer: $contendedSelectMs ms.")
        Assert-Registry ([IO.File]::ReadAllText($store) -ceq $beforeSelection) 'A blocked selection changed the saved registry.'
    }finally{
        Stop-Job -Job $writer -ErrorAction SilentlyContinue
        Remove-Job -Job $writer -Force -ErrorAction SilentlyContinue
    }
    $null=Select-CodexAssistantInstance -Id codex
    Assert-Registry ((Get-CodexAssistantSelectedInstance).Id -eq 'codex') 'Selection did not recover after the writer released its lock.'
    $null=Select-CodexAssistantInstance -Id codex1
    Assert-Rejected { Select-CodexAssistantInstance -Id missing }
    Assert-Rejected { Rename-CodexAssistantInstance -Id $second.Id -Name 'Codex1' }
    foreach ($name in @(' ', ('a'*33), "bad`nname")) { Assert-Rejected { New-CodexAssistantInstance -Name $name -ProfileDir (Join-Path $fixture 'bad-name') } }
    foreach ($target in @($profile, (Join-Path $profile 'nested'), $fixture, (Join-Path $env:USERPROFILE '.codex'), (Join-Path $env:USERPROFILE '.codex\child'), $env:USERPROFILE, 'C:\', 'relative', '\\localhost\share\new', (Join-Path $fixture 'alias.\new'), (Join-Path $fixture 'short~1'), (Join-Path $fixture 'CON'))) {
        Assert-Rejected { New-CodexAssistantInstance -Name '拒绝测试' -ProfileDir $target }
    }
    $fullProfile = [IO.Path]::GetFullPath($profile)
    Assert-Registry ((Get-CodexInstanceLockName $fullProfile) -eq (Get-CodexInstanceLockName ($fullProfile.ToUpperInvariant() + '\'))) 'Equivalent paths use different locks.'
    Assert-Registry ((Get-CodexInstanceLockName $profile) -ne (Get-CodexInstanceLockName (Join-Path $fixture 'other'))) 'Different profiles share lock.'
    Assert-Registry ((Get-CodexInstanceLockName) -eq 'Local\Codex1-Timezone-Launch') 'Default launch lock changed.'
    Assert-Registry ((Get-CodexInstanceLockName -Purpose Initialize) -eq 'Local\SeerCodexAssistant-Instance-Initialize') 'Default initialization lock changed.'
    $nonempty = Join-Path $fixture 'nonempty'; [IO.Directory]::CreateDirectory($nonempty) | Out-Null
    [IO.File]::WriteAllText((Join-Path $nonempty 'keep.txt'), 'preserve')
    Assert-Rejected { New-CodexAssistantInstance -Name '非空' -ProfileDir $nonempty }
    Assert-Registry ([IO.File]::ReadAllText((Join-Path $nonempty 'keep.txt')) -eq 'preserve') 'Existing contents changed.'
    $junction = Join-Path $fixture 'junction'
    $null = New-Item -ItemType Junction -Path $junction -Target $nonempty
    try { Assert-Rejected { New-CodexAssistantInstance -Name '链接' -ProfileDir (Join-Path $junction 'child') } } finally { [IO.Directory]::Delete($junction) }
    $blockedParent = Join-Path $fixture 'blocked-parent'; [IO.File]::WriteAllText($blockedParent, 'file')
    $failedProfile = Join-Path $fixture 'failure\新建'
    Assert-Rejected { New-CodexAssistantInstance -Name '失败回滚' -ProfileDir $failedProfile -StorePath (Join-Path $blockedParent 'registry.json') }
    Assert-Registry (-not (Test-Path -LiteralPath (Join-Path $fixture 'failure'))) 'Failed registration left created profile.'
    $empty = Join-Path $fixture 'existing empty'; [IO.Directory]::CreateDirectory($empty) | Out-Null
    Assert-Rejected { New-CodexAssistantInstance -Name '空目录回滚' -ProfileDir $empty -StorePath (Join-Path $blockedParent 'registry.json') }
    Assert-Registry ((Test-Path -LiteralPath $empty) -and @(Get-ChildItem -LiteralPath $empty -Force).Count -eq 0) 'Rollback removed preexisting directory.'
    $saveImplementation = ${function:Save-CodexAssistantRegistry}
    $script:interruptedProfile = Join-Path $fixture 'interrupted'
    function Save-CodexAssistantRegistry {
        param($Registry, [string]$StorePath)
        [IO.File]::WriteAllText((Join-Path $script:interruptedProfile 'arrived.txt'), 'concurrent-content')
        throw 'Simulated registration failure.'
    }
    try { Assert-Rejected { New-CodexAssistantInstance -Name '并发保留' -ProfileDir $script:interruptedProfile } } finally { Set-Item -LiteralPath Function:\Save-CodexAssistantRegistry -Value $saveImplementation }
    Assert-Registry ([IO.File]::ReadAllText((Join-Path $script:interruptedProfile 'arrived.txt')) -eq 'concurrent-content') 'Rollback removed concurrent content.'
    $third = New-CodexAssistantInstance -Name '第三个' -ProfileDir $empty
    Assert-Registry (@(Get-CodexAssistantInstances).Count -eq 4 -and @(Get-CodexAssistantRegisteredInstances).Count -eq 4 -and $third.ProfileDir -eq $empty) 'A newly registered or pre-existing instance was omitted.'
    $saved = Get-Content -LiteralPath $store -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Registry (@($saved.PSObject.Properties.Name).Count -eq 3 -and @($saved.instances[1].PSObject.Properties.Name).Count -eq 3) 'Registry contains fields outside metadata.'
    [pscustomobject]@{ Status='passed'; ContendedSelectMs=$contendedSelectMs; Checks='read-only default, create, Unicode/spaces, fresh layout, rename, selection, duplicate/invalid names, path overlap, aliases, junctions, nonempty protection, independent locks, atomic failure rollback, concurrent-content preservation, empty directory, metadata-only store' }
} finally {
    $env:USERPROFILE=$oldUser; $env:LOCALAPPDATA=$oldLocal
    if ([IO.Path]::GetFullPath((Split-Path -Parent $fixture)) -ine [IO.Path]::GetFullPath($fixtureParent)) { throw 'Fixture cleanup escaped its owner.' }
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
