function Test-MaintenanceBusy { return $null -ne $script:maintenanceJob -or $null -ne $script:maintenanceStateJob }

function Set-MaintenanceFeedback {
    param([string]$Title,[string]$Detail='',[string]$Kind='Neutral',[switch]$Power)
    $titleControl=if($Power){'PowerStatusText'}else{'MaintenanceStatusText'}
    $detailControl=if($Power){'PowerDetail'}else{'MaintenanceDetail'}
    if(-not $Power -and $Detail -ceq $script:activeInstance.ProfileDir){$Detail=''}
    $script:maintenanceWindow.FindName($titleControl).Text=$Title
    $script:maintenanceWindow.FindName($detailControl).Text=$Detail
    $script:maintenanceWindow.FindName($detailControl).Visibility=if($Detail){'Visible'}else{'Collapsed'}
    $brush=switch($Kind){'Success'{'SuccessBrush'};'Error'{'ErrorBrush'};default{'MutedBrush'}}
    $script:maintenanceWindow.FindName($titleControl).Foreground=$script:maintenanceWindow.FindResource($brush)
    if ($Power) {
        $panel=$script:maintenanceWindow.FindName('PowerFeedbackPanel')
        $panel.Visibility='Visible'
        if ($Kind -eq 'Error' -and $script:maintenanceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'launch') { $panel.BringIntoView() }
    } else {
        $script:maintenanceWindow.FindName('MaintenanceFeedbackPanel').Visibility='Visible'
    }
}

function Reset-LauncherRepairOptions {
    $script:maintenanceWindow.FindName('RepairAdvancedOptions').IsExpanded=$false
    foreach($id in @('RepairSandboxCheck','RepairSharedRuntimeCheck')){
        $script:maintenanceWindow.FindName($id).IsChecked=$false
    }
}

function Reset-LauncherRepairProgress {
    $script:maintenanceSharedRuntimeState=$null
    $script:maintenanceStateError=''
    $script:maintenanceHistoryError=''
    $script:maintenanceLatestReportIncomplete=$false
    $script:maintenanceInformationCount=0
    $script:maintenanceProgressSignature=''
    $script:maintenanceWindow.FindName('PowerFeedbackPanel').Visibility='Collapsed'
    $script:maintenanceWindow.FindName('MaintenanceFeedbackPanel').Visibility='Collapsed'
    $script:maintenanceWindow.FindName('RepairLogBox').Clear()
    $log=$script:maintenanceWindow.FindName('RepairLogExpander')
    $log.IsExpanded=$false;$log.Visibility='Collapsed'
    $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Collapsed'
    $bar=$script:maintenanceWindow.FindName('RepairProgressBar')
    $bar.Value=0;$bar.IsIndeterminate=$false;$bar.Visibility='Collapsed'
    $bar.Foreground=$script:maintenanceWindow.FindResource('AccentBrush')
    $script:maintenanceWindow.FindName('RepairResultsExpander').IsExpanded=$false
    $script:maintenanceWindow.FindName('PowerProgressBar').Visibility='Collapsed'
    Reset-LauncherRepairOptions
}

function Add-LauncherRepairLog {
    param([string]$Text)
    if([string]::IsNullOrWhiteSpace($Text)){return}
    $box=$script:maintenanceWindow.FindName('RepairLogBox')
    $follow=$box.VerticalOffset -ge $box.ExtentHeight-$box.ViewportHeight-2
    $box.AppendText($Text.TrimEnd()+"`r`n")
    $log=$script:maintenanceWindow.FindName('RepairLogExpander')
    $log.Visibility='Visible'
    if($follow -and $log.IsExpanded){$box.ScrollToEnd()}
}

function Update-MaintenanceProgress {
    if(-not $script:maintenanceJob.ChildJobs.Count){return}
    if($script:maintenanceAction -eq 'Repair'){
        $messages=$script:maintenanceJob.ChildJobs[0].Information
        if($messages.Count -gt $script:maintenanceInformationCount){
            $lines=for($i=$script:maintenanceInformationCount;$i -lt $messages.Count;$i++){
                [string]$messages[$i].MessageData
            }
            Add-LauncherRepairLog ($lines -join "`r`n")
            $script:maintenanceInformationCount=$i
        }
    }
    $records=$script:maintenanceJob.ChildJobs[0].Progress
    $record=if($script:maintenanceAction -eq 'Restart'){Get-LauncherSandboxPreparationProgress -Records $records}
    if(-not $record){$record=$records|Where-Object {$_.RecordType -ne 'Completed' -and $_.ActivityId -ne 11}|Select-Object -Last 1}
    if($record){
        if($record.StatusDescription -cne $script:maintenanceProgressSignature){
            $script:maintenanceProgressSignature=$record.StatusDescription
            if($script:maintenanceAction -eq 'Repair'){
                $script:maintenanceWindow.FindName('RepairProgressText').Text=$record.StatusDescription
                if($record.ActivityId -eq 10){Add-LauncherRepairLog $record.StatusDescription}
            }else{
                $script:maintenanceWindow.FindName('PowerDetail').Text=$script:maintenanceContext.ProfileDir+"`n"+$record.StatusDescription
                if($record.ActivityId -eq 11 -and $script:maintenanceWindow.FindName('WorkspaceTabs').SelectedValue -eq 'launch'){
                    $panel=$script:maintenanceWindow.FindName('PowerFeedbackPanel')
                    $panel.UpdateLayout()
                    $panel.BringIntoView()
                }
            }
        }
        $bar=$script:maintenanceWindow.FindName($(if($script:maintenanceAction -eq 'Repair'){'RepairProgressBar'}else{'PowerProgressBar'}))
        $nestedBuild=$script:maintenanceAction -eq 'Repair' -and $record.ActivityId -eq 10
        $bar.IsIndeterminate=$record.PercentComplete -lt 0 -or $nestedBuild
        if(-not $nestedBuild){$bar.Value=[Math]::Max(0,$record.PercentComplete)}
    }
}

function Update-MaintenanceControls {
    param([bool]$LauncherBusy)
    $window=$script:maintenanceWindow
    $name=$script:activeInstance.Name
    $known=$null -ne $script:maintenanceInstance
    $running=$known -and $script:maintenanceInstance.Running
    $background=$running -and $script:maintenanceInstance.BackgroundOnly
    $window.FindName('MaintenanceHeading').Text="$name 检查与修复"
    $close=$window.FindName('CloseInstanceButton')
    $preset=$script:activeInstance.Id -in @('codex','codex1')
    $canClose=$running -or @($script:maintenanceForceTargets).Count -gt 0
    $close.Visibility=if($canClose){'Visible'}else{'Collapsed'}
    $close.IsEnabled=-not $LauncherBusy -and $canClose
    $exitBackground=@($script:maintenanceForceTargets).Count -gt 0 -or $background
    $closeName=if($exitBackground){"退出 $name 后台"}else{"关闭 $name"}
    $close.Content=if($preset){$closeName}elseif($exitBackground){'退出实例后台'}else{'关闭实例'}
    [Windows.Automation.AutomationProperties]::SetName($close,$closeName)
    $close.ToolTip="关闭 $name 会结束此实例正在执行的任务。"
    $candidate=$candidateList.SelectedItem
    $restart=$window.FindName('RestartInstanceButton')
    $restart.Content=if($preset){"重启 $name"}else{'重启实例'}
    $restart.Visibility=if($running){'Visible'}else{'Collapsed'}
    $window.FindName('StartButton').Visibility=if($canClose){'Collapsed'}else{'Visible'}
    $backendPending=($script:launcherTasks -and (Get-LauncherTaskState).BackendPending) -or $script:maintenanceInstance.Status -eq 'initializing'
    $restart.IsEnabled=-not $LauncherBusy -and $running -and -not $backendPending -and $null -ne $candidate -and $candidate.IsSelectable -and [bool]$candidate.EnvironmentId
    [Windows.Automation.AutomationProperties]::SetName($restart,"重启 $name")
    $repairStateKnown=$known -and -not $script:maintenanceStateFailed -and -not $script:maintenanceStateJob
    $writeBlocked=[bool]$script:maintenanceInstance.WriteBlocked
    $canRepair=$repairStateKnown -and -not $running -and -not $backendPending -and -not $writeBlocked
    $repair=$window.FindName('RepairInstanceButton')
    $repair.Content=if($canRepair){'检查并修复'}else{'仅检查'}
    $repair.IsEnabled=-not $LauncherBusy -and $repairStateKnown -and ($running -or $canRepair -or $writeBlocked)
    [Windows.Automation.AutomationProperties]::SetName($repair,"$($repair.Content) $name")
    $check=$window.FindName('CheckInstanceButton')
    $check.Visibility=if($canRepair){'Visible'}else{'Collapsed'}
    $check.IsEnabled=-not $LauncherBusy -and $canRepair
    [Windows.Automation.AutomationProperties]::SetName($check,"仅检查 $name")
    $advanced=$window.FindName('RepairAdvancedOptions')
    $showAdvanced=$known -and -not $running -and -not $backendPending -and -not $writeBlocked -and -not $script:maintenanceStateFailed -and -not $script:maintenanceJob
    $advanced.Visibility=if($showAdvanced){'Visible'}else{'Collapsed'}
    $advanced.IsEnabled=-not $LauncherBusy -and $showAdvanced
    if(-not $showAdvanced -and $advanced.IsExpanded){Reset-LauncherRepairOptions}
    $window.FindName('RepairSandboxCheck').IsEnabled=-not $LauncherBusy -and $canRepair
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('RepairSandboxCheck'),"$name Windows 沙盒修复")
    $share=$window.FindName('RepairSharedRuntimeCheck')
    $share.IsEnabled=-not $LauncherBusy -and $canRepair -and [bool]$script:maintenanceSharedRuntimeState.Available
    if(-not $script:maintenanceSharedRuntimeState.Available){$share.IsChecked=$false}
    $sharedHint=$window.FindName('RepairSharedRuntimeHint')
    $sharedHint.Text=if($script:maintenanceStateJob){'正在核对共享运行文件状态…'}elseif($script:maintenanceSharedRuntimeState){$script:maintenanceSharedRuntimeState.Message}else{'将在展开高级选项时检查。'}
    [Windows.Automation.AutomationProperties]::SetHelpText($share,$sharedHint.Text)
    $reportButton=$window.FindName('OpenRepairReportButton')
    [Windows.Automation.AutomationProperties]::SetName($reportButton,"查看 $name 修复记录")
    $hasReport=-not [string]::IsNullOrWhiteSpace($script:maintenanceReportDirectory)
    $reportButton.Visibility=if($hasReport){'Visible'}else{'Collapsed'}
    $reportButton.IsEnabled=-not $LauncherBusy -and $hasReport
    $historyNotice=$window.FindName('RepairHistoryNotice')
    $historyNotice.Text=if($script:maintenanceHistoryError){'读取修复记录失败。'+$script:maintenanceHistoryError}elseif($script:maintenanceLatestReportIncomplete){
        if($hasReport){'最新修复记录不完整，可打开上一份完整记录。'}else{'最新修复记录不完整。'}
    }
    $historyNotice.Visibility=if($historyNotice.Text){'Visible'}else{'Collapsed'}
    $window.FindName('RepairResultsExpander').Visibility=if($window.FindName('RepairResultsList').Items.Count){'Visible'}else{'Collapsed'}
    $stateTitle=$window.FindName('MaintenanceStateText')
    $stateDetail=$window.FindName('MaintenanceStateDetail')
    $stateTitle.Text=if($script:maintenanceStateJob -or (-not $known -and -not $script:maintenanceStateFailed)){"正在读取 $name 状态…"}elseif($script:maintenanceStateFailed){"$name 状态读取失败"}elseif($backendPending){"$name 后台正在初始化"}elseif($background){"$name 后台仍在运行"}elseif($running){"$name 正在运行"}elseif($writeBlocked){"无法确认 $name 已关闭"}else{"$name 已关闭"}
    $stateTitle.Foreground=$window.FindResource($(if($script:maintenanceStateFailed){'ErrorBrush'}else{'InkBrush'}))
    $stateDetail.Text=if($script:maintenanceStateJob){''}elseif($script:maintenanceStateFailed){$script:maintenanceStateError+"`n"+'可点击“刷新状态”重试。'}elseif(-not $known){''}elseif($running -or $backendPending){'当前可执行只读检查。关闭实例及其后台后可修复。'}elseif($writeBlocked){$script:maintenanceInstance.WriteBlockedReason+"`n"+'可执行只读检查。点击“刷新状态”可重新核对。'}elseif($script:activeInstance.Kind -eq 'isolated'){'修复会备份需要修改的文件，并按需准备启动所需的独立后台。'}else{'修复会备份需要修改的文件。'}
    $stateDetail.Visibility=if($stateDetail.Text){'Visible'}else{'Collapsed'}
}

function Refresh-MaintenanceState {
    param([switch]$SkipHistory)
    if($script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)){return}
    $expanded=$script:maintenanceWindow.FindName('RepairAdvancedOptions').IsExpanded
    try {
        $script:maintenanceStateJob=Start-Job -ScriptBlock {
            param($Root,$ProfileDir,$InspectSharedRuntime,$SkipHistory)
            $ErrorActionPreference='Stop'
            try{
                . (Join-Path $Root 'launcher-core.ps1')
                . (Join-Path $Root 'repair\status.ps1')
                $snapshot=@(Get-Codex1ProcessSnapshot)
                $life=Get-Codex1RepairLifecycleStatus -ProfileDir $ProfileDir -ProcessSnapshot $snapshot
                $shared=$null
                if(-not $life.Running -and -not $life.WriteBlocked -and $InspectSharedRuntime){
                    try {
                        if(@(Get-CodexSharedRuntimeUsers -ProcessSnapshot $snapshot).Count){
                            $shared=[pscustomobject]@{Available=$false;Message='共享文件正在使用。退出占用这些文件的 Codex 实例及其后台后，点击“刷新状态”。'}
                        } else {
                            $package=Get-CodexDesktopPackage
                            . (Join-Path $Root 'repair\shared-contract.ps1')
                            $null=Get-Codex1SharedRuntimeContract -Package $package
                            $shared=[pscustomobject]@{Available=$true;Message='共用的 CLI、Node 或搜索组件损坏时使用。执行前会再次核对占用。'}
                        }
                    } catch {
                        $shared=[pscustomobject]@{Available=$false;Message=$_.Exception.Message}
                    }
                }
                $latestIncomplete=$false
                $history=$null;$historyError=''
                if(-not $SkipHistory){
                    try{$history=Get-Codex1RepairHistory -ProfileDir $ProfileDir -Limit 1 -LatestIncomplete ([ref]$latestIncomplete)}
                    catch{$historyError=$_.Exception.Message}
                }
                [pscustomobject]@{ExitCode=0;Instance=$life;SharedRuntime=$shared;HistoryRead=-not $SkipHistory;History=$history;HistoryError=$historyError;LatestReportIncomplete=$latestIncomplete}
            }catch{[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}}
        } -ArgumentList $script:maintenanceProjectRoot,$script:activeInstance.ProfileDir,$expanded,([bool]$SkipHistory)
    } catch {
        $script:maintenanceStateFailed=$true
        $script:maintenanceInstance=$null;$script:maintenanceForceTargets=@()
        $script:maintenanceSharedRuntimeState=$null
        $script:maintenanceStateError=$_.Exception.Message
        Update-LauncherControls
        return
    }
    Update-LauncherControls
    $script:jobTimer.Start()
}

function Invoke-MaintenanceAction {
    param([ValidateSet('Close','Repair','Restart')][string]$Kind,[switch]$CheckOnly)
    if($script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)){return}
    if($Kind -eq 'Repair' -and -not $script:maintenanceWindow.FindName('RepairInstanceButton').IsEnabled){return}
    if($Kind -eq 'Restart' -and ($null -eq $script:maintenanceInstance -or -not $script:maintenanceInstance.Running -or ($script:launcherTasks -and (Get-LauncherTaskState).BackendPending) -or $script:maintenanceInstance.Status -eq 'initializing' -or -not $candidateList.SelectedItem -or -not $candidateList.SelectedItem.IsSelectable -or -not $candidateList.SelectedItem.EnvironmentId)){return}
    if($Kind -eq 'Close' -and -not $script:maintenanceInstance.Running -and -not @($script:maintenanceForceTargets).Count){return}
    $environmentId=if($candidateList.SelectedItem){$candidateList.SelectedItem.EnvironmentId}else{''}
    $forceTargets=@($script:maintenanceForceTargets)
    $basic=$true
    $zone=if($candidateList.SelectedItem.TimeZone){$candidateList.SelectedItem.TimeZone}else{'America/Los_Angeles'}
    $backgroundExit=$Kind -eq 'Close' -and [bool]$script:maintenanceInstance.BackgroundOnly
    $readOnly=$Kind -eq 'Repair' -and ($CheckOnly -or $script:maintenanceInstance.Running -or $script:maintenanceInstance.WriteBlocked)
    $useOptions=$Kind -eq 'Repair' -and -not $readOnly -and $script:maintenanceWindow.FindName('RepairAdvancedOptions').IsExpanded
    $sandboxCheck=$script:maintenanceWindow.FindName('RepairSandboxCheck')
    $sharedCheck=$script:maintenanceWindow.FindName('RepairSharedRuntimeCheck')
    $sandbox=$useOptions -and $sandboxCheck.IsEnabled -and [bool]$sandboxCheck.IsChecked
    $shared=$useOptions -and $sharedCheck.IsEnabled -and [bool]$sharedCheck.IsChecked
    $buildAdapter=$false
    $script:maintenanceAction=$Kind
    $script:maintenanceContext=[pscustomobject]@{Name=$script:activeInstance.Name;ProfileDir=$script:activeInstance.ProfileDir;Kind=$script:activeInstance.Kind;BackgroundExit=$backgroundExit;EnvironmentId=$environmentId;ReadOnly=$readOnly}
    $name=$script:activeInstance.Name
    $title=if($Kind -eq 'Close'){
        if($forceTargets.Count -or $script:maintenanceInstance.BackgroundOnly){"正在退出 $name 后台…"}else{"正在关闭 $name…"}
    }elseif($Kind -eq 'Restart'){"正在重启 $name…"}elseif($readOnly){"正在检查 $name…"}else{"正在检查并修复 $name…"}
    $script:maintenanceProgressSignature=''
    if($Kind -eq 'Repair'){
        $script:maintenanceInformationCount=0
        $script:maintenanceWindow.FindName('RepairLogExpander').IsExpanded=$false
        $script:maintenanceWindow.FindName('RepairLogBox').Clear()
        Add-LauncherRepairLog "$title`n资料目录：$($script:activeInstance.ProfileDir)"
        $script:maintenanceWindow.FindName('RepairProgressText').Text='准备检查'
        $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Visible'
        $bar=$script:maintenanceWindow.FindName('RepairProgressBar')
        $bar.Foreground=$script:maintenanceWindow.FindResource('AccentBrush')
        $bar.Visibility='Visible'
    }else{
        $bar=$script:maintenanceWindow.FindName('PowerProgressBar')
        $bar.Visibility='Visible'
    }
    $bar.IsIndeterminate=$true;$bar.Value=0
    Set-MaintenanceFeedback -Title $title -Detail $script:activeInstance.ProfileDir -Power:($Kind -ne 'Repair')
    try {
        $script:maintenanceJob=Start-Job -ScriptBlock {
            param($Root,$Kind,$EnvironmentId,$ForceTargets,$RepairSandbox,$ProfileDir,$InstanceName,$InstanceKind,$BackgroundExit,$RepairSharedRuntime,$BuildAdapter,$Basic,$Zone,$ReadOnly)
            $ErrorActionPreference='Stop'
            try{
                . (Join-Path $Root 'launcher-core.ps1')
                $data=if($Kind -in @('Close','Restart')){
                    if ($Kind -eq 'Restart') {
                        # Validate this version before closing a working instance.
                        $null=Get-CodexLaunchPlan -ProfileDir $ProfileDir -TimeZone $Zone -Basic:$Basic -PrepareRequiredSandbox -EnvironmentId $EnvironmentId
                    }
                    Write-Progress -Id 20 -Activity '关闭与重启' -Status "正在退出 $InstanceName" -PercentComplete -1
                    if($Kind -eq 'Close' -and @($ForceTargets).Count){
                        Close-Codex1Instance -ProfileDir $ProfileDir -Force -ForceTargets $ForceTargets
                    }else{
                        $closed=Close-Codex1Instance -ProfileDir $ProfileDir
                        if(($BackgroundExit -or $Kind -eq 'Restart') -and $closed.Status -eq 'needs_force' -and @($closed.ForceTargets).Count){
                            $closed=Close-Codex1Instance -ProfileDir $ProfileDir -Force -ForceTargets $closed.ForceTargets
                        }
                        if($Kind -eq 'Restart' -and $closed.Status -in @('closed','not_running')){
                            Write-Progress -Id 20 -Activity '关闭与重启' -Status "$InstanceName 已退出，正在准备启动" -PercentComplete -1
                            $started=& (Join-Path $Root 'start-codex1.ps1') -ProfileDir $ProfileDir -EnvironmentId $EnvironmentId -Start -Basic:$Basic
                            if(-not $started.TimeZone){throw '实例已退出，重新启动未返回有效结果。请在“启动”页重试。'}
                            [pscustomobject]@{Status=$(if($started.Status -eq 'pending'){'restart_pending'}else{'restarted'});Launch=$started}
                        }else{$closed}
                    }
                }else{
                    . (Join-Path $Root 'repair\core.ps1')
                    Invoke-Codex1Repair -ProfileDir $ProfileDir -InstanceName $InstanceName -EnvironmentId $EnvironmentId -RepairSandbox:$RepairSandbox -RepairSharedRuntime:$RepairSharedRuntime -BuildAdapter:$BuildAdapter -ReadOnly:$ReadOnly
                }
                [pscustomobject]@{ExitCode=0;Data=$data}
            }catch{[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}}
        } -ArgumentList $script:maintenanceProjectRoot,$Kind,$environmentId,$forceTargets,$sandbox,$script:activeInstance.ProfileDir,$script:activeInstance.Name,$script:activeInstance.Kind,$backgroundExit,$shared,$buildAdapter,$basic,$zone,$readOnly
    } catch {
        $detail=ConvertTo-LauncherErrorDetail $_.Exception.Message
        $title="$name 操作未启动"
        Set-MaintenanceFeedback -Title $title -Detail $detail -Kind Error -Power:($Kind -ne 'Repair')
        $bar.IsIndeterminate=$false
        if($Kind -eq 'Repair'){
            $bar.Foreground=$script:maintenanceWindow.FindResource('ErrorBrush')
            $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Collapsed'
            Add-LauncherRepairLog "$title`n$detail"
            $bar.Visibility='Collapsed'
            $script:maintenanceWindow.UpdateLayout()
            $script:maintenanceWindow.FindName('MaintenanceStatusText').BringIntoView()
        }else{$bar.Visibility='Collapsed'}
        $script:maintenanceAction=$null;$script:maintenanceContext=$null
        Update-LauncherControls
        return
    }
    if($Kind -eq 'Repair'){Reset-LauncherRepairOptions}
    Update-LauncherControls
    $script:jobTimer.Start()
}

function Complete-MaintenanceJobs {
    Update-MaintenanceProgress
    if($script:maintenanceStateJob -and $script:maintenanceStateJob.State -in @('Completed','Failed','Stopped')){
        $job=$script:maintenanceStateJob
        $receiveErrors=@()
        $result=try{Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable receiveErrors|Where-Object {$_.PSObject.Properties['ExitCode']}|Select-Object -Last 1}catch{$receiveErrors+=$_}
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        $script:maintenanceStateJob=$null
        if($job.State -eq 'Completed' -and $result -and $result.ExitCode -eq 0 -and $result.Instance -and $result.Instance.PSObject.Properties['Running']){
            $script:maintenanceStateFailed=$false
            $script:maintenanceStateError=''
            $script:maintenanceInstance=$result.Instance
            $script:maintenanceSharedRuntimeState=$result.SharedRuntime
            if(-not $script:maintenanceInstance.Running){$script:maintenanceForceTargets=@()}
            if($result.HistoryRead){
                $script:maintenanceHistoryError=$result.HistoryError
                if(-not $result.HistoryError){
                    $script:maintenanceLatestReportIncomplete=[bool]$result.LatestReportIncomplete
                    $script:maintenanceReportDirectory=$result.History.ReportDirectory
                }
            }
        }else{
            $script:maintenanceStateFailed=$true
            $script:maintenanceInstance=$null
            $script:maintenanceForceTargets=@()
            $script:maintenanceSharedRuntimeState=$null
            $reason=@($result.Output;$job.StateInfo.Reason.Message;$job.ChildJobs|ForEach-Object {$_.StateInfo.Reason.Message};$receiveErrors|ForEach-Object {$_.Exception.Message})|Where-Object {$_}|Select-Object -First 1
            $script:maintenanceStateError=if($reason){ConvertTo-LauncherErrorDetail -Raw $reason}else{'后台任务未返回实例状态。'}
        }
    }
    if($script:maintenanceJob -and $script:maintenanceJob.State -in @('Completed','Failed','Stopped')){
        $results=@(Receive-Job -Job $script:maintenanceJob -ErrorAction SilentlyContinue|Select-Object -Last 1)
        Remove-Job -Job $script:maintenanceJob -Force -ErrorAction SilentlyContinue
        $script:maintenanceJob=$null
        $context=$script:maintenanceContext
        $name=$context.Name
        $data=$null
        if ($script:maintenanceAction -eq 'Restart') {
            (Get-LauncherTaskState).SandboxRepairRequired = $results.Count -and $results[0].ExitCode -ne 0 -and (Test-LauncherSandboxRepairRequired $results[0].Output)
        }
        if($results.Count -and $results[0].ExitCode -eq 0){
            $data=$results[0].Data
            if($script:maintenanceAction -in @('Close','Restart')){
                $script:maintenanceForceTargets=@()
                if($script:maintenanceAction -eq 'Restart' -and $data.Status -eq 'restart_pending'){
                    Set-MaintenanceFeedback -Title "$name 窗口已打开" -Detail $context.ProfileDir -Power
                    Set-LauncherBackendPending -LaunchResult $data.Launch
                }elseif($script:maintenanceAction -eq 'Restart' -and $data.Status -eq 'restarted'){
                    $title=if($data.Launch.LaunchMode -eq 'enhanced'){"$name 已增强重启"}else{"$name 已重启"}
                    $detail=if($data.Launch.LaunchMode -eq 'basic'){'使用基础后台和系统时区。'}elseif($data.Launch.LaunchMode -eq 'portable'){'使用官方后台和本机网络。'}else{"$($data.Launch.GeoIp) · $($data.Launch.TimeZone)"}
                    Set-MaintenanceFeedback -Title $title -Detail "$($context.ProfileDir)`n$detail" -Kind Success -Power
                    Reset-LauncherRunState
                    $script:maintenanceInstance=$null
                }elseif($data.Status -eq 'needs_force'){
                    $script:maintenanceForceTargets=@($data.ForceTargets)
                    $title=if($script:maintenanceAction -eq 'Restart'){"$name 重启未完成"}else{"$name 仍在后台运行"}
                    Set-MaintenanceFeedback -Title $title -Detail "$($context.ProfileDir)`n$($data.Message)`n请核对状态后再次操作。" -Kind Error -Power
                }else{
                    Set-MaintenanceFeedback -Title "$name 已关闭" -Detail "$($context.ProfileDir)`n$($data.Message)" -Kind Success -Power
                    $script:maintenanceInstance=[pscustomobject]@{Running=$false}
                }
            }else{
                if ($data.Results | Where-Object { $_.Name -eq '实际时区后台' -and $_.RequiredForLaunch -eq $true -and $_.State -in @('ok','fixed') }) {
                    (Get-LauncherTaskState).SandboxRepairRequired = $false
                }
                $labels=@{ok='正常';fixed='已修复';attention='待处理';failed='失败';skipped='未执行'}
                $items=@($data.Results|ForEach-Object{[pscustomobject]@{Name=$_.Name;StateLabel=$labels[[string]$_.State];Message=$_.Message}})
                $script:maintenanceWindow.FindName('RepairResultsList').ItemsSource=$items
                if($data.ReportDirectory){
                    $script:maintenanceReportDirectory=$data.ReportDirectory
                    $script:maintenanceLatestReportIncomplete=$false
                    $script:maintenanceHistoryError=''
                }
                $title=switch($data.Status){'completed'{"$name 检查与修复完成"};'attention'{"$name 检查完成，有项目待处理"};default{"$name 修复未完成"}}
                if($data.ReadOnly){
                    if($data.Status -eq 'completed'){$title="$name 检查完成"}
                    if($data.Status -eq 'failed'){$title="$name 检查未完成"}
                }
                $detail="已修复 $($data.FixedCount) 项，待处理 $($data.PendingCount) 项。"
                if($data.ReadOnly){$detail="本次仅检查，待处理 $($data.PendingCount) 项。"}
                if(-not $data.ReadOnly){foreach($failure in @($data.Results|Where-Object {$_.State -eq 'failed' -or ($_.State -eq 'attention' -and $_.Name -in @('实际时区后台','官方备用组件','桌面共享运行文件','Windows 沙盒','线路连接'))})){Write-AssistantErrorEvent -ProfileDir $context.ProfileDir -ErrorText ([string]$failure.Message) -Source '维护修复'}}
                Set-MaintenanceFeedback -Title $title -Detail $detail -Kind $(if($data.Status -eq 'completed'){'Success'}else{'Error'})
                $bar=$script:maintenanceWindow.FindName('RepairProgressBar')
                $bar.IsIndeterminate=$false
                $bar.Visibility='Collapsed'
                if($data.Status -ne 'failed'){$bar.Value=100}
                $bar.Foreground=$script:maintenanceWindow.FindResource($(if($data.Status -eq 'completed'){'SuccessBrush'}else{'ErrorBrush'}))
                $script:maintenanceWindow.FindName('RepairProgressText').Text=$title
                $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Collapsed'
                Add-LauncherRepairLog "$title · $detail"
                $script:maintenanceWindow.FindName('RepairResultsExpander').IsExpanded=$data.PendingCount -gt 0
            }
        }else{
            $script:maintenanceForceTargets=@()
            $detail=if($results.Count){ConvertTo-LauncherErrorDetail -Raw $results[0].Output}else{'后台任务未返回结果。'}
            if($script:maintenanceAction -eq 'Repair' -and $script:maintenanceWindow.FindName('RepairResultsList').Items.Count){$detail+="`n下方保留上次检查结果。"}
            $title=if($script:maintenanceAction -eq 'Restart'){"$name 重启未完成"}else{"$name 操作未完成"}
            $feedbackDetail=if($script:maintenanceAction -eq 'Repair'){$detail}else{"$($context.ProfileDir)`n$detail"}
            Set-MaintenanceFeedback -Title $title -Detail $feedbackDetail -Kind Error -Power:($script:maintenanceAction -ne 'Repair')
            if($script:maintenanceAction -eq 'Repair'){
                $script:maintenanceWindow.FindName('RepairProgressBar').IsIndeterminate=$false
                $script:maintenanceWindow.FindName('RepairProgressBar').Visibility='Collapsed'
                $script:maintenanceWindow.FindName('RepairProgressBar').Foreground=$script:maintenanceWindow.FindResource('ErrorBrush')
                $script:maintenanceWindow.FindName('RepairProgressText').Text=$title
                $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Collapsed'
                Add-LauncherRepairLog "$title`n$detail"
            }
        }
        $script:maintenanceWindow.FindName('PowerProgressBar').Visibility='Collapsed'
        $skipHistory=$script:maintenanceAction -ne 'Repair' -or $context.ReadOnly -or $data.ReadOnly -or [bool]$data.ReportDirectory
        $script:maintenanceAction=$null
        if ($script:maintenanceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'repair') { Refresh-MaintenanceState -SkipHistory:$skipHistory }
        else {
            Reset-LauncherRunState
            if ($script:runStateTimer) { Update-LauncherRunState }
        }
    }
    if($script:maintenanceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'repair' -and $null -eq $script:maintenanceInstance -and -not $script:maintenanceStateFailed -and -not $script:launchJob -and -not $script:refreshJob -and -not (Test-MaintenanceBusy)){Refresh-MaintenanceState}
}

function Initialize-LauncherMaintenance {
    param($Window)
    $script:maintenanceWindow=$Window
    $script:maintenanceProjectRoot=Split-Path -Parent $PSScriptRoot
    $script:maintenanceJob=$null;$script:maintenanceStateJob=$null;$script:maintenanceAction=$null;$script:maintenanceContext=$null
    $script:maintenanceInstance=$null;$script:maintenanceStateFailed=$false;$script:maintenanceForceTargets=@();$script:maintenanceReportDirectory=$null
    Reset-LauncherRepairProgress
    $Window.FindName('CloseInstanceButton').Add_Click({Invoke-MaintenanceAction -Kind Close})
    $Window.FindName('RestartInstanceButton').Add_Click({Invoke-MaintenanceAction -Kind Restart})
    $Window.FindName('RepairInstanceButton').Add_Click({Invoke-MaintenanceAction -Kind Repair})
    $Window.FindName('CheckInstanceButton').Add_Click({param($sender,$event);if($sender.IsEnabled){Invoke-MaintenanceAction -Kind Repair -CheckOnly}})
    $Window.FindName('RepairAdvancedOptions').Add_Expanded({
        param($sender,$event)
        if($event.Source -ne $sender){return}
        if(-not $sender.IsEnabled){$sender.IsExpanded=$false;return}
        if(-not $script:maintenanceSharedRuntimeState){Refresh-MaintenanceState -SkipHistory}
        $sender.UpdateLayout()
        $sender.BringIntoView()
    })
    $Window.FindName('RepairAdvancedOptions').Add_Collapsed({
        param($sender,$event)
        if($event.Source -eq $sender){Reset-LauncherRepairOptions}
    })
    $Window.FindName('OpenRepairReportButton').Add_Click({
        try{if(-not (Test-Path -LiteralPath $script:maintenanceReportDirectory -PathType Container)){throw '修复记录目录不存在，请重新检查。'};Invoke-Item -LiteralPath $script:maintenanceReportDirectory}
        catch{Set-MaintenanceFeedback -Title '无法打开修复记录' -Detail $_.Exception.Message -Kind Error}
    })
    $Window.FindName('WorkspaceTabs').Add_SelectionChanged({
        param($sender,$event)
        if($event.Source -ne $sender){return}
        Update-LauncherControls
        if($sender.SelectedItem.Tag -eq 'repair'){Refresh-MaintenanceState}
        else{
            Reset-LauncherRepairOptions
            $script:maintenanceSharedRuntimeState=$null
            if($sender.SelectedItem.Tag -eq 'launch' -and -not $script:instanceCandidatesLoaded){Restore-LauncherConfiguration}
        }
    })
    $Window.Add_Closing({param($sender,$event)
        if($script:maintenanceJob){
            $event.Cancel=$true
            $power=$script:maintenanceAction -ne 'Repair'
            $script:maintenanceWindow.FindName('WorkspaceTabs').SelectedValue=if($power){'launch'}else{'repair'}
            Set-MaintenanceFeedback -Title "$($script:maintenanceContext.Name) 操作正在进行" -Detail "$($script:maintenanceContext.ProfileDir)`n本次操作完成后即可关闭助手。" -Power:$power
            $script:maintenanceWindow.UpdateLayout()
            $script:maintenanceWindow.FindName($(if($power){'PowerDetail'}else{'MaintenanceDetail'})).BringIntoView()
        }
    })
}
