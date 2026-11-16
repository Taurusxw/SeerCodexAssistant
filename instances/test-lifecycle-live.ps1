$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
$project=Split-Path -Parent $PSScriptRoot
$owner=[IO.Path]::GetFullPath((Join-Path $project '.runtime\lifecycle-live-tests')).TrimEnd('\')
$fixture=[IO.Path]::GetFullPath((Join-Path $owner ([Guid]::NewGuid().ToString('N'))))
if(-not $fixture.StartsWith($owner+'\',[StringComparison]::OrdinalIgnoreCase)){throw '测试目录超出了指定范围。'}
[void][IO.Directory]::CreateDirectory($fixture)
$script:fixtureProcesses=New-Object 'System.Collections.Generic.List[object]'
$script:checks=0
function Assert-Live([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
function Start-LiveFixture {
    param([string]$DataDirectory,[string]$Label,[switch]$IgnoreClose,[switch]$RestrictAccess,[switch]$DenyTerminate,[switch]$BackgroundOnly)
    $ready=Join-Path $fixture ($Label+'.ready')
    $arguments=@(('--user-data-dir="'+$DataDirectory+'"'),('--ready-file="'+$ready+'"'))
    if($IgnoreClose){$arguments+='--ignore-close'}
    if($RestrictAccess){$arguments+='--restrict-access'}
    if($DenyTerminate){$arguments+='--deny-terminate'}
    if($BackgroundOnly){$arguments+='--background-only'}
    $process=Start-Process -FilePath (Join-Path $fixture 'ChatGPT.exe') -ArgumentList $arguments -WindowStyle Hidden -PassThru
    # Hold the safe process handle for this exact fixture until cleanup completes.
    $null=$process.Handle
    $creation=$process.StartTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.ffffffZ')
    $record=[pscustomobject]@{Process=$process;ProcessId=$process.Id;CreationTime=$creation;Label=$Label}
    [void]$script:fixtureProcesses.Add($record)
    $deadline=[datetime]::UtcNow.AddSeconds(10)
    while(-not (Test-Path -LiteralPath $ready) -and [datetime]::UtcNow -lt $deadline){
        if($process.HasExited){throw '测试窗口在就绪前退出。'}
        Start-Sleep -Milliseconds 50
    }
    if(-not (Test-Path -LiteralPath $ready)){throw '隐藏测试窗口未能按时就绪。'}
    if(-not $BackgroundOnly){
        do{
            $process.Refresh()
            if($process.MainWindowHandle -ne [IntPtr]::Zero){break}
            Start-Sleep -Milliseconds 50
        }while([datetime]::UtcNow -lt $deadline)
        if($process.MainWindowHandle -eq [IntPtr]::Zero){throw '隐藏测试窗口没有可供正常关闭的窗口句柄。'}
    }
    $cim=Get-CimInstance Win32_Process -Filter ('ProcessId='+$process.Id)
    $identity=Get-Codex1ProcessIdentity $cim
    Assert-Live ($identity.CreationTime -ceq $creation) 'CIM 创建时间与原生进程创建时间不一致。'
    if($RestrictAccess){
        [IO.File]::WriteAllText(($ready+'.restrict'),'restrict-own-fixture')
        $deadline=[datetime]::UtcNow.AddSeconds(10)
        while(-not (Test-Path -LiteralPath ($ready+'.restricted')) -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50}
        if(-not (Test-Path -LiteralPath ($ready+'.restricted'))){throw '测试进程未完成权限收紧。'}
        $probe=$null;$denied=$false
        try{$probe=[Diagnostics.Process]::GetProcessById($process.Id);$null=$probe.get_Handle()}catch{
            $cause=$_.Exception
            while($cause -and $cause -isnot [ComponentModel.Win32Exception]){$cause=$cause.InnerException}
            $denied=$cause -and $cause.NativeErrorCode -eq 5
        }finally{if($probe){$probe.Dispose()}}
        Assert-Live $denied ('测试进程未能复现全访问句柄的代码 5；原生全访问结果：'+[LifecycleTestToken]::ProbeAccess($process.Id,0x1f0fff)+'；异常：'+$cause)
    }
    $record
}
try{
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class LifecycleTestToken {
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint access, bool inherit, int processId);
    public static int ProbeAccess(int processId, uint access) {
        IntPtr handle=OpenProcess(access, false, processId);
        if (handle==IntPtr.Zero) return Marshal.GetLastWin32Error();
        CloseHandle(handle); return 0;
    }
}
"@
    $source=@"
using System;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Windows.Forms;
public sealed class LifecycleFixture : Form {
    [DllImport("user32.dll", EntryPoint="SetWindowLongPtrW")] private static extern IntPtr SetWindowOwner(IntPtr window, int index, IntPtr value);
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError=true)] private static extern bool SetKernelObjectSecurity(IntPtr handle, uint information, byte[] descriptor);
    private readonly bool ignoreClose;
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { var value = base.CreateParams; value.ExStyle |= 0x08000080; return value; }
    }
    public LifecycleFixture(bool ignore, string ready, bool restrict, bool denyTerminate, bool backgroundOnly, string dataDirectory) {
        ignoreClose = ignore;
        Text = "Lifecycle test fixture";
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        Location = new Point(-32000, -32000);
        Size = new Size(1, 1);
        FormBorderStyle = FormBorderStyle.None;
        Opacity = 0;
        Shown += delegate {
            // Remove WinForms' hidden taskbar owner so Process.CloseMainWindow can find this
            // transparent off-screen tool window. The no-activate styles remain in place.
            SetWindowOwner(Handle, -8, IntPtr.Zero);
            if (backgroundOnly) Hide();
            File.WriteAllText(ready, "ready");
        };
        FormClosing += delegate(object sender, FormClosingEventArgs args) { if (ignoreClose) args.Cancel = true; };
        if (backgroundOnly) {
            Timer spawnTimer = new Timer(); spawnTimer.Interval = 50;
            spawnTimer.Tick += delegate {
                if (!File.Exists(ready + ".spawn")) return;
                spawnTimer.Stop();
                var info = new System.Diagnostics.ProcessStartInfo(Application.ExecutablePath);
                info.UseShellExecute = false; info.CreateNoWindow = true; info.WindowStyle = System.Diagnostics.ProcessWindowStyle.Hidden;
                info.Arguments = "--type=utility --ignore-close --user-data-dir=\"" + dataDirectory + "\" --ready-file=\"" + ready + ".child.ready\"";
                using (var child = System.Diagnostics.Process.Start(info)) { File.WriteAllText(ready + ".child.pid", child.Id.ToString()); }
            };
            spawnTimer.Start();
        }
        if (restrict) {
            Timer timer = new Timer(); timer.Interval = 50;
            timer.Tick += delegate {
                if (!File.Exists(ready + ".restrict")) return;
                timer.Stop();
                // Restrict only this synthetic process after its parent has pinned its cleanup handle.
                string rights = denyTerminate ? "0x00101410" : "0x00101411";
                var security = new RawSecurityDescriptor("D:P(A;;" + rights + ";;;" + WindowsIdentity.GetCurrent().User.Value + ")");
                byte[] bytes = new byte[security.BinaryLength]; security.GetBinaryForm(bytes, 0);
                if (!SetKernelObjectSecurity(GetCurrentProcess(), 4, bytes)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                File.WriteAllText(ready + ".restricted", "restricted");
            };
            timer.Start();
        }
    }
    [STAThread] public static void Main(string[] args) {
        bool ignore = false, restrict = false, denyTerminate = false, backgroundOnly = false; string ready = null, dataDirectory = null;
        foreach (string arg in args) {
            if (arg == "--ignore-close") ignore = true;
            if (arg == "--restrict-access") restrict = true;
            if (arg == "--deny-terminate") denyTerminate = true;
            if (arg == "--background-only") backgroundOnly = true;
            if (arg.StartsWith("--user-data-dir=")) dataDirectory = arg.Substring(16);
            if (arg.StartsWith("--ready-file=")) ready = arg.Substring(13);
        }
        if (String.IsNullOrEmpty(ready)) return;
        Application.Run(new LifecycleFixture(ignore, ready, restrict, denyTerminate, backgroundOnly, dataDirectory));
    }
}
"@
    Add-Type -TypeDefinition $source -ReferencedAssemblies @('System.Windows.Forms.dll','System.Drawing.dll') -OutputAssembly (Join-Path $fixture 'ChatGPT.exe') -OutputType WindowsApplication
    $profile=Join-Path $fixture 'account'
    $legacy=Join-Path $fixture 'legacy'
    [void][IO.Directory]::CreateDirectory($profile)
    $layout=Get-Codex1InstanceLayout -ProfileDir $profile -LegacyRoot $legacy
    [void][IO.Directory]::CreateDirectory($layout.AppDataDir)
    $configuration=@{schema_version=1;profile_dir=$layout.ProfileDir;electron_data_dir=$layout.AppDataDir}|ConvertTo-Json
    [IO.File]::WriteAllText($layout.ConfigPath,$configuration,(New-Object Text.UTF8Encoding($true)))
    $control=Start-LiveFixture -DataDirectory ($layout.AppDataDir+'-other') -Label 'control'
    $normal=Start-LiveFixture -DataDirectory $layout.AppDataDir -Label 'normal' -RestrictAccess
    $status=Get-Codex1LifecycleStatus -ProfileDir $profile -LegacyRoot $legacy
    Assert-Live ($status.Running -and $status.ProcessCount -eq 1) '状态查询未能隔离对照进程。'
    $result=Close-Codex1Instance -ProfileDir $profile -LegacyRoot $legacy -TimeoutSeconds 3 -PollMilliseconds 50
    Assert-Live ($result.Status -eq 'closed' -and $normal.Process.WaitForExit(3000)) '真实正常关闭未能结束测试目标。'
    Assert-Live (-not $control.Process.HasExited) '正常关闭结束了对照进程。'
    $stubborn=Start-LiveFixture -DataDirectory $layout.AppDataDir -Label 'ignore-close' -IgnoreClose -RestrictAccess
    $result=Close-Codex1Instance -ProfileDir $profile -LegacyRoot $legacy -TimeoutSeconds 0.3 -PollMilliseconds 50
    Assert-Live ($result.Status -eq 'needs_force' -and $result.ForceTargets.Count -eq 1 -and $result.ForceTargets[0].ProcessId -eq $stubborn.ProcessId -and -not $stubborn.Process.HasExited) '拒绝正常关闭的测试目标未返回准确强制记录。'
    Assert-Live ($result.ForceTargets[0].CreationTime -ceq $stubborn.CreationTime) '返回的强制记录与持有的原生身份不一致。'
    Invoke-Codex1ProcessAction -Identity ([pscustomobject]@{ProcessId=$stubborn.ProcessId;CreationTime='2000-01-01T00:00:00.000000Z'}) -Force
    Assert-Live (-not $stubborn.Process.HasExited) '错误的创建时间仍然触发了原生终止。'
    $forced=Close-Codex1Instance -ProfileDir $profile -LegacyRoot $legacy -Force -ForceTargets $result.ForceTargets -TimeoutSeconds 3 -PollMilliseconds 50
    Assert-Live ($forced.Status -eq 'closed' -and $stubborn.Process.WaitForExit(3000)) '真实强制关闭未能结束已确认的测试目标。'
    Assert-Live (-not $control.Process.HasExited) '强制关闭结束了对照进程。'
    $denied=Start-LiveFixture -DataDirectory $layout.AppDataDir -Label 'deny-terminate' -IgnoreClose -RestrictAccess -DenyTerminate
    $pending=Close-Codex1Instance -ProfileDir $profile -LegacyRoot $legacy -TimeoutSeconds 0.3 -PollMilliseconds 50
    $permissionError=$false
    try{Close-Codex1Instance -ProfileDir $profile -LegacyRoot $legacy -Force -ForceTargets $pending.ForceTargets -TimeoutSeconds 0.3 | Out-Null}catch{$permissionError=$_.Exception.Message -match '系统代码 5'}
    Assert-Live ($permissionError -and -not $denied.Process.HasExited) '真实终止权限不足被忽略或触发了越权终止。'
    Assert-Live (-not $control.Process.HasExited) '权限错误影响了对照进程。'
    # The denied fixture is ours and its original cleanup handle was pinned before its DACL changed.
    $denied.Process.Kill();$null=$denied.Process.WaitForExit(3000)
    $background=Start-LiveFixture -DataDirectory $layout.AppDataDir -Label 'background-only' -BackgroundOnly
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $backgroundReceipt=Close-Codex1Instance -ProfileDir $profile -LegacyRoot $legacy
    Assert-Live ($backgroundReceipt.Status -eq 'needs_force' -and $backgroundReceipt.Message -match '窗口已关闭，后台仍在运行' -and $clock.Elapsed.TotalSeconds -lt 5) '无主窗口时仍等待了正常关闭超时。'
    $backgroundState=Get-Codex1LifecycleStatus -ProfileDir $profile -LegacyRoot $legacy
    Assert-Live ($backgroundState.BackgroundOnly -and $backgroundState.RootCount -eq 1 -and $backgroundReceipt.RootTargets.Count -eq 1) '后台主进程状态或确认身份不准确。'
    $backgroundReady=Join-Path $fixture 'background-only.ready'
    [IO.File]::WriteAllText(($backgroundReady+'.spawn'),'spawn-owned-child')
    $deadline=[datetime]::UtcNow.AddSeconds(10)
    while(((-not (Test-Path -LiteralPath ($backgroundReady+'.child.pid'))) -or (-not (Test-Path -LiteralPath ($backgroundReady+'.child.ready')))) -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50}
    if(-not (Test-Path -LiteralPath ($backgroundReady+'.child.pid'))){throw '自建辅助进程未能就绪。'}
    $childId=[int][IO.File]::ReadAllText($backgroundReady+'.child.pid')
    $childMetadata=Get-CimInstance Win32_Process -Filter ('ProcessId='+$childId)
    if($childMetadata.ParentProcessId -ne $background.ProcessId -or $childMetadata.ExecutablePath -ine (Join-Path $fixture 'ChatGPT.exe')){throw '辅助测试进程的路径或父身份不符，已停止验证。'}
    $child=[Diagnostics.Process]::GetProcessById($childId);$null=$child.Handle
    $childIdentity=Get-Codex1ProcessIdentity $childMetadata
    if($child.StartTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.ffffffZ') -cne $childIdentity.CreationTime){$child.Dispose();throw '辅助测试进程身份已变化。'}
    [void]$script:fixtureProcesses.Add([pscustomobject]@{Process=$child;ProcessId=$childId;CreationTime=$childIdentity.CreationTime;Label='new-utility-child'})
    $churnResult=Close-Codex1Instance -ProfileDir $profile -LegacyRoot $legacy -Force -ForceTargets $backgroundReceipt.ForceTargets -TimeoutSeconds 3 -PollMilliseconds 50
    Assert-Live ($churnResult.Status -eq 'closed' -and $background.Process.WaitForExit(3000) -and $child.WaitForExit(3000)) '同根中新辅助进程使明确退出失效。'
    Assert-Live (-not $control.Process.HasExited) '回收新辅助进程时影响了对照实例。'
    [pscustomobject]@{Status='passed';Checks=$script:checks;PowerShell=$PSVersionTable.PSVersion.ToString();FullAccessHandle='denied_5';NormalClose='closed';IgnoredClose='needs_force';ExplicitForce='closed';TerminateDenied='reported_5';BackgroundPrompt='immediate';NewChild='closed';OtherProfile='survived';NativeIdentity='matched'}
}finally{
    foreach($record in $script:fixtureProcesses){
        $process=$record.Process
        try{
            if(-not $process.HasExited){
                if($process.StartTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.ffffffZ') -cne $record.CreationTime){throw '测试进程身份已变化，已停止清理。'}
                $process.Kill()
                if(-not $process.WaitForExit(3000)){throw '测试进程未能退出，已保留测试目录。'}
            }
        }finally{$process.Dispose()}
    }
    if([IO.Path]::GetFullPath((Split-Path $fixture)).TrimEnd('\') -ine $owner -or -not $fixture.StartsWith($owner+'\',[StringComparison]::OrdinalIgnoreCase)){throw '测试清理目标超出了指定目录。'}
    $item=Get-Item -LiteralPath $fixture -Force -ErrorAction SilentlyContinue
    if($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw '测试目录变成了链接，已停止清理。'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
