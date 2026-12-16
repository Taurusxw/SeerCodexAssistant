function Reset-LauncherErrorStatistics {
    $script:errorStatisticsGeneration++
    if($script:errorFilterProfile -ne $script:activeInstance.ProfileDir){
        $script:errorFilterProfile=$script:activeInstance.ProfileDir
        $script:errorRequestFilter=''
        $script:errorStatisticsWindow.FindName('RequestSearch').Text=''
    }
    $script:errorStatisticsNextRead=[datetime]::MinValue
    $script:errorStatisticsHasResult=$false
    $script:errorRequestRows=@()
    $script:errorStatisticsWindow.FindName('ErrorStatisticsList').ItemsSource=$null
    $script:errorStatisticsWindow.FindName('ErrorStatisticsEmpty').Visibility='Collapsed'
    $script:errorStatisticsWindow.FindName('RequestList').ItemsSource=$null
    $script:errorStatisticsWindow.FindName('RequestDetail').Text=''
    $script:errorStatisticsWindow.FindName('RequestListInfo').Text=''
    $script:errorStatisticsWindow.FindName('ErrorStatisticsSummary').Text="正在读取 $($script:activeInstance.Name) 的异常日志…"
    $script:errorStatisticsWindow.FindName('ErrorStatisticsNotes').Text=''
    $script:errorStatisticsWindow.FindName('ErrorStatisticsUpdated').Text=''
    if($script:errorStatisticsTimer -and $script:errorStatisticsTimer.IsEnabled){
        $script:errorStatisticsTimer.Interval=[TimeSpan]::FromMilliseconds(400)
    }
}

function Update-LauncherRequestList {
    if(-not $script:errorStatisticsHasResult){return}
    $window=$script:errorStatisticsWindow
    $list=$window.FindName('RequestList')
    $selected=$list.SelectedValue
    $items=[Collections.Generic.List[object]]::new()
    $filter=$script:errorRequestFilter
    $count=0
    foreach($row in $script:errorRequestRows){
        if($filter -and $row.SearchText.IndexOf($filter,[StringComparison]::OrdinalIgnoreCase) -lt 0){continue}
        $count++
        if($items.Count -lt 80){$items.Add($row)}
    }
    $list.ItemsSource=$items
    if($selected){$list.SelectedValue=$selected}
    if($list.SelectedIndex -lt 0 -and $items.Count){$list.SelectedIndex=0}
    $window.FindName('RequestDetail').Text=[string]$list.SelectedItem.Detail
    $total=$script:errorRequestRows.Count
    $window.FindName('RequestListInfo').Text=if(-not $total){
        '所选时段暂无中转请求记录。'
    }elseif(-not $count){
        "共 $total 个中转请求，没有匹配项。"
    }elseif($filter){
        "共 $total 个中转请求，匹配 $count 个，显示 $($items.Count) 个。进行中的请求在前，时间为 UTC。"
    }else{
        "共 $total 个中转请求，显示 $($items.Count) 个。进行中的请求在前，时间为 UTC。"
    }
}

function Apply-LauncherErrorStatistics {
    param($State)
    if($State.ProfileDir -ine $script:activeInstance.ProfileDir){return}
    $window=$script:errorStatisticsWindow
    $cards=$window.FindName('ErrorStatisticsList')
    $category=$cards.SelectedValue
    $cards.ItemsSource=@($State.Rows | Where-Object {$_.Count -gt 0} | Select-Object -First 4)
    if($category){$cards.SelectedValue=$category}
    $script:errorStatisticsHasResult=$true
    $window.FindName('ErrorStatisticsEmpty').Visibility=if(-not $cards.Items.Count -and -not $State.Notes){'Visible'}else{'Collapsed'}
    if($State.Requests){$script:errorRequestRows=@($State.Requests)}else{$script:errorRequestRows=@()}
    Update-LauncherRequestList
    $range="$($State.Hours) 小时"
    $window.FindName('ErrorStatisticsSummary').Text="$($script:activeInstance.Name) · 最近 $range · $($State.Total) 条异常记录"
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
                if($script:errorStatisticsHasResult){$script:errorStatisticsWindow.FindName('ErrorStatisticsNotes').Text='本次读取失败，稍后自动重试。已有统计保留。'}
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
        $result=& $python -X utf8 -B (Join-Path $Root 'diagnostics\errors.py') --profile $Profile --project $Root --hours $Hours --request-snapshot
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
    $script:errorRequestFilter=''
    $cards=$Window.FindName('ErrorStatisticsList')
    $cards.Add_SizeChanged({param($sender,$event)
        $sender.Tag=if($event.NewSize.Width -ge 570){4}else{2}
    })
    $cards.Add_SelectionChanged({param($sender,$event)
        $script:errorStatisticsWindow.FindName('ErrorCategoryDetail').Visibility=if($null -ne $sender.SelectedItem){'Visible'}else{'Collapsed'}
    })
    $Window.FindName('RequestList').SelectedValuePath='Id'
    $Window.FindName('RequestList').Add_SelectionChanged({param($sender,$event)
        $script:errorStatisticsWindow.FindName('RequestDetail').Text=[string]$sender.SelectedItem.Detail
    })
    $filterAction={
        $script:errorRequestFilter=$script:errorStatisticsWindow.FindName('RequestSearch').Text.Trim()
        Update-LauncherRequestList
    }
    $Window.FindName('RequestSearchButton').Add_Click($filterAction)
    $Window.FindName('RequestSearch').Add_KeyDown({param($sender,$event)
        if($event.Key -eq 'Return'){$script:errorStatisticsWindow.FindName('RequestSearchButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent));$event.Handled=$true}
    })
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
