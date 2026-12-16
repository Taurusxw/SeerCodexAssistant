# One assistant window per user, desktop session and project checkout.
if (-not ('SeerAssistant.WindowLease' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Threading;

namespace SeerAssistant {
    public sealed class WindowLease : IDisposable {
        delegate bool WindowCallback(IntPtr window, IntPtr state);
        [DllImport("user32.dll")] static extern bool EnumWindows(WindowCallback callback, IntPtr state);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern IntPtr GetProp(IntPtr window, string name);
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool SetProp(IntPtr window, string name, IntPtr value);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern IntPtr RemoveProp(IntPtr window, string name);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern uint RegisterWindowMessage(string name);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
        [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(uint pid);
        [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);

        readonly string property;
        Mutex mutex;
        bool held;
        IntPtr window;
        public uint ActivationMessage { get; private set; }
        public Guid TrayId { get; private set; }

        WindowLease(string scope) {
            string user;
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent()) { user = identity.User.Value; }
            string key;
            using (SHA256 hash = SHA256.Create()) {
                byte[] bytes = hash.ComputeHash(Encoding.UTF8.GetBytes(user + "|" + scope.ToLowerInvariant()));
                key = BitConverter.ToString(bytes).Replace("-", "");
                TrayId = new Guid(key.Substring(0, 32));
            }
            property = "SeerCodexAssistant.Window." + key;
            ActivationMessage = RegisterWindowMessage(property + ".Activate");
            if (ActivationMessage == 0) throw new Win32Exception();
            mutex = new Mutex(false, "Local\\" + property);
        }

        public static WindowLease Enter(string scope) {
            WindowLease lease = new WindowLease(scope);
            try {
                Stopwatch clock = Stopwatch.StartNew();
                while (clock.Elapsed.TotalSeconds < 15) {
                    try { lease.held = lease.mutex.WaitOne(0); }
                    catch (AbandonedMutexException) { lease.held = true; }
                    if (lease.held) return lease;
                    IntPtr existing = lease.Find();
                    if (existing != IntPtr.Zero) {
                        uint pid;
                        GetWindowThreadProcessId(existing, out pid);
                        AllowSetForegroundWindow(pid);
                        if (PostMessage(existing, lease.ActivationMessage, IntPtr.Zero, IntPtr.Zero)) {
                            SetForegroundWindow(existing);
                            lease.Dispose();
                            return null;
                        }
                    }
                    Thread.Sleep(100);
                }
                throw new TimeoutException("The existing assistant is still starting.");
            } catch { lease.Dispose(); throw; }
        }

        IntPtr Find() {
            IntPtr found = IntPtr.Zero;
            EnumWindows(delegate(IntPtr candidate, IntPtr state) {
                if (GetProp(candidate, property) == new IntPtr(1)) { found = candidate; return false; }
                return true;
            }, IntPtr.Zero);
            return found;
        }

        public void Bind(IntPtr handle) {
            if (!held) throw new InvalidOperationException("The assistant window lease is not held.");
            if (!SetProp(handle, property, new IntPtr(1))) throw new Win32Exception();
            window = handle;
        }

        public void Dispose() {
            if (window != IntPtr.Zero) { RemoveProp(window, property); window = IntPtr.Zero; }
            if (held) { mutex.ReleaseMutex(); held = false; }
            if (mutex != null) { mutex.Dispose(); mutex = null; }
        }
    }
}
'@
}

function Enter-LauncherWindow {
    param([string]$Scope)
    try { [SeerAssistant.WindowLease]::Enter($Scope) }
    catch {
        if ($_.Exception.GetBaseException() -is [TimeoutException]) { throw '已有助手正在启动，请稍后再试。' }
        throw
    }
}

function Connect-LauncherWindow {
    param($Window, $Lease)
    $root=Split-Path -Parent $PSScriptRoot
    $tray=[pscustomobject]@{
        Ready=$false; Closed=$false; RestoreState='Normal'; Hook=$null; Handle=[IntPtr]::Zero
        Preference=(Join-Path $env:LOCALAPPDATA "SeerCodexAssistant\tray\$($Lease.TrayId).hidden")
    }
    $Lease | Add-Member -NotePropertyName Tray -NotePropertyValue $tray
    $taskbarExe=$null
    if($Window.ShowInTaskbar){
        try{
            $taskbarExe=Get-CodexTaskbarExecutable
            [void][Reflection.Assembly]::LoadFrom($taskbarExe)
        }catch{$taskbarExe=$null;Write-Warning ("助手任务栏图标设置失败。"+$_.Exception.Message)}
    }
    $restore={
        if($tray.Closed){return}
        # A hidden, minimized HWND keeps WS_MINIMIZE until WPF can restore it while visible.
        $target=$tray.RestoreState
        if(-not $Window.IsVisible){$Window.Show()}
        if($Window.WindowState -eq 'Minimized'){$Window.WindowState=$target}
        $null=$Window.Activate()
    }.GetNewClosure()
    $hide={
        if(-not $tray.Closed -and $tray.Ready -and $Window.WindowState -eq 'Minimized' -and $Window.IsVisible){
            $Window.Hide()
        }
    }.GetNewClosure()
    $Window.Add_StateChanged({
        if($Window.WindowState -ne 'Minimized'){$tray.RestoreState=$Window.WindowState;return}
        if($tray.Ready){$null=$Window.Dispatcher.BeginInvoke([Action]$hide)}
    }.GetNewClosure())
    $register={
        try{$tray.Ready=[SeerAssistant.Taskbar]::SetLauncherIcon($tray.Handle,$Lease.TrayId,$root,$true)}
        catch{$tray.Ready=$false;Write-Warning ("助手托盘图标设置失败。"+$_.Exception.Message)}
    }.GetNewClosure()
    $tray.Hook = [Windows.Interop.HwndSourceHook]{
        param($handle, $message, $wParam, $lParam, [ref]$handled)
        if ($message -eq $Lease.ActivationMessage) {
            & $restore
            $handled.Value = $true
        }elseif($taskbarExe -and $message -eq [SeerAssistant.Taskbar]::TaskbarCreated){
            & $register
            if(-not $tray.Ready -and -not $Window.IsVisible){& $restore}
        }elseif($tray.Ready -and $message -eq [SeerAssistant.Taskbar]::TrayMessage){
            $eventCode=$lParam.ToInt64() -band 0xffff
            if($eventCode -in 0x202,0x400,0x401){& $restore} # WM_LBUTTONUP / NIN_SELECT / NIN_KEYSELECT
            elseif($eventCode -eq 0x7b){ # WM_CONTEXTMENU
                $hidden=[IO.File]::Exists($tray.Preference)
                $choice=[SeerAssistant.Taskbar]::LauncherMenu($handle,$wParam,$Window.IsVisible,$hidden)
                switch($choice){
                    1 {if($Window.IsVisible){$Window.WindowState='Minimized'}else{& $restore}}
                    2 {
                        try{
                            if($hidden){[IO.File]::Delete($tray.Preference)}
                            else{
                                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($tray.Preference))
                                [IO.File]::WriteAllText($tray.Preference,'1')
                            }
                        }catch{
                            & $restore
                            $null=[Windows.MessageBox]::Show($Window,'无法保存托盘启动设置，请检查当前用户目录的写入权限。','雪花 Codex 助手')
                        }
                    }
                    3 {
                        $Window.Close()
                        if(-not $tray.Closed){& $restore} # A running launch can veto closing.
                    }
                }
            }
            $handled.Value = $true
        }
        return [IntPtr]::Zero
    }.GetNewClosure()
    $Window.Add_SourceInitialized({
        $handle = [Windows.Interop.WindowInteropHelper]::new($Window).Handle
        $tray.Handle=$handle
        if($taskbarExe){
            try{[SeerAssistant.Taskbar]::IdentifyAssistant($handle,$root)}
            catch{Write-Warning ("助手任务栏分组设置失败。"+$_.Exception.Message)}
            & $register
        }
        $source = [Windows.Interop.HwndSource]::FromHwnd($handle)
        $source.AddHook($tray.Hook)
        $Lease.Bind($handle)
    }.GetNewClosure())
    $Window.Add_Closed({
        $tray.Closed=$true
        if($tray.Ready){$null=[SeerAssistant.Taskbar]::SetLauncherIcon($tray.Handle,$Lease.TrayId,$root,$false)}
        $tray.Ready=$false
        $tray.Hook=$null
    }.GetNewClosure())
}

function Show-LauncherWindow {
    param($Window,$Lease,[switch]$StartMinimized,[switch]$StartOnLaunch)
    # Hide ends ShowDialog's modal loop. Only a successful Close should release the lease.
    $frame=[Windows.Threading.DispatcherFrame]::new()
    $Window.Add_Closed({$frame.Continue=$false}.GetNewClosure())
    $null=[Windows.Interop.WindowInteropHelper]::new($Window).EnsureHandle()
    $hidden=$Lease.Tray.Ready -and -not $StartOnLaunch -and ($StartMinimized -or [IO.File]::Exists($Lease.Tray.Preference))
    if($hidden){$Window.WindowState='Minimized'}else{$Window.Show()}
    [Windows.Threading.Dispatcher]::PushFrame($frame)
}
