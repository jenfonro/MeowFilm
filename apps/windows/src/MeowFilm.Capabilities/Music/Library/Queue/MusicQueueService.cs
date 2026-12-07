using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed record MusicQueueSnapshot(MusicQueueStateRecord Queue, int Mode,
    MusicRecommendationSessionRecord? RecommendationSession,
    IReadOnlyList<MusicRecommendationCheckpointRecord> RecommendationCheckpoints);

public sealed class MusicQueueService(IStorageDatabase database)
{
    private const string scope = "local";
    private static readonly MusicQueueStateRecord Empty = new(null, 0, 0, null, [], []);
    public event Action<MusicQueueStateRecord>? QueueChanged;
    private static MusicQueueStateRecord Read(DatabaseSession db) => MusicQueueStore.ReadRecord(db, scope) ?? Empty;
    public Task<MusicQueueStateRecord> ReadQueueAsync(CancellationToken token = default) => database.ReadSnapshotAsync(Read, token);

    public Task<MusicQueueSnapshot> ReadSnapshotAsync(CancellationToken token = default) => database.ReadSnapshotAsync(db =>
        new MusicQueueSnapshot(Read(db), (int)(MusicSettingsStore.ReadPlaybackMode(db, scope)?.Mode ?? 1),
            MusicRecommendationStore.ReadSession(db, scope), MusicRecommendationStore.ReadCheckpoints(db, scope)), token);

    public Task<MusicQueueStateRecord> ReplaceQueueAsync(IReadOnlyList<MusicSongRecord> songs, int index,
        MusicPlayContextRecord? context = null, MusicQueueSourceRecord? queueSource = null,
        long? expectedVersion = null, CancellationToken cancellationToken = default) => MutateAsync((db, current) =>
        {
            MusicRules.Require(index >= 0 && index < songs.Count);
            var adopted = MusicSongService.Adopt(db, songs).Songs;
            Archive(db, current);
            long serial = current.Serial;
            var entries = adopted.Select(song => new MusicQueueEntryRecord("entry-" + checked(++serial), song.SongId,
                context ?? MusicPlayContextRecord.Empty)).ToArray();
            return new(entries[index].EntryId, serial, current.Revision, queueSource, entries, []);
        }, expectedVersion, cancellationToken);

    public Task<MusicQueueStateRecord> AppendQueueAsync(IReadOnlyList<MusicSongRecord> songs,
        MusicPlayContextRecord? context = null, bool next = false, long? expectedVersion = null,
        CancellationToken cancellationToken = default) => MutateAsync((db, current) =>
        {
            MusicRules.Require(songs.Count > 0);
            long serial = current.Serial;
            var added = MusicSongService.Adopt(db, songs).Songs.Select(song => new MusicQueueEntryRecord("entry-" + checked(++serial),
                song.SongId, context ?? MusicPlayContextRecord.Empty)).ToArray();
            int index = next && current.CurrentId is not null
                ? Array.FindIndex(current.Entries, entry => entry.EntryId == current.CurrentId) + 1 : current.Entries.Length;
            return current with { Serial = serial, CurrentId = current.CurrentId ?? added[0].EntryId,
                Entries = current.Entries.Take(index).Concat(added).Concat(current.Entries.Skip(index)).ToArray(),
                Priority = next ? added.Select(entry => entry.EntryId).Concat(current.Priority).ToArray() : current.Priority };
        }, expectedVersion, cancellationToken);

    public Task<MusicQueueStateRecord> SelectQueueEntryAsync(string id, CancellationToken cancellationToken = default) =>
        MutateAsync((_, current) =>
        {
            MusicRules.Require(current.Entries.Any(entry => entry.EntryId == id), "ENTRY_NOT_FOUND");
            return current with { CurrentId = id, Priority = current.Priority.Where(key => key != id).ToArray() };
        }, null, cancellationToken);

    public Task<MusicQueueStateRecord> RemoveQueueEntryAsync(string id, CancellationToken cancellationToken = default) =>
        MutateAsync((_, current) =>
        {
            int index = Array.FindIndex(current.Entries, entry => entry.EntryId == id);
            MusicRules.Require(index >= 0, "ENTRY_NOT_FOUND");
            var entries = current.Entries.Where(entry => entry.EntryId != id).ToArray();
            return current with { Entries = entries, Priority = current.Priority.Where(key => key != id).ToArray(),
                CurrentId = current.CurrentId != id ? current.CurrentId : entries.Length == 0 ? null : entries[Math.Min(index, entries.Length - 1)].EntryId };
        }, null, cancellationToken);

    public Task<MusicQueueStateRecord> ReorderQueueAsync(IReadOnlyList<string> entryIds, long ifRevision,
        CancellationToken cancellationToken = default) => MutateAsync((_, current) =>
        {
            var entries = current.Entries.ToDictionary(entry => entry.EntryId, StringComparer.Ordinal);
            MusicRules.Require(entryIds.Count == entries.Count && entryIds.Distinct(StringComparer.Ordinal).Count() == entries.Count &&
                entryIds.All(entries.ContainsKey), "INVALID_ORDER");
            return current with { Entries = entryIds.Select(id => entries[id]).ToArray() };
        }, ifRevision, cancellationToken);

    public Task<MusicQueueStateRecord> ClearQueueAsync(CancellationToken cancellationToken = default) =>
        MutateAsync((_, current) => Empty with { Serial = current.Serial }, null, cancellationToken);

    public Task<MusicQueueStateRecord> SaveQueueAsync(MusicQueueStateRecord next, long ifRevision, CancellationToken token = default) =>
        MutateAsync((_, _) => next, ifRevision, token);

    private async Task<MusicQueueStateRecord> MutateAsync(Func<DatabaseSession, MusicQueueStateRecord, MusicQueueStateRecord> mutate,
        long? expectedVersion, CancellationToken token)
    {
        var saved = await database.WriteAsync(db =>
        {
            var current = Read(db);
            if (expectedVersion is { } expected) MusicRules.Require(current.Revision == expected, "REVISION_CONFLICT");
            var candidate = mutate(db, current);
            var next = candidate with { Revision = checked(current.Revision + 1), Serial = Math.Max(current.Serial, candidate.Serial) };
            Validate(next);
            MusicQueueStore.Save(db, scope, current, next);
            MusicPlayContextStore.PruneOrphans(db);
            return next;
        }, token).ConfigureAwait(false);
        QueueChanged?.Invoke(saved);
        return saved;
    }

    public Task<MusicRecommendationSessionRecord?> ReadRecommendationSessionAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => MusicRecommendationStore.ReadSession(db, scope), token);
    public Task<IReadOnlyList<MusicRecommendationCheckpointRecord>> ReadRecommendationCheckpointsAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => MusicRecommendationStore.ReadCheckpoints(db, scope), token);
    public Task SaveRecommendationSessionAsync(MusicRecommendationSessionRecord? session, CancellationToken token = default) =>
        database.WriteAsync(db => { MusicRecommendationStore.WriteSession(db, scope, session); MusicPlayContextStore.PruneOrphans(db); return true; }, token);
    public Task SaveRecommendationCheckpointAsync(string id, MusicRecommendationCheckpointRecord? checkpoint, CancellationToken token = default) =>
        database.WriteAsync(db => { MusicRecommendationStore.ApplyCheckpointMutation(db, scope, new(id, checkpoint)); MusicPlayContextStore.PruneOrphans(db); return true; }, token);

    public Task<int> GetPlaybackModeAsync(CancellationToken token = default) =>
        database.ReadAsync(db => (int)(MusicSettingsStore.ReadPlaybackMode(db, scope)?.Mode ?? 1), token);

    public async Task<int> SetPlaybackModeAsync(int mode, CancellationToken token = default)
    {
        MusicRules.Require(mode is >= 1 and <= 3);
        var queue = await database.WriteAsync(db =>
        {
            MusicSettingsStore.WritePlaybackMode(db, scope, new(mode));
            return Read(db);
        }, token).ConfigureAwait(false);
        QueueChanged?.Invoke(queue);
        return mode;
    }

    /// <summary>Commits recommendation queue, checkpoint mutations and session together.</summary>
    public async Task<MusicQueueStateRecord> SaveRecommendationStateAsync(long ifRevision, MusicQueueStateRecord queue,
        MusicRecommendationSessionRecord? session, IReadOnlyList<MusicRecommendationCheckpointMutation> checkpoints,
        CancellationToken token = default)
    {
        var saved = await database.WriteAsync(db =>
        {
            var previous = Read(db);
            MusicRules.Require(previous.Revision == ifRevision, "REVISION_CONFLICT");
            var next = queue with { Revision = checked(previous.Revision + 1), Serial = Math.Max(previous.Serial, queue.Serial) };
            Validate(next);
            MusicQueueStore.Save(db, scope, previous, next);
            foreach (var checkpoint in checkpoints) MusicRecommendationStore.ApplyCheckpointMutation(db, scope, checkpoint);
            MusicRecommendationStore.WriteSession(db, scope, session);
            MusicPlayContextStore.PruneOrphans(db);
            return next;
        }, token).ConfigureAwait(false);
        QueueChanged?.Invoke(saved);
        return saved;
    }

    private static void Validate(MusicQueueStateRecord next)
    {
        MusicRules.Require(next.Entries.Select(entry => entry.EntryId).Distinct(StringComparer.Ordinal).Count() == next.Entries.Length &&
            (next.CurrentId is null || next.Entries.Any(entry => entry.EntryId == next.CurrentId)) &&
            next.Priority.All(id => next.Entries.Any(entry => entry.EntryId == id)), "INVALID_QUEUE");
        if (next.Source is { } source) MusicRules.Require(source.Id is not null && source.Title is not null);
    }

    private static void Archive(DatabaseSession db, MusicQueueStateRecord queue)
    {
        if (queue.Entries.Length < 2 || queue.Source?.Kind == "fm") return;
        string title = queue.Source?.Title ?? queue.Entries[0].Context.SourceTitle ?? queue.Entries[0].Context.Playlist ?? "播放列表";
        var archive = new MusicHistoryPlaylistRecord(Guid.NewGuid().ToString("D"), DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            title, queue.CurrentId, queue.Source, queue.Entries, queue.Priority, []);
        MusicHistoryStore.ApplyPlaylistMutation(db, scope, new(archive.PlaylistId, null, archive, 0, Insert: true));
    }
}
