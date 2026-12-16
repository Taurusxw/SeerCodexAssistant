$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'core.ps1')
function Get-CodexSandboxOwnership {$null}
$script:checks=0
function Assert-Access([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
$fixtureParent=Join-Path $PSScriptRoot '.test-fixtures'
$fixture=Join-Path $fixtureParent ([Guid]::NewGuid().ToString('N'))
$profile=Join-Path $fixture 'profile'
$bin=Join-Path $profile '.sandbox-bin'
$outside=Join-Path $fixture 'other-profile'
[void][IO.Directory]::CreateDirectory($bin)
[void][IO.Directory]::CreateDirectory($outside)
$junction=$null
try {
    $beforeAcl=(Get-Acl -LiteralPath $bin).Sddl
    $outsideAcl=(Get-Acl -LiteralPath $outside).Sddl
    $script:testOwner=(Get-Acl -LiteralPath $bin).GetOwner([Security.Principal.SecurityIdentifier]).Value
    $script:originalOwner=$script:testOwner
    $script:ownerCalls=0
    $script:failOwner=$false
    function Test-CodexSandboxAccessAdmin {$true}
    function Get-CodexSandboxBinOwnerSid {param($Path);if($Path -ine $bin){throw 'Unexpected owner target.'};$script:testOwner}
    function Set-CodexSandboxBinSystemOwner {
        param($Path)
        if($Path -ine $bin){throw 'Ownership repair widened its target.'}
        $script:ownerCalls++
        if($script:failOwner){throw 'Simulated native owner failure.'}
        $script:testOwner='S-1-5-18'
    }
    $result=Repair-Codex1SandboxAccess -ConfigRoot $profile -ElevatedWorker
    Assert-Access ($result.Changed -and $result.OwnerSid -eq 'S-1-5-18' -and $script:ownerCalls -eq 1) 'Owner repair did not request precisely one SYSTEM ownership change.'
    $saved=[IO.File]::ReadAllText($result.BackupPath)
    $backup=$saved|ConvertFrom-Json
    Assert-Access ($backup.Path -eq $bin -and $backup.OwnerSid -eq $script:originalOwner -and $backup.Sddl -eq $beforeAcl) 'Original owner and DACL backup missing.'
    Assert-Access ((Get-Acl -LiteralPath $bin).Sddl -eq $beforeAcl -and (Get-Acl -LiteralPath $outside).Sddl -eq $outsideAcl) 'Ownership orchestration modified a DACL or another profile.'
    $result=Repair-Codex1SandboxAccess -ConfigRoot $profile
    Assert-Access (-not $result.Changed -and $script:ownerCalls -eq 1 -and [IO.File]::ReadAllText($result.BackupPath) -ceq $saved) 'Healthy ownership did not remain idempotent.'
    $script:testOwner=$script:originalOwner;$script:failOwner=$true
    $failed=$false
    try {Repair-Codex1SandboxAccess -ConfigRoot $profile -ElevatedWorker}catch{$failed=$true}
    Assert-Access $failed 'Failed ownership repair reported success.'
    Assert-Access ([IO.File]::ReadAllText($result.BackupPath) -ceq $saved) 'A repeat attempt replaced the original permission backup.'
    $script:failOwner=$false;$script:testOwner='S-1-5-18'
    $script:Codex1RepairProfile=$profile
    $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
    $run=Join-Path $profile 'assistant-instance\repair-reports\fixture'
    [void][IO.Directory]::CreateDirectory($run)
    $cli=Join-Path $profile 'fixture-cli.exe'
    [IO.File]::WriteAllText($cli,'never executed')
    $script:loseOwner=$false
    $script:setupCompleted=$true
    $script:loopbackVerified=$true
    function Invoke-CodexSandboxRepairSession {
        param($CliPath,$ConfigRoot,$ProbeRoot)
        if($script:loseOwner){$script:testOwner=$script:originalOwner}
        [pscustomobject]@{Mode='elevated';SetupCompleted=$script:setupCompleted;ReadWriteVerified=$true;ProbeRoot=$ProbeRoot}
    }
    $script:failIsolation=$false
    function Test-Codex1SandboxIsolation {
        param($CliPath,$ConfigRoot,$ProbeRoot,$SandboxNamespace)
        if($script:failIsolation){throw 'Simulated network isolation failure.'}
        [pscustomobject]@{ReadOnlyVerified=$true;LoopbackPolicyVerified=$script:loopbackVerified;NetworkIsolationVerified=$true}
    }
    $native=Repair-CodexSandbox -CliPath $cli -ConfigRoot $profile -StateRoot (Join-Path $profile 'assistant-instance\repair-sandbox-state') -RunRoot $run
    Assert-Access ($native.SetupCompleted -and $native.ReadWriteVerified -and $native.MaintenanceOwnerSid -eq 'S-1-5-18') 'Official setup proof or persistent owner proof was lost.'
    foreach($phase in 'setupCompleted','loopbackVerified'){
        Set-Variable -Scope Script -Name $phase -Value $false
        $fixedBefore=@($script:RepairResults|Where-Object State -eq 'fixed').Count
        $failed=$false
        try {$null=Repair-CodexSandbox -CliPath $cli -ConfigRoot $profile -StateRoot (Join-Path $profile 'assistant-instance\repair-sandbox-state') -RunRoot $run}catch{$failed=$true}
        Assert-Access ($failed -and @($script:RepairResults|Where-Object State -eq 'fixed').Count -eq $fixedBefore) 'An incomplete sandbox receipt reported success.'
        Set-Variable -Scope Script -Name $phase -Value $true
    }
    $script:failIsolation=$true
    $failed=$false
    try {Repair-CodexSandbox -CliPath $cli -ConfigRoot $profile -StateRoot (Join-Path $profile 'assistant-instance\repair-sandbox-state') -RunRoot $run}catch{$failed=$true}
    Assert-Access $failed 'A network isolation failure reported success.'
    $script:failIsolation=$false
    $script:loseOwner=$true
    $failed=$false
    try {Repair-CodexSandbox -CliPath $cli -ConfigRoot $profile -StateRoot (Join-Path $profile 'assistant-instance\repair-sandbox-state') -RunRoot $run}catch{$failed=$true}
    Assert-Access $failed 'Setup that lost maintenance ownership reported success.'
    $failed=$false
    try {Assert-CodexSandboxAccessPath -Path $outside -ProfileRoot $profile}catch{$failed=$true}
    Assert-Access $failed 'Access guard accepted another profile.'
    [IO.Directory]::Delete($bin)
    $junction=$bin
    $null=New-Item -ItemType Junction -Path $junction -Target $outside
    $failed=$false
    try {Repair-Codex1SandboxAccess -ConfigRoot $profile}catch{$failed=$_.Exception.Message.Contains($bin)}
    Assert-Access $failed 'Linked sandbox-bin was accepted or its failure omitted the path.'
    [pscustomobject]@{Status='passed';Checks=$script:checks;PowerShell=$PSVersionTable.PSVersion.ToString();Scope='synthetic profiles; native ownership command and setup mocked'}
}finally{
    if($junction -and [IO.Directory]::Exists($junction)){[IO.Directory]::Delete($junction)}
    if([IO.Path]::GetFullPath((Split-Path $fixture)) -ine [IO.Path]::GetFullPath($fixtureParent)){throw 'Fixture cleanup escaped owner.'}
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
