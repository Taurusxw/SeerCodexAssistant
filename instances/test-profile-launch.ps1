param([ValidatePattern('^(ea-us|ytoo-us-02|365vpn-[a-z]{2})$')][string]$EnvironmentId='ytoo-us-02')
$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
. (Join-Path $project 'launcher-core.ps1')
$installed=Get-CodexInstalledVersion
. (Join-Path $project 'adapter\sandbox-runtime.ps1')
$identity=Get-CodexAdapterBuildIdentity -Version $installed.Version -PatchPath (Join-Path $project 'adapter\timezone-adapter.patch')
$patchHash=$identity.PatchSha256
$key=$identity.AdapterKey
$original=Join-Path $env:USERPROFILE ('.codex1\adapters\'+$key)
$originalManifest=Join-Path $original 'adapter.json'
if(-not (Test-Path -LiteralPath $originalManifest -PathType Leaf)){throw 'This integration fixture requires an existing matching adapter; it never builds or changes the user cache.'}
$manifest=Get-Content -LiteralPath $originalManifest -Raw -Encoding UTF8|ConvertFrom-Json
if($manifest.version_line -ne ('codex-cli '+$installed.Version) -or $manifest.patch_sha256 -ine $patchHash){throw 'Existing code cache does not match the installed version and patch.'}
$owner=[IO.Path]::GetFullPath((Join-Path $project '.runtime\profile-launch-tests'))
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
$previousLocalAppData=$env:LOCALAPPDATA
$previousUserProfile=$env:USERPROFILE;$previousAppData=$env:APPDATA
$buildGuard=$null
try {
    $env:LOCALAPPDATA=Join-Path $fixture 'local-appdata'
    $seed=New-CodexAssistantInstance -Name 'Seed fixture' -ProfileDir (Join-Path $fixture 'seed-profile')
    $target=New-CodexAssistantInstance -Name 'Target fixture' -ProfileDir (Join-Path $fixture 'target-profile')
    $cache=Join-Path $seed.ProfileDir ('adapters\'+$key)
    $bin=Join-Path $cache 'bin'
    [IO.Directory]::CreateDirectory($bin)|Out-Null
    $programs=[ordered]@{cli_path='codex.exe';code_mode_host_path='codex-code-mode-host.exe';windows_sandbox_setup_path='codex-windows-sandbox-setup.exe';command_runner_path='codex-command-runner.exe'}
    foreach($field in $programs.Keys){
        $expected=Join-Path $original ('bin\'+$programs[$field])
        if([IO.Path]::GetFullPath($manifest.$field) -ine [IO.Path]::GetFullPath($expected)){throw 'Source manifest escaped its code directory.'}
        $destination=Join-Path $bin $programs[$field]
        Copy-Item -LiteralPath $expected -Destination $destination
        $manifest.$field=$destination
    }
    # Validate the temporary code copy against local mock services before it can seed another fixture.
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $project 'adapter\build-adapter.ps1'),[ref]$tokens,[ref]$errors)
    $node=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-AdapterSmokeTest'},$true)
    . ([scriptblock]::Create($node.Extent.Text))
    Invoke-AdapterSmokeTest -CliPath $manifest.cli_path -TimeZone 'UTC' -ProjectRoot $project -LogPath (Join-Path $fixture 'local-smoke.log')
    $hashes=[ordered]@{}
    foreach($field in $programs.Keys){$hashes[$programs[$field]]=(Get-FileHash -LiteralPath $manifest.$field -Algorithm SHA256).Hash}
    $manifest|Add-Member -NotePropertyName file_sha256 -NotePropertyValue $hashes -Force
    $manifest|ConvertTo-Json -Depth 5|Set-Content -LiteralPath (Join-Path $cache 'adapter.json') -Encoding UTF8
    $buildGuard=Set-PSBreakpoint -Command Ensure-SourceCheckout -Action {throw 'Fixture expected code-cache reuse; a full build is not permitted.'}
    $result=& (Join-Path $PSScriptRoot 'test-launcher-independent.ps1') -ProfileDir $target.ProfileDir -EnvironmentId $EnvironmentId
    if($result.Status -ne 'passed'){throw 'The selected-profile package preflight did not pass.'}
    if($result.AdapterStatus -ne 'seeded'){throw 'The preflight did not use its validated code-only seed.'}
    $targetCache=Join-Path $target.ProfileDir ('adapters\'+$key)
    if(-not (Test-Path -LiteralPath (Join-Path $targetCache 'adapter.json'))){throw 'The second fixture did not receive its independent code cache.'}
    if(Test-Path -LiteralPath (Join-Path $target.ProfileDir 'auth.json')){throw 'A fresh fixture unexpectedly acquired login data.'}
    $targetPrograms=@(Get-ChildItem -LiteralPath $targetCache -Recurse -File)
    if($targetPrograms.Count -ne 5){throw 'The seeded fixture contains files outside the code allowlist.'}
    $env:USERPROFILE=Join-Path $fixture 'user'
    $fixtureAppData=Join-Path $fixture 'roaming'
    $savedAppDataForLayout=$env:APPDATA
    try {$env:APPDATA=$fixtureAppData;$defaultDesktop=Get-CodexDefaultAppDataDirectory} finally {$env:APPDATA=$savedAppDataForLayout}
    [void][IO.Directory]::CreateDirectory($defaultDesktop)
    [IO.File]::WriteAllText((Join-Path $defaultDesktop 'Preferences'),'default-desktop-preserved')
    $script:parityProfiles=@((Join-Path $env:USERPROFILE '.codex'),(Join-Path $env:USERPROFILE '.codex1'))
    foreach($selected in $script:parityProfiles){
        [void][IO.Directory]::CreateDirectory($selected)
        [IO.File]::WriteAllText((Join-Path $selected 'auth.json'),('account-for-'+[IO.Path]::GetFileName($selected)))
        $preflight=& (Join-Path $PSScriptRoot 'test-launcher-independent.ps1') -ProfileDir $selected -EnvironmentId $EnvironmentId -Enhanced
        if($preflight.Status -ne 'passed' -or $preflight.AdapterStatus -ne 'seeded'){throw 'A preset profile did not pass the actual configured package preflight with its own code cache.'}
    }
    $env:APPDATA=$fixtureAppData
    # Exercise committed startup with a simulated GUI boundary and proxy owner.
    # Package verification and real provider checks already ran above; no client starts here.
    $sourcePath=Join-Path $project 'start-codex1.ps1'
    $source=[IO.File]::ReadAllText($sourcePath) -replace '(?m)^\. \(Join-Path \$PSScriptRoot ''launcher-core\.ps1''\)\s*$',''
    $startAst=[Management.Automation.Language.Parser]::ParseInput($source,$sourcePath,[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'Configured startup parsing failed.'}
    $script:launchPackets=@();$script:attachedOwners=@();$script:verifiedLaunches=@();$script:verifiedBackends=@()
    function Assert-Codex1BackendEnvironment {
        param($RootProcessId,$ProfileDir,$ProxyPort,$TimeZone)
        $script:verifiedBackends+=,[pscustomobject]@{ProcessId=$RootProcessId;ProfileDir=$ProfileDir;ProxyPort=$ProxyPort;TimeZone=$TimeZone}
    }
    function Assert-Codex1LaunchedProcess {
        param($ProfileDir,$ProcessId,$ProxyPort)
        $script:verifiedLaunches+=,[pscustomobject]@{ProfileDir=$ProfileDir;ProcessId=$ProcessId;ProxyPort=$ProxyPort}
    }
    function Get-Codex1InstanceProcesses {param($Layout) if($Layout.ProfileDir -notin $script:parityProfiles){throw 'The startup fixture queried another profile.'}}
    function New-Codex1Environment {
        param($ProfileDir,$EnvironmentId,$TimeZone)
        if($ProfileDir -notin $script:parityProfiles){throw 'The startup fixture requested another profile.'}
        $first=$ProfileDir -eq $script:parityProfiles[0]
        [pscustomobject]@{ProfileDir=$ProfileDir;EnvironmentId=$EnvironmentId;Label='Fixture route';Port=$(if($first){45110}else{45111});SessionId=$(if($first){'default-session'}else{'isolated-session'});TimeZone=$(if($first){'America/Los_Angeles'}else{'Asia/Tokyo'});GeoIp=$(if($first){'192.0.2.10'}else{'192.0.2.11'});GeoLocation='Fixture region'}
    }
    function Connect-Codex1EnvironmentOwner {param($ProfileDir,$SessionId,$OwnerPid) $script:attachedOwners+=,[pscustomobject]@{ProfileDir=$ProfileDir;SessionId=$SessionId;OwnerPid=$OwnerPid}}
    function Invoke-CommandInDesktopPackage {
        param($PackageFamilyName,$AppId,[switch]$PreventBreakaway,$Command,[Alias('Args')][string]$LaunchArguments)
        $packet=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($LaunchArguments -split ' ',2)[1]))|ConvertFrom-Json
        if($packet.codex_home -notin $script:parityProfiles -or $packet.verify_only){throw 'The simulated GUI boundary received another profile or preflight request.'}
        $script:launchPackets+=,$packet
        [IO.File]::WriteAllText($packet.result_path,(@{nonce=$packet.nonce;reply=@{status='spawned';pid=(80000+$script:launchPackets.Count)}}|ConvertTo-Json -Depth 4))
    }
    foreach($selected in $script:parityProfiles){
        $launched=& ($startAst.GetScriptBlock()) -ProfileDir $selected -EnvironmentId $EnvironmentId -Start -Enhanced
        if($launched.Status -ne 'spawned' -or $launched.ProfileDir -ne $selected){throw 'Configured startup returned another profile.'}
        if([IO.File]::ReadAllText((Join-Path $selected 'auth.json')) -ne ('account-for-'+[IO.Path]::GetFileName($selected))){throw 'Configured startup changed login data.'}
    }
    if($script:launchPackets.Count -ne 2 -or $script:attachedOwners.Count -ne 2 -or $script:verifiedLaunches.Count -ne 2 -or $script:verifiedBackends.Count -ne 2){throw 'Both configured clients did not receive verified startup and proxy ownership.'}
    for($index=0;$index -lt 2;$index++){
        $packet=$script:launchPackets[$index];$values=@{};foreach($pair in $packet.env){$values[$pair[0]]=$pair[1]}
        $expected=$script:parityProfiles[$index]
        if($packet.codex_home -ne $expected -or $values.CODEX_SQLITE_HOME -ne $expected -or $values.CODEX_CAPACITY_RETRY -or $script:attachedOwners[$index].ProfileDir -ne $expected -or $script:attachedOwners[$index].OwnerPid -ne (80001+$index)){throw 'Configured startup mixed account, storage, capacity policy or proxy owner.'}
        if($script:verifiedLaunches[$index].ProfileDir -ne $expected -or $script:verifiedLaunches[$index].ProcessId -ne (80001+$index) -or $script:verifiedLaunches[$index].ProxyPort -ne (45110+$index)){throw 'Startup skipped verification of the actual client and selected proxy.'}
        if($script:verifiedBackends[$index].ProfileDir -ne $expected -or $script:verifiedBackends[$index].ProcessId -ne (80001+$index) -or $script:verifiedBackends[$index].ProxyPort -ne (45110+$index) -or $script:verifiedBackends[$index].TimeZone -ne $values.TZ){throw 'Startup skipped the post-dotenv backend environment check.'}
    }
    $defaultRuntime=Get-Content -LiteralPath (Join-Path $script:parityProfiles[0] 'codex1-runtime.json') -Raw -Encoding UTF8|ConvertFrom-Json
    $isolatedRuntime=Get-Content -LiteralPath (Join-Path $script:parityProfiles[1] 'codex1-runtime.json') -Raw -Encoding UTF8|ConvertFrom-Json
    if($defaultRuntime.timezone -ne 'America/Los_Angeles' -or $isolatedRuntime.timezone -ne 'Asia/Tokyo' -or $defaultRuntime.all_proxy -eq $isolatedRuntime.all_proxy){throw 'The two runtime settings were shared.'}
    if($script:launchPackets[0].app_user_data_dir -ne $defaultDesktop -or [IO.File]::ReadAllText((Join-Path $defaultDesktop 'Preferences')) -ne 'default-desktop-preserved' -or (Test-Path -LiteralPath (Join-Path $script:parityProfiles[0] 'assistant-instance\desktop'))){throw 'Default startup replaced or migrated its original desktop data.'}
    if($script:launchPackets[1].app_user_data_dir -ne (Join-Path $script:parityProfiles[1] 'assistant-instance\desktop')){throw 'Codex1 startup used default Electron data.'}
    [pscustomobject]@{Status='passed';Version=$installed.Version;EnvironmentId=$EnvironmentId;Checks='actual package preflight for both presets, integrity-checked code-only seeds, simulated committed GUI startup, separate proxy/timezone/retry/storage, original default desktop and accounts preserved, no GUI clients started'}
} finally {
    if($buildGuard){Remove-PSBreakpoint -Breakpoint $buildGuard}
    $env:LOCALAPPDATA=$previousLocalAppData
    $env:USERPROFILE=$previousUserProfile;$env:APPDATA=$previousAppData
    if(Test-Path -LiteralPath $fixture){
        if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine $owner){throw 'Fixture cleanup escaped its owner.'}
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
