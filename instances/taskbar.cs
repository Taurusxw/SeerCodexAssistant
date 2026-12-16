using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace SeerAssistant {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    struct IconData {
        public uint Size; public IntPtr Window; public uint Id, Flags, Callback; public IntPtr Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string Tip;
        public uint State, StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=256)] public string Info;
        public uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=64)] public string InfoTitle;
        public uint InfoFlags; public Guid Guid; public IntPtr BalloonIcon;
    }

    public static class Taskbar {
        public const string AssistantId = "Seer.CodexAssistant";
        static readonly Guid AppModel = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");

        [StructLayout(LayoutKind.Sequential)] struct Key { public Guid Format; public uint Id; }
        [StructLayout(LayoutKind.Sequential)] struct Variant {
            public ushort Type, Reserved1, Reserved2, Reserved3;
            public IntPtr Value, Extra;
        }
        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore {
            void GetCount(out uint count);
            void GetAt(uint index, out Key key);
            void GetValue(ref Key key, out Variant value);
            void SetValue(ref Key key, ref Variant value);
            void Commit();
        }
        [DllImport("shell32.dll", PreserveSig=false)]
        static extern void SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, out IPropertyStore store);

        static void SetText(IPropertyStore store, uint id, string text) {
            Key key = new Key { Format = AppModel, Id = id };
            Variant value = new Variant { Type = 31, Value = Marshal.StringToCoTaskMemUni(text) };
            try { store.SetValue(ref key, ref value); }
            finally { Marshal.FreeCoTaskMem(value.Value); }
        }

        static string Command(string root, string script, string arguments) {
            string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            return "\"" + powershell + "\" -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" +
                Path.Combine(root, script) + "\"" + arguments;
        }

        static void Identify(IntPtr hwnd, string id, string name, string icon, string command) {
            Guid iid = typeof(IPropertyStore).GUID;
            IPropertyStore store;
            SHGetPropertyStoreForWindow(hwnd, ref iid, out store);
            try {
                // Explorer reads the relaunch properties when the final ID changes.
                SetText(store, 2, command);
                SetText(store, 3, icon + ",0");
                SetText(store, 4, name);
                SetText(store, 5, id);
                store.Commit();
            } finally { Marshal.ReleaseComObject(store); }
        }

        public static void IdentifyAssistant(IntPtr hwnd, string root) {
            Identify(hwnd, AssistantId, "雪花Codex助手", Path.Combine(root, @"ui\assistant.ico"),
                     Command(root, "desktop-start.ps1", ""));
        }

        [StructLayout(LayoutKind.Sequential)] struct Identifier { public uint Size; public IntPtr Window; public uint Id; public Guid Guid; }
        [DllImport("shell32.dll", CharSet=CharSet.Unicode)] internal static extern bool Shell_NotifyIcon(uint action, ref IconData data);
        [DllImport("shell32.dll")] static extern int Shell_NotifyIconGetRect(ref Identifier id, out System.Drawing.Rectangle rect);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern uint RegisterWindowMessage(string message);
        [DllImport("user32.dll")] static extern IntPtr CreatePopupMenu();
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool AppendMenu(IntPtr menu, uint flags, UIntPtr item, string text);
        [DllImport("user32.dll")] static extern bool DestroyMenu(IntPtr menu);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
        [DllImport("user32.dll")] static extern uint TrackPopupMenuEx(IntPtr menu, uint flags, int x, int y, IntPtr owner, IntPtr reserved);
        [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
        public static readonly uint TaskbarCreated = RegisterWindowMessage("TaskbarCreated");
        public static readonly uint TrayMessage = RegisterWindowMessage("Seer.CodexAssistant.Tray");

        public static bool Registered(Guid guid) {
            var key = new Identifier { Size = (uint)Marshal.SizeOf(typeof(Identifier)), Guid = guid };
            System.Drawing.Rectangle rect;
            return Shell_NotifyIconGetRect(ref key, out rect) >= 0;
        }

        // The launcher owns this notification, independently of the two Electron profiles.
        public static bool SetLauncherIcon(IntPtr window, Guid guid, string root, bool visible) {
            const uint add = 0, modify = 1, delete = 2, setVersion = 4;
            const uint message = 1, icon = 2, tip = 4, useGuid = 32, showTip = 128;
            var data = new IconData { Size = (uint)Marshal.SizeOf(typeof(IconData)), Window = window,
                Id = 1, Flags = useGuid, Guid = guid };
            if (!visible) return Shell_NotifyIcon(delete, ref data);
            data.Icon = LoadImage(IntPtr.Zero, Path.Combine(root, @"ui\assistant.ico"), 1, GetSystemMetrics(49), GetSystemMetrics(50), 16);
            if (data.Icon == IntPtr.Zero) return false;
            try {
                data.Flags |= message | icon | tip | showTip;
                data.Tip = "雪花 Codex 助手";
                data.Callback = TrayMessage;
                if (!Shell_NotifyIcon(add, ref data) && !Shell_NotifyIcon(modify, ref data)) return false;
                data.Version = 4;
                if (Shell_NotifyIcon(setVersion, ref data)) return true;
                Shell_NotifyIcon(delete, ref data);
                return false;
            } finally { DestroyIcon(data.Icon); }
        }

        public static uint LauncherMenu(IntPtr window, IntPtr anchor, bool visible, bool startHidden) {
            IntPtr menu = CreatePopupMenu();
            if (menu == IntPtr.Zero) return 0;
            try {
                AppendMenu(menu, 0, (UIntPtr)1, visible ? "收起到托盘" : "打开雪花 Codex 助手");
                AppendMenu(menu, startHidden ? 8u : 0u, (UIntPtr)2, "启动时仅显示托盘图标");
                AppendMenu(menu, 0x800, UIntPtr.Zero, null);
                AppendMenu(menu, 0, (UIntPtr)3, "退出助手");
                // NOTIFYICON_VERSION_4 supplies signed screen coordinates for mouse and keyboard.
                long point = anchor.ToInt64();
                SetForegroundWindow(window);
                return TrackPopupMenuEx(menu, 0x100 | 2, (short)point, (short)(point >> 16), window, IntPtr.Zero);
            } finally {
                DestroyMenu(menu);
                PostMessage(window, 0, IntPtr.Zero, IntPtr.Zero);
            }
        }

        delegate bool EnumCallback(IntPtr hwnd, IntPtr data);
        delegate void EventCallback(IntPtr hook, uint kind, IntPtr hwnd, int objectId, int child, uint thread, uint time);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumCallback callback, IntPtr data);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr hwnd, uint command);
        [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr hwnd, StringBuilder name, int max);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr hwnd, StringBuilder title, int max);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern IntPtr LoadImage(IntPtr app, string path, uint type, int width, int height, uint flags);
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr icon);
        [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint msg, IntPtr arg, IntPtr value, uint flags, uint timeout, out IntPtr result);
        [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")] static extern IntPtr SetCaption(IntPtr hwnd, uint msg, IntPtr arg, string text, uint flags, uint timeout, out IntPtr result);
        [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint first, uint last, IntPtr module, EventCallback callback, uint process, uint thread, uint flags);
        [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr hook);
        [DllImport("user32.dll")] static extern bool PostThreadMessage(uint thread, uint message, IntPtr arg, IntPtr data);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] static extern int GetPackageFamilyName(IntPtr process, ref uint length, StringBuilder family);

        static int Watch(Process owner, string root, string name) {
            uint pid = (uint)owner.Id;
            string profile = name.ToLowerInvariant();
            string icon = Path.Combine(root, "ui", profile + ".ico");
            string command = Command(root, "start-codex1.ps1", " -Start -ProfileDir \"" +
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "." + profile) + "\"");
            var known = new HashSet<IntPtr>();
            IntPtr small = LoadImage(IntPtr.Zero, icon, 1, GetSystemMetrics(49), GetSystemMetrics(50), 16);
            IntPtr large = LoadImage(IntPtr.Zero, icon, 1, GetSystemMetrics(11), GetSystemMetrics(12), 16);
            var tray = new ProfileTray(name, large);
            Action<IntPtr> update = delegate(IntPtr hwnd) {
                uint actualPid;
                GetWindowThreadProcessId(hwnd, out actualPid);
                if (actualPid != pid || GetAncestor(hwnd, 2) != hwnd) return;
                var text = new StringBuilder(80);
                GetClassName(hwnd, text, text.Capacity);
                string windowClass = text.ToString();
                if (windowClass == "OwlElectron_NotifyIconHostWindow" || windowClass == "Electron_NotifyIconHostWindow") {
                    tray.Attach(hwnd);
                    return;
                }
                if (windowClass != "Chrome_WidgetWin_1" || !IsWindowVisible(hwnd) || GetWindow(hwnd, 4) != IntPtr.Zero) return;
                IntPtr result;
                if (!known.Contains(hwnd)) {
                    try { Identify(hwnd, AssistantId + "." + name, name, icon, command); }
                    catch (COMException) { return; } // The window can close during enumeration.
                    if (large != IntPtr.Zero) SendMessageTimeout(hwnd, 0x80, new IntPtr(1), large, 2, 200, out result);
                    if (small != IntPtr.Zero) SendMessageTimeout(hwnd, 0x80, IntPtr.Zero, small, 2, 200, out result);
                    known.Add(hwnd);
                }
                text.Clear();
                GetWindowText(hwnd, text, text.Capacity);
                string caption = text.ToString();
                if (caption != name && (caption == "ChatGPT" || caption == "Codex"))
                    SetCaption(hwnd, 0x0c, IntPtr.Zero, name, 2, 200, out result);
            };
            EventCallback events = delegate(IntPtr h, uint kind, IntPtr hwnd, int obj, int child, uint tid, uint time) {
                if (hwnd == IntPtr.Zero || obj != 0 || child != 0) return;
                if (kind == 0x8001) {
                    known.Remove(hwnd);
                    if (hwnd == tray.Host) tray.Detach();
                } else if (kind == 0x8000 || kind == 0x8002 || kind == 0x800c) update(hwnd);
            };
            // OUTOFCONTEXT. Events are delivered on this thread for this desktop PID only.
            IntPtr hook = SetWinEventHook(0x8000, 0x800c, IntPtr.Zero, events, pid, 0, 0);
            try {
                if (hook == IntPtr.Zero) return 2;
                uint threadId = GetCurrentThreadId();
                using (var context = new ApplicationContext()) {
                    Application.DoEvents(); // Create the message queue before subscribing to exit.
                    owner.Exited += delegate { PostThreadMessage(threadId, 0x12, IntPtr.Zero, IntPtr.Zero); };
                    owner.EnableRaisingEvents = true;
                    EnumWindows(delegate(IntPtr hwnd, IntPtr unused) { update(hwnd); return true; }, IntPtr.Zero);
                    if (!owner.HasExited) Application.Run(context);
                }
                return 0;
            } finally {
                if (hook != IntPtr.Zero) UnhookWinEvent(hook);
                GC.KeepAlive(events);
                tray.Dispose();
                if (large != IntPtr.Zero) DestroyIcon(large);
                if (small != IntPtr.Zero) DestroyIcon(small);
            }
        }

        [STAThread]
        public static int Main(string[] args) {
            int id;
            long ticks;
            if ((args.Length != 4 && args.Length != 3) || !Int32.TryParse(args[0], out id) ||
                !Int64.TryParse(args[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out ticks)) return 1;
            string name = args.Length == 3 ? "Codex1" : args[3];
            if (name != "Codex" && name != "Codex1") return 1;
            try {
                using (Process owner = Process.GetProcessById(id)) {
                    var family = new StringBuilder(128);
                    uint length = (uint)family.Capacity;
                    if (owner.StartTime.ToUniversalTime().Ticks != ticks || owner.SessionId != Process.GetCurrentProcess().SessionId ||
                        !owner.ProcessName.Equals("ChatGPT", StringComparison.OrdinalIgnoreCase) ||
                        GetPackageFamilyName(owner.Handle, ref length, family) != 0 ||
                        family.ToString() != "OpenAI.Codex_2p2nqsd0c76g0") return 1;
                    bool created;
                    using (var mutex = new Mutex(false, @"Local\Seer.CodexAssistant.Taskbar." + id, out created)) {
                        if (!created) return 0;
                        return Watch(owner, args[2], name);
                    }
                }
            } catch (ArgumentException) { return 1; }
              catch (InvalidOperationException) { return 1; }
              catch (System.ComponentModel.Win32Exception) { return 1; }
        }
    }

    // Each profile has its own Electron host, but the packaged app uses one tray GUID for both.
    // Register with the original host so opening a window and the native right-click menu
    // still execute in the matching profile, including when its window is hidden.
    sealed class ProfileTray : NativeWindow, IDisposable {
        static readonly Guid Stock = new Guid("e5768d8b-6936-4f45-b1ad-4c5fb414cb35");
        static readonly Guid Standard = new Guid("398cb4a0-91df-4037-a2d5-9aad2721cdb7");
        static readonly Guid Independent = new Guid("c0f81259-a12a-49bc-ad9d-d7818a8e3138");
        // Electron NotifyIconHost uses WM_APP+1 and kBaseIconId (2) plus its first index (1).
        const uint ElectronIconId = 3, ElectronCallback = 0x8001;
        const uint Add = 0, Modify = 1, Delete = 2;
        const uint MessageFlag = 1, IconFlag = 2, TipFlag = 4, StateFlag = 8, GuidFlag = 32;
        const uint Hidden = 1;
        readonly Guid id, otherId;
        readonly string label;
        readonly IntPtr image;
        readonly System.Windows.Forms.Timer retry = new System.Windows.Forms.Timer();
        int attempts;
        public IntPtr Host { get; private set; }

        public ProfileTray(string name, IntPtr image) {
            label = name;
            this.image = image;
            id = name == "Codex" ? Standard : Independent;
            otherId = id == Standard ? Independent : Standard;
            CreateHandle(new CreateParams { ExStyle = 0x80 }); // Hidden top-level recipient of TaskbarCreated.
            retry.Interval = 600;
            retry.Tick += delegate { if (RefreshIcon() || --attempts == 0) retry.Stop(); };
        }

        IconData Data(Guid guid) {
            return new IconData { Size = (uint)Marshal.SizeOf(typeof(IconData)), Window = Host,
                Id = ElectronIconId, Flags = GuidFlag, Guid = guid };
        }
        bool SetStockHidden(bool hide) {
            IconData data = Data(Stock);
            data.Flags |= StateFlag;
            data.StateMask = Hidden;
            data.State = hide ? Hidden : 0;
            return Taskbar.Shell_NotifyIcon(Modify, ref data);
        }
        bool RefreshIcon() {
            if (Host == IntPtr.Zero || image == IntPtr.Zero) return false;
            // A different tray implementation should keep its own registered icons.
            if (!Taskbar.Registered(Stock) && !Taskbar.Registered(id) && !Taskbar.Registered(otherId)) return false;
            IconData data = Data(id);
            data.Flags |= MessageFlag | IconFlag | TipFlag;
            data.Callback = ElectronCallback;
            data.Icon = image;
            data.Tip = label;
            if (!Taskbar.Shell_NotifyIcon(Modify, ref data) && !Taskbar.Shell_NotifyIcon(Add, ref data)) return false;
            return SetStockHidden(true);
        }
        void Schedule() {
            if (Host == IntPtr.Zero) return;
            attempts = 8;
            retry.Start();
        }
        public void Attach(IntPtr host) {
            if (Host == host || image == IntPtr.Zero) return;
            Detach();
            Host = host;
            RefreshIcon();
            Schedule(); // Electron can finish registering its shared icon just after the host is created.
        }
        protected override void WndProc(ref Message message) {
            if (message.Msg == Taskbar.TaskbarCreated) Schedule();
            base.WndProc(ref message);
        }
        public void Detach() {
            retry.Stop();
            if (Host == IntPtr.Zero) return;
            IconData data = Data(id);
            Taskbar.Shell_NotifyIcon(Delete, ref data);
            if (!Taskbar.Registered(otherId)) SetStockHidden(false);
            Host = IntPtr.Zero;
        }
        public void Dispose() {
            Detach();
            retry.Dispose();
            DestroyHandle();
        }
    }
}
