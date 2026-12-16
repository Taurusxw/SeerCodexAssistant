function Get-ModelTraceUiState {
    $id=$script:activeInstance.Id
    if(-not $script:modelTraceStates.ContainsKey($id)){
        $script:modelTraceStates[$id]=[pscustomobject]@{
            Id=$id;Name=$script:activeInstance.Name;ProfileDir=$script:activeInstance.ProfileDir
            Process=$null;ReadTask=$null;ErrorTask=$null;Action='';Final=$false;Cancelling=$false;Ready=$false;Loaded=$false
            Model='';Models=@();Efforts=$null;Reasoning='';Config='';Title='等待检测';Detail='';Kind='Neutral';Completed=0;Result=$null
            Method='fingerprint';ComparisonModels=@();Comparison=$null;BankModels=@()
        }
    }
    return $script:modelTraceStates[$id]
}

function Show-ReasoningComparison {
    param($Window,$Result)
    $Window.FindName('ModelTraceRanks').Visibility='Collapsed'
    $Window.FindName('ModelTraceResults').ItemsSource=$null
    $Window.FindName('ModelTraceWinnerText').Text=switch($Result.verdict){
        'pass' {'两种模式均回答正确'}
        'attention' {'检测到异常'}
        default {'对照证据不足'}
    }
    $Window.FindName('ModelTraceComparisonText').Text="$($Result.requested_model)  ·  正确答案 $($Result.expected_answer)"
    foreach($name in 'Persistent','Max'){
        $row=$Result.checks|Where-Object effort -eq $name|Select-Object -First 1
        $detail=switch([string]$row.status){
            'correct' {"回答 $($row.answer)，正确"}
            'incorrect' {"回答 $($row.answer)，错误"}
            'non_numeric' {'未按要求返回单个整数'}
            'disabled_rejected' {'服务端不支持推理参数 disabled'}
            default {if($row.detail){$row.detail}else{'未取得结果'}}
        }
        if($row.status -in 'correct','incorrect','non_numeric' -and -not $row.mode_confirmed){$detail+=' · 未确认所选模型和强度'}
        if($row.rerouted_model){$detail+=" · 改派至 $($row.rerouted_model)"}
        if($row.reported_model){$detail+=" · 服务端回报 $($row.reported_model)"}
        $label=$Window.FindName("ModelTrace${name}Text")
        $label.Text="$name  ·  $detail"
        $brush=if($row.status -in 'disabled_rejected','incorrect' -or $row.rerouted_model -or $row.different_report){'ErrorBrush'}
            elseif($row.status -eq 'correct' -and $row.mode_confirmed){'SuccessBrush'}else{'InkBrush'}
        $label.Foreground=$Window.FindResource($brush)
    }
    $Window.FindName('ModelTraceSignalText').Text=if($Result.verdict -eq 'pass'){
        '未遇到 disabled 参数报错，也未收到模型改派通知。单题结果不能确认底层模型身份。'
    }else{'答错、未完成或服务端标识不同，均不能单独证明模型降级。'}
    $Window.FindName('ModelTraceResultMeta').Text=([datetimeoffset]::Parse($Result.completed_at)).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss zzz')
}

function Show-ModelTraceUiState {
    $window=$script:modelTraceWindow
    if($window.FindName('WorkspaceTabs').SelectedItem.Tag -ne 'model' -or -not $script:activeInstance){return}
    $state=Get-ModelTraceUiState
    $running=$null -ne $state.Process
    $window.FindName('RefreshButton').IsEnabled=-not $running
    $picker=$window.FindName('ModelTracePicker')
    $method=$window.FindName('ModelTraceMethod')
    $compare=$state.Method -eq 'comparison'
    $result=if($compare){$state.Comparison}else{$state.Result}
    $script:updatingTracePicker=$true
    try{
        if(-not [object]::ReferenceEquals($picker.ItemsSource,$state.Models)){$picker.ItemsSource=$state.Models}
        $picker.SelectedItem=$state.Model
        $window.FindName('ModelTraceCompareOption').IsEnabled=$state.Model -cin $state.ComparisonModels -or
            (-not $state.Ready -and $null -ne $state.Comparison)
        $method.SelectedValue=$state.Method
    }finally{$script:updatingTracePicker=$false}
    $picker.IsEnabled=-not $running -and $state.Models.Count -gt 0
    $method.IsEnabled=-not $running -and $state.Loaded
    $effort=$state.Reasoning
    if($state.Efforts -and $state.Efforts.PSObject.Properties[$state.Model]){$effort=$state.Efforts.PSObject.Properties[$state.Model].Value}
    $window.FindName('ModelTraceConfigText').Text=if($compare){
        '用 Persistent 和 Max 分别解同一道题，核对答案、参数报错和模型改派。'
    }elseif($state.BankModels.Count -and $state.Model -cnotin $state.BankModels){
        '指纹库未收录该模型。继续采样只能查看是否有服务端回报，仍会消耗额度。'
    }elseif($effort){"采样强度 $effort  ·  $($state.Config)"}else{$state.Config}
    $window.FindName('ModelTraceStatusText').Text=$state.Title
    $brush=switch($state.Kind){'Error'{'ErrorBrush'};'Success'{'SuccessBrush'};'Busy'{'AccentBrush'};default{'InkBrush'}}
    $window.FindName('ModelTraceStatusText').Foreground=$window.FindResource($brush)
    $window.FindName('ModelTraceDetailText').Text=$state.Detail
    $window.FindName('ModelTraceDetailText').Visibility=if($state.Detail){'Visible'}else{'Collapsed'}
    $window.FindName('ModelTraceProgress').Visibility=if($running -and $state.Action -eq 'run'){'Visible'}else{'Collapsed'}
    $window.FindName('ModelTraceProgress').Maximum=if($compare){2}else{1}
    $window.FindName('ModelTraceProgress').Value=$state.Completed
    $window.FindName('ModelTraceProgress').IsIndeterminate=$running -and $state.Completed -lt 1
    $window.FindName('ModelTraceStartButton').IsEnabled=-not $running -and $state.Ready
    $window.FindName('ModelTraceStartButton').Content=if($running -and $state.Action -eq 'run'){if($state.Cancelling){'正在取消…'}else{'正在检测…'}}else{'开始检测'}
    $window.FindName('ModelTraceCancelButton').IsEnabled=$running -and $state.Action -eq 'run' -and -not $state.Cancelling -and -not $state.Final
    $window.FindName('ModelTraceReportButton').IsEnabled=$null -ne $result
    $actionName=if($compare){'推理对照'}else{'模型指纹'}
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('ModelTraceStartButton'),"开始 $($state.Name) 的$actionName 检测")
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('ModelTraceCancelButton'),"取消 $($state.Name) 的模型检测")
    $window.FindName('ModelTraceResultLabel').Text="最近一次$actionName"
    $window.FindName('ModelTraceChecks').Visibility=if($compare){'Visible'}else{'Collapsed'}
    $window.FindName('ModelTraceResultPanel').Visibility=if($result){'Visible'}else{'Collapsed'}
    if($result -and $compare){
        Show-ReasoningComparison $window $result
    }elseif($result){
        $requested=if($result.requested_model){$result.requested_model}else{$result.expected_model}
        $reported=if($result.reported_model){$result.reported_model}else{'未记录'}
        $inBank=$result.expected_in_bank -and $result.fingerprint_status -ne 'out_of_bank'
        $window.FindName('ModelTraceWinnerText').Text=if(-not $inBank){'指纹库未收录，无法鉴别'}elseif($result.fingerprint_status -eq 'inconclusive'){'指纹证据不足，无法归因'}else{'指纹首选  {0} · {1:F3}%' -f $result.prediction,(100*[double]$result.probability)}
        $window.FindName('ModelTraceComparisonText').Text="检测请求  $requested`n服务端回报  $reported"
        $window.FindName('ModelTraceRanks').Visibility=if($inBank){'Visible'}else{'Collapsed'}
        $window.FindName('ModelTraceRankSummary').Text=if($null -ne $result.unknown_probability){'未知来源概率  {0:F3}%' -f (100*[double]$result.unknown_probability)}else{'以下为候选模型在指纹库内的相对匹配程度。'}
        $time=([datetimeoffset]::Parse($result.completed_at)).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')+' UTC'
        $counts=(@($result.samples | ForEach-Object {$_.parsed_count}) -join ' / ')
        $effort=if($result.reasoning){[string]$result.reasoning}else{'未记录'}
        $window.FindName('ModelTraceResultMeta').Text="完成时间  $time`n采样强度 $effort  ·  有效样本 $($result.used_outputs)/1  ·  $counts 个整数"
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
            $previous=$State.Model
            $State.Models=@(if($Message.models){$Message.models}else{$Message.model})
            if($State.Model -notin $State.Models){$State.Model=$Message.model}
            $State.ComparisonModels=@($Message.comparison_models)
            $State.Comparison=$Message.last_comparison
            $State.BankModels=@(if($Message.bank_models){$Message.bank_models})
            if($State.Model -cnotin $State.ComparisonModels){$State.Method='fingerprint'}
            elseif(-not $State.Ready -or $previous -cne $State.Model){$State.Method='comparison'}
            $State.Efforts=$Message.efforts;$State.Reasoning=$Message.reasoning;$State.Ready=[bool]$Message.ready;$State.Loaded=$true
            $State.Config="指纹库 $($Message.bank_count) 个候选 · $($Message.bank_date)"
            $State.Title=if($State.Ready){'可以开始检测'}else{'实例尚未就绪'}
            $State.Detail=$Message.message;$State.Kind=if($State.Ready){'Neutral'}else{'Error'}
            $State.Result=$Message.last_result;$State.Final=$true
        }
        'progress'{
            $State.Completed=[int]$Message.completed
            if($Message.model){$State.Model=$Message.model}
            if(-not $State.Cancelling){
                $State.Title=$Message.message;$State.Kind='Busy'
                $State.Detail='每次回答最多等待 180 秒，可随时取消。'
            }
        }
        'result'{
            $State.Title='检测完成';$State.Kind='Success';$State.Final=$true
            if($Message.result.method -eq 'comparison'){
                $State.Method='comparison';$State.Comparison=$Message.result;$State.Completed=2
                if($State.Comparison.verdict -ne 'pass'){$State.Kind='Neutral'}
            }else{$State.Method='fingerprint';$State.Result=$Message.result;$State.Completed=1}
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
        if($Action -eq 'run'){
            if($State.Model -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$' -or $State.Model -cnotin $State.Models){throw '请重新选择检测模型。'}
            $info.Arguments+=' --model '+$State.Model+' --method '+$State.Method
        }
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
    $Window.FindName('ModelTracePicker').Add_SelectionChanged({param($sender,$event)
        if($script:updatingTracePicker -or -not $sender.SelectedItem){return}
        $state=Get-ModelTraceUiState
        if(-not $state.Process){
            $state.Model=[string]$sender.SelectedItem
            $state.Method=if($state.Model -cin $state.ComparisonModels){'comparison'}else{'fingerprint'}
            if($state.Ready){$state.Title='可以开始检测';$state.Detail='';$state.Kind='Neutral'}
            Show-ModelTraceUiState
        }
    })
    $Window.FindName('ModelTraceMethod').Add_SelectionChanged({param($sender,$event)
        if($script:updatingTracePicker -or -not $event.AddedItems.Count){return}
        $method=[string]$event.AddedItems[0].Tag
        if($method -notin 'comparison','fingerprint'){return}
        $state=Get-ModelTraceUiState
        if($state.Process){return}
        $state.Method=$method
        if($state.Ready){$state.Title='可以开始检测';$state.Detail='';$state.Kind='Neutral'}
        Show-ModelTraceUiState
    })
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
        $filename=if($state.Method -eq 'comparison'){'comparison.json'}else{'latest.json'}
        try{Invoke-Item -LiteralPath (Join-Path $state.ProfileDir "assistant-instance\modeltrace\$filename")}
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
