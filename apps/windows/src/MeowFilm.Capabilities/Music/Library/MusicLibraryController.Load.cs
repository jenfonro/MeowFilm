using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities;

public sealed partial class MusicLibraryController
{
    internal Task LoadAsync(MusicLocation target, CancellationToken cancellationToken = default)
    {
        location = target;
        if (loads.TryGetValue(target, out var pending)) return pending;
        return loads[target] = TrackAsync(async () =>
        {
            await Task.Yield();
            try
            {
                PlaylistRow? selected = null;
                SongRow[] rows = [];
                string[] dates = [];
                ArchivedPlaylist[] archives = [];
                string title;
                int count = 0;
                string? date = target.Date;
                switch (target.Route)
                {
                    case "search":
                        var results = await collections.SearchLibraryAsync(target.Query, target.Offset, 100);
                        rows = results.Items.Select(song => SongRow.FromRecord(song)).ToArray(); count = results.Total; title = "曲库搜索";
                        break;
                    case "history":
                        var days = await history.ReadDaysAsync(); dates = days.Select(day => day.DayDate).ToArray();
                        date = dates.Contains(date) ? date : dates.FirstOrDefault();
                        if (date is not null && await history.ReadDayAsync(date) is { } day)
                        {
                            var pageSongs = day.Songs.Skip(target.Offset).Take(100).ToArray();
                            var records = await songs.ReadSongsAsync(pageSongs.Select(song => song.SongId).ToArray());
                            if (records.Count != pageSongs.Select(song => song.SongId).Distinct(StringComparer.Ordinal).Count())
                                throw new MusicLibraryException("CORRUPT_HISTORY");
                            rows = pageSongs.Select(song => SongRow.FromRecord(records[song.SongId])).ToArray();
                            count = day.Songs.Length;
                        }
                        title = "最近播放";
                        break;
                    case "archives":
                        archives = (await history.ReadPlaylistsAsync()).Select(archive => new ArchivedPlaylist(archive.PlaylistId, archive.Title, archive.EntryCount)).ToArray();
                        title = "已播队列";
                        break;
                    default:
                        string id = target.Route == "favorites" ? "favorites" : target.Route[9..];
                        var detail = await collections.GetCollectionDetailAsync(id, 0, 100);
                        selected = PlaylistRow.FromSummary(detail.Collection); title = selected.Name; count = detail.Total;
                        rows = detail.Songs.Select(song => SongRow.FromRecord(song)).ToArray();
                        break;
                }
                if (!IsActive || location != target) return;
                location = target with { Date = date }; collection = selected; total = count; Heading = title;
                MusicSongRowReconciler.Reconcile(LibrarySongsSource, rows);
                Reconcile(HistoryDates, dates, value => value); Reconcile(Archives, archives, archive => archive.Id);
                SelectedSong = LibrarySongsSource.FirstOrDefault(song => song.SelectionKey == target.Selected);
                NotifyAll();
            }
            finally { loads.Remove(target); }
        }, () => IsActive && location == target);
    }
}
