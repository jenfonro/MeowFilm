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
    public static readonly DependencyProperty BufferedFractionProperty = DependencyProperty.Register(nameof(BufferedFraction), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(0d, (owner, _) => ((FilmBufferedSlider)owner).UpdateBuffer()));
    public static readonly DependencyProperty TrackHeightProperty = DependencyProperty.Register(nameof(TrackHeight), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(8d));
    public static readonly DependencyProperty ThumbSizeProperty = DependencyProperty.Register(nameof(ThumbSize), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(14d));
    public event EventHandler? ScrubStarted;
    public event EventHandler? ScrubCommitted;
    public event EventHandler? ScrubCancelled;
    private Thumb? thumb;
    private bool scrubbing, draggingThumb;
    private Rectangle? buffer;
    private Grid? track;
    public double BufferedFraction { get => (double)GetValue(BufferedFractionProperty); set => SetValue(BufferedFractionProperty, value); }
    public double TrackHeight { get => (double)GetValue(TrackHeightProperty); set => SetValue(TrackHeightProperty, value); }
    public double ThumbSize { get => (double)GetValue(ThumbSizeProperty); set => SetValue(ThumbSizeProperty, value); }
    public FilmBufferedSlider()
    {
        AddHandler(PointerPressedEvent, new PointerEventHandler(Scrub_Pressed), true);
        AddHandler(PointerReleasedEvent, new PointerEventHandler(Scrub_Released), true);
        AddHandler(PointerCanceledEvent, new PointerEventHandler(Scrub_Cancelled), true);
    }
    protected override void OnApplyTemplate()
    {
        if (track is not null) track.SizeChanged -= Track_SizeChanged;
        if (thumb is not null) { thumb.DragStarted -= Thumb_DragStarted; thumb.DragCompleted -= Thumb_DragCompleted; }
        base.OnApplyTemplate();
        thumb = GetTemplateChild("HorizontalThumb") as Thumb;
        if (thumb is not null) { thumb.DragStarted += Thumb_DragStarted; thumb.DragCompleted += Thumb_DragCompleted; }
        buffer = GetTemplateChild("BufferTrack") as Rectangle;
        track = GetTemplateChild("HorizontalTemplate") as Grid;
        if (track is not null) track.SizeChanged += Track_SizeChanged;
        UpdateBuffer();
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
    private void Track_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateBuffer();
    private void UpdateBuffer()
    {
        if (buffer is not null && track is not null) buffer.Width = track.ActualWidth * Math.Clamp(BufferedFraction, 0, 1);
    }
}
