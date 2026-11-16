param(
    [Parameter(Mandatory=$true)][string]$ProfileDir,
    [Parameter(Mandatory=$true)][string]$ElectronDataDir,
    [Parameter(Mandatory=$true)][ValidateRange(1,65535)][int]$ProxyPort,
    [string]$CodexCliPath,
    [string]$TimeZone,
    [switch]$Start
)
$ErrorActionPreference = 'Stop'
$ProfileDir = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
$ElectronDataDir = [IO.Path]::GetFullPath($ElectronDataDir).TrimEnd('\')
foreach ($path in @($ProfileDir, $ElectronDataDir)) {
    if (-not (Test-Path -LiteralPath $path -PathType Container)) { throw "Instance directory does not exist: $path" }
}
if (-not (Get-NetTCPConnection -LocalAddress 127.0.0.1 -LocalPort $ProxyPort -State Listen -ErrorAction SilentlyContinue)) { throw 'The selected local proxy is not listening.' }
$proxy = "socks5h://127.0.0.1:$ProxyPort"
$dotenv = Join-Path $ProfileDir '.env'
if (Test-Path -LiteralPath $dotenv -PathType Leaf) {
    $lines = Get-Content -LiteralPath $dotenv -Encoding UTF8
    foreach ($key in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')) {
        $matching = @($lines | Where-Object { $_ -match "^$key=" })
        if ($matching.Count -gt 1 -or ($matching.Count -eq 1 -and $matching[0].Substring($key.Length + 1).Trim() -ine $proxy)) { throw "The instance .env contains a conflicting $key." }
    }
}
if ($Start) {
    $running = @(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($ElectronDataDir, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($running.Count) { throw 'This Electron profile is already running.' }
}
. (Join-Path $PSScriptRoot 'package-launcher.ps1')
$helper = Get-CodexPackageHelper
if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'Standalone package helper has not been built.' }
$package = Get-AppxPackage -Name 'OpenAI.Codex' | Where-Object { $_.Architecture -eq 'X64' } | Select-Object -First 1
if (-not $package) { throw 'The registered x64 Codex package was not found.' }
$manifest = Get-AppxPackageManifest -Package $package.PackageFullName
$app = @($manifest.Package.Applications.Application | Where-Object { $_.Id -eq 'App' -and $_.Executable -match 'ChatGPT\.exe$' })
if ($app.Count -ne 1) { throw 'Could not identify the registered Codex GUI entry.' }
$exe = Join-Path $package.InstallLocation ($app[0].Executable -replace '/', '\')
if ($CodexCliPath) {
    $CodexCliPath = [IO.Path]::GetFullPath($CodexCliPath)
    if (-not (Test-Path -LiteralPath $CodexCliPath -PathType Leaf)) { throw 'The selected Codex backend does not exist.' }
    $bundledCli = Join-Path $package.InstallLocation 'app\resources\codex.exe'
    $officialVersion = (& $bundledCli --version | Select-Object -First 1).Trim()
    $customVersion = (& $CodexCliPath --version | Select-Object -First 1).Trim()
    if ($customVersion -ne $officialVersion) { throw 'Codex backend version does not match the installed app.' }
    foreach ($name in @('codex-code-mode-host.exe', 'codex-windows-sandbox-setup.exe', 'codex-command-runner.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path (Split-Path $CodexCliPath) $name) -PathType Leaf)) { throw "Missing runtime helper: $name" }
    }
}
$token = [Guid]::NewGuid().ToString()
$receiptDir = Join-Path ([IO.Path]::GetTempPath()) ('codex-instance-' + $token)
[IO.Directory]::CreateDirectory($receiptDir) | Out-Null
$receiptPath = Join-Path $receiptDir 'receipt.json'
try {
    $envPairs = @(
        ,@('HTTP_PROXY',$proxy)
        ,@('HTTPS_PROXY',$proxy)
        ,@('ALL_PROXY',$proxy)
        ,@('NO_PROXY','localhost,127.0.0.1,::1')
    )
    if ($TimeZone) {
        $envPairs += ,@('CODEX_TIMEZONE',$TimeZone)
        $envPairs += ,@('TZ',$TimeZone)
    }
    if ($CodexCliPath) { $envPairs += ,@('CODEX_CLI_PATH',$CodexCliPath) }
    $request = [ordered]@{
        family_name = $package.PackageFamilyName; app_id = $app[0].Id; executable = $exe
        args = @("--proxy-server=socks5://127.0.0.1:$ProxyPort", '--proxy-bypass-list=localhost;127.0.0.1;[::1]', "--user-data-dir=$ElectronDataDir")
        env = $envPairs; codex_home = $ProfileDir; app_user_data_dir = $ElectronDataDir
        result_path = $receiptPath; nonce = $token; verify_only = (-not $Start)
    }
    $json = ConvertTo-Json -InputObject $request -Depth 8 -Compress
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    if ($payload.Length -gt 30000) { throw 'Package launch payload exceeds the helper limit.' }
    Invoke-CommandInDesktopPackage -PackageFamilyName $package.PackageFamilyName -AppId $app[0].Id -PreventBreakaway -Command $helper -Args "--codex-instance-launch $payload" | Out-Null
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while (-not (Test-Path -LiteralPath $receiptPath) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    if (-not (Test-Path -LiteralPath $receiptPath)) { throw 'No launch receipt was returned; inspect the instance before retrying.' }
    $receipt = Get-Content -LiteralPath $receiptPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($receipt.nonce -ne $token) { throw 'Unexpected launch receipt.' }
    if ((-not $Start -and $receipt.reply.status -ne 'validated') -or ($Start -and $receipt.reply.status -ne 'spawned')) { throw "Package helper failed: $($receipt.reply.status) $($receipt.reply.message)" }
    [pscustomobject]@{ Status=$receipt.reply.status; Profile=$ProfileDir; Timezone=$TimeZone; Proxy="127.0.0.1:$ProxyPort"; Pid=$receipt.reply.pid }
} finally {
    if (Test-Path -LiteralPath $receiptPath) { Remove-Item -LiteralPath $receiptPath -Force }
    if (Test-Path -LiteralPath $receiptDir) { Remove-Item -LiteralPath $receiptDir -Force -ErrorAction SilentlyContinue }
}
