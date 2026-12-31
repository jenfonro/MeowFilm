using MeowFilm.Capabilities.Library;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Windows.Foundation;
using Windows.Graphics;
using Windows.UI.ViewManagement;

namespace MeowFilm.Capabilities;

sealed partial class MusicDesktopLyricsWindow : Window
{
    public MusicLyricCoordinator Lyrics { get; }
    public MusicPlaybackCoordinator Playback { get; }
    public DesktopLyricsController Settings { get; }
    private bool trackingClientMouse, trackingNonClientMouse;
    private readonly InputNonClientPointerSource nonClientInput;
    private readonly NativeWin32.SubclassProc hook;
    private readonly nint handle;
    private readonly NativeBorderlessChildHost childHost;
    private MusicDesktopLyricsUnlockWindow? unlockWindow;
    private MenuFlyout? settingsMenu;
    private RectInt32? toolbarClientRect;
    private bool toolbarBoundsQueued;
    private readonly Dictionary<NonClientRegionKind, RectInt32[]> appliedRegionRects = [];
    private bool locked, closed, sizing, closePending, closeReady, reposition, highContrast, subclassInstalled, rawInputRegistered, unlockRevealed;
    private MusicDesktopLyricsGeometryRecord? geometryAtMove;
    private Task closeWork = Task.CompletedTask;
    private readonly HashSet<Task> backgroundTasks = [];
    private double minimumHeight = 110;
    internal nint Handle => handle;
    internal bool IsWindowClosed => closed;
    internal FrameworkElement LyricsSurface => LyricsFrame;
    internal bool IsLyricsLocked => locked;
    internal bool IsClosePending => closePending;
    internal MusicDesktopLyricsUnlockWindow? UnlockWindow => unlockWindow;

    internal object? DescribeDebugBounds()
    {
        if (closed) return null;
        var children = NativeWin32.EnumerateChildHwnds(handle).Select(c => new
        {
            hwnd = c.Hwnd,
            className = c.ClassName,
            visible = c.Visible,
            subclassed = c.Subclassed,
            x = c.X,
            y = c.Y,
            width = c.Width,
            height = c.Height
        }).ToArray();
        if (NativeWin32.GetWindowRect(handle, out var rect))
        {
            return new
            {
                x = rect.Left,
                y = rect.Top,
                width = Math.Max(0, rect.Right - rect.Left),
                height = Math.Max(0, rect.Bottom - rect.Top),
                dpi = Math.Round(Dpi, 3),
                childHwnds = children
            };
        }
        var pos = AppWindow.Position;
        var size = AppWindow.Size;
        return new
        {
            x = pos.X,
            y = pos.Y,
            width = size.Width,
            height = size.Height,
            dpi = Math.Round(Dpi, 3),
            childHwnds = children
        };
    }

    internal MusicDesktopLyricsWindow(MusicLyricCoordinator lyrics, MusicPlaybackCoordinator playback,
        DesktopLyricsController settings, Window anchor, MusicDesktopLyricsGeometryRecord? geometry = null)
    {
        Lyrics = lyrics;
        Playback = playback;
        Settings = settings;
        InitializeComponent();
        Bindings?.Initialize();
        handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        childHost = new NativeBorderlessChildHost(handle);
        nonClientInput = InputNonClientPointerSource.GetForWindowId(AppWindow.Id);
        hook = WindowMessage;
        try
        {
            if (AppWindow.Presenter is OverlappedPresenter presenter)
            { presenter.SetBorderAndTitleBar(false, false); presenter.IsResizable = false; presenter.IsAlwaysOnTop = true; presenter.IsMaximizable = false; presenter.IsMinimizable = false; }
            AppWindow.IsShownInSwitchers = false;
            NativeBorderlessChildHost.DisableDwmNonClientFrame(handle);
            SystemBackdrop = new LyricsTransparentBackdrop();
            NativeBorderlessChildHost.EnableTransparentClientGlass(handle);
            MusicDesktopLyricsNative.SetInputStyle(handle, false);
            if (!NativeWin32.SetWindowSubclass(handle, hook, 1, 0)) throw new Win32Exception();
            subclassInstalled = true;
            childHost.RefreshChildren();
            double dpi = Dpi;
            AppWindow.Resize(new((int)Math.Round((geometry?.Width ?? 760) * dpi), (int)Math.Round((geometry?.Height ?? (Settings.DesktopLyricLayout == "double" ? 240 : 144)) * dpi)));
            if (geometry is { } saved) RestoreGeometry(saved);
            else
            {
                var bounds = anchor.AppWindow.Position; var size = anchor.AppWindow.Size;
                AppWindow.Move(new(bounds.X + Math.Max(0, (size.Width - AppWindow.Size.Width) / 2), bounds.Y + Math.Max(0, size.Height - AppWindow.Size.Height - (int)(32 * dpi))));
            }
            Playback.PropertyChanged += PlaybackChanged;
            Settings.PropertyChanged += SettingsChanged;
            AppWindow.Closing += Closing;
            AppWindow.Changed += (sender, args) =>
            {
                if (args.DidSizeChange || args.DidPresenterChange || args.DidVisibilityChange)
                    childHost.RefreshChildren();
                if (args.DidPositionChange || args.DidSizeChange)
                {
                    QueueUnlockPlacement();
                    UpdateToolbarHitBounds();
                    UpdateNonClientRegions();
                }
                if (!args.DidVisibilityChange) return;
                if (!AppWindow.IsVisible)
                {
                    trackingClientMouse = trackingNonClientMouse = false; ClosePopups(); unlockRevealed = false; unlockWindow?.Hide(); ShowHover(false);
                    if (rawInputRegistered) { try { MusicDesktopLyricsNative.SetLockedMouseInputSink(handle, false); } catch (Win32Exception error) { DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "raw_input.cleanup_failed", error: error); } rawInputRegistered = false; }
                }
                else if (locked)
                {
                    unlockWindow?.Hide(); unlockRevealed = false; QueueUnlockPlacement();
                    try { UpdateLockedRawInput(); }
                    catch (Win32Exception) { _ = ChangeLockAsync(false); _ = Lyrics.Notify("无法恢复桌面歌词锁定，请重试。"); }
                }
                else if (LyricsFrame.IsLoaded) StartMouseTracking();
            };
            SystemAppearance.Changed += HighContrastChanged;
            Closed += (_, _) => Cleanup();
            Toolbar.SizeChanged += (_, _) => UpdateToolbarHitBounds();
            LyricsFrame.SizeChanged += (_, _) => UpdateToolbarHitBounds();
            LineSurface.SizeChanged += (_, args) => StatusText.MaxLineWidth = Math.Max(0, args.NewSize.Width - 4);
            foreach (var line in new[] { TopLine, BottomLine })
            {
                line.RegisterPropertyChangedCallback(MusicDesktopLyricLineView.RowProperty, (_, _) => UpdateContentBounds());
                line.RegisterPropertyChangedCallback(MusicDesktopLyricLineView.ShowTranslationProperty, (_, _) => UpdateContentBounds());
            }
            LyricsFrame.Loaded += (_, _) =>
            {
                childHost.RefreshChildren();
                Bindings?.Update();
                UpdatePresentation();
                UpdatePlayback();
                ApplyHighContrast(SystemAppearance.IsHighContrast);
                UpdateToolbarHitBounds();
                StartMouseTracking();
            };
        }
        catch
        {
            Cleanup();
            throw;
        }
    }

    private void Cleanup()
    {
        if (closed) return;
        nonClientInput.ClearAllRegionRects();
        closed = true;
        trackingClientMouse = trackingNonClientMouse = false;
        ClosePopups();
        if (rawInputRegistered) { try { MusicDesktopLyricsNative.SetLockedMouseInputSink(handle, false); } catch (Win32Exception error) { DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "raw_input.cleanup_failed", error: error); } rawInputRegistered = false; }
        unlockWindow?.Close();
        unlockWindow = null;
        childHost.Dispose();
        Playback.PropertyChanged -= PlaybackChanged;
        Settings.PropertyChanged -= SettingsChanged;
        SystemAppearance.Changed -= HighContrastChanged;
        if (subclassInstalled)
        {
            subclassInstalled = false;
            NativeWin32.RemoveWindowSubclass(handle, hook, 1);
        }
    }

    private double Dpi => NativeWin32.GetDpiForWindow(handle) / 96d;
    internal void Show() { AppWindow.Show(false); childHost.RefreshChildren(); if (LyricsFrame.IsLoaded) StartMouseTracking(); }

    private void PlaybackChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (closed || closePending) return;
        if (e.PropertyName is null or "" or nameof(MusicPlaybackCoordinator.IsPlaying)) UpdatePlayback();
    }

    private void SettingsChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (closed || closePending) return;
        if (e.PropertyName is null or "" or nameof(DesktopLyricsController.DesktopLyricNormalColor)) UpdateNormalColor();
        if (e.PropertyName is null or "" or nameof(DesktopLyricsController.DesktopLyricHighlightColor)) UpdateHighlightColor();
        if (e.PropertyName is null or "" or nameof(DesktopLyricsController.DesktopLyricLayout)) UpdatePresentation();
    }

    private void UpdatePlayback() => ((DesktopIcon)PlaybackButton.Content).Kind = Playback.IsPlaying ? DesktopIconKind.Pause : DesktopIconKind.Play;
    private void UpdatePresentation()
    {
        bool doubleLine = Settings.DesktopLyricLayout == "double";
        BottomTrack.Height = doubleLine ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        BottomLine.Visibility = doubleLine ? Visibility.Visible : Visibility.Collapsed;
        TopLine.HorizontalContentAlignment = doubleLine ? HorizontalAlignment.Left : HorizontalAlignment.Center;
        UpdateContentBounds();
    }
    private void UpdateContentBounds()
    {
        if (closed || closePending) return;
        StatusText.Visibility = TopLine.Row is null && BottomLine.Row is null ? Visibility.Visible : Visibility.Collapsed;
        double top = 54 + (TopLine.ShowTranslation && !string.IsNullOrWhiteSpace(TopLine.Row?.Translation) ? 30 : 0);
        double bottom = 62 + (BottomLine.ShowTranslation && !string.IsNullOrWhiteSpace(BottomLine.Row?.Translation) ? 30 : 0);
        minimumHeight = 56 + (Settings.DesktopLyricLayout == "double" ? Math.Max(top, bottom) * 2 : top);
        double dpi = Dpi;
        int height = (int)Math.Ceiling(minimumHeight * dpi);
        if (AppWindow.Size.Height < height)
        {
            var position = AppWindow.Position; int delta = height - AppWindow.Size.Height;
            AppWindow.MoveAndResize(new(position.X, position.Y - delta, Math.Max(AppWindow.Size.Width, (int)(340 * dpi)), height));
            KeepReachable();
        }
    }

    private void UpdateToolbarHitBounds()
    {
        if (toolbarBoundsQueued || closed) return;
        toolbarBoundsQueued = DispatcherQueue.TryEnqueue(() =>
        {
            toolbarBoundsQueued = false;
            UpdateToolbarHitBoundsCore();
        });
    }

    private void UpdateToolbarHitBoundsCore()
    {
        if (closed || !Toolbar.IsLoaded || Toolbar.Visibility != Visibility.Visible ||
            Toolbar.ActualWidth <= 0 || Toolbar.ActualHeight <= 0)
        {
            toolbarClientRect = null;
            UpdateNonClientRegions();
            return;
        }
        double scale = LyricsFrame.XamlRoot?.RasterizationScale ?? Dpi;
        var bounds = Toolbar.TransformToVisual(LyricsFrame)
            .TransformBounds(new Rect(0, 0, Toolbar.ActualWidth, Toolbar.ActualHeight));
        toolbarClientRect = new RectInt32(
            (int)Math.Floor(bounds.X * scale),
            (int)Math.Floor(bounds.Y * scale),
            (int)Math.Ceiling(bounds.Width * scale),
            (int)Math.Ceiling(bounds.Height * scale));
        UpdateNonClientRegions();
    }

    private bool IsInToolbar(int clientX, int clientY) =>
        toolbarClientRect is { } r &&
        clientX >= r.X && clientX < r.X + r.Width &&
        clientY >= r.Y && clientY < r.Y + r.Height;



    private nint WindowMessage(nint hwnd, uint message, nuint wParam, nint lParam, nuint id, nuint data)

    {
        try { return ProcessWindowMessage(hwnd, message, wParam, lParam, id, data); }
        catch (Exception error)
        {
            DispatcherQueue.TryEnqueue(() => DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "wndproc.failed", error: error));
            return NativeWin32.DefSubclassProc(hwnd, message, wParam, lParam);
        }
    }

    private nint ProcessWindowMessage(nint hwnd, uint message, nuint wParam, nint lParam, nuint id, nuint data)
    {
        // Keep resize capability without restoring a native non-client frame around the transparent surface.
        if (message == 0x0083 && wParam != 0) return 0; // WM_NCCALCSIZE
        if (message == 0x0021) return 3; // WM_MOUSEACTIVATE -> MA_NOACTIVATE
        if (message == 0x00A3) return 0; // WM_NCLBUTTONDBLCLK -> ignore maximize on double-click
        if (message == 0x00FF && locked && AppWindow.IsVisible && !closed) ObserveLockedPointer();
        if (message == 0x0024 && lParam != 0) // WM_GETMINMAXINFO
        {
            var bounds = Marshal.PtrToStructure<MinMaxInfo>(lParam);
            bounds.MinTrackSize.X = (int)Math.Ceiling(340 * Dpi); bounds.MinTrackSize.Y = (int)Math.Ceiling(minimumHeight * Dpi);
            Marshal.StructureToPtr(bounds, lParam, false); return 0;
        }
        if (message == 0x0084 && !locked) // WM_NCHITTEST
        {
            var hit = MusicDesktopLyricsNative.ResizeHitTest(hwnd, lParam);
            if (NativeWin32.GetWindowRect(hwnd, out var rect)) { long packed = lParam.ToInt64(); int clientX = unchecked((short)(packed & 0xFFFF)) - rect.Left; int clientY = unchecked((short)((packed >> 16) & 0xFFFF)) - rect.Top; if (IsInToolbar(clientX, clientY)) return 1; }
            if (hit != 0) return hit;
            return 2;
        }
        if (message == 0x00A1 && !locked && wParam is >= 10 and <= 17) // WM_NCLBUTTONDOWN on resize border
        {
            MusicDesktopLyricsNative.SetResizableStyle(hwnd, true);
            try { return NativeWin32.DefSubclassProc(hwnd, message, wParam, lParam); }
            finally { if (!closed) MusicDesktopLyricsNative.SetResizableStyle(hwnd, false); }
        }
        if (message == 0x0200 && !locked) { ShowHover(true); TrackClientMouse(); }
        if (message == 0x00A0 && !locked) { ShowHover(true); TrackNonClientMouse(); }
        if (message == 0x02A3) { trackingClientMouse = false; ObservePointer(); }
        if (message == 0x02A2) { trackingNonClientMouse = false; ObservePointer(); }
        if (message == 0x0014) return NativeBorderlessChildHost.EraseBackgroundBlack(hwnd, (nint)wParam);
        if (message == 0x031E) NativeBorderlessChildHost.EnableTransparentClientGlass(hwnd);
        if (message == 0x0231) { sizing = true; geometryAtMove = TryCaptureGeometry(out var start) ? start : null; }
        else if (message == 0x0232 && sizing)
        {
            sizing = false;
            if (TryCaptureGeometry(out var current))
            {
                if (geometryAtMove != current) RunUiAction(() => Settings.SaveDesktopLyricGeometryAsync(current));
            }
            else _ = Lyrics.Notify("桌面歌词位置和大小保存失败");
            geometryAtMove = null;
            ObservePointer();
        }
        if (message == 0x02E0) { childHost.RefreshChildren(); QueueUnlockPlacement(); UpdateToolbarHitBounds(); UpdateNonClientRegions(); }
        return NativeWin32.DefSubclassProc(hwnd, message, wParam, lParam);
    }
    [StructLayout(LayoutKind.Sequential)] private struct MinMaxInfo { internal NativeWin32.NativePoint Reserved, MaxSize, MaxPosition, MinTrackSize, MaxTrackSize; }
    private static (int X, int Y) ReachableOrigin(MusicDesktopLyricsNative.Monitor monitor, int width, int height, double x, double y)
    {
        int availableWidth = monitor.WorkRight - monitor.WorkLeft, availableHeight = monitor.WorkBottom - monitor.WorkTop;
        return ((int)Math.Round(width > availableWidth ? ((long)monitor.WorkLeft + monitor.WorkRight - width) / 2d : Math.Clamp(x, monitor.WorkLeft, monitor.WorkRight - width)),
            (int)Math.Round(height > availableHeight ? monitor.WorkTop : Math.Clamp(y, monitor.WorkTop, monitor.WorkBottom - height)));
    }
    private void RestoreGeometry(MusicDesktopLyricsGeometryRecord geometry)
    {
        var monitors = MusicDesktopLyricsNative.Monitors();
        var monitor = monitors.FirstOrDefault(item => item.Device == geometry.Monitor);
        if (monitor.Handle == 0) monitor = monitors.FirstOrDefault(item => item.Primary);
        if (monitor.Handle == 0) throw new Win32Exception("No display monitor is available.");
        AppWindow.Move(new(monitor.WorkLeft, monitor.WorkTop)); double dpi = Dpi;
        int width = (int)Math.Round(geometry.Width * dpi), height = (int)Math.Round(Math.Max(geometry.Height, minimumHeight) * dpi);
        var (x, y) = ReachableOrigin(monitor, width, height, monitor.WorkLeft + geometry.X * dpi, monitor.WorkTop + geometry.Y * dpi);
        AppWindow.MoveAndResize(new(x, y, width, height));
    }
    internal bool TryCaptureGeometry(out MusicDesktopLyricsGeometryRecord geometry)
    {
        try
        {
            var monitor = MusicDesktopLyricsNative.MonitorForWindow(handle);
            if (!NativeWin32.GetWindowRect(handle, out var bounds) || Dpi <= 0) throw new Win32Exception();
            geometry = new(monitor.Device, (bounds.Left - monitor.WorkLeft) / Dpi, (bounds.Top - monitor.WorkTop) / Dpi, (bounds.Right - bounds.Left) / Dpi, (bounds.Bottom - bounds.Top) / Dpi);
            return true;
        }
        catch (Win32Exception) { geometry = null!; return false; }
    }
    private void KeepReachable()
    {
        if (closed || closePending) return;
        try
        {
            var monitor = MusicDesktopLyricsNative.MonitorForWindow(handle);
            var (x, y) = ReachableOrigin(monitor, AppWindow.Size.Width, AppWindow.Size.Height, AppWindow.Position.X, AppWindow.Position.Y);
            AppWindow.Move(new(x, y));
        }
        catch (Win32Exception) { _ = Lyrics.Notify("无法定位桌面歌词窗口。"); }
    }
    private void HighContrastChanged(object? sender, EventArgs args) =>
        DispatcherQueue.TryEnqueue(() => { if (!closed) ApplyHighContrast(SystemAppearance.IsHighContrast); });
    internal void ApplyHighContrast(bool enabled)
    {
        if (closed) return;
        highContrast = enabled;
        DesktopTheme.SetIsHighContrast(LyricsFrame, enabled);
        unlockWindow?.ApplyHighContrast(enabled);
        HoverSurface.Background = enabled ? SystemAppearance.GetElementBrush(UIElementType.Window) : DesktopVisual.Brush("#B3212121");
        UpdateNormalColor(); UpdateHighlightColor();
        var buttonForeground = enabled ? SystemAppearance.GetElementBrush(UIElementType.WindowText) : DesktopVisual.Brush("#F5F5F5");
        foreach (var button in Toolbar.Children.OfType<Button>())
            button.Foreground = buttonForeground;
    }
    private void UpdateNormalColor() => TopLine.Normal = BottomLine.Normal = StatusText.Foreground = new SolidColorBrush(highContrast
        ? SystemAppearance.GetElementColor(UIElementType.WindowText) : SystemAppearance.ParseColor(Settings.DesktopLyricNormalColor));
    private void UpdateHighlightColor() => TopLine.Highlight = BottomLine.Highlight = new SolidColorBrush(highContrast
        ? SystemAppearance.GetElementColor(UIElementType.Highlight) : SystemAppearance.ParseColor(Settings.DesktopLyricHighlightColor));
    private void StartMouseTracking() { if (closed || locked || !AppWindow.IsVisible) return; ObservePointer(); }
    [StructLayout(LayoutKind.Sequential)] private struct MouseTrack { internal uint Size, Flags; internal nint Window; internal uint HoverTime; }
    [DllImport("user32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool TrackMouseEvent(ref MouseTrack value);
    private void TrackClientMouse()
    {
        if (trackingClientMouse) return;
        var track = new MouseTrack { Size = (uint)Marshal.SizeOf<MouseTrack>(), Flags = 2, Window = handle };
        if (!TrackMouseEvent(ref track)) throw new Win32Exception();
        trackingClientMouse = true;
    }
    private void TrackNonClientMouse()
    {
        if (trackingNonClientMouse) return;
        var track = new MouseTrack { Size = (uint)Marshal.SizeOf<MouseTrack>(), Flags = 0x12, Window = handle };
        if (!TrackMouseEvent(ref track)) throw new Win32Exception();
        trackingNonClientMouse = true;
    }
    private void ObservePointer() { if (NativeWin32.GetCursorPos(out var point)) RefreshHover(new(point.X, point.Y)); }
    internal void RefreshHover(Point point)
    {
        if (closed || locked || !AppWindow.IsVisible) return;
        bool over = NativeWin32.GetWindowRect(handle, out var rect) && point.X >= rect.Left && point.X < rect.Right && point.Y >= rect.Top && point.Y < rect.Bottom;
        ShowHover(over || sizing || settingsMenu is not null);
    }
    private void ShowHover(bool value)
    {
        if (locked) value = false;
        var visibility = value ? Visibility.Visible : Visibility.Collapsed;
        if (HoverSurface.Visibility == visibility) return;
        HoverSurface.Visibility = Toolbar.Visibility = visibility;
        if (value) { LyricsFrame.UpdateLayout(); UpdateToolbarHitBounds(); }
        else { toolbarClientRect = null; UpdateNonClientRegions(); }
    }
    private void Lyrics_PointerEntered(object sender, PointerRoutedEventArgs e) { if (!locked) ShowHover(true); }
    private void Lyrics_PointerExited(object sender, PointerRoutedEventArgs e) => ObservePointer();
    private void Lyrics_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (locked || e.GetCurrentPoint(LyricsFrame).Properties.PointerUpdateKind != PointerUpdateKind.LeftButtonPressed) return;
        DependencyObject? node = e.OriginalSource as DependencyObject;
        while (node is not null && node is not ButtonBase) node = VisualTreeHelper.GetParent(node);
        if (node is not null) return;
        MusicDesktopLyricsNative.ReleaseCapture(); MusicDesktopLyricsNative.SendMessageW(handle, 0x00A1, 2, 0);
    }
    private void UpdateNonClientRegions()
    {
        if (closed || locked || AppWindow.ClientSize.Width <= 0 || AppWindow.ClientSize.Height <= 0) { nonClientInput.ClearAllRegionRects(); appliedRegionRects.Clear(); return; }
        int w = AppWindow.ClientSize.Width, h = AppWindow.ClientSize.Height, edge = Math.Min(Math.Min(w / 3, h / 3), Math.Max(4, (int)Math.Ceiling(8 * Dpi)));
        if (Toolbar.Visibility == Visibility.Visible && toolbarClientRect is { Width: > 0, Height: > 0 } topToolbar && topToolbar.Y < edge)
        {
            int leftWidth = Math.Max(0, topToolbar.X);
            int rightX = topToolbar.X + topToolbar.Width;
            var regions = new List<RectInt32>(2);
            if (leftWidth > 0) regions.Add(new(0, 0, leftWidth, edge));
            int rightWidth = Math.Max(0, w - rightX);
            if (rightWidth > 0) regions.Add(new(rightX, 0, rightWidth, edge));
            if (regions.Count > 0) SetRegionRects(NonClientRegionKind.TopBorder, [.. regions]); else ClearRegionRects(NonClientRegionKind.TopBorder);
        }
        else SetRegionRects(NonClientRegionKind.TopBorder, [new(0, 0, w, edge)]);
        SetRegionRects(NonClientRegionKind.BottomBorder, [new(0, h - edge, w, edge)]);
        SetRegionRects(NonClientRegionKind.LeftBorder, [new(0, edge, edge, Math.Max(0, h - 2 * edge))]);
        SetRegionRects(NonClientRegionKind.RightBorder, [new(w - edge, edge, edge, Math.Max(0, h - 2 * edge))]);
        SetRegionRects(NonClientRegionKind.Caption, [new(edge, edge, Math.Max(0, w - 2 * edge), Math.Max(0, h - 2 * edge))]);
        if (Toolbar.Visibility == Visibility.Visible && toolbarClientRect is { Width: > 0, Height: > 0 } tb) SetRegionRects(NonClientRegionKind.Passthrough, [tb]);
        else ClearRegionRects(NonClientRegionKind.Passthrough);
    }

    private void SetRegionRects(NonClientRegionKind kind, RectInt32[] rects)
    {
        if (appliedRegionRects.TryGetValue(kind, out var previous) && previous.SequenceEqual(rects)) return;
        nonClientInput.SetRegionRects(kind, rects);
        appliedRegionRects[kind] = rects;
    }

    private void ClearRegionRects(NonClientRegionKind kind)
    {
        if (appliedRegionRects.Remove(kind)) nonClientInput.ClearRegionRects(kind);
    }
    private void Activate_Click(object sender, RoutedEventArgs e) => Lyrics.ActivateDesktopLyricsOwner();
    private void Delay_Click(object sender, RoutedEventArgs e) => Lyrics.AdjustLyricOffset(.5);
    private void Advance_Click(object sender, RoutedEventArgs e) => Lyrics.AdjustLyricOffset(-.5);
    private async void RunUiAction(Func<Task> action)
    {
        if (closed || closePending) return;
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (!closed) _ = Lyrics.Notify(MusicErrors.ErrorText(error));
        }
    }
    private void Previous_Click(object sender, RoutedEventArgs e) => RunUiAction(() => Lyrics.ExecuteMediaShortcutAsync(MediaShortcutAction.Previous));
    private void Playback_Click(object sender, RoutedEventArgs e) => RunUiAction(() => Lyrics.ExecuteMediaShortcutAsync(MediaShortcutAction.TogglePlayback));
    private void Next_Click(object sender, RoutedEventArgs e) => RunUiAction(() => Lyrics.ExecuteMediaShortcutAsync(MediaShortcutAction.Next));
    private void Settings_Click(object sender, RoutedEventArgs e) => RunUiAction(async () =>
    {
        await Settings.EnsureDesktopLyricSettingsAsync(); if (closed || closePending || locked || !AppWindow.IsVisible) return;
        settingsMenu?.Hide(); var menu = new MenuFlyout
        {
            Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft,
            MenuFlyoutPresenterStyle = (Style)DesktopVisual.Resource(LyricsFrame, "MeowFilm.ContextMenu")
        };
        var layout = new MenuFlyoutSubItem { Text = "显示样式", IsEnabled = Settings.CanEditDesktopLyricSettings };
        AddChoice(layout, "单行", Settings.DesktopLyricLayout == "single", () => Settings.SetDesktopLyricLayoutAsync("single"));
        AddChoice(layout, "双行", Settings.DesktopLyricLayout == "double", () => Settings.SetDesktopLyricLayoutAsync("double"));
        menu.Items.Add(layout); menu.Items.Add(ColorMenu("普通颜色", "normal", Settings.DesktopLyricNormalColor));
        menu.Items.Add(ColorMenu("逐字高亮颜色", "highlight", Settings.DesktopLyricHighlightColor)); menu.Items.Add(new MenuFlyoutSeparator());
        if (Lyrics.HasRomanization)
        {
            var romanization = new ToggleMenuFlyoutItem { Text = "显示音译", IsChecked = Lyrics.ShowRomanization };
            romanization.Click += (_, _) => Lyrics.ToggleRomanization();
            menu.Items.Add(romanization);
            if (Lyrics.HasTranslation)
            {
                var main = new ToggleMenuFlyoutItem { Text = "显示主歌词", IsChecked = Lyrics.ShowMainLyric };
                main.Click += (_, _) => Lyrics.ToggleMainLyric();
                menu.Items.Add(main);
            }
        }
        if (Lyrics.HasTranslation)
        {
            var translation = new ToggleMenuFlyoutItem { Text = "显示译文", IsChecked = Lyrics.ShowLyricTranslation };
            translation.Click += (_, _) => RunUiAction(() => Lyrics.ExecuteMediaShortcutAsync(MediaShortcutAction.ToggleTranslation));
            menu.Items.Add(translation);
        }
        menu.Closed += (_, _) => { if (ReferenceEquals(settingsMenu, menu)) settingsMenu = null; ObservePointer(); };
        settingsMenu = menu; ShowHover(true); menu.ShowAt(SettingsButton);
    });
    private void AddChoice(MenuFlyoutSubItem parent, string label, bool selected, Func<Task> apply)
    { var item = new ToggleMenuFlyoutItem { Text = label, IsChecked = selected }; item.Click += (_, _) => RunUiAction(apply); parent.Items.Add(item); }
    private MenuFlyoutSubItem ColorMenu(string label, string role, string selected)
    {
        var menu = new MenuFlyoutSubItem { Text = label, IsEnabled = Settings.CanEditDesktopLyricSettings };
        foreach (var preset in DesktopLyricsController.Presets) AddChoice(menu, preset.Name, selected == preset.Color, () => Settings.SetDesktopLyricColorAsync(role, preset.Color));
        menu.Items.Add(new MenuFlyoutSeparator()); var custom = new MenuFlyoutItem { Text = "自定义…" };
        custom.Click += (_, _) => RunUiAction(async () =>
        {
            await Settings.ChooseCustomColorAsync(role);
            ObservePointer();
        });
        menu.Items.Add(custom); return menu;
    }
    private void Lock_Click(object sender, RoutedEventArgs e) => RunUiAction(() => ChangeLockAsync(true));
    internal void UnlockLyrics() => _ = ChangeLockAsync(false);
    private async Task ChangeLockAsync(bool value)
    { try { SetLocked(value); } catch (Win32Exception) { await Lyrics.Notify(value ? "无法锁定桌面歌词，请重试。" : "无法解锁桌面歌词，请重试。"); } }
    internal void SetLocked(bool value)
    {
        if (closed || locked == value) return;
        if (value)
        {
            ClosePopups(); LyricsFrame.ReleasePointerCaptures(); ShowHover(false); locked = true;
            trackingClientMouse = trackingNonClientMouse = false; UpdateNonClientRegions();
            bool clickThroughApplied = false;
            try { MusicDesktopLyricsNative.SetInputStyle(handle, true); clickThroughApplied = true; var unlock = new MusicDesktopLyricsUnlockWindow(this); unlockWindow = unlock; unlock.ApplyHighContrast(highContrast); PlaceUnlock(); unlockRevealed = false; UpdateLockedRawInput(); }
            catch { if (rawInputRegistered) { try { MusicDesktopLyricsNative.SetLockedMouseInputSink(handle, false); } catch (Win32Exception error) { DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "raw_input.cleanup_failed", error: error); } rawInputRegistered = false; } unlockWindow?.Close(); unlockWindow = null; locked = false; unlockRevealed = false; if (clickThroughApplied) MusicDesktopLyricsNative.SetInputStyle(handle, false); UpdateNonClientRegions(); throw; }
        }
        else
        {
            if (rawInputRegistered) { MusicDesktopLyricsNative.SetLockedMouseInputSink(handle, false); rawInputRegistered = false; }
            MusicDesktopLyricsNative.SetInputStyle(handle, false); locked = false; unlockRevealed = false;
            var unlock = unlockWindow; unlockWindow = null; unlock?.Close();
            MusicDesktopLyricsNative.BringToTop(handle); StartMouseTracking(); UpdateNonClientRegions();
        }
    }
    private void UpdateLockedRawInput()
    {
        bool shouldRegister = locked && AppWindow.IsVisible && !closed;
        if (rawInputRegistered == shouldRegister) return;
        MusicDesktopLyricsNative.SetLockedMouseInputSink(handle, shouldRegister); rawInputRegistered = shouldRegister;
    }
    internal void ObserveLockedPointer() { if (NativeWin32.GetCursorPos(out var point)) RefreshLockedUnlock(new(point.X, point.Y)); }
    internal void RefreshLockedUnlock(Point point)
    {
        if (closed || closePending || !locked || !AppWindow.IsVisible || !NativeWin32.GetWindowRect(handle, out var rect)) return;
        bool inWindow = point.X >= rect.Left && point.X < rect.Right && point.Y >= rect.Top && point.Y < rect.Bottom;
        if (unlockRevealed && unlockWindow is { } uw && NativeWin32.GetWindowRect(uw.Handle, out var unlockRect))
            inWindow |= point.X >= unlockRect.Left && point.X < unlockRect.Right && point.Y >= unlockRect.Top && point.Y < unlockRect.Bottom;
        if (unlockRevealed) { if (!inWindow) { unlockWindow?.Hide(); unlockRevealed = false; } return; }
        if (inWindow && IsPointOverRenderedLyrics(point, rect)) { PlaceUnlock(); unlockWindow?.Show(); unlockRevealed = true; }
    }
    private bool IsPointOverRenderedLyrics(Point screenPoint, NativeWin32.NativeRect rect)
    {
        var point = new Point(screenPoint.X - rect.Left, screenPoint.Y - rect.Top);
        bool topMain = TopLine.HasMainText, topTranslation = TopLine.HasTranslationText;
        bool bottomMain = BottomLine.Visibility == Visibility.Visible && BottomLine.HasMainText;
        bool bottomTranslation = BottomLine.Visibility == Visibility.Visible && BottomLine.HasTranslationText;
        bool status = StatusText.Visibility == Visibility.Visible && StatusText.ActualWidth > 0 && StatusText.ActualHeight > 0;
        bool hasAnyText = topMain || topTranslation || bottomMain || bottomTranslation || status;
        if (!hasAnyText) return IsPointIn(LineSurface, point);
        return topMain && IsPointIn(TopLine.MainSurface, point) || topTranslation && IsPointIn(TopLine.TranslationSurface, point) ||
            bottomMain && IsPointIn(BottomLine.MainSurface, point) || bottomTranslation && IsPointIn(BottomLine.TranslationSurface, point) ||
            status && IsPointIn(StatusText, point);
    }
    private bool IsPointIn(FrameworkElement element, Point point)
    {
        if (element.Visibility != Visibility.Visible || element.ActualWidth <= 0 || element.ActualHeight <= 0) return false;
        var origin = element.TransformToVisual(LyricsFrame).TransformPoint(new(0, 0)); double scale = LyricsFrame.XamlRoot?.RasterizationScale ?? Dpi;
        double left = origin.X * scale, top = origin.Y * scale;
        return point.X >= left && point.X < left + element.ActualWidth * scale && point.Y >= top && point.Y < top + element.ActualHeight * scale;
    }
    private void QueueUnlockPlacement()
    {
        if (closed || unlockWindow is null || reposition) return;
        reposition = true;
        if (!DispatcherQueue.TryEnqueue(() => TrackBackgroundTask(PlaceUnlockAsync()))) reposition = false;
    }
    private async Task PlaceUnlockAsync()
    {
        reposition = false;
        if (closed || closePending) return;
        try { PlaceUnlock(); }
        catch (Win32Exception error)
        {
            DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "unlock_placement_failed", error: error);
            await ChangeLockAsync(false);
            await Lyrics.Notify("无法定位解锁按钮，已尝试解除歌词锁定。");
        }
    }

    private void TrackBackgroundTask(Task task)
    {
        backgroundTasks.Add(task);
        _ = task.ContinueWith(completed =>
        {
            backgroundTasks.Remove(completed);
            if (completed.Exception is { } error)
                DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "background_task_failed", error: error);
        }, TaskScheduler.Default);
    }

    private void PlaceUnlock()
    {
        if (unlockWindow is null || !AppWindow.IsVisible) return;
        double dpi = Dpi; if (!NativeWin32.GetWindowRect(handle, out var rect)) throw new Win32Exception(); int unlockPx = (int)Math.Round(32 * dpi); int x = rect.Left + Math.Max(0, (rect.Right - rect.Left - unlockPx) / 2); int y = rect.Top + (int)Math.Round(6 * dpi); MusicDesktopLyricsNative.Place(unlockWindow.Handle, new(x, y), new(x + unlockPx, y + unlockPx));
    }
    private void ClosePopups() { settingsMenu?.Hide(); settingsMenu = null; }
    private void Close_Click(object sender, RoutedEventArgs e) => RunUiAction(CloseAsync);
    internal Task CloseAsync() => RequestCloseAsync();
    internal void CloseForShutdown() { if (closed) return; closeReady = true; Close(); }
    private void Closing(AppWindow sender, AppWindowClosingEventArgs e)
    {
        if (closeReady || closed || !Settings.DesktopLyricSettingsLoaded) return;
        e.Cancel = true; _ = RequestCloseAsync();
    }
    private Task RequestCloseAsync()
    {
        if (closed) return Task.CompletedTask;
        if (closePending) return closeWork;
        unlockRevealed = false; unlockWindow?.Hide();
        if (rawInputRegistered) { try { MusicDesktopLyricsNative.SetLockedMouseInputSink(handle, false); } catch (Win32Exception error) { DebugLog.Warn(DebugCategories.MusicPlayback, "desktop-lyrics", "raw_input.cleanup_failed", error: error); } rawInputRegistered = false; }
        closePending = true; LyricsFrame.IsHitTestVisible = false;
        trackingClientMouse = trackingNonClientMouse = false; Lyrics.DesktopLyricsClosing();
        closeWork = CloseWorkAsync(); return closeWork;
    }
    private async Task CloseWorkAsync()
    {
        try
        {
            if (Settings.DesktopLyricSettingsLoaded)
            {
                if (TryCaptureGeometry(out var geometry)) await Settings.SaveDesktopLyricGeometryAsync(geometry);
                else await Lyrics.Notify("桌面歌词位置和大小保存失败");
            }
        }
        catch (Exception error) { await Lyrics.Notify(MusicErrors.ErrorText(error)); }
        finally
        {
            void Finish() { closeReady = true; if (!closed) Close(); }
            if (DispatcherQueue.HasThreadAccess) Finish();
            else
            {
                var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                if (DispatcherQueue.TryEnqueue(() => { Finish(); completion.SetResult(); })) await completion.Task;
                else throw new InvalidOperationException("Unable to close the desktop lyrics window on its UI thread.");
            }
        }
    }
}

// The desktop-lyrics window is intentionally transparent; all controls still
// belong to its own WinUI root. This is not the in-page video integration path.
internal sealed class LyricsTransparentBackdrop : SystemBackdrop
{
    private object? systemDispatcher;
    private Windows.UI.Composition.Compositor? compositor;
    private Windows.UI.Composition.CompositionColorBrush? brush;

    protected override void OnTargetConnected(Microsoft.UI.Composition.ICompositionSupportsSystemBackdrop target, XamlRoot root)
    {
        base.OnTargetConnected(target, root);
        EnsureSystemDispatcher();
        compositor = new Windows.UI.Composition.Compositor();
        brush = compositor.CreateColorBrush(Windows.UI.Color.FromArgb(0, 0, 0, 0));
        target.SystemBackdrop = brush;
    }
    protected override void OnTargetDisconnected(Microsoft.UI.Composition.ICompositionSupportsSystemBackdrop target)
    {
        target.SystemBackdrop = null;
        brush?.Dispose(); brush = null;
        compositor?.Dispose(); compositor = null;
        base.OnTargetDisconnected(target);
    }

    private void EnsureSystemDispatcher()
    {
        if (Windows.System.DispatcherQueue.GetForCurrentThread() is not null) return;
        var options = new DispatcherQueueOptions { Size = Marshal.SizeOf<DispatcherQueueOptions>(), ThreadType = 2, ApartmentType = 2 };
        Marshal.ThrowExceptionForHR(CreateDispatcherQueueController(options, ref systemDispatcher));
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DispatcherQueueOptions { internal int Size, ThreadType, ApartmentType; }

    [DllImport("CoreMessaging.dll")]
    private static extern int CreateDispatcherQueueController(DispatcherQueueOptions options,
        [MarshalAs(UnmanagedType.IUnknown)] ref object? dispatcherQueueController);
}
