param([Parameter(Mandatory=$true)][string]$AppRoot,[Parameter(Mandatory=$true)][string]$OutputRoot)
$ErrorActionPreference='Stop'
$AppRoot=[IO.Path]::GetFullPath($AppRoot)
[void][IO.Directory]::CreateDirectory($OutputRoot)
$saved=@{}
foreach($key in @('USERPROFILE','APPDATA','LOCALAPPDATA')){$saved[$key]=[Environment]::GetEnvironmentVariable($key,'Process')}
try {
    $env:USERPROFILE=Join-Path $OutputRoot '测试 用户'
    $env:APPDATA=Join-Path $env:USERPROFILE 'Roaming'
    $env:LOCALAPPDATA=Join-Path $env:USERPROFILE 'Local'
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
    $native=@(Get-Codex1EnvironmentCandidates -ProfileDir (Join-Path $env:USERPROFILE '.codex')|Where-Object EnvironmentId -eq 'portable-native')
    if($native.Count -ne 1 -or -not $native.IsSelectable){throw 'The default network entry is unavailable.'}
    $preflights=@(foreach($name in @('.codex','.codex1')){
        $data=& (Join-Path $AppRoot 'start-codex1.ps1') -ProfileDir (Join-Path $env:USERPROFILE $name)
        if($data.Status -ne 'validated' -or $data.LaunchMode -ne 'portable'){throw 'Official package preflight failed.'}
        [pscustomobject]@{Profile=$name;Status=$data.Status}
    })
    & {
        . (Join-Path $AppRoot 'repair\core.ps1')
        $script:RepairResults=[Collections.Generic.List[object]]::new()
        Repair-Codex1ActiveAdapter -ConfigRoot (Join-Path $env:USERPROFILE '.codex1') -BuildAdapter
        Test-Codex1LaunchComponents
        if(-not @($script:RepairResults|Where-Object {$_.Name -eq '实际时区后台' -and $_.State -eq 'skipped'}).Count -or
            -not @($script:RepairResults|Where-Object {$_.Name -eq '官方后端' -and $_.State -eq 'ok'}).Count){
            throw 'Portable repair did not use the official backend policy.'
        }
    }
    Add-Type -AssemblyName PresentationCore,PresentationFramework,WindowsBase
    $uiPath=Join-Path $AppRoot 'launcher-ui.ps1'
    $source=[IO.File]::ReadAllText($uiPath)
    $source=$source.Replace('$script:launcherWindowLease = Enter-LauncherWindow -Scope $PSScriptRoot','$script:launcherWindowLease = $null')
    $source=$source.Replace('if ($null -eq $script:launcherWindowLease) { return }','')
    $source=$source.Replace('Connect-LauncherWindow -Window $window -Lease $script:launcherWindowLease','')
    $source=$source -replace '(?m)^\$window\.ShowDialog\(\) \| Out-Null\s*$',''
    $tokens=$null;$parseErrors=$null
    $ast=[Management.Automation.Language.Parser]::ParseInput($source,$uiPath,[ref]$tokens,[ref]$parseErrors)
    if($parseErrors){throw 'Portable UI parsing failed.'}
    . ($ast.GetScriptBlock())
    if(-not $startButton.IsEnabled -or -not $basicStartButton.IsEnabled -or $candidateList.SelectedItem.EnvironmentId -ne 'portable-native'){throw 'First-run UI did not select an immediately usable network.'}
    if($window.FindName('SourcePicker').SelectedItem.Id -ne 'system'){throw 'The UI selected an unconfigured private source.'}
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
        foreach($button in @($basicStartButton,$validateButton,$startButton)){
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
    $window.Close()
    [pscustomobject]@{Status='passed';Python='embedded';Preflights=$preflights;FirstRunReady=$true;Renders=$renders}|ConvertTo-Json -Depth 5 -Compress
} finally {
    foreach($key in $saved.Keys){[Environment]::SetEnvironmentVariable($key,$saved[$key],'Process')}
}
