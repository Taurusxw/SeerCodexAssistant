# Elevated sandbox identities belong to one profile and one source patch.
function Get-CodexSandboxOwnership {
    $key='HKLM:\SOFTWARE\OpenAI\Codex\WindowsSandboxService\RegisteredCore'
    if(-not (Test-Path -LiteralPath $key)){return $null}
    try {
        $value=(Get-ItemProperty -LiteralPath $key -Name ProvisionedInstallation -ErrorAction Stop).ProvisionedInstallation
        $record=$value|ConvertFrom-Json -ErrorAction Stop
        if(-not $record.codex_home){throw 'Missing registered profile.'}
        $profile=[string]$record.codex_home
        if($profile.StartsWith('\\?\')){$profile=$profile.Substring(4)}
        [pscustomobject]@{ProfileDir=[IO.Path]::GetFullPath($profile).TrimEnd('\')}
    } catch {throw '无法读取 Windows 沙盒的 Core 注册信息，请先检查系统注册状态。'}
}

function Get-CodexAdapterBuildIdentity {
    param([string]$Version,[string]$PatchPath,[string]$SandboxProfileDir)
    $hash=(Get-FileHash -LiteralPath $PatchPath -Algorithm SHA256).Hash.ToUpperInvariant()
    $hashParts=@($hash)
    $release=($Version -split '[-+]',2)[0] -as [version]
    $currentLayout=$null -ne $release -and $release -ge [version]'0.173.0'
    $patchDirectory=Split-Path -Parent $PatchPath
    $variants=@()
    if($Version -eq '0.171.0-alpha.13.2' -or $currentLayout){
        $variants+=Join-Path $patchDirectory 'timezone-world-state-0.171.0-alpha.13.2.patch'
    }
    if($currentLayout){
        $variants+=Join-Path $patchDirectory 'relay-provider.patch'
    }
    foreach($variant in $variants){
        $hashParts+=(Get-FileHash -LiteralPath $variant -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
    }
    $namespace='';$profile=''
    if($SandboxProfileDir){
        $namespaceScript=Join-Path $PSScriptRoot 'sandbox-namespace.py'
        $json=& python -X utf8 -B $namespaceScript --profile $SandboxProfileDir
        if($LASTEXITCODE -ne 0){throw '无法计算实例沙盒标识。'}
        $descriptor=$json|ConvertFrom-Json -ErrorAction Stop
        $namespace=[string]$descriptor.namespace
        $profile=[string]$descriptor.profile
        if($namespace -notmatch '^[0-9a-f]{10}$' -or -not $profile){throw '实例沙盒标识无效。'}
        $scriptHash=(Get-FileHash -LiteralPath $namespaceScript -Algorithm SHA256).Hash.ToUpperInvariant()
        $networkHash=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'sandbox-offline-network.rs') -Algorithm SHA256).Hash.ToUpperInvariant()
        $hashParts+=@($scriptHash,$networkHash,$profile)
    }
    if($hashParts.Count -gt 1){
        $algorithm=[Security.Cryptography.SHA256]::Create()
        try {$hash=([BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($hashParts -join "`n")))).Replace('-','')}
        finally {$algorithm.Dispose()}
    }
    $patchId=$hash.Substring(0,12).ToLowerInvariant()
    $safeVersion=$Version -replace '[^A-Za-z0-9._+-]','_'
    [pscustomobject]@{PatchSha256=$hash;PatchId=$patchId;AdapterKey=($safeVersion+'-p'+$patchId);SandboxNamespace=$namespace;SandboxProfile=$profile;TimeZonePatchVariants=$variants}
}

function Set-CodexSourceSandboxNamespace {
    param([string]$SourceDirectory,[string]$ProfileDir)
    $json=& python -X utf8 -B (Join-Path $PSScriptRoot 'sandbox-namespace.py') --profile $ProfileDir --source $SourceDirectory
    if($LASTEXITCODE -ne 0){throw '当前 Codex 源码的沙盒接口需要适配，未生成兼容后台。'}
    $result=$json|ConvertFrom-Json -ErrorAction Stop
    if(-not $result.namespace){throw '沙盒兼容补丁未返回实例标识。'}
}
