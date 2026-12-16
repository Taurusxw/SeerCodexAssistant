function Get-CodexDesktopPackage {
    $package=Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop |
        Where-Object {$_.Architecture -eq 'X64'} |
        Sort-Object {[version]$_.Version} -Descending |
        Select-Object -First 1
    if(-not $package){throw '未找到当前用户的 x64 Codex 安装包。'}
    $package
}

function Read-CodexUpdateStatus {
    param([string]$Directory=(Join-Path $env:LOCALAPPDATA 'SeerCodexAssistant\updates'))
    $file=Join-Path $Directory 'status.json'
    if([IO.File]::Exists($file)){
        try { [IO.File]::ReadAllText($file) | ConvertFrom-Json -ErrorAction Stop } catch { return }
    }
}

function Format-CodexDesktopVersion {
    param($Installed,$Update)
    $version=[string]$Installed.Package.Version
    if(-not $version){return}
    $label="桌面版 $version"
    $pending=$null
    if([version]::TryParse([string]$Update.desktop.pending,[ref]$pending) -and $pending -gt [version]$version){
        $label="Codex $version · 退出后启用 $pending"
    }elseif($Update.desktop.state -eq 'failed'){
        $label+=' · 桌面版更新未完成'
    }elseif($Update.cli.state -eq 'failed'){
        $label+=' · 独立 CLI 更新未完成'
    }
    if($Installed.Version){$label+=" · 内置 CLI $($Installed.Version)"}
    $label
}

function Get-CodexDesktopBundledCliPath {
    param($Package=(Get-CodexDesktopPackage))
    foreach($relative in @('app\resources\codex.exe','app\resources\bin\codex.exe','app\resources\bin\codex')){
        $path=Join-Path $Package.InstallLocation $relative
        if([IO.File]::Exists($path)){return $path}
    }
}

function Get-CodexDesktopApplication {
    param($Package)
    $manifest=Get-AppxPackageManifest -Package $Package.PackageFullName
    $apps=@($manifest.Package.Applications.Application|Where-Object {$_.Id -eq 'App' -and $_.Executable -match 'ChatGPT\.exe$'})
    if($apps.Count -ne 1){throw '无法核对 Codex 官方应用入口。'}
    $root=[IO.Path]::GetFullPath($Package.InstallLocation).TrimEnd('\')+'\'
    $path=[IO.Path]::GetFullPath((Join-Path $root ($apps[0].Executable -replace '/','\')))
    if(-not $path.StartsWith($root,[StringComparison]::OrdinalIgnoreCase) -or -not [IO.File]::Exists($path)){
        throw 'Codex 官方应用入口文件缺失或超出安装目录。'
    }
    [pscustomobject]@{Id=$apps[0].Id;Executable=$path}
}

function Get-CodexCliVersion {
    param([string]$CliPath,[ValidateRange(10,30000)][int]$TimeoutMilliseconds=3000)
    $path=[IO.Path]::GetFullPath($CliPath)
    $info=[Diagnostics.ProcessStartInfo]::new($path,'--version')
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    if([IO.Path]::GetExtension($path) -in @('.cmd','.bat')){
        $info.FileName=Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
        $info.EnvironmentVariables['SEER_CODEX_CLI_PROBE_PATH']=$path
        $info.Arguments='/d /s /v:off /c ""%SEER_CODEX_CLI_PROBE_PATH%" --version"'
    }
    $process=[Diagnostics.Process]::new()
    $process.StartInfo=$info
    $started=$false
    $watch=[Diagnostics.Stopwatch]::StartNew()
    try{
        $started=$process.Start()
        if(-not $started){return}
        $stdout=$process.StandardOutput.ReadToEndAsync()
        $stderr=$process.StandardError.ReadToEndAsync()
        $remaining=[Math]::Max(0,$TimeoutMilliseconds-[int]$watch.ElapsedMilliseconds)
        if(-not $process.WaitForExit($remaining) -or $process.ExitCode -ne 0){return}
        $remaining=[Math]::Max(0,$TimeoutMilliseconds-[int]$watch.ElapsedMilliseconds)
        if(-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout,$stderr),$remaining)){return}
        $lines=$stdout.Result -split '\r?\n'
    }catch{return}
    finally{
        try{
            if($started -and -not $process.HasExited){$process.Kill();$null=$process.WaitForExit(200)}
        }catch{}
        finally{$process.Dispose()}
    }
    $versions=@(foreach($line in $lines){
        if($line.Trim() -match '^codex(?:-cli)?\s+(\d[A-Za-z0-9._+-]*)$'){$Matches[1]}
    })
    $versions=@($versions | Sort-Object -CaseSensitive -Unique)
    if($versions.Count -eq 1){$versions[0]}
}

function Get-CodexInstalledVersion {
    param([switch]$AllowUnknownVersion,$Package=(Get-CodexDesktopPackage))
    $path=Get-CodexDesktopBundledCliPath -Package $package
    if(-not $path){throw '已安装的 Codex 缺少可识别的官方后端。'}
    $file=Get-Item -LiteralPath $path -ErrorAction Stop
    $identity="$($package.PackageFullName)|$path|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)"
    if(-not $script:CodexInstalledCliProbe -or $script:CodexInstalledCliProbe.Identity -cne $identity){
        $version=[string](Get-CodexCliVersion -CliPath $path)
        $line=if($version){'codex-cli '+$version}else{''}
        $probe=[pscustomobject]@{Identity=$identity;VersionLine=$line;Version=$version}
        if($version){$script:CodexInstalledCliProbe=$probe}
    }else{$probe=$script:CodexInstalledCliProbe}
    if(-not $probe.Version -and -not $AllowUnknownVersion){throw '无法识别已安装 Codex 的 CLI 版本。'}
    [pscustomobject]@{Package=$package;CliPath=$path;VersionLine=$probe.VersionLine;Version=$probe.Version}
}

function Get-CodexDefaultAppDataDirectory {
    param($Package)
    if(-not $Package){$Package=Get-CodexDesktopPackage}
    if($script:CodexDefaultDesktopInstall -ine $Package.InstallLocation){
        $script:CodexDefaultDesktopParts=$null
    }
    if (-not $script:CodexDefaultDesktopParts) {
        $resources = Join-Path $package.InstallLocation 'app\resources'
        $ini = Join-Path $resources 'owl-app.ini'
        if (Test-Path -LiteralPath $ini -PathType Leaf) {
            $runtime = Get-Content -LiteralPath (Join-Path $resources 'owl-electron-app.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $name = @(Get-Content -LiteralPath $ini -Encoding UTF8 | Where-Object { $_ -match '^UserDataDirectoryName=' })
            if ($runtime.runtimeName -ne 'owl' -or $name.Count -ne 1) { throw 'Codex 的桌面运行时配置无法识别，请核对应用版本。' }
            $directory = ($name[0] -split '=', 2)[1].Trim()
            if ($directory -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._-]*$' -or $directory.EndsWith('.')) { throw 'Codex 的桌面资料目录名称无效。' }
            # Owl's native entry and notification activations use this inner browser profile.
            $script:CodexDefaultDesktopParts = @($directory, 'web', $directory)
        } else {
            $script:CodexDefaultDesktopParts = @('Codex')
        }
        $script:CodexDefaultDesktopInstall = $package.InstallLocation
    }
    $path = $env:APPDATA
    foreach ($part in $script:CodexDefaultDesktopParts) { $path = Join-Path $path $part }
    [IO.Path]::GetFullPath($path)
}
