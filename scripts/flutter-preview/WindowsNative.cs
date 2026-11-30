using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public sealed class PreviewJob : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimits
    {
        public long perProcessTime, perJobTime;
        public uint flags;
        public UIntPtr minWorkingSet, maxWorkingSet;
        public uint activeProcessLimit;
        public UIntPtr affinity;
        public uint priority, scheduling;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimits
    {
        public BasicLimits basic;
        public ulong readOps, writeOps, otherOps, reads, writes, others;
        public UIntPtr processMemory, jobMemory, peakProcessMemory, peakJobMemory;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct StartupInfo
    {
        public int size;
        public IntPtr reserved, desktop, title;
        public uint x, y, xSize, ySize, xChars, yChars, color, flags;
        public short show, reservedSize;
        public IntPtr reservedPointer, input, output, error;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ProcessInfo
    {
        public IntPtr process, thread;
        public int pid, threadId;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateJobObject(IntPtr attributes, IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits info, int length);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool QueryInformationJobObject(IntPtr job, int kind, IntPtr info, int length, out int returned);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcess(string application, StringBuilder commandLine,
        IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles,
        uint flags, IntPtr environment, string directory, ref StartupInfo startup, out ProcessInfo process);

    IntPtr handle;
    public int RootId { get; private set; }

    static Win32Exception Error(string action)
    {
        int code = Marshal.GetLastWin32Error();
        return new Win32Exception(code, action + " (Win32 " + code + ")");
    }

    public PreviewJob(string exe, string directory)
    {
        handle = CreateJobObject(IntPtr.Zero, IntPtr.Zero);
        if (handle == IntPtr.Zero) throw Error("CreateJobObject");
        try
        {
            var limits = new ExtendedLimits();
            limits.basic.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(handle, 9, ref limits, Marshal.SizeOf<ExtendedLimits>()))
                throw Error("SetInformationJobObject");
            var start = new StartupInfo { size = Marshal.SizeOf<StartupInfo>() };
            ProcessInfo process;
            var command = new StringBuilder("\"" + exe + "\"");
            if (!CreateProcess(exe, command, IntPtr.Zero, IntPtr.Zero, false,
                    4, IntPtr.Zero, directory, ref start, out process))
                throw Error("CreateProcess(CREATE_SUSPENDED)");
            try
            {
                if (!AssignProcessToJobObject(handle, process.process)) throw Error("AssignProcessToJobObject");
                if (ResumeThread(process.thread) == uint.MaxValue) throw Error("ResumeThread");
                RootId = process.pid;
            }
            catch
            {
                TerminateProcess(process.process, 1);
                throw;
            }
            finally
            {
                CloseHandle(process.thread);
                CloseHandle(process.process);
            }
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    public int[] ProcessIds()
    {
        // Two DWORD counts followed by ULONG_PTR process IDs.
        for (int capacity = 32; capacity <= 1024; capacity *= 2)
        {
            int length = 8 + IntPtr.Size * capacity;
            IntPtr info = Marshal.AllocHGlobal(length);
            try
            {
                int returned;
                if (!QueryInformationJobObject(handle, 3, info, length, out returned))
                {
                    if (Marshal.GetLastWin32Error() == 234) continue; // ERROR_MORE_DATA
                    throw Error("QueryInformationJobObject");
                }
                int count = Marshal.ReadInt32(info, 4);
                if (count != Marshal.ReadInt32(info)) continue;
                var ids = new int[count];
                for (int i = 0; i < count; i++)
                    ids[i] = checked((int)Marshal.ReadIntPtr(info, 8 + i * IntPtr.Size).ToInt64());
                return ids;
            }
            finally { Marshal.FreeHGlobal(info); }
        }
        throw new InvalidOperationException("Unexpected job process count");
    }

    public void Terminate()
    {
        if (!TerminateJobObject(handle, 1)) throw Error("TerminateJobObject");
    }

    public void Dispose()
    {
        if (handle == IntPtr.Zero) return;
        CloseHandle(handle);
        handle = IntPtr.Zero;
    }
}

public static class PreviewWindow
{
    [StructLayout(LayoutKind.Sequential)]
    public struct Rect
    {
        public int Left, Top, Right, Bottom;
        public int Width => Right - Left;
        public int Height => Bottom - Top;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Point { public int x, y; }

    delegate bool EnumProc(IntPtr hwnd, IntPtr unused);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr unused);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out int pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hwnd);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hwnd, int attribute, out int value, int size);
    [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint msg, IntPtr wParam,
        IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr hwnd, ref Point position);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hwnd, IntPtr insertAfter,
        int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int command);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int length);
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);

    public static string Title(IntPtr hwnd)
    {
        var text = new StringBuilder(256);
        GetWindowText(hwnd, text, text.Capacity);
        return text.ToString();
    }

    public static int Dpi(IntPtr hwnd) => checked((int)GetDpiForWindow(hwnd));

    // At the benchmark's 960-DIP width the sidebar's second row is centered at
    // (80, 162) from the client origin. Verify the native hit before clicking.
    public static bool OpenNodes(IntPtr hwnd) => ClickClient(hwnd, 80, 162);

    public static bool RequestExit(IntPtr hwnd)
    {
        if (GetForegroundWindow() != hwnd) return false;
        keybd_event(0x11, 0, 0, UIntPtr.Zero);
        keybd_event(0x51, 0, 0, UIntPtr.Zero);
        keybd_event(0x51, 0, 2, UIntPtr.Zero);
        keybd_event(0x11, 0, 2, UIntPtr.Zero);
        return true;
    }

    public static bool ClickClient(IntPtr hwnd, int xDip, int yDip)
    {
        if (GetForegroundWindow() != hwnd) return false;
        var previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try
        {
            var area = ClientBounds(hwnd);
            double scale = Dpi(hwnd) / 96.0;
            var target = new Point
            {
                x = area.Left + (int)Math.Round(xDip * scale),
                y = area.Top + (int)Math.Round(yDip * scale),
            };
            if (target.x < area.Left || target.x >= area.Right || target.y < area.Top || target.y >= area.Bottom ||
                GetAncestor(WindowFromPoint(target), 2) != hwnd ||
                !SetCursorPos(target.x, target.y)) return false;
            mouse_event(2, 0, 0, 0, UIntPtr.Zero);
            mouse_event(4, 0, 0, 0, UIntPtr.Zero);
            return true;
        }
        finally { if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous); }
    }

    public static IntPtr Find(int pid)
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows((hwnd, unused) =>
        {
            int owner, cloaked;
            GetWindowThreadProcessId(hwnd, out owner);
            if (owner != pid || !IsWindowVisible(hwnd) || IsIconic(hwnd)) return true;
            if (DwmGetWindowAttribute(hwnd, 14, out cloaked, 4) == 0 && cloaked != 0) return true;
            Rect rect;
            if (!GetClientRect(hwnd, out rect) || rect.Width < 320 || rect.Height < 240) return true;
            IntPtr result;
            if (SendMessageTimeout(hwnd, 0, IntPtr.Zero, IntPtr.Zero, 2, 500, out result) == IntPtr.Zero)
                return true;
            found = hwnd;
            return false;
        }, IntPtr.Zero);
        return found;
    }

    public static Rect ClientBounds(IntPtr hwnd)
    {
        var previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try
        {
            Rect bounds;
            var origin = new Point();
            if (!GetClientRect(hwnd, out bounds) || !ClientToScreen(hwnd, ref origin))
                throw new InvalidOperationException("Cannot read client rectangle");
            bounds.Right += origin.x;
            bounds.Left = origin.x;
            bounds.Bottom += origin.y;
            bounds.Top = origin.y;
            return bounds;
        }
        finally { if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous); }
    }

    public static bool Resize(IntPtr hwnd, int width, int height)
    {
        var previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try
        {
            Rect client, outer;
            if (!GetClientRect(hwnd, out client) || !GetWindowRect(hwnd, out outer)) return false;
            return SetWindowPos(hwnd, new IntPtr(-1), 2, 2,
                width + outer.Width - client.Width, height + outer.Height - client.Height, 0);
        }
        finally { if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous); }
    }
}
