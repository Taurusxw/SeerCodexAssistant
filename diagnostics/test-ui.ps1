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
$fixture=Join-Path ([IO.Path]::GetFullPath($output)) ('ui-'+[guid]::NewGuid().ToString('N'))
$fixtureProfile=Join-Path $fixture 'profiles\.codex'
$fixturePython=Join-Path $fixture 'seed.py'
function Update-FixtureLogs([string]$Step){
    & $python -X utf8 -B $fixturePython $fixture $Step
    if($LASTEXITCODE -ne 0){throw "Could not write the diagnostics fixture ($Step)."}
}
try{
    foreach($directory in @('diagnostics','profiles\.codex')){
        [void][IO.Directory]::CreateDirectory((Join-Path $fixture $directory))
    }
    foreach($file in @('errors.py','request_history.py')){
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination (Join-Path $fixture 'diagnostics')
    }
    $python=(Get-Content -LiteralPath (Join-Path $project 'strict-network\.venv\pyvenv.cfg') | Where-Object {$_ -like 'executable = *'}) -replace '^executable = ',''
    [IO.File]::WriteAllText((Join-Path $fixture 'launcher-core.ps1'),"function Get-CodexAssistantPython {'$($python.Replace("'","''"))'}",(New-Object Text.UTF8Encoding($true)))
    [IO.File]::WriteAllText($fixturePython,@'
import datetime
import json
from pathlib import Path
import sqlite3
import sys
import time

root = Path(sys.argv[1])
step = sys.argv[2]
profile = root / "profiles" / ".codex"
stamp = int(time.time()) - 5
clock = datetime.datetime.fromtimestamp(stamp, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
if step == "seed":
    with sqlite3.connect(profile / "logs_2.sqlite") as db:
        db.execute("CREATE TABLE logs(ts INTEGER,level TEXT,target TEXT,feedback_log_body TEXT)")
        db.executemany("INSERT INTO logs VALUES (?,?,?,?)",
                       [(stamp, "ERROR", "fixture", "ConnectionResetError")] * 25001)
else:
    capacity = root / ".runtime" / "capacity"
    if step == "relay":
        relay = capacity / f"100-{stamp * 10**9}"
        relay.mkdir(parents=True)
        (relay / "ready.json").write_text(json.dumps({"pid": -1, "profile_dir": str(profile), "log_utc_offset_s": 0}))
        lines = [f"[{port}] POST /responses (12B)" for port in range(81)] + ["[81] POST status=502 bytes=0"]
    else:
        relay = next(capacity.iterdir())
        lines = ["[82] POST status=502 bytes=0"]
    with (relay / "relay.log").open("a", encoding="utf-8") as log:
        log.writelines(f"{clock} {line}\n" for line in lines)
'@)
    Update-FixtureLogs 'seed'
    $script:activeInstance=[pscustomobject]@{Name='Codex';ProfileDir=$fixtureProfile}
    $window.FindName('InstancePicker').ItemsSource=@([pscustomobject]@{Name='Codex';ModeLabel='默认资料 · .codex'},[pscustomobject]@{Name='Codex1';ModeLabel='独立资料 · .codex1'})
    $window.FindName('InstancePicker').SelectedIndex=0
    $window.FindName('TargetNameText').Text='当前目标：Codex · 默认资料 · .codex'
    $window.FindName('TargetPathText').Text=$script:activeInstance.ProfileDir
    $window.FindName('VersionText').Text='Codex 0.166.0-alpha.6'
    Initialize-LauncherErrorStatistics -Window $window
    $script:errorStatisticsRoot=$fixture
    Assert-Ui (-not $script:errorStatisticsTimer.IsEnabled -and -not $script:errorStatisticsRunspace) 'Diagnostics started polling on a different page.'
    $window.FindName('WorkspaceTabs').SelectedValue='diagnostics'
    Update-LauncherErrorStatistics
    $deadline=[datetime]::UtcNow.AddSeconds(20)
    while($script:errorStatisticsHandle -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Update-LauncherErrorStatistics}
    $cards=$window.FindName('ErrorStatisticsList')
    Assert-Ui (-not $script:errorStatisticsHandle -and $script:errorStatisticsHasResult -and $cards.Items.Count -le 4) 'Live statistics did not load as a compact overview.'
    Assert-Ui (-not $window.FindName('RequestHistoryExpander').IsExpanded -and $cards.SelectedIndex -eq -1) 'The initial overview exposed details.'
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
    Assert-Ui ($window.FindName('ErrorStatisticsSummary').Text -match '123 条异常记录' -and $window.FindName('ErrorStatisticsUpdated').Text -match 'fixture-recovered') 'Statistics did not recover after a terminating worker error.'
    Refresh-LauncherErrorStatistics
    $deadline=[datetime]::UtcNow.AddSeconds(20)
    while($script:errorStatisticsHandle -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Update-LauncherErrorStatistics}
    Assert-Ui ($script:errorStatisticsHasResult -and $cards.Items.Count -le 4 -and $window.FindName('ErrorStatisticsUpdated').Text -notmatch 'fixture') 'Real statistics did not reload after worker recovery.'
    $window.FindName('ErrorStatisticsNotes').Text='部分旧中转日志缺少实例标识，未计入。'
    Save-Render 'errors-default' 984 661
    Assert-Ui ($cards.Tag -eq 4) 'Wide layout did not use four columns.'
    Save-Render 'errors-minimum' 504 520
    Assert-Ui ($cards.Tag -eq 2) 'Narrow layout did not use two columns.'
    $window.FindName('ErrorStatisticsScroll').ScrollToEnd()
    Save-Render 'errors-minimum-end' 504 520
    $window.FindName('ErrorStatisticsScroll').ScrollToHome()
    $samples=@(8,6,4,3,1,0 | ForEach-Object {[pscustomobject]@{Category="分类 $_";Count=$_;Latest='11-19 09:00:00';Sources='测试日志';Description="说明 $_"}})
    $summary=[pscustomobject]@{ProfileDir=$script:activeInstance.ProfileDir;Rows=$samples;Hours=24;Total=22;CheckedAt='fixture';Notes=@()}
    Apply-LauncherErrorStatistics $summary
    Assert-Ui (($cards.ItemsSource.Category -join ',') -eq '分类 8,分类 6,分类 4,分类 3') 'The card limit concealed the wrong categories.'
    $cards.SelectedIndex=1
    Apply-LauncherErrorStatistics $summary
    $detail=$window.FindName('ErrorCategoryDetail')
    Assert-Ui ($cards.SelectedValue -eq '分类 6' -and $detail.Visibility -eq 'Visible' -and $detail.DataContext.Sources -eq '测试日志') 'Refresh lost the selected detail.'
    $summary.Rows=@($samples[-1]);$summary.Total=0
    Apply-LauncherErrorStatistics $summary
    Assert-Ui (-not $cards.Items.Count -and $detail.Visibility -eq 'Collapsed' -and $window.FindName('ErrorStatisticsEmpty').Visibility -eq 'Visible') 'An empty interval showed zero cards or stale detail.'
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

    $window.FindName('RequestHistoryExpander').IsExpanded=$true
    Save-Render 'errors-native-only' 984 661
    $scopeText=Read-VisualText $window.FindName('ErrorStatisticsScroll')
    Assert-Ui ($window.FindName('ErrorStatisticsSummary').Text -match '25001 条异常记录' -and
        $window.FindName('RequestListInfo').Text -match '暂无中转请求记录' -and
        $scopeText -match '增强中转日志') 'The native-only view did not state the scope of its missing request records.'
    Update-FixtureLogs 'relay'
    $window.FindName('RefreshButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
    $deadline=[datetime]::UtcNow.AddSeconds(20)
    while($script:errorStatisticsHandle -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Update-LauncherErrorStatistics}
    $list=$window.FindName('RequestList')
    Assert-Ui ($list.Items.Count -eq 80 -and $window.FindName('RequestListInfo').Text -match '82 个中转请求，显示 80 个') 'Initial request count or display limit was incorrect.'
    $readDue=$script:errorStatisticsNextRead
    $readGeneration=$script:errorStatisticsGeneration
    $window.FindName('RequestSearch').Text='no-match-fixture-4e8c'
    $window.FindName('RequestSearchButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
    Assert-Ui ($list.Items.Count -eq 0 -and $window.FindName('RequestListInfo').Text -match '82 个中转请求，没有匹配项') 'A nonmatching search did not immediately clear the list.'
    $window.FindName('RequestSearch').Text='hTtP 502'
    $window.FindName('RequestSearchButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
    Assert-Ui ($list.Items.Count -eq 1 -and $window.FindName('RequestListInfo').Text -match '82 个中转请求，匹配 1 个，显示 1 个') 'Search omitted a matching request beyond the display limit.'
    Assert-Ui (-not $script:errorStatisticsHandle -and $script:errorStatisticsNextRead -eq $readDue -and $script:errorStatisticsGeneration -eq $readGeneration) 'Request filtering reread or rescheduled the log snapshot.'
    Assert-Ui ($window.FindName('RequestDetail').Text -match 'HTTP 502' -and $window.FindName('RequestDetail').Text -match '旧版中转日志') 'Selected request lost its failure or source.'
    $selected=$list.SelectedValue
    Update-FixtureLogs 'append'
    $script:errorStatisticsNextRead=[datetime]::MinValue
    Update-LauncherErrorStatistics
    $deadline=[datetime]::UtcNow.AddSeconds(20)
    while($script:errorStatisticsHandle -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Update-LauncherErrorStatistics}
    Assert-Ui ($list.Items.Count -eq 2 -and $window.FindName('RequestListInfo').Text -match '83 个中转请求，匹配 2 个，显示 2 个') 'Normal polling did not apply the active filter to new data.'
    Assert-Ui ($list.SelectedValue -eq $selected) 'Refresh lost the selected request.'
    Save-Render 'errors-request-detail' 984 661
    $window.FindName('RequestDetail').BringIntoView()
    Save-Render 'errors-request-detail-minimum' 504 520

    # A completed read from the previous instance must be discarded.
    $ps=$script:errorStatisticsPowerShell;$ps.Commands.Clear()
    $null=$ps.AddScript({'{"ProfileDir":"old","Rows":[],"Hours":24,"Total":999,"CheckedAt":"","Notes":[]}'})
    $script:errorStatisticsReadGeneration=$script:errorStatisticsGeneration
    $script:errorStatisticsHandle=$ps.BeginInvoke()
    $script:activeInstance=[pscustomobject]@{Name='Codex1';ProfileDir=(Join-Path $fixture 'profiles\.codex1')}
    $window.FindName('InstancePicker').SelectedIndex=1
    $window.FindName('TargetNameText').Text='当前目标：Codex1 · 独立资料 · .codex1'
    $window.FindName('TargetPathText').Text=$script:activeInstance.ProfileDir
    Reset-LauncherErrorStatistics
    $script:errorStatisticsNextRead=[datetime]::UtcNow.AddMinutes(1)
    Assert-Ui (-not $script:errorRequestFilter -and -not $window.FindName('RequestSearch').Text) 'Previous instance filter leaked into the next instance.'
    while(-not $script:errorStatisticsHandle.IsCompleted){Start-Sleep -Milliseconds 20}
    Update-LauncherErrorStatistics
    Assert-Ui ($window.FindName('ErrorStatisticsSummary').Text -match 'Codex1' -and $window.FindName('ErrorStatisticsList').Items.Count -eq 0) 'A stale async result crossed instance boundaries.'
    . (Join-Path $project 'instances\run-state-ui.ps1')
    function Test-MaintenanceBusy {$false}
    $script:runStateWindow=$window;$script:launchJob=$null;$script:refreshJob=$null;$script:lastRunStateSignature='unchanged'
    $script:maintenanceInstance=[pscustomobject]@{Signature='unchanged';BackgroundOnly=$false;Running=$true}
    Apply-LauncherRunState ([pscustomobject]@{ProfileDir=$script:activeInstance.ProfileDir;Signature='unchanged';BackgroundOnly=$false;Running=$true;InstalledVersion='fixture-new'})
    Assert-Ui ($window.FindName('VersionText').Text -eq 'Codex fixture-new · 当前安装') 'Installed version remained stale when runtime signature was unchanged.'
    $window.FindName('VersionText').Text='Codex 0.166.0-alpha.6 · 当前安装'
    $window.FindName('WorkspaceTabs').SelectedValue='repair'
    Assert-Ui (-not $script:errorStatisticsTimer.IsEnabled -and -not $script:errorStatisticsRunspace) 'Diagnostics retained an idle worker after leaving its page.'
    $script:maintenanceWindow=$window
    $script:maintenanceInstance=[pscustomobject]@{Running=$true;BackgroundOnly=$false;RootCount=1}
    $script:maintenanceForceTargets=@();$script:maintenanceLogStarted=$false;$script:maintenanceStateFailed=$false;$script:maintenanceReportDirectory=$null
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
}finally{
    $window.Close()
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($output)){throw 'UI fixture escaped its owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
