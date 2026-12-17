using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed class CardPlayGlyph : Grid
{
    public static readonly DependencyProperty IsBusyProperty = DependencyProperty.Register(nameof(IsBusy), typeof(bool), typeof(CardPlayGlyph),
        new PropertyMetadata(false, (owner, _) => ((CardPlayGlyph)owner).Refresh()));
    public static readonly DependencyProperty IsPlayingProperty = DependencyProperty.Register(nameof(IsPlaying), typeof(bool), typeof(CardPlayGlyph),
        new PropertyMetadata(false, (owner, _) => ((CardPlayGlyph)owner).Refresh()));
    public static readonly DependencyProperty ForegroundProperty = DependencyProperty.Register(nameof(Foreground), typeof(Brush), typeof(CardPlayGlyph),
        new PropertyMetadata(null, (owner, args) => ((CardPlayGlyph)owner).SetForeground((Brush?)args.NewValue)));

    public bool IsBusy { get => (bool)GetValue(IsBusyProperty); set => SetValue(IsBusyProperty, value); }
    public bool IsPlaying { get => (bool)GetValue(IsPlayingProperty); set => SetValue(IsPlayingProperty, value); }
    public Brush? Foreground { get => (Brush?)GetValue(ForegroundProperty); set => SetValue(ForegroundProperty, value); }

    private readonly Microsoft.UI.Xaml.Shapes.Path playIcon = new() { Data = DesktopVisual.Geometry("M 4,3 L 22,14 L 4,25 Z") };
    private readonly Microsoft.UI.Xaml.Shapes.Path pauseIcon = new() { Data = DesktopVisual.Geometry("M 5,4 H 9.5 V 24 H 5 Z M 14.5,4 H 19 V 24 H 14.5 Z"), Visibility = Visibility.Collapsed };
    private ProgressRing? busyRing;

    public CardPlayGlyph()
    {
        Width = 24; Height = 28;
        Children.Add(playIcon);
        Children.Add(pauseIcon);
        Loaded += (_, _) => Refresh();
        Unloaded += (_, _) => { if (!IsLoaded && busyRing is not null) busyRing.IsActive = false; };
    }

    private void SetForeground(Brush? brush)
    {
        playIcon.Fill = brush;
        pauseIcon.Fill = brush;
        if (busyRing is not null) busyRing.Foreground = brush;
    }

    private void Refresh()
    {
        if (IsBusy && busyRing is null) Children.Add(busyRing = new ProgressRing { Width = 24, Height = 24, Foreground = Foreground });
        if (busyRing is not null) { busyRing.IsActive = IsBusy && IsLoaded; busyRing.Visibility = IsBusy ? Visibility.Visible : Visibility.Collapsed; }
        playIcon.Visibility = !IsBusy && !IsPlaying ? Visibility.Visible : Visibility.Collapsed;
        pauseIcon.Visibility = !IsBusy && IsPlaying ? Visibility.Visible : Visibility.Collapsed;
    }
}
