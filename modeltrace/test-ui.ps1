param([string]$OutputDir)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
$project=Split-Path -Parent $PSScriptRoot
if(-not $OutputDir){$OutputDir=Join-Path $project '.runtime\modeltrace\ui-validation'}
[void][IO.Directory]::CreateDirectory($OutputDir)
. (Join-Path $project 'launcher-core.ps1')
. (Join-Path $PSScriptRoot 'ui.ps1')
. (Join-Path $project 'ui\workspace.ps1')
$window=New-LauncherWorkspaceWindow
Initialize-LauncherWorkspace -Window $window
$script:checks=0
function Assert-Trace([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
function Read-TraceVisual([Windows.DependencyObject]$Node){
    Write-Output -NoEnumerate $Node
    for($i=0;$i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Node);$i++){Read-TraceVisual ([Windows.Media.VisualTreeHelper]::GetChild($Node,$i))}
}
function Save-TraceRender([string]$Name,[int]$Width,[int]$Height){
    $root=$window.Content
    $root.Measure((New-Object Windows.Size($Width,$Height)))
    $root.Arrange((New-Object Windows.Rect(0,0,$Width,$Height)))
    $root.UpdateLayout()
    $bitmap=New-Object Windows.Media.Imaging.RenderTargetBitmap($Width,$Height,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($root)
    $encoder=New-Object Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream=[IO.File]::Create((Join-Path $OutputDir ($Name+'.png')))
    try{$encoder.Save($stream)}finally{$stream.Dispose()}
    $nodes=@(Read-TraceVisual $root)
    $texts=@($nodes|Where-Object {$_ -is [Windows.Controls.TextBlock]}|ForEach-Object {$_.Text})
    [IO.File]::WriteAllLines((Join-Path $OutputDir ($Name+'.txt')),[string[]]$texts,(New-Object Text.UTF8Encoding($false)))
    foreach($name in @('WorkspaceTabs','ModelTraceStartButton','ModelTraceCancelButton','ModelTraceReportButton')){
        $control=$window.FindName($name)
        $point=$control.TranslatePoint((New-Object Windows.Point(0,0)),$root)
        Assert-Trace ($point.X -ge 0 -and $point.X+$control.ActualWidth -le $Width+1) "$name clipped in $Name."
        Assert-Trace ($point.Y -ge 0 -and $point.Y+$control.ActualHeight -le $Height+1) "$name vertically clipped in $Name."
    }
    Assert-Trace ($window.FindName('ModelTraceScroll').ScrollableWidth -lt 1) "Unexpected horizontal scrolling in $Name."
}
function Click-Trace($Name){$window.FindName($Name).RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))}
function Wait-Trace($State,[scriptblock]$Until){
    $deadline=[datetime]::UtcNow.AddSeconds(10)
    while(-not (& $Until) -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 30;Update-ModelTraceProcesses}
    Assert-Trace (& $Until) ('Timed out: '+$State.Title+' / '+$State.Detail)
}
try{
    $script:activeInstance=[pscustomobject]@{Id='codex';Name='Codex';ProfileDir=(Join-Path $OutputDir '.codex')}
    $window.FindName('InstancePicker').ItemsSource=@([pscustomobject]@{Name='Codex';ModeLabel='默认资料 · .codex'},[pscustomobject]@{Name='Codex1';ModeLabel='独立资料 · .codex1'})
    $window.FindName('InstancePicker').SelectedIndex=0
    $window.FindName('TargetNameText').Text='当前目标：Codex · 默认资料 · .codex'
    $window.FindName('TargetPathText').Text=$script:activeInstance.ProfileDir
    $window.FindName('VersionText').Text='Codex · 检测界面验证'
    Initialize-LauncherModelTrace -Window $window
    Assert-Trace (-not $script:modelTraceTimer.IsEnabled) 'Model trace started polling without a worker.'
    $state=Get-ModelTraceUiState
    Apply-ModelTraceMessage $state ([pscustomobject]@{type='context';profile=$state.ProfileDir;model='gpt-6-astra';models=@('gpt-6-astra','gpt-6.2-astra');reasoning='medium';ready=$true;message='';bank_count=22;bank_date='2026-11-25';last_result=$null})
    $window.FindName('WorkspaceTabs').SelectedValue='model'
    Show-ModelTraceUiState
    $window.FindName('ModelTracePicker').SelectedItem='gpt-6.2-astra'
    Assert-Trace ($state.Model -eq 'gpt-6.2-astra') 'Selected model did not reach the current instance.'
    Save-TraceRender 'modeltrace-ready' 984 661
    Save-TraceRender 'modeltrace-minimum' 504 520
    Assert-Trace ($window.FindName('ModelTraceStartButton').IsEnabled -and $window.FindName('ModelTraceDetailText').Visibility -eq 'Collapsed') 'Ready state is disabled or repeats its configuration.'
    Assert-Trace ($window.FindName('ModelTraceConfigText').Text -match '22 个候选 · 2026-11-25') 'Current bank metadata is missing.'
    Assert-Trace ([Windows.Automation.AutomationProperties]::GetName($window.FindName('ModelTraceStartButton')) -match 'Codex') 'Start action lacks an instance-specific accessible name.'

    $fixtureRoot=Join-Path $OutputDir 'fixture'
    [void][IO.Directory]::CreateDirectory((Join-Path $fixtureRoot 'modeltrace'))
    $fixture=@'
import json,sys,time
profile=sys.argv[sys.argv.index('--profile')+1]
print(json.dumps({'type':'progress','profile':profile,'completed':0,'message':'正在生成检测回答…'}),flush=True)
sys.stdin.readline()
time.sleep(0.6)
print(json.dumps({'type':'cancelled','profile':profile,'message':'检测已取消。'}),flush=True)
'@
    [IO.File]::WriteAllText((Join-Path $fixtureRoot 'modeltrace\runner.py'),$fixture,(New-Object Text.UTF8Encoding($false)))
    $script:modelTraceRoot=$fixtureRoot
    Click-Trace 'ModelTraceStartButton'
    Assert-Trace ($script:modelTraceTimer.IsEnabled) 'Model trace did not begin polling the active worker.'
    Wait-Trace $state {$state.Title -eq '正在生成检测回答…'}
    Assert-Trace (-not $window.FindName('ModelTraceStartButton').IsEnabled -and $window.FindName('ModelTraceCancelButton').IsEnabled) 'Sampling controls are inconsistent.'
    Assert-Trace (-not $window.FindName('RefreshButton').IsEnabled) 'Refresh remains enabled while its worker cannot accept a refresh.'
    Save-TraceRender 'modeltrace-sampling' 984 661
    $first=$state
    $script:activeInstance=[pscustomobject]@{Id='codex1';Name='Codex1';ProfileDir=(Join-Path $OutputDir '.codex1')}
    $other=Get-ModelTraceUiState;$other.Loaded=$true;$other.Ready=$false;$other.Model='gpt-6-astra';$other.Title='实例尚未就绪'
    Show-ModelTraceUiState
    Assert-Trace (-not $window.FindName('ModelTraceCancelButton').IsEnabled -and $first.Process) 'Switching instances cancelled or reassigned a sample.'
    $script:activeInstance=[pscustomobject]@{Id='codex';Name='Codex';ProfileDir=$first.ProfileDir}
    Show-ModelTraceUiState
    Click-Trace 'ModelTraceCancelButton'
    Wait-Trace $first {$null -eq $first.Process}
    Assert-Trace ($first.Title -eq '检测已取消') 'Cancellation did not complete.'
    Assert-Trace $window.FindName('RefreshButton').IsEnabled 'Refresh was not restored after cancellation.'

    Click-Trace 'ModelTraceStartButton'
    $deadline=[datetime]::UtcNow.AddSeconds(5)
    while(-not $first.ReadTask.IsCompleted -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 20}
    Assert-Trace $first.ReadTask.IsCompleted 'The late-progress fixture did not start.'
    Click-Trace 'ModelTraceCancelButton'
    Update-ModelTraceProcesses
    Assert-Trace ($first.Title -eq '正在取消检测…' -and -not $window.FindName('ModelTraceCancelButton').IsEnabled) 'Buffered progress overwrote the pending cancellation.'
    Assert-Trace ($window.FindName('ModelTraceStartButton').Content -eq '正在取消…') 'The primary action did not reflect pending cancellation.'
    Save-TraceRender 'modeltrace-cancelling' 504 520
    Wait-Trace $first {$null -eq $first.Process}
    Assert-Trace ($first.Title -eq '检测已取消') 'Cancellation after buffered progress did not finish.'

    $rows=@(1..18|ForEach-Object{[pscustomobject]@{display_name=$(if($_ -eq 1){'gpt-6-astra'}else{"claude-example-long-model-label-$_"});probability=$(if($_ -eq 1){0.98765}else{0.01235/17})}})
    $result=[pscustomobject]@{expected_model='gpt-6-astra';reasoning='medium';expected_in_bank=$true;prediction='gpt-6-astra';probability=0.98765;completed_at='2026-11-04T01:00:00+00:00';used_outputs=1;samples=@([pscustomobject]@{parsed_count=310});results=$rows}
    Apply-ModelTraceMessage $first ([pscustomobject]@{type='result';profile=$first.ProfileDir;result=$result})
    Show-ModelTraceUiState
    Assert-Trace ($window.FindName('ModelTraceResults').Items.Count -eq 18 -and $window.FindName('ModelTraceResultMeta').Text -match '1/1') 'Single-sample result was not rendered.'
    Assert-Trace ($window.FindName('ModelTraceComparisonText').Text -match '服务端回报  未记录') 'Historical report fabricated a server model.'
    Assert-Trace ($window.FindName('ModelTraceRankSummary').Text -match '相对匹配程度') 'Historical probabilities were relabeled as absolute.'
    Save-TraceRender 'modeltrace-result' 984 661
    Save-TraceRender 'modeltrace-result-minimum' 504 520
    $window.FindName('ModelTraceResultPanel').BringIntoView()
    Save-TraceRender 'modeltrace-result-minimum-visible' 504 520
    $meta=$window.FindName('ModelTraceResultMeta');$viewport=$window.FindName('ModelTraceScroll')
    $metaPoint=$meta.TranslatePoint((New-Object Windows.Point(0,0)),$viewport)
    Assert-Trace ($metaPoint.Y -ge 0 -and $metaPoint.Y+$meta.ActualHeight -le $viewport.ViewportHeight+1) 'The narrow result view hides its sampling configuration or sample count.'

    $result.expected_model='gpt-6.2-astra'
    $result | Add-Member NoteProperty fingerprint_status 'inconclusive'
    $result | Add-Member NoteProperty unknown_probability 0.97
    $result.prediction=$null;$result.probability=$null
    $result.results=@(1..22|ForEach-Object{[pscustomobject]@{display_name="model-$_";probability=$(if($_ -eq 1){0.02}else{0.01/21})}})
    Show-ModelTraceUiState
    Assert-Trace ($window.FindName('ModelTraceWinnerText').Text -eq '指纹证据不足，无法归因' -and $window.FindName('ModelTraceRanks').Visibility -eq 'Visible' -and $window.FindName('ModelTraceResults').Items.Count -eq 22) 'V6 abstention was presented as a model match or hid its candidate scores.'
    Assert-Trace ($window.FindName('ModelTraceRankSummary').Text -match '未知来源概率\s+97[.,]000%') 'Unknown-source probability was not shown.'
    Save-TraceRender 'modeltrace-inconclusive' 984 661

    $result.fingerprint_status='out_of_bank'
    $result | Add-Member NoteProperty reported_model 'server-fixture'
    Show-ModelTraceUiState
    Assert-Trace ($window.FindName('ModelTraceWinnerText').Text -eq '指纹库未收录，无法鉴别' -and $window.FindName('ModelTraceRanks').Visibility -eq 'Collapsed') 'Unlisted model was presented as a match.'
    Assert-Trace ($window.FindName('ModelTraceComparisonText').Text -match '服务端回报  server-fixture') 'Server response was confused with the selected model.'
    Save-TraceRender 'modeltrace-unlisted' 984 661
    Apply-ModelTraceMessage $first ([pscustomobject]@{type='error';profile=$first.ProfileDir;message='本次采样超时，请稍后重试。'})
    Show-ModelTraceUiState
    $window.FindName('ModelTraceStatusText').BringIntoView()
    Assert-Trace ($window.FindName('ModelTraceResultPanel').Visibility -eq 'Visible') 'A failed retry erased the previous result.'
    Save-TraceRender 'modeltrace-error' 504 520

    $pair=[pscustomobject]@{
        method='comparison';expected_model='gpt-6.3-astra';requested_model='gpt-6.3-astra'
        verdict='pass';expected_answer=555;completed_at='2026-12-14T02:05:00Z'
        checks=@(
            [pscustomobject]@{effort='persistent';status='correct';answer=555;mode_confirmed=$true;rerouted_model=$null}
            [pscustomobject]@{effort='max';status='correct';answer=555;mode_confirmed=$true;rerouted_model=$null}
        )
    }
    $first.Model=''
    $context=[pscustomobject]@{type='context';profile=$first.ProfileDir;model='gpt-6.3-astra'
        models=@('gpt-6.3-astra','gpt-6.2-sol');comparison_models=@('gpt-6.3-astra');ready=$true
        reasoning='medium';bank_count=22;bank_date='2026-11-25';bank_models=@('gpt-6.2-sol');last_result=$result;last_comparison=$pair}
    Apply-ModelTraceMessage $first $context
    Show-ModelTraceUiState
    $method=$window.FindName('ModelTraceMethod')
    Assert-Trace ($method.SelectedValue -eq 'comparison' -and $window.FindName('ModelTraceRanks').Visibility -eq 'Collapsed') 'Capable models should default to the comparison.'
    Assert-Trace ($window.FindName('ModelTracePersistentText').Text -match '555，正确' -and $window.FindName('ModelTraceMaxText').Text -match '555，正确') 'Comparison answers not shown.'
    $window.FindName('ModelTraceScroll').ScrollToTop()
    Save-TraceRender 'modeltrace-comparison' 984 661
    Save-TraceRender 'modeltrace-comparison-minimum' 504 520
    $method.SelectedValue='fingerprint'
    Assert-Trace ($first.Method -eq 'fingerprint' -and $window.FindName('ModelTraceWinnerText').Text -eq '指纹库未收录，无法鉴别') 'Original history is not available.'
    Assert-Trace ($window.FindName('ModelTraceConfigText').Text -match '未收录.*额度') 'No warning before sampling an unlisted model.'
    Apply-ModelTraceMessage $first $context
    Show-ModelTraceUiState
    Assert-Trace ($first.Method -eq 'fingerprint') 'Refresh changed the selected method.'
    $window.FindName('ModelTracePicker').SelectedItem='gpt-6.2-sol'
    Assert-Trace (-not $window.FindName('ModelTraceCompareOption').IsEnabled) 'Unsupported model can start comparison.'
    $window.FindName('ModelTracePicker').SelectedItem='gpt-6.3-astra'
    Assert-Trace ($method.SelectedValue -eq 'comparison') 'The active model did not update the available methods.'
    $pair.verdict='attention'
    $pair.checks[0].status='disabled_rejected'
    $pair.checks[1].rerouted_model='test-model'
    Apply-ModelTraceMessage $first ([pscustomobject]@{type='result';profile=$first.ProfileDir;result=$pair})
    Show-ModelTraceUiState
    Assert-Trace ($first.Kind -ne 'Success' -and $window.FindName('ModelTracePersistentText').Text -match 'disabled' -and $window.FindName('ModelTraceMaxText').Text -match '改派至 test-model') 'A rejection or reroute was hidden.'
    Save-TraceRender 'modeltrace-comparison-warning' 984 661
    [pscustomobject]@{Status='passed';Checks=$script:checks;Output=$OutputDir}
}finally{$window.Close()}
