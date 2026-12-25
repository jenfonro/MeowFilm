using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Windows.Graphics;

namespace MeowFilm.Desktop;

/// <summary>
/// Single-window native caption owner using OverlappedPresenter.SetBorderAndTitleBar(true, false)
/// and InputNonClientPointerSource for non-client drag, top-edge resize, and interactive passthrough.
/// </summary>
public sealed class NativeCaption : IDisposable
{
    private readonly DesktopWindow window;
    private readonly AppWindow appWindow;
    private readonly FrameworkElement titleBar;
    private readonly Func<bool> isHeaderCovered;
    private readonly Func<bool> isModalOpen;
    private readonly FrameworkElement[] headerControls;
    private readonly FrameworkElement[] overlayControls;
    private readonly Func<IReadOnlyList<FrameworkElement>>? dynamicControls;
    private readonly HashSet<FrameworkElement> subscribedDynamicControls = [];
    private readonly InputNonClientPointerSource nonClientInput;
    private XamlRoot? root;
    private bool queued, disposed, resizing;

    private RectInt32[]? topBorderRegions, captionRegions, passthroughRegions;
    private PassthroughControlSnapshot[] passthroughControls = [];
    private int captionHeightPx;
    private int resizeBorderPx = 6;

    internal sealed record PassthroughControlSnapshot(
        string? Name,
        string Type,
        string? AutomationName,
        RectInt32 Bounds);

    internal NativeCaption(
        DesktopWindow window,
        FrameworkElement titleBar,
        Func<bool> isHeaderCovered,
        Func<bool> isModalOpen,
        FrameworkElement[] headerControls,
        FrameworkElement[] overlayControls,
        Func<IReadOnlyList<FrameworkElement>>? dynamicControls = null)
    {
        this.window = window;
        appWindow = window.AppWindow;
        this.titleBar = titleBar;
        this.isHeaderCovered = isHeaderCovered;
        this.isModalOpen = isModalOpen;
        this.headerControls = headerControls;
        this.overlayControls = overlayControls;
        this.dynamicControls = dynamicControls;

        if (appWindow.Presenter is OverlappedPresenter presenter)
            presenter.SetBorderAndTitleBar(hasBorder: true, hasTitleBar: false);

        nonClientInput = InputNonClientPointerSource.GetForWindowId(appWindow.Id);

        titleBar.SizeChanged += Changed;
        titleBar.Loaded += Loaded;
        foreach (var control in headerControls.Concat(overlayControls))
        {
            control.SizeChanged += Changed;
            control.Loaded += ControlLoaded;
            if (control is DesktopPageHeader pageHeader)
            {
                pageHeader.ContributionChanged += HeaderChanged;
                pageHeader.InteractiveRegionsChanged += HeaderChanged;
            }
        }
        appWindow.Changed += WindowChanged;
        window.NativeMessage += NativeMessage;
        window.Closed += OnWindowClosed;
        Update();
    }

    private void OnWindowClosed(object sender, WindowEventArgs args) => Dispose();

    internal void Refresh() => QueueUpdate();

    internal void RefreshImmediate()
    {
        if (disposed || window.IsWindowClosingOrClosed) return;
        queued = false;
        Update();
    }

    internal (RectInt32[] Caption, RectInt32[] Passthrough) InspectRegions() => (captionRegions ?? [], passthroughRegions ?? []);

    internal object InspectDebugState()
    {
        static object[] ToRects(RectInt32[]? rects) => rects is null
            ? []
            : rects.Select(r => (object)new { x = r.X, y = r.Y, width = r.Width, height = r.Height }).ToArray();
        return new
        {
            captionHeightPx, resizeBorderPx,
            isFullSurfaceOpen = isHeaderCovered() || isModalOpen(),
            captionRects = ToRects(captionRegions),
            passthroughRects = ToRects(passthroughRegions),
            appliedTopBorderRects = ToRects(nonClientInput.GetRegionRects(NonClientRegionKind.TopBorder)),
            appliedCaptionRects = ToRects(nonClientInput.GetRegionRects(NonClientRegionKind.Caption)),
            appliedPassthroughRects = ToRects(nonClientInput.GetRegionRects(NonClientRegionKind.Passthrough)),
            passthroughControls = passthroughControls.Select(c => new
            {
                name = c.Name, type = c.Type, automationName = c.AutomationName,
                x = c.Bounds.X, y = c.Bounds.Y, width = c.Bounds.Width, height = c.Bounds.Height
            }).ToArray(),
            childHwnds = NativeWin32.EnumerateChildHwnds(window.Handle).Select(c => new
            {
                hwnd = c.Hwnd, className = c.ClassName, visible = c.Visible, subclassed = c.Subclassed,
                x = c.X, y = c.Y, width = c.Width, height = c.Height
            }).ToArray()
        };
    }

    internal int CaptionHeightPx => captionHeightPx;

    private void Loaded(object sender, RoutedEventArgs args)
    {
        foreach (var control in subscribedDynamicControls)
        {
            control.SizeChanged -= Changed;
            control.Loaded -= ControlLoaded;
        }
        subscribedDynamicControls.Clear();
        if (root is not null) root.Changed -= RootChanged;
        root = titleBar.XamlRoot;
        if (root is not null) root.Changed += RootChanged;
        QueueUpdate();
    }

    private void Changed(object sender, SizeChangedEventArgs args) => QueueUpdate();
    private void ControlLoaded(object sender, RoutedEventArgs args) => QueueUpdate();
    private void HeaderChanged(object? sender, EventArgs args) => QueueUpdate();

    private nint NativeMessage(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (message == 0x0231) resizing = true;
        else if (message == 0x0232)
        {
            resizing = false;
            QueueUpdate();
        }
        return 0;
    }

    private void WindowChanged(AppWindow sender, AppWindowChangedEventArgs args)
    {
        if (disposed || window.IsWindowClosingOrClosed) return;
        if (args.DidSizeChange || args.DidPresenterChange || args.DidVisibilityChange)
            QueueUpdate();
    }

    private void RootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => QueueUpdate();

    private void QueueUpdate()
    {
        if (queued || disposed || resizing || window.IsWindowClosingOrClosed) return;
        queued = titleBar.DispatcherQueue.TryEnqueue(() =>
        {
            queued = false;
            if (!disposed && !resizing && !window.IsWindowClosingOrClosed) Update();
        });
    }

    private void Update()
    {
        if (disposed || resizing || window.IsWindowClosingOrClosed || titleBar.XamlRoot is null) return;
        double scale = titleBar.XamlRoot.RasterizationScale;
        resizeBorderPx = Math.Max(6, (int)Math.Ceiling(6 * scale));

        int totalWidthPx = appWindow.ClientSize.Width;
        if (totalWidthPx <= 0) totalWidthPx = (int)Math.Ceiling(window.Root.ActualWidth * scale);
        int totalHeightPx = appWindow.ClientSize.Height;
        if (totalHeightPx <= 0) totalHeightPx = (int)Math.Ceiling(window.Root.ActualHeight * scale);

        int computedCaptionHeight = Math.Max(1, (int)Math.Ceiling(Math.Max(64d, titleBar.ActualHeight) * scale));
        captionHeightPx = computedCaptionHeight;

        if (isModalOpen())
        {
            passthroughControls = [];
            RectInt32[] fullClient = totalWidthPx > 0 && totalHeightPx > 0
                ? [new RectInt32(0, 0, totalWidthPx, totalHeightPx)]
                : [];
            SyncRegion(NonClientRegionKind.TopBorder, ref topBorderRegions, []);
            SyncRegion(NonClientRegionKind.Caption, ref captionRegions, []);
            SyncRegion(NonClientRegionKind.Passthrough, ref passthroughRegions, fullClient);
            return;
        }

        bool isNormal = window.CachedWindowState == DesktopWindowState.Normal;
        int captionTopPx = isNormal && computedCaptionHeight > resizeBorderPx ? resizeBorderPx : 0;
        RectInt32[] nextTopBorder = isNormal && totalWidthPx > 0 && captionTopPx > 0
            ? [new RectInt32(0, 0, totalWidthPx, captionTopPx)]
            : [];
        RectInt32[] nextCaption = totalWidthPx > 0 && computedCaptionHeight > captionTopPx
            ? [new RectInt32(0, captionTopPx, totalWidthPx, computedCaptionHeight - captionTopPx)]
            : [];

        var extra = (dynamicControls?.Invoke() ?? []).ToArray();
        foreach (var removed in subscribedDynamicControls.Except(extra).ToArray())
        {
            removed.SizeChanged -= Changed;
            removed.Loaded -= ControlLoaded;
            subscribedDynamicControls.Remove(removed);
        }
        foreach (var added in extra)
        {
            if (subscribedDynamicControls.Add(added))
            {
                added.SizeChanged += Changed;
                added.Loaded += ControlLoaded;
            }
        }
        IEnumerable<FrameworkElement> activeControls = isHeaderCovered()
            ? overlayControls.Concat(extra)
            : headerControls.Concat(overlayControls).Concat(extra);

        var nextControls = new List<PassthroughControlSnapshot>();
        var nextPassthrough = new List<RectInt32>();
        foreach (var rootControl in activeControls)
        {
            if (!rootControl.IsLoaded || !DesktopVisual.IsVisible(rootControl)) continue;
            foreach (var control in ResolveInteractiveTargets(rootControl))
            {
                if (!control.IsLoaded || !ReferenceEquals(control.XamlRoot, titleBar.XamlRoot) ||
                    !DesktopVisual.IsVisible(control) ||
                    control.ActualWidth <= 0 || control.ActualHeight <= 0)
                    continue;
                var bounds = control.TransformToVisual(window.Root)
                    .TransformBounds(new Windows.Foundation.Rect(0, 0, control.ActualWidth, control.ActualHeight));
                var rect = new RectInt32(
                    (int)Math.Floor(bounds.X * scale),
                    (int)Math.Floor(bounds.Y * scale),
                    (int)Math.Ceiling(bounds.Width * scale),
                    (int)Math.Ceiling(bounds.Height * scale));
                if (rect.Width <= 0 || rect.Height <= 0) continue;
                if (rect.Y >= computedCaptionHeight || rect.Y + rect.Height <= 0) continue;
                nextPassthrough.Add(rect);
                string? name = string.IsNullOrWhiteSpace(control.Name) ? null : control.Name;
                string? autoName = AutomationProperties.GetName(control);
                nextControls.Add(new PassthroughControlSnapshot(
                    name,
                    control.GetType().Name,
                    string.IsNullOrWhiteSpace(autoName) ? null : autoName,
                    rect));
            }
        }
        passthroughControls = nextControls.ToArray();
        if (totalWidthPx > 0 && totalHeightPx > computedCaptionHeight)
            nextPassthrough.Add(new RectInt32(0, computedCaptionHeight, totalWidthPx, totalHeightPx - computedCaptionHeight));

        SyncRegion(NonClientRegionKind.TopBorder, ref topBorderRegions, nextTopBorder);
        SyncRegion(NonClientRegionKind.Caption, ref captionRegions, nextCaption);
        SyncRegion(NonClientRegionKind.Passthrough, ref passthroughRegions, nextPassthrough.ToArray());
    }

    private void SyncRegion(NonClientRegionKind kind, ref RectInt32[]? current, RectInt32[] next)
    {
        if (disposed || window.IsWindowClosingOrClosed) return;
        if (current is not null && current.SequenceEqual(next)) return;
        current = next;
        nonClientInput.SetRegionRects(kind, next);
    }

    private static IEnumerable<FrameworkElement> ResolveInteractiveTargets(FrameworkElement rootControl) => rootControl switch
    {
        DesktopPageHeader pageHeader => pageHeader.CaptionInteractiveRegions,
        DesktopModalHost modalHost => modalHost.ActiveContent is { } active ? [active] : [],
        _ => [rootControl]
    };

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        window.Closed -= OnWindowClosed;
        titleBar.SizeChanged -= Changed;
        titleBar.Loaded -= Loaded;
        window.NativeMessage -= NativeMessage;
        foreach (var control in headerControls.Concat(overlayControls))
        {
            control.SizeChanged -= Changed;
            control.Loaded -= ControlLoaded;
            if (control is DesktopPageHeader pageHeader)
            {
                pageHeader.ContributionChanged -= HeaderChanged;
                pageHeader.InteractiveRegionsChanged -= HeaderChanged;
            }
        }
        foreach (var control in subscribedDynamicControls)
        {
            control.SizeChanged -= Changed;
            control.Loaded -= ControlLoaded;
        }
        subscribedDynamicControls.Clear();
        if (root is not null)
        {
            root.Changed -= RootChanged;
            root = null;
        }
        if (!window.IsWindowClosingOrClosed)
        {
            appWindow.Changed -= WindowChanged;
            nonClientInput.ClearRegionRects(NonClientRegionKind.TopBorder);
            nonClientInput.ClearRegionRects(NonClientRegionKind.Caption);
            nonClientInput.ClearRegionRects(NonClientRegionKind.Passthrough);
        }
    }
}
