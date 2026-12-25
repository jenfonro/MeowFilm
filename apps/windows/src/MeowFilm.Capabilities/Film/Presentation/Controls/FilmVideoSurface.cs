using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;
using MeowFilm.Desktop;
using MeowFilm.Media;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

public sealed class FilmVideoSurface : Grid, IFilmVideoTarget, IDisposable
{
    private const int WmDisplayChange = 0x007E, WmDpiChanged = 0x02E0, WmSettingChange = 0x001A;
    private readonly DispatcherQueue queue;
    private readonly SwapChainPanel picture = new();
    private UIElement? controls;
    private XamlRoot? root;
    private AppWindow? host;
    private DesktopWindow? hostWindow;
    private nint swapchain;
    private volatile bool closed;
    private FilmSurfaceDescription latest = new(0, 0, 0, 1, 1, false, 0, 0);
    private TaskCompletionSource mounted = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public FilmVideoSurface()
    {
        queue = DispatcherQueue.GetForCurrentThread();
        Background = new SolidColorBrush(Colors.Black);
        AutomationProperties.SetName(this, "视频画面");
        Children.Add(picture);
        Loaded += SurfaceLoaded;
        Unloaded += SurfaceUnloaded;
        picture.SizeChanged += SurfaceSized;
        picture.CompositionScaleChanged += SurfaceScaled;
    }

    public UIElement? Content
    {
        get => controls;
        set
        {
            VerifyAccess();
            if (ReferenceEquals(controls, value)) return;
            if (controls is not null) Children.Remove(controls);
            controls = value;
            if (value is not null) Children.Add(value);
        }
    }

    public event EventHandler? TargetChanged;

    public FilmSurfaceDescription Describe() =>
        queue.HasThreadAccess && !closed ? ComputeAndStore() : Volatile.Read(ref latest);

    public Task BindSwapChainAsync(nint value)
    {
        if (queue.HasThreadAccess)
        {
            BindSwapchain(value);
            return Task.CompletedTask;
        }
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!queue.TryEnqueue(() =>
        {
            try { BindSwapchain(value); completion.TrySetResult(); }
            catch (Exception error) { completion.TrySetException(error); }
        }))
        {
            completion.TrySetException(new PlaybackException(PlaybackError.Disposed));
        }
        return completion.Task;
    }

    public async Task WaitForTargetAsync(CancellationToken token)
    {
        while (true)
        {
            var signal = Volatile.Read(ref mounted).Task;
            if (closed || Describe().Visible) break;
            await signal.WaitAsync(token);
        }
        if (closed) throw new PlaybackException(PlaybackError.Disposed);
    }

    private nint DisplayWindow
    {
        get
        {
            if (closed || !IsLoaded) return 0;
            if (hostWindow is { Handle: not 0 } w) return w.Handle;
            if (XamlRoot is not { } current) return 0;
            var id = current.ContentIslandEnvironment.AppWindowId;
            return id.Value == 0 ? 0 : Win32Interop.GetWindowFromWindowId(id);
        }
    }

    private FilmSurfaceDescription ComputeAndStore()
    {
        float x = float.IsFinite(picture.CompositionScaleX) && picture.CompositionScaleX > 0 ? picture.CompositionScaleX : 1;
        float y = float.IsFinite(picture.CompositionScaleY) && picture.CompositionScaleY > 0 ? picture.CompositionScaleY : 1;
        double dipWidth = Math.Max(0, picture.ActualWidth);
        double dipHeight = Math.Max(0, picture.ActualHeight);
        nint window = DisplayWindow;
        bool visible = !closed && window != 0 && IsLoaded && XamlRoot?.IsHostVisible == true && dipWidth > 0 && dipHeight > 0;
        var next = new FilmSurfaceDescription(
            window,
            visible ? Math.Clamp((int)Math.Ceiling(dipWidth * x), 1, 16384) : 0,
            visible ? Math.Clamp((int)Math.Ceiling(dipHeight * y), 1, 16384) : 0,
            x,
            y,
            visible,
            visible ? dipWidth : 0,
            visible ? dipHeight : 0);
        Volatile.Write(ref latest, next);
        return next;
    }

    private void BindSwapchain(nint value)
    {
        VerifyAccess();
        var nativePanel = ((WinRT.IWinRTObject)picture).NativeObject.ThisPtr;
        var iid = new Guid("63aad0b8-7c24-40ff-85a8-640d944cc325");
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(nativePanel, in iid, out var panel));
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

    private void VerifyAccess()
    {
        if (!queue.HasThreadAccess) throw new PlaybackException(PlaybackError.WrongThread);
    }

    private void SurfaceLoaded(object sender, RoutedEventArgs args) => Changed();
    private void SurfaceUnloaded(object sender, RoutedEventArgs args) => Changed();
    private void SurfaceSized(object sender, SizeChangedEventArgs args) => Changed();
    private void SurfaceScaled(SwapChainPanel sender, object args) => Changed();
    private void RootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => Changed();

    private void WindowChanged(AppWindow sender, AppWindowChangedEventArgs args)
    {
        if (args.DidVisibilityChange || args.DidPresenterChange || args.DidPositionChange)
            Changed();
    }

    private nint OnHostNativeMessage(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (!closed && message is WmDisplayChange or WmDpiChanged or WmSettingChange)
            Changed();
        return 0;
    }

    private void Changed()
    {
        if (closed) return;
        var nextRoot = IsLoaded ? XamlRoot : null;
        if (!ReferenceEquals(root, nextRoot))
        {
            if (root is not null) root.Changed -= RootChanged;
            root = nextRoot;
            if (root is not null) root.Changed += RootChanged;
        }
        AppWindow? nextHost = null;
        if (root is not null)
        {
            var id = root.ContentIslandEnvironment.AppWindowId;
            if (id.Value != 0) nextHost = AppWindow.GetFromWindowId(id);
        }
        if (!ReferenceEquals(host, nextHost))
        {
            if (host is not null) host.Changed -= WindowChanged;
            host = nextHost;
            if (host is not null) host.Changed += WindowChanged;
        }
        var nextWindow = IsLoaded ? DesktopWindow.GetWindow(this) : null;
        if (!ReferenceEquals(hostWindow, nextWindow))
        {
            if (hostWindow is not null) hostWindow.NativeMessage -= OnHostNativeMessage;
            hostWindow = nextWindow;
            if (hostWindow is not null) hostWindow.NativeMessage += OnHostNativeMessage;
        }

        ComputeAndStore();
        var nextMounted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var previous = Interlocked.Exchange(ref mounted, nextMounted);
        previous.TrySetResult();
        TargetChanged?.Invoke(this, EventArgs.Empty);
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int SetSwapChainDelegate(nint panel, nint swapchain);

    public void Dispose()
    {
        VerifyAccess();
        if (closed) return;
        closed = true;
        Volatile.Write(ref latest, new(0, 0, 0, 1, 1, false, 0, 0));
        try { BindSwapchain(0); }
        catch (Exception error)
        {
            if (DebugLog.IsEnabled)
                DebugLog.Warn(DebugCategories.FilmPlayback, "surface", "unbind.dispose_failed", error: error);
            if (swapchain != 0) { Marshal.Release(swapchain); swapchain = 0; }
        }
        Loaded -= SurfaceLoaded;
        Unloaded -= SurfaceUnloaded;
        picture.SizeChanged -= SurfaceSized;
        picture.CompositionScaleChanged -= SurfaceScaled;
        if (root is not null) { root.Changed -= RootChanged; root = null; }
        if (host is not null) { host.Changed -= WindowChanged; host = null; }
        if (hostWindow is not null) { hostWindow.NativeMessage -= OnHostNativeMessage; hostWindow = null; }
        Content = null;
        Volatile.Read(ref mounted).TrySetResult();
    }
}
