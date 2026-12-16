param([Parameter(Mandatory=$true)][string]$HelperPath)
$ErrorActionPreference = 'Stop'
$HelperPath = [IO.Path]::GetFullPath($HelperPath)
if (-not (Test-Path -LiteralPath $HelperPath -PathType Leaf)) { throw '待检测的包启动助手不存在。' }
$package = Get-AppxPackage -Name 'OpenAI.Codex' | Where-Object { $_.Architecture -eq 'X64' } | Select-Object -First 1
if (-not $package) { throw '未找到已注册的 x64 Codex 应用包。' }
$manifest = Get-AppxPackageManifest -Package $package.PackageFullName
$app = @($manifest.Package.Applications.Application | Where-Object { $_.Id -eq 'App' -and $_.Executable -match 'ChatGPT\.exe$' })
if ($app.Count -ne 1) { throw '无法确认已注册的 Codex 窗口程序入口。' }
$owner = Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\package-helper-check'
$fixture = Join-Path $owner ([Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($fixture) | Out-Null
$checks = @()
try {
    foreach($case in @('valid','stale-family','claimed-preflight')) {
        $token = [Guid]::NewGuid().ToString('N')
        $receiptPath = Join-Path $fixture ($token + '.json')
        $request = [ordered]@{
            family_name = if($case -eq 'stale-family') { $package.PackageFamilyName + '-stale' } else { $package.PackageFamilyName }
            app_id = $app[0].Id
            executable = Join-Path $package.InstallLocation ($app[0].Executable -replace '/', '\')
            args = @(); env = @()
            codex_home = (Join-Path $fixture 'account')
            app_user_data_dir = (Join-Path $fixture 'desktop')
            result_path = $receiptPath; nonce = $token; verify_only = $true
        }
        $handles = @()
        try {
            $argument = '--codex-instance-launch'
            if($case -eq 'claimed-preflight'){
                $argument = '--codex-instance-launch-claimed'
                $request.launch_owner_pid = $PID
                $prefix = 'Local\SeerCodexLaunch-' + $token
                foreach($signal in @('Cancel','Accept','Complete')){
                    $handles += [Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,"$prefix-$signal")
                }
                $handles += [Threading.Mutex]::new($false,"$prefix-Gate")
            }
            $json = ConvertTo-Json -InputObject $request -Depth 6 -Compress
            $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
            Invoke-CommandInDesktopPackage -PackageFamilyName $package.PackageFamilyName -AppId $app[0].Id -PreventBreakaway -Command $HelperPath -Args "$argument $payload" | Out-Null
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while(-not (Test-Path -LiteralPath $receiptPath) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
            if(-not (Test-Path -LiteralPath $receiptPath)) { throw "包启动助手未返回 $case 预检回执。" }
            $receipt = Get-Content -LiteralPath $receiptPath -Raw -Encoding UTF8 | ConvertFrom-Json
        } finally {
            foreach($handle in $handles){$handle.Dispose()}
        }
        $expected = if($case -eq 'stale-family') { 'entry_stale' } else { 'validated' }
        if($receipt.nonce -ne $token -or $receipt.reply.status -ne $expected) { throw "包启动助手的 $case 预检结果不符合预期。" }
        if($expected -eq 'validated' -and $receipt.reply.helper_has_console -ne $false) { throw '包启动助手检测到控制台窗口。' }
        $checks += [pscustomobject]@{ Case=$case; Status=$receipt.reply.status }
    }
    [pscustomobject]@{ Status='passed'; NoWindow=$true; Checks=$checks } | ConvertTo-Json -Depth 5 -Compress
} finally {
    $full = [IO.Path]::GetFullPath($fixture)
    if([IO.Path]::GetDirectoryName($full) -ine [IO.Path]::GetFullPath($owner)) { throw '预检资料清理目标超出测试目录。' }
    if(Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force }
}
