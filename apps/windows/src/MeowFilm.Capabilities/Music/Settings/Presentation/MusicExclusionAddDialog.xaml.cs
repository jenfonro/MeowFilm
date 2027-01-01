using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities;

public sealed partial class MusicExclusionAddDialog : UserControl
{
    public MusicSettingsPageController Settings { get; set; } = null!;
    public MusicExclusionSearchSongItem? SelectedSong => SongList.SelectedItem as MusicExclusionSearchSongItem;
    public MusicExclusionAddDialog() => InitializeComponent();

    public async Task PrepareAsync(MusicSettingsPageController settings, MusicExcludedSongGroup? group)
    {
        Settings = settings;
        if (group is null) return;
        var match = await settings.SearchSongsForExclusionAsync(group.Title, "library");
        var item = match.FirstOrDefault(song => song.SongId == group.SongId) ??
            new MusicExclusionSearchSongItem(group.SongId, group.Title, group.Artist, "", group.Cover,
                new MusicSongRecord(group.SongId, group.Title, group.Artist, "", null, null, group.Cover, null, null, null, [], []));
        SongList.ItemsSource = new[] { item };
        SongList.SelectedIndex = 0;
        SongList.IsEnabled = false;
        await SelectSongAsync(item);
    }

    public async Task<bool> ApplyAsync()
    {
        var song = SelectedSong;
        if (song is null || ChoiceList.ItemsSource is not IEnumerable<MusicExclusionSourceChoice> choices) return false;
        if (!choices.Any(choice => choice.IsSelected && !choice.AlreadyExcluded)) return false;
        await Settings.AddSongExclusionsAsync(song, choices.ToArray());
        return true;
    }

    private async void Search_Click(object sender, RoutedEventArgs e)
    {
        try
        {
        string tab = (SourceTab.SelectedItem as ComboBoxItem)?.Tag as string ?? "online";
        SongList.ItemsSource = await Settings.SearchSongsForExclusionAsync(QueryBox.Text, tab);

        }
        catch (OperationCanceledException) { }
        catch (Exception error) { MeowFilm.Desktop.NoticeOutlet.Post(this, error.Message, level: "error"); }
    }

    private async void Song_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        try
        {
        if (SongList.SelectedItem is MusicExclusionSearchSongItem song) await SelectSongAsync(song);

        }
        catch (OperationCanceledException) { }
        catch (Exception error) { MeowFilm.Desktop.NoticeOutlet.Post(this, error.Message, level: "error"); }
    }

    private async Task SelectSongAsync(MusicExclusionSearchSongItem song)
    {
        ChosenSong.Text = song.Title + " · " + song.Artist;
        ChoiceList.ItemsSource = await Settings.BuildExclusionSourceChoicesAsync(song.SongId);
    }
}
