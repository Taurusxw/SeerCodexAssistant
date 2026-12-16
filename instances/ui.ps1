function Test-LauncherStandardInstance { return $script:activeInstance -and $script:activeInstance.Kind -eq 'standard' }

function Test-InstancePickerBusy {
    return (Test-MaintenanceBusy) -or $null -ne $script:cockpitAccountJob
}

function Set-LauncherInstanceContext {
    param($Instance, [switch]$Refresh)
    $changed=$null -eq $script:activeInstance -or $script:activeInstance.Id -ne $Instance.Id
    $script:activeInstance=[pscustomobject]@{Id=$Instance.Id;Name=$Instance.Name;ProfileDir=$Instance.ProfileDir;Kind=$Instance.Kind}
    $savedTaskStatus=(Get-LauncherTaskState).Status
    Sync-LauncherTaskContext
    $window.FindName('TargetNameText').Text=if(Test-LauncherStandardInstance){'主实例'}else{'独立实例'}
    $window.FindName('TargetPathText').Text=$Instance.ProfileDir
    if($changed){
        $window.FindName('InstanceStateText').Text="正在读取 $($Instance.Name) 状态…"
        $window.FindName('InstanceStateText').Foreground=$window.FindResource('MutedBrush')
        $window.FindName('InstanceStateDetail').Text=''
        if(Get-Command Reset-LauncherErrorStatistics -ErrorAction SilentlyContinue){Reset-LauncherErrorStatistics}
        if(Get-Command Reset-LauncherRunState -ErrorAction SilentlyContinue){Reset-LauncherRunState}
        Reset-LauncherProxyContext
        Reset-LauncherCockpitAccountPicker
        $script:maintenanceInstance=$null
        $script:maintenanceStateFailed=$false
        $script:maintenanceForceTargets=@()
        $script:maintenanceReportDirectory=$null
        $script:maintenanceContext=$null
        $script:instanceCandidatesLoaded=$false
        $window.FindName('RepairSandboxCheck').IsChecked=$false
        $window.FindName('RepairSharedRuntimeCheck').IsChecked=$false
        $window.FindName('RepairResultsList').ItemsSource=$null
        Reset-LauncherRepairProgress
        $script:updatingCandidates=$true
        try{$candidateList.ItemsSource=@();$candidateList.SelectedItem=$null}finally{$script:updatingCandidates=$false}
        $timeZoneBox.Text=''
        Restore-LauncherConfiguration
        Restore-LauncherTaskStatus -Status $savedTaskStatus
    }
    Update-LauncherControls
    if ($Refresh -and $window.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'repair') { Refresh-MaintenanceState }
    if ($Refresh -and $script:runStateTimer) { Update-LauncherRunState }
}

function Reload-LauncherInstances {
    param([string]$SelectedId,[switch]$Refresh)
    $items=@(Get-CodexAssistantInstances | ForEach-Object {
        [pscustomobject]@{Id=$_.Id;Name=$_.Name;ProfileDir=$_.ProfileDir;Kind=$_.Kind;Description=$_.ProfileDir}
    })
    $selected=if($SelectedId){$items|Where-Object Id -eq $SelectedId|Select-Object -First 1}else{Get-CodexAssistantSelectedInstance}
    if(-not $selected){throw '找不到所选实例，请重新打开助手。'}
    $script:updatingInstances=$true
    try{
        $window.FindName('InstancePicker').ItemsSource=$items
        $window.FindName('InstancePicker').SelectedItem=$items|Where-Object Id -eq $selected.Id|Select-Object -First 1
    }finally{$script:updatingInstances=$false}
    Set-LauncherInstanceContext -Instance $selected -Refresh:$Refresh
}

function New-LauncherInstanceDialog {
    param([string]$View)
    $xaml=Join-Path $script:launcherProjectRoot "ui\dialogs\$View.xaml"
    $dialog=[Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText($xaml))
    $dialog.Resources.MergedDictionaries.Add($window.Resources)
    if($window.IsVisible){$dialog.Owner=$window}
    $dialog
}

function Open-LauncherNewInstanceDialog {
    if(Test-InstancePickerBusy){return}
    try {
        $suggestion=Get-CodexAssistantInstanceDefaults
        $dialog=New-LauncherInstanceDialog 'new-instance'
        $nameBox=$dialog.FindName('InstanceNameInput')
        $nameBox.Text=$suggestion.Name
        $dialog.FindName('InstanceProfileInput').Text=$suggestion.ProfileDir
        $dialog.Add_Loaded({param($sender,$event)
            $field=$sender.FindName('InstanceNameInput')
            [void]$field.Focus()
            $field.SelectAll()
        })
        $dialog.FindName('CreateInstanceButton').Add_Click({param($sender,$event)
            $popup=[Windows.Window]::GetWindow($sender)
            try {
                $name=$popup.FindName('InstanceNameInput').Text.Trim()
                $profile=$popup.FindName('InstanceProfileInput').Text.Trim()
                if(-not $name -or -not $profile){throw '请填写实例名称和资料目录。'}
                $item=New-CodexAssistantInstance -Name $name -ProfileDir $profile -NoWait
                $popup.Tag=$item.Id
                $popup.DialogResult=$true
            } catch {
                $message=$popup.FindName('CreateInstanceError')
                $message.Text=$_.Exception.Message
                $message.Visibility='Visible'
            }
        })
        if($dialog.ShowDialog()){
            $window.FindName('WorkspaceTabs').SelectedValue='launch'
            Reload-LauncherInstances -SelectedId ([string]$dialog.Tag) -Refresh
            Set-LauncherStatus -Title '实例已创建' -Detail '可选择 Cockpit 账号和线路，再启动此实例。' -Kind Success
        }
    } catch {
        $window.FindName('WorkspaceTabs').SelectedValue='launch'
        Set-LauncherStatus -Title '新增实例未完成' -Detail $_.Exception.Message -Kind Error
    }
}

function Reset-LauncherCockpitAccountPicker {
    $picker = $window.FindName('CockpitAccountPicker')
    $picker.ItemsSource = @([pscustomobject]@{Id='';Label='保持当前账号'})
    $picker.SelectedIndex = 0
}

function Refresh-LauncherCockpitAccountPicker {
    $picker = $window.FindName('CockpitAccountPicker')
    $previous = $picker.SelectedItem.Id
    $unchanged = [pscustomobject]@{Id='';Label='保持当前账号'}
    try {
        $accounts = @(Get-CodexAssistantCockpitAccounts)
        $picker.ItemsSource = @($unchanged) + $accounts
        $current = $accounts | Where-Object Id -CEQ $previous | Select-Object -First 1
        $picker.SelectedItem = if ($current) { $current } else { $unchanged }
        if (-not $accounts.Count) {
            Set-LauncherStatus -Title 'Cockpit 暂无账号' -Detail '在 Cockpit 保存账号后，重新打开下拉框。'
        }
    } catch {
        Reset-LauncherCockpitAccountPicker
        Set-LauncherStatus -Title '读取 Cockpit 账号失败' -Detail $_.Exception.Message -Kind Error
    }
}

function Start-LauncherCockpitAccountApply {
    $selected = $window.FindName('CockpitAccountPicker').SelectedItem
    if (-not $selected.Id -or -not $window.FindName('ApplyCockpitAccountButton').IsEnabled) { return }
    $instance = $script:activeInstance
    try {
        $script:cockpitAccountJob = Start-Job -ScriptBlock {
            param($Root, $InstanceId, $Profile, $Account)
            $ErrorActionPreference = 'Stop'
            try {
                . (Join-Path $Root 'launcher-core.ps1')
                . (Join-Path $Root 'instances\account.ps1')
                Set-CodexAssistantCockpitAccount -InstanceId $InstanceId -ExpectedProfile $Profile -AccountId $Account
                [pscustomobject]@{Success=$true}
            } catch { [pscustomobject]@{Success=$false;Detail=$_.Exception.Message} }
        } -ArgumentList $script:launcherProjectRoot,$instance.Id,$instance.ProfileDir,$selected.Id
    } catch {
        Set-LauncherStatus -Title '应用账号失败' -Detail '无法启动账号任务，请重试。' -Kind Error
        return
    }
    Set-LauncherStatus -Title "正在应用账号 · $($instance.Name)" -Detail $selected.Label -Kind Busy
    Update-LauncherControls
    $script:jobTimer.Start()
}

function Complete-LauncherCockpitAccountJob {
    $job = $script:cockpitAccountJob
    if (-not $job -or $job.State -notin @('Completed','Failed','Stopped')) { return }
    $result = Receive-Job -Job $job -ErrorAction SilentlyContinue | Select-Object -Last 1
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    $script:cockpitAccountJob = $null
    if ($result.Success) {
        Set-LauncherStatus -Title "账号已应用 · $($script:activeInstance.Name)" -Detail '启动此实例即可使用。' -Kind Success
    } else {
        $detail = if ($result.Detail) { $result.Detail } else { '账号任务未返回结果，请重新选择。' }
        Set-LauncherStatus -Title '应用账号失败' -Detail $detail -Kind Error
    }
}

function Initialize-LauncherInstances {
    $script:activeInstance=$null
    $script:updatingInstances=$false
    Reload-LauncherInstances
    $window.FindName('NewInstanceButton').Add_Click({Open-LauncherNewInstanceDialog})
    $accountPicker = $window.FindName('CockpitAccountPicker')
    $accountPicker.Add_DropDownOpened({ Refresh-LauncherCockpitAccountPicker })
    $accountPicker.Add_SelectionChanged({ Update-LauncherControls })
    $window.FindName('ApplyCockpitAccountButton').Add_Click({ Start-LauncherCockpitAccountApply })
    $window.FindName('InstancePicker').Add_SelectionChanged({
        if($script:updatingInstances){return}
        $selected=$window.FindName('InstancePicker').SelectedItem
        if(-not $selected){return}
        if(Test-InstancePickerBusy){
            $script:updatingInstances=$true
            try{$window.FindName('InstancePicker').SelectedItem=$window.FindName('InstancePicker').Items|Where-Object Id -eq $script:activeInstance.Id|Select-Object -First 1}finally{$script:updatingInstances=$false}
            return
        }
        try{Set-LauncherInstanceContext -Instance (Select-CodexAssistantInstance -Id $selected.Id) -Refresh}
        catch{
            $script:updatingInstances=$true
            try{$window.FindName('InstancePicker').SelectedItem=$window.FindName('InstancePicker').Items|Where-Object Id -eq $script:activeInstance.Id|Select-Object -First 1}finally{$script:updatingInstances=$false}
            $window.FindName('WorkspaceTabs').SelectedValue='launch'
            Set-LauncherStatus -Title '实例切换未完成' -Detail $_.Exception.Message -Kind Error
        }
    })
}
