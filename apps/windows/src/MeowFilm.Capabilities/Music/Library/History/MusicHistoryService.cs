using System.Globalization;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed class MusicHistoryService
{
    private readonly IStorageDatabase database;
    public MusicHistoryService(IStorageDatabase database, MusicSongService songs) => this.database = database;
    private const string scope = "local";
    private Dictionary<string, MusicHistoryPlaylistRecord>? playlists;
    private Dictionary<string, MusicHistoryDayRecord>? days;
    private Func<CancellationToken, Task<MusicQueueStateRecord>> readQueue = null!;
    private MusicHistoryPlaylistRecord? pendingArchive;
    public event Action? HistoryChanged;
    internal void BindQueue(Func<CancellationToken, Task<MusicQueueStateRecord>> read) => readQueue = read;
    private void Load(DatabaseSession db)
    {
        if (playlists is not null) return;
        playlists = MusicHistoryStore.ReadPlaylistSummaries(db, scope).ToDictionary(value => value.PlaylistId,
            value => MusicHistoryStore.ReadPlaylist(db, scope, value.PlaylistId)!, StringComparer.Ordinal);
        days = MusicHistoryStore.ReadDaySummaries(db, scope).ToDictionary(value => value.DayDate,
            value => MusicHistoryStore.ReadDay(db, scope, value.DayDate)!, StringComparer.Ordinal);
    }
    public Task<IReadOnlyList<MusicHistoryPlaylistSummaryRecord>> ReadPlaylistsAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync<IReadOnlyList<MusicHistoryPlaylistSummaryRecord>>(db =>
        {
            Load(db); return playlists!.Values.OrderByDescending(value => value.PlayedAtMs).Select((value, index) =>
                new MusicHistoryPlaylistSummaryRecord(value.PlaylistId, index, value.PlayedAtMs, value.Title, value.CurrentId, value.Source, value.Entries.Length)).ToArray();
        }, token);
    public Task<MusicHistoryPlaylistRecord?> ReadPlaylistAsync(string id, CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => { Load(db); return playlists!.GetValueOrDefault(id); }, token);
    public Task<IReadOnlyList<MusicHistoryDaySummaryRecord>> ReadDaysAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync<IReadOnlyList<MusicHistoryDaySummaryRecord>>(db =>
        {
            Load(db); return days!.Values.OrderByDescending(value => value.DayDate, StringComparer.Ordinal).Select((value, index) =>
                new MusicHistoryDaySummaryRecord(value.DayDate, index, value.Songs.Length)).ToArray();
        }, token);
    public Task<MusicHistoryDayRecord?> ReadDayAsync(string date, CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => { Load(db); return days!.GetValueOrDefault(date); }, token);
    private static MusicHistoryPlaylistRecord? PersistentPlaylist(DatabaseSession db, MusicHistoryPlaylistRecord value)
    {
        var queue = MusicQueueService.PersistentQueue(db, new(value.CurrentId, 0, 0, value.Source, value.Entries, value.Priority));
        if (queue.Entries.Length == 0) return null;
        var ids = queue.Entries.Select(entry => entry.EntryId).ToHashSet(StringComparer.Ordinal);
        return value with { Entries = queue.Entries, CurrentId = queue.CurrentId, Priority = queue.Priority, History = value.History.Where(ids.Contains).ToArray() };
    }
    private static MusicHistoryDayRecord? PersistentDay(DatabaseSession db, MusicHistoryDayRecord value)
    {
        var ids = MusicSongStore.FilterPersistedSongIds(db, value.Songs.Select(song => song.SongId).ToArray());
        var entries = value.Songs.Where(song => ids.Contains(song.SongId)).ToArray();
        return entries.Length == 0 ? null : value with { Songs = entries };
    }
    private static void SavePlaylist(DatabaseSession db, MusicHistoryPlaylistRecord value, int ordinal)
    {
        var previous = MusicHistoryStore.ReadPlaylist(db, scope, value.PlaylistId);
        var projected = PersistentPlaylist(db, value);
        MusicHistoryStore.ApplyPlaylistMutation(db, scope, new(value.PlaylistId, previous, projected, ordinal, previous is null));
    }
    private static void SaveDay(DatabaseSession db, MusicHistoryDayRecord value, int ordinal)
    {
        var previous = MusicHistoryStore.ReadDay(db, scope, value.DayDate);
        var projected = PersistentDay(db, value);
        MusicHistoryStore.ApplyDayMutation(db, scope, new(value.DayDate, previous, projected, ordinal, previous is null));
    }
    public async Task SavePlaylistAsync(MusicHistoryPlaylistRecord playlist, CancellationToken token = default)
    {
        await database.WriteAsync(db =>
        {
            Load(db);
            int ordinal = playlists!.Values.Count(value => value.PlayedAtMs > playlist.PlayedAtMs);
            SavePlaylist(db, playlist, ordinal); MusicPlayContextStore.PruneOrphans(db); return true;
        }, token, commit: commit => { commit(); playlists![playlist.PlaylistId] = playlist; }).ConfigureAwait(false);
        HistoryChanged?.Invoke();
    }
    public async Task RemovePlaylistAsync(string id, CancellationToken token = default)
    {
        await database.WriteAsync(db =>
        {
            Load(db); db.Execute("DELETE FROM music_history_playlists WHERE scope=$scope AND playlist_id=$id", ("$scope", scope), ("$id", id));
            MusicPlayContextStore.PruneOrphans(db); return true;
        }, token, commit: commit => { commit(); playlists!.Remove(id); }).ConfigureAwait(false);
        HistoryChanged?.Invoke();
    }
    public async Task RecordPlayedHistoryAsync(string entryId, long atMs, CancellationToken token = default)
    {
        var queue = await readQueue(token).ConfigureAwait(false);
        var entry = queue.Entries.FirstOrDefault(item => item.EntryId == entryId && queue.CurrentId == entryId)
            ?? throw new MusicLibraryException("ENTRY_NOT_FOUND");
        MusicRules.Require(atMs is >= 1 and <= MusicRules.MaxInteger);
        string date = DateTimeOffset.FromUnixTimeMilliseconds(atMs).ToLocalTime().ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
        MusicHistoryDayRecord? next = null;
        await database.WriteAsync(db =>
        {
            Load(db); var previous = days!.GetValueOrDefault(date);
            var entries = new[] { new MusicHistoryDaySongRecord(entry.SongId, atMs, entry.Context) }.Concat(previous?.Songs ?? [])
                .OrderByDescending(song => song.PlayedAtMs).DistinctBy(song => song.SongId).ToArray();
            next = new(date, previous?.DayId ?? Guid.NewGuid().ToString("D"), atMs, entries);
            SaveDay(db, next, days!.Keys.Count(day => StringComparer.Ordinal.Compare(day, date) > 0));
            MusicPlayContextStore.PruneOrphans(db); return true;
        }, token, commit: commit => { commit(); days![date] = next!; }).ConfigureAwait(false);
        HistoryChanged?.Invoke();
    }
    internal void ArchiveInTransaction(DatabaseSession db, MusicQueueStateRecord queue)
    {
        Load(db); pendingArchive = null;
        if (queue.Entries.Length < 2 || queue.Source?.Kind == "fm") return;
        string title = queue.Source?.Title ?? queue.Entries[0].Context.SourceTitle ?? queue.Entries[0].Context.Playlist ?? "播放列表";
        var archive = new MusicHistoryPlaylistRecord(Guid.NewGuid().ToString("D"), DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            title, queue.CurrentId, queue.Source, queue.Entries, queue.Priority, []);
        SavePlaylist(db, archive, 0); pendingArchive = archive;
    }
    internal void CommitArchive()
    {
        if (pendingArchive is not { } archive) return;
        playlists![archive.PlaylistId] = archive; pendingArchive = null;
    }
    internal void RollbackArchive() => pendingArchive = null;
    public async Task ReloadFromDatabaseAsync(CancellationToken ct = default)
    {
        await database.ReadSnapshotAsync(db =>
        {
            playlists = null;
            days = null;
            Load(db);
            return true;
        }, ct).ConfigureAwait(false);
        HistoryChanged?.Invoke();
    }
    public Task FlushDurableStateAsync(CancellationToken token = default) => playlists is null && days is null
        ? Task.CompletedTask
        : database.WriteAsync(db =>
        {
            Load(db);
            int ordinal = 0;
            foreach (var value in playlists!.Values.OrderByDescending(value => value.PlayedAtMs)) SavePlaylist(db, value, ordinal++);
            ordinal = 0;
            foreach (var value in days!.Values.OrderByDescending(value => value.DayDate, StringComparer.Ordinal)) SaveDay(db, value, ordinal++);
            MusicPlayContextStore.PruneOrphans(db); return true;
        }, token);
}
