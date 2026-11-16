param(
    [switch]$Start,
    [string]$TimeZone = 'America/Los_Angeles',
    [string]$ProxyAccountId
)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$prepared = & (Join-Path $projectRoot 'start-codex1.ps1') -TimeZone $TimeZone -ProxyAccountId $ProxyAccountId -PrepareOnly
if ($LASTEXITCODE -ne 0 -or -not $prepared.Request) { throw 'Candidate launch preparation failed.' }
$python = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
foreach ($path in @($python, (Join-Path $PSScriptRoot 'runtime\windows-redirector.exe'), (Join-Path $PSScriptRoot 'runtime\codex-instance-helper.exe'))) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Candidate component is missing: $path" }
}
$driver = Join-Path $PSScriptRoot 'runtime\WinDivert64.sys'
if ((Get-AuthenticodeSignature -LiteralPath $driver).Status -ne 'Valid') { throw 'The candidate packet-filter driver signature is not valid.' }
if (-not $Start) {
    [pscustomobject]@{ Status='components_validated'; Timezone=$prepared.Timezone; Proxy=$prepared.Proxy; RequiresElevation=$true; Version=$prepared.Version }
    return
}
$compatibility = & $python (Join-Path $PSScriptRoot 'compatibility.py') --version $prepared.Version --proxy $prepared.Proxy
if ($LASTEXITCODE -ne 0) { throw 'Candidate compatibility checks must pass before startup. Run strict-network\validate.py.' }
$nonce = [Guid]::NewGuid().ToString()
$session = Join-Path (Join-Path $PSScriptRoot '.runtime\sessions') $nonce
New-Item -ItemType Directory -Path $session -Force | Out-Null
$request = Join-Path $session 'request.json'
$status = Join-Path $session 'status.json'
$utf8 = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText($request, ($prepared | ConvertTo-Json -Depth 10), $utf8)
$broker = Join-Path $PSScriptRoot 'broker.py'
$arguments = '-u "' + $broker + '" --request "' + $request + '" --status "' + $status + '" --session-nonce ' + $nonce
$process = Start-Process -FilePath $python -ArgumentList $arguments -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $session 'broker.stdout.log') -RedirectStandardError (Join-Path $session 'broker.stderr.log')
$deadline = [DateTime]::UtcNow.AddSeconds(140)
$started = $false
try {
do {
    if (Test-Path -LiteralPath $status) {
        $receipt = Get-Content -LiteralPath $status -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($receipt.session_nonce -ne $nonce) { throw 'Unexpected candidate session receipt.' }
        if ($receipt.status -eq 'started') { $started = $true; $receipt; return }
        if ($receipt.status -eq 'failed') { throw $receipt.error }
    }
    if ($process.HasExited) { throw "Candidate supervisor exited before startup. Inspect $session" }
    Start-Sleep -Milliseconds 100
} while ([DateTime]::UtcNow -lt $deadline)
throw "Candidate startup timed out. Inspect $session before retrying."
} finally {
    if (-not $started) { [IO.File]::WriteAllText((Join-Path $session 'cancel.request'), 'cancel', $utf8) }
}
