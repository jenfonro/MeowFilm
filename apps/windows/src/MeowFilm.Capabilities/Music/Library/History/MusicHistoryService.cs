using System.Globalization;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed class MusicHistoryService(IStorageDatabase database)
{
    private const string scope = "local";
    public event Action? HistoryChanged;
    public Task<IReadOnlyList<MusicHistoryPlaylistSummaryRecord>> ReadPlaylistsAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => MusicHistoryStore.ReadPlaylistSummaries(db, scope), token);
    public Task<MusicHistoryPlaylistRecord?> ReadPlaylistAsync(string id, CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => MusicHistoryStore.ReadPlaylist(db, scope, id), token);
    public Task<IReadOnlyList<MusicHistoryDaySummaryRecord>> ReadDaysAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => MusicHistoryStore.ReadDaySummaries(db, scope), token);
    public Task<MusicHistoryDayRecord?> ReadDayAsync(string date, CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => MusicHistoryStore.ReadDay(db, scope, date), token);

    public async Task SavePlaylistAsync(MusicHistoryPlaylistRecord playlist, CancellationToken token = default)
    {
        await database.WriteAsync(db =>
        {
            var previous = MusicHistoryStore.ReadPlaylist(db, scope, playlist.PlaylistId);
            var summary = MusicHistoryStore.ReadPlaylistSummaries(db, scope, playlist.PlaylistId).FirstOrDefault();
            MusicHistoryStore.ApplyPlaylistMutation(db, scope, new(playlist.PlaylistId, previous, playlist, summary?.Ordinal ?? 0, previous is null));
            MusicPlayContextStore.PruneOrphans(db);
            return true;
        }, token).ConfigureAwait(false);
        HistoryChanged?.Invoke();
    }

    public async Task RemovePlaylistAsync(string id, CancellationToken token = default)
    {
        await database.WriteAsync(db =>
        {
            db.Execute("DELETE FROM music_history_playlists WHERE scope=$scope AND playlist_id=$id", ("$scope", scope), ("$id", id));
            MusicPlayContextStore.PruneOrphans(db);
            return true;
        }, token).ConfigureAwait(false);
        HistoryChanged?.Invoke();
    }

    public async Task RecordPlayedHistoryAsync(string entryId, long atMs, CancellationToken token = default)
    {
        await database.WriteAsync(db =>
        {
            var queue = MusicQueueStore.ReadRecord(db, scope);
            var entry = queue?.Entries.FirstOrDefault(item => item.EntryId == entryId && queue.CurrentId == entryId)
                ?? throw new MusicLibraryException("ENTRY_NOT_FOUND");
            MusicRules.Require(atMs is >= 1 and <= MusicRules.MaxInteger);
            string date = DateTimeOffset.FromUnixTimeMilliseconds(atMs).ToLocalTime().ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            var days = MusicHistoryStore.ReadDaySummaries(db, scope);
            var summary = days.FirstOrDefault(day => day.DayDate == date);
            var previous = MusicHistoryStore.ReadDay(db, scope, date);
            var songs = new[] { new MusicHistoryDaySongRecord(entry.SongId, atMs, entry.Context) }.Concat(previous?.Songs ?? [])
                .OrderByDescending(song => song.PlayedAtMs).DistinctBy(song => song.SongId).ToArray();
            var next = new MusicHistoryDayRecord(date, previous?.DayId ?? Guid.NewGuid().ToString("D"), atMs, songs);
            int ordinal = summary?.Ordinal ?? days.Where(day => StringComparer.Ordinal.Compare(day.DayDate, date) < 0)
                .Select(day => day.Ordinal).DefaultIfEmpty(days.Count == 0 ? 0 : days.Max(day => day.Ordinal) + 1).Min();
            MusicHistoryStore.ApplyDayMutation(db, scope, new(date, previous, next, ordinal, previous is null));
            MusicPlayContextStore.PruneOrphans(db);
            return true;
        }, token).ConfigureAwait(false);
        HistoryChanged?.Invoke();
    }
}
