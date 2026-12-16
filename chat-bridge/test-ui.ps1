param([string]$OutputDir)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
$project=Split-Path -Parent $PSScriptRoot
$output=Join-Path $project '.runtime\chat-bridge\validation\ui'
if($OutputDir){$output=$OutputDir}
$output=[IO.Path]::GetFullPath($output)
[void][IO.Directory]::CreateDirectory($output)
$fixture=Join-Path $output ('fixture-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
. (Join-Path $project 'ui\workspace.ps1')
$window=New-LauncherWorkspaceWindow
Initialize-LauncherWorkspace -Window $window
. (Join-Path $PSScriptRoot 'ui.ps1')
$script:checks=0
function Assert-ChatUi([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
function All-Visuals([Windows.DependencyObject]$Node){
    Write-Output -NoEnumerate $Node
    for($i=0;$i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Node);$i++){
        All-Visuals ([Windows.Media.VisualTreeHelper]::GetChild($Node,$i))
    }
}
function Save-ChatRender([string]$Name,[int]$Width,[int]$Height){
    $root=$window.Content
    $root.Measure((New-Object Windows.Size($Width,$Height)))
    $root.Arrange((New-Object Windows.Rect(0,0,$Width,$Height)))
    $root.UpdateLayout()
    $bitmap=New-Object Windows.Media.Imaging.RenderTargetBitmap($Width,$Height,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($root)
    $encoder=New-Object Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $path=Join-Path $output ($Name+'.png')
    $stream=[IO.File]::Create($path)
    try{$encoder.Save($stream)}finally{$stream.Dispose()}
    $texts=@(All-Visuals $root | Where-Object {$_ -is [Windows.Controls.TextBlock] -or $_ -is [Windows.Controls.TextBox]} | ForEach-Object {$_.Text} | Where-Object {$_})
    [IO.File]::WriteAllLines((Join-Path $output ($Name+'.txt')),$texts,(New-Object Text.UTF8Encoding($false)))
    foreach($name in @('ChatStartButton','ChatStopButton','ChatCheckButton')){
        $button=$window.FindName($name)
        $point=$button.TranslatePoint((New-Object Windows.Point(0,0)),$root)
        Assert-ChatUi ($point.X -ge 0 -and $point.X+$button.ActualWidth -le $Width+1) "Action clipped at $Name."
    }
}
try{
    $actionImplementation=${function:Invoke-ChatBridgeUiAction}
    function Invoke-ChatBridgeUiAction {param([string]$Action);$script:initialBridgeAction=$Action}
    Initialize-LauncherChatBridge -Window $window -StateDirectory $fixture
    Assert-ChatUi (-not $script:initialBridgeAction -and -not $window.FindName('ChatTunnelSettings').IsExpanded) 'Opening the assistant ran a bridge command or exposed tunnel settings.'
    Assert-ChatUi (-not $script:chatBridgeTimer.IsEnabled) 'Chat bridge started polling while hidden and idle.'
    Set-Item -Path Function:Invoke-ChatBridgeUiAction -Value $actionImplementation
    $script:chatBridgeTimer.Stop()
    $window.FindName('WorkspaceTabs').SelectedValue='chat'
    $window.FindName('VersionText').Text='Codex 0.166.0-alpha.5.1'
    $window.FindName('InstancePicker').ItemsSource=@([pscustomobject]@{Name='Codex';ModeLabel='默认资料 · .codex'},[pscustomobject]@{Name='Codex1';ModeLabel='独立资料 · .codex1'})
    $window.FindName('InstancePicker').SelectedIndex=1
    $window.FindName('TargetNameText').Text='当前目标：Codex1 · 独立资料 · .codex1'
    $window.FindName('TargetPathText').Text='C:\Users\Administrator\.codex1'
    Assert-ChatUi ($window.FindName('ChatApiKey') -is [Windows.Controls.PasswordBox]) 'The API key input exposes plain text.'
    Assert-ChatUi ([Windows.Automation.AutomationProperties]::GetName($window.FindName('ChatApiKey')) -eq '官方隧道运行密钥') 'Missing key accessible name.'
    Assert-ChatUi ($window.FindName('ChatProjectPath').IsReadOnly) 'Project target can be changed accidentally.'
    $state=[pscustomobject]@{phase='local_ready';running=$true;local_ready=$true;tunnel_ready=$false;error='';tunnel_configured=$false;tunnel_id='';chat_verified=$false}
    Set-ChatBridgeView $state
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -eq '本地已就绪，等待账号连接') 'Local readiness is reported as end-to-end success.'
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Foreground -eq $window.FindResource('AccentBrush')) 'Partial readiness is colored as success.'
    Assert-ChatUi (-not $window.FindName('ChatStartButton').IsEnabled -and $window.FindName('ChatStopButton').IsEnabled) 'Wrong runtime actions.'
    Save-ChatRender 'chat-default' 984 661
    Save-ChatRender 'chat-minimum' 504 520
    $window.FindName('ChatTunnelSettings').IsExpanded=$true
    $window.FindName('ChatBridgeScroll').ScrollToEnd()
    Save-ChatRender 'chat-settings-minimum' 504 520
    $window.FindName('ChatBridgeScroll').ScrollToHome()
    $window.FindName('ChatTunnelSettings').IsExpanded=$false
    $state.tunnel_ready=$true;$state.tunnel_configured=$true;$state.tunnel_id='tunnel_fixture01234567'
    Set-ChatBridgeView $state
    Assert-ChatUi ($window.FindName('ChatTunnelId').Text -eq $state.tunnel_id) 'The saved tunnel was not loaded.'
    $window.FindName('ChatTunnelId').Text='tunnel_unsaved_fixture'
    $window.FindName('ChatApiKey').Password='fixture-unsaved-key'
    Set-ChatBridgeView $state
    Assert-ChatUi ($window.FindName('ChatTunnelId').Text -eq 'tunnel_unsaved_fixture') 'Polling overwrote the unsaved tunnel after the input lost focus.'
    Assert-ChatUi ($window.FindName('ChatApiKey').Password -eq 'fixture-unsaved-key') 'Polling erased the unsaved key.'
    $window.FindName('ChatTunnelId').Text=$state.tunnel_id
    $window.FindName('ChatApiKey').Clear()
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -match '等待 ChatGPT 调用') 'Tunnel polling is reported as a successful ChatGPT call.'
    Save-ChatRender 'chat-tunnel-ready' 984 661
    $state.chat_verified=$true
    Set-ChatBridgeView $state
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -eq 'ChatGPT 已连通本地项目') 'Verified ChatGPT file access remains pending.'
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Foreground -eq $window.FindResource('SuccessBrush')) 'Verified access has no success state.'
    Save-ChatRender 'chat-verified' 984 661
    $state.error='tunnel_control_plane_unreachable'
    Set-ChatBridgeView $state
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -eq 'ChatGPT 已连通本地项目') 'A stale failure overrode a live connected tunnel.'
    $state.error=''
    $state.chat_verified=$false;$state.tunnel_ready=$false;$state.phase='tunnel_reconnecting'
    $state|Add-Member -NotePropertyName tunnel_proxy_owned -NotePropertyValue $true
    Set-ChatBridgeView $state
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -eq '正在恢复官方隧道') 'Network retry asks the user to enter credentials again.'
    Save-ChatRender 'chat-reconnecting' 984 661
    $ready=[ordered]@{pid=$PID;created=((Get-Process -Id $PID).StartTime.ToUniversalTime()-[datetime]'1970-01-01').TotalSeconds;phase='tunnel_ready';running=$true;local_ready=$true;tunnel_ready=$true;error=''}
    [IO.File]::WriteAllText((Join-Path $fixture 'status.json'),'{"pid":2147483647,"created":0}')
    Refresh-ChatBridgeUi
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -eq '接入状态读取失败' -and $window.FindName('ChatLocalState').Text -match '未确认') 'Incomplete status was reported as a stopped service.'
    Save-ChatRender 'chat-state-unreadable' 504 520
    $ready|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $fixture 'status.json') -Encoding UTF8
    Refresh-ChatBridgeUi
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -eq '隧道已连接，等待 ChatGPT 调用') 'A later valid status did not clear the read failure.'
    $script:chatBridgeJob=Start-Job -ScriptBlock {[pscustomobject]@{error='临时网络故障';phase='tunnel_failed';running=$true;local_ready=$true;tunnel_ready=$false}}
    $null=Wait-Job -Job $script:chatBridgeJob -Timeout 10
    # Startup recovery must finish even while another page is selected.
    $window.FindName('ChatTunnelId').Text='fixture-draft'
    $window.FindName('ChatApiKey').Password='fixture-draft-key'
    $window.FindName('WorkspaceTabs').SelectedValue='launch'
    $script:chatBridgeTimer.Start()
    $deadline=[datetime]::UtcNow.AddSeconds(3)
    while($script:chatBridgeJob -and [datetime]::UtcNow -lt $deadline){
        $window.Dispatcher.Invoke([Action]{},[Windows.Threading.DispatcherPriority]::Background)
        Start-Sleep -Milliseconds 20
    }
    Assert-ChatUi (-not $script:chatBridgeJob) 'Background recovery blocks closing the assistant until the Chat tab is opened.'
    Assert-ChatUi (-not $script:chatBridgeTimer.IsEnabled) 'Hidden Chat polling kept running after the job completed.'
    $window.FindName('WorkspaceTabs').SelectedValue='chat'
    Assert-ChatUi ($window.FindName('ChatTunnelId').Text -eq 'fixture-draft' -and $window.FindName('ChatApiKey').Password -eq 'fixture-draft-key') 'Navigation discarded the connection draft.'
    Assert-ChatUi (-not $script:chatBridgeUiError) 'A recovered service error remained pinned in the UI.'
    Assert-ChatUi ($window.FindName('ChatBridgeStatus').Text -eq '隧道已连接，等待 ChatGPT 调用') 'Live recovery did not replace the old failure.'
    $script:chatBridgeUiError='请填写具有 Tunnels Read 和 Use 权限的运行密钥。'
    Refresh-ChatBridgeUi
    Refresh-ChatBridgeUi
    Assert-ChatUi ($window.FindName('ChatBridgeDetail').Text -eq $script:chatBridgeUiError) 'An input error disappears before the user can read it.'
    Save-ChatRender 'chat-error' 984 661
    # Exercise process transport and dispatcher responsiveness without live services.
    $workerRoot=Join-Path $fixture 'worker'
    [void][IO.Directory]::CreateDirectory((Join-Path $workerRoot 'chat-bridge'))
    [IO.File]::WriteAllText((Join-Path $workerRoot 'launcher-core.ps1'),'# Isolated UI worker fixture.')
    [IO.File]::WriteAllText((Join-Path $workerRoot 'chat-bridge\core.ps1'),@'
function Invoke-ChatBridgeCommand {
    param([string]$Action,[string]$InputJson)
    if($Action -eq 'save-tunnel'){
        Start-Sleep -Milliseconds 1200
        $payload=$InputJson|ConvertFrom-Json
        if($payload.api_key -cne 'fixture-process-key'){throw 'Fixture credential transport failed.'}
        @{tunnel_id=$payload.tunnel_id}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tunnel.json') -Encoding UTF8
        return [pscustomobject]@{saved=$true}
    }
    if($Action -ne 'start'){throw 'Unexpected fixture action.'}
    [pscustomobject]@{running=$true;local_ready=$true;tunnel_ready=$true}
}
'@,(New-Object Text.UTF8Encoding($false)))
    $actualRoot=$script:chatBridgeProjectRoot
    $script:chatBridgeProjectRoot=$workerRoot
    $window.FindName('ChatTunnelId').Text='tunnel_process_fixture'
    $window.FindName('ChatApiKey').Password='fixture-process-key'
    try{
        $window.FindName('ChatConnectButton').RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))
        Assert-ChatUi ($window.FindName('ChatBridgeDetail').Text -eq '' -and $window.FindName('ChatBridgeStatus').Foreground -eq $window.FindResource('AccentBrush')) 'Retry still presents the previous error as the active operation.'
        $script:fixtureDispatcherResponded=$false
        $null=$window.Dispatcher.BeginInvoke([Action]{$script:fixtureDispatcherResponded=$true})
        $window.Dispatcher.Invoke([Action]{},[Windows.Threading.DispatcherPriority]::ApplicationIdle)
        Assert-ChatUi ($script:fixtureDispatcherResponded -and $script:chatBridgeJob) 'The dispatcher could not respond while the real worker saved credentials.'
        $deadline=[datetime]::UtcNow.AddSeconds(15)
        while($script:chatBridgeJob -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50;Refresh-ChatBridgeUi}
        Assert-ChatUi (-not $script:chatBridgeJob -and -not $script:chatBridgeUiError) ('The real connection worker did not finish successfully. '+$script:chatBridgeUiError)
        Assert-ChatUi ($window.FindName('ChatApiKey').Password -eq '' -and $window.FindName('ChatTunnelId').Text -eq 'tunnel_process_fixture') 'The real worker failed to reconcile saved credentials.'
    }finally{
        $script:chatBridgeProjectRoot=$actualRoot
        if($script:chatBridgeJob){Stop-Job $script:chatBridgeJob;Remove-Job $script:chatBridgeJob -Force;$script:chatBridgeJob=$null}
    }
    # Run the real click and worker bodies with an isolated command boundary.
    $script:fixtureBridgeCalls=New-Object 'System.Collections.Generic.List[string]'
    $script:fixtureSaveFailure=$false;$script:fixtureStartFailure=$false
    function Start-Job {
        param([scriptblock]$ScriptBlock,[object[]]$ArgumentList)
        if($script:fixtureBridgeJobStartFailure){throw '测试：无法创建接入后台进程。'}
        [pscustomobject]@{State='Running';Body=$ScriptBlock;Arguments=$ArgumentList;Output=@()}
    }
    function Receive-Job {param($Job);$Job.Output}
    function Remove-Job {param($Job,[switch]$Force)}
    function Write-AssistantErrorEvent {param($ProfileDir,$ErrorText,$Source)}
    function Invoke-ChatBridgeCommand {
        param([string]$Action,[string]$InputJson)
        $script:fixtureBridgeCalls.Add($Action)
        if($Action -eq 'save-tunnel'){
            if($script:fixtureSaveFailure){throw '测试：密钥未保存。'}
            $payload=$InputJson|ConvertFrom-Json
            Assert-ChatUi ($payload.api_key -eq 'fixture-connect-key') 'The worker received the wrong connection draft.'
            @{tunnel_id=$payload.tunnel_id}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $fixture 'tunnel.json') -Encoding UTF8
            return [pscustomobject]@{saved=$true}
        }
        if($Action -eq 'stop'){
            [IO.File]::WriteAllText((Join-Path $fixture 'startup.json'),'{"enabled":false}')
            return (Read-ChatBridgeState -StateDirectory $fixture)
        }
        if($script:fixtureStartFailure){throw '测试：连接暂时不可用。'}
        [pscustomobject]@{running=$true;local_ready=$true;tunnel_ready=$true}
    }
    function Finish-ConnectionFixture {
        $job=$script:chatBridgeJob
        $body=$job.Body.ToString() -replace '(?m)^\s*\. \(Join-Path \$Root ''[^'']+''\)\s*$',''
        Assert-ChatUi ($body -notmatch '\(Join-Path \$Root') 'Fixture retained a live execution path.'
        $arguments=$job.Arguments
        $job.Output=@(& ([scriptblock]::Create($body)) @arguments)
        $job.State='Completed'
        Refresh-ChatBridgeUi
    }
    $window.FindName('ChatTunnelId').Text='tunnel_new_fixture'
    $window.FindName('ChatApiKey').Password='fixture-connect-key'
    $script:fixtureBridgeJobStartFailure=$true
    try{
        $window.FindName('ChatCheckButton').RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))
        Assert-ChatUi (-not $script:chatBridgeJob -and $window.FindName('ChatBridgeDetail').Text -match '无法创建接入后台进程') 'Worker creation failure escaped the connection action.'
        Assert-ChatUi ($window.FindName('ChatCheckButton').IsEnabled -and $window.FindName('ChatConnectButton').IsEnabled -and $window.FindName('ChatBridgeProgress').Visibility -eq 'Collapsed') 'Worker creation failure left the connection controls busy.'
        Assert-ChatUi ($window.FindName('ChatTunnelId').Text -eq 'tunnel_new_fixture' -and $window.FindName('ChatApiKey').Password -eq 'fixture-connect-key') 'Worker creation failure lost the connection draft.'
        Save-ChatRender 'chat-worker-start-failed' 504 520
    }finally{$script:fixtureBridgeJobStartFailure=$false}
    $window.FindName('ChatConnectButton').RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))
    Assert-ChatUi ($script:chatBridgeJob -and $script:fixtureBridgeCalls.Count -eq 0) 'Saving credentials ran synchronously on the UI thread.'
    Assert-ChatUi (-not $window.FindName('ChatTunnelId').IsEnabled -and -not $window.FindName('ChatApiKey').IsEnabled) 'A submitted connection draft can change while saving.'
    $window.FindName('WorkspaceTabs').SelectedValue='launch'
    $window.Close()
    Assert-ChatUi ($window.FindName('WorkspaceTabs').SelectedValue -eq 'chat' -and $window.FindName('ChatBridgeDetail').Text -match '完成后即可关闭') 'A blocked close hid its explanation on another page.'
    Save-ChatRender 'chat-close-pending' 504 520
    Assert-ChatUi ($window.FindName('ChatApiKey').Password -eq 'fixture-connect-key') 'The key was cleared before the save completed.'
    $window.FindName('ChatBridgeScroll').ScrollToHome()
    Save-ChatRender 'chat-saving' 984 661
    Finish-ConnectionFixture
    Assert-ChatUi (($script:fixtureBridgeCalls -join ',') -eq 'save-tunnel,start') 'Connection did not save before starting.'
    Assert-ChatUi ($window.FindName('ChatApiKey').Password -eq '' -and $window.FindName('ChatTunnelId').Text -eq 'tunnel_new_fixture') 'Saved inputs were not reconciled.'
    Assert-ChatUi ($window.FindName('ChatApiKey').IsEnabled -and $window.FindName('ChatConnectButton').IsEnabled) 'Saved inputs remained disabled.'

    $script:fixtureSaveFailure=$true;$script:fixtureBridgeCalls.Clear()
    $window.FindName('ChatTunnelId').Text='tunnel_retry_fixture'
    $window.FindName('ChatApiKey').Password='fixture-connect-key'
    $window.FindName('ChatConnectButton').RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))
    Finish-ConnectionFixture
    Refresh-ChatBridgeUi
    Assert-ChatUi (($script:fixtureBridgeCalls -join ',') -eq 'save-tunnel') 'A failed credential save still started the service.'
    Assert-ChatUi ($window.FindName('ChatApiKey').Password -eq 'fixture-connect-key' -and $window.FindName('ChatTunnelId').Text -eq 'tunnel_retry_fixture') 'Save failure discarded the retry draft.'
    Assert-ChatUi ($window.FindName('ChatBridgeDetail').Text -eq '测试：密钥未保存。') 'Save failure did not remain visible.'

    $script:fixtureSaveFailure=$false;$script:fixtureStartFailure=$true
    $window.FindName('ChatConnectButton').RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))
    Finish-ConnectionFixture
    Assert-ChatUi ($window.FindName('ChatApiKey').Password -eq '' -and $window.FindName('ChatTunnelId').Text -eq 'tunnel_retry_fixture') 'A successful save was lost when connection failed.'
    Assert-ChatUi ($window.FindName('ChatBridgeDetail').Text -eq '测试：连接暂时不可用。') 'Connection failure did not reach the UI.'
    Invoke-ChatBridgeUiAction verify
    $script:chatBridgeJob.State='Failed'
    Refresh-ChatBridgeUi
    Assert-ChatUi ($window.FindName('ChatBridgeDetail').Text -eq '接入后台未返回结果，请重试。') 'A failed worker with no result was silently ignored.'
    Save-ChatRender 'chat-worker-failed' 504 520
    # Legacy opt-ins must remain idle until an explicit start.
    $script:chatBridgeUiError='';$script:fixtureStartFailure=$false
    [IO.File]::WriteAllText((Join-Path $fixture 'status.json'),'{"pid":2147483647,"created":0,"phase":"failed","local_ready":false,"tunnel_ready":false,"error":"本地服务已退出。"}')
    [IO.File]::WriteAllText((Join-Path $fixture 'startup.json'),'{"enabled":true}')
    Refresh-ChatBridgeUi
    Assert-ChatUi (-not $window.FindName('ChatStopButton').IsEnabled -and $window.FindName('ChatStartButton').IsEnabled) 'A legacy preference activated the stopped service.'
    Assert-ChatUi (-not $script:chatBridgeState.resume_on_launch -and -not $window.FindName('ChatTunnelSettings').IsExpanded) 'Saved credentials enabled startup or expanded settings.'
    Save-ChatRender 'chat-stopped' 984 661
    Save-ChatRender 'chat-stopped-minimum' 504 520
    $script:fixtureBridgeCalls.Clear()
    $window.FindName('ChatStartButton').RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))
    Finish-ConnectionFixture
    Assert-ChatUi (($script:fixtureBridgeCalls -join ',') -eq 'start') 'Manual startup did not dispatch exactly once.'
    [pscustomobject]@{Status='passed';Checks=$script:checks;Output=$output}
}finally{
    if($script:chatBridgeTimer){$script:chatBridgeTimer.Stop()}
    $window.Close()
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($output)){throw 'UI fixture escaped its owner.'}
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
