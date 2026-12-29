using System.Collections.ObjectModel;
using MeowFilm.Capabilities.Sync;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed record MusicSyncPreviewRow(int Group, bool Child, string Title, string Badge, string Target, string Summary, bool IsNew)
{
    public Thickness Inset => new(Child ? 24 : 0, 8, 0, 8);
    public Visibility Added => IsNew ? Visibility.Visible : Visibility.Collapsed;
    public Visibility Existing => IsNew ? Visibility.Collapsed : Visibility.Visible;
    public Visibility SummaryVisibility => Summary.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
}

public sealed partial class MusicSyncOverwritePreviewDialogView : UserControl
{
    private readonly MusicSyncConfirmationPreview preview;
    private readonly ObservableCollection<MusicSyncPreviewRow> rows = [];
    private readonly HashSet<int> expanded = [];

    internal MusicSyncOverwritePreviewDialogView(MusicSyncConfirmationPreview preview)
    {
        this.preview = preview;
        InitializeComponent();
        Warning.Text = preview.WarningText;
        Statistics.Text = $"{MusicPlatformInfo.DisplayName(preview.Platform)} · {preview.Groups.Count} 项 · {preview.Groups.Sum(g => g.Songs.Count)} 首";
        for (int i = 0; i < preview.Groups.Count; i++) rows.Add(Header(i));
        PreviewList.ItemsSource = rows;
    }

    internal object Describe() => new
    {
        mode = preview.Mode.ToString(), platform = preview.Platform, kind = preview.Kind,
        revision = preview.Revision, warning = preview.WarningText,
        groups = preview.Groups.Select((g, index) => new
        {
            index, title = g.Title, action = g.BadgeText, target = g.TargetPlatform, summary = g.SummaryText,
            count = g.Songs.Count, expanded = expanded.Contains(index),
            songs = expanded.Contains(index) ? g.Songs.Select(song => new
            {
                title = song.Title, artist = song.Artist, action = song.Action.ToString(), target = song.TargetPlatform
            }).ToArray() : null
        }).ToArray()
    };

    private MusicSyncPreviewRow Header(int index)
    {
        var group = preview.Groups[index];
        string arrow = group.Songs.Count == 0 ? "" : expanded.Contains(index) ? "⌄ " : "› ";
        return new(index, false, arrow + group.Title, group.BadgeText, $"目标：{MusicPlatformInfo.DisplayName(group.TargetPlatform)}",
            group.SummaryText, group.Action is MusicSyncDiffAction.CreatePlaylist or MusicSyncDiffAction.SubscribeNetwork);
    }

    private void PreviewList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is MusicSyncPreviewRow { Child: false } row) Toggle(row.Group);
    }

    internal void Toggle(int index)
    {
        var songs = preview.Groups[index].Songs;
        if (songs.Count == 0) return;
        int header = rows.IndexOf(rows.First(r => !r.Child && r.Group == index));
        if (expanded.Remove(index))
        {
            for (int i = 0; i < songs.Count; i++) rows.RemoveAt(header + 1);
        }
        else
        {
            expanded.Add(index);
            int offset = header;
            foreach (var song in songs)
            {
                string badge = song.Action switch
                {
                    MusicSyncSongAction.Add => "添加",
                    MusicSyncSongAction.Remove => "移出",
                    MusicSyncSongAction.DeleteWithPlaylist => "随歌单删除",
                    MusicSyncSongAction.ClearWithDefaultCollection => "清空歌曲",
                    _ => throw new ArgumentOutOfRangeException(nameof(song.Action))
                };
                rows.Insert(++offset, new(index, true, $"{song.Title} - {song.Artist}", badge,
                    $"目标：{MusicPlatformInfo.DisplayName(song.TargetPlatform)}", "", song.Action == MusicSyncSongAction.Add));
            }
        }
        rows[header] = Header(index);
    }
}
