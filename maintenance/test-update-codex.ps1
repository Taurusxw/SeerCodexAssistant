$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'update-codex.ps1')
$root=Join-Path (Split-Path $PSScriptRoot) ('.runtime\update-test\'+[guid]::NewGuid().ToString('N'))
$oldLocal=$env:LOCALAPPDATA
$oldProfile=$env:USERPROFILE
function Assert-Result($ok,$message){if(-not $ok){throw $message}}
function Get-CodexDesktopPackage {
    [pscustomobject]@{Version=$script:registered;PackageFamilyName='OpenAI.Codex_2p2nqsd0c76g0';Architecture='X64'
        SignatureKind='Store';Publisher='CN=fixture';InstallLocation=(Join-Path $root 'registered')}
}
function Get-UpdateResource($Url,$File){
    if($File){
        $script:downloads++
        [IO.Compression.ZipFile]::CreateFromDirectory($manifestDir,$File)
    }elseif($Url -like 'https://api.github.com/*'){
        if($script:cliOffline){throw 'CLI offline'}
        [pscustomobject]@{draft=$false;prerelease=$script:preview;tag_name='rust-v0.177.4'}
    }else{
        if($script:offline){throw 'Desktop offline'}
        [pscustomobject]@{schemaVersion=1;packageVersion='26.1.10.0';packages=@(
            @{architecture='x64';downloadUrl=$script:url}
        )}
    }
}
function Get-AuthenticodeSignature($LiteralPath){
    [pscustomobject]@{Status=$script:signature;SignerCertificate=@{Subject='CN=fixture'}}
}
function Add-AppxPackage {
    [CmdletBinding()]param($Path,[switch]$DeferRegistrationWhenPackagesAreInUse)
    Assert-Result ($DeferRegistrationWhenPackagesAreInUse -and [IO.File]::Exists($Path)) 'Expected deferred installation'
    $script:installs++
    [void][IO.Directory]::CreateDirectory($staged)
    [IO.File]::WriteAllText((Join-Path $staged 'AppxManifest.xml'),'fixture')
}
function Get-CodexCliVersion($CliPath){'0.177.4'}
function Invoke-FixtureFailure {
    $failed=$false
    try { $null=Invoke-CodexUpdate $root -Apply } catch {
        if($_.Exception.Message -ne 'Codex update incomplete.'){throw}
        $failed=$true
    }
    Assert-Result $failed 'Invalid input must be rejected'
    Read-CodexUpdateStatus $root
}
try{
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $env:LOCALAPPDATA=$root
    $env:USERPROFILE=$root
    $manifestDir=Join-Path $root 'manifest'
    $staged=Join-Path $root 'OpenAI.Codex_26.1.10.0_x64__2p2nqsd0c76g0'
    $bin=Join-Path $root 'Programs\OpenAI\Codex\bin'
    $current=Join-Path $root '.codex\packages\standalone\current'
    foreach($dir in $manifestDir,$bin,$current){[void][IO.Directory]::CreateDirectory($dir)}
    [IO.File]::WriteAllText((Join-Path $bin 'codex.exe'),'unused')
    [IO.File]::WriteAllText((Join-Path $current 'codex-package.json'),'{"version":"0.177.4","layoutVersion":1,"variant":"codex","target":"x86_64-pc-windows-msvc"}')
    $manifest=Join-Path $manifestDir 'AppxManifest.xml'
    $xml='<Package><Identity Name="OpenAI.Codex" Publisher="CN=fixture" Version="26.1.10.0" ProcessorArchitecture="x64" /></Package>'
    $script:registered='26.1.9.0'
    $script:preview=$false
    $script:signature='Valid'
    $script:installs=$script:downloads=0
    $script:url='https://invalid.test/releases/26.1.10.0/ChatGPT-x64.msix'
    $status=Invoke-FixtureFailure
    Assert-Result ($status.desktop.state -eq 'failed' -and $status.cli.state -eq 'current' -and $downloads -eq 0) 'Reject unexpected URLs before download'
    $script:url='https://persistent.oaistatic.com/codex-app-prod/releases/26.1.10.0/ChatGPT-x64.msix'
    $status=Invoke-CodexUpdate $root | ConvertFrom-Json
    Assert-Result ($status.desktop.state -eq 'available' -and $downloads -eq 0) 'Check must never install'
    $script:signature='NotSigned'
    [IO.File]::WriteAllText($manifest,$xml)
    $status=Invoke-FixtureFailure
    Assert-Result ($status.desktop.error -like '*signature*' -and $installs -eq 0) 'Reject unsigned package'
    $script:signature='Valid'
    [IO.File]::WriteAllText($manifest,$xml.Replace('x64','arm64'))
    $status=Invoke-FixtureFailure
    Assert-Result ($status.desktop.error -like '*identity*' -and $installs -eq 0) 'Reject wrong MSIX architecture'
    [IO.File]::WriteAllText($manifest,$xml)
    $script:cliOffline=$true
    $status=Invoke-FixtureFailure
    Assert-Result ($installs -eq 1 -and $status.desktop.state -eq 'deferred' -and $status.cli.state -eq 'failed') 'CLI failure must not block desktop update'
    $downloadCount=$downloads
    $script:cliOffline=$false
    $script:offline=$true
    $status=Invoke-FixtureFailure
    Assert-Result ($status.desktop.pending -eq '26.1.10.0' -and $status.cli.state -eq 'current') 'Keep pending version while offline'
    $script:offline=$false
    $status=Invoke-CodexUpdate $root -Apply | ConvertFrom-Json
    Assert-Result ($status.desktop.state -eq 'deferred' -and $downloads -eq $downloadCount -and $installs -eq 1) 'Do not download twice'
    $script:registered='26.1.11.0'
    $script:preview=$true
    $status=Invoke-FixtureFailure
    Assert-Result ($status.cli.state -eq 'failed' -and -not $status.desktop.pending -and $status.desktop.state -eq 'current' -and $installs -eq 1) 'Reject preview and downgrade, clear stale pending'
    'Update checks passed'
}finally{
    $env:LOCALAPPDATA=$oldLocal
    $env:USERPROFILE=$oldProfile
    $base=[IO.Path]::GetFullPath((Join-Path (Split-Path $PSScriptRoot) '.runtime\update-test'))+'\'
    if([IO.Directory]::Exists($root) -and (Resolve-Path -LiteralPath $root).Path.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)){
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
