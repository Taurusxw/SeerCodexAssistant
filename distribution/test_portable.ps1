param([Parameter(Mandatory=$true)][string]$AppRoot,[Parameter(Mandatory=$true)][string]$OutputRoot)
$ErrorActionPreference='Stop'
$AppRoot=[IO.Path]::GetFullPath($AppRoot)
$OutputRoot=[IO.Path]::GetFullPath($OutputRoot)
[void][IO.Directory]::CreateDirectory($OutputRoot)
$saved=@{}
foreach($key in @('USERPROFILE','APPDATA','LOCALAPPDATA')){$saved[$key]=[Environment]::GetEnvironmentVariable($key,'Process')}
try {
    $env:USERPROFILE=Join-Path $OutputRoot '测试 用户'
    $env:APPDATA=Join-Path $env:USERPROFILE 'AppData\Roaming'
    $env:LOCALAPPDATA=Join-Path $env:USERPROFILE 'AppData\Local'
    foreach($path in @($env:USERPROFILE,$env:APPDATA,$env:LOCALAPPDATA)){[void][IO.Directory]::CreateDirectory($path)}
    foreach($name in @('.codex','.codex1')){[void][IO.Directory]::CreateDirectory((Join-Path $env:USERPROFILE $name))}
    foreach($file in @(Get-ChildItem -LiteralPath $AppRoot -Filter '*.ps1' -Recurse -File)){
        $tokens=$null;$parseErrors=$null
        [Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$tokens,[ref]$parseErrors)|Out-Null
        if($parseErrors){throw ($file.Name+': '+($parseErrors.Message -join '; '))}
    }
    . (Join-Path $AppRoot 'launcher-core.ps1')
    $python=Get-CodexAssistantPython
    if(-not $python.StartsWith($AppRoot,[StringComparison]::OrdinalIgnoreCase)){throw 'Portable Python escaped the package.'}
    $importScript=Join-Path $OutputRoot 'runtime_imports.py'
    [IO.File]::WriteAllText($importScript,'import sys,psutil,yaml,numpy,tzdata,zstandard; from zoneinfo import ZoneInfo; assert str(ZoneInfo("America/Los_Angeles")); print("runtime-imports-passed")',[Text.UTF8Encoding]::new($false))
    $probe=& $python -I -X utf8 -B $importScript
    if($LASTEXITCODE -ne 0 -or $probe -ne 'runtime-imports-passed'){throw 'Embedded runtime imports failed.'}
    $native=Get-PortableNetworkCandidate
    if($native.EnvironmentId -ne 'portable-native' -or -not $native.IsSelectable){throw 'The default network entry is unavailable.'}
    $owner=Get-CodexSandboxOwnership
    $preflights=@(foreach($name in @('.codex','.codex1')){
        $profile=Join-Path $env:USERPROFILE $name
        if ($owner -and $owner.ProfileDir -ine $profile) {
            $blocked=$false
            try { $null=& (Join-Path $AppRoot 'start-codex1.ps1') -ProfileDir $profile }
            catch { if ($_.Exception.Message -notlike '*此实例需要独立沙盒后台*') { throw }; $blocked=$true }
            if (-not $blocked) { throw 'Portable launch used a sandbox registered to another profile.' }
            # Check the positive path with this temporary profile as the registered owner.
            $data=& {
                function Get-CodexSandboxOwnership { [pscustomobject]@{ProfileDir=$profile} }
                Start-PortableNativeCodex -ProfileDir $profile
            }
        } else { $data=& (Join-Path $AppRoot 'start-codex1.ps1') -ProfileDir $profile }
        if($data.Status -ne 'validated' -or $data.LaunchMode -ne 'portable'){throw 'Official package preflight failed.'}
        [pscustomobject]@{Profile=$name;Status=$data.Status}
    })
    & {
        . (Join-Path $AppRoot 'repair\core.ps1')
        $boundProfile=Join-Path $env:USERPROFILE '.codex'
        function Get-CodexSandboxOwnership { [pscustomobject]@{ProfileDir=$boundProfile} }
        foreach ($name in @('.codex','.codex1')) {
            $profile=Join-Path $env:USERPROFILE $name
            $script:RepairResults=[Collections.Generic.List[object]]::new()
            Repair-Codex1ActiveAdapter -ConfigRoot $profile -BuildAdapter
            Test-Codex1LaunchComponents
            $adapter=$script:RepairResults | Where-Object Name -eq '实际时区后台'
            $official=@($script:RepairResults | Where-Object {$_.Name -eq '官方后端' -and $_.State -eq 'ok'})
            if($profile -ieq $boundProfile){
                if($adapter.State -ne 'skipped' -or -not $official.Count){throw 'Portable repair did not use the registered official backend.'}
            } elseif ($adapter.State -ne 'attention' -or -not $adapter.RequiredForLaunch -or $official.Count) {
                throw 'Portable repair marked an incompatible sandbox backend ready.'
            }
        }
    }
    Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
    $uiPath=Join-Path $AppRoot 'launcher-ui.ps1'
    $source=[IO.File]::ReadAllText($uiPath)
    $source=$source.Replace('$script:launcherWindowLease = Enter-LauncherWindow -Scope $PSScriptRoot','$script:launcherWindowLease = $null')
    $source=$source.Replace('if ($null -eq $script:launcherWindowLease) { return }','')
    $source=$source.Replace('Connect-LauncherWindow -Window $window -Lease $script:launcherWindowLease','')
    $tokens=$null;$parseErrors=$null
    $ast=[Management.Automation.Language.Parser]::ParseInput($source,$uiPath,[ref]$tokens,[ref]$parseErrors)
    if($parseErrors){throw 'Portable UI parsing failed.'}
    . ($ast.GetScriptBlock())
    if(-not $startButton.IsEnabled -or $null -ne $window.FindName('EnhancedLaunchCheck') -or $candidateList.SelectedItem.EnvironmentId -ne 'portable-native'){throw 'First-run UI did not select a usable official backend.'}
    if($script:activeInstance.Id -ne 'codex' -or $window.FindName('SourcePicker').SelectedItem.Id -ne 'system'){throw 'First run must select the main instance and configured local network.'}
    if(-not $window.FindName('NewInstanceButton').IsEnabled -or -not $window.FindName('CockpitAccountPicker').IsEnabled){
        throw 'Portable UI did not expose the instance and account actions.'
    }
    & {
        $script:maintenanceInstance=[pscustomobject]@{Running=$false;Status='closed'}
        try {
            Update-MaintenanceControls -LauncherBusy $false
            if($null -ne $window.FindName('BuildAdapterCheck')){
                throw 'Portable repair exposed local compilation.'
            }
        } finally {
            $script:maintenanceInstance=$null
            Update-MaintenanceControls -LauncherBusy $false
        }
    }
    if($window.FindName('ApplyCockpitAccountButton').IsEnabled){throw 'Portable UI offers to switch without a selected account.'}
    if(-not (Test-Path -LiteralPath (Join-Path $AppRoot 'standalone-helper\seer-cockpit-accounts.exe') -PathType Leaf)){
        throw 'Portable package lacks the Cockpit account component.'
    }
    $bundledRuntime=Get-FileHash -LiteralPath (Join-Path $AppRoot 'runtime\python\vcruntime140.dll')
    $accountRuntime=Get-FileHash -LiteralPath (Join-Path $AppRoot 'standalone-helper\vcruntime140.dll')
    if($accountRuntime.Hash -ne $bundledRuntime.Hash){throw 'Cockpit runtime does not match the embedded runtime.'}
    $renders=@()
    foreach($size in @(@(704,720),@(504,521))){
        $surface=$window.Content;$width=$size[0];$height=$size[1]
        $surface.Measure((New-Object Windows.Size($width,$height)))
        $surface.Arrange((New-Object Windows.Rect(0,0,$width,$height)));$surface.UpdateLayout()
        $sourcePicker=$window.FindName('SourcePicker')
        $labelSlot=$sourcePicker.Template.FindName('SelectionContent',$sourcePicker)
        $typeface=New-Object Windows.Media.Typeface($sourcePicker.FontFamily,$sourcePicker.FontStyle,$sourcePicker.FontWeight,$sourcePicker.FontStretch)
        $label=New-Object Windows.Media.FormattedText($sourcePicker.SelectedItem.Label,[Globalization.CultureInfo]::CurrentCulture,[Windows.FlowDirection]::LeftToRight,$typeface,$sourcePicker.FontSize,$sourcePicker.Foreground)
        if($null -eq $labelSlot -or $labelSlot.ActualWidth+1 -lt $label.Width){throw "Portable network source label is clipped at $width pixels."}
        foreach($button in @($validateButton,$startButton)){
            $bounds=$button.TransformToAncestor($surface).TransformBounds((New-Object Windows.Rect(0,0,$button.ActualWidth,$button.ActualHeight)))
            if($bounds.Left -lt 0 -or $bounds.Right -gt $width+1 -or $bounds.Bottom -gt $height+1){throw 'Portable first-run actions overflowed.'}
        }
        $bitmap=New-Object Windows.Media.Imaging.RenderTargetBitmap($width,$height,96,96,[Windows.Media.PixelFormats]::Pbgra32)
        $bitmap.Render($surface);$encoder=New-Object Windows.Media.Imaging.PngBitmapEncoder
        $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $path=Join-Path $OutputRoot ("portable-"+$width+'.png');$stream=[IO.File]::Create($path)
        try{$encoder.Save($stream)}finally{$stream.Dispose()}
        $renders+=$path
    }
    Save-CodexLauncherView -ProfileDir $script:activeInstance.ProfileDir -Source clash -SelectedId 'custom-2'
    Restore-LauncherConfiguration
    if($sourcePicker.SelectedItem.Id -ne 'clash' -or $startButton.IsEnabled -or $validateButton.IsEnabled -or
        $script:proxyView.ClashId -ne 'custom-2' -or $statusDetail.Text -notlike '*上次选择的线路*') {
        throw 'Missing Clash snapshot did not preserve the saved route and block launch.'
    }
    $statePath=Join-Path $script:activeInstance.ProfileDir 'clash-runtime\environments.json'
    try {
        [IO.File]::WriteAllText($statePath,'{ invalid catalog associations')
        $refreshButton.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent)))
        if(-not $script:refreshJob){throw 'Portable refresh did not create its background job.'}
        $null=Wait-Job -Job $script:refreshJob -Timeout 20
        Complete-LauncherJobs
        if($statusText.Text -ne '无法读取启动环境' -or $statusDetail.Text -notlike '*套装准备失败*' -or
            $sourcePicker.SelectedItem.Id -ne 'clash' -or $script:proxyView.ClashId -ne 'custom-2' -or $startButton.IsEnabled) {
            throw 'Portable refresh hid the provider error or changed the saved route.'
        }
    } finally { [IO.File]::Delete($statePath) }
    $sourcePicker.SelectedItem=$sourcePicker.Items | Where-Object Id -eq 'system' | Select-Object -First 1
    if(-not $startButton.IsEnabled -or $candidateList.SelectedItem.EnvironmentId -ne 'portable-native') {
        throw 'Explicitly changing to the configured local network did not restore launch.'
    }
    & {
        function Get-PortableSettings { throw 'app\portable-settings.json 的 schema_version 无效，应为 1。' }
        Restore-LauncherConfiguration
        if($startButton.IsEnabled -or $validateButton.IsEnabled -or $statusDetail.Text -notmatch 'schema_version' -or
            $window.FindName('StatusPanel').Visibility -ne 'Visible') {
            throw 'Invalid portable settings did not render an actionable launch-page error.'
        }
    }
    $customProfile=Join-Path $env:USERPROFILE '自建实例'
    $custom=New-CodexAssistantInstance -Name '自建实例' -ProfileDir $customProfile
    $customPreflight=& {
        function Get-CodexSandboxOwnership { [pscustomobject]@{ProfileDir=$customProfile} }
        Start-PortableNativeCodex -ProfileDir $customProfile
    }
    if($customPreflight.Status -ne 'validated' -or $customPreflight.ProfileDir -cne $customProfile -or
        (Get-CodexAssistantSelectedInstance).Id -ne $custom.Id){throw 'Portable custom instance preflight did not use the registered profile.'}
    $window.Close()
    [pscustomobject]@{Status='passed';Python='embedded';Preflights=$preflights;CustomInstancePreflight=$true;FirstRunReady=$true;Renders=$renders}|ConvertTo-Json -Depth 5 -Compress
} finally {
    foreach($key in $saved.Keys){[Environment]::SetEnvironmentVariable($key,$saved[$key],'Process')}
}
