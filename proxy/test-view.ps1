$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'view.ps1')
$owner=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\.runtime\instant-launcher\view-tests'))
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
$script:checks=0
function Assert-View([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
function Start-Job {throw 'Local view loading must not start a job.'}
function Get-CodexInstalledVersion {throw 'Local view loading must not query the package.'}
function Get-Codex1EnvironmentCandidates {throw 'Local view loading must not scan providers.'}
function Write-FixtureJson($Path,$Value){[void][IO.Directory]::CreateDirectory((Split-Path $Path));[IO.File]::WriteAllText($Path,($Value|ConvertTo-Json -Depth 8),(New-Object Text.UTF8Encoding($false)))}
try {
    $first=Join-Path $fixture 'first';$second=Join-Path $fixture 'second'
    $empty=Get-CodexLauncherSavedView -ProfileDir $first
    Assert-View ($empty.SelectedId -eq 'ea-us' -and $empty.Candidates.Count -eq 5) 'A new instance did not have local default choices.'
    Assert-View (@($empty.Candidates|Where-Object Id -in @('365vpn-us','365vpn-sg','365vpn-jp')).Count -eq 3) 'US, Singapore and Japan were not available without a scan.'
    Assert-View (-not (Test-Path -LiteralPath $first)) 'Reading defaults created user files.'
    $rows=@(
        [pscustomobject]@{EnvironmentId='ea-us';Label='ea-果冻 · 美国';Source='clash';ExpectedCountry='US';TimeZone='America/Los_Angeles';IsSelectable=$true},
        [pscustomobject]@{EnvironmentId='365vpn-jp';Label='365VPN · 日本';Source='365vpn';Region='日本';ExpectedCountry='JP';TimeZone='wrong-fixture-zone';IsSelectable=$true}
    )
    Write-FixtureJson (Join-Path $first 'clash-runtime\catalog-cache.json') @{schema=1;saved_at=1;signature=@('obsolete-fixture-signature');candidates=$rows}
    Write-FixtureJson (Join-Path $first 'clash-runtime\environments.json') @{selected_id='365vpn-jp';environments=@{'365vpn-jp'=@{timezone='Asia/Tokyo';ip='192.0.2.1';location='Tokyo, JP'}}}
    $old=Get-CodexLauncherSavedView -ProfileDir $first
    Assert-View (@($old.Candidates|Where-Object Id -in @('365vpn-us','365vpn-sg','365vpn-jp')).Count -eq 3) 'A partial catalog hid a default 365VPN region.'
    Assert-View ($old.HasSavedCatalog -and $old.Source -eq '365vpn' -and $old.SelectedId -eq '365vpn-jp') 'An old display snapshot was not immediately usable.'
    $japan=$old.Candidates|Where-Object Id -eq '365vpn-jp'
    Assert-View ($japan.TimeZone -eq 'Asia/Tokyo' -and $japan.GeoIpText -eq '192.0.2.1') 'The current profile association did not overlay the snapshot.'
    Save-CodexLauncherView -ProfileDir $first -SelectedId ea-us -Source clash -RegionId 365vpn-jp -Version '0.166.0-alpha.5.1'
    $saved=Get-CodexLauncherSavedView -ProfileDir $first
    Assert-View ($saved.SelectedId -eq 'ea-us' -and $saved.Source -eq 'clash' -and $saved.Version -eq '0.166.0-alpha.5.1') 'A local selection did not survive reopening.'
    $state=Read-CodexLauncherJson (Join-Path $first 'clash-runtime\environments.json')
    Assert-View ($state.selected_id -eq '365vpn-jp' -and $state.environments.'365vpn-jp'.timezone -eq 'Asia/Tokyo') 'Display preferences changed the validated runtime association.'
    $rows=@($rows | Where-Object EnvironmentId -ne 'ea-us')
    Write-FixtureJson (Join-Path $first 'clash-runtime\catalog-cache.json') @{schema=1;candidates=$rows}
    $missing=Get-CodexLauncherSavedView -ProfileDir $first
    Assert-View ($missing.SelectedId -eq 'ea-us' -and $missing.ClashId -eq 'ea-us' -and -not @($missing.Candidates | Where-Object Id -eq 'ea-us').Count) 'A missing Clash candidate was replaced while restoring the display.'
    Save-CodexLauncherView -ProfileDir $first -SelectedId 365vpn-jp -Source 365vpn -ClashId ea-us -RegionId 365vpn-jp
    $otherSource=Get-CodexLauncherSavedView -ProfileDir $first
    Assert-View ($otherSource.Source -eq '365vpn' -and $otherSource.ClashId -eq 'ea-us') 'A saved source change lost the separate Clash selection.'
    Save-CodexLauncherView -ProfileDir $first -SelectedId ea-us -Source clash -ClashId ea-us -RegionId 365vpn-jp -Version '0.166.0-alpha.5.1'
    Save-CodexLauncherView -ProfileDir $second -SelectedId 365vpn-us -Source 365vpn -RegionId 365vpn-us -Version '0.166.0-alpha.5.1'
    $other=Get-CodexLauncherSavedView -ProfileDir $second
    Assert-View ($other.SelectedId -eq '365vpn-us' -and $other.Source -eq '365vpn') 'A separate instance did not restore its own source.'
    Assert-View ((Get-CodexLauncherSavedView -ProfileDir $first).Source -eq 'clash') 'Display settings crossed instance profiles.'
    foreach($id in @('365vpn-sg','365vpn-jp','365vpn-us','365vpn-sg')){
        Save-CodexLauncherView -ProfileDir $second -SelectedId $id -Source 365vpn -RegionId $id -Version '0.166.0-alpha.5.1'
        $updated=Get-CodexLauncherSavedView -ProfileDir $second
        Assert-View ($updated.SelectedId -eq $id -and $updated.RegionId -eq $id) 'Replacing saved region settings failed.'
    }
    Assert-View (@(Get-ChildItem -LiteralPath (Join-Path $second 'clash-runtime') -Filter '*.pending').Count -eq 0 -and (Get-CodexLauncherSavedView -ProfileDir $first).SelectedId -eq 'ea-us') 'A repeated save left staging files or changed another instance.'
    $path=Join-Path $second 'clash-runtime\launcher-view.json'
    $wrong=Read-CodexLauncherJson $path;$wrong.profile_dir=$first;Write-FixtureJson $path $wrong
    Assert-View ((Get-CodexLauncherSavedView -ProfileDir $second).SelectedId -eq 'ea-us') 'A snapshot belonging to another profile was accepted.'
    [IO.File]::WriteAllText((Join-Path $first 'clash-runtime\catalog-cache.json'),'broken JSON')
    Assert-View ((Get-CodexLauncherSavedView -ProfileDir $first).Candidates.Count -ge 3) 'A damaged display snapshot blocked local choices.'
    [pscustomobject]@{Status='passed';Checks=$script:checks;BackgroundJobs=0;ProviderScans=0;PowerShell=$PSVersionTable.PSVersion.ToString()}
} finally {
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine $owner){throw 'Fixture cleanup escaped its owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
