using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicLyricPickerDialogView : UserControl
{
    private readonly MusicLyricCoordinator lyrics;
    private readonly Action closeRequested;
    private string? query;

    public MusicLyricPickerDialogView(MusicLyricCoordinator lyrics, Action closeRequested)
    {
        this.lyrics = lyrics;
        this.closeRequested = closeRequested;
        InitializeComponent();
        CurrentLabel.Content = lyrics.CurrentCandidate is { } current ? Row(current) : "暂无当前歌词";
        Loaded += (_, _) => Search("");
    }

    private static Grid Row(MusicLyricCoordinator.LyricCandidate candidate)
    {
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        if (candidate.IsOfficial)
            row.Children.Add(new Image { Width = 28, Height = 28,
                Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(new Uri(MusicPlatformInfo.LogoUri(candidate.Platform))) });
        else if (candidate.Payload.SourceKey is not null)
            row.Children.Add(new CircularBadge { Text = "词", Width = 28, Height = 28, VerticalAlignment = VerticalAlignment.Center });
        var label = new TextBlock { Text = candidate.Label, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(label, 1);
        row.Children.Add(label);
        var tags = new TextBlock { Text = candidate.Tags, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(tags, 2);
        row.Children.Add(tags);
        return row;
    }

    private void Search_Click(object sender, RoutedEventArgs e) => Search(Query.Text.Trim());
    private void Query_KeyDown(object sender, Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        if (e.Key == Windows.System.VirtualKey.Enter) Search(Query.Text.Trim());
    }
    private async void Search(string keyword)
    {
        if (query == keyword) return;
        query = keyword;
        bool Active() => IsLoaded && ReferenceEquals(query, keyword);
        try
        {
            var candidates = await lyrics.GetCandidatesAsync(keyword, Active);
            if (!Active()) return;
            Choices.ItemsSource = candidates.Select(candidate =>
            {
                var button = new Button { HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new Thickness(12, 10, 12, 10),
                    MinHeight = 48, Tag = candidate, IsEnabled = !candidate.IsCurrent, Content = Row(candidate) };
                button.Click += Choice_Click;
                return button;
            }).ToArray();
        }
        catch (OperationCanceledException) { }
        catch (Exception error) { if (Active()) await lyrics.Notify(MusicErrors.ErrorText(error)); }
        finally { if (Active()) query = null; }
    }

    private async void Choice_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicLyricCoordinator.LyricCandidate candidate }) return;
        try { await lyrics.SelectLyricCandidateAsync(candidate); closeRequested(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { await lyrics.Notify(MusicErrors.ErrorText(error)); }
    }

    private void Close_Click(object? sender, EventArgs e) => closeRequested();
}
