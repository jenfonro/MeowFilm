using Microsoft.UI.Xaml;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Shapes;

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
    private Grid? track;
    public double BufferedFraction { get => (double)GetValue(BufferedFractionProperty); set => SetValue(BufferedFractionProperty, value); }
    public double TrackHeight { get => (double)GetValue(TrackHeightProperty); set => SetValue(TrackHeightProperty, value); }
    public double ThumbSize { get => (double)GetValue(ThumbSizeProperty); set => SetValue(ThumbSizeProperty, value); }
    public FilmBufferedSlider()
    {
        AddHandler(PointerPressedEvent, new PointerEventHandler(Scrub_Pressed), true);
        AddHandler(PointerReleasedEvent, new PointerEventHandler(Scrub_Released), true);
        AddHandler(PointerCanceledEvent, new PointerEventHandler(Scrub_Cancelled), true);
        AddHandler(PointerCaptureLostEvent, new PointerEventHandler(Scrub_CaptureLost), true);
        Unloaded += (_, _) => FinishScrub(true);
    }
    protected override void OnApplyTemplate()
    {
        if (track is not null) track.SizeChanged -= Track_SizeChanged;
        if (thumb is not null) { thumb.DragStarted -= Thumb_DragStarted; thumb.DragCompleted -= Thumb_DragCompleted; }
        base.OnApplyTemplate();
        thumb = GetTemplateChild("HorizontalThumb") as Thumb;
        if (thumb is not null) { thumb.DragStarted += Thumb_DragStarted; thumb.DragCompleted += Thumb_DragCompleted; }
        trackRect = GetTemplateChild("HorizontalTrackRect") as Rectangle;
        buffer = GetTemplateChild("BufferTrack") as Rectangle;
        played = GetTemplateChild("PlayedTrack") as Rectangle;
        track = GetTemplateChild("HorizontalTemplate") as Grid;
        if (track is not null) track.SizeChanged += Track_SizeChanged;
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
        ScrubStarted?.Invoke(this, EventArgs.Empty);
    }
    private void FinishScrub(bool cancelled)
    {
        if (!scrubbing) return;
        scrubbing = false;
        draggingThumb = false;
        if (cancelled) ScrubCancelled?.Invoke(this, EventArgs.Empty);
        else ScrubCommitted?.Invoke(this, EventArgs.Empty);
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
    private void Scrub_CaptureLost(object sender, PointerRoutedEventArgs e) => FinishScrub(true);
    private void Track_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateTrack();
    private void UpdateTrack()
    {
        double height = Math.Max(0, TrackHeight);
        double radius = height / 2;
        if (trackRect is not null) trackRect.RadiusX = trackRect.RadiusY = radius;
        if (buffer is not null) buffer.RadiusX = buffer.RadiusY = radius;
        if (played is not null) played.RadiusX = played.RadiusY = radius;
        double trackWidth = track?.ActualWidth ?? 0;
        if (buffer is not null) buffer.Width = trackWidth * Math.Clamp(BufferedFraction, 0, 1);
        if (played is not null)
        {
            double range = Maximum - Minimum;
            double fraction = range > 0 ? Math.Clamp((Value - Minimum) / range, 0, 1) : 0;
            played.Width = fraction <= 0 ? 0
                : fraction >= 1 ? trackWidth
                : fraction * Math.Max(0, trackWidth - ThumbSize) + ThumbSize / 2;
        }
    }
}
