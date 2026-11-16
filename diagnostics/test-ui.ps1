param([string]$OutputDir)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
$project=Split-Path -Parent $PSScriptRoot
$output=Join-Path $project '.runtime\diagnostics\validation'
if($OutputDir){$output=$OutputDir}
[void][IO.Directory]::CreateDirectory($output)
. (Join-Path $project 'ui\workspace.ps1')
$window=New-LauncherWorkspaceWindow
Initialize-LauncherWorkspace -Window $window
. (Join-Path $PSScriptRoot 'ui.ps1')
. (Join-Path $project 'maintenance\launcher.ps1')
$script:checks=0
function Assert-Ui([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
function Read-VisualText([Windows.DependencyObject]$Node){
    if($Node -is [Windows.Controls.TextBlock]){$Node.Text}
    for($i=0;$i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Node);$i++){Read-VisualText ([Windows.Media.VisualTreeHelper]::GetChild($Node,$i))}
}
function Save-Render([string]$Name,[int]$Width,[int]$Height){
    $root=$window.Content
    $root.Measure((New-Object Windows.Size($Width,$Height)))
    $root.Arrange((New-Object Windows.Rect(0,0,$Width,$Height)))
    $root.UpdateLayout()
    $bitmap=New-Object Windows.Media.Imaging.RenderTargetBitmap($Width,$Height,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($root)
    $encoder=New-Object Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream=[IO.File]::Create((Join-Path $output ($Name+'.png')))
    try{$encoder.Save($stream)}finally{$stream.Dispose()}
    [IO.File]::WriteAllLines((Join-Path $output ($Name+'.txt')),[string[]]@(Read-VisualText $root),(New-Object Text.UTF8Encoding($false)))
    foreach($control in @('InstancePicker','WorkspaceTabs','RefreshButton')){
        $view=$window.FindName($control)
        $point=$view.TranslatePoint((New-Object Windows.Point(0,0)),$root)
        Assert-Ui ($point.X -ge 0 -and $point.X+$view.ActualWidth -le $Width+1) "$control clipped at $Name."
    }
}
try{
    $script:activeInstance=[pscustomobject]@{Name='Codex';ProfileDir=(Join-Path $env:USERPROFILE '.codex')}
    $window.FindName('InstancePicker').ItemsSource=@([pscustomobject]@{Name='Codex';ModeLabel='默认资料 · .codex'},[pscustomobject]@{Name='Codex1';ModeLabel='独立资料 · .codex1'})
    $window.FindName('InstancePicker').SelectedIndex=0
    $window.FindName('TargetNameText').Text='当前目标：Codex · 默认资料 · .codex'
    $window.FindName('TargetPathText').Text=$script:activeInstance.ProfileDir
    $window.FindName('VersionText').Text='Codex 0.166.0-alpha.6'
    Initialize-LauncherErrorStatistics -Window $window
    Assert-Ui (-not $script:errorStatisticsTimer.IsEnabled -and -not $script:errorStatisticsRunspace) 'Diagnostics started polling on a different page.'
    $window.FindName('WorkspaceTabs').SelectedValue='diagnostics'
    Update-LauncherErrorStatistics
    $deadline=[datetime]::UtcNow.AddSeconds(20)
    while($script:errorStatisticsHandle -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Update-LauncherErrorStatistics}
    Assert-Ui (-not $script:errorStatisticsHandle -and $window.FindName('ErrorStatisticsList').Items.Count -eq 15) ('Live statistics did not load asynchronously. '+($script:errorStatisticsPowerShell.Streams.Error -join '; ')+[string]$Error[0])
    Assert-Ui ($window.FindName('ErrorStatisticsSummary').Text -match '最近 24 小时') 'Default time range missing.'
    Assert-Ui (($window.FindName('ErrorStatisticsRange').Items.Content -join ',') -eq '最近 3 小时,最近 24 小时') 'Unexpected log ranges remain in the menu.'
    $loadedItems=@($window.FindName('ErrorStatisticsList').ItemsSource)
    $ps=$script:errorStatisticsPowerShell;$ps.Commands.Clear();$null=$ps.AddScript({'invalid-json'})
    $script:errorStatisticsReadGeneration=$script:errorStatisticsGeneration
    $script:errorStatisticsHandle=$ps.BeginInvoke()
    while(-not $script:errorStatisticsHandle.IsCompleted){Start-Sleep -Milliseconds 10}
    Update-LauncherErrorStatistics
    Assert-Ui ($window.FindName('ErrorStatisticsList').Items.Count -eq $loadedItems.Count -and $window.FindName('ErrorStatisticsNotes').Text -match '已有统计保留') 'Read failure erased existing statistics.'
    # A terminating worker error poisons reuse of its output buffer in Windows PowerShell.
    $ps=$script:errorStatisticsPowerShell;$ps.Commands.Clear();$ps.Streams.Error.Clear()
    $null=$ps.AddScript({throw 'fixture statistics read failure'})
    $script:errorStatisticsNextRead=[datetime]::UtcNow.AddMinutes(1)
    $script:errorStatisticsReadGeneration=$script:errorStatisticsGeneration
    $script:errorStatisticsHandle=$ps.BeginInvoke()
    while(-not $script:errorStatisticsHandle.IsCompleted){Start-Sleep -Milliseconds 10}
    Update-LauncherErrorStatistics
    Assert-Ui ($window.FindName('ErrorStatisticsList').Items.Count -eq $loadedItems.Count) 'A terminating error erased existing statistics.'
    $ps=$script:errorStatisticsPowerShell;$ps.Commands.Clear();$ps.Streams.Error.Clear()
    $null=$ps.AddScript({param($Profile) [pscustomobject]@{ProfileDir=$Profile;Rows=@();Hours=24;Total=123;CheckedAt='fixture-recovered';Notes=@()}|ConvertTo-Json -Compress}).AddArgument($script:activeInstance.ProfileDir)
    $script:errorStatisticsHandle=$ps.BeginInvoke()
    while(-not $script:errorStatisticsHandle.IsCompleted){Start-Sleep -Milliseconds 10}
    Update-LauncherErrorStatistics
    Assert-Ui ($window.FindName('ErrorStatisticsSummary').Text -match '123 条记录' -and $window.FindName('ErrorStatisticsUpdated').Text -match 'fixture-recovered') 'Statistics did not recover after a terminating worker error.'
    Refresh-LauncherErrorStatistics
    $deadline=[datetime]::UtcNow.AddSeconds(20)
    while($script:errorStatisticsHandle -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Update-LauncherErrorStatistics}
    Assert-Ui ($window.FindName('ErrorStatisticsList').Items.Count -eq 15) 'Real statistics did not reload after worker recovery.'
    $window.FindName('ErrorStatisticsNotes').Text='部分旧中转日志缺少实例标识，未计入。'
    Save-Render 'errors-default' 984 661
    Save-Render 'errors-minimum' 504 520
    $window.FindName('ErrorStatisticsScroll').ScrollToEnd()
    Save-Render 'errors-minimum-end' 504 520
    $window.FindName('ErrorStatisticsScroll').ScrollToHome()
    $before=$window.FindName('ErrorStatisticsSummary').Text
    Apply-LauncherErrorStatistics ([pscustomobject]@{ProfileDir='other-profile';Rows=@();Hours=3;Total=999;CheckedAt='';Notes=@()})
    Assert-Ui ($window.FindName('ErrorStatisticsSummary').Text -eq $before) 'Another instance overwrote current statistics.'
    $window.FindName('ErrorStatisticsRange').SelectedIndex=0
    Assert-Ui ($window.FindName('ErrorStatisticsList').Items.Count -eq 0) 'Time-range change retained stale counts.'
    Update-LauncherErrorStatistics
    $deadline=[datetime]::UtcNow.AddSeconds(20)
    while($script:errorStatisticsHandle -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Update-LauncherErrorStatistics}
    Assert-Ui (-not $script:errorStatisticsHandle -and $window.FindName('ErrorStatisticsSummary').Text -match '最近 3 小时') 'The 3-hour selection did not reach the log reader.'
    Save-Render 'errors-three-hours' 984 661

    # A completed read from the previous instance must be discarded.
    $ps=$script:errorStatisticsPowerShell;$ps.Commands.Clear()
    $null=$ps.AddScript({'{"ProfileDir":"old","Rows":[],"Hours":24,"Total":999,"CheckedAt":"","Notes":[]}'})
    $script:errorStatisticsReadGeneration=$script:errorStatisticsGeneration
    $script:errorStatisticsHandle=$ps.BeginInvoke()
    $script:activeInstance=[pscustomobject]@{Name='Codex1';ProfileDir=(Join-Path $env:USERPROFILE '.codex1')}
    $window.FindName('InstancePicker').SelectedIndex=1
    $window.FindName('TargetNameText').Text='当前目标：Codex1 · 独立资料 · .codex1'
    $window.FindName('TargetPathText').Text=$script:activeInstance.ProfileDir
    Reset-LauncherErrorStatistics
    $script:errorStatisticsNextRead=[datetime]::UtcNow.AddMinutes(1)
    while(-not $script:errorStatisticsHandle.IsCompleted){Start-Sleep -Milliseconds 20}
    Update-LauncherErrorStatistics
    Assert-Ui ($window.FindName('ErrorStatisticsSummary').Text -match 'Codex1' -and $window.FindName('ErrorStatisticsList').Items.Count -eq 0) 'A stale async result crossed instance boundaries.'
    . (Join-Path $project 'instances\run-state-ui.ps1')
    function Test-MaintenanceBusy {$false}
    $script:runStateWindow=$window;$script:launchJob=$null;$script:refreshJob=$null;$script:lastRunStateSignature='unchanged'
    Apply-LauncherRunState ([pscustomobject]@{ProfileDir=$script:activeInstance.ProfileDir;Signature='unchanged';InstalledVersion='fixture-new'})
    Assert-Ui ($window.FindName('VersionText').Text -eq 'Codex fixture-new · 当前安装') 'Installed version remained stale when runtime signature was unchanged.'
    $window.FindName('VersionText').Text='Codex 0.166.0-alpha.6 · 当前安装'
    $window.FindName('WorkspaceTabs').SelectedValue='repair'
    Assert-Ui (-not $script:errorStatisticsTimer.IsEnabled -and -not $script:errorStatisticsRunspace) 'Diagnostics retained an idle worker after leaving its page.'
    $script:maintenanceWindow=$window
    $script:maintenanceInstance=[pscustomobject]@{Running=$true;BackgroundOnly=$false;RootCount=1}
    $script:maintenanceForceTargets=@();$script:maintenanceLogStarted=$false;$script:maintenanceStateFailed=$false;$script:powerHasAction=$true;$script:maintenanceReportDirectory=$null
    $candidateList=$window.FindName('CandidateList');$timeZoneBox=$window.FindName('TimeZoneBox')
    Update-MaintenanceControls -LauncherBusy $false
    Assert-Ui ($window.FindName('RepairInstanceButton').IsEnabled -and $window.FindName('RepairInstanceButton').Content -eq '仅检查') 'Running checks remain disabled.'
    Assert-Ui (-not $window.FindName('RepairSandboxCheck').IsEnabled -and -not $window.FindName('RepairSharedRuntimeCheck').IsEnabled) 'Running instances expose write options.'
    Save-Render 'repair-running' 984 661
    $script:maintenanceInstance.Running=$false
    Update-MaintenanceControls -LauncherBusy $false
    Assert-Ui ($window.FindName('RepairSharedRuntimeCheck').IsEnabled -and $window.FindName('RepairInstanceButton').Content -eq '检查并修复') 'Stopped instances cannot use full repair options.'
    Save-Render 'repair-stopped-minimum' 504 520
    [pscustomobject]@{Status='passed';Checks=$script:checks;Output=$output}
}finally{$window.Close()}
