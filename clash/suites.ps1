. (Join-Path (Split-Path -Parent $PSScriptRoot) 'proxy\suites.ps1')

function Invoke-ClashEnvironmentRuntime {
    param([string[]]$Arguments, [string]$ProfileDir = (Join-Path $env:USERPROFILE '.codex1'))
    Invoke-ProxyEnvironmentRuntime -Arguments $Arguments -ProfileDir $ProfileDir
}
