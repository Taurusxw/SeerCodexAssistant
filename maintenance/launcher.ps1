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
    if($Power -and $Kind -eq 'Error' -and $script:maintenanceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'runtime'){$script:maintenanceWindow.FindName('PowerFeedbackPanel').BringIntoView()}
}

function Reset-LauncherRepairProgress {
    $script:maintenanceLogStarted=$false
    $script:maintenanceInformationCount=0
    $script:maintenanceProgressSignature=''
    $script:powerHasAction=$false
    $script:maintenanceWindow.FindName('RepairLogBox').Text='尚无检查日志。'
    $script:maintenanceWindow.FindName('RepairProgressText').Text='等待开始'
    $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Visible'
    $bar=$script:maintenanceWindow.FindName('RepairProgressBar')
    $bar.Value=0;$bar.IsIndeterminate=$false
    $bar.Foreground=$script:maintenanceWindow.FindResource('AccentBrush')
    $script:maintenanceWindow.FindName('RepairResultsExpander').IsExpanded=$false
    $script:maintenanceWindow.FindName('PowerProgressBar').Visibility='Collapsed'
}

function Add-LauncherRepairLog {
    param([string]$Text)
    if([string]::IsNullOrWhiteSpace($Text)){return}
    $box=$script:maintenanceWindow.FindName('RepairLogBox')
    $follow=$box.VerticalOffset -ge $box.ExtentHeight-$box.ViewportHeight-2
    $box.AppendText($Text.TrimEnd()+"`r`n")
    if($follow){$box.ScrollToEnd()}
}

function Update-MaintenanceProgress {
    if(-not $script:maintenanceJob){return}
    if($script:maintenanceAction -eq 'Repair'){
        $messages=@($script:maintenanceJob.ChildJobs|ForEach-Object {$_.Information})
        for($i=$script:maintenanceInformationCount;$i -lt $messages.Count;$i++){
            Add-LauncherRepairLog ([string]$messages[$i].MessageData)
        }
        $script:maintenanceInformationCount=$messages.Count
    }
    $records=@($script:maintenanceJob.ChildJobs|ForEach-Object {$_.Progress}|Where-Object {$_.RecordType -ne 'Completed'})
    if($records.Count){
        $record=$records[-1]
        if($record.StatusDescription -cne $script:maintenanceProgressSignature){
            $script:maintenanceProgressSignature=$record.StatusDescription
            if($script:maintenanceAction -eq 'Repair'){
                $script:maintenanceWindow.FindName('RepairProgressText').Text=$record.StatusDescription
                if($record.ActivityId -eq 10){Add-LauncherRepairLog $record.StatusDescription}
            }else{
                $script:maintenanceWindow.FindName('PowerDetail').Text=$script:maintenanceContext.ProfileDir+"`n"+$record.StatusDescription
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
    $duplicate=$running -and $script:maintenanceInstance.RootCount -gt 1
    $window.FindName('InstanceStateText').Text=if(-not $known){'状态未读取'}elseif($duplicate){"重复启动（$($script:maintenanceInstance.RootCount) 个）"}elseif($background){'后台运行'}elseif($running){'运行中'}else{'已关闭'}
    $window.FindName('InstanceStateDetail').Text=if(-not $known){"读取 $name 的窗口与后台状态。"}elseif($duplicate){"当前有 $($script:maintenanceInstance.RootCount) 个 $name 进程。关闭 $name 会结束这些进程及其任务。"}elseif($background){"$name 已无可见窗口。退出后台会结束此实例及其正在执行的任务。"}elseif($running){"关闭操作仅针对 $name；当前任务会随该实例退出。"}else{"$name 已关闭，可以检查修复。"}
    $window.FindName('MaintenanceHeading').Text="$name 检查与修复"
    $window.FindName('MaintenanceIntro').Text='检查运行文件、配置、会话、登录与代理。修复前会自动备份。'
    $close=$window.FindName('CloseInstanceButton')
    $close.IsEnabled=-not $LauncherBusy -and ($running -or @($script:maintenanceForceTargets).Count -gt 0)
    $close.Content=if(@($script:maintenanceForceTargets).Count -or $background){"退出 $name 后台"}else{"关闭 $name"}
    [Windows.Automation.AutomationProperties]::SetName($close,[string]$close.Content)
    $close.ToolTip="$name`n$($script:activeInstance.ProfileDir)"
    $candidate=$candidateList.SelectedItem
    $restart=$window.FindName('RestartInstanceButton')
    $restart.Content="重启 $name"
    $restart.IsEnabled=-not $LauncherBusy -and $running -and $null -ne $candidate -and $candidate.IsSelectable -and [bool]$candidate.EnvironmentId
    [Windows.Automation.AutomationProperties]::SetName($restart,[string]$restart.Content)
    $window.FindName('RestartEnvironmentText').Text=if($candidate){"$($candidate.Label) · $($timeZoneBox.Text)"}else{'请先在“启动”页选择套装。'}
    $repair=$window.FindName('RepairInstanceButton')
    $repair.Content=if($running){'仅检查'}else{'检查并修复'}
    $repair.IsEnabled=-not $LauncherBusy -and $known
    [Windows.Automation.AutomationProperties]::SetName($repair,"$($repair.Content) $name")
    $window.FindName('RepairSandboxCheck').IsEnabled=-not $LauncherBusy -and $known -and -not $running
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('RepairSandboxCheck'),"修复 $name Windows 沙盒")
    $window.FindName('RepairSharedRuntimeCheck').IsEnabled=-not $LauncherBusy -and $known -and -not $running
    $window.FindName('BuildAdapterCheck').IsEnabled=-not $LauncherBusy -and $known -and -not $running
    [Windows.Automation.AutomationProperties]::SetName($window.FindName('OpenRepairReportButton'),"查看 $name 修复记录")
    $window.FindName('OpenRepairReportButton').IsEnabled=-not $LauncherBusy -and -not [string]::IsNullOrWhiteSpace($script:maintenanceReportDirectory)
    if(-not $script:maintenanceLogStarted -and -not $script:maintenanceStateFailed){
        $title=if(-not $known){'等待实例状态'}elseif($running){"$name 运行中，可以检查"}else{"$name 已关闭，可以检查修复"}
        $detail=if($running){'本次检查保持实例运行；需要替换文件的项目会列为待处理。'}else{$script:activeInstance.ProfileDir}
        Set-MaintenanceFeedback -Title $title -Detail $detail
    }
    if(-not $script:powerHasAction -and -not $script:maintenanceStateFailed){
        Set-MaintenanceFeedback -Title $(if(-not $known){'等待实例状态'}elseif($running){'选择关闭或重启'}else{"$name 已关闭"}) -Detail $(if($running){'关闭窗口后若仍驻留托盘，可继续退出后台。重启会退出此实例并重新打开。'}else{'可在“启动”页选择套装并启动。'}) -Power
    }
}

function Refresh-MaintenanceState {
    if($script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)){return}
    $script:maintenanceStateFailed=$false
    try {
        $script:maintenanceStateJob=Start-Job -ScriptBlock {
            param($Root,$ProfileDir)
            $ErrorActionPreference='Stop'
            try{
                . (Join-Path $Root 'launcher-core.ps1')
                . (Join-Path $Root 'repair\core.ps1')
                $history=Get-Codex1RepairHistory -ProfileDir $ProfileDir -Limit 1 | Select-Object -First 1
                [pscustomobject]@{ExitCode=0;Instance=(Get-Codex1LifecycleStatus -ProfileDir $ProfileDir);History=$history}
            }catch{[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}}
        } -ArgumentList $script:maintenanceProjectRoot,$script:activeInstance.ProfileDir
    } catch {
        $script:maintenanceStateFailed=$true
        $script:maintenanceInstance=$null;$script:maintenanceForceTargets=@()
        Set-MaintenanceFeedback -Title "$($script:activeInstance.Name) 状态读取失败" -Detail $_.Exception.Message -Kind Error -Power:($script:maintenanceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'runtime')
        Update-LauncherControls
        return
    }
    Update-LauncherControls
    $script:jobTimer.Start()
}

function Invoke-MaintenanceAction {
    param([ValidateSet('Close','Repair','Restart')][string]$Kind)
    if($script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)){return}
    if($Kind -eq 'Repair' -and $null -eq $script:maintenanceInstance){return}
    if($Kind -eq 'Restart' -and ($null -eq $script:maintenanceInstance -or -not $script:maintenanceInstance.Running -or -not $candidateList.SelectedItem -or -not $candidateList.SelectedItem.IsSelectable -or -not $candidateList.SelectedItem.EnvironmentId)){return}
    if($Kind -eq 'Close' -and -not $script:maintenanceInstance.Running -and -not @($script:maintenanceForceTargets).Count){return}
    $environmentId=if($candidateList.SelectedItem){$candidateList.SelectedItem.EnvironmentId}else{''}
    $forceTargets=@($script:maintenanceForceTargets)
    $backgroundExit=$Kind -eq 'Close' -and [bool]$script:maintenanceInstance.BackgroundOnly
    $sandbox=[bool]$script:maintenanceWindow.FindName('RepairSandboxCheck').IsChecked
    $shared=[bool]$script:maintenanceWindow.FindName('RepairSharedRuntimeCheck').IsChecked
    $buildCheck=$script:maintenanceWindow.FindName('BuildAdapterCheck')
    $buildAdapter=$Kind -eq 'Repair' -and $buildCheck.IsEnabled -and [bool]$buildCheck.IsChecked
    if($buildAdapter){$buildCheck.IsChecked=$false}
    $script:maintenanceAction=$Kind
    $script:maintenanceContext=[pscustomobject]@{Name=$script:activeInstance.Name;ProfileDir=$script:activeInstance.ProfileDir;Kind=$script:activeInstance.Kind;BackgroundExit=$backgroundExit;EnvironmentId=$environmentId}
    $name=$script:activeInstance.Name
    $title=if($Kind -eq 'Close'){
        if($forceTargets.Count -or $script:maintenanceInstance.BackgroundOnly){"正在退出 $name 后台…"}else{"正在关闭 $name…"}
    }elseif($Kind -eq 'Restart'){"正在重启 $name…"}elseif($script:maintenanceInstance.Running){"正在检查 $name…"}else{"正在检查并修复 $name…"}
    $script:maintenanceProgressSignature=''
    if($Kind -eq 'Repair'){
        $script:maintenanceLogStarted=$true
        $script:maintenanceInformationCount=0
        $script:maintenanceWindow.FindName('RepairLogBox').Clear()
        Add-LauncherRepairLog "$title`n资料目录：$($script:activeInstance.ProfileDir)"
        $script:maintenanceWindow.FindName('RepairProgressText').Text='准备检查'
        $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Visible'
        $bar=$script:maintenanceWindow.FindName('RepairProgressBar')
        $bar.Foreground=$script:maintenanceWindow.FindResource('AccentBrush')
    }else{
        $script:powerHasAction=$true
        $bar=$script:maintenanceWindow.FindName('PowerProgressBar')
        $bar.Visibility='Visible'
    }
    $bar.IsIndeterminate=$true;$bar.Value=0
    Set-MaintenanceFeedback -Title $title -Detail $script:activeInstance.ProfileDir -Power:($Kind -ne 'Repair')
    try {
        $script:maintenanceJob=Start-Job -ScriptBlock {
            param($Root,$Kind,$EnvironmentId,$ForceTargets,$RepairSandbox,$ProfileDir,$InstanceName,$InstanceKind,$BackgroundExit,$RepairSharedRuntime,$BuildAdapter)
            $ErrorActionPreference='Stop'
            try{
                . (Join-Path $Root 'launcher-core.ps1')
                $data=if($Kind -in @('Close','Restart')){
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
                            $started=& (Join-Path $Root 'start-codex1.ps1') -ProfileDir $ProfileDir -EnvironmentId $EnvironmentId -Start
                            if(-not $started.TimeZone){throw '实例已退出，重新启动未返回有效结果。请在“启动”页重试。'}
                            [pscustomobject]@{Status='restarted';Launch=$started}
                        }else{$closed}
                    }
                }else{
                    . (Join-Path $Root 'repair\core.ps1')
                    Invoke-Codex1Repair -ProfileDir $ProfileDir -InstanceName $InstanceName -EnvironmentId $EnvironmentId -RepairSandbox:$RepairSandbox -RepairSharedRuntime:$RepairSharedRuntime -BuildAdapter:$BuildAdapter
                }
                [pscustomobject]@{ExitCode=0;Data=$data}
            }catch{[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}}
        } -ArgumentList $script:maintenanceProjectRoot,$Kind,$environmentId,$forceTargets,$sandbox,$script:activeInstance.ProfileDir,$script:activeInstance.Name,$script:activeInstance.Kind,$backgroundExit,$shared,$buildAdapter
    } catch {
        $detail=ConvertTo-LauncherErrorDetail $_.Exception.Message
        $title="$name 操作未启动"
        Set-MaintenanceFeedback -Title $title -Detail $detail -Kind Error -Power:($Kind -ne 'Repair')
        $bar.IsIndeterminate=$false
        if($Kind -eq 'Repair'){
            $bar.Foreground=$script:maintenanceWindow.FindResource('ErrorBrush')
            $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Collapsed'
            Add-LauncherRepairLog "$title`n$detail"
            if($buildAdapter){$buildCheck.IsChecked=$true}
            $script:maintenanceWindow.UpdateLayout()
            $script:maintenanceWindow.FindName('MaintenanceStatusText').BringIntoView()
        }else{$bar.Visibility='Collapsed'}
        $script:maintenanceAction=$null;$script:maintenanceContext=$null
        Update-LauncherControls
        return
    }
    Update-LauncherControls
    $script:jobTimer.Start()
}

function Complete-MaintenanceJobs {
    Update-MaintenanceProgress
    if($script:maintenanceStateJob -and $script:maintenanceStateJob.State -in @('Completed','Failed','Stopped')){
        $results=@(Receive-Job -Job $script:maintenanceStateJob -ErrorAction SilentlyContinue|Select-Object -Last 1)
        Remove-Job -Job $script:maintenanceStateJob -Force -ErrorAction SilentlyContinue
        $script:maintenanceStateJob=$null
        if($results.Count -and $results[0].ExitCode -eq 0){
            $script:maintenanceInstance=$results[0].Instance
            if(-not $script:maintenanceInstance.Running){$script:maintenanceForceTargets=@()}
            if($results[0].History -and $results[0].History.ReportDirectory){$script:maintenanceReportDirectory=$results[0].History.ReportDirectory}
        }else{
            $script:maintenanceStateFailed=$true
            $script:maintenanceInstance=$null
            $script:maintenanceForceTargets=@()
            Set-MaintenanceFeedback -Title "$($script:activeInstance.Name) 状态读取失败" -Detail $(if($results.Count){$results[0].Output}else{'后台任务未返回实例状态。'}) -Kind Error -Power:($script:maintenanceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'runtime')
        }
    }
    if($script:maintenanceJob -and $script:maintenanceJob.State -in @('Completed','Failed','Stopped')){
        $results=@(Receive-Job -Job $script:maintenanceJob -ErrorAction SilentlyContinue|Select-Object -Last 1)
        Remove-Job -Job $script:maintenanceJob -Force -ErrorAction SilentlyContinue
        $script:maintenanceJob=$null
        $context=$script:maintenanceContext
        $name=$context.Name
        if($results.Count -and $results[0].ExitCode -eq 0){
            $data=$results[0].Data
            if($script:maintenanceAction -in @('Close','Restart')){
                $script:maintenanceForceTargets=@()
                if($script:maintenanceAction -eq 'Restart' -and $data.Status -eq 'restarted'){
                    $title=if($data.Launch.LaunchMode -eq 'basic'){"$name 已重启 · 保底模式"}else{"$name 已重启"}
                    $detail=if($data.Launch.LaunchMode -eq 'basic'){'使用官方后端，保留当前账号和独立线路；未启用增强时区适配和模型繁忙重试。'}else{"$($data.Launch.GeoIp) · $($data.Launch.TimeZone)"}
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
                $labels=@{ok='正常';fixed='已修复';attention='待处理';failed='失败';skipped='未执行'}
                $items=@($data.Results|ForEach-Object{[pscustomobject]@{Name=$_.Name;StateLabel=$labels[[string]$_.State];Message=$_.Message}})
                $script:maintenanceWindow.FindName('RepairResultsList').ItemsSource=$items
                $script:maintenanceWindow.FindName('RepairEmptyText').Visibility=if($items.Count){'Collapsed'}else{'Visible'}
                if($data.ReportDirectory){$script:maintenanceReportDirectory=$data.ReportDirectory}
                $title=switch($data.Status){'completed'{"$name 检查与修复完成"};'attention'{"$name 检查完成，有项目待处理"};default{"$name 修复未完成"}}
                if($data.ReadOnly -and $data.Status -eq 'completed'){$title="$name 检查完成"}
                $detail="已修复 $($data.FixedCount) 项，待处理 $($data.PendingCount) 项。"
                if($data.ReadOnly){$detail="运行中仅检查，待处理 $($data.PendingCount) 项。"}
                if(-not $data.ReadOnly){foreach($failure in @($data.Results|Where-Object {$_.State -eq 'failed' -or ($_.State -eq 'attention' -and $_.Name -in @('实际时区后台','官方备用组件','桌面共享运行文件','Windows 沙盒','线路连接'))})){Write-AssistantErrorEvent -ProfileDir $context.ProfileDir -ErrorText ([string]$failure.Message) -Source '维护修复'}}
                Set-MaintenanceFeedback -Title $title -Detail $detail -Kind $(if($data.Status -eq 'completed'){'Success'}else{'Error'})
                $bar=$script:maintenanceWindow.FindName('RepairProgressBar')
                $bar.IsIndeterminate=$false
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
                $script:maintenanceWindow.FindName('RepairProgressBar').Foreground=$script:maintenanceWindow.FindResource('ErrorBrush')
                $script:maintenanceWindow.FindName('RepairProgressText').Text=$title
                $script:maintenanceWindow.FindName('RepairProgressText').Visibility='Collapsed'
                Add-LauncherRepairLog "$title`n$detail"
            }
        }
        $script:maintenanceWindow.FindName('PowerProgressBar').Visibility='Collapsed'
        $script:maintenanceAction=$null
        Refresh-MaintenanceState
    }
    if($script:maintenanceWindow.FindName('WorkspaceTabs').SelectedItem.Tag -in @('runtime','repair') -and $null -eq $script:maintenanceInstance -and -not $script:maintenanceStateFailed -and -not $script:launchJob -and -not $script:refreshJob -and -not (Test-MaintenanceBusy)){Refresh-MaintenanceState}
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
    $Window.FindName('OpenRepairReportButton').Add_Click({
        try{if(-not (Test-Path -LiteralPath $script:maintenanceReportDirectory -PathType Container)){throw '修复记录目录不存在，请重新检查。'};Invoke-Item -LiteralPath $script:maintenanceReportDirectory}
        catch{Set-MaintenanceFeedback -Title '无法打开修复记录' -Detail $_.Exception.Message -Kind Error}
    })
    $Window.FindName('WorkspaceTabs').Add_SelectionChanged({
        param($sender,$event)
        if($event.Source -ne $sender){return}
        Update-LauncherControls
        if($sender.SelectedItem.Tag -in @('runtime','repair')){Refresh-MaintenanceState}
        elseif($sender.SelectedItem.Tag -eq 'launch' -and -not $script:instanceCandidatesLoaded){Restore-LauncherConfiguration}
    })
    $Window.Add_Closing({param($sender,$event)
        if($script:maintenanceJob){
            $event.Cancel=$true
            $power=$script:maintenanceAction -ne 'Repair'
            $script:maintenanceWindow.FindName('WorkspaceTabs').SelectedValue=if($power){'runtime'}else{'repair'}
            Set-MaintenanceFeedback -Title "$($script:maintenanceContext.Name) 操作正在进行" -Detail "$($script:maintenanceContext.ProfileDir)`n本次操作完成后即可关闭助手。" -Power:$power
            $script:maintenanceWindow.UpdateLayout()
            $script:maintenanceWindow.FindName($(if($power){'PowerDetail'}else{'MaintenanceDetail'})).BringIntoView()
        }
    })
}
