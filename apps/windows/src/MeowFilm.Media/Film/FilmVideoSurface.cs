using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Media;

public sealed record FilmSurfaceDescription(nint Window, int Width, int Height, float ScaleX, float ScaleY, bool Visible);

public sealed class FilmVideoSurface : Grid, IDisposable
{
    private const nuint SubclassId = 0x4D465356;
    private const uint WmDisplayChange = 0x007E, WmDpiChanged = 0x02E0, WmSettingChange = 0x001A, WmNcDestroy = 0x0082;
    private readonly DispatcherQueue queue;
    private readonly SwapChainPanel picture = new();
    private readonly SubclassProc subclassCallback;
    private UIElement? controls;
    private XamlRoot? root;
    private AppWindow? host;
    private nint subclassWindow, swapchain;
    private long displayEpoch;
    private DisplayAreaWatcher? watcher;
    private bool closed;
    private TaskCompletionSource mounted = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public FilmVideoSurface()
    {
        queue = DispatcherQueue.GetForCurrentThread(); subclassCallback = OnWindowMessage;
        Background = new SolidColorBrush(Colors.Black); AutomationProperties.SetName(this, "视频画面"); Children.Add(picture);
        Loaded += SurfaceLoaded; Unloaded += SurfaceUnloaded; SizeChanged += SurfaceSized;
        picture.CompositionScaleChanged += SurfaceScaled; StartWatcher();
    }
    public UIElement? Content
    {
        get => controls;
        set { VerifyAccess(); if (ReferenceEquals(controls, value)) return; if (controls is not null) Children.Remove(controls); controls = value; if (value is not null) Children.Add(value); }
    }
    internal event EventHandler? TargetChanged;
    internal DispatcherQueue Queue => queue;
    internal long DisplayEpoch => Volatile.Read(ref displayEpoch);
    internal nint NativePanel => ((WinRT.IWinRTObject)picture).NativeObject.ThisPtr;
    internal float CompositionScaleX => picture.CompositionScaleX;
    internal float CompositionScaleY => picture.CompositionScaleY;
    internal nint DisplayWindow
    {
        get
        {
            if (closed || !IsLoaded || XamlRoot is not { } current) return 0;
            try { var id = current.ContentIslandEnvironment.AppWindowId; return id.Value == 0 ? 0 : Win32Interop.GetWindowFromWindowId(id); }
            catch { return 0; }
        }
    }
    internal FilmSurfaceDescription Describe()
    {
        float x = float.IsFinite(picture.CompositionScaleX) && picture.CompositionScaleX > 0 ? picture.CompositionScaleX : 1;
        float y = float.IsFinite(picture.CompositionScaleY) && picture.CompositionScaleY > 0 ? picture.CompositionScaleY : 1;
        nint window = DisplayWindow; bool visible = !closed && window != 0 && IsLoaded && XamlRoot?.IsHostVisible == true && ActualWidth > 0 && ActualHeight > 0;
        return new(window, visible ? Math.Clamp((int)Math.Round(ActualWidth * x), 1, 16384) : 0,
            visible ? Math.Clamp((int)Math.Round(ActualHeight * y), 1, 16384) : 0, x, y, visible);
    }
    internal void BindSwapchain(nint value)
    {
        VerifyAccess(); var iid = new Guid("63aad0b8-7c24-40ff-85a8-640d944cc325");
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(NativePanel, in iid, out var panel));
        try
        {
            var table = Marshal.ReadIntPtr(panel);
            var setter = Marshal.GetDelegateForFunctionPointer<SetSwapChainDelegate>(Marshal.ReadIntPtr(table, 3 * IntPtr.Size));
            Marshal.ThrowExceptionForHR(setter(panel, value));
            if (value != 0) Marshal.AddRef(value);
            if (swapchain != 0) Marshal.Release(swapchain);
            swapchain = value;
        }
        finally { Marshal.Release(panel); }
    }
    internal Task BindSwapchainAsync(nint value)
    {
        if (queue.HasThreadAccess) { BindSwapchain(value); return Task.CompletedTask; }
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!queue.TryEnqueue(() =>
        {
            try { BindSwapchain(value); completion.TrySetResult(); }
            catch (Exception error) { completion.TrySetException(error); }
        })) completion.TrySetException(new PlaybackException(PlaybackError.Disposed));
        return completion.Task;
    }
    internal Task ResizeAsync(Action resize)
    {
        if (queue.HasThreadAccess) { resize(); return Task.CompletedTask; }
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!queue.TryEnqueue(() =>
        {
            try { resize(); completion.TrySetResult(); }
            catch (Exception error) { completion.TrySetException(error); }
        })) completion.TrySetException(new PlaybackException(PlaybackError.Disposed));
        return completion.Task;
    }
    internal async Task WaitForTargetAsync(CancellationToken token)
    {
        VerifyAccess(); while (!closed && !Describe().Visible) await mounted.Task.WaitAsync(token);
        if (closed) throw new PlaybackException(PlaybackError.Disposed);
    }
    internal void SetCornerRadius(double radius) { VerifyAccess(); picture.CornerRadius = new CornerRadius(Math.Max(0, radius)); }
    internal void VerifyAccess() { if (!queue.HasThreadAccess) throw new PlaybackException(PlaybackError.WrongThread); }
    internal void Enqueue(Action action) => queue.TryEnqueue(() => action());
    private void SurfaceLoaded(object sender, RoutedEventArgs args) => Changed(true);
    private void SurfaceUnloaded(object sender, RoutedEventArgs args) => Changed(true);
    private void SurfaceSized(object sender, SizeChangedEventArgs args) => Changed(false);
    private void SurfaceScaled(SwapChainPanel sender, object args) => Changed(true);
    private void RootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => Changed(true);
    private void WindowChanged(AppWindow sender, AppWindowChangedEventArgs args) { if (args.DidVisibilityChange || args.DidPresenterChange || args.DidPositionChange) Changed(true); }
    private void Changed(bool bump)
    {
        if (closed) return; if (bump) Interlocked.Increment(ref displayEpoch);
        var nextRoot = IsLoaded ? XamlRoot : null;
        if (!ReferenceEquals(root, nextRoot)) { if (root is not null) root.Changed -= RootChanged; root = nextRoot; if (root is not null) root.Changed += RootChanged; }
        AppWindow? nextHost = null;
        try { if (root is not null) { var id = root.ContentIslandEnvironment.AppWindowId; if (id.Value != 0) nextHost = AppWindow.GetFromWindowId(id); } } catch { }
        if (!ReferenceEquals(host, nextHost)) { if (host is not null) host.Changed -= WindowChanged; host = nextHost; if (host is not null) host.Changed += WindowChanged; }
        AttachSubclass(DisplayWindow); var previous = mounted; mounted = new(TaskCreationOptions.RunContinuationsAsynchronously); previous.TrySetResult(); TargetChanged?.Invoke(this, EventArgs.Empty);
    }
    private void StartWatcher()
    {
        try { watcher = DisplayArea.CreateWatcher(); watcher.Updated += WatcherChanged; watcher.Added += WatcherChanged; watcher.Removed += WatcherChanged; watcher.Start(); }
        catch { watcher = null; }
    }
    private void WatcherChanged(DisplayAreaWatcher sender, DisplayArea args) => Changed(true);
    private nint OnWindowMessage(nint hwnd, uint message, nuint wparam, nint lparam, nuint id, nuint data)
    { if (message == WmNcDestroy) DetachSubclass(); else if (!closed && message is WmDisplayChange or WmDpiChanged or WmSettingChange) { try { Changed(true); } catch { } } return DefSubclassProc(hwnd, message, wparam, lparam); }
    private void AttachSubclass(nint hwnd) { if (hwnd == subclassWindow) return; DetachSubclass(); if (hwnd != 0 && SetWindowSubclass(hwnd, subclassCallback, SubclassId, 0)) subclassWindow = hwnd; }
    private void DetachSubclass() { var hwnd = subclassWindow; if (hwnd == 0) return; subclassWindow = 0; try { RemoveWindowSubclass(hwnd, subclassCallback, SubclassId); } catch { } }
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate nint SubclassProc(nint hwnd, uint message, nuint wparam, nint lparam, nuint id, nuint data);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int SetSwapChainDelegate(nint panel, nint swapchain);
    [DllImport("comctl32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool SetWindowSubclass(nint hwnd, SubclassProc callback, nuint id, nuint data);
    [DllImport("comctl32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool RemoveWindowSubclass(nint hwnd, SubclassProc callback, nuint id);
    [DllImport("comctl32.dll")] private static extern nint DefSubclassProc(nint hwnd, uint message, nuint wparam, nint lparam);
    public void Dispose()
    {
        VerifyAccess(); if (closed) return; closed = true; DetachSubclass();
        try { BindSwapchain(0); } catch { if (swapchain != 0) { Marshal.Release(swapchain); swapchain = 0; } }
        Loaded -= SurfaceLoaded; Unloaded -= SurfaceUnloaded; SizeChanged -= SurfaceSized; picture.CompositionScaleChanged -= SurfaceScaled;
        if (root is not null) { root.Changed -= RootChanged; root = null; }
        if (host is not null) { host.Changed -= WindowChanged; host = null; }
        if (watcher is not null) { try { watcher.Updated -= WatcherChanged; watcher.Added -= WatcherChanged; watcher.Removed -= WatcherChanged; watcher.Stop(); } catch { } watcher = null; }
        Content = null; mounted.TrySetResult();
    }
}
