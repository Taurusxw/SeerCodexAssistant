# Candidate snapshots and source/region selection belong to the launcher view.
function Test-LauncherProxyBusy {
    return $null -ne $script:launchJob -or $null -ne $script:refreshJob -or (Test-MaintenanceBusy)
}

function Reset-LauncherProxyContext {
    $script:proxyView = [pscustomobject]@{
        Candidates=@(); Source=$null; ClashId=$null; RegionId=$null; SystemId=$null
        CatalogError=''; RequiresSelection=$false
    }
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
    $versionText.Text=if($script:desktopVersionLabel){$script:desktopVersionLabel}elseif($saved.Version){"Codex $($saved.Version) · 上次读取"}else{'启动时核验 Codex 版本'}
    $state=$script:proxyView
    $state.Source=$saved.Source
    $state.ClashId=if($saved.ClashId){$saved.ClashId}elseif($state.Source -eq 'clash'){$saved.SelectedId}
    $state.RegionId=if($state.Source -eq '365vpn' -and $saved.SelectedId){$saved.SelectedId}else{$saved.RegionId}
    if($state.Source -eq 'system'){$state.SystemId=$saved.SelectedId}
    $state.CatalogError=[string]$saved.CatalogError
    $state.RequiresSelection=[bool]$saved.RequiresSelection
    $state.Candidates=@($saved.Candidates)
    Update-LauncherProxyView
    $script:instanceCandidatesLoaded=$true
    Update-LauncherControls
}

function Get-LauncherProxySelectionId {
    switch ($script:proxyView.Source) {
        'clash' { $script:proxyView.ClashId }
        '365vpn' { $script:proxyView.RegionId }
        'system' { $script:proxyView.SystemId }
    }
}

function Save-LauncherProxyView {
    try {
        Save-CodexLauncherView -ProfileDir $script:activeInstance.ProfileDir -SelectedId (Get-LauncherProxySelectionId) -Source $script:proxyView.Source -ClashId $script:proxyView.ClashId -RegionId $script:proxyView.RegionId -Version $script:launcherVersion
    } catch {
        Set-LauncherStatus -Title '显示设置未保存' -Detail $_.Exception.Message -Kind Error
    }
}

function Update-LauncherProxyView {
    $state = $script:proxyView
    $selectedId = Get-LauncherProxySelectionId
    $sourceItems = @($state.Candidates | Where-Object { (Get-LauncherProxySource $_) -eq $state.Source })
    $requested = $sourceItems | Where-Object Id -eq $SelectedId | Select-Object -First 1
    $preferred = $sourceItems | Where-Object IsPreferred | Select-Object -First 1
    $region = $null
    if ($state.Source -eq '365vpn') {
        $region = $requested
        if (-not $selectedId) {
            $region = $preferred
            if (-not $region) { $region = $sourceItems | Where-Object ExpectedCountry -eq 'US' | Select-Object -First 1 }
            if (-not $region) { $region = $sourceItems | Select-Object -First 1 }
        }
        $visible = @($sourceItems | Where-Object Id -eq $region.Id)
    } else { $visible = $sourceItems }
    $selected = $visible | Where-Object { $_.Id -eq $selectedId -and $_.IsSelectable } | Select-Object -First 1
    if ($state.RequiresSelection) { $selected = $null }
    elseif (-not $selectedId) {
        $selected = $visible | Where-Object { $_.IsPreferred -and $_.IsSelectable } | Select-Object -First 1
        if (-not $selected) { $selected = $visible | Where-Object IsSelectable | Select-Object -First 1 }
    }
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
    $sourceName = switch ($state.Source) { '365vpn' { '365VPN' }; 'system' { '当前网络' }; default { 'Clash' } }
    $candidateCountText.Text = if ($state.Source -eq '365vpn') { "365VPN · $($sourceItems.Count) 个地区" } else { "Clash · $($visible.Count) 个套装" }
    $emptyText.Visibility = if ($visible.Count) { 'Collapsed' } else { 'Visible' }
    if ($state.CatalogError) {
        $emptyText.Text = '请刷新线路后核对选项。'
        Set-LauncherStatus -Title '线路配置读取失败' -Detail $state.CatalogError -Kind Error
    } elseif ($selected) {
        Set-LauncherStatus -Title '套装已载入' -Detail '启动时会核验线路出口并匹配时区。'
    } elseif ($selectedId) {
        $detail = if ($requested -and $requested.Summary) { $requested.Summary } else { '请刷新线路，或明确选择其他可用线路。' }
        $emptyText.Text = $detail
        Set-LauncherStatus -Title "$sourceName 已选线路暂不可用" -Detail $detail -Kind Error
    } else {
        $explanation = $visible | Where-Object Summary | Select-Object -First 1
        $detail = if ($explanation) { $explanation.Summary } elseif ($state.Source -eq '365vpn') {
            '请安装并登录 365VPN 后刷新地区配置。'
        } elseif ($state.Source -eq 'system') { '请检查便携版网络配置后刷新。' }
        else { '请在 Clash 中确认所选来源的节点配置后刷新。' }
        $emptyText.Text = $detail
        Set-LauncherStatus -Title "$sourceName 套装暂不可用" -Detail $detail -Kind Error
    }
}

function Set-LauncherProxySelection {
    param($Candidate)
    switch ($script:proxyView.Source) {
        'clash' { $script:proxyView.ClashId = $Candidate.Id }
        '365vpn' { $script:proxyView.RegionId = $Candidate.Id }
        'system' { $script:proxyView.SystemId = $Candidate.Id }
    }
    $script:proxyView.RequiresSelection = $false
    $script:proxyView.CatalogError = ''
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
    $script:updatingCandidates = $true
    try { $candidateList.Items.Refresh() } finally { $script:updatingCandidates = $false }
    if ($candidateList.SelectedItem -and $candidateList.SelectedItem.EnvironmentId -eq $Context.EnvironmentId) { $timeZoneBox.Text = $Data.TimeZone }
    if ($Context.Launch) {
        Set-LauncherProxySelection -Candidate $resolved
        Save-LauncherProxyView
    }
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
        $script:proxyView.RequiresSelection = $false
        $script:proxyView.CatalogError = ''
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
        Set-LauncherProxySelection -Candidate $region
        Update-LauncherProxyView
        Update-LauncherControls
        Save-LauncherProxyView
    })
}
