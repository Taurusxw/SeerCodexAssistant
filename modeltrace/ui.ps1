function Get-ModelTraceUiState {
    $id=$script:activeInstance.Id
    if(-not $script:modelTraceStates.ContainsKey($id)){
        $script:modelTraceStates[$id]=[pscustomobject]@{
            Id=$id;Name=$script:activeInstance.Name;ProfileDir=$script:activeInstance.ProfileDir
            Process=$null;ReadTask=$null;ErrorTask=$null;Action='';Final=$false;Cancelling=$false;Ready=$false;Loaded=$false
            Model='待读取';Config='';Title='等待检测';Detail='';Kind='Neutral';Completed=0;Result=$null
        }
    }
    return $script:modelTraceStates[$id]
}

function Show-ModelTraceUiState {
    $window=$script:modelTraceWindow
    if($window.FindName('WorkspaceTabs').SelectedItem.Tag -ne 'model' -or -not $script:activeInstance){return}
    $state=Get-ModelTraceUiState
    $running=$null -ne $state.Process
    $window.FindName('RefreshButton').IsEnabled=-not $running
    $window.FindName('ModelTraceModelText').Text=$state.Model
    $window.FindName('ModelTraceConfigText').Text=$state.Config
    $window.FindName('ModelTraceStatusText').Text=$state.Title
    $brush=switch($state.Kind){'Error'{'ErrorBrush'};'Success'{'SuccessBrush'};'Busy'{'AccentBrush'};default{'InkBrush'}}
    $window.FindName('ModelTraceStatusText').Foreground=$window.FindResource($brush)
    $window.FindName('ModelTraceDetailText').Text=$state.Detail
    $window.FindName('ModelTraceDetailText').Visibility=if($state.Detail){'Visible'}else{'Collapsed'}
    $window.FindName('ModelTraceProgress').Visibility=if($running -and $state.Action -eq 'run'){'Visible'}else{'Collapsed'}
    $window.FindName('ModelTraceProgress').Value=$state.Completed
    $window.FindName('ModelTraceProgress').IsIndeterminate=$running -and $state.Completed -lt 1
    $window.FindName('ModelTraceStartButton').IsEnabled=-not $running -and $state.Ready
    $window.FindName('ModelTraceStartButton').Content=if($running -and $state.Action -eq 'run'){if($state.Cancelling){'正在取消…'}else{'正在检测…'}}else{'开始检测'}
    $window.FindName('ModelTraceCancelButton').IsEnabled=$running -and $state.Action -eq 'run' -and -not $state.Cancelling -and -not $state.Final
    $window.FindName('ModelTraceReportButton').IsEnabled=$null -ne $state.Result
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('ModelTraceStartButton'),"检测 $($state.Name) 的模型指纹")
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('ModelTraceCancelButton'),"取消 $($state.Name) 的模型检测")
    $window.FindName('ModelTraceResultPanel').Visibility=if($state.Result){'Visible'}else{'Collapsed'}
    if($state.Result){
        $result=$state.Result
        $window.FindName('ModelTraceWinnerText').Text=('{0} · {1:F3}%' -f $result.prediction,(100*[double]$result.probability))
        $window.FindName('ModelTraceComparisonText').Text=if(-not $result.expected_in_bank){"检测请求的模型 $($result.expected_model) 未收录；以下为库内候选"}elseif($result.prediction -eq $result.expected_model){"第一候选与检测请求的模型一致"}else{"检测请求的模型：$($result.expected_model)"}
        $time=([datetimeoffset]::Parse($result.completed_at)).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')+' UTC'
        $counts=(@($result.samples | ForEach-Object {$_.parsed_count}) -join ' / ')
        $effort=if($result.reasoning){[string]$result.reasoning}else{'未记录'}
        $window.FindName('ModelTraceResultMeta').Text="最近成功：$time`n采样配置：$($result.expected_model) · $effort`n有效样本 $($result.used_outputs)/1 · $counts 个整数"
        $rank=0
        $window.FindName('ModelTraceResults').ItemsSource=@($result.results|ForEach-Object{
            $rank++;[pscustomobject]@{Rank=$rank;Model=$_.display_name;Probability=('{0:F3}%' -f (100*[double]$_.probability))}
        })
    }else{$window.FindName('ModelTraceResults').ItemsSource=$null}
}

function Apply-ModelTraceMessage {
    param($State,$Message)
    if($Message.profile -ine $State.ProfileDir){throw '检测结果与所选实例目录不一致。'}
    switch($Message.type){
        'context'{
            $State.Model=$Message.model;$State.Ready=[bool]$Message.ready;$State.Loaded=$true
            $State.Config="固定推理强度：$($Message.reasoning) · 指纹库：$($Message.bank_count) 个候选 · $($Message.bank_date)"
            $State.Title=if($State.Ready){'可以开始检测'}else{'实例尚未就绪'}
            $State.Detail=$Message.message;$State.Kind=if($State.Ready){'Neutral'}else{'Error'}
            $State.Result=$Message.last_result;$State.Final=$true
        }
        'progress'{
            $State.Completed=[int]$Message.completed
            if($Message.model){$State.Model=$Message.model}
            if(-not $State.Cancelling){
                $State.Title=$Message.message;$State.Kind='Busy'
                $State.Detail='采样最多等待 180 秒，可随时取消。'
            }
        }
        'result'{
            $State.Result=$Message.result;$State.Completed=1;$State.Title='检测完成';$State.Kind='Success';$State.Final=$true
            $State.Model=$Message.result.expected_model
            $State.Detail=''
        }
        'cancelled'{$State.Title='检测已取消';$State.Detail='';$State.Kind='Neutral';$State.Final=$true}
        'error'{$State.Title='检测未完成';$State.Detail=$Message.message;$State.Kind='Error';$State.Final=$true}
    }
}

function Start-ModelTraceProcess {
    param($State,[ValidateSet('inspect','run')][string]$Action)
    if($State.Process){return}
    try{
        $info=New-Object Diagnostics.ProcessStartInfo
        $info.FileName=Get-CodexAssistantPython
        $info.Arguments='-X utf8 -B "'+(Join-Path $script:modelTraceRoot 'modeltrace\runner.py')+'" '+$Action+' --profile "'+$State.ProfileDir+'"'
        $info.UseShellExecute=$false;$info.CreateNoWindow=$true
        $info.RedirectStandardInput=$true;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
        $info.StandardOutputEncoding=New-Object Text.UTF8Encoding($false)
        $info.StandardErrorEncoding=New-Object Text.UTF8Encoding($false)
        $process=New-Object Diagnostics.Process;$process.StartInfo=$info
        $null=$process.Start()
        $State.Process=$process;$State.Action=$Action;$State.Final=$false;$State.Cancelling=$false;$State.Completed=0
        $State.ReadTask=$process.StandardOutput.ReadLineAsync();$State.ErrorTask=$process.StandardError.ReadToEndAsync()
        $script:modelTraceTimer.Start()
        $State.Title=if($Action -eq 'run'){'正在连接检测后台…'}else{'正在读取实例配置…'}
        $State.Detail='';$State.Kind='Busy'
    }catch{
        if($process){$process.Dispose()}
        $State.Process=$null;$State.Title='检测未启动';$State.Detail='助手的 Python 运行环境不可用，请先检查修复运行组件。';$State.Kind='Error'
    }
    Show-ModelTraceUiState
}

function Refresh-LauncherModelTrace {
    if(-not $script:activeInstance){return}
    $state=Get-ModelTraceUiState
    if(-not $state.Process){Start-ModelTraceProcess -State $state -Action inspect}
}

function Stop-ModelTraceProcess {
    param($State)
    if(-not $State.Process -or $State.Action -ne 'run' -or $State.Cancelling -or $State.Final){return}
    $State.Cancelling=$true
    try{$State.Process.StandardInput.WriteLine('cancel');$State.Process.StandardInput.Flush()}catch{}
    $State.Title='正在取消检测…';$State.Detail='正在结束本次采样。';$State.Kind='Busy'
    Show-ModelTraceUiState
}

function Update-ModelTraceProcesses {
    $changed=$false
    $reveal=$null
    foreach($state in @($script:modelTraceStates.Values)){
        if(-not $state.Process){continue}
        while($state.ReadTask -and $state.ReadTask.IsCompleted){
            $changed=$true
            try{
                $line=$state.ReadTask.GetAwaiter().GetResult()
                if($null -eq $line){
                    if(-not $state.Final){$state.Title='检测未完成';$state.Detail='检测后台已退出，请刷新实例状态后重试。';$state.Kind='Error'}
                    $state.ReadTask=$null
                    break
                }
                $message=$line|ConvertFrom-Json
                Apply-ModelTraceMessage -State $state -Message $message
                if($state.Id -eq $script:activeInstance.Id -and $message.type -in @('result','error','cancelled')){
                    $reveal=if($message.type -eq 'result'){'ModelTraceResultPanel'}else{'ModelTraceStatusText'}
                }
            }catch{
                $state.Title='检测未完成';$state.Detail='检测返回的数据无法读取，请刷新后重试。';$state.Kind='Error'
            }
            $state.ReadTask=$state.Process.StandardOutput.ReadLineAsync()
        }
        if(-not $state.ReadTask -and $state.Process.HasExited){
            $state.Process.Dispose();$state.Process=$null;$state.ErrorTask=$null;$changed=$true
        }
    }
    if($changed){
        Show-ModelTraceUiState
        if($reveal -and $script:modelTraceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'model'){
            $script:modelTraceWindow.UpdateLayout()
            $script:modelTraceWindow.FindName($reveal).BringIntoView()
        }
    }
    if(-not @($script:modelTraceStates.Values|Where-Object Process).Count){$script:modelTraceTimer.Stop()}
}

function Initialize-LauncherModelTrace {
    param($Window)
    $script:modelTraceWindow=$Window;$script:modelTraceRoot=Split-Path -Parent $PSScriptRoot
    $script:modelTraceStates=@{}
    $Window.FindName('WorkspaceTabs').Add_SelectionChanged({param($sender,$event)
        if($event.Source -ne $sender){return}
        Show-ModelTraceUiState
        if($sender.SelectedItem.Tag -eq 'model' -and -not (Get-ModelTraceUiState).Loaded){Refresh-LauncherModelTrace}
    })
    $Window.FindName('InstancePicker').Add_SelectionChanged({
        if($script:updatingInstances -or $script:modelTraceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -ne 'model'){return}
        Show-ModelTraceUiState
        if(-not (Get-ModelTraceUiState).Loaded){Refresh-LauncherModelTrace}
    })
    $Window.FindName('ModelTraceStartButton').Add_Click({Start-ModelTraceProcess -State (Get-ModelTraceUiState) -Action run})
    $Window.FindName('ModelTraceCancelButton').Add_Click({Stop-ModelTraceProcess -State (Get-ModelTraceUiState)})
    $Window.FindName('ModelTraceReportButton').Add_Click({
        $state=Get-ModelTraceUiState
        try{Invoke-Item -LiteralPath (Join-Path $state.ProfileDir 'assistant-instance\modeltrace\latest.json')}
        catch{$state.Title='报告无法打开';$state.Detail='请重新完成一次检测后查看报告。';$state.Kind='Error';Show-ModelTraceUiState}
    })
    $script:modelTraceTimer=New-Object Windows.Threading.DispatcherTimer
    $script:modelTraceTimer.Interval=[TimeSpan]::FromMilliseconds(200)
    $script:modelTraceTimer.Add_Tick({Update-ModelTraceProcesses})
    $Window.Add_Closed({
        $script:modelTraceTimer.Stop()
        foreach($state in @($script:modelTraceStates.Values)){
            if($state.Process){
                Stop-ModelTraceProcess -State $state
                try{$state.Process.StandardInput.Close()}catch{}
                $state.Process.Dispose()
            }
        }
    })
}
