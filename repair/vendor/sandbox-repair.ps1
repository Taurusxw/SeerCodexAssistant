[CmdletBinding()]
param(
    [ValidateSet('Status', 'Repair', 'Loop')]
    [string]$Mode = 'Status',
    [string]$ConfigRoot = (Join-Path $env:USERPROFILE '.codex'),
    [string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\hotpatches\sandbox-repair'),
    [ValidateRange(5, 3600)]
    [int]$IntervalSeconds = 15
)

$ErrorActionPreference = 'Stop'
$Script:Version = '1.0.0'
$Script:ConfigRoot = [IO.Path]::GetFullPath($ConfigRoot)
$Script:StateRoot = [IO.Path]::GetFullPath($StateRoot)
$Script:SandboxRoot = Join-Path $Script:ConfigRoot '.sandbox'
$Script:SandboxBin = Join-Path $Script:ConfigRoot '.sandbox-bin'
$Script:SetupErrorPath = Join-Path $Script:SandboxRoot 'setup_error.json'
$Script:SetupMarkerPath = Join-Path $Script:SandboxRoot 'setup_marker.json'
$Script:LogPath = Join-Path $Script:StateRoot 'sandbox-repair.log'
$Script:InitialSddlPath = Join-Path $Script:StateRoot 'sandbox-bin.sddl.initial.txt'

function Write-RepairLog {
    param([Parameter(Mandatory)][string]$Message)
    New-Item -ItemType Directory -Path $Script:StateRoot -Force | Out-Null
    Add-Content -LiteralPath $Script:LogPath -Value ('{0} {1}' -f ([DateTime]::Now.ToString('s')), $Message) -Encoding UTF8
    if ((Get-Item -LiteralPath $Script:LogPath).Length -gt 131072) {
        Move-Item -LiteralPath $Script:LogPath -Destination (Join-Path $Script:StateRoot 'sandbox-repair.previous.log') -Force
    }
}

function Get-SetupError {
    if (-not (Test-Path -LiteralPath $Script:SetupErrorPath)) { return $null }
    try { return (Get-Content -LiteralPath $Script:SetupErrorPath -Raw | ConvertFrom-Json) } catch { return [pscustomobject]@{ code = 'unreadable'; message = $_.Exception.Message } }
}

function Get-AclState {
    if (-not (Test-Path -LiteralPath $Script:SandboxBin -PathType Container)) {
        return [pscustomobject]@{ Exists = $false; SystemWriteDac = $false; AdministratorsWriteDac = $false; Sddl = $null }
    }
    $acl = (Get-Item -LiteralPath $Script:SandboxBin -Force).GetAccessControl()
    $system = $false
    $administrators = $false
    foreach ($rule in @($acl.Access)) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        $identity = [string]$rule.IdentityReference.Value
        $rights = [string]$rule.FileSystemRights
        $hasWriteDac = ($rights -match 'FullControl|ChangePermissions')
        if ($hasWriteDac -and $identity -in @('NT AUTHORITY\SYSTEM', 'SYSTEM')) { $system = $true }
        if ($hasWriteDac -and $identity -in @('BUILTIN\Administrators', 'Administrators')) { $administrators = $true }
    }
    return [pscustomobject]@{ Exists = $true; SystemWriteDac = $system; AdministratorsWriteDac = $administrators; Sddl = $acl.Sddl }
}

function Get-RepairStatus {
    $error = Get-SetupError
    $acl = Get-AclState
    [pscustomobject]@{
        Version = $Script:Version
        ConfigRoot = $Script:ConfigRoot
        SandboxBin = $Script:SandboxBin
        SetupError = if ($null -ne $error) { [string]$error.code } else { $null }
        SetupMarkerPresent = (Test-Path -LiteralPath $Script:SetupMarkerPath)
        SandboxBinExists = $acl.Exists
        SystemWriteDac = $acl.SystemWriteDac
        AdministratorsWriteDac = $acl.AdministratorsWriteDac
        NeedsAclRepair = ($acl.Exists -and (-not $acl.SystemWriteDac -or -not $acl.AdministratorsWriteDac))
        LogPath = $Script:LogPath
    }
}

function Invoke-Repair {
    $status = Get-RepairStatus
    if (-not $status.SandboxBinExists) {
        Write-RepairLog 'sandbox-bin missing; waiting for Codex to create it.'
        return [pscustomobject]@{ Changed = $false; Result = 'missing'; Status = $status }
    }
    if (-not $status.NeedsAclRepair) {
        return [pscustomobject]@{ Changed = $false; Result = 'healthy'; Status = $status }
    }
    New-Item -ItemType Directory -Path $Script:StateRoot -Force | Out-Null
    if (-not (Test-Path -LiteralPath $Script:InitialSddlPath)) {
        $acl = (Get-Item -LiteralPath $Script:SandboxBin -Force).GetAccessControl()
        Set-Content -LiteralPath $Script:InitialSddlPath -Value $acl.Sddl -Encoding UTF8
    }
    $arguments = @(
        $Script:SandboxBin,
        '/grant', '*S-1-5-18:(OI)(CI)(F)',
        '/grant', '*S-1-5-32-544:(OI)(CI)(F)'
    )
    $output = @(& icacls.exe @arguments 2>&1)
    $after = Get-RepairStatus
    if ($after.NeedsAclRepair) {
        Write-RepairLog ('ACL repair failed; icacls_exit={0}' -f $LASTEXITCODE)
        return [pscustomobject]@{ Changed = $false; Result = 'failed'; Status = $after; ToolOutput = (($output -join ' ') -replace '\s+', ' ').Trim() }
    }
    Write-RepairLog 'ACL repair completed for SYSTEM and Administrators; sandbox group remains read/execute.'
    return [pscustomobject]@{ Changed = $true; Result = 'repaired'; Status = $after }
}

if ($MyInvocation.InvocationName -eq '.') { return }

switch ($Mode) {
    'Status' { Get-RepairStatus | ConvertTo-Json -Depth 6 }
    'Repair' { Invoke-Repair | ConvertTo-Json -Depth 7 }
    'Loop' {
        while ($true) {
            try { Invoke-Repair | Out-Null } catch { Write-RepairLog ('repair error: ' + $_.Exception.Message) }
            Start-Sleep -Seconds $IntervalSeconds
        }
    }
}
