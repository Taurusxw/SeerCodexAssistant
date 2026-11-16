param([switch]$StartOnLaunch)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'instances\launcher-window.ps1')
$script:launcherWindowLease = Enter-LauncherWindow -Scope $PSScriptRoot
if ($null -eq $script:launcherWindowLease) { return }
try {
. (Join-Path $PSScriptRoot 'launcher-core.ps1')
Add-Type -AssemblyName PresentationCore, PresentationFramework, WindowsBase

. (Join-Path $PSScriptRoot 'ui\workspace.ps1')
$window = New-LauncherWorkspaceWindow
Connect-LauncherWindow -Window $window -Lease $script:launcherWindowLease
$workArea = [System.Windows.SystemParameters]::WorkArea
$window.Width = [Math]::Min($window.Width, $workArea.Width - 24)
$window.Height = [Math]::Min($window.Height, $workArea.Height - 24)
$window.MinWidth = [Math]::Min($window.MinWidth, $window.Width)
$window.MinHeight = [Math]::Min($window.MinHeight, $window.Height)
$versionText = $window.FindName('VersionText')
$candidateCountText = $window.FindName('CandidateCountText')
$candidateList = $window.FindName('CandidateList')
$timeZoneBox = $window.FindName('TimeZoneBox')
$statusText = $window.FindName('StatusText')
$statusDetail = $window.FindName('StatusDetail')
$statusDot = $window.FindName('StatusDot')
$window.FindName('ErrorDetails').Add_Expanded({
    $window.FindName('StatusPanel').UpdateLayout()
    $window.FindName('ErrorDetails').BringIntoView()
})
$emptyText = $window.FindName('EmptyText')
$refreshButton = $window.FindName('RefreshButton')
$validateButton = $window.FindName('ValidateButton')
$startButton = $window.FindName('StartButton')
$basicStartButton = $window.FindName('BasicStartButton')
$script:launcherProjectRoot=$PSScriptRoot
. (Join-Path $PSScriptRoot 'instances\tasks-ui.ps1')
Initialize-LauncherTasks
$script:updatingCandidates = $false
$script:autoLaunch = [bool]$StartOnLaunch
$script:jobTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:jobTimer.Interval = [TimeSpan]::FromMilliseconds(400)
. (Join-Path $PSScriptRoot 'maintenance\launcher.ps1')
Initialize-LauncherMaintenance -Window $window

function Set-LauncherStatus {
    param([string]$Title, [string]$Detail = '', [ValidateSet('Neutral', 'Busy', 'Success', 'Error')][string]$Kind = 'Neutral', [switch]$Reveal, [string]$RawDetail = '')
    if ($script:activeInstance) {
        (Get-LauncherTaskState).Status=[pscustomobject]@{Title=$Title;Detail=$Detail;Kind=$Kind;RawDetail=$RawDetail}
    }
    $statusText.Text = $Title
    $statusDetail.Text = $Detail
    $errorDetails = $window.FindName('ErrorDetails')
    $errorDetails.IsExpanded = $false
    $errorDetails.Visibility = if ($Kind -eq 'Error' -and $RawDetail.Trim() -and $RawDetail.Trim() -ne $Detail.Trim()) { 'Visible' } else { 'Collapsed' }
    $window.FindName('ErrorDetailsText').Text = $RawDetail
    $brush = switch ($Kind) { 'Success' { 'SuccessBrush' }; 'Error' { 'ErrorBrush' }; 'Busy' { 'AccentBrush' }; default { 'MutedBrush' } }
    $statusDot.Fill = $window.FindResource($brush)
    if ($Reveal -or $Kind -eq 'Error') {
        $window.FindName('StatusPanel').UpdateLayout()
        $window.FindName('StatusPanel').BringIntoView()
    }
}

function Update-LauncherControls {
    $busy = $null -ne $script:launchJob -or $null -ne $script:refreshJob -or (Test-MaintenanceBusy)
    $ready = -not $busy -and $null -ne $candidateList.SelectedItem -and $candidateList.SelectedItem.IsSelectable
    if ($window.FindName('WorkspaceTabs').SelectedValue -ne 'model') { $refreshButton.IsEnabled = -not $busy }
    $window.FindName('InstancePicker').IsEnabled = -not (Test-InstancePickerBusy)
    $candidateList.IsEnabled = -not $busy
    $timeZoneBox.IsEnabled = -not $busy
    $window.FindName('SourcePicker').IsEnabled = -not $busy
    $window.FindName('RegionPicker').IsEnabled = -not $busy
    $validateButton.IsEnabled = $ready
    $startButton.IsEnabled = $ready
    $basicStartButton.IsEnabled = $ready
    $validateButton.Content = if ($script:launchJob -and -not $script:activeAction.Launch) { '检测中…' } else { '检测套装' }
    $startButton.Content = if ($script:launchJob -and $script:activeAction.Launch) { '正在启动…' } else { "启动 $($script:activeInstance.Name)" }
    [Windows.Automation.AutomationProperties]::SetName($validateButton,"$($script:activeInstance.Name) · $($validateButton.Content)")
    [Windows.Automation.AutomationProperties]::SetName($startButton,[string]$startButton.Content)
    [Windows.Automation.AutomationProperties]::SetName($basicStartButton,"保底启动 $($script:activeInstance.Name)")
    [Windows.Automation.AutomationProperties]::SetName($candidateList,"$($script:activeInstance.Name) 启动套装")
    [Windows.Automation.AutomationProperties]::SetName($timeZoneBox,"$($script:activeInstance.Name) 配套时区")
    Update-MaintenanceControls -LauncherBusy $busy
}

function ConvertTo-LauncherErrorDetail {
    param([AllowNull()][string]$Raw)
    if ($Raw -match 'The \.codex1 window is still running') {
        return '当前实例正在运行。请先正常关闭该窗口，再选择套装启动。'
    }
    $lines = @($Raw -split "`r?`n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_.Trim() })
    $useful = @($lines | Where-Object {
        $line = $_.Trim()
        $line -notmatch '^(At line|Line \||所在位置|\+|~+|CategoryInfo|FullyQualifiedErrorId)\b' -and
        $line -notmatch '^Exception:\s*[A-Za-z]:\\.*:\d+$'
    })
    if ($useful.Count -eq 0) { $useful = $lines }
    if ($Raw -match 'Traceback \(most recent call last\):') {
        $exceptions = @($useful | Where-Object { $_ -match '^[A-Za-z_][\w.]*:\s' })
        $detail = if ($exceptions.Count) { $exceptions[-1].Trim() } else { $useful[-1].Trim() }
    } else {
        $detail = ($useful | Select-Object -First 8) -join "`n"
    }
    if ($detail.Length -gt 1200) { $detail = $detail.Substring(0, 1200) + "..." }
    return $detail.Trim()
}

$script:jobTimer.Add_Tick({ Complete-LauncherJobs })
. (Join-Path $PSScriptRoot 'proxy\view.ps1')
. (Join-Path $PSScriptRoot 'proxy\ui.ps1')
Initialize-LauncherProxyUi
. (Join-Path $PSScriptRoot 'instances\ui.ps1')
Initialize-LauncherInstances
if (-not (Get-Command Initialize-LauncherRunState -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'instances\run-state-ui.ps1') }
Initialize-LauncherRunState -Window $window
. (Join-Path $PSScriptRoot 'chat-bridge\ui.ps1')
Initialize-LauncherChatBridge -Window $window
. (Join-Path $PSScriptRoot 'diagnostics\ui.ps1')
Initialize-LauncherErrorStatistics -Window $window
. (Join-Path $PSScriptRoot 'modeltrace\ui.ps1')
Initialize-LauncherModelTrace -Window $window
Initialize-LauncherWorkspace -Window $window

$candidateList.Add_SelectionChanged({
    if ($script:updatingCandidates) { return }
    $candidate = $candidateList.SelectedItem
    if ($candidate) {
        $timeZoneBox.Text = if ($candidate.TimeZone) { $candidate.TimeZone } else { '首次检测后自动匹配' }
        Set-LauncherStatus -Title '已选择套装' -Detail $candidate.Label
    }
    Update-LauncherControls
    Save-LauncherProxyView
})
$validateButton.Add_Click({ Invoke-LauncherAction -Launch:$false })
$startButton.Add_Click({ Invoke-LauncherAction -Launch:$true })
$basicStartButton.Add_Click({ Invoke-LauncherAction -Launch:$true -Basic })
$window.Add_Closed({
    $script:jobTimer.Stop()
    Stop-LauncherTasks
    foreach ($job in @($script:maintenanceJob, $script:maintenanceStateJob)) {
        if ($job) {
            Stop-Job -Job $job -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }
    $script:launchJob = $null
    $script:refreshJob = $null
})
$window.Add_ContentRendered({
    if ($script:autoLaunch) {
        $script:autoLaunch=$false
        Invoke-LauncherAction -Launch:$true
    }
})
$window.ShowDialog() | Out-Null

} finally {
    if ($script:launcherWindowLease) { $script:launcherWindowLease.Dispose(); $script:launcherWindowLease = $null }
}
