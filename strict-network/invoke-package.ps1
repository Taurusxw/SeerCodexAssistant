param(
    [Parameter(Mandatory=$true)][string]$Family,
    [Parameter(Mandatory=$true)][string]$App,
    [Parameter(Mandatory=$true)][string]$Helper,
    [Parameter(Mandatory=$true)][string]$Payload
)
$ErrorActionPreference = 'Stop'
Invoke-CommandInDesktopPackage -PackageFamilyName $Family -AppId $App -PreventBreakaway -Command $Helper -Args ('--codex-instance-launch ' + $Payload) | Out-Null
