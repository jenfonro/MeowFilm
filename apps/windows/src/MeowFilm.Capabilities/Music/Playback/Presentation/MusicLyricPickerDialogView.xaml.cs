using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicLyricPickerDialogView : UserControl
{
    private readonly IReadOnlyList<MusicLyricCoordinator.LyricCandidate> candidates;
    private readonly MusicLyricCoordinator lyrics;
    private readonly Action closeRequested;

    public MusicLyricPickerDialogView(IReadOnlyList<MusicLyricCoordinator.LyricCandidate> candidates,
        MusicLyricCoordinator lyrics, Action closeRequested)
    {
        this.candidates = candidates; this.lyrics = lyrics; this.closeRequested = closeRequested;
        InitializeComponent();
        var current = candidates.FirstOrDefault(item => item.IsCurrent);
        CurrentLabel.Text = current is null ? "暂无当前歌词" : current.Label;
        foreach (var candidate in candidates)
        {
            var button = new Button { HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new Thickness(12, 10, 12, 10),
                MinHeight = 48, Tag = candidate, IsEnabled = !candidate.IsCurrent };
            var row = new Grid { ColumnSpacing = 10 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var label = new TextBlock { Text = candidate.Label, VerticalAlignment = VerticalAlignment.Center,
                FontWeight = Microsoft.UI.Text.FontWeights.Normal };
            Grid.SetColumn(label, 0); row.Children.Add(label);
            var badge = new TextBlock { Text = candidate.HasKaraoke ? "逐字" : "逐行", VerticalAlignment = VerticalAlignment.Center,
                Foreground = (Microsoft.UI.Xaml.Media.Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Muted") };
            Grid.SetColumn(badge, 1); row.Children.Add(badge); button.Content = row;
            button.Click += Choice_Click;
            Choices.Items.Add(button);
        }
    }

    private async void Choice_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicLyricCoordinator.LyricCandidate candidate }) return;
        await lyrics.SelectLyricCandidateAsync(candidate.SourceKey, candidate.Label);
        closeRequested();
    }

    private void Close_Click(object? sender, EventArgs e) => closeRequested();
}
