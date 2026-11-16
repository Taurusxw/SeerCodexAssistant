$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
# Start-Job creates a fresh session, just like the launch button. Disable
# auto-loading so a parent session cannot accidentally hide missing imports.
$job = Start-Job -ScriptBlock {
    param($Root)
    $ErrorActionPreference = 'Stop'
    Import-Module ([IO.Path]::Combine($PSHOME, 'Modules\Microsoft.PowerShell.Management\Microsoft.PowerShell.Management.psd1')) -ErrorAction Stop
    Remove-Module Microsoft.PowerShell.Utility -Force -ErrorAction SilentlyContinue
    $PSModuleAutoLoadingPreference = 'None'
    if (Get-Command Get-FileHash -ErrorAction SilentlyContinue) {
        throw 'The cold worker already exposes Get-FileHash.'
    }
    . (Join-Path $Root 'launcher-core.ps1')
    $command = Get-Command Get-FileHash -ErrorAction Stop
    $expected = Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1'
    if ($command.Module.Path -ine $expected) {
        throw 'The launch worker loaded a utility module from another PowerShell host.'
    }
    $hash = Get-FileHash -LiteralPath (Join-Path $Root 'launcher-core.ps1') -Algorithm SHA256
    if ($hash.Hash -notmatch '^[0-9A-F]{64}$') {
        throw 'The launch worker could not perform file-integrity checks.'
    }
    [pscustomobject]@{Status='passed';Version=$PSVersionTable.PSVersion.ToString();Module=$command.Module.Path}
} -ArgumentList $project
try {
    if (-not (Wait-Job -Job $job -Timeout 20)) { throw 'The launch worker did not finish.' }
    $result = @(Receive-Job -Job $job -ErrorAction Stop)
    if ($job.State -ne 'Completed' -or $result.Count -ne 1 -or $result[0].Status -ne 'passed') {
        throw 'The cold launch worker failed dependency initialization.'
    }
    $result[0]
} finally {
    Stop-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
}
