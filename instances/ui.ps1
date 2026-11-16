function Test-LauncherStandardInstance { return $script:activeInstance -and $script:activeInstance.Kind -eq 'standard' }

function Test-InstancePickerBusy {
    return Test-MaintenanceBusy
}

function Set-LauncherInstanceContext {
    param($Instance, [switch]$Refresh)
    $changed=$null -eq $script:activeInstance -or $script:activeInstance.Id -ne $Instance.Id
    $script:activeInstance=[pscustomobject]@{Id=$Instance.Id;Name=$Instance.Name;ProfileDir=$Instance.ProfileDir;Kind=$Instance.Kind}
    $savedTaskStatus=(Get-LauncherTaskState).Status
    Sync-LauncherTaskContext
    $window.FindName('TargetNameText').Text=if(Test-LauncherStandardInstance){'主实例'}else{'独立实例'}
    $window.FindName('TargetPathText').Text=$Instance.ProfileDir
    $window.FindName('InstanceNameText').Text=$Instance.Name
    if($changed){
        if(Get-Command Reset-LauncherErrorStatistics -ErrorAction SilentlyContinue){Reset-LauncherErrorStatistics}
        if(Get-Command Reset-LauncherRunState -ErrorAction SilentlyContinue){Reset-LauncherRunState}
        Reset-LauncherProxyContext
        $script:maintenanceInstance=$null
        $script:maintenanceStateFailed=$false
        $script:maintenanceForceTargets=@()
        $script:maintenanceReportDirectory=$null
        $script:maintenanceContext=$null
        $script:instanceCandidatesLoaded=$false
        $window.FindName('RepairSandboxCheck').IsChecked=$false
        $window.FindName('RepairSharedRuntimeCheck').IsChecked=$false
        $window.FindName('BuildAdapterCheck').IsChecked=$false
        $window.FindName('RepairResultsList').ItemsSource=$null
        $window.FindName('RepairEmptyText').Visibility='Visible'
        Reset-LauncherRepairProgress
        $script:updatingCandidates=$true
        try{$candidateList.ItemsSource=@();$candidateList.SelectedItem=$null}finally{$script:updatingCandidates=$false}
        $timeZoneBox.Text=''
        Set-MaintenanceFeedback -Title "正在读取 $($Instance.Name) 状态" -Detail $Instance.ProfileDir
        Restore-LauncherConfiguration
        Restore-LauncherTaskStatus -Status $savedTaskStatus
    }
    Update-LauncherControls
    if($Refresh -and $window.FindName('WorkspaceTabs').SelectedItem.Tag -in @('runtime','repair')){Refresh-MaintenanceState}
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

function Initialize-LauncherInstances {
    $script:activeInstance=$null
    $script:updatingInstances=$false
    Reload-LauncherInstances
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
