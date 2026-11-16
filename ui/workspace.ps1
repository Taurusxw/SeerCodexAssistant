$script:launcherPages = [ordered]@{
    launch = @{
        RefreshLabel = '刷新线路'
        Refresh = { Reset-LauncherRunState; Refresh-LauncherCandidates -Force }
        Hint = '启动时核对版本和沙盒兼容性。'
    }
    runtime = @{
        RefreshLabel = '刷新状态'
        Refresh = { Refresh-MaintenanceState }
        Hint = '实例完全退出时，当前任务会随之结束。'
    }
    repair = @{
        RefreshLabel = '刷新状态'
        Refresh = { Refresh-MaintenanceState }
        Hint = '实例运行时仅检查，关闭后可修复。'
    }
    chat = @{ Scope = 'Codex1' }
    diagnostics = @{
        RefreshLabel = '刷新日志'
        Refresh = { Refresh-LauncherErrorStatistics }
        Hint = '打开此页时，每 30 秒更新一次。'
    }
    model = @{
        RefreshLabel = '刷新结果'
        Refresh = { Refresh-LauncherModelTrace }
    }
}

function New-LauncherWorkspaceWindow {
    # Merge trusted, local fragments before loading WPF so all controls share a namescope.
    $shell = [xml][IO.File]::ReadAllText((Join-Path $PSScriptRoot 'shell.xaml'))
    $theme = [xml][IO.File]::ReadAllText((Join-Path $PSScriptRoot 'theme.xaml'))
    $namespaces = New-Object System.Xml.XmlNamespaceManager($shell.NameTable)
    $namespaces.AddNamespace('w', $shell.DocumentElement.NamespaceURI)
    $namespaces.AddNamespace('x', 'http://schemas.microsoft.com/winfx/2006/xaml')
    $resources = $shell.SelectSingleNode('/w:Window/w:Window.Resources', $namespaces)
    $tabs = $shell.SelectSingleNode('//*[@x:Name="WorkspaceTabs"]', $namespaces)
    $actions = $shell.SelectSingleNode('//*[@x:Name="WorkspaceActions"]', $namespaces)
    $null = $resources.AppendChild($shell.ImportNode($theme.DocumentElement, $true))
    foreach ($route in $script:launcherPages.Keys) {
        $fragment = [xml][IO.File]::ReadAllText((Join-Path $PSScriptRoot "pages\$route.xaml"))
        $tab = $fragment.DocumentElement.TabItem
        $tab.SetAttribute('Tag', $route)
        $null = $tabs.AppendChild($shell.ImportNode($tab, $true))
        $toolbar = $fragment.DocumentElement.StackPanel
        if ($toolbar) {
            $toolbar.SetAttribute('Tag', $route)
            $toolbar.SetAttribute('Visibility', 'Collapsed')
            $null = $actions.AppendChild($shell.ImportNode($toolbar, $true))
        }
    }
    [Windows.Markup.XamlReader]::Parse($shell.OuterXml)
}

function Update-LauncherWorkspace {
    param($Window)
    $route = [string]$Window.FindName('WorkspaceTabs').SelectedItem.Tag
    $page = $script:launcherPages[$route]
    if (-not $page) { return }
    $fixedAccount = $page.Scope -eq 'Codex1'
    $Window.FindName('InstancePicker').Visibility = if ($fixedAccount) { 'Collapsed' } else { 'Visible' }
    $Window.FindName('ContextStrip').Visibility = if ($fixedAccount) { 'Collapsed' } else { 'Visible' }
    $Window.FindName('ChatScopeBadge').Visibility = if ($fixedAccount) { 'Visible' } else { 'Collapsed' }
    foreach ($toolbar in $Window.FindName('WorkspaceActions').Children) {
        $toolbar.Visibility = if ($toolbar.Tag -eq $route) { 'Visible' } else { 'Collapsed' }
    }
    $refresh = $Window.FindName('RefreshButton')
    $refresh.Content = $page.RefreshLabel
    $refresh.Visibility = if ($page.Refresh) { 'Visible' } else { 'Collapsed' }
    $hint = $Window.FindName('ActionHint')
    $hint.Text = [string]$page.Hint
    $hint.Visibility = if ($page.Hint) { 'Visible' } else { 'Collapsed' }
}

function Initialize-LauncherWorkspace {
    param($Window)
    $root = $Window.FindName('LauncherRoot')
    $tabs = $Window.FindName('WorkspaceTabs')
    $root.Add_SizeChanged({
        param($sender, $event)
        if (-not $event.WidthChanged) { return }
        $tabs = $sender.FindName('WorkspaceTabs')
        $placement = if ($event.NewSize.Width -lt 700) { 'Top' } else { 'Left' }
        if ($tabs.TabStripPlacement -ne $placement) { $tabs.TabStripPlacement = $placement }
    })
    $tabs.Add_SelectionChanged({
        param($sender, $event)
        if ($event.Source -eq $sender) { Update-LauncherWorkspace -Window ([Windows.Window]::GetWindow($sender)) }
    })
    $Window.FindName('RefreshButton').Add_Click({
        param($sender, $event)
        $owner = [Windows.Window]::GetWindow($sender)
        $route = [string]$owner.FindName('WorkspaceTabs').SelectedItem.Tag
        $refresh = $script:launcherPages[$route].Refresh
        if ($refresh) { & $refresh }
    })
    Update-LauncherWorkspace -Window $Window
}
