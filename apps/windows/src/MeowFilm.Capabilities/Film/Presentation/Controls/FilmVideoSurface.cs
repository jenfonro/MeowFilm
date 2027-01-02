using System.Numerics;
using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;
using MeowFilm.Desktop;
using MeowFilm.Media;
using Microsoft.UI;
using Microsoft.UI.Composition;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.UI;

namespace MeowFilm.Capabilities;

public sealed class FilmVideoSurface : Grid, IFilmVideoTarget, IDisposable
{
    private const int WmDisplayChange = 0x007E, WmDpiChanged = 0x02E0, WmSettingChange = 0x001A;
    private readonly DispatcherQueue queue;
    private readonly SwapChainPanel picture = new();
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
        Volatile.Read(ref mounted).TrySetResult();
    }
}

internal readonly record struct ShortVideoSlotChromeSnapshot(
    string Title,
    string TimeLabel,
    double Position,
    double Duration,
    double BufferedFraction,
    string RateLabel,
    bool Fullscreen,
    bool ControlsVisible,
    bool ShowLoading,
    string StatusText);

/// <summary>Read-only per-slot short-video chrome rendered inside each 3-slot video page.</summary>
internal sealed class ShortVideoSlotChrome : Grid
{
    private readonly Grid topBar;
    private readonly StackPanel bottomBar;
    private readonly TextBlock titleText;
    private readonly TextBlock timeText;
    private readonly TextBlock rateText;
    private readonly DesktopIcon fullscreenIcon;
    private readonly Grid seekTrack;
    private readonly Border cacheFill;
    private readonly Border playedFill;
    private readonly StackPanel loadingPanel;
    private readonly ProgressRing loadingSpinner;
    private readonly TextBlock loadingText;
    private double progressFraction;
    private double bufferedFraction;
    private bool showLoading;

    internal ShortVideoSlotChrome()
    {
        IsHitTestVisible = false;
        RequestedTheme = ElementTheme.Dark;
        AutomationProperties.SetAccessibilityView(this, AccessibilityView.Raw);

        var topBrush = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
        topBrush.GradientStops.Add(new GradientStop { Color = Color.FromArgb(0xD9, 0, 0, 0), Offset = 0 });
        topBrush.GradientStops.Add(new GradientStop { Color = Color.FromArgb(0x99, 0, 0, 0), Offset = 0.55 });
        topBrush.GradientStops.Add(new GradientStop { Color = Color.FromArgb(0x00, 0, 0, 0), Offset = 1 });

        topBar = new Grid
        {
            VerticalAlignment = VerticalAlignment.Top,
            Padding = new Thickness(14, 12, 14, 12),
            ColumnSpacing = 10,
            Background = topBrush
        };
        topBar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        topBar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var backHost = new Border { Width = 40, Height = 40, VerticalAlignment = VerticalAlignment.Center };
        backHost.Child = new DesktopIcon
        {
            Kind = DesktopIconKind.ChevronLeft,
            Size = 22,
            Foreground = DesktopVisual.Brush("#EBFFFFFF"),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        titleText = new TextBlock
        {
            Foreground = DesktopVisual.Brush("#EBFFFFFF"),
            FontSize = 16,
            FontWeight = FontWeights.Normal,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center
        };
        Grid.SetColumn(titleText, 1);
        topBar.Children.Add(backHost);
        topBar.Children.Add(titleText);

        var bottomBrush = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
        bottomBrush.GradientStops.Add(new GradientStop { Color = Color.FromArgb(0x00, 0, 0, 0), Offset = 0 });
        bottomBrush.GradientStops.Add(new GradientStop { Color = Color.FromArgb(0x99, 0, 0, 0), Offset = 0.45 });
        bottomBrush.GradientStops.Add(new GradientStop { Color = Color.FromArgb(0xE0, 0, 0, 0), Offset = 1 });

        bottomBar = new StackPanel
        {
            VerticalAlignment = VerticalAlignment.Bottom,
            Padding = new Thickness(14, 12, 14, 12),
            Spacing = 12,
            Background = bottomBrush
        };

        var controlsGrid = new Grid { ColumnSpacing = 12 };
        controlsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        controlsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        controlsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        timeText = new TextBlock
        {
            Foreground = DesktopVisual.Brush("#D1FFFFFF"),
            FontSize = 12,
            FontWeight = FontWeights.Normal,
            VerticalAlignment = VerticalAlignment.Center,
            Text = "0:00 / 0:00"
        };
        Typography.SetNumeralAlignment(timeText, FontNumeralAlignment.Tabular);

        rateText = new TextBlock
        {
            Foreground = DesktopVisual.Brush("#EBFFFFFF"),
            FontSize = 12,
            FontWeight = FontWeights.Normal,
            VerticalAlignment = VerticalAlignment.Center,
            Text = "1×"
        };
        var ratePill = new Border
        {
            Height = 30,
            Padding = new Thickness(12, 0, 12, 0),
            CornerRadius = new CornerRadius(15),
            Background = DesktopVisual.Brush("#14FFFFFF"),
            BorderBrush = DesktopVisual.Brush("#20FFFFFF"),
            BorderThickness = new Thickness(1),
            Child = rateText
        };
        Grid.SetColumn(ratePill, 1);

        fullscreenIcon = new DesktopIcon
        {
            Kind = DesktopIconKind.Fullscreen,
            Size = 15,
            Foreground = DesktopVisual.Brush("#EBFFFFFF"),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        var fullscreenPill = new Border
        {
            Width = 30,
            Height = 30,
            CornerRadius = new CornerRadius(15),
            Background = DesktopVisual.Brush("#14FFFFFF"),
            BorderBrush = DesktopVisual.Brush("#24FFFFFF"),
            BorderThickness = new Thickness(1),
            Child = fullscreenIcon
        };
        Grid.SetColumn(fullscreenPill, 2);

        controlsGrid.Children.Add(timeText);
        controlsGrid.Children.Add(ratePill);
        controlsGrid.Children.Add(fullscreenPill);

        seekTrack = new Grid { Height = 12, VerticalAlignment = VerticalAlignment.Center };
        var rail = new Border
        {
            Height = 4,
            CornerRadius = new CornerRadius(2),
            Background = DesktopVisual.Brush("#40FFFFFF"),
            VerticalAlignment = VerticalAlignment.Center
        };
        cacheFill = new Border
        {
            Height = 4,
            CornerRadius = new CornerRadius(2),
            Background = DesktopVisual.Brush("#99FFFFFF"),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Width = 0
        };
        playedFill = new Border
        {
            Height = 4,
            CornerRadius = new CornerRadius(2),
            Background = Application.Current?.Resources.TryGetValue("MeowFilm.Brush.Accent", out var accent) == true && accent is Brush accentBrush
                ? accentBrush : DesktopVisual.Brush("#FF2563EB"),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Width = 0
        };
        seekTrack.Children.Add(rail);
        seekTrack.Children.Add(cacheFill);
        seekTrack.Children.Add(playedFill);
        seekTrack.SizeChanged += (_, _) => UpdateProgressBars();

        bottomBar.Children.Add(controlsGrid);
        bottomBar.Children.Add(seekTrack);

        loadingSpinner = new ProgressRing
        {
            Width = 20,
            Height = 20,
            HorizontalAlignment = HorizontalAlignment.Center,
            IsActive = false
        };
        loadingText = new TextBlock
        {
            Foreground = DesktopVisual.Brush("#F5F8FAFC"),
            FontSize = 15,
            FontWeight = FontWeights.Normal,
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 10, 0, 0)
        };
        loadingPanel = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Center,
            MaxWidth = 520,
            Margin = new Thickness(24, 0, 24, 0),
            Visibility = Visibility.Collapsed
        };
        loadingPanel.Children.Add(loadingSpinner);
        loadingPanel.Children.Add(loadingText);

        Children.Add(loadingPanel);
        Children.Add(topBar);
        Children.Add(bottomBar);
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) => SyncSpinnerActive());
    }

    internal string CurrentTitle => titleText.Text;

    internal void Apply(ShortVideoSlotChromeSnapshot snapshot)
    {
        if (!string.Equals(titleText.Text, snapshot.Title, StringComparison.Ordinal))
            titleText.Text = snapshot.Title;
        if (!string.Equals(timeText.Text, snapshot.TimeLabel, StringComparison.Ordinal))
            timeText.Text = snapshot.TimeLabel;
        if (!string.Equals(rateText.Text, snapshot.RateLabel, StringComparison.Ordinal))
            rateText.Text = snapshot.RateLabel;
        fullscreenIcon.Kind = snapshot.Fullscreen ? DesktopIconKind.ExitFullscreen : DesktopIconKind.Fullscreen;
        double opacity = snapshot.ControlsVisible ? 1 : 0;
        topBar.Opacity = opacity;
        bottomBar.Opacity = opacity;
        progressFraction = snapshot.Duration > 0 && double.IsFinite(snapshot.Position) && double.IsFinite(snapshot.Duration)
            ? Math.Clamp(snapshot.Position / snapshot.Duration, 0, 1) : 0;
        bufferedFraction = double.IsFinite(snapshot.BufferedFraction) ? Math.Clamp(snapshot.BufferedFraction, 0, 1) : 0;
        showLoading = snapshot.ShowLoading;
        loadingPanel.Visibility = showLoading ? Visibility.Visible : Visibility.Collapsed;
        loadingText.Text = snapshot.StatusText;
        SyncSpinnerActive();
        UpdateProgressBars();
    }

    internal void SetLoadingSuppressed()
    {
        showLoading = false;
        loadingPanel.Visibility = Visibility.Collapsed;
        loadingSpinner.IsActive = false;
    }

    private void SyncSpinnerActive() => loadingSpinner.IsActive = showLoading && Visibility == Visibility.Visible;

    private void UpdateProgressBars()
    {
        double width = seekTrack.ActualWidth;
        if (width <= 0) return;
        cacheFill.Width = Math.Clamp(bufferedFraction, 0, 1) * width;
        playedFill.Width = Math.Clamp(progressFraction, 0, 1) * width;
    }
}

/// <summary>Zero-SwapChain-migration 3-slot stage hosting video surfaces and per-page chrome.</summary>
internal sealed class FilmVideoStage : Grid, IDisposable
{
    private sealed class SlotPanel : Grid
    {
        internal readonly FilmVideoSurface Surface = new();
        internal readonly ShortVideoSlotChrome Chrome = new() { Visibility = Visibility.Collapsed };
        private readonly Visual visual;

        internal SlotPanel()
        {
            HorizontalAlignment = HorizontalAlignment.Stretch;
            VerticalAlignment = VerticalAlignment.Stretch;
            IsHitTestVisible = false;
            Background = new SolidColorBrush(Colors.Black);
            Children.Add(Surface);
            Children.Add(Chrome);
            ElementCompositionPreview.SetIsTranslationEnabled(this, true);
            visual = ElementCompositionPreview.GetElementVisual(this);
            visual.Properties.InsertVector3("Translation", Vector3.Zero);
        }

        internal void SetTranslationY(float y) =>
            visual.Properties.InsertVector3("Translation", new Vector3(0, y, 0));
    }

    private readonly FilmPlayback media;
    private readonly Grid stageTrack = new()
    {
        HorizontalAlignment = HorizontalAlignment.Stretch,
        VerticalAlignment = VerticalAlignment.Stretch
    };
    private readonly SlotPanel[] slots;
    private SlotPanel logicalPrevious, logicalCurrent, logicalNext;
    private SlotPanel visualPrevious, visualCurrent, visualNext;
    private readonly Visual stageVisual;
    private readonly Visual stageTrackVisual;
    private CompositionClip? stageClip;
    private bool shortVideoMode;
    private bool disposed;

    internal FilmVideoStage(FilmPlayback media)
    {
        this.media = media;
        HorizontalAlignment = HorizontalAlignment.Stretch;
        VerticalAlignment = VerticalAlignment.Stretch;
        Background = new SolidColorBrush(Colors.Black);
        IsHitTestVisible = false;

        slots = [new SlotPanel(), new SlotPanel(), new SlotPanel()];
        logicalPrevious = visualPrevious = slots[0];
        logicalCurrent = visualCurrent = slots[1];
        logicalNext = visualNext = slots[2];
        foreach (var slot in slots) stageTrack.Children.Add(slot);
        Children.Add(stageTrack);
        UpdateSlotZOrder();

        visualPrevious.Visibility = Visibility.Collapsed;
        visualNext.Visibility = Visibility.Collapsed;
        visualCurrent.Visibility = Visibility.Visible;
        stageVisual = ElementCompositionPreview.GetElementVisual(this);
        ElementCompositionPreview.SetIsTranslationEnabled(stageTrack, true);
        stageTrackVisual = ElementCompositionPreview.GetElementVisual(stageTrack);
        stageTrackVisual.Properties.InsertVector3("Translation", Vector3.Zero);
        SizeChanged += (_, _) => { if (shortVideoMode) LayoutVisualSlots(); };
        Loaded += (_, _) => { if (shortVideoMode) LayoutVisualSlots(); };
        media.AttachTargets(logicalCurrent.Surface, null, null);
    }

    internal bool ShortVideoMode => shortVideoMode;
    internal float StageOffsetY =>
        stageTrackVisual.Properties.TryGetVector3("Translation", out var value) == CompositionGetValueStatus.Succeeded
            ? value.Y
            : 0f;
    internal bool IsCurrentSlotChromeVisible => visualCurrent.Chrome.Visibility == Visibility.Visible;
    internal string CurrentSlotTitle => visualCurrent.Chrome.CurrentTitle;
    internal string PreviousSlotTitle => visualPrevious.Chrome.CurrentTitle;
    internal string NextSlotTitle => visualNext.Chrome.CurrentTitle;

    internal void SetShortVideoMode(bool enabled)
    {
        if (disposed || shortVideoMode == enabled) return;
        shortVideoMode = enabled;
        SetStageOffsetY(0f);
        visualPrevious = logicalPrevious;
        visualCurrent = logicalCurrent;
        visualNext = logicalNext;
        UpdateSlotZOrder();
        if (enabled)
        {
            stageClip ??= stageVisual.Compositor.CreateInsetClip();
            stageVisual.Clip = stageClip;
            foreach (var slot in slots) slot.Visibility = Visibility.Visible;
            visualCurrent.Chrome.SetLoadingSuppressed();
            visualCurrent.Chrome.Visibility = Visibility.Collapsed;
            visualPrevious.Chrome.Visibility = Visibility.Collapsed;
            visualNext.Chrome.Visibility = Visibility.Collapsed;
            LayoutVisualSlots();
            media.AttachTargets(logicalCurrent.Surface, logicalPrevious.Surface, logicalNext.Surface);
        }
        else
        {
            stageVisual.Clip = null;
            foreach (var slot in slots)
            {
                slot.Chrome.SetLoadingSuppressed();
                slot.Chrome.Visibility = Visibility.Collapsed;
                slot.SetTranslationY(0f);
            }
            visualPrevious.Visibility = Visibility.Collapsed;
            visualNext.Visibility = Visibility.Collapsed;
            visualCurrent.Visibility = Visibility.Visible;
            media.AttachTargets(logicalCurrent.Surface, null, null);
        }
    }

    internal void BeginVisualTransition(ShortVideoSlotChromeSnapshot currentSnapshot,
        ShortVideoSlotChromeSnapshot? previousSnapshot, ShortVideoSlotChromeSnapshot? nextSnapshot)
    {
        if (disposed || !shortVideoMode) return;
        LayoutVisualSlots();
        visualCurrent.Chrome.Apply(currentSnapshot);
        visualCurrent.Chrome.Visibility = Visibility.Visible;
        ApplyNeighborChrome(visualPrevious, previousSnapshot);
        ApplyNeighborChrome(visualNext, nextSnapshot);
    }

    internal void BeginLogicalRotation(int direction)
    {
        if (disposed || !shortVideoMode || direction == 0) return;
        if (direction > 0)
            (logicalPrevious, logicalCurrent, logicalNext) = (logicalCurrent, logicalNext, logicalPrevious);
        else
            (logicalPrevious, logicalCurrent, logicalNext) = (logicalNext, logicalPrevious, logicalCurrent);
        media.AttachTargets(logicalCurrent.Surface, logicalPrevious.Surface, logicalNext.Surface);
    }

    internal void CompleteVisualNormalization(ShortVideoSlotChromeSnapshot? retiredCurrentSnapshot = null)
    {
        if (disposed) return;
        SetStageOffsetY(0f);
        var oldCurrent = visualCurrent;
        if (retiredCurrentSnapshot is { } retired && !ReferenceEquals(oldCurrent, logicalCurrent))
        {
            oldCurrent.Chrome.Apply(retired);
            oldCurrent.Chrome.Visibility = Visibility.Visible;
        }
        visualPrevious = logicalPrevious;
        visualCurrent = logicalCurrent;
        visualNext = logicalNext;
        UpdateSlotZOrder();
        visualCurrent.Chrome.SetLoadingSuppressed();
        visualCurrent.Chrome.Visibility = Visibility.Collapsed;
        if (shortVideoMode) LayoutVisualSlots();
    }

    internal void CancelVisualTransition()
    {
        if (disposed) return;
        SetStageOffsetY(0f);
        visualCurrent.Chrome.SetLoadingSuppressed();
        visualCurrent.Chrome.Visibility = Visibility.Collapsed;
        if (shortVideoMode) LayoutVisualSlots();
    }

    internal void SetStageOffsetY(float offset)
    {
        stageTrackVisual.StopAnimation("Translation");
        stageTrackVisual.Properties.InsertVector3("Translation", new Vector3(0, offset, 0));
    }

    internal async Task AnimateStageOffsetYAsync(float offset, int durationMs, CancellationToken token)
    {
        var compositor = stageTrackVisual.Compositor;
        using var animation = compositor.CreateVector3KeyFrameAnimation();
        animation.InsertKeyFrame(1f, new Vector3(0, offset, 0),
            compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, 1f), new Vector2(.36f, 1f)));
        animation.Duration = TimeSpan.FromMilliseconds(Math.Clamp(durationMs, 110, 240));
        using var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
        var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        batch.Completed += Completed;
        stageTrackVisual.StartAnimation("Translation", animation);
        batch.End();
        try
        {
            await finished.Task.WaitAsync(token);
            token.ThrowIfCancellationRequested();
            SetStageOffsetY(offset);
        }
        finally { batch.Completed -= Completed; }
        void Completed(object sender, CompositionBatchCompletedEventArgs args) => finished.TrySetResult();
    }

    private void UpdateSlotZOrder()
    {
        Canvas.SetZIndex(visualPrevious, 0);
        Canvas.SetZIndex(visualNext, 0);
        Canvas.SetZIndex(visualCurrent, 1);
    }

    private void LayoutVisualSlots()
    {
        float height = (float)Math.Max(1, ActualHeight);
        visualPrevious.SetTranslationY(-height);
        visualCurrent.SetTranslationY(0f);
        visualNext.SetTranslationY(height);
    }

    private static void ApplyNeighborChrome(SlotPanel slot, ShortVideoSlotChromeSnapshot? snapshot)
    {
        if (snapshot is { } value)
        {
            slot.Chrome.Apply(value);
            slot.Chrome.Visibility = Visibility.Visible;
        }
        else
        {
            slot.Chrome.SetLoadingSuppressed();
            slot.Chrome.Visibility = Visibility.Collapsed;
        }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        SetStageOffsetY(0f);
        stageVisual.Clip = null;
        stageClip?.Dispose();
        stageClip = null;
        media.AttachTargets(null, null, null);
        foreach (var slot in slots)
        {
            slot.Chrome.SetLoadingSuppressed();
            slot.Surface.Dispose();
        }
    }
}
