using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Windowing;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Windows.Foundation;
using Windows.UI.ViewManagement;

namespace MeowFilm.Capabilities;

internal sealed class MusicDesktopLyricsUnlockWindow : Window
{
    private readonly NativeWin32.SubclassProc hook;
    private readonly NativeBorderlessChildHost childHost;
    private bool subclassed, cleanedUp;
    internal nint Handle { get; }
    internal MusicDesktopLyricsUnlockWindow(MusicDesktopLyricsWindow lyrics)
    {
        Title = "解锁桌面歌词";
        var button = new Button { Content = new FontIcon { Glyph = "\uE785", FontSize = 15 }, Width = 32, Height = 32,
            Padding = new Thickness(0), CornerRadius = new CornerRadius(5), Background = DesktopVisual.Brush("#D2212121"),
            Foreground = DesktopVisual.Brush("#F5F5F5"), RequestedTheme = ElementTheme.Dark,
            BorderThickness = new Thickness(0) };
        button.Resources["ButtonBackgroundPointerOver"] = DesktopVisual.Brush("#E6383838");
        button.Resources["ButtonBackgroundPressed"] = DesktopVisual.Brush("#F24A4A4A");
        button.Resources["ButtonForegroundPointerOver"] = DesktopVisual.Brush("#F5F5F5");
        button.Resources["ButtonForegroundPressed"] = DesktopVisual.Brush("#F5F5F5");
        button.Resources["ButtonBorderBrushPointerOver"] = DesktopVisual.TransparentBrush;
        button.Resources["ButtonBorderBrushPressed"] = DesktopVisual.TransparentBrush;
        AutomationProperties.SetName(button, Title); button.Click += (_, _) => lyrics.UnlockLyrics(); button.PointerExited += (_, _) => lyrics.ObserveLockedPointer(); Content = button;
        Handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        childHost = new NativeBorderlessChildHost(Handle);
        hook = (hwnd, message, wParam, lParam, _, _) =>
        {
            if (message == 0x0021) return 3;
            if (message == 0x0083 && wParam != 0) return 0;
            if (message == 0x0024 && lParam != 0) { var info = Marshal.PtrToStructure<UnlockMinMaxInfo>(lParam); info.MinTrackSize.X = info.MinTrackSize.Y = 1; Marshal.StructureToPtr(info, lParam, false); return 0; }
            if (message == 0x0014) return NativeBorderlessChildHost.EraseBackgroundBlack(hwnd, (nint)wParam);
            if (message == 0x031E) NativeBorderlessChildHost.EnableTransparentClientGlass(hwnd);
            return NativeWin32.DefSubclassProc(hwnd, message, wParam, lParam);
        };
        try
        {
            if (AppWindow.Presenter is OverlappedPresenter presenter)
            { presenter.SetBorderAndTitleBar(false, false); presenter.IsResizable = false; presenter.IsAlwaysOnTop = true; }
            AppWindow.IsShownInSwitchers = false;
            if (!NativeWin32.SetWindowSubclass(Handle, hook, 1, 0)) throw new Win32Exception();
            subclassed = true;
            double dpi = NativeWin32.GetDpiForWindow(Handle) / 96d; AppWindow.Resize(new((int)Math.Round(32 * dpi), (int)Math.Round(32 * dpi)));
            NativeBorderlessChildHost.DisableDwmNonClientFrame(Handle);
            SystemBackdrop = new LyricsTransparentBackdrop();
            NativeBorderlessChildHost.EnableTransparentClientGlass(Handle);
            MusicDesktopLyricsNative.SetInputStyle(Handle, false);
            childHost.RefreshChildren();
        }
        catch (Exception error) { DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics.unlock", "window_setup_failed", error: error); Cleanup(); Close(); throw; }
        Closed += (_, _) => Cleanup();
    }
    private void Cleanup()
    {
        if (cleanedUp) return;
        cleanedUp = true;
        childHost.Dispose();
        if (subclassed) { NativeWin32.RemoveWindowSubclass(Handle, hook, 1); subclassed = false; }
    }
    [StructLayout(LayoutKind.Sequential)] private struct UnlockMinMaxInfo { internal NativeWin32.NativePoint Reserved, MaxSize, MaxPosition, MinTrackSize, MaxTrackSize; }
    internal void Show() { AppWindow.Show(false); childHost.RefreshChildren(); }
    internal void Hide() => AppWindow.Hide();
    internal void ApplyHighContrast(bool enabled)
    {
        var button = (Button)Content;
        DesktopTheme.SetIsHighContrast(button, enabled);
        button.Background = enabled ? SystemAppearance.GetElementBrush(UIElementType.Window) : DesktopVisual.Brush("#D2212121");
        button.Foreground = enabled ? SystemAppearance.GetElementBrush(UIElementType.WindowText) : DesktopVisual.Brush("#F5F5F5");
        button.Resources["ButtonBackgroundPointerOver"] = enabled ? SystemAppearance.GetElementBrush(UIElementType.Highlight) : DesktopVisual.Brush("#E6383838");
        button.Resources["ButtonBackgroundPressed"] = enabled ? SystemAppearance.GetElementBrush(UIElementType.Highlight) : DesktopVisual.Brush("#F24A4A4A");
        button.Resources["ButtonForegroundPointerOver"] = enabled ? SystemAppearance.GetElementBrush(UIElementType.HighlightText) : DesktopVisual.Brush("#F5F5F5");
        button.Resources["ButtonForegroundPressed"] = enabled ? SystemAppearance.GetElementBrush(UIElementType.HighlightText) : DesktopVisual.Brush("#F5F5F5");
        button.Resources["ButtonBorderBrushPointerOver"] = enabled ? SystemAppearance.GetElementBrush(UIElementType.Highlight) : DesktopVisual.TransparentBrush;
        button.Resources["ButtonBorderBrushPressed"] = enabled ? SystemAppearance.GetElementBrush(UIElementType.Highlight) : DesktopVisual.TransparentBrush;
    }
}

internal static class MusicDesktopLyricsNative
{
    [StructLayout(LayoutKind.Sequential)] private struct RawInputDevice { internal ushort UsagePage, Usage; internal uint Flags; internal nint Target; }
    [DllImport("user32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool RegisterRawInputDevices([In] RawInputDevice[] devices, uint count, uint size);
    internal static void SetLockedMouseInputSink(nint handle, bool enabled)
    {
        var device = new RawInputDevice { UsagePage = 0x01, Usage = 0x02, Flags = enabled ? 0x00000100u : 0x00000001u, Target = enabled ? handle : 0 };
        if (!RegisterRawInputDevices([device], 1, (uint)Marshal.SizeOf<RawInputDevice>())) throw new Win32Exception();
    }
    internal readonly record struct Monitor(string Device, int Left, int Top, int Right, int Bottom,
        int WorkLeft, int WorkTop, int WorkRight, int WorkBottom, bool Primary, nint Handle);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct MonitorInfo
    {
        internal int Size;
        internal int Left, Top, Right, Bottom;
        internal int WorkLeft, WorkTop, WorkRight, WorkBottom;
        internal uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] internal string Device;
    }

    private delegate bool MonitorCallback(nint monitor, nint dc, nint bounds, nint data);

    internal static Monitor[] Monitors()
    {
        var monitors = new List<Monitor>();
        int enumerationError = 0;
        MonitorCallback callback = (handle, _, _, _) =>
        {
            var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
            if (!GetMonitorInfo(handle, ref info))
            {
                enumerationError = Marshal.GetLastWin32Error();
                return false;
            }
            monitors.Add(new(info.Device, info.Left, info.Top, info.Right, info.Bottom,
                info.WorkLeft, info.WorkTop, info.WorkRight, info.WorkBottom, (info.Flags & 1) != 0, handle));
            return true;
        };
        if (!EnumDisplayMonitors(0, 0, callback, 0))
            throw new Win32Exception(enumerationError != 0 ? enumerationError : Marshal.GetLastWin32Error());
        GC.KeepAlive(callback);
        return monitors.ToArray();
    }

    internal static Monitor MonitorForWindow(nint handle)
    {
        nint monitor = MonitorFromWindow(handle, 2);
        var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        if (monitor == 0 || !GetMonitorInfo(monitor, ref info)) throw new Win32Exception();
        return new(info.Device, info.Left, info.Top, info.Right, info.Bottom,
            info.WorkLeft, info.WorkTop, info.WorkRight, info.WorkBottom, (info.Flags & 1) != 0, monitor);
    }

    internal static void BringToTop(nint handle)
    {
        if (!NativeWin32.SetWindowPos(handle, -1, 0, 0, 0, 0, 0x0213)) // HWND_TOPMOST, NOACTIVATE | NOOWNERZORDER | NOMOVE | NOSIZE
            throw new Win32Exception();
    }

    internal static void SetResizableStyle(nint handle, bool resizable)
    {
        Marshal.SetLastPInvokeError(0);
        nint style = NativeWin32.GetWindowLongPtr(handle, -16);
        if (style == 0 && Marshal.GetLastPInvokeError() != 0) throw new Win32Exception();
        const nint thickFrame = 0x00040000;
        nint next = resizable ? style | thickFrame : style & ~thickFrame;
        if (next == style) return;
        Marshal.SetLastPInvokeError(0);
        if (NativeWin32.SetWindowLongPtr(handle, -16, next) == 0 && Marshal.GetLastPInvokeError() != 0)
            throw new Win32Exception();
        if (!NativeWin32.SetWindowPos(handle, 0, 0, 0, 0, 0, 0x0037)) // SWP_FRAMECHANGED | NOACTIVATE | NOZORDER | NOSIZE | NOMOVE
            throw new Win32Exception();
    }

    internal static nint ResizeHitTest(nint handle, nint lParam)
    {
        if (!NativeWin32.GetWindowRect(handle, out var rect)) throw new Win32Exception();
        uint dpi = NativeWin32.GetDpiForWindow(handle);
        int edge = (int)Math.Ceiling(8d * dpi / 96d);
        long packed = lParam.ToInt64();
        int x = unchecked((short)(packed & 0xffff));
        int y = unchecked((short)((packed >> 16) & 0xffff));
        if (x < rect.Left || x >= rect.Right || y < rect.Top || y >= rect.Bottom) return 0;
        bool left = x < rect.Left + edge, right = x >= rect.Right - edge;
        bool top = y < rect.Top + edge, bottom = y >= rect.Bottom - edge;
        if (top && left) return 13;     // HTTOPLEFT
        if (top && right) return 14;    // HTTOPRIGHT
        if (bottom && left) return 16;  // HTBOTTOMLEFT
        if (bottom && right) return 17; // HTBOTTOMRIGHT
        if (left) return 10;            // HTLEFT
        if (right) return 11;           // HTRIGHT
        if (top) return 12;             // HTTOP
        if (bottom) return 15;          // HTBOTTOM
        return 0;
    }

    internal static void SetInputStyle(nint handle, bool clickThrough)
    {
        Marshal.SetLastPInvokeError(0);
        nint style = NativeWin32.GetWindowLongPtr(handle, -20);
        if (style == 0 && Marshal.GetLastPInvokeError() != 0) throw new Win32Exception();
        style |= (nint)0x08000080; // WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW
        // WS_EX_TRANSPARENT skips a layered HWND for cross-thread/process
        // hit testing; NOACTIVATE alone only prevents focus activation.
        const nint clickThroughFlags = 0x20 | 0x00080000; // WS_EX_TRANSPARENT | WS_EX_LAYERED
        style = clickThrough ? style | clickThroughFlags : style & ~clickThroughFlags;
        Marshal.SetLastPInvokeError(0);
        if (NativeWin32.SetWindowLongPtr(handle, -20, style) == 0 && Marshal.GetLastPInvokeError() != 0)
            throw new Win32Exception();
        if (clickThrough && !SetLayeredWindowAttributes(handle, 0, 255, 2))
            throw new Win32Exception();
    }

    internal static void Place(nint handle, Point start, Point end)
    {
        if (!NativeWin32.SetWindowPos(handle, -1, (int)Math.Round(start.X), (int)Math.Round(start.Y),
                (int)Math.Round(end.X - start.X), (int)Math.Round(end.Y - start.Y),
                0x0010 | 0x0200)) // SWP_NOACTIVATE | SWP_NOOWNERZORDER, HWND_TOPMOST
            throw new Win32Exception();
    }

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetLayeredWindowAttributes(nint window, uint key, byte alpha, uint flags);
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EnumDisplayMonitors(nint dc, nint clip, MonitorCallback callback, nint data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetMonitorInfoW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetMonitorInfo(nint monitor, ref MonitorInfo info);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint MonitorFromWindow(nint window, uint flags);
    [DllImport("user32.dll", SetLastError = true)] internal static extern bool ReleaseCapture();
    [DllImport("user32.dll", EntryPoint = "SendMessageW")] internal static extern nint SendMessageW(nint hWnd, uint msg, nuint wParam, nint lParam);
}
