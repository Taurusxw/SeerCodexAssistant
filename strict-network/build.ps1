param([string]$Python = 'python')
$ErrorActionPreference = 'Stop'
$vendor = Join-Path $PSScriptRoot 'vendor\mitmproxy_rs'
$revision = 'a1ce1d9bfd35d3a593ace483015c9cbcd40ddff8'
$patch = Join-Path $PSScriptRoot 'redirector.patch'
if (-not (Test-Path -LiteralPath $vendor)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $vendor) -Force | Out-Null
    & git clone --branch v0.12.15 --depth 1 https://github.com/mitmproxy/mitmproxy_rs.git $vendor
    if ($LASTEXITCODE -ne 0) { throw 'Unable to download the pinned packet-filter source.' }
    & git -C $vendor apply --check $patch
    if ($LASTEXITCODE -ne 0) { throw 'The candidate patch does not match the pinned source.' }
    & git -C $vendor apply $patch
    if ($LASTEXITCODE -ne 0) { throw 'Unable to apply the candidate packet-filter patch.' }
}
$actual = (& git -C $vendor rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or $actual -ne $revision) { throw 'Unexpected packet-filter source revision.' }
if (-not (Test-Path -LiteralPath (Join-Path $vendor 'mitmproxy-windows\redirector\src\job_scope.rs'))) { throw 'The candidate Job scope patch is missing.' }
$venv = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $venv)) {
    & $Python -c 'import sys; assert sys.version_info[:2] == (3,12), "Use Python 3.12 for this candidate."'
    if ($LASTEXITCODE -ne 0) { throw 'Python 3.12 is required.' }
    & $Python -m venv (Join-Path $PSScriptRoot '.venv')
    if ($LASTEXITCODE -ne 0) { throw 'Unable to create the candidate Python environment.' }
}
& $venv -m pip install --disable-pip-version-check -r (Join-Path $PSScriptRoot 'requirements.txt')
if ($LASTEXITCODE -ne 0) { throw 'Unable to restore the pinned candidate dependencies.' }
Push-Location $vendor
try {
    & cargo build --release --locked -p windows-redirector
    if ($LASTEXITCODE -ne 0) { throw 'Candidate packet-filter compilation failed.' }
} finally { Pop-Location }
$helperRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'standalone-helper'
$helperTarget = Join-Path $PSScriptRoot 'build\helper'
Push-Location $helperRoot
try {
    & cargo build --release --locked --bin codex-instance-helper --bin codex-overload-backend --target-dir $helperTarget
    if ($LASTEXITCODE -ne 0) { throw 'Candidate package-helper compilation failed.' }
} finally { Pop-Location }
$runtime = Join-Path $PSScriptRoot 'runtime'
New-Item -ItemType Directory -Path $runtime -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $vendor 'target\release\windows-redirector.exe') -Destination $runtime
Copy-Item -LiteralPath (Join-Path $helperTarget 'release\codex-instance-helper.exe') -Destination $runtime
$retryRuntime = Join-Path $helperRoot 'target\release\capacity-runtime-v1'
New-Item -ItemType Directory -Path $retryRuntime -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $helperTarget 'release\codex-overload-backend.exe') -Destination $retryRuntime
foreach ($name in @('WinDivert.dll','WinDivert64.sys','LICENSE')) {
    $source = Join-Path $vendor "mitmproxy-windows\mitmproxy_windows\$name"
    $destination = Join-Path $runtime $name
    # A loaded driver is locked even after the last capture handle closes.
    if ((Test-Path -LiteralPath $destination) -and (Get-FileHash -LiteralPath $source).Hash -eq (Get-FileHash -LiteralPath $destination).Hash) { continue }
    Copy-Item -LiteralPath $source -Destination $destination
}
Copy-Item -LiteralPath (Join-Path $vendor 'LICENSE') -Destination (Join-Path $runtime 'MITMPROXY-LICENSE')
if ((Get-AuthenticodeSignature -LiteralPath (Join-Path $runtime 'WinDivert64.sys')).Status -ne 'Valid') { throw 'The packet-filter driver signature is not valid.' }
[pscustomobject]@{ Status='candidate_built'; SourceRevision=$revision; NextStep='Run .venv\Scripts\python.exe validate.py before starting the candidate.' }
