using System.Diagnostics;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

internal sealed class MusicQueueFlyAnimator(Func<MusicPlayerView?> getPlayer) : IDisposable
{
    private const double DurationMs = 420.0;
    private const double ElementSize = 24.0;
    private const double HalfElementSize = ElementSize / 2.0;

    private sealed class Flight(
        Canvas overlay,
        MusicPlayerView player,
        FrameworkElement target,
        Grid element,
        CompositeTransform transform,
        Point start,
        Point control,
        Point end,
        long startTimestamp)
    {
        internal Canvas Overlay { get; } = overlay;
        internal MusicPlayerView Player { get; } = player;
        internal FrameworkElement Target { get; } = target;
        internal Grid Element { get; } = element;
        internal CompositeTransform Transform { get; } = transform;
        internal Point Start { get; } = start;
        internal Point Control { get; } = control;
        internal Point End { get; } = end;
        internal long StartTimestamp { get; } = startTimestamp;
    }

    private readonly List<Flight> flights = [];
    private readonly HashSet<Canvas> observedOverlays = [];
    private bool rendering;
    private bool disposed;

    internal void AnimateFrom(FrameworkElement? source)
    {
        if (disposed || source is not { IsLoaded: true }) return;
        if (!DesktopVisual.IsVisible(source) || !DesktopVisual.IsPresentationVisible(source)) return;
        if (source.ActualWidth <= 0 || source.ActualHeight <= 0) return;
        if (!DesktopVisual.CanAnimate(source)) return;
        if (getPlayer() is not { } player || player.ActiveQueueButton is not { } target) return;
        if (source.XamlRoot is null || !ReferenceEquals(source.XamlRoot, target.XamlRoot)) return;
        if (DesktopVisual.FindOverlayCanvas(source) is not { IsLoaded: true } overlay) return;
        double width = overlay.ActualWidth, height = overlay.ActualHeight;
        if (width <= 0 || height <= 0) return;

        Point start, end;
        try
        {
            start = source.TransformToVisual(overlay).TransformPoint(new Point(source.ActualWidth / 2.0, source.ActualHeight / 2.0));
            end = target.TransformToVisual(overlay).TransformPoint(new Point(target.ActualWidth / 2.0, target.ActualHeight / 2.0));
        }
        catch (ArgumentException)
        {
            return;
        }

        if (!IsFinitePoint(start) || !IsFinitePoint(end)) return;
        if (start.X < -44 || start.X > width + 44 || start.Y < -44 || start.Y > height + 44) return;
        if (end.X < 0 || end.X > width || end.Y < 0 || end.Y > height) return;

        double dx = end.X - start.X;
        double dy = end.Y - start.Y;
        double lift = Math.Clamp(double.Hypot(dx, dy) * 0.22, 44.0, 120.0);
        var control = new Point(start.X + dx * 0.35, Math.Min(start.Y, end.Y) - lift);

        var foreground = (Brush)DesktopVisual.Resource(source, "MeowFilm.Brush.Text");
        var transform = new CompositeTransform();
        var element = new Grid
        {
            Width = ElementSize,
            Height = ElementSize,
            IsHitTestVisible = false,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = transform,
            Children =
            {
                new DesktopIcon
                {
                    Kind = DesktopIconKind.Add,
                    Size = 16,
                    Foreground = foreground,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                }
            }
        };
        Canvas.SetLeft(element, start.X - HalfElementSize);
        Canvas.SetTop(element, start.Y - HalfElementSize);
        overlay.Children.Add(element);
        if (observedOverlays.Add(overlay)) overlay.Unloaded += OnOverlayUnloaded;

        flights.Add(new Flight(overlay, player, target, element, transform, start, control, end, Stopwatch.GetTimestamp()));
        StartRendering();
    }

    private void StartRendering()
    {
        if (rendering) return;
        rendering = true;
        CompositionTarget.Rendering += OnRendering;
    }

    private void StopRendering()
    {
        if (!rendering) return;
        rendering = false;
        CompositionTarget.Rendering -= OnRendering;
    }

    private void OnRendering(object? sender, object args)
    {
        long now = Stopwatch.GetTimestamp();
        double invFreqMs = 1000.0 / Stopwatch.Frequency;
        for (int index = flights.Count - 1; index >= 0; index--)
        {
            var flight = flights[index];
            if (!flight.Overlay.IsLoaded || flight.Player.ActiveQueueButton is null)
            {
                flight.Overlay.Children.Remove(flight.Element);
                flights.RemoveAt(index);
                continue;
            }

            double raw = (now - flight.StartTimestamp) * invFreqMs / DurationMs;
            if (raw >= 1.0)
            {
                flight.Overlay.Children.Remove(flight.Element);
                flights.RemoveAt(index);
                if (ReferenceEquals(flight.Player.ActiveQueueButton, flight.Target))
                    flight.Player.PlayQueueReceiveFeedback();
                continue;
            }

            double u = Math.Clamp(raw, 0.0, 1.0);
            double oneMinusU = 1.0 - u;
            double t = 1.0 - oneMinusU * oneMinusU * oneMinusU;
            double inv = 1.0 - t;
            double x = inv * inv * flight.Start.X + 2.0 * inv * t * flight.Control.X + t * t * flight.End.X;
            double y = inv * inv * flight.Start.Y + 2.0 * inv * t * flight.Control.Y + t * t * flight.End.Y;
            Canvas.SetLeft(flight.Element, x - HalfElementSize);
            Canvas.SetTop(flight.Element, y - HalfElementSize);

            double scale = u < 0.25
                ? 1.0 + 0.18 * (u / 0.25)
                : 1.18 - 0.42 * ((u - 0.25) / 0.75);
            flight.Transform.ScaleX = scale;
            flight.Transform.ScaleY = scale;
            flight.Element.Opacity = u <= 0.85 ? 1.0 : Math.Max(0.0, (1.0 - u) / 0.15);
        }

        PruneObservedOverlays();
        if (flights.Count == 0) StopRendering();
    }

    private void OnOverlayUnloaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Canvas overlay || overlay.IsLoaded) return;
        for (int index = flights.Count - 1; index >= 0; index--)
        {
            if (!ReferenceEquals(flights[index].Overlay, overlay)) continue;
            overlay.Children.Remove(flights[index].Element);
            flights.RemoveAt(index);
        }
        overlay.Unloaded -= OnOverlayUnloaded;
        observedOverlays.Remove(overlay);
        if (flights.Count == 0) StopRendering();
    }

    private void PruneObservedOverlays()
    {
        if (observedOverlays.Count == 0) return;
        foreach (var overlay in observedOverlays.ToArray())
        {
            bool inUse = false;
            for (int index = 0; index < flights.Count; index++)
            {
                if (ReferenceEquals(flights[index].Overlay, overlay)) { inUse = true; break; }
            }
            if (!inUse)
            {
                overlay.Unloaded -= OnOverlayUnloaded;
                observedOverlays.Remove(overlay);
            }
        }
    }

    private static bool IsFinitePoint(Point point) => double.IsFinite(point.X) && double.IsFinite(point.Y);

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        for (int index = flights.Count - 1; index >= 0; index--)
            flights[index].Overlay.Children.Remove(flights[index].Element);
        flights.Clear();
        StopRendering();
        foreach (var overlay in observedOverlays) overlay.Unloaded -= OnOverlayUnloaded;
        observedOverlays.Clear();
    }
}
