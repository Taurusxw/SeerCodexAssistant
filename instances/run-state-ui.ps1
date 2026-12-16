function Reset-LauncherRunState {
    $script:lastRunStateSignature=''
    $script:runStateReadFailed=$false
    $script:runStateNextRead=[DateTime]::MinValue
    $script:runStateGeneration++
}

function Apply-LauncherRunState {
    param($State)
    if ($State.ProfileDir -ine $script:activeInstance.ProfileDir -or $script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)) { return }
    if ($script:launcherTasks) {
        $task=Get-LauncherTaskState
        if ($task.BackendPending) {
            $task.BackendPending=if ($State.Status -eq 'initializing') { $State }
        }
    }
    if ($State.PSObject.Properties['InstalledVersion']) {
        $script:launcherVersion=[string]$State.InstalledVersion
        $script:desktopVersionLabel=[string]$State.DesktopVersionLabel
        $version=if ($script:desktopVersionLabel) {$script:desktopVersionLabel}
            elseif ($State.InstalledVersion) {"Codex $($State.InstalledVersion) · 当前安装"} else {'Codex 版本待确认'}
        $label=$script:runStateWindow.FindName('VersionText')
        if ($label.Text -cne $version) { $label.Text=$version }
    }
    if ($State.Signature -ceq $script:lastRunStateSignature -and $State.Signature -ceq $script:maintenanceInstance.Signature -and
        $State.BackgroundOnly -eq $script:maintenanceInstance.BackgroundOnly -and -not $script:runStateReadFailed) { return }
    $script:maintenanceInstance=$State
    if (-not $State.Running) { $script:maintenanceForceTargets=@() }
    $label=$script:runStateWindow.FindName('InstanceStateText')
    $label.Text=$State.Title
    $brush=switch ($State.Kind) { 'Success' {'SuccessBrush'}; 'Error' {'ErrorBrush'}; 'Busy' {'AccentBrush'}; default {'InkBrush'} }
    $label.Foreground=$script:runStateWindow.FindResource($brush)
    $script:runStateWindow.FindName('InstanceStateDetail').Text=$State.Detail
    $script:lastRunStateSignature=$State.Signature
    $script:runStateReadFailed=$false
    Update-LauncherControls
}

function Set-LauncherRunStateReadFailure {
    $script:runStateReadFailed=$true
    $script:maintenanceInstance=if($script:launcherTasks){(Get-LauncherTaskState).BackendPending}
    $label=$script:runStateWindow.FindName('InstanceStateText')
    $label.Text='运行状态读取失败'
    $label.Foreground=$script:runStateWindow.FindResource('ErrorBrush')
    $script:runStateWindow.FindName('InstanceStateDetail').Text='助手会自动重试。'
    Update-LauncherControls
}

function Update-LauncherRunState {
    if ($script:runStateHandle -and $script:runStateHandle.IsCompleted) {
        try {
            $values=@($script:runStatePowerShell.EndInvoke($script:runStateHandle))
            if ($script:runStateReadGeneration -ne $script:runStateGeneration) { }
            elseif ($values.Count) { Apply-LauncherRunState $values[-1] }
            elseif ($script:runStatePowerShell.HadErrors -and -not $script:launchJob -and -not $script:refreshJob -and -not (Test-MaintenanceBusy)) {
                Set-LauncherRunStateReadFailure
            }
        } catch {
            # Windows PowerShell retains the failed invocation's output buffer.
            # Replace the pipeline so subsequent BeginInvoke/EndInvoke calls return results.
            $script:runStatePowerShell.Dispose()
            $script:runStatePowerShell=[PowerShell]::Create()
            $script:runStatePowerShell.Runspace=$script:runStateRunspace
            if ($script:runStateReadGeneration -eq $script:runStateGeneration -and -not $script:launchJob -and -not $script:refreshJob -and -not (Test-MaintenanceBusy)) {
                Set-LauncherRunStateReadFailure
            }
        } finally {$script:runStateHandle=$null}
    }
    # The notification menu can give the hidden owner foreground activation.
    $visible=$script:runStateWindow.IsVisible -and $script:runStateWindow.IsActive -and $script:runStateOnLaunch
    $script:runStateTimer.IsEnabled=$visible -or [bool]$script:runStateHandle
    if($script:runStateHandle){return}
    if(-not $visible){
        if($script:runStatePowerShell){
            $script:runStatePowerShell.Dispose();$script:runStatePowerShell=$null
        }
        if($script:runStateRunspace){$script:runStateRunspace.Dispose();$script:runStateRunspace=$null}
        return
    }
    $script:runStateTimer.Interval=[TimeSpan]::FromSeconds(5)
    if ($script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy) -or [DateTime]::UtcNow -lt $script:runStateNextRead) { return }
    $script:runStateNextRead=[DateTime]::UtcNow.AddSeconds(5)
    $script:runStateReadGeneration=$script:runStateGeneration
    if(-not $script:runStatePowerShell){
        $script:runStateRunspace=[RunspaceFactory]::CreateRunspace()
        $script:runStateRunspace.Open()
        $script:runStatePowerShell=[PowerShell]::Create()
        $script:runStatePowerShell.Runspace=$script:runStateRunspace
    }
    $script:runStatePowerShell.Commands.Clear()
    $script:runStatePowerShell.Streams.Error.Clear()
    $null=$script:runStatePowerShell.AddScript({
        param($Root,$ProfileDir,$Name,$Generation)
        $ErrorActionPreference='Stop'
        if (-not (Get-Command Get-CodexAssistantRunState -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
            . (Join-Path $Root 'launcher-core.ps1')
        }
        if($script:lifecycleCacheGeneration -ne $Generation){
            $script:lifecycleCacheGeneration=$Generation
            $script:foregroundLifecycleCache=@{}
        }
        if(-not $script:installedVersionReadAt -or [datetime]::UtcNow -gt $script:installedVersionReadAt.AddSeconds(30)){
            $script:desktopLabel=''
            try{
                $installed=Get-CodexInstalledVersion -AllowUnknownVersion
                $packageId=[string]$installed.Package.PackageFullName
                if($script:foregroundPackageId -cne $packageId){
                    $script:foregroundLifecycleCache.Clear()
                    if($installed.Package -and $ProfileDir -ieq (Join-Path $env:USERPROFILE '.codex')){
                        $null=Get-CodexDefaultAppDataDirectory -Package $installed.Package
                    }
                }
                $script:foregroundPackageId=$packageId
                $script:installedVersion=[string]$installed.Version
            }catch{$script:installedVersion=''}
            if($script:foregroundPackageId -and $installed.Package.Version -and $script:installedVersion){
                $update=if(-not $script:CodexAssistantPortableRoot){Read-CodexUpdateStatus}
                $script:desktopLabel=Format-CodexDesktopVersion $installed $update
            }
            $script:installedVersionReadAt=[datetime]::UtcNow
        }
        $state=Get-CodexAssistantRunState -ProfileDir $ProfileDir -InstanceName $Name -LifecycleCache $script:foregroundLifecycleCache
        $state|Add-Member -NotePropertyName InstalledVersion -NotePropertyValue $script:installedVersion
        $state|Add-Member -NotePropertyName DesktopVersionLabel -NotePropertyValue $script:desktopLabel
        $state
    }).AddArgument($script:runStateProjectRoot).AddArgument($script:activeInstance.ProfileDir).AddArgument($script:activeInstance.Name).AddArgument($script:runStateReadGeneration)
    $script:runStateHandle=$script:runStatePowerShell.BeginInvoke()
    $script:runStateTimer.Interval=[TimeSpan]::FromMilliseconds(400)
}

function Initialize-LauncherRunState {
    param($Window)
    $script:runStateWindow=$Window
    $script:runStateProjectRoot=Split-Path -Parent $PSScriptRoot
    $script:runStateRunspace=$null
    $script:runStatePowerShell=$null
    $script:runStateHandle=$null
    Reset-LauncherRunState
    $script:runStateTimer=New-Object Windows.Threading.DispatcherTimer
    $script:runStateOnLaunch=$Window.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'launch'
    $script:runStateTimer.Add_Tick({Update-LauncherRunState})
    $Window.FindName('WorkspaceTabs').Add_SelectionChanged({param($sender,$event)
        if($event.Source -ne $sender){return}
        # A pending launch-page read must not replace the repair page's permission decision.
        if($script:runStateOnLaunch -and $sender.SelectedItem.Tag -ne 'launch'){Reset-LauncherRunState}
        $script:runStateOnLaunch=$sender.SelectedItem.Tag -eq 'launch'
        if($script:runStateOnLaunch){$script:runStateNextRead=[DateTime]::MinValue}
        Update-LauncherRunState
    })
    $Window.Add_Activated({$script:runStateNextRead=[DateTime]::MinValue;Update-LauncherRunState})
    $Window.Add_Deactivated({Update-LauncherRunState})
    $Window.Add_IsVisibleChanged({Update-LauncherRunState})
    $Window.Add_Closed({
        $script:runStateTimer.Stop()
        if ($script:runStateHandle) {
            $script:runStatePowerShell.Stop()
            try {$null=$script:runStatePowerShell.EndInvoke($script:runStateHandle)}catch{}
            $script:runStateHandle=$null
        }
        if($script:runStatePowerShell){$script:runStatePowerShell.Dispose()}
        if($script:runStateRunspace){$script:runStateRunspace.Dispose()}
    })
    Update-LauncherRunState
}
