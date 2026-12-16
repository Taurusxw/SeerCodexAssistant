param([string]$OutputDir=(Join-Path $PSScriptRoot '.runtime\two-instance-ui'))
$ErrorActionPreference='Stop'
Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
. (Join-Path $PSScriptRoot 'launcher-core.ps1')
function Assert-Ui([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message}}
. (Join-Path $PSScriptRoot 'instances\run-state-ui.ps1')
function Initialize-LauncherRunState {param($Window);$script:runStateWindow=$Window;$script:runStateTimer=$null;$script:runStateHandle=$null;Reset-LauncherRunState}
$script:uiInstances=@(
    [pscustomobject]@{Id='codex';Name='Codex';ProfileDir=(Join-Path $OutputDir '用户资料\.codex');Kind='standard'},
    [pscustomobject]@{Id='codex1';Name='Codex1';ProfileDir=(Join-Path $OutputDir '用户资料\.codex1');Kind='isolated'}
)
$script:uiSelectedId='codex'
$script:jobStarts=0
$script:fixtureProcessReads=0;$script:fixtureHistoryReads=0;$script:fixtureSharedContractReads=0
$script:calls=New-Object 'System.Collections.Generic.List[object]'
$script:running=@{codex=$true;codex1=$false}
$script:background=@{codex=$false;codex1=$false}
$fixtures=@(
    [pscustomobject]@{Id='ea-us';EnvironmentId='ea-us';Source='clash';Label='ea-果冻 · 美国';Description='Clash 美国线路';Summary='VLESS · 美国线路';TimeZone='America/Los_Angeles';ExpectedCountry='US';GeoIpText='198.51.100.20';GeoLocation='Los Angeles, US';PortText='启动时自动分配';IsSelectable=$true;StatusText='已关联时区';StatusBrush='#14734E';IsPreferred=$false},
    [pscustomobject]@{Id='ytoo-us-02';EnvironmentId='ytoo-us-02';Source='clash';Label='高级专线美国 02';Description='Clash 美国线路';Summary='AnyTLS · 美国线路';TimeZone='America/Los_Angeles';ExpectedCountry='US';GeoIpText='198.51.100.21';GeoLocation='Los Angeles, US';PortText='启动时自动分配';IsSelectable=$true;StatusText='已关联时区';StatusBrush='#14734E';IsPreferred=$false},
    [pscustomobject]@{Id='365vpn-us';EnvironmentId='365vpn-us';Source='365vpn';Region='美国';Label='365VPN · 美国';Description='365VPN 美国线路';Summary='独立实例地区线路';TimeZone='America/Los_Angeles';ExpectedCountry='US';GeoIpText='203.0.113.10';GeoLocation='Los Angeles, US';PortText='启动时自动分配';IsSelectable=$true;StatusText='已关联时区';StatusBrush='#14734E';IsPreferred=$true},
    [pscustomobject]@{Id='365vpn-jp';EnvironmentId='365vpn-jp';Source='365vpn';Region='日本';Label='365VPN · 日本';Description='365VPN 日本线路';Summary='独立实例地区线路';TimeZone='Asia/Tokyo';ExpectedCountry='JP';GeoIpText='203.0.113.22';GeoLocation='Tokyo, JP';PortText='启动时自动分配';IsSelectable=$true;StatusText='已关联时区';StatusBrush='#14734E';IsPreferred=$false},
    [pscustomobject]@{Id='365vpn-sg';EnvironmentId='365vpn-sg';Source='365vpn';Region='新加坡';Label='365VPN · 新加坡';Description='365VPN 新加坡线路';Summary='独立实例地区线路';TimeZone='Asia/Singapore';ExpectedCountry='SG';GeoIpText='203.0.113.23';GeoLocation='Singapore, SG';PortText='启动时自动分配';IsSelectable=$true;StatusText='已关联时区';StatusBrush='#14734E';IsPreferred=$false}
)
function Copy-FixtureCandidates { $copy=ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $fixtures -Depth 5);foreach($item in $copy){$item} }
$script:savedViews=@{
    codex=[pscustomobject]@{Candidates=(Copy-FixtureCandidates);SelectedId='ytoo-us-02';Source='clash';ClashId=$null;RegionId='365vpn-jp';Version='0.166.0-alpha.5.1'}
    codex1=[pscustomobject]@{Candidates=(Copy-FixtureCandidates);SelectedId='365vpn-us';Source='365vpn';ClashId=$null;RegionId='365vpn-us';Version='0.166.0-alpha.5.1'}
}
function Get-FixtureInstance($ProfileDir){$instance=$script:uiInstances|Where-Object ProfileDir -eq $ProfileDir|Select-Object -First 1;Assert-Ui ([bool]$instance) 'An API received an unknown profile.';$instance}
function Get-CodexAssistantInstances{$script:uiInstances}
function Get-CodexAssistantSelectedInstance{$script:uiInstances|Where-Object Id -eq $script:uiSelectedId|Select-Object -First 1}
function Select-CodexAssistantInstance{param($Id);if($script:fixtureSelectionBusy){throw '另一个窗口正在更新实例登记，请稍后重试。'};$script:uiSelectedId=$Id;Get-CodexAssistantSelectedInstance}
function Get-CodexLauncherSavedView{param($ProfileDir);$instance=Get-FixtureInstance $ProfileDir;$script:calls.Add([pscustomobject]@{Api='Saved';ProfileDir=$ProfileDir});$script:savedViews[$instance.Id].PSObject.Copy()}
function Save-CodexLauncherView {
    param($ProfileDir,$SelectedId,$Source,$ClashId,$RegionId,$Version)
    $instance=Get-FixtureInstance $ProfileDir
    if($script:fixtureViewSaveFailure){throw '显示设置文件暂时无法写入。'}
    $script:viewSaveCount++
    $saved=$script:savedViews[$instance.Id]
    $saved.SelectedId=$SelectedId;$saved.Source=$Source;$saved.ClashId=$ClashId;$saved.RegionId=$RegionId;$saved.Version=$Version
}
function Get-CodexInstalledVersion{[pscustomobject]@{Version='0.166.0-alpha.5.1'}}
function Get-Codex1EnvironmentCandidates{param($ProfileDir,[switch]$Refresh);$null=Get-FixtureInstance $ProfileDir;$script:calls.Add([pscustomobject]@{Api='Catalog';ProfileDir=$ProfileDir});Copy-FixtureCandidates}
function Start-CodexStandardInstance{throw 'The suite launcher must not use the reduced native entry.'}
function Test-Codex1Environment{param($ProfileDir,$EnvironmentId);$null=Get-FixtureInstance $ProfileDir;$script:calls.Add([pscustomobject]@{Api='Detect';ProfileDir=$ProfileDir;EnvironmentId=$EnvironmentId});Get-FixtureEnvironment $EnvironmentId}
function Start-FixtureInstance {
    param($ProfileDir,$EnvironmentId,[switch]$Start,[switch]$Basic)
    $instance=Get-FixtureInstance $ProfileDir
    $script:calls.Add([pscustomobject]@{Api='SuiteStart';Basic=[bool]$Basic;ProfileDir=$ProfileDir;EnvironmentId=$EnvironmentId})
    if($script:fixtureLaunchBlocker -and $instance.Id -eq 'codex1'){throw $script:fixtureLaunchBlocker}
    if($ProfileDir -eq $script:fixtureFailureProfile){throw '本实例启动失败。'}
    $script:running[$instance.Id]=$true;$script:background[$instance.Id]=$false
    $value=Get-FixtureEnvironment $EnvironmentId
    $value | Add-Member -NotePropertyMembers @{
        LaunchMode=$(if($Basic){'basic'}else{'enhanced'})
        Status=$(if($script:fixturePendingStart){'pending'}else{'spawned'})
        Pid=115
    }
    $value
}
function Get-FixtureEnvironment($Id){$item=$fixtures|Where-Object Id -eq $Id|Select-Object -First 1;[pscustomobject]@{TimeZone=$item.TimeZone;GeoIp=$item.GeoIpText;GeoLocation=$item.GeoLocation;Proxy='127.0.0.1:45555';Version='0.166.0-alpha.5.1'}}
function Get-Codex1ProcessSnapshot {
    $script:fixtureProcessReads++
    if($script:fixtureProcessReadFailure){throw '测试：无法读取进程状态。'}
    if($script:fixtureSharedOccupied){[pscustomobject]@{Name='ChatGPT.exe'}}
}
function Get-Codex1LifecycleStatus{param($ProfileDir,[object[]]$ProcessSnapshot);$instance=$script:uiInstances|Where-Object ProfileDir -eq $ProfileDir|Select-Object -First 1;Assert-Ui ([bool]$instance) 'Lifecycle queried an unknown profile.';[pscustomobject]@{Running=$script:running[$instance.Id];ProcessCount=1;BackgroundOnly=$script:background[$instance.Id]}}
function Get-Codex1RepairLifecycleStatus {
    param($ProfileDir,[object[]]$ProcessSnapshot)
    Assert-Ui ($PSBoundParameters.ContainsKey('ProcessSnapshot')) 'Repair lifecycle did not use the process snapshot.'
    $state=Get-Codex1LifecycleStatus -ProfileDir $ProfileDir -ProcessSnapshot $ProcessSnapshot
    $state|Add-Member -NotePropertyMembers @{WriteBlocked=[bool]$script:fixtureUnknownLifecycle;WriteBlockedReason='测试：无法核对当前会话内 Codex 后台的进程归属。'}
    $state
}
function Get-CodexSharedRuntimeUsers{param([object[]]$ProcessSnapshot);Assert-Ui ($PSBoundParameters.ContainsKey('ProcessSnapshot')) 'Shared runtime status did not reuse the process snapshot.';$ProcessSnapshot}
function Get-CodexDesktopPackage{[pscustomobject]@{PackageFullName='fixture'}}
function Get-Codex1SharedRuntimeContract{
    param($Package)
    Assert-Ui ($Package.PackageFullName -eq 'fixture') 'Shared runtime status received the wrong package.'
    $script:fixtureSharedContractReads++
    if($script:fixtureUnsupportedSharedRuntime){throw '测试：当前 Codex 版本的共享运行文件规则无法核对。'}
    [pscustomobject]@{CliNames=@('codex.exe')}
}
function Get-CodexLaunchPlan {
    param($ProfileDir,$TimeZone,[switch]$Basic,[switch]$PrepareRequiredSandbox,$EnvironmentId)
    $null=Get-FixtureInstance $ProfileDir
    $script:calls.Add([pscustomobject]@{Api='Preflight';ProfileDir=$ProfileDir;Basic=[bool]$Basic;PrepareRequiredSandbox=[bool]$PrepareRequiredSandbox;EnvironmentId=$EnvironmentId})
    if($script:fixtureMissingAdapter){throw '当前版本的独立沙盒后台未就绪。'}
}
function Get-Codex1RepairHistory {
    param($ProfileDir,$Limit,[ref]$LatestIncomplete)
    $script:fixtureHistoryReads++
    $null=Get-FixtureInstance $ProfileDir
    if($LatestIncomplete){$LatestIncomplete.Value=[bool]$script:fixtureLatestReportIncomplete}
    if($script:fixtureLatestReportIncomplete){
        [pscustomobject]@{ReportDirectory=(Join-Path $OutputDir 'previous-repair')}
    }
}
function Test-CodexStandardInstance{throw 'Maintenance must use the shared repair entry.'}
function Invoke-Codex1Repair {
    param($ProfileDir,$InstanceName,$EnvironmentId,[switch]$RepairSandbox,[switch]$RepairSharedRuntime,[switch]$BuildAdapter,[switch]$ReadOnly)
    $instance=Get-FixtureInstance $ProfileDir
    Assert-Ui ($InstanceName -eq $instance.Name) 'Repair name and profile disagree.'
    $script:calls.Add([pscustomobject]@{Api='Repair';ProfileDir=$ProfileDir;EnvironmentId=$EnvironmentId;Sandbox=[bool]$RepairSandbox;SharedRuntime=[bool]$RepairSharedRuntime;BuildAdapter=[bool]$BuildAdapter;ReadOnly=[bool]$ReadOnly;Running=$script:running[$instance.Id]})
    if($ReadOnly){return [pscustomobject]@{Status='completed';ReadOnly=$true;FixedCount=0;PendingCount=0;Results=@()}}
    if($script:repairFailure){throw '修复报告写入失败。'}
    if($script:fixtureRequiredRepair -and $instance.Id -eq 'codex1') {
        $fixed=$script:fixtureRequiredRepair -eq 'fixed'
        return [pscustomobject]@{
            Status=$(if($fixed){'completed'}else{'attention'});FixedCount=[int]$fixed;PendingCount=[int](-not $fixed)
            Results=@([pscustomobject]@{Name='实际时区后台';RequiredForLaunch=$true;State=$script:fixtureRequiredRepair;Message=$(if($fixed){'当前版本的独立沙盒后台已就绪。'}else{'当前版本的独立沙盒后台仍需准备。'})})
            ReportDirectory=(Join-Path $OutputDir $instance.Id)
        }
    }
    [pscustomobject]@{Status='attention';FixedCount=1;PendingCount=1;Results=@([pscustomobject]@{Name='启动后台';State='fixed';Message='已恢复本实例后台，原文件已备份。'},[pscustomobject]@{Name='Windows 沙盒';State='attention';Message='需要管理员权限后重试。'});ReportDirectory=(Join-Path $OutputDir $instance.Id)}
}
function Close-Codex1Instance{param($ProfileDir,[switch]$Force,$ForceTargets);$instance=$script:uiInstances|Where-Object ProfileDir -eq $ProfileDir|Select-Object -First 1;Assert-Ui ([bool]$instance) 'Close received an unknown profile.';$script:calls.Add([pscustomobject]@{Api='Close';ProfileDir=$ProfileDir;Force=[bool]$Force;ForceTargets=@($ForceTargets)});if($Force){Assert-Ui ($ForceTargets[0] -eq $script:lastGeneratedReceipt -and $ForceTargets[0].ProfileDir -eq $ProfileDir) 'Force close did not preserve the acquired root receipt.';if($script:fixtureCloseRefusal){return [pscustomobject]@{Status='needs_force';Message='主进程已变化，请重新核对。';ForceTargets=@()}};$script:running[$instance.Id]=$false;[pscustomobject]@{Status='closed';Message=($instance.Name+' 后台已退出。');ForceTargets=@()}}else{$script:background[$instance.Id]=$true;[pscustomobject]@{Status='needs_force';Message=($instance.Name+' 窗口已关闭，后台仍在运行。');ForceTargets=@(($script:lastGeneratedReceipt=[pscustomobject]@{ProcessId=100;CreationTime='fixture';RootPid=90;RootCreationTime='fixture-root';ProfileDir=$ProfileDir}))}}}
function Start-Job{
    param([scriptblock]$ScriptBlock,[object[]]$ArgumentList)
    if($script:fixtureJobStartFailure){throw '测试：无法创建后台进程。'}
    Assert-Ui ($ArgumentList[0] -eq $PSScriptRoot) 'A job resolved its helper from the wrong project root.'
    $script:jobStarts++;$script:lastJobArguments=$ArgumentList
    $body=$ScriptBlock.ToString() -replace '(?m)^\s*\. \(Join-Path \$Root ''[^'']+''\)\s*$',''
    $body=$body.Replace("& (Join-Path $"+"Root 'start-codex1.ps1')",'Start-FixtureInstance')
    Assert-Ui ($body -notmatch '\(Join-Path \$Root') 'A fixture job retained a filesystem execution boundary.'
    $output=& ([scriptblock]::Create($body)) @ArgumentList
    [pscustomobject]@{State='Running';Output=$output;ChildJobs=@([pscustomobject]@{Progress=@();Information=@()})}
}
function Receive-Job{param($Job,$ErrorAction,$ErrorVariable);$Job.Output}
function Remove-Job{param($Job,[switch]$Force,$ErrorAction)}
function Stop-Job{param($Job,$ErrorAction)}
function Invoke-Item{param($LiteralPath);$script:lastOpenedReport=$LiteralPath}
function Click-UiButton($Button){$Button.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))}
function Finish-Action{Assert-Ui ([bool]$script:launchJob) 'No action job to finish.';$script:launchJob.State='Completed';Complete-LauncherJobs}
function Finish-Refresh{$script:refreshJob.State='Completed';Complete-LauncherJobs}
function Finish-State {
    if ($script:maintenanceStateJob) {
        $script:maintenanceStateJob.State='Completed'
        Complete-LauncherJobs
        return
    }
    Assert-Ui ($window.FindName('WorkspaceTabs').SelectedValue -eq 'launch') 'Missing repair state job.'
    $life=Get-Codex1LifecycleStatus -ProfileDir $script:activeInstance.ProfileDir
    $title=if($life.BackgroundOnly){'后台运行'}elseif($life.Running){'运行中'}else{'已关闭'}
    Apply-LauncherRunState ([pscustomobject]@{
        ProfileDir=$script:activeInstance.ProfileDir;Running=$life.Running;BackgroundOnly=$life.BackgroundOnly
        RootCount=[int]$life.Running;Status=$title;Signature=$title;Kind='Neutral';Title=$title;Detail=$script:activeInstance.Name
    })
}
function Finish-Maintenance{$script:maintenanceJob.State='Completed';Complete-LauncherJobs;Finish-State}
$sourcePath=Join-Path $PSScriptRoot 'launcher-ui.ps1'
$source=[IO.File]::ReadAllText($sourcePath)
# Native single-window ownership is covered by test_launcher_window.py.
$source=$source.Replace('$script:launcherWindowLease = Enter-LauncherWindow -Scope $PSScriptRoot','$script:launcherWindowLease = $null')
$source=$source.Replace('if ($null -eq $script:launcherWindowLease) { return }','')
$source=$source.Replace('Connect-LauncherWindow -Window $window -Lease $script:launcherWindowLease','')
$source=$source -replace '(?m)^\. \(Join-Path \$PSScriptRoot ''(?:launcher-core|proxy[\\/]view)\.ps1''\)\s*$',''
# Chat startup recovery has its own behavior suite; isolate it from suite/job counters.
$source=$source.Replace('Initialize-LauncherChatBridge -Window $window', 'function Invoke-ChatBridgeUiAction {param([string]$Action);$script:fixtureChatAction=$Action}'+[Environment]::NewLine+'Initialize-LauncherChatBridge -Window $window -StateDirectory (Join-Path $OutputDir ''chat-fixture'')')
$tokens=$null;$parseErrors=$null
$ast=[Management.Automation.Language.Parser]::ParseInput($source,$sourcePath,[ref]$tokens,[ref]$parseErrors)
Assert-Ui (@($parseErrors).Count -eq 0) 'Launcher parsing failed.'
. ($ast.GetScriptBlock())
$window.Opacity=0;$window.ShowActivated=$false;$window.ShowInTaskbar=$false
$goalFilesButton=$window.FindName('CopyGoalFilesButton')
Assert-Ui ($null -ne $goalFilesButton -and $goalFilesButton.IsEnabled) 'The goal file picker is unavailable.'
$files=@($sourcePath,(Join-Path $PSScriptRoot 'launcher-core.ps1'))
$references=(Get-LauncherGoalFileText -Paths $files) -split '\r?\n'
Assert-Ui ($references.Count -eq 3 -and $references[1] -ceq ('"'+$files[0]+'"') -and $references[2] -ceq ('"'+$files[1]+'"')) 'Goal text lost a selected file path.'
$window.Show();$window.Dispatcher.Invoke([Action]{},[Windows.Threading.DispatcherPriority]::ApplicationIdle);$window.Hide()
Assert-Ui ($script:jobStarts -eq 0) 'Opening the assistant started a scan.'
$window.Close()
. ($ast.GetScriptBlock())
$script:surfaceText=New-Object 'System.Collections.Generic.HashSet[string]'
$script:renders=New-Object 'System.Collections.Generic.List[object]'
[IO.Directory]::CreateDirectory($OutputDir)|Out-Null
[void][IO.Directory]::CreateDirectory((Join-Path $OutputDir 'codex'))
[void][IO.Directory]::CreateDirectory((Join-Path $OutputDir 'codex1'))
function Get-UiVisuals {
    param([Windows.DependencyObject]$Node)
    ,$Node
    for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Node); $i++) {
        Get-UiVisuals -Node ([Windows.Media.VisualTreeHelper]::GetChild($Node, $i))
    }
}
function Save-UiRender {
    param([string]$Name, [double]$Width = 984, [double]$Height = 701, [double]$Scale = 1)
    $root = $window.Content
    $root.Measure((New-Object Windows.Size($Width, $Height)))
    $root.Arrange((New-Object Windows.Rect(0, 0, $Width, $Height)))
    $root.UpdateLayout()
    $expectedPlacement = if ($Width -lt 700) { 'Top' } else { 'Left' }
    Assert-Ui ($window.FindName('WorkspaceTabs').TabStripPlacement -eq $expectedPlacement) "$Name uses the wrong navigation layout."
    $tabs = $window.FindName('WorkspaceTabs')
    $peer = [Windows.Automation.Peers.UIElementAutomationPeer]::CreatePeerForElement($tabs)
    $navNames = @($peer.GetChildren() | Where-Object { $_.GetAutomationControlType() -eq 'TabItem' } | ForEach-Object { $_.GetName() })
    Assert-Ui (($navNames -join ',') -ceq ($tabs.Items.Header -join ',')) "$Name does not expose the navigation labels to UI Automation."
    $nodes = @(Get-UiVisuals -Node $root)
    foreach ($node in $nodes) {
        if ($node -is [Windows.Controls.TextBlock] -and $node.Text) { $null = $script:surfaceText.Add($node.Text) }
        if ($node -is [Windows.Controls.TextBox] -and $node.Text) { $null = $script:surfaceText.Add($node.Text) }
        if ($node -is [Windows.Controls.ScrollViewer]) {
            Assert-Ui ($node.ComputedHorizontalScrollBarVisibility -ne 'Visible') "$Name has a horizontal scrollbar."
            Assert-Ui ($node.ExtentWidth -le $node.ViewportWidth + 1) "$Name has horizontal overflow."
        }
    }
    if ($window.FindName('WorkspaceTabs').SelectedValue -eq 'launch') {
        Assert-Ui ($timeZoneBox.ViewportHeight -ge $timeZoneBox.ExtentHeight - 1) "$Name clips timezone text vertically."
    }
    if ($window.FindName('WorkspaceTabs').SelectedValue -eq 'repair') {
        foreach ($expander in @($window.FindName('RepairAdvancedOptions'),$window.FindName('RepairResultsExpander'),$window.FindName('RepairLogExpander'))) {
            if ($expander.Visibility -ne 'Visible') { continue }
            $toggle=Get-UiVisuals -Node $expander | Where-Object { $_ -is [Windows.Controls.Primitives.ToggleButton] } | Select-Object -First 1
            Assert-Ui ($toggle.Focusable -and $toggle.IsTabStop -and [Windows.Automation.AutomationProperties]::GetName($toggle) -eq $expander.Header) "$Name cannot disclose '$($expander.Header)' by keyboard or UI Automation."
        }
    }
    foreach ($id in @('SourcePicker','RegionPicker')) {
        $pickerControl=$window.FindName($id)
        Assert-Ui (-not [string]::IsNullOrWhiteSpace([Windows.Automation.AutomationProperties]::GetName($pickerControl))) "Unnamed proxy control: $id"
        if ($pickerControl.IsVisible) {
            $pickerBounds=$pickerControl.TransformToAncestor($root).TransformBounds((New-Object Windows.Rect(0,0,$pickerControl.ActualWidth,$pickerControl.ActualHeight)))
            Assert-Ui ($pickerBounds.X -ge 0 -and $pickerBounds.Right -le $Width+1 -and $pickerBounds.Bottom -le $Height) "$Name clips proxy picker $id."
        }
        foreach ($item in $pickerControl.Items) {
            $label=if($id -eq 'SourcePicker'){$item.Label}else{$item.Region}
            if($label){$null=$script:surfaceText.Add($label)}
        }
    }
    foreach ($node in $nodes) {
        if ($node -is [Windows.Controls.Button] -and $node.Content -is [string]) { $null=$script:surfaceText.Add($node.Content) }
        $accessibleName=[Windows.Automation.AutomationProperties]::GetName($node)
        if ($accessibleName) { $null=$script:surfaceText.Add($accessibleName) }
    }
    $actionButtons=switch($window.FindName('WorkspaceTabs').SelectedValue){'launch'{@($window.FindName('CloseInstanceButton'),$validateButton,$startButton,$window.FindName('RestartInstanceButton'))};'repair'{@($window.FindName('RepairInstanceButton'),$window.FindName('CheckInstanceButton'),$window.FindName('OpenRepairReportButton'))};'chat'{@($window.FindName('ChatStopButton'),$window.FindName('ChatCheckButton'),$window.FindName('ChatStartButton'))}}
    foreach ($button in @(@($refreshButton) + $actionButtons | Where-Object { $_.Visibility -eq 'Visible' })) {
        $bounds = $button.TransformToAncestor($root).TransformBounds((New-Object Windows.Rect(0, 0, $button.ActualWidth, $button.ActualHeight)))
        Assert-Ui ($bounds.Left -ge 0 -and $bounds.Right -le $Width + 1 -and $bounds.Bottom -le $Height + 1) "$Name clips action '$($button.Content)' at $bounds in $Width x $Height."
        $peer = New-Object Windows.Automation.Peers.ButtonAutomationPeer($button)
        Assert-Ui (-not [string]::IsNullOrWhiteSpace($peer.GetName())) "$Name has an unnamed button."
        $typeface=New-Object Windows.Media.Typeface($button.FontFamily,$button.FontStyle,$button.FontWeight,$button.FontStretch)
        $label=New-Object Windows.Media.FormattedText([string]$button.Content,[Globalization.CultureInfo]::CurrentCulture,[Windows.FlowDirection]::LeftToRight,$typeface,$button.FontSize,$button.Foreground)
        Assert-Ui ($label.Width+$button.Padding.Left+$button.Padding.Right -le $button.ActualWidth+1) "$Name clips its button label '$($button.Content)'."
        $null = $script:surfaceText.Add([string]$button.Content)
    }
    for ($i = 0; $window.FindName('WorkspaceTabs').SelectedValue -eq 'launch' -and $i -lt $candidateList.Items.Count; $i++) {
        $container = $candidateList.ItemContainerGenerator.ContainerFromIndex($i)
        Assert-Ui ($null -ne $container) "$Name did not render a candidate."
        $bounds = $container.TransformToAncestor($root).TransformBounds((New-Object Windows.Rect(0, 0, $container.ActualWidth, $container.ActualHeight)))
        Assert-Ui ($bounds.Right -le $Width + 1) "$Name clips a candidate."
        if ($Name -eq 'standard-minimum') {
            $scroll = $window.FindName('ContentScroll')
            $candidateBounds = $container.TransformToAncestor($scroll).TransformBounds((New-Object Windows.Rect(0, 0, $container.ActualWidth, $container.ActualHeight)))
            Assert-Ui ($candidateBounds.Top -ge 0 -and $candidateBounds.Bottom -le $scroll.ViewportHeight + 1) "The minimum launch layout hides Clash route $i at $candidateBounds in viewport $($scroll.ViewportHeight)."
        }
        foreach ($text in @(Get-UiVisuals -Node $container | Where-Object { $_ -is [Windows.Controls.TextBlock] })) {
            $textBounds = $text.TransformToAncestor($container).TransformBounds((New-Object Windows.Rect(0, 0, $text.ActualWidth, $text.ActualHeight)))
            Assert-Ui ($textBounds.Right -le $container.ActualWidth + 1) "$Name clips '$($text.Text)' at $($textBounds.Right), card width $($container.ActualWidth); wrapping $($text.TextWrapping), parent width $($text.Parent.ActualWidth), desired $($text.DesiredSize.Width)."
        }
    }
    $bitmap = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]($Width * $Scale), [int]($Height * $Scale), (96 * $Scale), (96 * $Scale), [Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($root)
    $encoder = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $path = Join-Path $OutputDir "$Name.png"
    $stream = [IO.File]::Create($path)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
    $script:renders.Add([pscustomobject]@{ Name = $Name; Width = $Width; Height = $Height; Scale = $Scale; Path = $path })
}

# Both profiles restore their own suite settings without startup scans.
Assert-Ui ($script:jobStarts -eq 0 -and $script:activeInstance.Id -eq 'codex') 'Initial standard mode started a job.'
Assert-Ui (($window.FindName('WorkspaceTabs').Items.Tag -join ',') -eq 'launch,repair,chat,diagnostics,model') 'Launcher domains are not separate tabs.'
$window.FindName('WorkspaceTabs').SelectedValue='chat'
Assert-Ui ($script:jobStarts -eq 0 -and $window.FindName('ChatBridgeActions').Visibility -eq 'Visible' -and $window.FindName('LauncherActions').Visibility -eq 'Collapsed') ("Chat route {0} has jobs={1}, chat actions={2}, launch actions={3}." -f $window.FindName('WorkspaceTabs').SelectedValue,$script:jobStarts,$window.FindName('ChatBridgeActions').Visibility,$window.FindName('LauncherActions').Visibility)
Assert-Ui ($window.FindName('InstancePicker').Visibility -eq 'Collapsed' -and $window.FindName('ContextStrip').Visibility -eq 'Collapsed' -and $window.FindName('ChatScopeBadge').Visibility -eq 'Visible') 'Chat connection showed another account as its target.'
Save-UiRender 'chat-connection'
$window.FindName('WorkspaceTabs').SelectedValue='launch'
Assert-Ui ($window.FindName('InstancePicker').Items.Count -eq 2 -and $window.FindName('NewInstanceButton').IsEnabled -and $window.FindName('CockpitAccountPicker').IsEnabled -and -not $window.FindName('ApplyCockpitAccountButton').IsEnabled) 'A fresh UI must expose the preset instances and their management actions.'
Assert-Ui ($window.FindName('EnvironmentPanel').Visibility -eq 'Visible' -and $candidateList.SelectedItem.EnvironmentId -eq 'ytoo-us-02' -and $startButton.Content -eq '启动 Codex' -and $startButton.IsEnabled) 'Codex did not restore its launch suite immediately.'
Assert-Ui ($window.FindName('InstancePicker').Visibility -eq 'Visible' -and $window.FindName('ChatScopeBadge').Visibility -eq 'Collapsed' -and $refreshButton.Content -eq '刷新线路') 'Returning to launch did not restore the instance controls.'
Assert-Ui ($window.FindName('TargetPathText').Text -eq $script:uiInstances[0].ProfileDir -and $timeZoneBox.Text -eq 'America/Los_Angeles') 'Codex profile or saved timezone is missing.'
Save-UiRender 'standard-default'
Save-UiRender 'standard-minimum' -Width 504 -Height 521
Save-UiRender 'standard-150' -Scale 1.5
Save-UiRender 'standard-200' -Scale 2
$jobs=$script:jobStarts
$sourcePicker=$window.FindName('SourcePicker');$regionPicker=$window.FindName('RegionPicker')
$sourcePicker.SelectedItem=$sourcePicker.Items[1]
$regionPicker.SelectedItem=$regionPicker.Items|Where-Object Id -eq '365vpn-jp'|Select-Object -First 1
Assert-Ui ($script:jobStarts -eq $jobs -and $timeZoneBox.Text -eq 'Asia/Tokyo' -and $script:savedViews.codex.RegionId -eq '365vpn-jp' -and $script:savedViews.codex1.RegionId -eq '365vpn-us') 'Codex region selection scanned or overwrote Codex1.'
Save-UiRender 'standard-365vpn'
$regionPicker.SelectedItem=$regionPicker.Items|Where-Object Id -eq '365vpn-sg'|Select-Object -First 1
Assert-Ui ($regionPicker.Items.Count -eq 3 -and $script:jobStarts -eq $jobs -and $timeZoneBox.Text -eq 'Asia/Singapore' -and $script:savedViews.codex.RegionId -eq '365vpn-sg') 'Singapore selection scanned, lost its timezone or failed to save.'
Save-UiRender 'standard-365vpn-singapore'
$sourcePicker.SelectedItem=$sourcePicker.Items[0]
Assert-Ui ($candidateList.SelectedItem.EnvironmentId -eq 'ytoo-us-02' -and $script:savedViews.codex.SelectedId -eq 'ytoo-us-02') 'Switching away from Clash discarded its previous selection.'
Click-UiButton $refreshButton
$script:refreshJob.Output.Candidates=@($script:refreshJob.Output.Candidates | Where-Object EnvironmentId -ne 'ytoo-us-02')
Finish-Refresh
Assert-Ui (-not $candidateList.SelectedItem -and -not $startButton.IsEnabled -and $script:savedViews.codex.SelectedId -eq 'ytoo-us-02' -and $statusText.Text -match '已选线路暂不可用') 'A refresh silently replaced a missing saved selection.'
Click-UiButton $refreshButton
Finish-Refresh
Assert-Ui ($startButton.IsEnabled -and $candidateList.SelectedItem.EnvironmentId -eq 'ytoo-us-02') 'A refresh did not restore the saved route when it returned.'
$script:fixtureJobStartFailure=$true
try{
    Click-UiButton $refreshButton
    Assert-Ui (-not $script:refreshJob -and -not (Get-LauncherTaskState).HasTask -and $statusText.Text -eq '无法读取启动环境') 'A failed worker creation left the catalog refresh busy.'
    Assert-Ui ($refreshButton.IsEnabled -and $startButton.IsEnabled -and $candidateList.SelectedItem.EnvironmentId -eq 'ytoo-us-02') 'Worker creation failure disabled retry or lost the selected suite.'
    Click-UiButton $validateButton
    Assert-Ui (-not $script:launchJob -and -not (Get-LauncherTaskState).ActiveAction -and -not (Get-LauncherTaskState).HasTask -and $statusText.Text -eq '操作失败') 'A failed worker creation left an active launch action.'
    Assert-Ui ($statusDetail.Text -match '无法创建后台进程' -and $validateButton.IsEnabled) 'The worker creation failure or its retry action is missing.'
    Click-UiButton $startButton
    Assert-Ui ($startButton.IsEnabled -and -not $script:launchJob) 'A failed basic launch disabled retry.'
    Save-UiRender 'worker-start-failed-minimum' -Width 504 -Height 521
}finally{$script:fixtureJobStartFailure=$false}
Click-UiButton $validateButton
$script:launchJob.Output=$null
$script:launchJob.ChildJobs[0] | Add-Member StateInfo ([pscustomobject]@{Reason=[Exception]'测试：线路检测工作进程异常退出。'})
$script:launchJob.State='Failed'
Complete-LauncherJobs
Assert-Ui ($statusDetail.Text -match '工作进程异常退出' -and $validateButton.IsEnabled) 'The cause of a failed job without a result was lost.'
$traceback="Traceback (most recent call last):`n"+((1..15|ForEach-Object {'  File "runtime.py", line '+$_+', in load_environment'}) -join "`n")+"`nOSError: [WinError 433] 指定不存在的设备。: 'C:\测试环境\Lib\zoneinfo'"
$task=Get-LauncherTaskState
$task.PendingAction=[pscustomobject]@{ExitCode=1;Output=$traceback}
Apply-LauncherTaskResults
Assert-Ui ($statusDetail.Text.StartsWith('OSError: [WinError 433]') -and $statusDetail.Text -match 'zoneinfo') 'The summary concealed the final Python exception.'
Assert-Ui ($window.FindName('ErrorDetails').Visibility -eq 'Visible' -and $window.FindName('ErrorDetailsText').Text -ceq $traceback) 'The full traceback was lost or inaccessible.'
Save-UiRender 'python-error-summary' -Height 661
$window.Content.Measure((New-Object Windows.Size(504,521)))
$window.Content.Arrange((New-Object Windows.Rect(0,0,504,521)))
$window.Content.UpdateLayout()
Restore-LauncherTaskStatus -Status (Get-LauncherTaskState).Status
Save-UiRender 'python-error-summary-minimum' -Width 504 -Height 521
$summaryBounds=$window.FindName('StatusPanel').TransformToAncestor($window.FindName('ContentScroll')).TransformBounds((New-Object Windows.Rect(0,0,$window.FindName('StatusPanel').ActualWidth,$window.FindName('StatusPanel').ActualHeight)))
Assert-Ui ($summaryBounds.Top -ge -1 -and $summaryBounds.Bottom -le $window.FindName('ContentScroll').ActualHeight+1) 'The minimum window concealed the Python failure summary.'
$window.FindName('ErrorDetails').IsExpanded=$true
Save-UiRender 'python-error-details-minimum' -Width 504 -Height 521
Save-UiRender 'python-error-details' -Height 661
$savedError=(Get-LauncherTaskState).Status
Set-LauncherStatus -Title '套装已载入' -Kind Neutral
Assert-Ui ($window.FindName('ErrorDetails').Visibility -eq 'Collapsed' -and -not $window.FindName('ErrorDetailsText').Text) 'A normal status retained an old traceback.'
Restore-LauncherTaskStatus -Status $savedError
Assert-Ui ($window.FindName('ErrorDetailsText').Text -ceq $traceback) 'Restoring an instance status lost its traceback.'
$jobs=$script:jobStarts
Click-UiButton $refreshButton
Assert-Ui (($script:calls|Select-Object -Last 1).Api -eq 'Catalog' -and ($script:calls|Select-Object -Last 1).ProfileDir -eq $script:uiInstances[0].ProfileDir) 'Codex refresh used another profile.'
Finish-Refresh
Assert-Ui ($script:jobStarts -eq $jobs+1 -and -not $script:launchJob) 'Codex refresh started unsolicited detection.'
Click-UiButton $validateButton
Assert-Ui (($script:calls|Select-Object -Last 1).Api -eq 'Detect' -and ($script:calls|Select-Object -Last 1).ProfileDir -eq $script:uiInstances[0].ProfileDir -and ($script:calls|Select-Object -Last 1).EnvironmentId -eq 'ytoo-us-02') 'Codex detection did not use its selected suite.'
Finish-Action
Assert-Ui ($statusText.Text -eq '套装检测通过 · Codex · 高级专线美国 02') 'Codex detection omitted the suite or profile name.'
$savesBeforeDetection=$script:viewSaveCount
$preferencesBeforeDetection=@($script:proxyView.Candidates | Where-Object IsPreferred | ForEach-Object Id)
Click-UiButton $validateButton
$script:launchJob.Output.Data | Add-Member TransportChecks @{
    Http=@{Ok=$true;Status='ok';Detail='握手通过。'}
    WebSocket=@{Ok=$false;Status='fail';Detail='连接超时。'}
}
Finish-Action
Assert-Ui ($statusText.Text -match '有未通过项' -and $statusDetail.Text -match 'HTTP 通过' -and $statusDetail.Text -match 'WebSocket 失败') 'HTTP and WebSocket results were reported as a single success.'
Assert-Ui ($script:viewSaveCount -eq $savesBeforeDetection -and ((@($script:proxyView.Candidates | Where-Object IsPreferred | ForEach-Object Id) -join ',') -eq ($preferencesBeforeDetection -join ','))) 'Line detection rewrote launcher settings or the preferred route.'
Save-UiRender 'line-transport-minimum' -Width 504 -Height 521
Click-UiButton $startButton
Assert-Ui (($script:calls|Select-Object -Last 1).Api -eq 'SuiteStart' -and ($script:calls|Select-Object -Last 1).Basic -and ($script:calls|Select-Object -Last 1).ProfileDir -eq $script:uiInstances[0].ProfileDir -and ($script:calls|Select-Object -Last 1).EnvironmentId -eq 'ytoo-us-02') 'Codex did not use the configured launch path.'
$picker=$window.FindName('InstancePicker')
$picker.SelectedItem=$picker.Items[1]
Assert-Ui ($script:activeInstance.Id -eq 'codex1' -and -not $script:launchJob -and $startButton.IsEnabled -and $picker.IsEnabled) 'Codex startup blocked the independent Codex1 view.'
Click-UiButton $startButton
$standardTask=$script:launcherTasks.codex;$isolatedTask=$script:launcherTasks.codex1
Assert-Ui ($standardTask.LaunchJob -and $isolatedTask.LaunchJob -and $standardTask.LaunchJob -ne $isolatedTask.LaunchJob) 'Both profiles did not keep independent background jobs.'
$inFlightCalls=$script:jobStarts
Invoke-LauncherAction -Launch:$true
Assert-Ui ($script:jobStarts -eq $inFlightCalls) 'A second click duplicated the in-flight Codex1 launch.'
$compileRecord=New-Object Management.Automation.ProgressRecord(10,'启动环境','正在核对官方后台');$compileRecord.PercentComplete=-1
$waitRecord=New-Object Management.Automation.ProgressRecord(10,'启动环境','等待共享编译 · 另一个实例正在准备同版本');$waitRecord.PercentComplete=-1
$preparingText='正在准备 Codex1 的独立沙盒，完成后将自动启动。'
$preparingRecord=New-Object Management.Automation.ProgressRecord(11,'启动环境',$preparingText);$preparingRecord.PercentComplete=-1
$standardTask.LaunchJob.ChildJobs=@([pscustomobject]@{Progress=@($compileRecord)})
$isolatedTask.LaunchJob.ChildJobs=@([pscustomobject]@{Progress=@($preparingRecord,$waitRecord)})
Update-LauncherTaskProgress
$progressList=$window.FindName('TaskProgressList')
Assert-Ui ($progressList.Items.Count -eq 2 -and $progressList.Items[0].Indeterminate -and $progressList.Items[1].Phase -ceq $preparingText -and $progressList.Items[1].Indeterminate) 'Compilation or shared waiting displaced the isolated automatic startup progress.'
Save-UiRender 'parallel-start' -Height 661
Save-UiRender 'parallel-start-minimum' -Width 504 -Height 521
$window.Close()
$closingHint=$window.FindName('ClosingTaskHint')
Assert-Ui ($standardTask.LaunchJob -and $isolatedTask.LaunchJob -and $closingHint.Visibility -eq 'Visible' -and $closingHint.Text -match 'Codex、Codex1 正在启动') 'Closing the assistant interrupted an active launch or concealed the reason for waiting.'
Save-UiRender 'launch-close-waits-minimum' -Width 504 -Height 521
$preparationFinished=New-Object Management.Automation.ProgressRecord(11,'启动环境','独立沙盒后台已准备');$preparationFinished.RecordType='Completed'
$launchProgress=New-Object Management.Automation.ProgressRecord(10,'启动环境','正在打开 Codex 窗口');$launchProgress.PercentComplete=95
$isolatedTask.LaunchJob.ChildJobs[0].Progress=@($preparingRecord,$waitRecord,$preparationFinished,$launchProgress)
Update-LauncherTaskProgress
Assert-Ui ($progressList.Items[1].Phase -eq $launchProgress.StatusDescription -and $progressList.Items[1].Percent -eq 95 -and $script:jobStarts -eq $inFlightCalls) 'Completed sandbox preparation did not return to the same launch job.'
$picker.SelectedItem=$picker.Items[0]
Assert-Ui ($script:launchJob -eq $standardTask.LaunchJob -and -not $startButton.IsEnabled -and $picker.IsEnabled) 'Returning to Codex lost its running job or locked the picker.'
Invoke-LauncherAction -Launch:$true
Assert-Ui ($script:jobStarts -eq $inFlightCalls) 'A second click duplicated the in-flight Codex launch.'
$picker.SelectedItem=$picker.Items[1]
Finish-Action
Assert-Ui ($statusText.Text -match '^已启动 · Codex1' -and $standardTask.LaunchJob) 'Completing Codex1 consumed the Codex job.'
Assert-Ui ($closingHint.Text -match '^Codex 正在启动') 'A finished launch remained in the closing hint.'
$standardTask.LaunchJob.State='Completed';Complete-LauncherJobs
Assert-Ui ($statusText.Text -match '^已启动 · Codex1' -and $standardTask.PendingAction -and -not $script:jobTimer.IsEnabled) 'An inactive completion replaced the selected result or left polling running.'
Assert-Ui ($closingHint.Visibility -eq 'Collapsed') 'The launch closing hint remained after completion.'
$picker.SelectedItem=$picker.Items[0]
Assert-Ui ($statusText.Text -eq '已启动 · Codex · 高级专线美国 02' -and $statusDetail.Text -match '系统时区') 'Codex launch omitted its target or timezone.'
Assert-Ui ($standardTask.ActiveAction -eq $null -and $isolatedTask.ActiveAction -eq $null -and $script:savedViews.codex.SelectedId -eq 'ytoo-us-02' -and $script:savedViews.codex1.SelectedId -eq '365vpn-us') 'Parallel completion mixed instance settings or retained a consumed result.'
Save-UiRender 'parallel-completed' -Height 661

# Both profiles start in basic mode. The UI has no build or enhanced-mode action.
Assert-Ui ($null -eq $window.FindName('EnhancedLaunchCheck') -and $null -eq $window.FindName('BuildAdapterCheck')) 'Enhanced mode or compilation is exposed.'
foreach($selected in @($picker.Items[0],$picker.Items[1])){
    $picker.SelectedItem=$selected
    Click-UiButton $startButton
    Assert-Ui ($script:activeAction.Basic -and -not $startButton.IsEnabled -and ($script:calls|Select-Object -Last 1).ProfileDir -eq $selected.ProfileDir) 'Basic launch selected the wrong profile or mode.'
    Finish-Action
    Assert-Ui ($statusText.Text -like ('已启动 · '+$selected.Name+'*') -and $statusDetail.Text -match '系统时区' -and $startButton.IsEnabled) 'Basic startup was reported incorrectly.'
}
Save-UiRender 'basic-start' -Height 661
Save-UiRender 'basic-start-minimum' -Width 504 -Height 521
$picker.SelectedItem=$picker.Items[0]
Click-UiButton $startButton
$script:launchJob.Output.Data.LaunchMode='basic'
$script:launchJob.Output.Data | Add-Member FallbackReason 'Windows 高权限沙盒目前登记在另一个实例。'
Finish-Action
Assert-Ui ($statusText.Text -like '已启动 · Codex*' -and $statusDetail.Text -match '沙盒目前登记在另一个实例') 'Automatic fallback was reported as enhanced startup.'

# Saving display settings must not lose a failure behind the successful launch status.
$script:fixtureViewSaveFailure=$true
Click-UiButton $startButton
Finish-Action
Assert-Ui ($statusText.Text -eq '显示设置未保存' -and $statusDetail.Text -match '无法写入' -and $script:running.codex) 'Successful startup concealed a display-settings write failure.'
$window.FindName('ContentScroll').ScrollToEnd()
Save-UiRender 'launch-settings-failed-minimum' -Width 504 -Height 521
$script:fixtureViewSaveFailure=$false
Click-UiButton $validateButton
Finish-Action
Assert-Ui ($statusText.Text -like '套装检测通过*' -and $statusDetail.Text -notmatch '无法写入') 'A later successful save retained the old display-settings failure.'
$window.FindName('ContentScroll').ScrollToTop()

# Running instances allow read-only checks; repair options require the selected profile to stop.
$tabs=$window.FindName('WorkspaceTabs');$close=$window.FindName('CloseInstanceButton');$repair=$window.FindName('RepairInstanceButton')
$readOnlyButton=$window.FindName('CheckInstanceButton');$advanced=$window.FindName('RepairAdvancedOptions')
$repairLog=$window.FindName('RepairLogExpander');$repairResults=$window.FindName('RepairResultsExpander')
$maintenanceState=$window.FindName('MaintenanceStateText');$maintenanceStateDetail=$window.FindName('MaintenanceStateDetail')
$script:fixtureJobStartFailure=$true
try{
    $tabs.SelectedValue='repair'
    Assert-Ui ($script:maintenanceStateFailed -and -not $script:maintenanceStateJob -and -not $script:maintenanceInstance -and -not $repair.IsEnabled -and $refreshButton.IsEnabled) 'A failed state worker retained unsafe maintenance actions or blocked refresh.'
    Assert-Ui ($maintenanceState.Text -eq 'Codex 状态读取失败' -and $maintenanceStateDetail.Text -match '无法创建后台进程') 'A state worker failure was not shown.'
}finally{$script:fixtureJobStartFailure=$false}
$script:fixtureProcessReadFailure=$true
try {
    Click-UiButton $refreshButton;Finish-State
    Assert-Ui (-not $repair.IsEnabled -and $advanced.Visibility -eq 'Collapsed' -and $maintenanceStateDetail.Text -match '无法读取进程状态') 'A worker process-read failure did not preserve the cause or disable repair.'
    Save-UiRender 'repair-process-read-failed-minimum' -Width 504 -Height 521
} finally {$script:fixtureProcessReadFailure=$false}
Click-UiButton $refreshButton;Finish-State
Assert-Ui ($close.Content -eq '关闭 Codex' -and $close.IsEnabled -and $repair.Content -eq '仅检查' -and $repair.IsEnabled) 'Running Codex permits repair or has an ambiguous close action.'
Assert-Ui ($advanced.Visibility -eq 'Collapsed' -and -not $window.FindName('RepairSandboxCheck').IsEnabled -and $readOnlyButton.Visibility -eq 'Collapsed') 'Running Codex exposes an optional repair or duplicate check action.'
Assert-Ui ($repairLog.Visibility -eq 'Collapsed' -and $repairResults.Visibility -eq 'Collapsed' -and $window.FindName('OpenRepairReportButton').Visibility -eq 'Collapsed') 'An unused repair output is visible.'
Save-UiRender 'standard-maintenance' -Height 661
Save-UiRender 'standard-maintenance-minimum' -Width 504 -Height 521
$tabs.SelectedValue='launch'
Apply-LauncherRunState ([pscustomobject]@{ProfileDir=$script:activeInstance.ProfileDir;Running=$true;RootCount=2;Status='duplicate';Signature='two-roots';Kind='Error';Title='发现重复实例 · Codex（2 个）';Detail='请关闭 Codex 后重新启动。'})
Assert-Ui ($window.FindName('InstanceStateText').Text -match '2 个' -and $close.IsEnabled -and $startButton.Visibility -eq 'Collapsed') 'The combined page concealed duplicate processes.'
Save-UiRender 'duplicate-maintenance' -Height 661
$script:fixtureLatestReportIncomplete=$true
$tabs.SelectedValue='repair';Finish-State
$reportButton=$window.FindName('OpenRepairReportButton')
$historyNotice=$window.FindName('RepairHistoryNotice')
Assert-Ui ($reportButton.IsEnabled -and $historyNotice.Visibility -eq 'Visible' -and $historyNotice.Text -match '最新修复记录不完整' -and $script:maintenanceReportDirectory -eq (Join-Path $OutputDir 'previous-repair')) "Maintenance did not flag the incomplete report while retaining the prior complete report ($($reportButton.IsEnabled), $($historyNotice.Text), $script:maintenanceReportDirectory; $($maintenanceStateDetail.Text))."
Save-UiRender 'repair-history-fallback-minimum' -Width 504 -Height 521
$script:fixtureLatestReportIncomplete=$false
$jobs=$script:jobStarts
$window.FindName('RepairSandboxCheck').IsChecked=$true
$window.FindName('RepairSharedRuntimeCheck').IsChecked=$true
$script:running.codex=$false
try{
    Click-UiButton $repair
    $queuedCheck=$script:calls | Select-Object -Last 1
    Assert-Ui ($script:jobStarts -eq $jobs+1 -and $queuedCheck.Api -eq 'Repair' -and $queuedCheck.ReadOnly -and -not $queuedCheck.Running -and -not $queuedCheck.Sandbox -and -not $queuedCheck.SharedRuntime) 'A queued check lost its read-only intent when the instance stopped.'
}finally{
    $script:running.codex=$true
    $window.FindName('RepairSandboxCheck').IsChecked=$false
    $window.FindName('RepairSharedRuntimeCheck').IsChecked=$false
}
Finish-Maintenance
$tabs.SelectedValue='launch';Finish-State
Assert-Ui ($window.FindName('LauncherActions').Visibility -eq 'Visible' -and $window.FindName('MaintenanceActions').Visibility -eq 'Collapsed') 'Power actions leaked into maintenance.'
Save-UiRender 'standard-power' -Height 661
Save-UiRender 'standard-power-minimum' -Width 504 -Height 521
$script:fixtureJobStartFailure=$true
$callsBeforeFailure=$script:calls.Count
try{
    Click-UiButton $close
    Assert-Ui (-not $script:maintenanceJob -and -not $script:maintenanceAction -and $close.IsEnabled -and $script:calls.Count -eq $callsBeforeFailure -and $script:running.codex) 'A close worker creation failure changed the instance or disabled retry.'
    Assert-Ui ($window.FindName('PowerStatusText').Text -eq 'Codex 操作未启动' -and $window.FindName('PowerProgressBar').Visibility -eq 'Collapsed') 'A close worker creation failure retained active progress.'
    Save-UiRender 'close-worker-start-failed-minimum' -Width 504 -Height 521
}finally{$script:fixtureJobStartFailure=$false}
Click-UiButton $close
Assert-Ui (($script:calls|Select-Object -Last 1).ProfileDir -eq $script:uiInstances[0].ProfileDir -and -not ($script:calls|Select-Object -Last 1).Force) 'Ordinary close targeted another profile or forced prematurely.'
Assert-Ui (-not $picker.IsEnabled -and -not $window.FindName('SourcePicker').IsEnabled) 'Close leaves conflicting controls editable.'
Finish-Maintenance
Assert-Ui ($window.FindName('InstanceStateText').Text -eq '后台运行') 'Background-only state was shown as a visible running window.'
Assert-Ui ($close.Content -eq '退出 Codex 后台' -and $window.FindName('PowerDetail').Text.Contains($script:uiInstances[0].ProfileDir)) 'Ordinary background exit omitted its name or directory.'
Save-UiRender 'standard-background-exit' -Height 661
$ordinaryReceipt=$script:maintenanceForceTargets[0]
Click-UiButton $close
Assert-Ui (($script:calls|Select-Object -Last 1).Force -and ($script:calls|Select-Object -Last 1).ForceTargets[0].RootPid -eq $ordinaryReceipt.RootPid) 'Force close lost its root anchor.'
Finish-Maintenance
Assert-Ui (-not $close.IsEnabled -and $window.FindName('PowerStatusText').Text -eq 'Codex 已关闭') 'Ordinary close did not clear its receipt.'
Assert-Ui ($repair.IsEnabled -and $window.FindName('RepairSandboxCheck').IsEnabled) 'Closed Codex cannot access full repair.'
$tabs.SelectedValue='repair'
Assert-Ui ($script:maintenanceStateJob -and -not $advanced.IsEnabled) 'Advanced options can open while an earlier closed status is being refreshed.'
$advanced.IsExpanded=$true
Assert-Ui (-not $advanced.IsExpanded) 'A premature advanced expansion did not reset while state was loading.'
Finish-State
Assert-Ui ($window.FindName('LauncherActions').Visibility -eq 'Collapsed' -and $window.FindName('MaintenanceActions').Visibility -eq 'Visible') 'Maintenance actions did not remain on their own tab.'
$script:fixtureUnknownLifecycle=$true
try {
    Click-UiButton $refreshButton;Finish-State
    Assert-Ui ($repair.IsEnabled -and $repair.Content -eq '仅检查' -and -not $readOnlyButton.IsEnabled -and $advanced.Visibility -eq 'Collapsed' -and $maintenanceStateDetail.Text -match '进程归属') 'Unknown process ownership enabled repair or hid the cause.'
    Save-UiRender 'repair-unknown-lifecycle-minimum' -Width 504 -Height 521
    Click-UiButton $repair
    $uncertainCheck=$script:calls|Select-Object -Last 1
    Assert-Ui ($uncertainCheck.Api -eq 'Repair' -and $uncertainCheck.ReadOnly -and -not $uncertainCheck.Sandbox -and -not $uncertainCheck.SharedRuntime -and -not $uncertainCheck.BuildAdapter) 'Unknown process ownership submitted a write option.'
    Finish-Maintenance
} finally {$script:fixtureUnknownLifecycle=$false}
Click-UiButton $refreshButton;Finish-State
$sharedCheck=$window.FindName('RepairSharedRuntimeCheck')
$sharedHint=$window.FindName('RepairSharedRuntimeHint')
Assert-Ui ($readOnlyButton.IsEnabled -and $advanced.Visibility -eq 'Visible' -and -not $advanced.IsExpanded -and $script:fixtureSharedContractReads -eq 0) 'Closed state did not disclose options or parsed the package before disclosure.'
Save-UiRender 'repair-closed-default' -Height 661
$processReads=$script:fixtureProcessReads;$historyReads=$script:fixtureHistoryReads
$script:fixtureSharedOccupied=$true
$advanced.IsExpanded=$true;Finish-State
Assert-Ui ($script:fixtureProcessReads -eq $processReads+1 -and $script:fixtureHistoryReads -eq $historyReads -and $script:fixtureSharedContractReads -eq 0) 'Opening occupied advanced options duplicated process reads, reopened report files or parsed the package.'
Assert-Ui (-not $sharedCheck.IsEnabled -and $sharedHint.Text -match '共享文件正在使用') 'An occupied shared runtime did not explain and block repair.'
Save-UiRender 'repair-shared-occupied-minimum' -Width 504 -Height 521
$advanced.BringIntoView()
Save-UiRender 'repair-shared-occupied-options-minimum' -Width 504 -Height 521
$script:fixtureSharedOccupied=$false;$script:fixtureUnsupportedSharedRuntime=$true
Click-UiButton $refreshButton;Finish-State
Assert-Ui (-not $sharedCheck.IsEnabled -and $sharedHint.Text -match '共享运行文件规则无法核对') 'A blocked package contract offered shared runtime repair.'
Save-UiRender 'repair-shared-unsupported-minimum' -Width 504 -Height 521
$script:fixtureUnsupportedSharedRuntime=$false
Click-UiButton $refreshButton;Finish-State
Assert-Ui ($sharedCheck.IsEnabled -and $sharedHint.Text -match '再次核对') 'An available shared runtime remained blocked.'
$jobCount=$script:jobStarts
$advanced.IsExpanded=$false;$advanced.IsExpanded=$true
Assert-Ui ($sharedCheck.IsEnabled -and $script:jobStarts -eq $jobCount) 'Reopening advanced options discarded a successful capability read.'
$sharedCheck.IsChecked=$true
Click-UiButton $readOnlyButton
$closedCheck=$script:calls|Select-Object -Last 1
Assert-Ui ($closedCheck.Api -eq 'Repair' -and $closedCheck.ReadOnly -and -not $closedCheck.SharedRuntime -and -not $closedCheck.Running -and -not $sharedCheck.IsChecked -and -not $advanced.IsExpanded) 'Checking a closed instance submitted or carried an advanced write choice.'
Finish-Maintenance
$advanced.IsExpanded=$true;Finish-State
Save-UiRender 'repair-advanced-minimum' -Width 504 -Height 521
$window.FindName('RepairSharedRuntimeCheck').BringIntoView()
Save-UiRender 'repair-advanced-options-minimum' -Width 504 -Height 521
$window.FindName('MaintenanceScroll').ScrollToTop()
Save-UiRender 'repair-advanced-default' -Height 661
$window.FindName('RepairSandboxCheck').IsChecked=$true
Assert-Ui ($null -eq $window.FindName('BuildAdapterCheck')) 'Repair exposes a compiler option.'
$script:fixtureJobStartFailure=$true
try{
    Click-UiButton $repair
    Assert-Ui (-not $script:maintenanceJob -and $repair.IsEnabled -and $window.FindName('RepairSandboxCheck').IsChecked -and -not $window.FindName('RepairProgressBar').IsIndeterminate) 'A repair worker creation failure lost opt-in or retained busy controls.'
    Assert-Ui ($window.FindName('MaintenanceStatusText').Text -eq 'Codex 操作未启动' -and $window.FindName('RepairLogBox').Text -match '无法创建后台进程') 'The repair worker creation failure was not available in feedback and the log.'
    Save-UiRender 'repair-worker-start-failed-minimum' -Width 504 -Height 521
}finally{$script:fixtureJobStartFailure=$false}
Click-UiButton $repair
$lastRepair=$script:calls|Select-Object -Last 1
Assert-Ui ($lastRepair.Api -eq 'Repair' -and $lastRepair.Sandbox -and $lastRepair.ProfileDir -eq $script:uiInstances[0].ProfileDir -and $lastRepair.EnvironmentId -eq 'ytoo-us-02') 'Codex full repair lost its profile, route or explicit sandbox setting.'
Assert-Ui (-not $lastRepair.BuildAdapter) 'Basic repair requested compilation.'
Assert-Ui (-not $window.FindName('RepairSandboxCheck').IsChecked -and $advanced.Visibility -eq 'Collapsed') 'A submitted sandbox choice remained selected.'
$repairProgress=New-Object Management.Automation.ProgressRecord(10,'启动环境','正在核对官方后台');$repairProgress.PercentComplete=-1
$repairInfo=New-Object Management.Automation.InformationRecord('步骤 3/14 · 核对启动后台','CodexRepairLog')
$script:maintenanceJob.ChildJobs[0].Progress=@($repairProgress)
$script:maintenanceJob.ChildJobs[0].Information=@($repairInfo)
Update-MaintenanceProgress
Assert-Ui ($window.FindName('RepairProgressBar').IsIndeterminate -and $window.FindName('RepairProgressText').Text -eq $repairProgress.StatusDescription -and $window.FindName('RepairLogBox').Text -match '步骤 3/14') 'Live repair progress or log is absent before job completion.'
$logBefore=$window.FindName('RepairLogBox').Text
Update-MaintenanceProgress
Assert-Ui ($window.FindName('RepairLogBox').Text -ceq $logBefore) 'Polling duplicated repair log entries.'
$repairLog.IsExpanded=$true
$window.FindName('RepairLogBox').Focus()|Out-Null
Save-UiRender 'repair-live-progress' -Height 661
$window.FindName('MaintenanceScroll').ScrollToEnd()
Save-UiRender 'repair-live-minimum' -Width 504 -Height 521
$window.FindName('MaintenanceScroll').ScrollToTop()
$tabs.SelectedValue='launch'
$window.Close()
Assert-Ui ($tabs.SelectedValue -eq 'repair' -and $window.FindName('MaintenanceDetail').Text -match '完成后即可关闭') 'A blocked close concealed the repair operation on another page.'
Save-UiRender 'repair-close-pending' -Width 504 -Height 521
Finish-Maintenance
Assert-Ui ($window.FindName('MaintenanceStatusText').Text -eq 'Codex 检查完成，有项目待处理' -and $window.FindName('RepairResultsList').Items.Count -eq 2 -and $script:maintenanceReportDirectory -eq (Join-Path $OutputDir 'codex')) 'Codex repair result or report directory used another profile.'
Assert-Ui (-not $window.FindName('RepairProgressBar').IsIndeterminate -and $window.FindName('RepairProgressBar').Value -eq 100 -and $window.FindName('RepairLogBox').Text -match '待处理 1 项') 'Completed checks lost their progress or partial-result log.'
Save-UiRender 'standard-repair-results' -Height 661
Save-UiRender 'standard-repair-minimum' -Width 504 -Height 521
Click-UiButton ($window.FindName('OpenRepairReportButton'))
Assert-Ui ($script:lastOpenedReport -eq (Join-Path $OutputDir 'codex')) 'Codex repair records opened another profile.'

# BackgroundOnly with no old receipt exits ordinary Codex in a single explicit click.
$script:running.codex=$true;$script:background.codex=$true
$tabs.SelectedValue='launch';Finish-State
Finish-State
Assert-Ui ($script:maintenanceForceTargets.Count -eq 0 -and $close.Content -eq '退出 Codex 后台') 'Ordinary background-only fixture retained an old force receipt.'
$beforeClose=@($script:calls|Where-Object Api -eq 'Close').Count
Click-UiButton $close
$backgroundCalls=@($script:calls|Where-Object Api -eq 'Close'|Select-Object -Skip $beforeClose)
Assert-Ui ($backgroundCalls.Count -eq 2 -and -not $backgroundCalls[0].Force -and $backgroundCalls[1].Force -and $backgroundCalls[0].ProfileDir -eq $script:uiInstances[0].ProfileDir -and $backgroundCalls[1].ProfileDir -eq $script:uiInstances[0].ProfileDir -and $backgroundCalls[1].ForceTargets[0].ProfileDir -eq $script:uiInstances[0].ProfileDir) 'One ordinary background-exit click did not acquire and use a same-profile root receipt.'
Finish-Maintenance
Assert-Ui (-not $close.IsEnabled -and $window.FindName('PowerStatusText').Text -eq 'Codex 已关闭') 'Ordinary background exit required another click.'

# Isolated mode restores saved choices immediately and routes explicit actions separately.
$tabs.SelectedValue='launch'
$jobs=$script:jobStarts
$picker.SelectedItem=$picker.Items[1]
Assert-Ui ($script:jobStarts -eq $jobs -and $script:activeInstance.Id -eq 'codex1' -and $script:maintenanceForceTargets.Count -eq 0) 'Isolated selection scanned or retained ordinary force targets.'
Assert-Ui ($window.FindName('EnvironmentPanel').Visibility -eq 'Visible' -and $candidateList.SelectedItem.EnvironmentId -eq '365vpn-us' -and $timeZoneBox.Text -eq 'America/Los_Angeles') 'Codex1 did not restore its own saved environment.'
Assert-Ui (-not $window.FindName('RepairSandboxCheck').IsChecked -and -not $window.FindName('RepairResultsList').Items.Count) 'Switching instances retained repair choices or results.'
Assert-Ui ($window.FindName('TargetPathText').Text -eq $script:uiInstances[1].ProfileDir -and $startButton.Content -eq '启动 Codex1') 'Isolated target identity is unclear.'
Save-UiRender 'isolated-default' -Height 661
Save-UiRender 'isolated-minimum' -Width 504 -Height 521
Save-UiRender 'isolated-150' -Height 661 -Scale 1.5
Save-UiRender 'isolated-200' -Height 661 -Scale 2
$sourcePicker=$window.FindName('SourcePicker');$regionPicker=$window.FindName('RegionPicker')
$regionPicker.SelectedItem=$regionPicker.Items|Where-Object Id -eq '365vpn-jp'|Select-Object -First 1
Assert-Ui ($script:jobStarts -eq $jobs -and $script:savedViews.codex1.RegionId -eq '365vpn-jp' -and $timeZoneBox.Text -eq 'Asia/Tokyo') 'Region selection started a scan or lost its saved timezone.'
$sourcePicker.SelectedItem=$sourcePicker.Items[0]
Assert-Ui ($script:jobStarts -eq $jobs -and $candidateList.Items.Count -eq 2) 'Clash selection started a scan.'
$candidateList.SelectedItem=$candidateList.Items[1]
Assert-Ui ($script:jobStarts -eq $jobs) 'Candidate selection started detection.'
$sourcePicker.SelectedItem=$sourcePicker.Items[1]
Click-UiButton $validateButton
Assert-Ui (($script:calls|Select-Object -Last 1).Api -eq 'Detect' -and ($script:calls|Select-Object -Last 1).EnvironmentId -eq '365vpn-jp') 'Explicit isolated validation used another route.'
$sourcePicker.SelectedItem=$sourcePicker.Items[0]
Assert-Ui ($sourcePicker.SelectedItem.Id -eq '365vpn') 'Busy source selection changed the captured target.'
Finish-Action
$sandboxRepairLink=$window.FindName('OpenSandboxRepairButton')
$sandboxRepairHint=$window.FindName('SandboxRepairHint')
$script:running.codex1=$false
$script:background.codex1=$false
$script:fixtureLaunchBlocker='当前版本的独立沙盒后台正在准备，请稍后重试。'
Click-UiButton $startButton;Finish-Action
Assert-Ui ($sandboxRepairLink.Visibility -eq 'Collapsed') 'A build in progress offered redundant repair.'
$script:fixtureLaunchBlocker='当前版本的独立沙盒后台未就绪。请在“修复”页点击“检查并修复”。'
Click-UiButton $startButton;Finish-Action
Assert-Ui ($sandboxRepairLink.Visibility -eq 'Visible' -and $sandboxRepairLink.IsEnabled -and $statusDetail.Text -match '独立沙盒后台未就绪') 'A missing sandbox backend did not offer recovery from the failed launch.'
Save-UiRender 'sandbox-backend-launch-blocked' -Width 504 -Height 521
$picker.SelectedItem=$picker.Items[0]
Assert-Ui ($sandboxRepairLink.Visibility -eq 'Collapsed' -and $sandboxRepairHint.Visibility -eq 'Collapsed') 'The isolated recovery action leaked to Codex.'
$picker.SelectedItem=$picker.Items[1]
Assert-Ui ($sandboxRepairLink.Visibility -eq 'Visible') 'Returning to Codex1 lost its recovery action.'
$before=$script:calls.Count
Click-UiButton $sandboxRepairLink;Finish-State
Assert-Ui ($tabs.SelectedValue -eq 'repair' -and $sandboxRepairHint.Visibility -eq 'Visible' -and $sandboxRepairHint.Text -match '点击“仅检查”') "The recovery action did not show the required next step ($($tabs.SelectedValue), $($sandboxRepairHint.Visibility), $($sandboxRepairHint.Text))."
Assert-Ui (@($script:calls|Select-Object -Skip $before|Where-Object Api -eq 'Repair').Count -eq 0) 'Opening recovery started a repair without the repair click.'
$optionalChecks=@('RepairSandboxCheck','RepairSharedRuntimeCheck')
Assert-Ui (@($optionalChecks | Where-Object {$window.FindName($_).IsChecked}).Count -eq 0) 'Backend recovery selected an optional repair operation.'
Save-UiRender 'sandbox-backend-repair-guidance' -Width 504 -Height 521
$tabs.SelectedValue='launch'
$tabs.SelectedValue='repair';Finish-State
Assert-Ui ($sandboxRepairHint.Visibility -eq 'Visible') 'Direct navigation to the repair tab hid guidance for the failed launch.'
$script:fixtureRequiredRepair='attention'
Click-UiButton $repair;Finish-Maintenance
$lastRepair=$script:calls | Select-Object -Last 1
Assert-Ui ($lastRepair.Api -eq 'Repair' -and $lastRepair.ProfileDir -eq $script:uiInstances[1].ProfileDir -and -not $lastRepair.Sandbox -and -not $lastRepair.SharedRuntime -and -not $lastRepair.BuildAdapter) 'Default backend recovery used an extra repair operation or the wrong profile.'
Assert-Ui ($sandboxRepairHint.Visibility -eq 'Visible') 'A pending required backend repair dismissed its guidance.'
$script:fixtureRequiredRepair='fixed'
Click-UiButton $repair;Finish-Maintenance
Assert-Ui ($sandboxRepairHint.Visibility -eq 'Collapsed' -and $sandboxRepairLink.Visibility -eq 'Collapsed') 'A verified backend recovery left a stale repair action.'
$script:fixtureRequiredRepair=$null
$script:fixtureLaunchBlocker=$null
$tabs.SelectedValue='launch'
Click-UiButton $startButton
Assert-Ui (($script:calls|Select-Object -Last 1).Api -eq 'SuiteStart' -and ($script:calls|Select-Object -Last 1).ProfileDir -eq $script:uiInstances[1].ProfileDir) 'Codex1 launch used another profile.'
Finish-Action
Assert-Ui ($script:savedViews.codex1.Version -eq '0.166.0-alpha.5.1' -and $script:savedViews.codex.SelectedId -eq 'ytoo-us-02') 'Codex1 launch overwrote Codex settings or lost its version.'
Click-UiButton $refreshButton
$refreshJobs=$script:jobStarts
Assert-Ui (($script:calls|Select-Object -Last 1).Api -eq 'Catalog') 'Explicit refresh did not request the isolated catalog.'
Finish-Refresh
Assert-Ui ($script:jobStarts -eq $refreshJobs -and -not $script:launchJob) 'Refresh triggered unsolicited detection.'

# Each close stage names Codex1 and preserves only that profile's force receipt.
$script:running.codex1=$true
$tabs.SelectedValue='launch';Finish-State
Assert-Ui ($close.Content -eq '关闭 Codex1' -and $repair.Content -eq '仅检查' -and $repair.IsEnabled) 'Running isolated mode permits repair or displays the ordinary close action.'
Click-UiButton $close;Finish-Maintenance
Assert-Ui ($close.Content -eq '退出 Codex1 后台' -and $window.FindName('PowerDetail').Text.Contains($script:uiInstances[1].ProfileDir)) 'Isolated background exit omitted its name or directory.'
Save-UiRender 'isolated-background-exit' -Height 661
Save-UiRender 'isolated-background-exit-minimum' -Width 504 -Height 521
$picker.SelectedItem=$picker.Items[0]
Assert-Ui ($script:maintenanceForceTargets.Count -eq 0 -and -not $script:maintenanceReportDirectory) 'Switching to Codex retained a Codex1 force receipt.'
Finish-State
Assert-Ui ($close.Content -eq '关闭 Codex' -and $window.FindName('TargetPathText').Text -eq $script:uiInstances[0].ProfileDir) 'Maintenance switch retained the old target identity.'
Assert-Ui ($candidateList.SelectedItem.EnvironmentId -eq 'ytoo-us-02' -and $sourcePicker.SelectedItem.Id -eq 'clash') 'Returning to Codex inherited the Codex1 suite.'
$picker.SelectedItem=$picker.Items[1];Finish-State
Assert-Ui ($script:maintenanceForceTargets.Count -eq 0 -and $close.Content -eq '退出 Codex1 后台') 'Isolated background-only fixture retained a stale receipt.'
$beforeClose=@($script:calls|Where-Object Api -eq 'Close').Count
Click-UiButton $close
$backgroundCalls=@($script:calls|Where-Object Api -eq 'Close'|Select-Object -Skip $beforeClose)
Assert-Ui ($backgroundCalls.Count -eq 2 -and -not $backgroundCalls[0].Force -and $backgroundCalls[1].Force -and $backgroundCalls[0].ProfileDir -eq $script:uiInstances[1].ProfileDir -and $backgroundCalls[1].ProfileDir -eq $script:uiInstances[1].ProfileDir) 'One isolated background-exit click did not use a fresh same-profile receipt.'
$lastClose=$script:calls|Where-Object Api -eq 'Close'|Select-Object -Last 1
Assert-Ui ($lastClose.Force -and $lastClose.ProfileDir -eq $script:uiInstances[1].ProfileDir -and $lastClose.ForceTargets[0].ProfileDir -eq $script:uiInstances[1].ProfileDir) 'Isolated force close used ordinary profile or receipt.'
Finish-Maintenance
Assert-Ui ($repair.IsEnabled -and -not $close.IsEnabled) 'Closed isolated mode did not enable repair.'
$tabs.SelectedValue='repair';Finish-State
$advanced.IsExpanded=$true;Finish-State
$window.FindName('RepairSandboxCheck').IsChecked=$true
Click-UiButton $repair
$lastRepair=$script:calls|Select-Object -Last 1
Assert-Ui ($lastRepair.Api -eq 'Repair' -and $lastRepair.Sandbox -and $lastRepair.ProfileDir -eq $script:uiInstances[1].ProfileDir) 'Isolated repair lost its explicit sandbox option.'
Assert-Ui (-not $lastRepair.BuildAdapter) 'Default Codex1 repair opted into compiling.'
Finish-Maintenance
Assert-Ui ($window.FindName('MaintenanceStatusText').Text -eq 'Codex1 检查完成，有项目待处理' -and $window.FindName('RepairResultsList').Items.Count -eq 2) 'Partial repair was reported as full success.'
Save-UiRender 'isolated-repair-results' -Height 661
Save-UiRender 'isolated-repair-minimum' -Width 504 -Height 521
$script:repairFailure=$true
Click-UiButton $repair;Finish-Maintenance
Assert-Ui ($window.FindName('MaintenanceStatusText').Text -eq 'Codex1 操作未完成' -and $window.FindName('MaintenanceDetail').Text -match '上次检查结果') 'Failed repair concealed its stale results.'
Save-UiRender 'isolated-repair-error' -Height 661
$script:repairFailure=$false

# Restart closes one profile fully before reusing that profile's selected suite.
$restart=$window.FindName('RestartInstanceButton')
foreach($index in @(0,1)){
    $picker.SelectedItem=$picker.Items[$index];Finish-State
    $target=$script:uiInstances[$index]
    $script:running[$target.Id]=$true;$script:background[$target.Id]=$false
    $tabs.SelectedValue='launch'
    Finish-State
    Assert-Ui ($restart.IsEnabled -and $restart.Content -eq ('重启 '+$target.Name)) 'Restart target or enabled state is incorrect.'
    $suite=$candidateList.SelectedItem.EnvironmentId
    $before=$script:calls.Count
    Click-UiButton $restart
    $preflight=$script:calls|Select-Object -Skip $before|Select-Object -First 1
    Assert-Ui ($preflight.Api -eq 'Preflight' -and $preflight.PrepareRequiredSandbox -and $preflight.ProfileDir -eq $target.ProfileDir -and $preflight.EnvironmentId -eq $suite) 'Restart did not prepare the selected profile and suite before closing it.'
    $sequence=@($script:calls|Select-Object -Skip $before|Where-Object {$_.Api -in @('Close','SuiteStart')})
    Assert-Ui (($sequence.Api -join ',') -eq 'Close,Close,SuiteStart' -and -not $sequence[0].Force -and $sequence[1].Force -and $sequence[2].Basic -and $sequence[2].EnvironmentId -eq $suite -and @($sequence|Where-Object ProfileDir -ne $target.ProfileDir).Count -eq 0) 'Restart did not close the same profile before starting its captured suite.'
    Assert-Ui (-not $restart.IsEnabled -and -not $picker.IsEnabled) 'Restart permitted a conflicting operation.'
    if($target.Id -eq 'codex1'){
        $script:maintenanceJob.ChildJobs[0].Progress=@($preparingRecord,$waitRecord)
        Update-MaintenanceProgress
        Assert-Ui ($window.FindName('PowerDetail').Text -like "*$preparingText" -and $window.FindName('PowerProgressBar').IsIndeterminate) 'Restart did not display automatic sandbox preparation.'
        Save-UiRender 'sandbox-backend-restart-preparation' -Width 504 -Height 521
        $script:maintenanceJob.ChildJobs[0].Progress=@($preparingRecord,$waitRecord,$preparationFinished,$launchProgress)
        Update-MaintenanceProgress
        Assert-Ui ($window.FindName('PowerDetail').Text -like "*$($launchProgress.StatusDescription)") 'Restart retained its preparation banner once launch resumed.'
    }
    Save-UiRender ($target.Id+'-restarting') -Height 661
    Finish-Maintenance
    Assert-Ui ($window.FindName('PowerStatusText').Text -eq ($target.Name+' 已重启') -and $script:running[$target.Id]) 'Restart did not report verified startup.'
    Save-UiRender ($target.Id+'-restarted') -Width 504 -Height 521
}
$script:fixturePendingStart=$true
try{
    Click-UiButton $restart
    $script:maintenanceJob.State='Completed'
    Complete-LauncherJobs
    Assert-Ui ($window.FindName('PowerStatusText').Text -eq 'Codex1 窗口已打开' -and $script:maintenanceInstance.Running -and $script:maintenanceInstance.Status -eq 'initializing' -and $startButton.Visibility -eq 'Collapsed' -and -not $restart.IsEnabled) 'Restart promoted a pending backend to ready or allowed duplicate launch.'
    $jobs=$script:jobStarts
    Invoke-MaintenanceAction -Kind Restart
    Assert-Ui ($script:jobStarts -eq $jobs) 'Calling restart directly bypassed the pending-backend guard.'
}finally{
    $script:fixturePendingStart=$false
    Apply-LauncherRunState ([pscustomobject]@{ProfileDir=$script:activeInstance.ProfileDir;Running=$true;BackgroundOnly=$false;RootCount=1;Status='managed';Signature='fixture-restart-ready';Kind='Success';Title='运行中';Detail='fixture'})
}
Assert-Ui $restart.IsEnabled 'The restart button did not recover after backend readiness.'
$script:fixtureMissingAdapter=$true
$before=$script:calls.Count
Click-UiButton $restart;Finish-Maintenance
Assert-Ui (@($script:calls|Select-Object -Skip $before|Where-Object Api -eq 'Close').Count -eq 0 -and $script:running.codex1 -and $window.FindName('PowerDetail').Text -match '独立沙盒') 'Restart closed a working instance before detecting the missing adapter.'
Assert-Ui ($sandboxRepairLink.Visibility -eq 'Visible' -and $sandboxRepairLink.IsEnabled) 'A blocked restart did not offer recovery.'
Click-UiButton $sandboxRepairLink;Finish-State
Assert-Ui ($sandboxRepairHint.Text -match '仅检查' -and $repair.Content -eq '仅检查' -and -not $window.FindName('RepairSandboxCheck').IsEnabled) 'Recovery guidance did not account for the running instance.'
$tabs.SelectedValue='launch';Finish-State
$script:fixtureMissingAdapter=$false
$script:fixtureCloseRefusal=$true
$before=$script:calls.Count
Click-UiButton $restart;Finish-Maintenance
Assert-Ui (@($script:calls|Select-Object -Skip $before|Where-Object Api -eq 'SuiteStart').Count -eq 0 -and $window.FindName('PowerStatusText').Text -eq 'Codex1 重启未完成') 'A refused close still started another instance.'
Save-UiRender 'restart-close-refused' -Height 661
$script:fixtureCloseRefusal=$false
$script:fixtureFailureProfile=$script:uiInstances[1].ProfileDir
Click-UiButton $restart;Finish-Maintenance
Assert-Ui ($window.FindName('PowerStatusText').Text -eq 'Codex1 重启未完成' -and $window.FindName('PowerDetail').Text -match '本实例启动失败' -and -not $restart.IsEnabled) 'A failed restart was reported as successful or kept stale enabled actions.'
Save-UiRender 'restart-start-failed' -Width 504 -Height 521
$script:fixtureFailureProfile=$null
$tabs.SelectedValue='launch'
Invoke-LauncherAction -Launch:$true;Finish-Action
$tabs.SelectedValue='launch';Finish-State
Assert-Ui ($window.FindName('PowerFeedbackPanel').Visibility -eq 'Collapsed' -and $restart.IsEnabled -and -not $script:maintenanceForceTargets.Count) 'Starting again retained a stale close/restart result or force receipt.'
$tabs.SelectedValue='launch'
Reset-LauncherRunState
$stateProfile=$script:activeInstance.ProfileDir
Apply-LauncherRunState ([pscustomobject]@{ProfileDir=$stateProfile;Running=$true;RootCount=2;Status='duplicate';Signature='fixture-duplicate';Kind='Error';Title='发现重复实例 · Codex1（2 个）';Detail='两个进程使用不同线路，请关闭后重新启动。'})
Assert-Ui ($statusText.Text -like '已启动*' -and $window.FindName('InstanceStateText').Text -eq '发现重复实例 · Codex1（2 个）') 'Duplicate detection kept a previous successful launch message.'
Save-UiRender 'duplicate-runtime' -Height 661
Save-UiRender 'duplicate-runtime-minimum' -Width 504 -Height 521
Apply-LauncherRunState ([pscustomobject]@{ProfileDir=$script:uiInstances[0].ProfileDir;Status='managed';Signature='other-profile';Kind='Success';Title='wrong instance';Detail=''})
Assert-Ui ($window.FindName('InstanceStateText').Text -eq '发现重复实例 · Codex1（2 个）') 'An asynchronous response from another profile replaced the active status.'
Apply-LauncherRunState ([pscustomobject]@{ProfileDir=$stateProfile;Running=$true;RootCount=1;Status='system';Signature='fixture-system';Kind='Neutral';Title='运行中 · Codex1 · 系统代理';Detail='当前窗口未使用助手的独立线路。'})
Assert-Ui ($window.FindName('InstanceStateText').Text -eq '运行中 · Codex1 · 系统代理') 'An unmanaged window was described using the saved suite.'
Save-UiRender 'system-runtime' -Height 661
# Exercise real asynchronous failures and recovery with an unchanged process signature.
$script:runStateWindow=$window
$script:runStateTimer=New-Object Windows.Threading.DispatcherTimer
$coldState=[Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
$coldState.ImportPSModule(@('Microsoft.PowerShell.Management'))
$fixtureStateRunspace=[RunspaceFactory]::CreateRunspace($coldState)
$fixtureStateRunspace.Open()
$script:runStateRunspace=$fixtureStateRunspace
$script:runStatePowerShell=[PowerShell]::Create()
$script:runStatePowerShell.Runspace=$fixtureStateRunspace
function Complete-FixtureRunState([scriptblock]$Body) {
    $script:runStatePowerShell.Commands.Clear()
    $script:runStatePowerShell.Streams.Error.Clear()
    $null=$script:runStatePowerShell.AddScript($Body).AddArgument($stateProfile)
    $script:runStateReadGeneration=$script:runStateGeneration
    $script:runStateNextRead=[DateTime]::UtcNow.AddSeconds(5)
    $script:runStateHandle=$script:runStatePowerShell.BeginInvoke()
    Assert-Ui ($script:runStateHandle.AsyncWaitHandle.WaitOne(5000)) 'The state fixture did not finish.'
    Update-LauncherRunState
    Assert-Ui (-not $script:runStateHandle) 'A completed state read retained its asynchronous handle.'
}
$healthyRead={param($ProfileDir) [pscustomobject]@{ProfileDir=$ProfileDir;Status='system';Signature='fixture-system';Kind='Neutral';Title='运行中 · Codex1 · 系统代理';Detail='当前窗口未使用助手的独立线路。';InstalledVersion='0.166.0-alpha.6'}}
$activeStateWindow=[pscustomobject]@{IsActive=$true;IsVisible=$true;Window=$window}
$activeStateWindow|Add-Member -MemberType ScriptMethod -Name FindName -Value {param($Name) $this.Window.FindName($Name)}
$activeStateWindow|Add-Member -MemberType ScriptMethod -Name FindResource -Value {param($Name) $this.Window.FindResource($Name)}
try {
    # A fresh desktop worker must load its utility functions without module auto-loading.
    $script:runStateProjectRoot=[IO.Path]::GetFullPath((Join-Path $OutputDir 'state-reader'))
    [void][IO.Directory]::CreateDirectory($script:runStateProjectRoot)
    [IO.File]::WriteAllText((Join-Path $script:runStateProjectRoot 'hash-input.txt'),'abc',[Text.UTF8Encoding]::new($false))
    $reader=@'
function Get-CodexAssistantRunState {
    param($ProfileDir,$InstanceName)
    $hash=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'hash-input.txt') -Algorithm SHA256).Hash
    if($hash -ne 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'){throw 'The route hash was not read correctly.'}
    [pscustomobject]@{ProfileDir=$ProfileDir;Status='managed';Signature='fixture-cold-read';Kind='Success';Title='fixture hash ready';Detail=''}
}
function Get-CodexInstalledVersion {[pscustomobject]@{Version='fixture-version'}}
'@
    [IO.File]::WriteAllText((Join-Path $script:runStateProjectRoot 'launcher-core.ps1'),$reader,[Text.UTF8Encoding]::new($true))
    $utilityLoaded=@($script:runStatePowerShell.AddScript({
        $script:PSModuleAutoLoadingPreference='None'
        [bool](Get-Command Get-FileHash -ErrorAction SilentlyContinue)
    }).Invoke())
    Assert-Ui ($utilityLoaded.Count -eq 1 -and -not $utilityLoaded[0]) 'The worker already had utility functions loaded.'
    $script:runStateWindow=$activeStateWindow
    $script:runStateOnLaunch=$true
    $script:runStateNextRead=[datetime]::MinValue
    Update-LauncherRunState
    Assert-Ui ($script:runStateTimer.IsEnabled -and $script:runStateTimer.Interval.TotalMilliseconds -eq 400) 'The launch page did not poll its active status read.'
    Assert-Ui ($script:runStateHandle.AsyncWaitHandle.WaitOne(5000)) 'The cold state reader did not finish.'
    Update-LauncherRunState
    Assert-Ui ($window.FindName('InstanceStateText').Text -eq 'fixture hash ready' -and $versionText.Text -eq 'Codex fixture-version · 当前安装') 'The desktop worker could not read a route hash without module auto-loading.'
    Complete-FixtureRunState {throw 'Temporary state read failure.'}
    Assert-Ui ($window.FindName('InstanceStateText').Text -eq '运行状态读取失败') 'A state read failure was concealed.'
    Save-UiRender 'state-read-failed-minimum' -Width 504 -Height 521
    Complete-FixtureRunState $healthyRead
    Assert-Ui ($window.FindName('InstanceStateText').Text -eq '运行中 · Codex1 · 系统代理') 'A recovered read kept the error because its process signature was unchanged.'
    Assert-Ui ($versionText.Text -eq 'Codex 0.166.0-alpha.6 · 当前安装') 'Recovery did not update the installed version.'
    Complete-FixtureRunState {Write-Error 'State stream failed.' -ErrorAction Continue}
    Assert-Ui ($window.FindName('InstanceStateText').Text -eq '运行状态读取失败') 'An empty failed state stream was concealed.'
    Complete-FixtureRunState $healthyRead
    Assert-Ui ($window.FindName('InstanceStateText').Text -eq '运行中 · Codex1 · 系统代理') 'A non-terminating error remained after recovery.'
    Reset-LauncherRunState
    Complete-FixtureRunState {throw 'Initial state read failure.'}
    Complete-FixtureRunState {param($ProfileDir) [pscustomobject]@{ProfileDir=$ProfileDir;Status='stopped';Signature='stopped';Kind='Neutral';Title='Codex1 已关闭';Detail=$ProfileDir}}
    Assert-Ui ($window.FindName('InstanceStateText').Text -eq 'Codex1 已关闭') 'An initial failure remained when the recovered instance was stopped.'
    Complete-FixtureRunState $healthyRead
    Save-UiRender 'state-read-recovered' -Height 661
    $generation=$script:runStateGeneration
    Click-UiButton $refreshButton
    Assert-Ui ($script:runStateGeneration -gt $generation) 'Refresh did not invalidate the current runtime status.'
    Finish-Refresh
    Complete-FixtureRunState $healthyRead
} finally {
    $script:runStatePowerShell.Dispose()
    $script:runStatePowerShell=$null
    $fixtureStateRunspace.Dispose()
}
# Invalidating a read must leave the UI free and discard its eventual stale result.
$script:runStateHandle=[pscustomobject]@{IsCompleted=$true}
$script:runStatePowerShell=[pscustomobject]@{HadErrors=$false}
$script:runStatePowerShell|Add-Member -MemberType ScriptMethod -Name Stop -Value {throw 'Reset blocked on the old query.'}
$script:runStatePowerShell|Add-Member -MemberType ScriptMethod -Name EndInvoke -Value {param($handle) [pscustomobject]@{ProfileDir=$script:activeInstance.ProfileDir;Status='stopped';Signature='stale-read';Title='stale read';Detail='';Kind='Neutral'}}
$script:runStatePowerShell|Add-Member -MemberType ScriptMethod -Name Dispose -Value {}
$script:runStateReadGeneration=$script:runStateGeneration
Reset-LauncherRunState
Assert-Ui ([bool]$script:runStateHandle) 'Switching synchronously stopped the previous query.'
$script:runStateWindow=[pscustomobject]@{IsActive=$false;IsVisible=$true}
Update-LauncherRunState
Assert-Ui (-not $script:runStateHandle -and -not $script:runStatePowerShell -and -not $script:runStateRunspace -and -not $script:runStateTimer.IsEnabled -and $window.FindName('InstanceStateText').Text -eq '运行中 · Codex1 · 系统代理') 'An inactive launch page retained a worker, polling or an invalidated read.'
$script:runStateWindow=[pscustomobject]@{IsActive=$true;IsVisible=$false}
Update-LauncherRunState
Assert-Ui (-not $script:runStateTimer.IsEnabled -and -not $script:runStateHandle) 'Opening the tray menu restarted polling in a hidden window.'
# A failure in an inactive profile leaves the other launch and its UI intact.
$picker.SelectedItem=$picker.Items[0]
$script:fixtureFailureProfile=$script:uiInstances[0].ProfileDir
Invoke-LauncherAction -Launch:$true
$failedTask=$script:launcherTasks.codex
$picker.SelectedItem=$picker.Items[1]
Invoke-LauncherAction -Launch:$true
$failedTask.LaunchJob.State='Completed';Complete-LauncherJobs
Assert-Ui ($script:launchJob -and $failedTask.PendingAction.ExitCode -eq 1 -and $statusText.Text -match 'Codex1') 'An inactive failure stopped or replaced the other launch.'
Finish-Action
$picker.SelectedItem=$picker.Items[0]
Assert-Ui ($statusText.Text -eq '操作失败' -and $statusDetail.Text -eq '本实例启动失败。' -and $startButton.IsEnabled) 'Returning to the failed profile lost its error or retry action.'
$script:fixtureFailureProfile=$null
$picker.SelectedItem=$picker.Items[1]

# Failed selection on another page keeps the current target and reveals the explanation.
$tabs.SelectedValue='repair';Finish-State
$script:fixtureSelectionBusy=$true
$picker.SelectedItem=$picker.Items[0]
Assert-Ui ($script:activeInstance.Id -eq 'codex1' -and $picker.SelectedItem.Id -eq 'codex1') 'A rejected selection changed the current instance.'
Assert-Ui ($tabs.SelectedValue -eq 'launch' -and $statusText.Text -eq '实例切换未完成' -and $statusDetail.Text -match '实例登记') 'The selection failure remained hidden on the launch page.'
Save-UiRender 'instance-selection-busy' -Height 661
$window.Content.Measure((New-Object Windows.Size(504,521)))
$window.Content.Arrange((New-Object Windows.Rect(0,0,504,521)))
$window.Content.UpdateLayout()
$tabs.SelectedValue='repair';Finish-State
$picker.SelectedItem=$picker.Items[0]
Save-UiRender 'instance-selection-busy-minimum' -Width 504 -Height 521
$feedback=$window.FindName('StatusPanel');$viewport=$window.FindName('ContentScroll')
$feedbackTop=$feedback.TranslatePoint((New-Object Windows.Point(0,0)),$viewport).Y
Assert-Ui ($feedbackTop -ge 0 -and $feedbackTop+$feedback.ActualHeight -le $viewport.ActualHeight+1) 'The selection error was below the minimum-window viewport.'
$script:fixtureSelectionBusy=$false
$picker.SelectedItem=$picker.Items[0]
Assert-Ui ($script:activeInstance.Id -eq 'codex') 'Instance selection did not recover after contention.'
$picker.SelectedItem=$picker.Items[1]

# Exercise the real PowerShell job streams without touching either user profile.
$tabs.SelectedValue='repair';Finish-State
$realStart=Get-Command Start-Job -CommandType Cmdlet
$realStop=Get-Command Stop-Job -CommandType Cmdlet
$realRemove=Get-Command Remove-Job -CommandType Cmdlet
$streamJob=& $realStart -ScriptBlock {
    param($Root)
    . (Join-Path $Root 'repair\core.ps1')
    $script:RepairResults=New-Object 'System.Collections.Generic.List[object]'
    Write-Codex1RepairProgress 3 '模拟后台流日志检查'
    Add-RepairResult '后台日志' ok '真实任务流已传入内嵌日志。'
    Start-Sleep -Seconds 3
} -ArgumentList $PSScriptRoot
try{
    $script:maintenanceJob=$streamJob;$script:maintenanceAction='Repair'
    $script:maintenanceInformationCount=0;$script:maintenanceProgressSignature=''
    $window.FindName('RepairLogBox').Clear()
    Set-MaintenanceFeedback -Title '正在验证后台日志显示' -Detail ''
    $streamDeadline=[datetime]::UtcNow.AddSeconds(15)
    do{
        Update-MaintenanceProgress
        if($window.FindName('RepairLogBox').Text -match '真实任务流已传入'){break}
        Start-Sleep -Milliseconds 50
    }while([datetime]::UtcNow -lt $streamDeadline -and $streamJob.State -eq 'Running')
    Assert-Ui ($streamJob.State -eq 'Running' -and $window.FindName('RepairLogBox').Text -match '步骤 3/14' -and $window.FindName('RepairLogBox').Text -match '\[正常\] 后台日志' -and $window.FindName('RepairProgressBar').Value -gt 0) 'Real job progress or information did not reach the UI before completion.'
    $repairLog.IsExpanded=$true
    Save-UiRender 'repair-real-job-stream' -Height 661
    $tabs.SelectedValue='launch'
    $tabs.SelectedValue='repair'
    Assert-Ui ($window.FindName('RepairLogBox').Text -match '真实任务流已传入') 'Switching tabs cleared the active repair log.'
}finally{
    $script:maintenanceJob=$null;$script:maintenanceAction=$null
    & $realStop -Job $streamJob -ErrorAction SilentlyContinue
    & $realRemove -Job $streamJob -Force -ErrorAction SilentlyContinue
}
$modelState=Get-ModelTraceUiState
$modelState.Loaded=$true;$modelState.Process=[pscustomobject]@{}
$window.FindName('WorkspaceTabs').SelectedValue='model'
Show-ModelTraceUiState;Update-LauncherControls
Assert-Ui (-not $refreshButton.IsEnabled) 'Generic launcher updates re-enabled refresh during a model read.'
$modelState.Process=$null
Show-ModelTraceUiState
Assert-Ui $refreshButton.IsEnabled 'Model completion did not restore refresh.'
$window.FindName('WorkspaceTabs').SelectedValue='launch'
Assert-Ui $refreshButton.IsEnabled 'Leaving the model page kept refresh disabled.'
$script:jobTimer.Stop();$window.Close()
$jobs=$script:jobStarts
. ($ast.GetScriptBlock())
Assert-Ui ($script:jobStarts -eq $jobs -and $script:activeInstance.Id -eq 'codex1' -and $versionText.Text -match '0.166.0-alpha.5.1') 'Reopen scanned or lost the cached isolated version.'
$window.Close()
$explicitJobs=$script:jobStarts
. ($ast.GetScriptBlock()) -StartOnLaunch
$window.Opacity=0;$window.ShowActivated=$false;$window.ShowInTaskbar=$false
$window.Show();$window.Dispatcher.Invoke([Action]{},[Windows.Threading.DispatcherPriority]::ApplicationIdle);$window.Hide()
Assert-Ui ($script:jobStarts -eq $explicitJobs+1 -and $script:activeAction.Basic -and ($script:calls|Select-Object -Last 1).Api -eq 'SuiteStart' -and ($script:calls|Select-Object -Last 1).ProfileDir -eq $script:uiInstances[1].ProfileDir) 'Explicit StartOnLaunch did not use the saved isolated target.'
Finish-Action
# Exercise native keyboard selection through the shared ComboBox template.
$sourcePicker=$window.FindName('SourcePicker')
$sourcePicker.SelectedIndex=0
$sourcePicker.ApplyTemplate()|Out-Null
$popup=$sourcePicker.Template.FindName('PART_Popup',$sourcePicker)
$popup.Child.Opacity=0
$inputSource=[Windows.PresentationSource]::FromVisual($window)
foreach($key in @([Windows.Input.Key]::Down,[Windows.Input.Key]::F4,[Windows.Input.Key]::Escape)){
    $keyEvent=New-Object Windows.Input.KeyEventArgs([Windows.Input.Keyboard]::PrimaryDevice,$inputSource,0,$key)
    $keyEvent.RoutedEvent=[Windows.Input.Keyboard]::KeyDownEvent
    $sourcePicker.RaiseEvent($keyEvent)
    if($key -eq [Windows.Input.Key]::Down){Assert-Ui ($sourcePicker.SelectedIndex -eq 1) 'Keyboard route selection failed.'}
    if($key -eq [Windows.Input.Key]::F4){Assert-Ui ($sourcePicker.IsDropDownOpen) 'Keyboard cannot open the route menu.'}
    if($key -eq [Windows.Input.Key]::Escape){Assert-Ui (-not $sourcePicker.IsDropDownOpen) 'Escape cannot close the route menu.'}
}
$script:fixturePendingStart=$true
try {
    Invoke-LauncherAction -Launch:$true
    Finish-Action
    Assert-Ui ($statusText.Text -like '已打开窗口 · Codex1*' -and $window.FindName('InstanceStateText').Text -eq '后台初始化中 · Codex1' -and $startButton.Visibility -eq 'Collapsed') 'A pending launch was shown as ready or allowed another startup.'
    $jobsBeforePendingRetry=$script:jobStarts
    Invoke-LauncherAction -Launch:$true
    Assert-Ui ($script:jobStarts -eq $jobsBeforePendingRetry) 'A pending launch accepted a second start request.'
    Set-LauncherRunStateReadFailure
    Assert-Ui ($startButton.Visibility -eq 'Collapsed') 'A transient state failure exposed startup while the backend was initializing.'
    $pendingPicker=$window.FindName('InstancePicker')
    $pendingPicker.SelectedItem=$pendingPicker.Items[0]
    $pendingPicker.SelectedItem=$pendingPicker.Items[1]
    Assert-Ui ($window.FindName('InstanceStateText').Text -eq '后台初始化中 · Codex1' -and $startButton.Visibility -eq 'Collapsed') 'Switching instances forgot the pending backend.'
    Apply-LauncherRunState ([pscustomobject]@{
        ProfileDir=$script:activeInstance.ProfileDir;Running=$true;BackgroundOnly=$false;RootCount=1
        Status='managed';Signature='fixture-start-ready';Kind='Success';Title='运行中 · Codex1';Detail='后台已就绪。'
    })
    Assert-Ui (-not (Get-LauncherTaskState).BackendPending -and $window.FindName('InstanceStateText').Text -eq '运行中 · Codex1') 'A ready backend was still shown as initializing.'
} finally { $script:fixturePendingStart=$false }
$script:fixtureNewInstance=[pscustomobject]@{
    Id='codex-qa';Name=('自测账号'*8);ProfileDir=(Join-Path $OutputDir '用户资料\账号 三');Kind='isolated'
}
function Get-CodexAssistantInstanceDefaults {
    [pscustomobject]@{Name=$script:fixtureNewInstance.Name;ProfileDir=$script:fixtureNewInstance.ProfileDir}
}
function New-CodexAssistantInstance($Name,$ProfileDir,[switch]$NoWait) {
    Assert-Ui ($Name -ceq $script:fixtureNewInstance.Name -and $ProfileDir -ceq $script:fixtureNewInstance.ProfileDir -and $NoWait) 'Create did not use the submitted values and immediate lock request.'
    $script:uiInstances+=@($script:fixtureNewInstance)
    $script:savedViews[$script:fixtureNewInstance.Id]=[pscustomobject]@{
        Candidates=(Copy-FixtureCandidates);SelectedId='365vpn-us';Source='365vpn';ClashId=$null;RegionId='365vpn-us';Version=''
    }
    $script:uiSelectedId=$script:fixtureNewInstance.Id
    $script:fixtureNewInstance
}
function Get-CodexAssistantCockpitAccounts {
    [pscustomobject]@{Id='test-one';Label='fi***e@ex***e.test · PRO'}
    [pscustomobject]@{Id='test-two';Label='se***d@ex***e.test · FREE'}
}
function Set-CodexAssistantCockpitAccount($InstanceId,$ExpectedProfile,$AccountId) {
    Assert-Ui ($InstanceId -ceq $script:fixtureNewInstance.Id -and $ExpectedProfile -ceq $script:fixtureNewInstance.ProfileDir -and $AccountId -ceq 'test-two') 'The selected account or target was not passed to the worker.'
    $script:fixtureAccountApplied=$true
}
$script:originalInstanceDialog = ${function:New-LauncherInstanceDialog}
function New-LauncherInstanceDialog([string]$View) {
    Assert-Ui ($View -eq 'new-instance') 'Account selection opened a modal dialog.'
    $popup = & $script:originalInstanceDialog -View $View
    $popup.Opacity=0
    $popup.ShowActivated=$false
    $popup.Add_ContentRendered({param($sender,$event) Click-UiButton ($sender.FindName('CreateInstanceButton'))})
    $popup
}
Click-UiButton ($window.FindName('NewInstanceButton'))
Assert-Ui ($pendingPicker.Items.Count -eq 3 -and $script:activeInstance.Id -eq $script:fixtureNewInstance.Id -and $startButton.Content -eq '启动实例') 'Create did not select the third instance.'
$window.Width=520
$window.Height=560
$window.Show()
$window.Dispatcher.Invoke([Action]{},[Windows.Threading.DispatcherPriority]::ApplicationIdle)
$window.Hide()
Save-UiRender 'custom-instance-minimum' -Width 504 -Height 521
Refresh-LauncherCockpitAccountPicker
$accounts = $window.FindName('CockpitAccountPicker')
$apply = $window.FindName('ApplyCockpitAccountButton')
Assert-Ui ($accounts.Items.Count -eq 3 -and $accounts.SelectedIndex -eq 0 -and -not $apply.IsEnabled) 'Loading the list changed the current account.'
$accounts.SelectedIndex = 2
Assert-Ui ($apply.IsEnabled -and -not $script:fixtureAccountApplied) 'The picker applied an account without an explicit action.'
Save-UiRender 'custom-instance-cockpit-account' -Width 504 -Height 521
Click-UiButton $apply
Assert-Ui ($script:fixtureAccountApplied -and -not $pendingPicker.IsEnabled -and -not $startButton.IsEnabled) 'The account task did not lock the active target.'
$script:cockpitAccountJob.State = 'Completed'
Complete-LauncherCockpitAccountJob
Complete-LauncherJobs
Assert-Ui ($statusText.Text -match '^账号已应用' -and $pendingPicker.IsEnabled) 'Account completion was not shown for the selected instance.'
$pendingPicker.SelectedItem=$pendingPicker.Items[0]
Assert-Ui ($script:activeInstance.Id -eq 'codex' -and $accounts.SelectedIndex -eq 0 -and -not $apply.IsEnabled) 'Account selection carried into a different instance.'
$script:jobTimer.Stop();$window.Close()
$textPath=Join-Path $OutputDir 'launcher-ui-text.txt'
[IO.File]::WriteAllLines($textPath,@($script:surfaceText|Sort-Object),(New-Object Text.UTF8Encoding($false)))
[pscustomobject]@{Status='passed';JobCallsSimulated=$script:jobStarts;Renders=$script:renders.ToArray();TextExport=$textPath}|ConvertTo-Json -Depth 4
