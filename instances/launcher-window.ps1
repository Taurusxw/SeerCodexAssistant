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

        WindowLease(string scope) {
            string user;
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent()) { user = identity.User.Value; }
            string key;
            using (SHA256 hash = SHA256.Create()) {
                key = BitConverter.ToString(hash.ComputeHash(Encoding.UTF8.GetBytes(user + "|" + scope.ToLowerInvariant()))).Replace("-", "");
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
    $Window.Add_SourceInitialized({
        $handle = (New-Object Windows.Interop.WindowInteropHelper($Window)).Handle
        $source = [Windows.Interop.HwndSource]::FromHwnd($handle)
        $hook = [Windows.Interop.HwndSourceHook]{
            param($handle, $message, $wParam, $lParam, [ref]$handled)
            if ($message -eq $Lease.ActivationMessage) {
                if ($Window.WindowState -eq 'Minimized') { $Window.WindowState = 'Normal' }
                $Window.Show()
                $null = $Window.Activate()
                $handled.Value = $true
            }
            return [IntPtr]::Zero
        }.GetNewClosure()
        $source.AddHook($hook)
        $Lease.Bind($handle)
    }.GetNewClosure())
}
