using Microsoft.UI.Xaml;
using Windows.Foundation;

namespace MeowFilm.Desktop;

// One-shot viewport admission + host/ancestor visibility.
// Subscribes WinUI EffectiveViewportChanged only while active and unadmitted,
// unsubscribing immediately upon first viewport entry so scrolling incurs zero per-frame callbacks.
public sealed class DesktopViewport : IDisposable
{
    private readonly FrameworkElement element;
    private readonly Action changed;
    private readonly IDisposable visibility;
    private bool active, tracking, ready, hostControlled, disposed;

    public bool IsVisible { get; private set; }
    public bool Admitted { get; private set; }

    public DesktopViewport(FrameworkElement element, Action changed, bool active = true)
    {
        this.element = element;
        this.changed = changed;
        this.active = active;
        element.Unloaded += OnUnloaded;
        visibility = DesktopVisual.ObserveVisibility(element, value =>
        {
            if (hostControlled || disposed) return;
            IsVisible = value;
            if (!ready) return;
            Sync(this.active);
            this.changed();
        });
        ready = true;
        Sync(active);
    }

    public void SetHostVisible(bool visible)
    {
        if (disposed) return;
        hostControlled = true;
        if (IsVisible == visible) return;
        IsVisible = visible;
        Sync(active);
        changed();
    }

    public void Reset(bool active = true)
    {
        Admitted = false;
        Sync(active);
    }

    public void Sync(bool active)
    {
        if (disposed) return;
        this.active = active;
        if (!active || !element.IsLoaded)
        {
            if (!active) Admitted = false;
            SetTracking(active && !Admitted);
            return;
        }
        SetTracking(!Admitted);
    }

    private void SetTracking(bool want)
    {
        if (want && !tracking)
        {
            element.EffectiveViewportChanged += OnViewportChanged;
            if (!element.IsLoaded) element.Loaded += OnLoaded;
            tracking = true;
        }
        else if (!want && tracking)
        {
            element.EffectiveViewportChanged -= OnViewportChanged;
            element.Loaded -= OnLoaded;
            tracking = false;
        }
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        element.Loaded -= OnLoaded;
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (element.IsLoaded) { Sync(active); return; }
        Admitted = false;
        if (tracking) { element.Loaded -= OnLoaded; element.Loaded += OnLoaded; }
    }

    private void OnViewportChanged(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        if (disposed || Admitted || !active || !element.IsLoaded || !IsVisible ||
            element.ActualWidth <= 0 || element.ActualHeight <= 0)
            return;
        var visible = args.EffectiveViewport;
        visible.Intersect(new Rect(0, 0, element.ActualWidth, element.ActualHeight));
        if (visible.IsEmpty || visible.Width <= 0 || visible.Height <= 0) return;
        Admitted = true;
        SetTracking(false);
        changed();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        SetTracking(false);
        element.Unloaded -= OnUnloaded;
        visibility.Dispose();
    }
}
