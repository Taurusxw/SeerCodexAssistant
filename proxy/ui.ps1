# Candidate snapshots and source/region selection belong to the launcher view.
function Test-LauncherProxyBusy {
    return $null -ne $script:launchJob -or $null -ne $script:refreshJob -or (Test-MaintenanceBusy)
}

function Reset-LauncherProxyContext {
    $script:proxyView = [pscustomobject]@{ Candidates=@(); Source=$null; RegionId=$null }
    $script:updatingProxyPickers = $true
    try {
        $window.FindName('SourcePicker').SelectedItem = $window.FindName('SourcePicker').Items[0]
        $window.FindName('RegionPicker').ItemsSource = @()
        $window.FindName('RegionPickerPanel').Visibility = 'Collapsed'
    } finally { $script:updatingProxyPickers = $false }
}

function Get-LauncherProxySource {
    param($Candidate)
    if ($Candidate.Source -eq '365vpn') { return '365vpn' }
    return 'clash'
}

function Restore-LauncherConfiguration {
    $saved=Get-CodexLauncherSavedView -ProfileDir $script:activeInstance.ProfileDir
    $script:launcherVersion=$saved.Version
    $versionText.Text=if($saved.Version){"Codex $($saved.Version) · 上次读取"}else{'启动时核验 Codex 版本'}
    $script:proxyView.Source=$saved.Source
    $script:proxyView.RegionId=$saved.RegionId
    Set-LauncherProxyCandidates -Candidates @($saved.Candidates) -SelectedId $saved.SelectedId
    $script:instanceCandidatesLoaded=$true
    Update-LauncherControls
}

function Save-LauncherProxyView {
    try {
        $selected=$candidateList.SelectedItem
        Save-CodexLauncherView -ProfileDir $script:activeInstance.ProfileDir -SelectedId $(if($selected){$selected.Id}else{''}) -Source $script:proxyView.Source -RegionId $script:proxyView.RegionId -Version $script:launcherVersion
    } catch {
        Set-LauncherStatus -Title '显示设置未保存' -Detail $_.Exception.Message -Kind Error
    }
}

function Update-LauncherProxyView {
    param([string]$SelectedId)
    $state = $script:proxyView
    $sourceItems = @($state.Candidates | Where-Object { (Get-LauncherProxySource $_) -eq $state.Source })
    $requested = $sourceItems | Where-Object Id -eq $SelectedId | Select-Object -First 1
    $preferred = $sourceItems | Where-Object IsPreferred | Select-Object -First 1
    $region = $null
    if ($state.Source -eq '365vpn') {
        $region = if ($requested) { $requested } else { $sourceItems | Where-Object Id -eq $state.RegionId | Select-Object -First 1 }
        if (-not $region) { $region = $preferred }
        if (-not $region) { $region = $sourceItems | Where-Object ExpectedCountry -eq 'US' | Select-Object -First 1 }
        if (-not $region) { $region = $sourceItems | Select-Object -First 1 }
        $state.RegionId = if ($region) { $region.Id } else { $null }
        $visible = @($sourceItems | Where-Object Id -eq $state.RegionId)
    } else { $visible = $sourceItems }
    $selected = $visible | Where-Object { $_.Id -eq $SelectedId -and $_.IsSelectable } | Select-Object -First 1
    if (-not $selected) { $selected = $visible | Where-Object { $_.IsPreferred -and $_.IsSelectable } | Select-Object -First 1 }
    if (-not $selected) { $selected = $visible | Where-Object IsSelectable | Select-Object -First 1 }
    $script:updatingProxyPickers = $true
    $script:updatingCandidates = $true
    try {
        $window.FindName('SourcePicker').SelectedItem = $window.FindName('SourcePicker').Items | Where-Object Id -eq $state.Source | Select-Object -First 1
        $window.FindName('RegionPickerPanel').Visibility = if ($state.Source -eq '365vpn') { 'Visible' } else { 'Collapsed' }
        $window.FindName('RegionPicker').ItemsSource = @($state.Candidates | Where-Object { (Get-LauncherProxySource $_) -eq '365vpn' })
        $window.FindName('RegionPicker').SelectedItem = $region
        $candidateList.ItemsSource = $visible
        $candidateList.SelectedItem = $selected
        $timeZoneBox.Text = if ($selected) { if ($selected.TimeZone) { $selected.TimeZone } else { '首次检测后自动匹配' } } else { '' }
    } finally { $script:updatingCandidates = $false; $script:updatingProxyPickers = $false }
    $sourceName = if ($state.Source -eq '365vpn') { '365VPN' } else { 'Clash' }
    $candidateCountText.Text = if ($state.Source -eq '365vpn') { "365VPN · $($sourceItems.Count) 个地区" } else { "Clash · $($visible.Count) 个套装" }
    $emptyText.Visibility = if ($visible.Count) { 'Collapsed' } else { 'Visible' }
    if ($selected) {
        Set-LauncherStatus -Title '套装已载入' -Detail '启动时会核验线路出口并匹配时区。'
    } else {
        $detail = if ($state.Source -eq '365vpn') {
            if ($region -and $region.Summary) { $region.Summary } else { '请安装并登录 365VPN 后刷新地区配置。' }
        } else { '请在 Clash 中确认所选来源的节点配置后刷新。' }
        $emptyText.Text = $detail
        Set-LauncherStatus -Title "$sourceName 套装暂不可用" -Detail $(if ($visible.Count) { '可刷新配置，或切换地区、线路来源。' } else { $detail }) -Kind Error
    }
}

function Set-LauncherProxyCandidates {
    param([object[]]$Candidates, [string]$SelectedId)
    $script:proxyView.Candidates = @($Candidates)
    $selected = $Candidates | Where-Object Id -eq $SelectedId | Select-Object -First 1
    if (-not $script:proxyView.Source) {
        if (-not $selected) { $selected = $Candidates | Where-Object IsPreferred | Select-Object -First 1 }
        $script:proxyView.Source = if ($selected) { Get-LauncherProxySource $selected } else { 'clash' }
    }
    if ($selected) { $script:proxyView.Source = Get-LauncherProxySource $selected }
    Update-LauncherProxyView -SelectedId $SelectedId
}

function Complete-LauncherProxyCandidate {
    param($Context, $Data)
    if ($Context.ProfileDir -ine $script:activeInstance.ProfileDir) { return }
    $resolved = $script:proxyView.Candidates | Where-Object EnvironmentId -eq $Context.EnvironmentId | Select-Object -First 1
    if (-not $resolved) { return }
    $resolved.TimeZone = $Data.TimeZone
    $resolved.GeoIpText = $Data.GeoIp
    $resolved.GeoLocation = $Data.GeoLocation
    $resolved.StatusText = '已关联时区'
    $resolved.StatusBrush = '#14734E'
    if ($Context.Launch) { $resolved.PortText = $Data.Proxy }
    foreach ($candidate in $script:proxyView.Candidates) { $candidate.IsPreferred = $candidate.EnvironmentId -eq $Context.EnvironmentId }
    $script:updatingCandidates = $true
    try { $candidateList.Items.Refresh() } finally { $script:updatingCandidates = $false }
    if ($candidateList.SelectedItem -and $candidateList.SelectedItem.EnvironmentId -eq $Context.EnvironmentId) { $timeZoneBox.Text = $Data.TimeZone }
    Save-LauncherProxyView
}

function Initialize-LauncherProxyUi {
    $sourcePicker = $window.FindName('SourcePicker')
    $sourcePicker.ItemsSource = @([pscustomobject]@{Id='clash';Label='Clash 线路'}, [pscustomobject]@{Id='365vpn';Label='365VPN'})
    Reset-LauncherProxyContext
    $sourcePicker.Add_SelectionChanged({
        if ($script:updatingProxyPickers) { return }
        if (Test-LauncherProxyBusy) {
            $script:updatingProxyPickers = $true
            try { $window.FindName('SourcePicker').SelectedItem = $window.FindName('SourcePicker').Items | Where-Object Id -eq $(if($script:proxyView.Source){$script:proxyView.Source}else{'clash'}) | Select-Object -First 1 } finally { $script:updatingProxyPickers = $false }
            return
        }
        $source = $window.FindName('SourcePicker').SelectedItem
        if (-not $source) { return }
        $script:proxyView.Source = $source.Id
        Update-LauncherProxyView
        Update-LauncherControls
        Save-LauncherProxyView
    })
    $window.FindName('RegionPicker').Add_SelectionChanged({
        if ($script:updatingProxyPickers) { return }
        if (Test-LauncherProxyBusy) {
            $script:updatingProxyPickers = $true
            try { $window.FindName('RegionPicker').SelectedItem = $window.FindName('RegionPicker').Items | Where-Object Id -eq $script:proxyView.RegionId | Select-Object -First 1 } finally { $script:updatingProxyPickers = $false }
            return
        }
        $region = $window.FindName('RegionPicker').SelectedItem
        if (-not $region) { return }
        $script:proxyView.RegionId = $region.Id
        Update-LauncherProxyView -SelectedId $region.Id
        Update-LauncherControls
        Save-LauncherProxyView
    })
}
