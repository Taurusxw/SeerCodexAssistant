. (Join-Path $PSScriptRoot 'instance.ps1')

function Get-Codex1ProcessSnapshot {
    @(Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, Name, CommandLine, CreationDate, ExecutablePath, SessionId)
}

function Get-Codex1ProcessIdentity {
    param($Process)
    if ($null -eq $Process.CreationDate) { throw '无法核对实例进程的创建时间，请稍后重试。' }
    [pscustomobject]@{
        ProcessId = [int]$Process.ProcessId
        CreationTime = ([datetime]$Process.CreationDate).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.ffffffZ')
    }
}

function Test-Codex1ProcessIdentity {
    param($Process, $Identity)
    if ($null -eq $Process -or $null -eq $Identity -or -not $Identity.CreationTime) { return $false }
    $current = Get-Codex1ProcessIdentity $Process
    return ($current.ProcessId -eq $Identity.ProcessId -and $current.CreationTime -ceq [string]$Identity.CreationTime)
}

function Test-Codex1LifecycleMainProcess {
    param($Process,$Layout)
    if($Process.Name -ine 'ChatGPT.exe'){return $false}
    if(Get-Command Test-Codex1InstanceMainProcess -ErrorAction SilentlyContinue){return Test-Codex1InstanceMainProcess -Process $Process -Layout $Layout}
    # Compatibility for the original isolated layout while callers update their instance helpers.
    return ((Test-Codex1InstanceProcess $Process $Layout) -and -not (Get-Codex1CommandLineValue $Process.CommandLine 'type' -Present))
}

function Get-Codex1LifecycleTree {
    param($Layout,[object[]]$Snapshot,[object[]]$KnownTargets=@(),[switch]$ExpandKnown)
    if(-not $Layout.PSObject.Properties['Kind']){
        $Layout=$Layout|Select-Object *
        $Layout|Add-Member NoteProperty Kind 'isolated'
    }
    $excluded=@{};$selected=@{};$records=@{};$byId=@{}
    foreach($process in $Snapshot){$byId[[int]$process.ProcessId]=$process}
    foreach($process in $Snapshot){
        if($process.Name -ine 'ChatGPT.exe'){continue}
        $main=-not (Get-Codex1CommandLineValue $process.CommandLine 'type' -Present)
        $explicit=Get-Codex1CommandLineValue $process.CommandLine 'user-data-dir' -Present
        if(($main -and -not (Test-Codex1LifecycleMainProcess $process $Layout)) -or ($explicit -and -not (Test-Codex1InstanceProcess $process $Layout))){$excluded[[int]$process.ProcessId]=$true}
    }
    do{
        $changed=$false
        foreach($process in $Snapshot){
            $id=[int]$process.ProcessId;$parent=$byId[[int]$process.ParentProcessId]
            if(-not $excluded.ContainsKey($id) -and $parent -and $excluded.ContainsKey([int]$parent.ProcessId) -and [datetime]$process.CreationDate -ge [datetime]$parent.CreationDate -and -not (Test-Codex1LifecycleMainProcess $process $Layout)){$excluded[$id]=$true;$changed=$true}
        }
    }while($changed)
    $roots=@($Snapshot|Where-Object {-not $excluded.ContainsKey([int]$_.ProcessId) -and (Test-Codex1LifecycleMainProcess $_ $Layout)})
    foreach($root in $roots){
        $identity=Get-Codex1ProcessIdentity $root
        $selected[$identity.ProcessId]=$root
        $records[$identity.ProcessId]=[pscustomobject]@{
            ProcessId=$identity.ProcessId;CreationTime=$identity.CreationTime;Role='root'
            RootProcessId=$identity.ProcessId;RootCreationTime=$identity.CreationTime
        }
    }
    # Only records verified in this active close operation may extend their still-live child branches.
    if($ExpandKnown){
        foreach($known in $KnownTargets){
            $id=[int]$known.ProcessId;$process=$byId[$id]
            if(-not $excluded.ContainsKey($id) -and -not $selected.ContainsKey($id) -and (Test-Codex1ProcessIdentity $process $known)){$selected[$id]=$process;$records[$id]=$known}
        }
    }
    do{
        $changed=$false
        foreach($process in $Snapshot){
            $id=[int]$process.ProcessId;$parent=$selected[[int]$process.ParentProcessId]
            if(-not $selected.ContainsKey($id) -and -not $excluded.ContainsKey($id) -and $parent -and [datetime]$process.CreationDate -ge [datetime]$parent.CreationDate){
                $identity=Get-Codex1ProcessIdentity $process;$parentRecord=$records[[int]$parent.ProcessId]
                $selected[$id]=$process
                $records[$id]=[pscustomobject]@{
                    ProcessId=$identity.ProcessId;CreationTime=$identity.CreationTime;Role='descendant'
                    RootProcessId=$parentRecord.RootProcessId;RootCreationTime=$parentRecord.RootCreationTime
                }
                $changed=$true
            }
        }
    }while($changed)
    # Retain exact known identities for reporting after their parent exits, without adopting fresh orphans.
    foreach($known in $KnownTargets){
        $id=[int]$known.ProcessId;$process=$byId[$id]
        if(-not $excluded.ContainsKey($id) -and -not $selected.ContainsKey($id) -and (Test-Codex1ProcessIdentity $process $known)){$selected[$id]=$process;$records[$id]=$known}
    }
    foreach($process in $Snapshot){
        $id=[int]$process.ProcessId
        if(-not $selected.ContainsKey($id) -and -not $excluded.ContainsKey($id) -and (Test-Codex1InstanceProcess $process $Layout)){
            $identity=Get-Codex1ProcessIdentity $process
            $selected[$id]=$process
            $records[$id]=[pscustomobject]@{
                ProcessId=$identity.ProcessId;CreationTime=$identity.CreationTime;Role='unverified'
                RootProcessId=0;RootCreationTime=''
            }
        }
    }
    [pscustomobject]@{Roots=$roots;Processes=@($selected.Values|Sort-Object ProcessId);Records=@($records.Values|Sort-Object ProcessId)}
}

function Get-Codex1LifecycleTargets {
    param($Layout,[object[]]$Snapshot,[object[]]$KnownTargets=@())
    (Get-Codex1LifecycleTree $Layout $Snapshot $KnownTargets).Processes
}
function Initialize-Codex1LifecycleNative {
    if ('Codex1.LifecycleNative' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
namespace Codex1 {
    public static class LifecycleNative {
        const uint QueryLimitedInformation = 0x1000, Terminate = 0x0001, StillActive = 259;
        delegate bool EnumWindowsCallback(IntPtr window, IntPtr state);
        [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessTimes(IntPtr handle, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr handle, out uint code);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool TerminateProcess(IntPtr handle, uint code);
        [DllImport("user32.dll", SetLastError=true)] static extern bool EnumWindows(EnumWindowsCallback callback, IntPtr state);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr window, uint command);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string className, string title);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr window, System.Text.StringBuilder text, int count);
        [DllImport("user32.dll", SetLastError=true)] static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
        static bool Exited(IntPtr handle) {
            uint code;
            if (!GetExitCodeProcess(handle, out code)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return code != StillActive;
        }
        public static bool HasVisibleMainWindow(int processId) {
            bool found = false;
            EnumWindowsCallback callback = delegate(IntPtr window, IntPtr state) {
                uint owner; GetWindowThreadProcessId(window, out owner);
                if (owner == (uint)processId && IsWindowVisible(window) && GetWindow(window, 4) == IntPtr.Zero) found = true;
                return true;
            };
            if (!EnumWindows(callback, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return found;
        }
        public static string[] SingletonDirectories(int processId) {
            var directories = new System.Collections.Generic.List<string>();
            IntPtr after = IntPtr.Zero;
            for (int count = 0; count < 2048; count++) {
                after = FindWindowEx(new IntPtr(-3), after, "Chrome_MessageWindow", null);
                if (after == IntPtr.Zero) break;
                uint owner; GetWindowThreadProcessId(after, out owner);
                if (owner != (uint)processId) continue;
                var title = new System.Text.StringBuilder(32768);
                GetWindowText(after, title, title.Capacity);
                string value = title.ToString();
                if (System.IO.Path.IsPathRooted(value)) directories.Add(value.TrimEnd('\\'));
            }
            return directories.ToArray();
        }
        public static void Act(int processId, string expectedCreationTime, bool force) {
            // Keeping this exact kernel object open prevents PID reuse during identity checking and action.
            IntPtr handle = OpenProcess(QueryLimitedInformation | (force ? Terminate : 0), false, processId);
            if (handle == IntPtr.Zero) {
                int error = Marshal.GetLastWin32Error();
                if (error == 87) return; // The snapshot process already disappeared.
                throw new Win32Exception(error);
            }
            try {
                long creation, exit, kernel, user;
                if (!GetProcessTimes(handle, out creation, out exit, out kernel, out user)) throw new Win32Exception(Marshal.GetLastWin32Error());
                string actual = DateTime.FromFileTimeUtc(creation).ToString("yyyy-MM-ddTHH:mm:ss.ffffffZ", CultureInfo.InvariantCulture);
                if (!String.Equals(actual, expectedCreationTime, StringComparison.Ordinal) || Exited(handle)) return;
                if (force) {
                    if (!TerminateProcess(handle, 1)) {
                        int error = Marshal.GetLastWin32Error();
                        if (!Exited(handle)) throw new Win32Exception(error);
                    }
                    return;
                }
                int closeError = 0;
                EnumWindowsCallback callback = delegate(IntPtr window, IntPtr state) {
                    uint windowProcessId;
                    GetWindowThreadProcessId(window, out windowProcessId);
                    if (windowProcessId == (uint)processId && IsWindowVisible(window) && GetWindow(window, 4) == IntPtr.Zero) {
                        if (!PostMessage(window, 0x0010, IntPtr.Zero, IntPtr.Zero)) closeError = Marshal.GetLastWin32Error();
                    }
                    return true;
                };
                if (!EnumWindows(callback, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (closeError != 0 && !Exited(handle)) throw new Win32Exception(closeError);
            } finally { CloseHandle(handle); }
        }
    }
}
"@
}

function Invoke-Codex1ProcessAction {
    param($Identity, [switch]$Force)
    Initialize-Codex1LifecycleNative
    try {
        [Codex1.LifecycleNative]::Act([int]$Identity.ProcessId, [string]$Identity.CreationTime, [bool]$Force)
    } catch [ComponentModel.Win32Exception] {
        $errorCode=$_.Exception.NativeErrorCode
        # An exit between snapshot and action is successful completion; a live permission failure remains an error.
        $current=Get-CimInstance Win32_Process -Filter ('ProcessId='+[int]$Identity.ProcessId) -ErrorAction Stop
        if (-not $current -or -not (Test-Codex1ProcessIdentity $current $Identity)) { return }
        $operation=if($Force){'强制关闭当前实例进程'}else{'向当前实例窗口发送关闭请求'}
        $message='无法{0}（PID {1}，系统代码 {2}）。' -f $operation,$Identity.ProcessId,$errorCode
        if($errorCode -eq 5){$message+='请从该实例窗口正常退出。'}
        throw $message
    }
}
function Test-Codex1VisibleMainWindow {
    param($Identity)
    Initialize-Codex1LifecycleNative
    [Codex1.LifecycleNative]::HasVisibleMainWindow([int]$Identity.ProcessId)
}

function Get-Codex1SingletonDirectories {
    param([int]$ProcessId)
    Initialize-Codex1LifecycleNative
    [Codex1.LifecycleNative]::SingletonDirectories($ProcessId)
}

function New-Codex1CloseResult {
    param([string]$Status,[string]$Message,$Tree)
    $records=@(if($Tree){$Tree.Records})
    $rootTargets=@($records|Where-Object Role -eq 'root'|Where-Object {
        $record=$_
        @($Tree.Roots|Where-Object {Test-Codex1ProcessIdentity $_ $record}).Count
    })
    [pscustomobject]@{
        Status=$Status;Message=$Message
        ForceTargets=@(if($rootTargets.Count){$records})
        RootTargets=$rootTargets
        RemainingProcessCount=$records.Count
    }
}

function Get-Codex1LifecycleStatus {
    param([string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),[string]$LegacyRoot=(Join-Path $env:USERPROFILE '.cockpit_tools'),[object[]]$ProcessSnapshot)
    $layout=Get-Codex1InstanceLayout -ProfileDir $ProfileDir -LegacyRoot $LegacyRoot
    if(-not $PSBoundParameters.ContainsKey('ProcessSnapshot')){$ProcessSnapshot=@(Get-Codex1ProcessSnapshot)}
    $tree=Get-Codex1LifecycleTree $layout $ProcessSnapshot
    $visible=@($tree.Roots|Where-Object {Test-Codex1VisibleMainWindow (Get-Codex1ProcessIdentity $_)}).Count -gt 0
    [pscustomobject]@{
        Running=[bool]$tree.Records.Count;ProcessCount=$tree.Records.Count;RootCount=$tree.Roots.Count
        HasVisibleMainWindow=$visible
        BackgroundOnly=($tree.Roots.Count -gt 0 -and -not $visible)
        RootProcessIds=@($tree.Roots|ForEach-Object {[int]$_.ProcessId})
        MainProcesses=@($tree.Roots|Select-Object ProcessId,CommandLine,CreationDate)
        Status=if($tree.Records.Count){'running'}else{'not_running'}
        Message=if(-not $tree.Records.Count){'当前实例未运行。'}elseif($visible){'当前实例正在运行。'}else{'窗口已关闭，后台仍在运行。'}
    }
}

function Stop-Codex1LaunchedProcess {
    param($Layout,$Identity,[ValidateRange(0,30)][double]$TimeoutSeconds=3)
    $snapshot=@(Get-Codex1ProcessSnapshot)
    if(-not @($snapshot|Where-Object {Test-Codex1ProcessIdentity $_ $Identity}).Count){return $true}
    $tree=Get-Codex1LifecycleTree $Layout $snapshot
    if(-not @($tree.Roots|Where-Object {Test-Codex1ProcessIdentity $_ $Identity}).Count){return $false}
    $targets=@($tree.Records|Where-Object {
        $_.RootProcessId -eq $Identity.ProcessId -and $_.RootCreationTime -ceq $Identity.CreationTime
    })
    Invoke-Codex1ProcessAction -Identity $Identity -Force
    $deadline=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do{
        $tree=Get-Codex1LifecycleTree $Layout @(Get-Codex1ProcessSnapshot) $targets -ExpandKnown
        $targets=@($tree.Records|Where-Object {
            $_.RootProcessId -eq $Identity.ProcessId -and $_.RootCreationTime -ceq $Identity.CreationTime
        })
        if(-not $targets.Count){return $true}
        foreach($target in $targets){Invoke-Codex1ProcessAction -Identity $target -Force}
        $remaining=@(Get-Codex1ProcessSnapshot)
        if(-not @($remaining|Where-Object {
            $process=$_
            @($targets|Where-Object {Test-Codex1ProcessIdentity $process $_}).Count
        }).Count){return $true}
        if([DateTime]::UtcNow -ge $deadline){return $false}
        Start-Sleep -Milliseconds 80
    }while($true)
}

function Close-Codex1Instance {
    param(
        [switch]$Force,[object[]]$ForceTargets=@(),
        [string]$ProfileDir=(Join-Path $env:USERPROFILE '.codex1'),[string]$LegacyRoot=(Join-Path $env:USERPROFILE '.cockpit_tools'),
        [ValidateRange(0,300)][double]$TimeoutSeconds=10,[ValidateRange(1,5000)][int]$PollMilliseconds=100
    )
    if($Force -and -not $ForceTargets.Count){throw '强制关闭需要上次关闭操作返回的主进程记录，请先正常关闭。'}
    if(-not $Force -and $ForceTargets.Count){throw '请仅在确认强制关闭时传入进程记录。'}
    foreach($identity in $ForceTargets){
        $parsed=[datetime]::MinValue
        if($identity.ProcessId -le 0 -or -not [datetime]::TryParse([string]$identity.CreationTime,[ref]$parsed)){throw '强制关闭的进程记录无效，请重新正常关闭。'}
    }
    $mutex=New-Object Threading.Mutex($false,(Get-CodexInstanceLockName -ProfileDir $ProfileDir));$held=$false
    try{
        try{$held=$mutex.WaitOne([TimeSpan]::FromSeconds(30))}catch [Threading.AbandonedMutexException]{$held=$true}
        if(-not $held){throw '当前实例正在启动或关闭，请稍后重试。'}
        $layout=Get-Codex1InstanceLayout -ProfileDir $ProfileDir -LegacyRoot $LegacyRoot
        $snapshot=@(Get-Codex1ProcessSnapshot)
        $tree=Get-Codex1LifecycleTree $layout $snapshot $ForceTargets
        if(-not $tree.Records.Count){return New-Codex1CloseResult 'not_running' '当前实例未运行。' $tree}
        if(-not $tree.Roots.Count){return New-Codex1CloseResult 'needs_force' '主进程已退出，残留进程的实例归属无法继续核对，请人工检查。' $tree}
        if($Force){
            $confirmed=@($ForceTargets|Where-Object {
                # Old PID/time-only receipts remain compatible only when they identify a current main root.
                (-not $_.PSObject.Properties['Role'] -or $_.Role -eq 'root')
            })
            $changed=@($tree.Roots|Where-Object {
                $root=$_
                -not @($confirmed|Where-Object {Test-Codex1ProcessIdentity $root $_}).Count
            })
            if($changed.Count){return New-Codex1CloseResult 'needs_force' '当前实例的主进程已变化，请重新确认退出当前实例。' $tree}
            # Prior receipts cannot authorize orphan descendants; only the current verified root tree can.
            $live=Get-Codex1LifecycleTree $layout $snapshot
            $trusted=@($live.Records)
            $unproven=@($tree.Records|Where-Object {
                $record=$_
                -not @($trusted|Where-Object {$_.ProcessId -eq $record.ProcessId -and $_.CreationTime -ceq $record.CreationTime}).Count
            })
            foreach($root in $live.Roots){Invoke-Codex1ProcessAction -Identity (Get-Codex1ProcessIdentity $root) -Force}
        }else{
            $trusted=@($tree.Records)
            $visible=@($tree.Roots|Where-Object {Test-Codex1VisibleMainWindow (Get-Codex1ProcessIdentity $_)})
            if(-not $visible.Count){return New-Codex1CloseResult 'needs_force' '窗口已关闭，后台仍在运行。请确认是否退出当前实例。' $tree}
            foreach($root in $visible){Invoke-Codex1ProcessAction -Identity (Get-Codex1ProcessIdentity $root)}
        }
        $deadline=[datetime]::UtcNow.AddSeconds($TimeoutSeconds)
        do{
            $snapshot=@(Get-Codex1ProcessSnapshot)
            $tree=Get-Codex1LifecycleTree $layout $snapshot $trusted -ExpandKnown:$Force
            if($Force){
                $newRoots=@($tree.Roots|Where-Object {
                    $root=$_
                    -not @($confirmed|Where-Object {Test-Codex1ProcessIdentity $root $_}).Count
                })
                if($newRoots.Count){return New-Codex1CloseResult 'needs_force' '当前实例已启动新的主进程，请重新确认退出。' $tree}
                $authorized=@($tree.Records|Where-Object {
                    $record=$_
                    @($confirmed|Where-Object {$_.ProcessId -eq $record.RootProcessId -and $_.CreationTime -ceq $record.RootCreationTime}).Count
                })
                foreach($record in $authorized){Invoke-Codex1ProcessAction -Identity $record -Force}
                $trusted=$authorized
                $tree=Get-Codex1LifecycleTree $layout @(Get-Codex1ProcessSnapshot) @($trusted+$unproven)
            }else{
                $trusted=@($tree.Records)
            }
            if(-not $tree.Records.Count){return New-Codex1CloseResult 'closed' '当前实例已关闭。' $tree}
            if(-not $Force -and $tree.Roots.Count -and -not @($tree.Roots|Where-Object {Test-Codex1VisibleMainWindow (Get-Codex1ProcessIdentity $_)}).Count){
                return New-Codex1CloseResult 'needs_force' '窗口已关闭，后台仍在运行。请确认是否退出当前实例。' $tree
            }
            if([datetime]::UtcNow -ge $deadline){break}
            Start-Sleep -Milliseconds $PollMilliseconds
        }while($true)
        if(-not $tree.Roots.Count){return New-Codex1CloseResult 'needs_force' '主进程已退出，仍有残留进程，请人工检查。' $tree}
        New-Codex1CloseResult 'needs_force' '当前实例仍在运行，请确认是否退出后台。' $tree
    }finally{if($held){$mutex.ReleaseMutex()};$mutex.Dispose()}
}
