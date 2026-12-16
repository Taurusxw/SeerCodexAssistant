# Background work belongs to the selected profile; switching views never cancels it.
function Initialize-LauncherTasks {
    $script:launcherTasks=@{}
    $script:taskProgressSignature=''
    $script:launchJob=$null;$script:activeAction=$null
    $script:refreshJob=$null
}

function Get-LauncherTaskState {
    param($Instance=$script:activeInstance)
    if (-not $Instance) { return $null }
    if (-not $script:launcherTasks.ContainsKey($Instance.Id)) {
        $script:launcherTasks[$Instance.Id]=[pscustomobject]@{
            Id=$Instance.Id;Name=$Instance.Name;ProfileDir=$Instance.ProfileDir
            LaunchJob=$null;ActiveAction=$null;RefreshJob=$null
            PendingAction=$null;PendingRefresh=$null;Status=$null
            BackendPending=$null
            SandboxRepairRequired=$false
            Phase='';Percent=0;Indeterminate=$false;Kind='Neutral';HasTask=$false
        }
    }
    return $script:launcherTasks[$Instance.Id]
}

function Sync-LauncherTaskContext {
    $state=Get-LauncherTaskState
    $script:launchJob=$state.LaunchJob;$script:activeAction=$state.ActiveAction
    $script:refreshJob=$state.RefreshJob
}

function Test-AnyLauncherTaskBusy {
    return @($script:launcherTasks.Values | Where-Object {$_.LaunchJob -or $_.RefreshJob}).Count -gt 0
}

function Get-LauncherStartingInstances {
    $script:launcherTasks.Values | Where-Object {$_.LaunchJob -and $_.ActiveAction.Launch} | Sort-Object Name
}

function Update-LauncherTaskProgress {
    $closingTaskHint=$window.FindName('ClosingTaskHint')
    if ($closingTaskHint.Visibility -eq 'Visible') {
        $starting=@(Get-LauncherStartingInstances)
        $closingTaskHint.Text=if($starting.Count){($starting.Name -join '、')+' 正在启动。任务结束后即可关闭助手。'}else{''}
        $closingTaskHint.Visibility=if($starting.Count){'Visible'}else{'Collapsed'}
    }
    $rows=@(foreach ($state in @($script:launcherTasks.Values | Sort-Object Id)) {
        if (-not $state.HasTask) { continue }
        $job=if($state.LaunchJob){$state.LaunchJob}else{$state.RefreshJob}
        if ($job) {
            $records=@($job.ChildJobs | ForEach-Object {$_.Progress})
            $record=Get-LauncherSandboxPreparationProgress -Records $records
            if (-not $record) { $record=$records | Where-Object ActivityId -eq 10 | Select-Object -Last 1 }
            if ($record) {
                $state.Phase=$record.StatusDescription
                $state.Percent=[Math]::Max(0,$record.PercentComplete)
                $state.Indeterminate=$record.PercentComplete -lt 0
            }
        }
        [pscustomobject]@{
            Name=$state.Name;Phase=$state.Phase;Percent=$state.Percent;Indeterminate=$state.Indeterminate
            Brush=$(switch($state.Kind){'Error'{'#B42318'};'Success'{'#14734E'};default{'#2463EB'}})
        }
    })
    $signature=ConvertTo-Json -InputObject $rows -Compress
    if ($signature -eq $script:taskProgressSignature) { return }
    $script:taskProgressSignature=$signature
    $window.FindName('TaskProgressList').ItemsSource=$rows
    $window.FindName('TaskProgressList').Visibility=if($rows.Count){'Visible'}else{'Collapsed'}
}

function Refresh-LauncherCandidates {
    param([switch]$Force)
    if ($script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)) { return }
    $state=Get-LauncherTaskState
    $state.HasTask=$true;$state.Phase='读取线路目录';$state.Kind='Busy';$state.Indeterminate=$true
    Set-LauncherStatus -Title '正在读取启动套装…' -Detail '正在读取 Codex 版本和线路来源配置。' -Kind Busy
    try {
        $state.RefreshJob=Start-Job -ScriptBlock {
            param($Root,$ProfileDir,$ForceRefresh)
            $ErrorActionPreference='Stop'
            try {
                . (Join-Path $Root 'launcher-core.ps1')
                $items=@(Get-Codex1EnvironmentCandidates -ProfileDir $ProfileDir -Refresh:$ForceRefresh)
                $version=try{(Get-CodexInstalledVersion -AllowUnknownVersion).Version}catch{''}
                [pscustomobject]@{ExitCode=0;Version=$version;Candidates=$items}
            } catch {[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}}
        } -ArgumentList $script:launcherProjectRoot,$state.ProfileDir,([bool]$Force)
    } catch {
        $state.PendingRefresh=[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}
        Apply-LauncherTaskResults
        Update-LauncherTaskProgress;Update-LauncherControls
        return
    }
    Sync-LauncherTaskContext
    Update-LauncherTaskProgress
    Update-LauncherControls
    $script:jobTimer.Start()
}

function Invoke-LauncherAction {
    param([bool]$Launch,[switch]$KeepScroll)
    if ($script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)) { return }
    if ($Launch -and ((Get-LauncherTaskState).BackendPending -or $script:maintenanceInstance.Status -eq 'initializing')) { return }
    Reset-LauncherRunState
    $candidate=$candidateList.SelectedItem
    if (-not $candidate) {
        Set-LauncherStatus -Title '请选择启动套装' -Detail '请确认所选线路来源和地区配置后刷新。' -Kind Error
        return
    }
    if (-not $candidate.EnvironmentId -or -not $candidate.IsSelectable) {
        Set-LauncherStatus -Title '套装配置不可用' -Detail '请刷新后重新选择线路。' -Kind Error
        return
    }
    $basic=$true
    $state=Get-LauncherTaskState
    $state.ActiveAction=[pscustomobject]@{Launch=$Launch;Basic=[bool]$Basic;Label=$candidate.Label;EnvironmentId=$candidate.EnvironmentId;InstanceName=$state.Name;ProfileDir=$state.ProfileDir;KeepScroll=[bool]$KeepScroll}
    $state.HasTask=$true;$state.Phase=if($Launch){'准备启动环境'}else{'检测线路出口与时区'}
    $state.Kind='Busy';$state.Indeterminate=$true;$state.Percent=0
    $actionText=if($Launch){"正在配置套装并启动 $($state.Name)…"}else{'正在检测线路出口与时区…'}
    Set-LauncherStatus -Title $actionText -Detail $candidate.Label -Kind Busy -Reveal:(-not $KeepScroll)
    try {
        $state.LaunchJob=Start-Job -ScriptBlock {
            param($Root,$EnvironmentId,$ShouldLaunch,$ProfileDir,$Basic)
            $ErrorActionPreference='Stop'
            try {
                Write-Progress -Id 10 -Activity '启动环境' -Status '读取实例配置' -PercentComplete -1
                . (Join-Path $Root 'launcher-core.ps1')
                $data=if($ShouldLaunch){
                    & (Join-Path $Root 'start-codex1.ps1') -ProfileDir $ProfileDir -EnvironmentId $EnvironmentId -Start -Basic:$Basic
                }else{
                    Test-Codex1Environment -ProfileDir $ProfileDir -EnvironmentId $EnvironmentId
                }
                [pscustomobject]@{ExitCode=0;Data=$data;Output=''}
            } catch {[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}}
        } -ArgumentList $script:launcherProjectRoot,$candidate.EnvironmentId,$Launch,$state.ProfileDir,([bool]$Basic)
    } catch {
        $state.PendingAction=[pscustomobject]@{ExitCode=1;Output=$_.Exception.Message}
        Apply-LauncherTaskResults
        Update-LauncherTaskProgress;Update-LauncherControls
        return
    }
    if($Launch){
        $window.FindName('PowerFeedbackPanel').Visibility='Collapsed'
        $script:maintenanceInstance=$null
        $script:maintenanceForceTargets=@()
    }
    Sync-LauncherTaskContext
    Update-LauncherTaskProgress
    Update-LauncherControls
    $script:jobTimer.Start()
}

function Apply-LauncherTaskResults {
    $state=Get-LauncherTaskState
    if ($state.PendingRefresh) {
        $result=$state.PendingRefresh;$state.PendingRefresh=$null
        if ($result.ExitCode -eq 0) {
            $script:instanceCandidatesLoaded=$true
            $script:proxyView.Candidates=@($result.Candidates)
            $script:proxyView.CatalogError=''
            $selectedId=Get-LauncherProxySelectionId
            if ($selectedId -and @($result.Candidates | Where-Object {$_.Id -eq $selectedId -and $_.IsSelectable}).Count) {
                $script:proxyView.RequiresSelection=$false
            }
            Update-LauncherProxyView
            $script:launcherVersion=$result.Version
            $versionText.Text=if($script:desktopVersionLabel){$script:desktopVersionLabel}elseif($result.Version){"Codex $($result.Version) · 当前安装"}else{'Codex 版本待确认'}
            Save-LauncherProxyView
        } else {
            if (-not $candidateList.Items.Count) {
                $versionText.Text='启动环境读取失败';$candidateCountText.Text='暂无候选';$emptyText.Visibility='Visible'
            }
            Set-LauncherStatus -Title '无法读取启动环境' -Detail (ConvertTo-LauncherErrorDetail $result.Output) -RawDetail $result.Output -Kind Error
        }
    }
    if ($state.PendingAction) {
        $result=$state.PendingAction;$state.PendingAction=$null
        $context=$state.ActiveAction;$state.ActiveAction=$null
        if ($context.Launch) {
            $state.SandboxRepairRequired = $result.ExitCode -ne 0 -and (Test-LauncherSandboxRepairRequired $result.Output)
        }
        if ($result.ExitCode -eq 0 -and $result.Data.TimeZone) {
            $data=$result.Data
            if ($data.PSObject.Properties['Version']) {
                $script:launcherVersion=$data.Version
                $versionText.Text=if($script:desktopVersionLabel){$script:desktopVersionLabel}elseif($data.Version){"Codex $($data.Version) · 当前安装"}else{'Codex 版本待确认'}
            }
            $verb=if(-not $context.Launch){'套装检测通过'}elseif($data.LaunchMode -eq 'enhanced'){'已增强启动'}else{'已启动'}
            $detail=switch ($data.LaunchMode) {
                'basic' { if($data.FallbackReason){$data.FallbackReason}else{'使用保底模式和系统时区。'} }
                'portable' { '使用官方后台、本机账号与网络设置。' }
                default { "$($data.GeoIp) · $($data.TimeZone)" }
            }
            $kind='Success'
            if ($context.Launch -and $data.Status -eq 'pending') {
                $verb='已打开窗口'
                $kind='Neutral'
                $detail='运行状态显示后台核验进度。'
                Set-LauncherBackendPending -LaunchResult $data
            } elseif (-not $context.Launch -and $data.TransportChecks) {
                $checks=$data.TransportChecks
                $http=Format-LauncherTransportCheck $checks.Http
                $webSocket=Format-LauncherTransportCheck $checks.WebSocket
                $detail="$detail`nHTTP $http`nWebSocket $webSocket"
                if (-not ($checks.Http.Ok -and $checks.WebSocket.Ok)) {
                    $verb='线路检测有未通过项'
                    $kind='Error'
                }
            }
            Set-LauncherStatus -Title "$verb · $($context.InstanceName) · $($context.Label)" -Detail $detail -Kind $kind -Reveal:(-not $context.KeepScroll)
            Complete-LauncherProxyCandidate -Context $context -Data $data
            Reset-LauncherRunState
        } else {
            Set-LauncherStatus -Title '操作失败' -Detail (ConvertTo-LauncherErrorDetail $result.Output) -RawDetail $result.Output -Kind Error
        }
    }
    if (-not $state.LaunchJob -and -not $state.RefreshJob -and -not $state.PendingAction -and -not $state.PendingRefresh) {$state.HasTask=$false}
    Sync-LauncherTaskContext
}

function Set-LauncherBackendPending {
    param($LaunchResult)
    $task=Get-LauncherTaskState
    $task.BackendPending=[pscustomobject]@{
        ProfileDir=$task.ProfileDir; Status='initializing'; Kind='Busy'; RootCount=1; Running=$true; BackgroundOnly=$false
        Title="后台初始化中 · $($task.Name)"; Detail='窗口已打开，助手会自动核验后台。'; Signature="launch-pending:$($LaunchResult.Pid)"
    }
    Apply-LauncherRunState $task.BackendPending
}

function Format-LauncherTransportCheck {
    param($Check)
    $status=switch ($Check.Status) {
        'ok' { '通过' }
        'warning' { '需关注' }
        'fail' { '失败' }
        default { '未能验证' }
    }
    if ($Check.Detail) { return "$status · $($Check.Detail)" }
    return $status
}

function Complete-LauncherJobs {
    foreach ($state in @($script:launcherTasks.Values)) {
        foreach ($type in @('Refresh','Launch')) {
            $field=$type+'Job';$job=$state.$field
            if (-not $job -or $job.State -notin @('Completed','Failed','Stopped')) { continue }
            $receiveErrors=@()
            $result=try {
                Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable receiveErrors |
                    Where-Object {$null -ne $_ -and $_.PSObject.Properties['ExitCode']} | Select-Object -Last 1
            } catch { $receiveErrors+= $_ }
            if (-not $result -or ($job.State -in @('Failed','Stopped') -and $result.ExitCode -eq 0)) {
                $reasons=@(
                    $job.StateInfo.Reason.Message
                    $job.ChildJobs | ForEach-Object {$_.StateInfo.Reason.Message}
                    $receiveErrors | ForEach-Object {$_.Exception.Message}
                ) | Where-Object {$_} | Select-Object -Unique
                $output=if($reasons){$reasons -join "`n"}elseif($job.State -eq 'Stopped'){'后台任务已停止。'}else{'后台任务未返回结果。'}
                $result=[pscustomobject]@{ExitCode=1;Output=$output}
            }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
            $state.$field=$null
            if ($type -eq 'Refresh') {$state.PendingRefresh=$result}else{$state.PendingAction=$result}
            $passed=$result.ExitCode -eq 0 -and ($type -eq 'Refresh' -or [bool]$result.Data.TimeZone)
            if(-not $passed){Write-AssistantErrorEvent -ProfileDir $state.ProfileDir -ErrorText ([string]$result.Output) -Source '启动与线路'}
            $checks=$result.Data.TransportChecks
            $incomplete=$checks -and -not ($checks.Http.Ok -and $checks.WebSocket.Ok)
            $initializing=$state.ActiveAction.Launch -and $result.Data.Status -eq 'pending'
            $state.Kind=if($initializing){'Neutral'}elseif($passed -and -not $incomplete){'Success'}else{'Error'}
            $state.Phase=if(-not $passed){'操作失败，切换到此实例查看'}elseif($type -eq 'Refresh'){'线路目录已更新'}elseif($initializing){'窗口已打开，后台初始化中'}elseif($state.ActiveAction.Launch){'已启动'}elseif($incomplete){'线路检测有未通过项，切换到此实例查看'}else{'套装检测通过'}
            $state.Indeterminate=$false;$state.Percent=if($passed){100}else{0}
        }
    }
    Sync-LauncherTaskContext
    Apply-LauncherTaskResults
    Complete-MaintenanceJobs
    Update-LauncherTaskProgress
    Update-LauncherControls
    if (-not (Test-AnyLauncherTaskBusy) -and -not (Test-InstancePickerBusy)) {$script:jobTimer.Stop()}
}

function Restore-LauncherTaskStatus {
    param($Status)
    if ($Status) {Set-LauncherStatus -Title $Status.Title -Detail $Status.Detail -Kind $Status.Kind -RawDetail $Status.RawDetail}
    Apply-LauncherTaskResults
    $pending=(Get-LauncherTaskState).BackendPending
    if ($pending -and -not $script:maintenanceInstance) { Apply-LauncherRunState $pending }
    Update-LauncherTaskProgress
}

function Stop-LauncherTasks {
    foreach ($state in @($script:launcherTasks.Values)) {
        foreach ($job in @($state.LaunchJob,$state.RefreshJob)) {
            if ($job) {Stop-Job -Job $job -ErrorAction SilentlyContinue;Remove-Job -Job $job -Force -ErrorAction SilentlyContinue}
        }
        $state.LaunchJob=$null;$state.RefreshJob=$null
    }
    Sync-LauncherTaskContext
}
