using Microsoft.UI.Xaml;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Shapes;
using Microsoft.UI.Xaml.Hosting;
using System.Numerics;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

// Adds a buffered rail to the platform Slider without replacing its input or automation behavior.
public sealed class FilmBufferedSlider : Slider
{
    public static readonly DependencyProperty BufferedFractionProperty = DependencyProperty.Register(nameof(BufferedFraction), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(0d, (owner, _) => ((FilmBufferedSlider)owner).UpdateTrack()));
    public static readonly DependencyProperty TrackHeightProperty = DependencyProperty.Register(nameof(TrackHeight), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(8d, (owner, _) => ((FilmBufferedSlider)owner).UpdateTrack()));
    public static readonly DependencyProperty ThumbSizeProperty = DependencyProperty.Register(nameof(ThumbSize), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(14d, (owner, _) => ((FilmBufferedSlider)owner).UpdateTrack()));
    public event EventHandler? ScrubStarted;
    public event EventHandler? ScrubCommitted;
    public event EventHandler? ScrubCancelled;
    private Thumb? thumb;
    private bool scrubbing, draggingThumb;
    private Rectangle? trackRect, buffer, played;
    private DesktopWindow? scrubWindow;
    public double BufferedFraction { get => (double)GetValue(BufferedFractionProperty); set => SetValue(BufferedFractionProperty, value); }
    public double TrackHeight { get => (double)GetValue(TrackHeightProperty); set => SetValue(TrackHeightProperty, value); }
    public double ThumbSize { get => (double)GetValue(ThumbSizeProperty); set => SetValue(ThumbSizeProperty, value); }
    public FilmBufferedSlider()
    {
        DesktopCursor.SetShape(this, DesktopCursorShape.Hand);
        AddHandler(PointerPressedEvent, new PointerEventHandler(Scrub_Pressed), true);
        AddHandler(PointerReleasedEvent, new PointerEventHandler(Scrub_Released), true);
        AddHandler(PointerCanceledEvent, new PointerEventHandler(Scrub_Cancelled), true);
        LostFocus += (_, _) => CancelScrub();

        Unloaded += (_, _) => { FinishScrub(true); DetachScrubWindow(); };
    }
    protected override void OnApplyTemplate()
    {
        if (thumb is not null) { thumb.DragStarted -= Thumb_DragStarted; thumb.DragCompleted -= Thumb_DragCompleted; }
        base.OnApplyTemplate();
        thumb = GetTemplateChild("HorizontalThumb") as Thumb;
        if (thumb is not null) { thumb.DragStarted += Thumb_DragStarted; thumb.DragCompleted += Thumb_DragCompleted; }
        trackRect = GetTemplateChild("HorizontalTrackRect") as Rectangle;
        buffer = GetTemplateChild("BufferTrack") as Rectangle;
        played = GetTemplateChild("PlayedTrack") as Rectangle;
        UpdateTrack();
    }
    protected override void OnValueChanged(double oldValue, double newValue)
    {
        base.OnValueChanged(oldValue, newValue);
        UpdateTrack();
    }
    protected override void OnMinimumChanged(double oldMinimum, double newMinimum)
    {
        base.OnMinimumChanged(oldMinimum, newMinimum);
        UpdateTrack();
    }
    protected override void OnMaximumChanged(double oldMaximum, double newMaximum)
    {
        base.OnMaximumChanged(oldMaximum, newMaximum);
        UpdateTrack();
    }
    private void StartScrub()
    {
        if (scrubbing) return;
        scrubbing = true;
        scrubWindow = DesktopWindow.GetWindow(this);
        if (scrubWindow is not null) scrubWindow.Deactivated += OnWindowDeactivated;
        ScrubStarted?.Invoke(this, EventArgs.Empty);
    }
    private void FinishScrub(bool cancelled)
    {
        DetachScrubWindow();
        if (!scrubbing) return;
        scrubbing = false;
        draggingThumb = false;
        if (cancelled) ScrubCancelled?.Invoke(this, EventArgs.Empty);
        else ScrubCommitted?.Invoke(this, EventArgs.Empty);
    }
    private void OnWindowDeactivated(object? sender, EventArgs args) => FinishScrub(true);
    private void DetachScrubWindow()
    {
        if (scrubWindow is null) return;
        scrubWindow.Deactivated -= OnWindowDeactivated;
        scrubWindow = null;
    }
    private void Thumb_DragStarted(object sender, DragStartedEventArgs e) { draggingThumb = true; StartScrub(); }
    private void Thumb_DragCompleted(object sender, DragCompletedEventArgs e) { draggingThumb = false; FinishScrub(e.Canceled); }
    private void Scrub_Pressed(object sender, PointerRoutedEventArgs e)
    {
        if (e.GetCurrentPoint(this).Properties.IsLeftButtonPressed) StartScrub();
    }
    private void Scrub_Released(object sender, PointerRoutedEventArgs e)
    {
        if (!draggingThumb && e.GetCurrentPoint(this).Properties.PointerUpdateKind == PointerUpdateKind.LeftButtonReleased)
            FinishScrub(false);
    }
    private void Scrub_Cancelled(object sender, PointerRoutedEventArgs e) => FinishScrub(true);
    internal void CancelScrub() => FinishScrub(true);
    private static void SetScaleX(FrameworkElement element, double value)
    {
        var visual = ElementCompositionPreview.GetElementVisual(element);
        visual.CenterPoint = new Vector3(0, (float)(element.ActualHeight / 2), 0);
        visual.Scale = new Vector3((float)value, 1, 1);
    }
    private void UpdateTrack()
    {
        double height = Math.Max(0, TrackHeight);
        double radius = height / 2;
        if (trackRect is not null) trackRect.RadiusX = trackRect.RadiusY = radius;
        if (buffer is not null) buffer.RadiusX = buffer.RadiusY = radius;
        if (played is not null) played.RadiusX = played.RadiusY = radius;
        if (buffer is not null) SetScaleX(buffer, Math.Clamp(BufferedFraction, 0, 1));
        if (played is not null)
        {
            double range = Maximum - Minimum;
            double fraction = range > 0 ? Math.Clamp((Value - Minimum) / range, 0, 1) : 0;
            SetScaleX(played, fraction);
        }
    }
}
