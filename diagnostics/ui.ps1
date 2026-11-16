function Reset-LauncherErrorStatistics {
    $script:errorStatisticsGeneration++
    $script:errorStatisticsNextRead=[datetime]::MinValue
    $script:errorStatisticsWindow.FindName('ErrorStatisticsList').ItemsSource=$null
    $script:errorStatisticsWindow.FindName('ErrorStatisticsSummary').Text="正在读取 $($script:activeInstance.Name) 的异常日志…"
    $script:errorStatisticsWindow.FindName('ErrorStatisticsNotes').Text=''
    $script:errorStatisticsWindow.FindName('ErrorStatisticsUpdated').Text=''
    if($script:errorStatisticsTimer -and $script:errorStatisticsTimer.IsEnabled){
        $script:errorStatisticsTimer.Interval=[TimeSpan]::FromMilliseconds(400)
    }
}

function Apply-LauncherErrorStatistics {
    param($State)
    if($State.ProfileDir -ine $script:activeInstance.ProfileDir){return}
    $window=$script:errorStatisticsWindow
    $window.FindName('ErrorStatisticsList').ItemsSource=@($State.Rows)
    $range="$($State.Hours) 小时"
    $window.FindName('ErrorStatisticsSummary').Text="$($script:activeInstance.Name) · 最近 $range · $($State.Total) 条记录"
    $window.FindName('ErrorStatisticsUpdated').Text="更新于 $($State.CheckedAt) · UTC"
    $window.FindName('ErrorStatisticsNotes').Text=@($State.Notes) -join "`n"
}

function Update-LauncherErrorStatistics {
    if($script:errorStatisticsHandle -and $script:errorStatisticsHandle.IsCompleted){
        try{
            $values=@($script:errorStatisticsPowerShell.EndInvoke($script:errorStatisticsHandle))
            if($script:errorStatisticsReadGeneration -eq $script:errorStatisticsGeneration){
                if(-not $values.Count){throw '异常日志读取失败。'}
                Apply-LauncherErrorStatistics ($values[-1]|ConvertFrom-Json)
            }
        }catch{
            # Failed EndInvoke retains its output buffer in Windows PowerShell.
            # Keep the runspace, but replace the pipeline before the next read.
            $script:errorStatisticsPowerShell.Dispose()
            $script:errorStatisticsPowerShell=[PowerShell]::Create()
            $script:errorStatisticsPowerShell.Runspace=$script:errorStatisticsRunspace
            if($script:errorStatisticsReadGeneration -eq $script:errorStatisticsGeneration){
                if($script:errorStatisticsWindow.FindName('ErrorStatisticsList').Items.Count){$script:errorStatisticsWindow.FindName('ErrorStatisticsNotes').Text='本次读取失败，稍后自动重试；已有统计保留。'}
                else{$script:errorStatisticsWindow.FindName('ErrorStatisticsSummary').Text="$($script:activeInstance.Name) 统计读取失败";$script:errorStatisticsWindow.FindName('ErrorStatisticsNotes').Text='稍后自动重试，也可点击“刷新日志”。'}
            }
        }finally{$script:errorStatisticsHandle=$null}
    }
    $visible=$script:errorStatisticsWindow.WindowState -ne 'Minimized' -and
        $script:errorStatisticsWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'diagnostics'
    $script:errorStatisticsTimer.IsEnabled=$visible -or [bool]$script:errorStatisticsHandle
    if($script:errorStatisticsHandle){return}
    if(-not $visible){
        if($script:errorStatisticsPowerShell){
            $script:errorStatisticsPowerShell.Dispose();$script:errorStatisticsPowerShell=$null
            $script:errorStatisticsRunspace.Dispose();$script:errorStatisticsRunspace=$null
        }
        return
    }
    $script:errorStatisticsTimer.Interval=[TimeSpan]::FromSeconds(30)
    if([datetime]::UtcNow -lt $script:errorStatisticsNextRead){return}
    $script:errorStatisticsNextRead=[datetime]::UtcNow.AddSeconds(30)
    $script:errorStatisticsReadGeneration=$script:errorStatisticsGeneration
    $hours=@(3,24)[$script:errorStatisticsWindow.FindName('ErrorStatisticsRange').SelectedIndex]
    if(-not $script:errorStatisticsPowerShell){
        $script:errorStatisticsRunspace=[RunspaceFactory]::CreateRunspace()
        $script:errorStatisticsRunspace.Open()
        $script:errorStatisticsPowerShell=[PowerShell]::Create()
        $script:errorStatisticsPowerShell.Runspace=$script:errorStatisticsRunspace
    }
    $ps=$script:errorStatisticsPowerShell
    $ps.Commands.Clear();$ps.Streams.Error.Clear()
    $null=$ps.AddScript({
        param($Root,$Profile,$Hours)
        $ErrorActionPreference='Stop'
        if(-not (Get-Command Get-CodexAssistantPython -ErrorAction SilentlyContinue)){. (Join-Path $Root 'launcher-core.ps1')}
        $python=Get-CodexAssistantPython
        $result=& $python -X utf8 -B (Join-Path $Root 'diagnostics\errors.py') --profile $Profile --project $Root --hours $Hours
        if($LASTEXITCODE -ne 0){throw '异常日志读取失败。'}
        $result
    }).AddArgument($script:errorStatisticsRoot).AddArgument($script:activeInstance.ProfileDir).AddArgument($hours)
    $script:errorStatisticsHandle=$ps.BeginInvoke()
    $script:errorStatisticsTimer.Interval=[TimeSpan]::FromMilliseconds(400)
}

function Refresh-LauncherErrorStatistics {
    $script:errorStatisticsNextRead=[datetime]::MinValue
    Update-LauncherErrorStatistics
}

function Initialize-LauncherErrorStatistics {
    param($Window)
    $script:errorStatisticsWindow=$Window
    $script:errorStatisticsRoot=Split-Path -Parent $PSScriptRoot
    $script:errorStatisticsGeneration=0
    $script:errorStatisticsHandle=$null
    $script:errorStatisticsRunspace=$null
    $script:errorStatisticsPowerShell=$null
    $Window.FindName('ErrorStatisticsRange').SelectedIndex=1
    $Window.FindName('ErrorStatisticsRange').Add_SelectionChanged({Reset-LauncherErrorStatistics})
    $script:errorStatisticsTimer=New-Object Windows.Threading.DispatcherTimer
    $script:errorStatisticsTimer.Add_Tick({Update-LauncherErrorStatistics})
    $Window.FindName('WorkspaceTabs').Add_SelectionChanged({param($sender,$event)
        if($event.Source -ne $sender){return}
        if($sender.SelectedItem.Tag -eq 'diagnostics'){$script:errorStatisticsNextRead=[datetime]::MinValue}
        Update-LauncherErrorStatistics
    })
    $Window.Add_StateChanged({Update-LauncherErrorStatistics})
    Reset-LauncherErrorStatistics
    Update-LauncherErrorStatistics
    $Window.Add_Closed({
        $script:errorStatisticsTimer.Stop()
        if($script:errorStatisticsHandle){$script:errorStatisticsPowerShell.Stop();try{$null=$script:errorStatisticsPowerShell.EndInvoke($script:errorStatisticsHandle)}catch{}}
        if($script:errorStatisticsPowerShell){$script:errorStatisticsPowerShell.Dispose()}
        if($script:errorStatisticsRunspace){$script:errorStatisticsRunspace.Dispose()}
    })
}
