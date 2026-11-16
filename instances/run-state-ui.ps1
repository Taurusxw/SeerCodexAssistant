function Reset-LauncherRunState {
    $script:lastRunStateSignature=''
    $script:runStateReadFailed=$false
    $script:runStateNextRead=[DateTime]::MinValue
    $script:runStateGeneration++
}

function Apply-LauncherRunState {
    param($State)
    if ($State.ProfileDir -ine $script:activeInstance.ProfileDir -or $script:launchJob -or $script:refreshJob -or (Test-MaintenanceBusy)) { return }
    if($State.PSObject.Properties['InstalledVersion']){
        $script:launcherVersion=[string]$State.InstalledVersion
        $script:runStateWindow.FindName('VersionText').Text=if($State.InstalledVersion){"Codex $($State.InstalledVersion) · 当前安装"}else{'Codex 版本待确认'}
    }
    if ($State.Signature -eq $script:lastRunStateSignature -and -not $script:runStateReadFailed) { return }
    $previous=$script:lastRunStateSignature
    if ($State.Status -ne 'stopped' -or $previous -or $script:runStateReadFailed) {
        Set-LauncherStatus -Title $State.Title -Detail $State.Detail -Kind $State.Kind
    }
    $script:lastRunStateSignature=$State.Signature
    $script:runStateReadFailed=$false
}

function Update-LauncherRunState {
    if ($script:runStateHandle -and $script:runStateHandle.IsCompleted) {
        try {
            $values=@($script:runStatePowerShell.EndInvoke($script:runStateHandle))
            if ($script:runStateReadGeneration -ne $script:runStateGeneration) { }
            elseif ($values.Count) { Apply-LauncherRunState $values[-1] }
            elseif ($script:runStatePowerShell.HadErrors -and -not $script:launchJob -and -not $script:refreshJob -and -not (Test-MaintenanceBusy)) {
                $script:runStateReadFailed=$true
                Set-LauncherStatus -Title '运行状态读取失败' -Detail '助手会自动重试，也可点击“刷新”立即重读。' -Kind Error
            }
        } catch {
            # Windows PowerShell retains the failed invocation's output buffer.
            # Replace the pipeline so subsequent BeginInvoke/EndInvoke calls return results.
            $script:runStatePowerShell.Dispose()
            $script:runStatePowerShell=[PowerShell]::Create()
            $script:runStatePowerShell.Runspace=$script:runStateRunspace
            if ($script:runStateReadGeneration -eq $script:runStateGeneration -and -not $script:launchJob -and -not $script:refreshJob -and -not (Test-MaintenanceBusy)) {
                $script:runStateReadFailed=$true
                Set-LauncherStatus -Title '运行状态读取失败' -Detail '助手会自动重试，也可点击“刷新”立即重读。' -Kind Error
            }
        } finally {$script:runStateHandle=$null}
    }
    $visible=$script:runStateWindow.IsActive -and $script:runStateOnLaunch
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
            try{
                $installed=Get-CodexInstalledVersion -AllowUnknownVersion
                $packageId=[string]$installed.Package.PackageFullName
                if($script:foregroundPackageId -cne $packageId){$script:foregroundLifecycleCache.Clear()}
                $script:foregroundPackageId=$packageId
                $script:installedVersion=[string]$installed.Version
            }catch{$script:installedVersion=''}
            $script:installedVersionReadAt=[datetime]::UtcNow
        }
        $state=Get-CodexAssistantRunState -ProfileDir $ProfileDir -InstanceName $Name -LifecycleCache $script:foregroundLifecycleCache
        $state|Add-Member -NotePropertyName InstalledVersion -NotePropertyValue $script:installedVersion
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
        $script:runStateOnLaunch=$sender.SelectedItem.Tag -eq 'launch'
        if($script:runStateOnLaunch){$script:runStateNextRead=[DateTime]::MinValue}
        Update-LauncherRunState
    })
    $Window.Add_Activated({$script:runStateNextRead=[DateTime]::MinValue;Update-LauncherRunState})
    $Window.Add_Deactivated({Update-LauncherRunState})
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
