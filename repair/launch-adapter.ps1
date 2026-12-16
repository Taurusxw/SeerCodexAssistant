function Repair-Codex1RequiredLaunchAdapter {
    param(
        [Parameter(Mandatory)][string]$ProfileDir,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$TimeZone,
        [string]$EnvironmentId,
        [int]$Port
    )

    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $ownership=Get-CodexSandboxOwnership
    if(-not $ownership -or $profile -ieq $ownership.ProfileDir){throw '当前实例可以使用已注册的沙盒后台。'}
    if($script:CodexAssistantPortableRoot){throw '请使用支持此实例独立沙盒的本机版。'}
    $project=Split-Path -Parent $PSScriptRoot
    $builder=Join-Path $project 'adapter\build-adapter.ps1'
    $options=@{
        Version=$Version
        TimeZone=$TimeZone
        CacheRoot=(Join-Path $profile 'adapters')
        SourceRoot=(Join-Path $project 'upstream')
        SandboxProfileDir=$profile
        SeedCacheRoots=@(Get-CodexAdapterSeedRoots)
        ReplaceInvalidCache=$true
    }
    $result=Invoke-CodexBuildWithProxy -Port $Port -EnvironmentId $EnvironmentId -RouteProfileDir $profile -Action {
        & $builder @options
    }
    if($result.Status -notin @('cached','seeded','built') -or $result.Version -cne $Version -or -not $result.CliPath -or $result.SandboxNamespace -notmatch '^[0-9a-f]{10}$'){
        throw '当前版本所需的独立沙盒后台未通过校验。'
    }
    $result
}
