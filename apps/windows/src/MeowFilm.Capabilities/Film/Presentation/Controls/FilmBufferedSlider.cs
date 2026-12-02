using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;

namespace MeowFilm.Capabilities;

// Adds a buffered rail to the platform Slider without replacing its input or automation behavior.
public sealed class FilmBufferedSlider : Slider
{
    public static readonly DependencyProperty BufferedFractionProperty = DependencyProperty.Register(nameof(BufferedFraction), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(0d, (owner, _) => ((FilmBufferedSlider)owner).UpdateBuffer()));
    public static readonly DependencyProperty TrackHeightProperty = DependencyProperty.Register(nameof(TrackHeight), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(8d));
    public static readonly DependencyProperty ThumbSizeProperty = DependencyProperty.Register(nameof(ThumbSize), typeof(double), typeof(FilmBufferedSlider), new PropertyMetadata(14d));
    private Rectangle? buffer;
    private Grid? track;
    public double BufferedFraction { get => (double)GetValue(BufferedFractionProperty); set => SetValue(BufferedFractionProperty, value); }
    public double TrackHeight { get => (double)GetValue(TrackHeightProperty); set => SetValue(TrackHeightProperty, value); }
    public double ThumbSize { get => (double)GetValue(ThumbSizeProperty); set => SetValue(ThumbSizeProperty, value); }
    protected override void OnApplyTemplate()
    {
        if (track is not null) track.SizeChanged -= Track_SizeChanged;
        base.OnApplyTemplate();
        buffer = GetTemplateChild("BufferTrack") as Rectangle;
        track = GetTemplateChild("HorizontalTemplate") as Grid;
        if (track is not null) track.SizeChanged += Track_SizeChanged;
        UpdateBuffer();
    }
    private void Track_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateBuffer();
    private void UpdateBuffer()
    {
        if (buffer is not null && track is not null) buffer.Width = track.ActualWidth * Math.Clamp(BufferedFraction, 0, 1);
    }
}
