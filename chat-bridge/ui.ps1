. (Join-Path $PSScriptRoot 'core.ps1')

function Set-ChatBridgeView {
    param($State)
    $window=$script:chatBridgeWindow
    $script:chatBridgeState=$State
    $local=[bool]$State.local_ready
    $connected=[bool]$State.tunnel_ready
    $verified=[bool]$State.chat_verified
    $recovering=$State.phase -eq 'tunnel_reconnecting'
    $unreadable=$State.phase -eq 'unreadable'
    $title=if($connected -and $verified){'ChatGPT 已连通本地项目'}elseif($connected){'隧道已连接，等待 ChatGPT 调用'}elseif($recovering){'正在恢复官方隧道'}elseif($local -and $State.tunnel_configured){'正在连接官方隧道'}elseif($local){'本地已就绪，等待账号连接'}elseif($State.running){'正在准备本地服务'}else{'接入服务未启动'}
    $detail=if($connected -and $verified){'当前隧道已连接；此前已通过 ChatGPT 插件读取本机测试文件。'}elseif($connected){'在 ChatGPT 添加此隧道，并用 Codex1 对应账号测试项目工具。'}elseif($recovering -and $State.tunnel_proxy_owned){'本地服务保持运行，正在使用 Chat 接入的独立线路重连。'}elseif($recovering){'本地服务保持运行，正在重新连接官方隧道。'}elseif($local -and $State.tunnel_configured){'正在使用已保存的配置连接，网络短暂中断后会自动重试。'}elseif($local){'填写隧道编号和运行密钥，保存后即可连接官方隧道。'}else{'启动本地服务后，可通过 ChatGPT 读取、编辑当前项目并运行任务。'}
    $errorText=if($script:chatBridgeUiError){[string]$script:chatBridgeUiError}elseif(-not $connected){[string]$State.error}else{''}
    if($errorText){
        if($connected){$title='隧道已连接，最近操作未完成';$detail=$errorText}
        elseif($unreadable){$title='接入状态读取失败';$detail=$errorText}
        elseif(-not $recovering){$title='连接未完成';$detail=$errorText}
    }
    $window.FindName('ChatBridgeStatus').Text=$title
    $window.FindName('ChatBridgeDetail').Text=$detail
    $window.FindName('ChatBridgeStatus').Foreground=$window.FindResource($(if($errorText -and -not $recovering){'ErrorBrush'}elseif($connected -and $verified){'SuccessBrush'}elseif($State.running -or $recovering){'AccentBrush'}else{'MutedBrush'}))
    $window.FindName('ChatLocalState').Text=if($unreadable){'本地服务：状态未确认'}elseif($local){'本地服务：运行中，项目验证已通过'}elseif($State.running){'本地服务：准备中'}elseif($State.resume_on_launch){'本地服务：未运行，打开助手时尝试自动恢复'}else{'本地服务：未运行'}
    $window.FindName('ChatTunnelState').Text=if($unreadable -and $State.tunnel_configured){'官方隧道：凭据已保存，状态未确认'}elseif($connected -and $verified){'官方隧道：已连接，ChatGPT 本地文件调用已验证'}elseif($connected){'官方隧道：已连接，ChatGPT 端尚待测试'}elseif($State.tunnel_configured){'官方隧道：凭据已保存，尚未连通'}else{'官方隧道：尚未配置'}
    $window.FindName('ChatSecretHint').Text=if($State.tunnel_configured){'运行密钥已在本机加密保存；更新密钥时重新输入。'}else{'运行密钥由 Windows 加密保存在本机。'}
    $tunnelInput=$window.FindName('ChatTunnelId')
    if(-not $tunnelInput.IsKeyboardFocusWithin -and $State.tunnel_id -and $tunnelInput.Text -ceq $script:chatBridgeTunnelBaseline){
        $tunnelInput.Text=[string]$State.tunnel_id
        $script:chatBridgeTunnelBaseline=$tunnelInput.Text
    }
    Update-ChatBridgeControls
}

function Update-ChatBridgeControls {
    if(-not $script:chatBridgeWindow){return}
    $window=$script:chatBridgeWindow
    $busy=$null -ne $script:chatBridgeJob
    $window.FindName('ChatStartButton').IsEnabled=-not $busy -and -not $script:chatBridgeState.running
    $window.FindName('ChatStopButton').IsEnabled=-not $busy -and ($script:chatBridgeState.running -or $script:chatBridgeState.resume_on_launch)
    $window.FindName('ChatCheckButton').IsEnabled=-not $busy
    $window.FindName('ChatConnectButton').IsEnabled=-not $busy
    $saving=$busy -and $script:chatBridgeAction -eq 'connect'
    $window.FindName('ChatTunnelId').IsEnabled=-not $saving
    $window.FindName('ChatApiKey').IsEnabled=-not $saving
    $window.FindName('ChatBridgeProgress').Visibility=if($busy){'Visible'}else{'Collapsed'}
}

function Invoke-ChatBridgeUiAction {
    param([ValidateSet('start','restore','stop','verify','connect')][string]$Action,[string]$InputJson='')
    if($script:chatBridgeJob){return}
    $script:chatBridgeUiError=''
    $script:chatBridgeAction=$Action
    $script:chatBridgeWindow.FindName('ChatBridgeStatus').Text=switch($Action){start{'正在启动本地服务…'};restore{'正在恢复 Chat 接入服务…'};stop{'正在停止 Chat 接入服务…'};verify{'正在检查本地工具和隧道状态…'};connect{'正在保存隧道并连接…'}}
    $script:chatBridgeWindow.FindName('ChatBridgeStatus').Foreground=$script:chatBridgeWindow.FindResource('AccentBrush')
    $script:chatBridgeWindow.FindName('ChatBridgeDetail').Text=''
    try {
        $script:chatBridgeJob=Start-Job -ScriptBlock {
            param($Root,$Action,$InputJson)
            $ErrorActionPreference='Stop'
            $saved=$false
            try{
                . (Join-Path $Root 'launcher-core.ps1')
                . (Join-Path $Root 'chat-bridge\core.ps1')
                $result=if($Action -eq 'verify'){
                    $state=Invoke-ChatBridgeCommand -Action status
                    if($state.running -and $state.tunnel_configured -and $state.phase -in @('tunnel_failed','tunnel_reconnecting')){$null=Invoke-ChatBridgeCommand -Action reconnect}
                    if($state.local_ready){$check=Invoke-ChatBridgeCommand -Action verify;if(-not $check.local_verified){throw '本地工具验证未通过。'}}
                    $state
                }elseif($Action -eq 'connect'){
                    $null=Invoke-ChatBridgeCommand -Action save-tunnel -InputJson $InputJson
                    $saved=$true;$InputJson=$null
                    Invoke-ChatBridgeCommand -Action start
                }else{Invoke-ChatBridgeCommand -Action $Action}
                $result|Add-Member -NotePropertyName tunnel_saved -NotePropertyValue $saved -Force
                $result
            }catch{[pscustomobject]@{error=$_.Exception.Message;phase='failed';running=$false;local_ready=$false;tunnel_ready=$false;ui_error=$true;tunnel_saved=$saved}}
            finally{$InputJson=$null}
        } -ArgumentList $script:chatBridgeProjectRoot,$Action,$InputJson
    } catch {
        $script:chatBridgeUiError=$_.Exception.Message
        Set-ChatBridgeView (Read-ChatBridgeState -StateDirectory $script:chatBridgeStateDirectory)
    }
    Update-ChatBridgeControls
    Update-ChatBridgePolling
}

function Update-ChatBridgePolling {
    $visible=$script:chatBridgeWindow.WindowState -ne 'Minimized' -and
        $script:chatBridgeWindow.FindName('WorkspaceTabs').SelectedItem.Tag -eq 'chat'
    $script:chatBridgeTimer.IsEnabled=$visible -or [bool]$script:chatBridgeJob
}

function Refresh-ChatBridgeUi {
    if($script:chatBridgeJob -and $script:chatBridgeJob.State -in @('Completed','Failed','Stopped')){
        $results=@(Receive-Job $script:chatBridgeJob -ErrorAction SilentlyContinue)
        Remove-Job $script:chatBridgeJob -Force -ErrorAction SilentlyContinue
        $script:chatBridgeJob=$null
        if(-not $results.Count){$results=@([pscustomobject]@{ui_error=$true;error='接入后台未返回结果，请重试。'})}
        if($results[-1].tunnel_saved){
            $script:chatBridgeTunnelBaseline=$script:chatBridgeWindow.FindName('ChatTunnelId').Text
            $script:chatBridgeWindow.FindName('ChatApiKey').Clear()
        }
        if($results.Count -and $results[-1].ui_error){
            if(Get-Command Write-AssistantErrorEvent -ErrorAction SilentlyContinue){Write-AssistantErrorEvent -ProfileDir (Join-Path $env:USERPROFILE '.codex1') -ErrorText ([string]$results[-1].error) -Source 'Chat 接入'}
            $script:chatBridgeUiError=[string]$results[-1].error
            $state=Read-ChatBridgeState -StateDirectory $script:chatBridgeStateDirectory
            $state.error=$results[-1].error
            Set-ChatBridgeView $state
            return
        }
    }
    if(-not $script:chatBridgeJob){Set-ChatBridgeView (Read-ChatBridgeState -StateDirectory $script:chatBridgeStateDirectory)}
}

function Initialize-LauncherChatBridge {
    param($Window,[string]$StateDirectory=(Get-ChatBridgePaths).State)
    $script:chatBridgeWindow=$Window
    $script:chatBridgeProjectRoot=(Get-ChatBridgePaths).Root
    $script:chatBridgeStateDirectory=$StateDirectory
    $script:chatBridgeJob=$null
    $script:chatBridgeAction=''
    $script:chatBridgeUiError=''
    $script:chatBridgeTunnelBaseline=$Window.FindName('ChatTunnelId').Text
    $Window.FindName('ChatProjectPath').Text=$script:chatBridgeProjectRoot
    $Window.FindName('ChatStartButton').Add_Click({Invoke-ChatBridgeUiAction start})
    $Window.FindName('ChatStopButton').Add_Click({Invoke-ChatBridgeUiAction stop})
    $Window.FindName('ChatCheckButton').Add_Click({Invoke-ChatBridgeUiAction verify})
    $Window.FindName('ChatTunnelPageButton').Add_Click({Start-Process 'https://platform.openai.com/settings/organization/tunnels'})
    $Window.FindName('ChatKeyPageButton').Add_Click({Start-Process 'https://platform.openai.com/settings/organization/api-keys'})
    $Window.FindName('ChatPluginPageButton').Add_Click({Start-Process 'https://chatgpt.com/plugins'})
    $Window.FindName('ChatConnectButton').Add_Click({
        try{
            $tunnelId=$script:chatBridgeWindow.FindName('ChatTunnelId').Text.Trim()
            $password=$script:chatBridgeWindow.FindName('ChatApiKey')
            $json=@{tunnel_id=$tunnelId;api_key=$password.Password}|ConvertTo-Json -Compress
            Invoke-ChatBridgeUiAction connect -InputJson $json
        }catch{
            $script:chatBridgeUiError=$_.Exception.Message
            Set-ChatBridgeView (Read-ChatBridgeState -StateDirectory $script:chatBridgeStateDirectory)
        }finally{$json=$null}
    })
    $script:chatBridgeTimer=New-Object Windows.Threading.DispatcherTimer
    $script:chatBridgeTimer.Interval=[TimeSpan]::FromSeconds(1)
    $script:chatBridgeTimer.Add_Tick({Refresh-ChatBridgeUi;Update-ChatBridgePolling})
    $Window.FindName('WorkspaceTabs').Add_SelectionChanged({param($sender,$event)
        if($event.Source -eq $sender){
            if($sender.SelectedItem.Tag -eq 'chat'){Refresh-ChatBridgeUi}
            Update-ChatBridgePolling
        }
    })
    $Window.Add_StateChanged({Update-ChatBridgePolling})
    $Window.Add_Closing({
        param($sender,$event)
        if($script:chatBridgeJob){
            $event.Cancel=$true
            $script:chatBridgeWindow.FindName('WorkspaceTabs').SelectedValue='chat'
            $script:chatBridgeWindow.FindName('ChatBridgeDetail').Text='接入操作正在进行，完成后即可关闭助手。'
            $script:chatBridgeWindow.UpdateLayout()
            $script:chatBridgeWindow.FindName('ChatBridgeDetail').BringIntoView()
        }
    })
    $Window.Add_Closed({$script:chatBridgeTimer.Stop()})
    Set-ChatBridgeView (Read-ChatBridgeState -StateDirectory $StateDirectory)
    Invoke-ChatBridgeUiAction restore
    Update-ChatBridgePolling
}
