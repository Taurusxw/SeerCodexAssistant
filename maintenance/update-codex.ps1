#requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('Check','Apply','Register')][string]$Action='Check')

$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'instances\desktop.ps1')

function Register-CodexUpdateStartup {
    $startup=[Environment]::GetFolderPath('Startup')
    $link=Join-Path $startup 'OpenAI Codex Reliable Update.lnk'
    $watcher=Join-Path $PSScriptRoot 'watch-codex-updates.pyw'
    $cfg=Join-Path (Split-Path $PSScriptRoot) 'strict-network\.venv\pyvenv.cfg'
    $pythonHome=(Get-Content -LiteralPath $cfg | Where-Object {$_ -like 'home = *'}) -replace '^home = ',''
    $python=Join-Path $pythonHome 'pythonw.exe'
    if(-not [IO.File]::Exists($python) -or -not [IO.File]::Exists($watcher)){throw 'Missing local update runtime.'}
    $shell=New-Object -ComObject WScript.Shell
    $shortcut=$shell.CreateShortcut($link)
    $arguments='-I -B "'+$watcher+'"'
    if([IO.File]::Exists($link)){
        if($shortcut.TargetPath -ieq $python -and $shortcut.Arguments -ieq $arguments){return $link}
        $legacy=Join-Path $env:LOCALAPPDATA 'OpenAI\CodexUpdateFix\Update-Codex.ps1'
        if([IO.Path]::GetFileName($shortcut.TargetPath) -ine 'powershell.exe' -or
            -not $shortcut.Arguments.EndsWith('-File "'+$legacy+'"',[StringComparison]::OrdinalIgnoreCase)){
            throw 'A different startup entry already uses this name.'
        }
        $backup=Join-Path $env:LOCALAPPDATA 'SeerCodexAssistant\updates\previous-startup'
        [void][IO.Directory]::CreateDirectory($backup)
        $original=Join-Path $backup ([IO.Path]::GetFileName($link))
        if(-not [IO.File]::Exists($original)){[IO.File]::Copy($link,$original)}
    }
    $shortcut.TargetPath=$python
    $shortcut.Arguments=$arguments
    $shortcut.WorkingDirectory=$PSScriptRoot
    $shortcut.Description='SeerCodexAssistant - official Codex desktop and CLI updates'
    $shortcut.Save()
    $link
}

function Get-UpdateResource {
    param([string]$Url,[string]$File)
    $options=@('-q','--proto','=https','--fail','--silent','--show-error','--retry','1','--connect-timeout','15')
    if($File){$options+=@('--max-time','900','--output',$File)}
    else{$options+=@('--max-time','30','--max-filesize','4194304')}
    $raw=& (Join-Path ([Environment]::SystemDirectory) 'curl.exe') @options $Url
    if($LASTEXITCODE -ne 0){throw "Official release request failed (curl $LASTEXITCODE)."}
    if(-not $File){($raw -join [Environment]::NewLine) | ConvertFrom-Json}
}

function Get-DesktopRelease {
    $origin='https://persistent.oaistatic.com/codex-app-prod'
    $feed=Get-UpdateResource "$origin/windows-release.json"
    $version=[string]$feed.packageVersion
    $packages=@($feed.packages | Where-Object architecture -eq 'x64')
    if($feed.schemaVersion -ne 1 -or $version -cnotmatch '^[0-9]+(\.[0-9]+){3}$' -or $packages.Count -ne 1 -or
        $packages[0].downloadUrl -cne "$origin/releases/$version/ChatGPT-x64.msix"){
        throw 'Invalid Windows x64 release manifest.'
    }
    [pscustomobject]@{Version=[version]$version;Url=$packages[0].downloadUrl}
}

function Assert-OfficialDesktopPackage {
    param($Package)
    if($Package.PackageFamilyName -cne 'OpenAI.Codex_2p2nqsd0c76g0' -or $Package.SignatureKind -ne 'Store' -or $Package.Architecture -ne 'X64'){
        throw 'Only the official Windows x64 store package is supported.'
    }
}

function Assert-DesktopUpdate {
    param([string]$File,$Package,[version]$Version)
    $signature=Get-AuthenticodeSignature -LiteralPath $File
    if($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -cne $Package.Publisher){
        throw 'The MSIX signature or publisher does not match the installed Codex app.'
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive=[IO.Compression.ZipFile]::OpenRead($File)
    try {
        $stream=$archive.GetEntry('AppxManifest.xml').Open()
        $reader=[Xml.XmlReader]::Create($stream)
        try {
            $xml=[Xml.XmlDocument]::new()
            $xml.Load($reader)
            $id=$xml.DocumentElement.Identity
            if($id.Name -cne 'OpenAI.Codex' -or $id.Publisher -cne $Package.Publisher -or
                $id.ProcessorArchitecture -cne 'x64' -or $id.Version -cne $Version.ToString()){
                throw 'The MSIX identity does not match the official release.'
            }
        } finally { $reader.Dispose(); $stream.Dispose() }
    } finally { $archive.Dispose() }
}

function Invoke-DesktopUpdate {
    param($Result,$Previous,[string]$Directory,[switch]$Apply)
    $package=Get-CodexDesktopPackage
    Assert-OfficialDesktopPackage $package
    $Result.installed=[string]$package.Version
    # A deferred registration keeps the old version registered until the app closes.
    $pending=[string]$Previous.desktop.pending
    if($pending -match '^[0-9]+(\.[0-9]+){3}$' -and [version]$pending -gt [version]$package.Version){
        $staged=Join-Path (Split-Path $package.InstallLocation) "OpenAI.Codex_$($pending)_x64__2p2nqsd0c76g0\AppxManifest.xml"
        if([IO.File]::Exists($staged)){$Result.pending=$pending}
    }
    $release=Get-DesktopRelease
    $Result.latest=$release.Version.ToString()
    if($Result.pending -and [version]$Result.pending -ge $release.Version){$Result.state='deferred';return}
    if([version]$package.Version -ge $release.Version){$Result.state='current';return}
    $Result.state='available'
    if(-not $Apply){return}
    if(-not (Get-Command Add-AppxPackage).Parameters.ContainsKey('DeferRegistrationWhenPackagesAreInUse')){
        throw 'Windows does not support deferred registration.'
    }
    $file=Join-Path $Directory "ChatGPT-x64-$($release.Version).msix"
    try {
        if(-not [IO.File]::Exists($file)){Get-UpdateResource $release.Url $file}
        Assert-DesktopUpdate $file $package $release.Version
        # Windows Store might have updated the app during the download.
        $current=Get-CodexDesktopPackage
        Assert-OfficialDesktopPackage $current
        if([version]$current.Version -lt $release.Version){
            Add-AppxPackage -Path $file -DeferRegistrationWhenPackagesAreInUse -ErrorAction Stop
            $current=Get-CodexDesktopPackage
        }
        $Result.installed=[string]$current.Version
        if([version]$current.Version -lt $release.Version){
            $Result.pending=$Result.latest
            $Result.state='deferred'
        }else{$Result.state='updated';$Result.pending=$null}
    } finally {
        if([IO.File]::Exists($file)){[IO.File]::Delete($file)}
    }
}

function Invoke-StandaloneUpdate {
    param($Result,[switch]$Apply)
    $homeDir=Join-Path $env:USERPROFILE '.codex'
    $current=Join-Path $homeDir 'packages\standalone\current'
    $cli=Join-Path $env:LOCALAPPDATA 'Programs\OpenAI\Codex\bin\codex.exe'
    if(-not [IO.File]::Exists($cli)){$Result.state='absent';return}
    $layout=[IO.File]::ReadAllText((Join-Path $current 'codex-package.json')) | ConvertFrom-Json
    $Result.installed=Get-CodexCliVersion -CliPath $cli
    if($layout.layoutVersion -ne 1 -or $layout.variant -cne 'codex' -or $layout.target -cne 'x86_64-pc-windows-msvc' -or
        $layout.version -cne $Result.installed -or $Result.installed -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$'){
        throw 'Expected an official stable standalone CLI installation.'
    }
    $release=Get-UpdateResource 'https://api.github.com/repos/openai/codex/releases/latest'
    if($release.draft -ne $false -or $release.prerelease -ne $false -or $release.tag_name -cnotmatch '^rust-v([0-9]+\.[0-9]+\.[0-9]+)$'){
        throw 'Invalid stable Codex CLI release.'
    }
    $Result.latest=$Matches[1]
    if([version]$Result.installed -ge [version]$Result.latest){$Result.state='current';return}
    $Result.state='available'
    if(-not $Apply){return}
    $original=$env:CODEX_HOME
    try {
        $env:CODEX_HOME=$homeDir
        & $cli update | Out-Null
        if($LASTEXITCODE -ne 0){throw "codex update exited with $LASTEXITCODE."}
    } finally { $env:CODEX_HOME=$original }
    $Result.installed=Get-CodexCliVersion -CliPath $cli
    if($Result.installed -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$' -or [version]$Result.installed -lt [version]$Result.latest){
        throw 'The updated CLI version could not be verified.'
    }
    $Result.state='updated'
}

function Invoke-CodexUpdate {
    param([string]$Directory,[switch]$Apply)
    if($Apply){
        [void][IO.Directory]::CreateDirectory($Directory)
        $lock=[IO.File]::Open((Join-Path $Directory 'update.lock'),'OpenOrCreate','ReadWrite','None')
    }
    try {
        $previous=Read-CodexUpdateStatus $Directory
        $status=[ordered]@{desktop=@{};cli=@{}}
        try { Invoke-DesktopUpdate $status.desktop $previous $Directory -Apply:$Apply }
        catch { $status.desktop.state='failed'; $status.desktop.error=$_.Exception.Message }
        try { Invoke-StandaloneUpdate $status.cli -Apply:$Apply }
        catch { $status.cli.state='failed'; $status.cli.error=$_.Exception.Message }
        $status.checkedAt=[DateTimeOffset]::Now.ToString('o')
        $json=$status | ConvertTo-Json -Depth 4
        if($Apply){
            $path=Join-Path $Directory 'status.json'
            $tmp=Join-Path $Directory 'status.new'
            [IO.File]::WriteAllText($tmp,$json)
            if([IO.File]::Exists($path)){[IO.File]::Replace($tmp,$path,[NullString]::Value)}
            else{[IO.File]::Move($tmp,$path)}
        }
        $json
        if($status.desktop.state -eq 'failed' -or $status.cli.state -eq 'failed'){throw 'Codex update incomplete.'}
    } finally { if($Apply){$lock.Dispose()} }
}

if($MyInvocation.InvocationName -eq '.'){return}
if($Action -eq 'Register'){Register-CodexUpdateStartup;return}
Invoke-CodexUpdate -Directory (Join-Path $env:LOCALAPPDATA 'SeerCodexAssistant\updates') -Apply:($Action -eq 'Apply')
