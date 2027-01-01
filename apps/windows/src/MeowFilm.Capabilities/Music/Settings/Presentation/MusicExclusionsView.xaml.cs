using System.Collections.ObjectModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicExclusionsView : UserControl
{
    private MusicExcludedSongGroup? selected;
    private readonly ObservableCollection<MusicExcludedSongGroup> filtered = [];
    public MusicSettingsPageController Settings { get; set; } = null!;
    public event EventHandler<MusicExcludedSongGroup?>? AddRequested;

    public MusicExclusionsView()
    {
        InitializeComponent();
        GroupList.ItemsSource = filtered;
        DetailPanel.Visibility = Visibility.Collapsed;
    }

    internal void Bind(MusicSettingsPageController settings)
    {
        Settings = settings;
        Settings.ExcludedSongGroups.CollectionChanged += (_, _) => ApplyFilter();
        ApplyFilter();
    }

    private void ApplyFilter()
    {
        var old = selected?.SongId;
        string query = FilterBox.Text.Trim();
        var next = Settings.ExcludedSongGroups.Where(group => query.Length == 0 ||
            (group.Title + " " + group.Artist + " " + string.Join(" ", group.Items.Select(item => item.SourceDisplayText)))
                .Contains(query, StringComparison.CurrentCultureIgnoreCase)).ToArray();
        for (int i = 0; i < next.Length; i++)
        {
            int index = -1;
            for (int j = i; j < filtered.Count; j++) if (filtered[j].SongId == next[i].SongId) { index = j; break; }
            if (index < 0) filtered.Insert(i, next[i]);
            else
            {
                if (index != i) filtered.Move(index, i);
                var current = filtered[i];
                current.Title = next[i].Title; current.Artist = next[i].Artist; current.Cover = next[i].Cover;
                current.SetItems(next[i].Items.ToArray());
            }
        }
        while (filtered.Count > next.Length) filtered.RemoveAt(filtered.Count - 1);
        GroupList.SelectedItem = old is null ? null : filtered.FirstOrDefault(group => group.SongId == old);
        if (GroupList.SelectedItem is null && filtered.Count > 0) GroupList.SelectedIndex = 0;
        GroupEmpty.Text = Settings.ExcludedSongGroups.Count == 0 ? "暂无错源" : filtered.Count == 0 ? "无匹配结果" : "";
        GroupEmpty.Visibility = filtered.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        if (GroupList.SelectedItem is MusicExcludedSongGroup currentSelected) Group_SelectionChanged(GroupList, new SelectionChangedEventArgs([], []));
    }

    private void Filter_TextChanged(object sender, TextChangedEventArgs e) => ApplyFilter();
    private void Group_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        selected = GroupList.SelectedItem as MusicExcludedSongGroup;
        DetailPanel.Visibility = selected is null ? Visibility.Collapsed : Visibility.Visible;
        SelectedTitle.Text = selected?.Title ?? "";
        SelectedArtist.Text = selected?.Artist ?? "";
        RowsList.ItemsSource = selected?.Items;
    }
    private void Add_Click(object sender, RoutedEventArgs e) => AddRequested?.Invoke(this, null);
    private void AddSelected_Click(object sender, RoutedEventArgs e) => AddRequested?.Invoke(this, selected);
    private async void Restore_Click(object sender, RoutedEventArgs e)
    {
        try
        {
        if (sender is Button { Tag: MusicSourceExclusionRow row }) await Settings.RestoreExclusionAsync(row);

        }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, error.Message, level: "error"); }
    }

    private async void RestoreAll_Click(object sender, RoutedEventArgs e)
    {
        try
        {
        if (selected is null) return;
        var request = new DesktopDialogRequest { Title = "恢复全部错源", Message = selected.Title,
            PrimaryButtonText = "恢复", CloseButtonText = "取消", DefaultButton = DesktopDialogDefaultButton.Close };
        if (await DesktopModalHost.ShowDialogAsync(this, request) == DesktopDialogResult.Primary)
            await Settings.RestoreSongExclusionsAsync(selected.SongId);

        }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, error.Message, level: "error"); }

}

    }
