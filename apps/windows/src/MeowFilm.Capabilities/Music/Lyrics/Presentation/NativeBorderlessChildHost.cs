using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

/// <summary>
/// Win32 borderless child-HWND host for desktop lyrics:
/// collapses unused system titlebar overlay HWNDs and routes client hit-testing on content bridges.
/// </summary>
internal sealed class NativeBorderlessChildHost : IDisposable
{
    private const nuint OverlaySubclassId = 3;
    private const uint WmShowWindow = 0x0018;
    private const uint WmWindowPosChanging = 0x0046;
    private const uint WmNcDestroy = 0x0082;
    private const uint WmNcHitTest = 0x0084;
    private const int GwlExStyle = -20;
    private const nint WsExTransparent = 0x00000020;
    private const nint WsExNoActivate = 0x08000000;
    private const uint SwpNoZOrder = 0x0004;
    private const uint SwpNoActivate = 0x0010;
    private const uint SwpShowWindow = 0x0040;
    private const uint SwpHideWindow = 0x0080;
    private static readonly nint HtTransparent = -1;

    private const int DwmwaWindowCornerPreference = 33;
    private const int DwmwaBorderColor = 34;
    private const int DwmwcpDoNotRound = 1;
    private const uint DwmwaColorNone = 0xFFFFFFFE;

    private readonly nint parentHwnd;
    private readonly HashSet<nint> overlayChildren = [];
    private readonly char[] classNameBuffer = new char[256];
    private readonly NativeWin32.SubclassProc overlayCallback;
    private readonly EnumWindowsProc enumCallback;
    private bool disposed;

    public NativeBorderlessChildHost(nint parentHwnd)
    {
        this.parentHwnd = parentHwnd;
        overlayCallback = ProcessOverlayMessage;
        enumCallback = InspectChildWindow;
    }

    public void RefreshChildren()
    {
        if (disposed || parentHwnd == 0) return;
        EnumChildWindows(parentHwnd, enumCallback, 0);
    }

    /// <summary>
    /// Disables DWM non-client frame/border/rounding for transparent floating overlays
    /// (such as desktop lyrics) so WS_THICKFRAME resize support never flashes a native border.
    /// </summary>
    public static void DisableDwmNonClientFrame(nint hwnd)
    {
        if (hwnd == 0) return;
        int corner = DwmwcpDoNotRound;
        _ = DwmSetWindowAttribute(hwnd, DwmwaWindowCornerPreference, ref corner, sizeof(int));
        uint borderColor = DwmwaColorNone;
        _ = DwmSetWindowAttribute(hwnd, DwmwaBorderColor, ref borderColor, sizeof(uint));
    }

    public static void EnableTransparentClientGlass(nint hwnd)
    {
        var margins = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
        _ = DwmExtendFrameIntoClientArea(hwnd, ref margins);
        nint region = CreateRectRgn(-2, -2, -1, -1);
        try { var blur = new DwmBlurBehind { Flags = 0x1 | 0x2, Enable = true, Region = region }; _ = DwmEnableBlurBehindWindow(hwnd, ref blur); }
        finally
        {
            if (region != 0 && !DeleteObject(region))
                DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "blur_region_cleanup_failed");
        }
    }

    public static nint EraseBackgroundBlack(nint hwnd, nint hdc)
    {
        if (!GetClientRect(hwnd, out var rect)) return 1;
        _ = FillRect(hdc, ref rect, GetStockObject(4));
        return 1;
    }

    private bool InspectChildWindow(nint child, nint _)
    {
        int len = GetClassName(child, classNameBuffer, classNameBuffer.Length);
        if (len <= 0) return true;
        string className = new(classNameBuffer, 0, len);
        if (IsUnusedTitleBarOverlayClass(className))
        {
            if (overlayChildren.Add(child) && !NativeWin32.SetWindowSubclass(child, overlayCallback, OverlaySubclassId, 0))
                overlayChildren.Remove(child);
            CollapseOverlayChild(child);
            return true;
        }
        return true;
    }

    private static void CollapseOverlayChild(nint child)
    {
        nint exStyle = NativeWin32.GetWindowLongPtr(child, GwlExStyle);
        nint nextExStyle = exStyle | WsExTransparent | WsExNoActivate;
        if (nextExStyle != exStyle) NativeWin32.SetWindowLongPtr(child, GwlExStyle, nextExStyle);
        NativeWin32.EnableWindow(child, false);
        NativeWin32.SetWindowPos(child, 0, 0, 0, 0, 0, SwpHideWindow | SwpNoActivate | SwpNoZOrder);
    }

    private nint ProcessOverlayMessage(nint hwnd, uint message, nuint wParam, nint lParam, nuint id, nuint data)
    {
        if (message == WmNcDestroy)
        {
            NativeWin32.RemoveWindowSubclass(hwnd, overlayCallback, OverlaySubclassId);
            overlayChildren.Remove(hwnd);
            return NativeWin32.DefSubclassProc(hwnd, message, wParam, lParam);
        }
        if (disposed) return NativeWin32.DefSubclassProc(hwnd, message, wParam, lParam);
        if (message == WmNcHitTest) return HtTransparent;
        if (message == WmShowWindow && wParam != 0) return 0;
        if (message == WmWindowPosChanging && lParam != 0)
        {
            var pos = Marshal.PtrToStructure<NativeWin32.WindowPos>(lParam);
            pos.X = 0;
            pos.Y = 0;
            pos.Cx = 0;
            pos.Cy = 0;
            pos.Flags = (pos.Flags & ~SwpShowWindow) | SwpHideWindow | SwpNoActivate;
            Marshal.StructureToPtr(pos, lParam, false);
            return 0;
        }
        return NativeWin32.DefSubclassProc(hwnd, message, wParam, lParam);
    }

    private static bool IsUnusedTitleBarOverlayClass(string className) =>
        className.Contains("ReunionWindowingCaptionControls", StringComparison.OrdinalIgnoreCase);

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        foreach (var child in overlayChildren.ToArray())
            NativeWin32.RemoveWindowSubclass(child, overlayCallback, OverlaySubclassId);
        overlayChildren.Clear();
    }

    private delegate bool EnumWindowsProc(nint hwnd, nint lParam);

    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool EnumChildWindows(nint hWndParent, EnumWindowsProc lpEnumFunc, nint lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(nint hWnd, [Out] char[] lpClassName, int nMaxCount);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(nint hwnd, int attr, ref int attrValue, int attrSize);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(nint hwnd, int attr, ref uint attrValue, int attrSize);
    [StructLayout(LayoutKind.Sequential)] private struct Margins { internal int Left, Right, Top, Bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct DwmBlurBehind { internal uint Flags; [MarshalAs(UnmanagedType.Bool)] internal bool Enable; internal nint Region; [MarshalAs(UnmanagedType.Bool)] internal bool TransitionOnMaximized; }
    [StructLayout(LayoutKind.Sequential)] private struct NativeRect { internal int Left, Top, Right, Bottom; }
    [DllImport("gdi32.dll", SetLastError = true)] private static extern nint CreateRectRgn(int left, int top, int right, int bottom);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(nint obj);
    [DllImport("dwmapi.dll")] private static extern int DwmEnableBlurBehindWindow(nint hwnd, ref DwmBlurBehind blur);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool GetClientRect(nint hwnd, out NativeRect rect);
    [DllImport("user32.dll")] private static extern int FillRect(nint hdc, ref NativeRect rect, nint brush);
    [DllImport("gdi32.dll")] private static extern nint GetStockObject(int index);
    [DllImport("dwmapi.dll")] private static extern int DwmExtendFrameIntoClientArea(nint hwnd, ref Margins margins);
}
