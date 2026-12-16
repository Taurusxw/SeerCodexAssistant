[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$TimeZone,
    [Parameter(Mandatory = $true)][string]$CacheRoot,
    [Parameter(Mandatory = $true)][string]$SourceRoot,
    [string]$SourceRepo = 'https://github.com/openai/codex.git',
    [switch]$Force,
    [switch]$CacheOnly,
    [string[]]$SeedCacheRoots = @(),
    [switch]$ReplaceInvalidCache,
    [string]$SandboxProfileDir
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cache-retention.ps1')
. (Join-Path $PSScriptRoot 'sandbox-runtime.ps1')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'instances\desktop.ps1')

function Invoke-GitText {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [ValidateRange(1, 3)][int]$Attempts = 1
    )
    Push-Location -LiteralPath $WorkingDirectory
    $nativeErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
            $lines = @(& git @Arguments 2>&1)
            $exitCode = $LASTEXITCODE
            if ($exitCode -eq 0) { break }
            if ($attempt -lt $Attempts) { Start-Sleep -Seconds (2 * $attempt) }
        }
    } finally {
        $ErrorActionPreference = $nativeErrorPreference
        Pop-Location
    }
    if ($exitCode -ne 0) {
        throw "git $($Arguments -join ' ') failed in ${WorkingDirectory}:`n$($lines -join "`n")"
    }
    return (($lines | Out-String).Trim())
}

function Invoke-GitQuiet {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [string]$InputText
    )
    Push-Location -LiteralPath $WorkingDirectory
    $nativeErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if ($PSBoundParameters.ContainsKey('InputText')) {
            $InputText | & git @Arguments *> $null
        } else {
            & git @Arguments *> $null
        }
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $nativeErrorPreference
        Pop-Location
    }
    return $exitCode -eq 0
}

function Get-VersionSafeName {
    param([Parameter(Mandatory = $true)][string]$Value)
    return ($Value -replace '[^A-Za-z0-9._+-]', '_')
}

function Get-CodexVersionLine {
    param([Parameter(Mandatory = $true)][string]$CliPath)
    $version=Get-CodexCliVersion -CliPath $CliPath
    if(-not $version){throw "Unable to read Codex version from $CliPath."}
    return ('codex-cli ' + $version)
}

function Test-TimeZoneName {
    param([Parameter(Mandatory = $true)][string]$Value)
    if ($Value -notmatch '^[A-Za-z0-9._+-]+(?:/[A-Za-z0-9._+-]+)*$') {
        throw "TimeZone must be an IANA name such as America/Los_Angeles or UTC."
    }
}

function Get-ManifestPath {
    param([Parameter(Mandatory = $true)][string]$AdapterRoot)
    return (Join-Path $AdapterRoot 'adapter.json')
}

function Read-AdapterManifest {
    param([Parameter(Mandatory = $true)][string]$ManifestPath)
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Test-AdapterManifest {
    param(
        [Parameter(Mandatory = $true)][AllowNull()]$Manifest,
        [Parameter(Mandatory = $true)][string]$ExpectedVersionLine,
        [Parameter(Mandatory = $true)][string]$ExpectedPatchSha256,
        [switch]$RequireFileHashes,
        [string]$AdapterRoot,
        [string]$ExpectedSandboxProfile,
        [string]$ExpectedSandboxNamespace
    )
    if ($null -eq $Manifest -or $Manifest.schema -ne 1 -or $Manifest.version_line -ne $ExpectedVersionLine) { return $false }
    if ($Manifest.timezone_support -ne 'CODEX_TIMEZONE') { return $false }
    if ($Manifest.patch_sha256 -ne $ExpectedPatchSha256) { return $false }
    if ($ExpectedSandboxProfile -and $Manifest.sandbox_profile -ine $ExpectedSandboxProfile) { return $false }
    if ($ExpectedSandboxNamespace -and $Manifest.sandbox_namespace -cne $ExpectedSandboxNamespace) { return $false }
    try {
        foreach ($path in @($Manifest.cli_path, $Manifest.code_mode_host_path, $Manifest.windows_sandbox_setup_path, $Manifest.command_runner_path)) {
            if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
        }
        if ($AdapterRoot -and $Manifest.version_line -ne ('codex-cli ' + $Manifest.version)) { return $false }
        $hasFileHashes = if ($Manifest -is [Collections.IDictionary]) { $Manifest.Contains('file_sha256') } else { $null -ne $Manifest.PSObject.Properties['file_sha256'] }
        if ($RequireFileHashes -and -not $hasFileHashes) { return $false }
        if ($hasFileHashes) {
            if ($null -eq $Manifest.file_sha256) { return $false }
            $programs = [ordered]@{
                cli_path = 'codex.exe'; code_mode_host_path = 'codex-code-mode-host.exe'
                windows_sandbox_setup_path = 'codex-windows-sandbox-setup.exe'; command_runner_path = 'codex-command-runner.exe'
            }
            foreach ($field in $programs.Keys) {
                $name = $programs[$field]
                $expected = $Manifest.file_sha256.$name
                if ($AdapterRoot -and [IO.Path]::GetFullPath([string]$Manifest.$field) -ine (Join-Path $AdapterRoot ('bin\' + $name))) { return $false }
                if ($expected -isnot [string] -or $expected -notmatch '^[0-9a-fA-F]{64}$') { return $false }
                if ((Get-Item -LiteralPath $Manifest.$field).Length -eq 0) { return $false }
                if ((Get-FileHash -LiteralPath $Manifest.$field -Algorithm SHA256).Hash -ine $expected) { return $false }
            }
        }
        return (Get-CodexVersionLine -CliPath $Manifest.cli_path) -eq $ExpectedVersionLine
    } catch {
        return $false
    }
}

function Publish-VerifiedAdapterCache {
    param([string]$Pending, [string]$Target, [switch]$ReplaceInvalidCache)
    $parent = [IO.Path]::GetDirectoryName($Target)
    $null = Assert-AdapterRetentionPath -Path $Pending -Root $parent
    $null = Assert-AdapterRetentionPath -Path $Target -Root $parent
    $retired = $null
    try {
        if (Test-Path -LiteralPath $Target) {
            if (-not $ReplaceInvalidCache) { return $false }
            $null = Get-AdapterRetentionRuntimeState $Target
            if (@(Get-AdapterRetentionConsumers @($Target)).Count) { throw '当前增强后台正在被进程使用，已保留原缓存。' }
            $backupPath = Assert-AdapterRetentionPath -Path ($Target+'.retired-'+[Guid]::NewGuid().ToString('N')) -Root $parent
            [IO.Directory]::Move($Target, $backupPath)
            $retired = $backupPath
        }
        # Windows can briefly hold staged executables open after copying or validation.
        $publishTimeout = if ($ReplaceInvalidCache) { 15 } else { 2 }
        $publishTimer = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            try { [IO.Directory]::Move($Pending, $Target); return $true }
            catch {
                $code = $_.Exception.GetBaseException().HResult -band 0xffff
                if ($publishTimer.Elapsed.TotalSeconds -ge $publishTimeout -or $code -notin @(5,32,33) -or (Test-Path -LiteralPath $Target)) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
    } catch {
        if ($retired) {
            try { [IO.Directory]::Move($retired, $Target) }
            catch { throw "增强组件缓存替换中断。原缓存位于 $retired。" }
        }
        throw
    }
}

function Copy-VerifiedAdapterCache {
    param(
        [string[]]$SeedCacheRoots, [string]$AdapterRoot, [string]$AdapterKey,
        [string]$ExpectedVersionLine, [string]$ExpectedPatchSha256, [switch]$Force,
        [switch]$ReplaceInvalidCache, [string]$ExpectedSandboxProfile, [string]$ExpectedSandboxNamespace
    )
    if ($Force -or (-not $ReplaceInvalidCache -and (Test-Path -LiteralPath $AdapterRoot))) { return $null }
    $target = [IO.Path]::GetFullPath($AdapterRoot).TrimEnd('\')
    $parent = [IO.Path]::GetDirectoryName($target)
    if ([IO.Path]::GetFileName($target) -cne $AdapterKey) { throw 'Adapter cache target does not match its version key.' }
    $files = [ordered]@{
        cli_path = 'codex.exe'; code_mode_host_path = 'codex-code-mode-host.exe'
        windows_sandbox_setup_path = 'codex-windows-sandbox-setup.exe'; command_runner_path = 'codex-command-runner.exe'
    }
    foreach ($seedRoot in $SeedCacheRoots) {
        $pending = $null
        $publishing = $false
        try {
            $source = [IO.Path]::GetFullPath((Join-Path $seedRoot $AdapterKey)).TrimEnd('\')
            if ($source -ieq $target) { continue }
            $manifest = Read-AdapterManifest -ManifestPath (Join-Path $source 'adapter.json')
            if ($null -eq $manifest) { continue }
            if ($ReplaceInvalidCache -and $manifest.version_line -ne ('codex-cli ' + $manifest.version)) { continue }
            $pathsValid = $true
            foreach ($field in $files.Keys) {
                $expected = [IO.Path]::GetFullPath((Join-Path $source ('bin\' + $files[$field])))
                if ([IO.Path]::GetFullPath([string]$manifest.$field) -ine $expected) { $pathsValid = $false; break }
            }
            if (-not $pathsValid) { continue }
            foreach ($entry in @($source, (Join-Path $source 'bin'), (Join-Path $source 'adapter.json')) + @($files.Values | ForEach-Object { Join-Path $source ('bin\' + $_) })) {
                if ((Get-Item -LiteralPath $entry -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { $pathsValid = $false; break }
            }
            if (-not $pathsValid) { continue }
            if (-not (Test-AdapterManifest -Manifest $manifest -ExpectedVersionLine $ExpectedVersionLine -ExpectedPatchSha256 $ExpectedPatchSha256 -ExpectedSandboxProfile $ExpectedSandboxProfile -ExpectedSandboxNamespace $ExpectedSandboxNamespace -RequireFileHashes)) { continue }
            [IO.Directory]::CreateDirectory($parent) | Out-Null
            $pending = Join-Path $parent ('.' + $AdapterKey + '.seed-' + [Guid]::NewGuid().ToString('N'))
            if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($pending)) -ine $parent -or (Test-Path -LiteralPath $pending)) { throw 'Invalid adapter staging directory.' }
            [IO.Directory]::CreateDirectory((Join-Path $pending 'bin')) | Out-Null
            foreach ($field in $files.Keys) {
                Copy-Item -LiteralPath $manifest.$field -Destination (Join-Path $pending ('bin\' + $files[$field]))
                $manifest.$field = Join-Path $pending ('bin\' + $files[$field])
            }
            # The source version was checked above. Matching every program hash
            # validates the copy without executing a staged binary that Windows
            # may keep locked while its directory is being published.
            foreach ($field in $files.Keys) {
                $name=$files[$field]
                if ((Get-FileHash -LiteralPath $manifest.$field -Algorithm SHA256).Hash -ine $manifest.file_sha256.$name) { throw 'Copied adapter cache failed integrity validation.' }
            }
            foreach ($field in $files.Keys) { $manifest.$field = Join-Path $target ('bin\' + $files[$field]) }
            $manifest | Add-Member -NotePropertyName cache_origin -NotePropertyValue 'reused' -Force
            $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $pending 'adapter.json') -Encoding UTF8
            $publishing = $true
            if (-not (Publish-VerifiedAdapterCache -Pending $pending -Target $target -ReplaceInvalidCache:$ReplaceInvalidCache)) { return $null }
            $pending = $null
            return $manifest
        } catch {
            if ($publishing -and $ReplaceInvalidCache) { throw }
            # An unavailable seed falls back to the established build path.
        } finally {
            if ($pending -and (Test-Path -LiteralPath $pending)) {
                if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($pending)) -ine $parent -or [IO.Path]::GetFileName($pending) -notlike ('.' + $AdapterKey + '.seed-*')) { throw 'Adapter staging cleanup escaped its owner.' }
                Remove-Item -LiteralPath $pending -Recurse -Force
            }
        }
    }
    return $null
}

function Ensure-SourceCheckout {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$SourceRoot,
        [Parameter(Mandatory = $true)][string]$SourceRepo,
        [Parameter(Mandatory = $true)][string]$Tag
    )
    $parent = Split-Path -Parent $SourceDirectory
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    if (-not (Test-Path -LiteralPath (Join-Path $SourceDirectory '.git') -PathType Container)) {
        if (Test-Path -LiteralPath $SourceDirectory) {
            throw "Adapter source directory is incomplete: $SourceDirectory"
        }
        # The bundled source checkout is intentionally shallow. Git refuses
        # --local for shallow repositories and emits a warning on stderr;
        # use the file transport instead so PowerShell does not turn that
        # expected warning into a NativeCommandError.
        & git clone --no-local --no-hardlinks --no-checkout --quiet $SourceRoot $SourceDirectory *> $null
        if ($LASTEXITCODE -ne 0) { throw "Unable to clone the local Codex source repository." }
        Invoke-GitQuiet -Arguments @('remote', 'set-url', 'origin', $SourceRepo) -WorkingDirectory $SourceDirectory | Out-Null
        & git -C $SourceDirectory config core.longpaths true *> $null
        & git -C $SourceDirectory sparse-checkout init --no-cone *> $null
        if ($LASTEXITCODE -ne 0) { throw "Unable to configure the Codex source checkout." }
        & git -C $SourceDirectory sparse-checkout set --no-cone 'codex-rs/**' 'third_party/v8/**' '!codex-rs/**/snapshots/**' *> $null
        if ($LASTEXITCODE -ne 0) { throw "Unable to limit the Codex source checkout." }
    }
    # A previous run may have stopped immediately after clone created the
    # repository. Refresh its remote before resolving a newly installed tag.
    Invoke-GitQuiet -Arguments @('remote', 'set-url', 'origin', $SourceRepo) -WorkingDirectory $SourceDirectory | Out-Null
    & git -C $SourceDirectory config core.longpaths true *> $null
    & git -C $SourceDirectory sparse-checkout set --no-cone 'codex-rs/**' 'third_party/v8/**' '!codex-rs/**/snapshots/**' *> $null
    if ($LASTEXITCODE -ne 0) { throw "Unable to refresh the Codex source checkout." }
    $tagCommit = $null
    if (Invoke-GitQuiet -Arguments @('rev-parse', '--verify', '--quiet', "refs/tags/$Tag") -WorkingDirectory $SourceDirectory) {
        $tagCommit = Invoke-GitText -Arguments @('rev-list', '-n', '1', "refs/tags/$Tag") -WorkingDirectory $SourceDirectory
    }
    if (-not $tagCommit) {
        $null = Invoke-GitText -WorkingDirectory $SourceDirectory -Attempts 3 -Arguments @('-c', 'http.version=HTTP/1.1', 'fetch', '--quiet', '--no-recurse-submodules', '--depth', '1', 'origin', "refs/tags/${Tag}:refs/tags/${Tag}")
        $tagCommit = Invoke-GitText -Arguments @('rev-list', '-n', '1', "refs/tags/$Tag") -WorkingDirectory $SourceDirectory
    }
    $currentCommit = Invoke-GitText -Arguments @('rev-parse', 'HEAD') -WorkingDirectory $SourceDirectory
    if ($currentCommit -ne $tagCommit -or -not (Test-Path -LiteralPath (Join-Path $SourceDirectory 'codex-rs\Cargo.toml') -PathType Leaf)) {
        & git -C $SourceDirectory checkout --detach --quiet $Tag *> $null
        if ($LASTEXITCODE -ne 0) { throw "Unable to check out Codex source tag $Tag." }
    }
    return $tagCommit
}

function Test-FileSha256 {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Expected
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -eq $Expected.ToUpperInvariant()
}

function Save-VerifiedDownload {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][string]$ExpectedSha256
    )
    if (Test-FileSha256 -Path $Destination -Expected $ExpectedSha256) { return }
    $parent = Split-Path -Parent $Destination
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    $temporary = "$Destination.download"
    Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    try {
        $download = @{ Uri = $Url; OutFile = $temporary; UseBasicParsing = $true; TimeoutSec = 180 }
        if ($env:HTTP_PROXY -match '^https?://') { $download.Proxy = $env:HTTP_PROXY }
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try { Invoke-WebRequest @download; break } catch {
                if ($attempt -eq 3) { throw }
                Start-Sleep -Seconds (2 * $attempt)
            }
        }
        if (-not (Test-FileSha256 -Path $temporary -Expected $ExpectedSha256)) {
            throw "Downloaded V8 artifact failed SHA-256 verification: $Url"
        }
        Move-Item -LiteralPath $temporary -Destination $Destination -Force
    } finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-V8Artifacts {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$CacheRoot
    )
    if ($env:V8_FROM_SOURCE -in @('1', 'true', 'yes')) { return $null }
    $archiveOverride = $env:RUSTY_V8_ARCHIVE
    $bindingOverride = $env:RUSTY_V8_SRC_BINDING_PATH
    if ($archiveOverride -or $bindingOverride) {
        if (-not ($archiveOverride -and $bindingOverride)) {
            throw 'RUSTY_V8_ARCHIVE and RUSTY_V8_SRC_BINDING_PATH must be set together.'
        }
        return [pscustomobject]@{ Archive = $archiveOverride; Binding = $bindingOverride }
    }

    $lock = Join-Path $SourceDirectory 'codex-rs\Cargo.lock'
    $lockText = Get-Content -LiteralPath $lock -Raw -Encoding UTF8
    $versionMatch = [regex]::Match($lockText, '(?ms)^\[\[package\]\]\s*\r?\nname = "v8"\s*\r?\nversion = "([^"]+)"')
    if (-not $versionMatch.Success) { throw "Unable to resolve the rusty_v8 crate version from $lock." }
    $v8Version = $versionMatch.Groups[1].Value
    $target = (& rustc -vV 2>$null | Select-String -Pattern '^host:\s+(.+)$').Matches.Groups[1].Value.Trim()
    if ($target -notin @('x86_64-pc-windows-msvc', 'aarch64-pc-windows-msvc')) {
        throw "The Windows adapter currently supports only MSVC x64 and arm64 hosts, found: $target"
    }
    $suffix = $v8Version -replace '\.', '_'
    $checksumFile = Join-Path $SourceDirectory "third_party\v8\rusty_v8_${suffix}.sha256"
    if (-not (Test-Path -LiteralPath $checksumFile -PathType Leaf)) {
        throw "Codex source tag does not include the trusted V8 checksum file: $checksumFile"
    }
    $checksums = @{}
    foreach ($line in (Get-Content -LiteralPath $checksumFile -Encoding UTF8)) {
        if ($line -match '^([0-9a-fA-F]{64})\s+(\S+)$') { $checksums[$Matches[2]] = $Matches[1] }
    }
    $archiveName = "rusty_v8_ptrcomp_sandbox_release_${target}.lib.gz"
    $bindingName = "src_binding_ptrcomp_sandbox_release_${target}.rs"
    foreach ($name in @($archiveName, $bindingName)) {
        if (-not $checksums.ContainsKey($name)) { throw "Trusted V8 checksum file does not cover $name." }
    }
    $artifactRoot = Join-Path (Join-Path ([IO.Path]::GetFullPath($CacheRoot)) 'v8') "rusty-v8-${v8Version}-${target}"
    $archive = Join-Path $artifactRoot $archiveName
    $binding = Join-Path $artifactRoot $bindingName
    $releaseBase = "https://github.com/openai/codex/releases/download/rusty-v8-v${v8Version}"
    Save-VerifiedDownload -Url "$releaseBase/$archiveName" -Destination $archive -ExpectedSha256 $checksums[$archiveName]
    Save-VerifiedDownload -Url "$releaseBase/$bindingName" -Destination $binding -ExpectedSha256 $checksums[$bindingName]
    return [pscustomobject]@{ Archive = $archive; Binding = $binding; Version = $v8Version; Target = $target }
}

function Resolve-V8SourceConfig {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$CacheRoot
    )
    # Read the pinned source from the tag, since a path override changes Cargo.lock.
    $lockText = Invoke-GitText -WorkingDirectory $SourceDirectory -Arguments @('show', 'HEAD:codex-rs/Cargo.lock')
    $entry = [regex]::Match($lockText, '(?ms)^\[\[package\]\]\r?\nname = "v8"\r?\n(?<body>.*?)(?=^\[\[package\]\]|\z)').Groups['body'].Value
    if ($entry -notmatch '(?m)^source = "git\+') { return $null }
    $source = [regex]::Match($entry, '(?m)^source = "git\+(https://github\.com/[A-Za-z0-9_.-]+/rusty_v8(?:\.git)?)(?:\?[^"#]*)?#([0-9a-f]{40})"')
    if (-not $source.Success) { throw 'The pinned V8 Git source is not supported by the prebuilt adapter.' }
    $repository = $source.Groups[1].Value
    $revision = $source.Groups[2].Value
    $version = [regex]::Match($entry, '(?m)^version = "([^"]+)"').Groups[1].Value
    $root = Join-Path ([IO.Path]::GetFullPath($CacheRoot)) 'v8'
    $checkout = Join-Path $root ("source-$revision")
    if (Test-Path -LiteralPath $checkout) {
        if ((Get-Item -LiteralPath $checkout -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The V8 source cache must be a regular directory.' }
        if (-not (Test-Path -LiteralPath (Join-Path $checkout '.git') -PathType Container)) { throw "The V8 source cache is incomplete: $checkout" }
    } else {
        [void][IO.Directory]::CreateDirectory($checkout)
        $null = Invoke-GitText -WorkingDirectory $checkout -Arguments @('init', '--quiet')
    }
    if (-not (Invoke-GitQuiet -WorkingDirectory $checkout -Arguments @('rev-parse', '--verify', '--quiet', 'HEAD'))) {
        if (Invoke-GitText -WorkingDirectory $checkout -Arguments @('ls-files', '--others', '--exclude-standard')) { throw 'The incomplete V8 source cache contains other files.' }
        $fetchSource = $repository
        $cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
        foreach ($candidate in @(Get-ChildItem -LiteralPath (Join-Path $cargoHome 'git\db') -Filter 'rusty_v8-*' -Directory -ErrorAction SilentlyContinue)) {
            if (Invoke-GitQuiet -WorkingDirectory $candidate.FullName -Arguments @('cat-file', '-e', "$revision`^{commit}")) { $fetchSource = $candidate.FullName; break }
        }
        $null = Invoke-GitText -WorkingDirectory $checkout -Attempts 3 -Arguments @('-c', 'http.version=HTTP/1.1', 'fetch', '--quiet', '--no-tags', '--no-recurse-submodules', '--depth', '1', $fetchSource, $revision)
        $null = Invoke-GitText -WorkingDirectory $checkout -Arguments @('-c', 'submodule.recurse=false', 'checkout', '--detach', '--quiet', $revision)
    }
    $head = Invoke-GitText -WorkingDirectory $checkout -Arguments @('rev-parse', 'HEAD')
    if ($head -cne $revision -or -not (Invoke-GitQuiet -WorkingDirectory $checkout -Arguments @('diff', '--quiet', 'HEAD', '--'))) { throw 'The V8 source cache differs from the locked commit.' }
    $crate = Get-Content -LiteralPath (Join-Path $checkout 'Cargo.toml') -Raw -Encoding UTF8
    if ($crate -notmatch '(?m)^name\s*=\s*"v8"\s*$' -or [regex]::Match($crate, '(?m)^version\s*=\s*"([^"]+)"').Groups[1].Value -cne $version) { throw 'The V8 source cache does not match the locked crate version.' }
    # Cargo eagerly initializes Git dependency submodules, even with prebuilt V8.
    # A config-local path patch uses the exact same Rust code without Chromium.
    $config = Join-Path $root ("source-$revision.toml")
    $quotedPath = ($checkout -replace '\\', '/') | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($config, "[patch.crates-io]`nv8 = { path = $quotedPath }`n", (New-Object Text.UTF8Encoding($false)))
    return $config
}

function Enable-RustLldLinker {
    param([Parameter(Mandatory = $true)][string]$WorkingDirectory)
    Push-Location -LiteralPath $WorkingDirectory
    try {
    $hostLine = @(& rustc -vV 2>$null | Select-String -Pattern '^host:\s+(.+)$') | Select-Object -First 1
    if ($hostLine.Count -eq 0) { return $null }
    $target = $hostLine.Matches.Groups[1].Value.Trim()
    if ($target -notin @('x86_64-pc-windows-msvc', 'aarch64-pc-windows-msvc')) { return $null }
    $variable = 'CARGO_TARGET_' + (($target -replace '-', '_').ToUpperInvariant()) + '_LINKER'
    $current = (Get-Item -Path "Env:$variable" -ErrorAction SilentlyContinue).Value
    if ($current) { return [pscustomobject]@{ Name = $variable; Value = $current; Changed = $false } }
    $sysroot = (& rustc --print sysroot 2>$null | Out-String).Trim()
    $linker = Join-Path $sysroot "lib\rustlib\$target\bin\rust-lld.exe"
    if (-not (Test-Path -LiteralPath $linker -PathType Leaf)) { return $null }
    Set-Item -Path "Env:$variable" -Value $linker
    return [pscustomobject]@{ Name = $variable; Value = $null; Changed = $true }
    } finally {
        Pop-Location
    }
}

function Restore-RustLldLinker {
    param([AllowNull()]$State)
    if ($null -eq $State -or -not $State.Changed) { return }
    Remove-Item -Path "Env:$($State.Name)" -ErrorAction SilentlyContinue
}

function Apply-TimeZonePatch {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$PatchPath,
        [string[]]$PatchVariants
    )
    $turnContext = Join-Path $SourceDirectory 'codex-rs\core\src\session\turn_context.rs'
    $worldState = Join-Path $SourceDirectory 'codex-rs\core\src\session\world_state.rs'
    if (-not (Test-Path -LiteralPath $turnContext -PathType Leaf) -or -not (Test-Path -LiteralPath $worldState -PathType Leaf)) {
        throw "Codex source layout is missing the session time-context files."
    }
    if (-not (Test-Path -LiteralPath $PatchPath -PathType Leaf)) { throw "Timezone adapter patch is missing: $PatchPath" }
    $gitInput = @{WorkingDirectory=$SourceDirectory}
    $patchArgument = $PatchPath
    if ($PatchVariants) {
        $patch = [IO.File]::ReadAllText($PatchPath).Replace("`r`n", "`n")
        foreach ($variantPath in $PatchVariants) {
            $variant = [IO.File]::ReadAllText($variantPath).Replace("`r`n", "`n")
            $header = ($variant -split "`n", 2)[0]
            if (-not $header.StartsWith('diff --git a/')) { throw "Invalid adapter patch header in $variantPath" }
            $section = [regex]('(?ms)^' + [regex]::Escape($header) + '\n.*?(?=^diff --git |\z)')
            $matches = $section.Matches($patch)
            if ($matches.Count -ne 1) { throw "Expected one adapter patch section for $header" }
            $match = $matches[0]
            $patch = $patch.Remove($match.Index, $match.Length).Insert($match.Index, $variant.TrimEnd("`n") + "`n")
        }
        $gitInput.InputText = $patch
        $patchArgument = '-'
    }
    if (Invoke-GitQuiet -Arguments @('apply', '--reverse', '--check', '--whitespace=nowarn', $patchArgument) @gitInput) { return }
    if (-not (Invoke-GitQuiet -Arguments @('apply', '--check', '--whitespace=nowarn', $patchArgument) @gitInput)) {
        throw "Timezone adapter patch no longer applies to this Codex version."
    }
    if (-not (Invoke-GitQuiet -Arguments @('apply', '--whitespace=nowarn', $patchArgument) @gitInput)) {
        throw "Applying the timezone adapter patch failed."
    }
}

function Invoke-CargoBuild {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$CacheRoot
    )
    $manifest = Join-Path $SourceDirectory 'codex-rs\Cargo.toml'
    $commands = @(
        @('build', '--manifest-path', $manifest, '-p', 'codex-cli', '--bin', 'codex'),
        @('build', '--manifest-path', $manifest, '-p', 'codex-code-mode-host', '--bin', 'codex-code-mode-host'),
        @('build', '--manifest-path', $manifest, '-p', 'codex-windows-sandbox', '--bin', 'codex-windows-sandbox-setup', '--bin', 'codex-command-runner')
    )
    $previousRustup = $env:RUSTUP_TOOLCHAIN
    $previousRustFlags = $env:RUSTFLAGS
    $previousV8Archive = $env:RUSTY_V8_ARCHIVE
    $previousV8Binding = $env:RUSTY_V8_SRC_BINDING_PATH
    $linkerState = $null
    try {
        $env:RUSTUP_TOOLCHAIN = $null
        $linkFlags = @('-C', 'link-arg=/force:multiple')
        if ($previousRustFlags) {
            $env:RUSTFLAGS = "$previousRustFlags $($linkFlags -join ' ')"
        }
        # RUSTFLAGS overrides upstream target flags, including its static CRT.
        # A Cargo config array extends those flags instead of replacing them.
        $linkFlagsConfig = Join-Path $CacheRoot 'msvc-link-flags.toml'
        $linkFlagsText = @'
[target.'cfg(all(windows, target_env = "msvc"))']
rustflags = ["-C", "link-arg=/force:multiple"]
'@
        [IO.File]::WriteAllText($linkFlagsConfig,$linkFlagsText,[Text.UTF8Encoding]::new($false))
        $workspace = Split-Path -Parent $manifest
        $linkerState = Enable-RustLldLinker -WorkingDirectory $workspace
        Write-Progress -Id 10 -Activity '启动环境' -Status '准备编译依赖' -PercentComplete -1
        $v8 = Resolve-V8Artifacts -SourceDirectory $SourceDirectory -CacheRoot $CacheRoot
        $v8Config = $null
        if ($null -ne $v8) {
            $env:RUSTY_V8_ARCHIVE = $v8.Archive
            $env:RUSTY_V8_SRC_BINDING_PATH = $v8.Binding
            Add-Content -LiteralPath $LogPath -Value "Using Codex V8 artifacts: $($v8.Archive) and $($v8.Binding)" -Encoding UTF8
            $v8Config = Resolve-V8SourceConfig -SourceDirectory $SourceDirectory -CacheRoot $CacheRoot
        }
        $buildIndex=0
        $buildNames=@('Codex 后台','Code Mode Host','Windows 沙盒组件')
        foreach ($arguments in $commands) {
            Write-Progress -Id 10 -Activity '启动环境' -Status ("正在编译（{0}/3）· {1}" -f ($buildIndex+1),$buildNames[$buildIndex]) -PercentComplete -1
            $cargoArguments = @($arguments) + @('--config', $linkFlagsConfig)
            if ($v8Config) { $cargoArguments += @('--config', $v8Config) }
            $cargoArguments += @('--config', 'net.git-fetch-with-cli=true', '--config', 'http.multiplexing=false')
            Push-Location -LiteralPath $workspace
            $nativeErrorPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & cargo @cargoArguments 2>&1 | ForEach-Object { $_.ToString() } | Out-File -LiteralPath $LogPath -Append -Encoding UTF8
                $exitCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $nativeErrorPreference
                Pop-Location
            }
            if ($exitCode -ne 0) {
                $tail = if (Test-Path -LiteralPath $LogPath) { (Get-Content -LiteralPath $LogPath -Tail 80) -join "`n" } else { '' }
                throw "Cargo failed while building the version adapter.`n$tail"
            }
            $buildIndex++
            Write-Progress -Id 10 -Activity '启动环境' -Status ("已完成 {0}/3 个编译组件" -f $buildIndex) -PercentComplete (30+15*$buildIndex)
        }
    } finally {
        $env:RUSTUP_TOOLCHAIN = $previousRustup
        $env:RUSTFLAGS = $previousRustFlags
        $env:RUSTY_V8_ARCHIVE = $previousV8Archive
        $env:RUSTY_V8_SRC_BINDING_PATH = $previousV8Binding
        Restore-RustLldLinker -State $linkerState
    }
}

function Invoke-AdapterSmokeTest {
    param(
        [Parameter(Mandatory = $true)][string]$CliPath,
        [Parameter(Mandatory = $true)][string]$TimeZone,
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$LogPath
    )
    $testPath = Join-Path $ProjectRoot 'test-isolated.py'
    if (-not (Test-Path -LiteralPath $testPath -PathType Leaf)) { throw "Adapter smoke test is missing: $testPath" }
    $oldCli = $env:CODEX_CLI_PATH
    $oldZone = $env:CODEX_TEST_TIMEZONE
    try {
        $env:CODEX_CLI_PATH = $CliPath
        $env:CODEX_TEST_TIMEZONE = $TimeZone
        $nativeErrorPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & python $testPath 2>&1 | ForEach-Object { $_.ToString() } | Out-File -LiteralPath $LogPath -Append -Encoding UTF8
            $testExitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $nativeErrorPreference
        }
        if ($testExitCode -ne 0) {
            $tail = (Get-Content -LiteralPath $LogPath -Tail 80) -join "`n"
            throw "后台已编译，时区验收失败。`n$tail"
        }
        $relayTest = Join-Path $ProjectRoot 'overload\test_relay.py'
        if (-not (Test-Path -LiteralPath $relayTest -PathType Leaf)) { throw 'The request relay integration test is missing.' }
        $nativeErrorPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & python $relayTest --cli $CliPath --integration-only 2>&1 | ForEach-Object { $_.ToString() } | Out-File -LiteralPath $LogPath -Append -Encoding UTF8
            $testExitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $nativeErrorPreference
        }
        if ($testExitCode -ne 0) {
            $tail = (Get-Content -LiteralPath $LogPath -Tail 80) -join "`n"
            throw "后台已编译，请求中转验收失败。`n$tail"
        }
    } finally {
        $env:CODEX_CLI_PATH = $oldCli
        $env:CODEX_TEST_TIMEZONE = $oldZone
    }
}

if ($CacheOnly -and $Force) { throw 'CacheOnly and Force cannot be combined.' }
if ($ReplaceInvalidCache -and $Force) { throw 'ReplaceInvalidCache and Force cannot be combined.' }
$cacheLease=Enter-AdapterCacheLease -CacheRoot $CacheRoot -WaitSeconds $(if($CacheOnly){0}else{2700})
try {
Write-Progress -Id 10 -Activity '启动环境' -Status '检查当前版本的编译缓存' -PercentComplete 30
Test-TimeZoneName -Value $TimeZone
$versionLine = "codex-cli $Version"
$patchPath = Join-Path $PSScriptRoot 'timezone-adapter.patch'
if (-not (Test-Path -LiteralPath $patchPath -PathType Leaf)) { throw "Timezone adapter patch is missing: $patchPath" }
$identity = Get-CodexAdapterBuildIdentity -Version $Version -PatchPath $patchPath -SandboxProfileDir $SandboxProfileDir
$patchSha256 = $identity.PatchSha256
$patchId = $identity.PatchId
$safeVersion = Get-VersionSafeName -Value $Version
$adapterKey = $identity.AdapterKey
$adapterRoot = Join-Path ([IO.Path]::GetFullPath($CacheRoot)) $adapterKey
$manifestPath = Get-ManifestPath -AdapterRoot $adapterRoot
$cacheValidation = @{ExpectedVersionLine=$versionLine;ExpectedPatchSha256=$patchSha256;ExpectedSandboxProfile=$identity.SandboxProfile;ExpectedSandboxNamespace=$identity.SandboxNamespace}
if ($ReplaceInvalidCache) {
    foreach($path in @($adapterRoot,$manifestPath,(Join-Path $adapterRoot 'bin'))){
        $null=Assert-AdapterRetentionPath -Path $path -Root $CacheRoot
    }
    $cacheValidation.AdapterRoot = $adapterRoot
    $cacheValidation.RequireFileHashes = $true
}
$existing = Read-AdapterManifest -ManifestPath $manifestPath
if (-not $Force -and (Test-AdapterManifest -Manifest $existing @cacheValidation)) {
    Write-Progress -Id 10 -Activity '启动环境' -Status '复用已验证的编译缓存' -PercentComplete 85
    [pscustomobject]@{
        Status = 'cached'
        Version = $Version
        VersionLine = $versionLine
        TimeZone = $TimeZone
        AdapterRoot = $adapterRoot
        CliPath = $existing.cli_path
        CodeModeHostPath = $existing.code_mode_host_path
        WindowsSandboxSetupPath = $existing.windows_sandbox_setup_path
        CommandRunnerPath = $existing.command_runner_path
        SandboxNamespace = $identity.SandboxNamespace; SandboxProfile = $identity.SandboxProfile
    }
    exit 0
}

$lockName = 'Codex1-Timezone-Adapter-' + ($safeVersion -replace '[^A-Za-z0-9]', '_') + '-' + $patchId
$mutex = New-Object System.Threading.Mutex($false, "Local\$lockName")
$hasLock = $false
$pendingBuild = $null
try {
    try {
        $hasLock=$mutex.WaitOne(0)
        if (-not $hasLock -and $CacheOnly) {
            throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('同版本的后台正在构建，请在构建完成后重试。'),'CodexAdapterCacheBusy',[Management.Automation.ErrorCategory]::ResourceBusy,$adapterKey)
        }
        if (-not $hasLock) {
            Write-Progress -Id 10 -Activity '启动环境' -Status '等待共享编译 · 另一个实例正在准备同版本' -PercentComplete -1
            $hasLock=$mutex.WaitOne([TimeSpan]::FromMinutes(45))
        }
    } catch [System.Threading.AbandonedMutexException] {$hasLock=$true}
    if (-not $hasLock) { throw "Timed out waiting for another adapter build for $Version." }
    $existing = Read-AdapterManifest -ManifestPath $manifestPath
    if (-not $Force -and (Test-AdapterManifest -Manifest $existing @cacheValidation)) {
        Write-Progress -Id 10 -Activity '启动环境' -Status '复用已验证的编译缓存' -PercentComplete 85
        [pscustomobject]@{
            Status = 'cached'
            Version = $Version
            VersionLine = $versionLine
            TimeZone = $TimeZone
            AdapterRoot = $adapterRoot
            CliPath = $existing.cli_path
            CodeModeHostPath = $existing.code_mode_host_path
            WindowsSandboxSetupPath = $existing.windows_sandbox_setup_path
            CommandRunnerPath = $existing.command_runner_path
        SandboxNamespace = $identity.SandboxNamespace; SandboxProfile = $identity.SandboxProfile
        }
        exit 0
    }

    Write-Progress -Id 10 -Activity '启动环境' -Status '检查可复用的共享编译结果' -PercentComplete 30
    $seeded = Copy-VerifiedAdapterCache -SeedCacheRoots $SeedCacheRoots -AdapterRoot $adapterRoot -AdapterKey $adapterKey -ExpectedVersionLine $versionLine -ExpectedPatchSha256 $patchSha256 -ExpectedSandboxProfile $identity.SandboxProfile -ExpectedSandboxNamespace $identity.SandboxNamespace -Force:$Force -ReplaceInvalidCache:$ReplaceInvalidCache
    if ($seeded) {
        Write-Progress -Id 10 -Activity '启动环境' -Status '编译缓存已复用到本实例' -PercentComplete 85
        [pscustomobject]@{
            Status = 'seeded'; Version = $Version; VersionLine = $versionLine; TimeZone = $TimeZone
            AdapterRoot = $adapterRoot; CliPath = $seeded.cli_path; CodeModeHostPath = $seeded.code_mode_host_path
            WindowsSandboxSetupPath = $seeded.windows_sandbox_setup_path; CommandRunnerPath = $seeded.command_runner_path
            SandboxNamespace = $identity.SandboxNamespace; SandboxProfile = $identity.SandboxProfile
        }
        exit 0
    }

    if ($CacheOnly) {
        throw [Management.Automation.ErrorRecord]::new([Management.Automation.ItemNotFoundException]::new('当前版本尚无通过校验的后台缓存。'),'CodexAdapterCacheMiss',[Management.Automation.ErrorCategory]::ObjectNotFound,$adapterKey)
    }

    $buildOutput = $adapterRoot
    # Keep source and binary caches separate for each patch revision. A running
    # Codex process can lock the previous version's binaries on Windows.
    $sourceDirectory = Join-Path (Join-Path ([IO.Path]::GetFullPath($CacheRoot)) 'sources') ("rust-v$Version-p$patchId")
    if($ReplaceInvalidCache){
        foreach($tree in @($sourceDirectory,(Join-Path $CacheRoot 'v8'))){
            $null=Assert-AdapterRetentionPath -Path $tree -Root $CacheRoot
            if(-not [IO.Directory]::Exists($tree)){continue}
            foreach($link in @(Get-ChildItem -LiteralPath $tree -Recurse -Force -Attributes ReparsePoint)){
                if($tree -eq $sourceDirectory -and -not $link.PSIsContainer){continue}
                $null=Assert-AdapterRetentionPath -Path $link.FullName -Root $CacheRoot
            }
        }
        $pendingBuild=Assert-AdapterRetentionPath -Path (Join-Path $CacheRoot ('.'+$adapterKey+'.seed-'+[Guid]::NewGuid().ToString('N'))) -Root $CacheRoot
        $buildOutput=$pendingBuild
    }
    New-Item -ItemType Directory -Force -Path $buildOutput | Out-Null
    $tag = "rust-v$Version"
    Write-Progress -Id 10 -Activity '启动环境' -Status '准备对应版本的源码与补丁' -PercentComplete -1
    $sourceRevision = Ensure-SourceCheckout -SourceDirectory $sourceDirectory -SourceRoot $SourceRoot -SourceRepo $SourceRepo -Tag $tag
    if ($SandboxProfileDir) { Set-CodexSourceSandboxNamespace -SourceDirectory $sourceDirectory -ProfileDir $SandboxProfileDir }
    Apply-TimeZonePatch -SourceDirectory $sourceDirectory -PatchPath $patchPath -PatchVariants $identity.TimeZonePatchVariants
    $logPath = Join-Path $buildOutput 'build.log'
    if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath -Force }
    Invoke-CargoBuild -SourceDirectory $sourceDirectory -LogPath $logPath -CacheRoot $CacheRoot

    $targetRoot=if($env:CARGO_TARGET_DIR){
        if([IO.Path]::IsPathRooted($env:CARGO_TARGET_DIR)){$env:CARGO_TARGET_DIR}else{Join-Path (Join-Path $sourceDirectory 'codex-rs') $env:CARGO_TARGET_DIR}
    }else{Join-Path $sourceDirectory 'codex-rs\target'}
    $built = Join-Path $targetRoot 'debug'
    $stage = Join-Path $buildOutput 'bin'
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    foreach ($name in @('codex.exe', 'codex-code-mode-host.exe', 'codex-windows-sandbox-setup.exe', 'codex-command-runner.exe')) {
        $source = Join-Path $built $name
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Cargo did not produce $name." }
        Copy-Item -LiteralPath $source -Destination (Join-Path $stage $name) -Force
    }
    $projectRoot = Split-Path -Parent $PSScriptRoot
    Write-Progress -Id 10 -Activity '启动环境' -Status '编译完成，正在验证时区与请求中转' -PercentComplete -1
    Invoke-AdapterSmokeTest -CliPath (Join-Path $stage 'codex.exe') -TimeZone $TimeZone -ProjectRoot $projectRoot -LogPath $logPath
    if($pendingBuild -and (Get-CodexVersionLine -CliPath (Join-Path $stage 'codex.exe')) -cne $versionLine){throw '重建后台的 CLI 版本未通过校验。'}

    $programHashes = [ordered]@{}
    foreach ($name in @('codex.exe', 'codex-code-mode-host.exe', 'codex-windows-sandbox-setup.exe', 'codex-command-runner.exe')) {
        $program = Join-Path $stage $name
        if ((Get-Item -LiteralPath $program).Length -eq 0) { throw "Built adapter program is empty: $name" }
        $programHashes[$name] = (Get-FileHash -LiteralPath $program -Algorithm SHA256).Hash
    }
    $targetBin = Join-Path $adapterRoot 'bin'
    $manifest = [ordered]@{
        schema = 1
        version = $Version
        version_line = $versionLine
        timezone_support = 'CODEX_TIMEZONE'
        patch_sha256 = $patchSha256
        sandbox_namespace = $identity.SandboxNamespace
        sandbox_profile = $identity.SandboxProfile
        cache_origin = 'built'
        source_tag = $tag
        source_revision = $sourceRevision
        built_at_utc = [DateTime]::UtcNow.ToString('o')
        file_sha256 = $programHashes
        cli_path = (Join-Path $targetBin 'codex.exe')
        code_mode_host_path = (Join-Path $targetBin 'codex-code-mode-host.exe')
        windows_sandbox_setup_path = (Join-Path $targetBin 'codex-windows-sandbox-setup.exe')
        command_runner_path = (Join-Path $targetBin 'codex-command-runner.exe')
    }
    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Get-ManifestPath -AdapterRoot $buildOutput) -Encoding UTF8
    if($pendingBuild){
        $null=Publish-VerifiedAdapterCache -Pending $pendingBuild -Target $adapterRoot -ReplaceInvalidCache
        $pendingBuild=$null
    }
    Write-Progress -Id 10 -Activity '启动环境' -Status '编译与验证完成' -PercentComplete 85
    [pscustomobject]@{
        Status = 'built'
        Version = $Version
        VersionLine = $versionLine
        TimeZone = $TimeZone
        AdapterRoot = $adapterRoot
        CliPath = $manifest.cli_path
        CodeModeHostPath = $manifest.code_mode_host_path
        WindowsSandboxSetupPath = $manifest.windows_sandbox_setup_path
        CommandRunnerPath = $manifest.command_runner_path
        SandboxNamespace = $identity.SandboxNamespace; SandboxProfile = $identity.SandboxProfile
    }
} finally {
    try {
        if($pendingBuild -and [IO.Directory]::Exists($pendingBuild)){
            $pendingBuild=Assert-AdapterRetentionPath -Path $pendingBuild -Root $CacheRoot
            Remove-Item -LiteralPath $pendingBuild -Recurse -Force
        }
    } finally {
        if ($hasLock) { $mutex.ReleaseMutex() | Out-Null }
        $mutex.Dispose()
    }
}
} finally {$cacheLease.ReleaseMutex();$cacheLease.Dispose()}
