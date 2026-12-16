$ErrorActionPreference='Stop'
$testRoot=Join-Path ([IO.Path]::GetTempPath()) ('seer-portable-view-'+[Guid]::NewGuid().ToString('N'))
$profile=Join-Path $testRoot '.codex'
$stateRoot=Join-Path $profile 'clash-runtime'
[void][IO.Directory]::CreateDirectory($stateRoot)
$oldUserProfile=$env:USERPROFILE
$oldLocalAppData=$env:LOCALAPPDATA

function Write-TestJson {
    param([string]$Path,$Value)
    [IO.File]::WriteAllText($Path,(ConvertTo-Json -InputObject $Value -Depth 8))
}

function Get-Codex1EnvironmentCandidates {
    param([string]$ProfileDir,[switch]$Refresh)
    $script:providerCalls++
    if($ProfileDir -ne $profile -or -not $Refresh){throw 'Unexpected provider request.'}
    if($script:providerFailure){throw $script:providerFailure}
    $script:providerRows
}

try {
    $env:USERPROFILE=$testRoot
    $env:LOCALAPPDATA=Join-Path $testRoot 'Local'
    . (Join-Path $PSScriptRoot '..\instances\registry.ps1')
    . (Join-Path $PSScriptRoot '..\proxy\view.ps1')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'portable-core.ps1') -Destination $testRoot
    . (Join-Path $testRoot 'portable-core.ps1')
    $settingsPath=Join-Path $testRoot 'portable-settings.json'
    $catalogPath=Join-Path $stateRoot 'catalog-cache.json'
    $viewPath=Join-Path $stateRoot 'launcher-view.json'
    $script:providerCalls=0
    $script:providerFailure='provider-fixture-failed'
    Write-TestJson $settingsPath @{schema_version=1;proxy_url=''}

    $firstRun=Get-CodexLauncherSavedView -ProfileDir $profile
    if($firstRun.SelectedId -ne 'portable-native' -or $firstRun.RequiresSelection -or $firstRun.CatalogError){
        throw 'First run did not select the configured local network.'
    }
    Save-CodexLauncherView -ProfileDir $profile -SelectedId 'custom-2' -Source 'clash' -Version '1.2.3'
    $savedView=[IO.File]::ReadAllText($viewPath)
    $script:providerRows=@(
        @{EnvironmentId='custom-1';Source='clash';Label='Alternative';IsSelectable=$true},
        @{EnvironmentId='custom-2';Source='clash';Label='Selected';IsSelectable=$true;TimeZone='UTC'}
    )
    Write-TestJson $catalogPath @{schema=1;candidates=$script:providerRows}
    Write-TestJson (Join-Path $stateRoot 'environments.json') @{environments=@{'custom-2'=@{timezone='America/Los_Angeles';ip='192.0.2.1'}}}
    $clashView=Get-CodexLauncherSavedView -ProfileDir $profile
    $selected=$clashView.Candidates | Where-Object Id -eq $clashView.SelectedId
    if($script:providerCalls -or $clashView.Source -ne 'clash' -or $clashView.SelectedId -ne 'custom-2' -or
        $clashView.ClashId -ne 'custom-2' -or $clashView.RequiresSelection -or $clashView.CatalogError -or
        -not $clashView.HasSavedCatalog -or $clashView.Version -ne '1.2.3' -or
        -not $selected.IsPreferred -or $selected.TimeZone -ne 'America/Los_Angeles' -or $selected.GeoIpText -ne '192.0.2.1') {
        throw 'Saved Clash choice was not restored entirely from local display data.'
    }

    [IO.File]::WriteAllText($catalogPath,'{ invalid JSON')
    $missingCatalog=Get-CodexLauncherSavedView -ProfileDir $profile
    if($script:providerCalls -or $missingCatalog.Source -ne 'clash' -or $missingCatalog.SelectedId -ne 'custom-2' -or
        -not $missingCatalog.RequiresSelection -or -not $missingCatalog.CatalogError -or $missingCatalog.HasSavedCatalog -or
        $missingCatalog.Candidates[0].IsPreferred -or [IO.File]::ReadAllText($viewPath) -ne $savedView) {
        throw 'A failed local catalog silently replaced the saved Clash preference.'
    }
    $script:providerRows[1].IsSelectable=$false
    $script:providerRows[1].Summary='fixture-line-config-error'
    Write-TestJson $catalogPath @{schema=1;candidates=$script:providerRows}
    $blockedLine=Get-CodexLauncherSavedView -ProfileDir $profile
    if($blockedLine.SelectedId -ne 'custom-2' -or -not $blockedLine.RequiresSelection -or $blockedLine.CatalogError -ne 'fixture-line-config-error') {
        throw 'A different selectable row hid the saved line failure.'
    }

    $refreshRows=[Collections.Generic.List[object]]::new()
    $refreshFailure=try {
        Get-Codex1EnvironmentCandidates -ProfileDir $profile -Refresh | ForEach-Object { $refreshRows.Add($_) }
        ''
    } catch { $_.Exception.Message }
    if($script:providerCalls -ne 1 -or $refreshFailure -ne $script:providerFailure -or $refreshRows.Count) {
        throw 'Explicit refresh hid the provider error or emitted a partial success.'
    }
    $script:providerFailure=''
    $refreshed=@(Get-Codex1EnvironmentCandidates -ProfileDir $profile -Refresh)
    if($script:providerCalls -ne 2 -or $refreshed.Count -ne 3 -or $refreshed[0].Id -ne 'portable-native') {
        throw 'Explicit refresh lost the local network option on success.'
    }

    Save-CodexLauncherView -ProfileDir $profile -SelectedId '365vpn-jp' -Source '365vpn' -RegionId '365vpn-us'
    Write-TestJson $catalogPath @{schema=1;candidates=@(@{EnvironmentId='365vpn-jp';Source='365vpn';Label='Japan';IsSelectable=$true})}
    $vpnView=Get-CodexLauncherSavedView -ProfileDir $profile
    if($script:providerCalls -ne 2 -or $vpnView.Source -ne '365vpn' -or $vpnView.SelectedId -ne '365vpn-jp' -or
        $vpnView.RegionId -ne '365vpn-jp' -or $vpnView.RequiresSelection) {
        throw 'Saved 365VPN choice did not take precedence over the remembered region.'
    }

    [IO.File]::Delete($viewPath)
    Write-TestJson $settingsPath @{schema_version=2;proxy_url=''}
    $invalidSettings=Get-CodexLauncherSavedView -ProfileDir $profile
    if($invalidSettings.Source -ne 'system' -or -not $invalidSettings.RequiresSelection -or
        $invalidSettings.CatalogError -notmatch 'schema_version' -or $invalidSettings.Candidates[0].IsSelectable) {
        throw 'An invalid configuration version prevented the launch page from explaining the error.'
    }
    $nativeFailure=try { Start-PortableNativeCodex -ProfileDir $profile; '' } catch { $_.Exception.Message }
    if($nativeFailure -ne $invalidSettings.CatalogError){throw 'Explicit launch did not report the configuration error.'}
    [IO.File]::WriteAllText($settingsPath,'{ malformed settings')
    $malformedSettings=Get-CodexLauncherSavedView -ProfileDir $profile
    if(-not $malformedSettings.RequiresSelection -or $malformedSettings.CatalogError -notmatch 'JSON') {
        throw 'Malformed settings did not produce a usable view with a diagnostic.'
    }
    Write-TestJson $settingsPath @{schema_version=1;proxy_url='socks5://127.0.0.1:7890'}
    $recovered=Get-CodexLauncherSavedView -ProfileDir $profile
    if($recovered.RequiresSelection -or $recovered.CatalogError -or -not $recovered.Candidates[0].IsSelectable) {
        throw 'Correcting the settings did not restore native launch eligibility.'
    }
    'Portable view regressions passed (75–78).'
} finally {
    $env:USERPROFILE=$oldUserProfile
    $env:LOCALAPPDATA=$oldLocalAppData
    $resolved=(Resolve-Path -LiteralPath $testRoot).ProviderPath
    if($resolved -eq $testRoot){Remove-Item -LiteralPath $resolved -Recurse -Force}
}
