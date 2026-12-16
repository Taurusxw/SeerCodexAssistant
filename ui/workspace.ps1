$script:launcherPages = [ordered]@{
    launch = @{
        RefreshLabel = '刷新线路'
        Refresh = { Reset-LauncherRunState; Refresh-LauncherCandidates -Force }
        Hint = '默认使用基础后台和系统时区。'
    }
    repair = @{
        RefreshLabel = '刷新状态'
        Refresh = { Refresh-MaintenanceState }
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
    $window=[Windows.Markup.XamlReader]::Parse($shell.OuterXml)
    $window.Icon=[Windows.Media.Imaging.BitmapFrame]::Create([uri](Join-Path $PSScriptRoot 'assistant.ico'))
    return $window
}

function Update-LauncherWorkspace {
    param($Window)
    $route = [string]$Window.FindName('WorkspaceTabs').SelectedItem.Tag
    $page = $script:launcherPages[$route]
    if (-not $page) { return }
    $fixedAccount = $page.Scope -eq 'Codex1'
    $Window.FindName('InstancePicker').Visibility = if ($fixedAccount) { 'Collapsed' } else { 'Visible' }
    $Window.FindName('InstanceActions').Visibility = $Window.FindName('InstancePicker').Visibility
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

function Get-LauncherGoalFileText {
    param([Parameter(Mandatory)][string[]]$Paths)
    $references = foreach ($path in $Paths) {
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($file -isnot [IO.FileInfo]) { throw '请选择文件。' }
        '"' + $file.FullName + '"'
    }
    "请先读取以下本机文件，再完成我的目标。`r`n" + ($references -join "`r`n")
}

function Initialize-LauncherWorkspace {
    param($Window)
    $Window.FindName('CopyGoalFilesButton').Add_Click({
        param($sender, $event)
        $owner = [Windows.Window]::GetWindow($sender)
        $hint = $owner.FindName('GoalFilesHint')
        $picker = [Microsoft.Win32.OpenFileDialog]::new()
        $picker.Title = '选择目标要读取的本机文件'
        $picker.Multiselect = $true
        if ($picker.ShowDialog($owner) -ne $true) { return }
        try {
            $text = Get-LauncherGoalFileText -Paths $picker.FileNames
            [Windows.Clipboard]::SetText($text)
            $hint.Text = "已复制 $($picker.FileNames.Count) 个文件路径，粘贴到目标正文即可。"
        } catch {
            $hint.Text = '复制失败，请检查文件和剪贴板后重试。'
        }
    })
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
