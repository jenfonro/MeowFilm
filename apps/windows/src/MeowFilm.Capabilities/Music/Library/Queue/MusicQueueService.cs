using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed record MusicQueueSnapshot(MusicQueueStateRecord Queue, int Mode,
    MusicRecommendationSessionRecord? RecommendationSession,
    IReadOnlyList<MusicRecommendationCheckpointRecord> RecommendationCheckpoints);

public sealed class MusicQueueService(IStorageDatabase database, MusicSongService songsService, MusicHistoryService history)
{
    private const string scope = "local";
    private static readonly MusicQueueStateRecord Empty = new(null, 0, 0, null, [], []);
    public event Action<MusicQueueStateRecord>? QueueChanged;
    private MusicQueueStateRecord? queue;
    private MusicRecommendationSessionRecord? recommendationSession;
    private Dictionary<string, MusicRecommendationCheckpointRecord> checkpoints = new(StringComparer.Ordinal);
    private void Load(DatabaseSession db)
    {
        if (queue is not null) return;
        var loaded = MusicQueueStore.ReadRecord(db, scope) ?? Empty;
        if (loaded.Entries.Length > 0 && (loaded.CurrentId is null || !loaded.Entries.Any(entry => entry.EntryId == loaded.CurrentId)))
            loaded = loaded with { CurrentId = loaded.Entries[0].EntryId };
        Validate(loaded);
        queue = loaded;
        recommendationSession = MusicRecommendationStore.ReadSession(db, scope);
        checkpoints = MusicRecommendationStore.ReadCheckpoints(db, scope).ToDictionary(row => row.CheckpointId, StringComparer.Ordinal);
    }
    public async Task ReloadFromDatabaseAsync(CancellationToken ct = default)
    {
        var loaded = await database.ReadSnapshotAsync(db =>
        {
            queue = null;
            recommendationSession = null;
            checkpoints = new(StringComparer.Ordinal);
            Load(db);
            return queue!;
        }, ct).ConfigureAwait(false);
        QueueChanged?.Invoke(loaded);
    }
    public Task<MusicQueueStateRecord> ReadQueueAsync(CancellationToken token = default) => database.ReadSnapshotAsync(db => { Load(db); return queue!; }, token);
    public Task<(MusicQueueStateRecord Queue, IReadOnlyDictionary<string, MusicSongRecord> Songs)> ReadQueueWithSongsAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db =>
        {
            Load(db);
            var current = queue!;
            var ids = current.Entries.Select(e => e.SongId).Distinct(StringComparer.Ordinal).ToArray();
            var songs = MusicSongStore.LoadSongsBatch(db, ids);
            foreach (var id in ids)
                if (!songs.ContainsKey(id) && songsService.ReadRecordOrTemporary(db, id) is { } temp)
                    songs[id] = temp;
            return (current, (IReadOnlyDictionary<string, MusicSongRecord>)songs);
        }, token);
    public Task<MusicQueueSnapshot> ReadSnapshotAsync(CancellationToken token = default) => database.ReadSnapshotAsync(db =>
    {
        Load(db);
        return new MusicQueueSnapshot(queue!, (int)(MusicSettingsStore.ReadPlaybackMode(db, scope)?.Mode ?? 1), recommendationSession, checkpoints.Values.ToArray());
    }, token);
    internal static MusicQueueStateRecord PersistentQueue(DatabaseSession db, MusicQueueStateRecord value)
    {
        var persisted = MusicSongStore.FilterPersistedSongIds(db, value.Entries.Select(entry => entry.SongId).ToArray());
        MusicQueueEntryRecord[] entries = value.Source?.Kind == "fm" ? [] : value.Entries.Where(entry => persisted.Contains(entry.SongId)).ToArray();
        var ids = entries.Select(entry => entry.EntryId).ToHashSet(StringComparer.Ordinal);
        var result = value with { Entries = entries, CurrentId = value.CurrentId is { } id && ids.Contains(id) ? id : entries.FirstOrDefault()?.EntryId,
            Priority = value.Priority.Where(ids.Contains).ToArray() };
        Validate(result);
        return result;
    }
    private static MusicRecommendationCheckpointRecord[] PersistentCheckpoints(DatabaseSession db, IEnumerable<MusicRecommendationCheckpointRecord> values) =>
        values.Select(value =>
        {
            var projected = PersistentQueue(db, value.Queue);
            var ids = projected.Entries.Select(entry => entry.EntryId).ToHashSet(StringComparer.Ordinal);
            return value with { Queue = projected, History = value.History.Where(ids.Contains).ToArray(), Failed = value.Failed.Where(ids.Contains).ToArray() };
        }).Where(value => value.Queue.Entries.Length > 0).ToArray();
    private void Persist(DatabaseSession db, MusicQueueStateRecord next, MusicRecommendationSessionRecord? session,
        IReadOnlyDictionary<string, MusicRecommendationCheckpointRecord> nextCheckpoints)
    {
        var persistent = PersistentQueue(db, next);
        MusicQueueStore.Save(db, scope, MusicQueueStore.ReadRecord(db, scope) ?? Empty, persistent);
        var projected = PersistentCheckpoints(db, nextCheckpoints.Values);
        var ids = projected.Select(value => value.CheckpointId).ToHashSet(StringComparer.Ordinal);
        foreach (var old in MusicRecommendationStore.ReadCheckpoints(db, scope))
            if (!ids.Contains(old.CheckpointId)) MusicRecommendationStore.ApplyCheckpointMutation(db, scope, new(old.CheckpointId, null));
        foreach (var value in projected) MusicRecommendationStore.ApplyCheckpointMutation(db, scope, new(value.CheckpointId, value));
        MusicRecommendationStore.WriteSession(db, scope, session is not null && ids.Contains(session.CheckpointId) ? session : null);
        MusicPlayContextStore.PruneOrphans(db);
        MusicSongService.PruneUnreferencedSongs(db);
    }
    public Task FlushDurableStateAsync(CancellationToken token = default) => queue is null
        ? Task.CompletedTask
        : database.WriteAsync(db =>
        {
            Load(db); Persist(db, queue!, recommendationSession, checkpoints); return true;
        }, token);

    public Task<MusicQueueStateRecord> ReplaceQueueAsync(IReadOnlyList<MusicSongRecord> songs, int index,
        MusicPlayContextRecord? context = null, MusicQueueSourceRecord? queueSource = null,
        long? expectedVersion = null, CancellationToken cancellationToken = default) => MutateAsync((db, current) =>
        {
            MusicRules.Require(index >= 0 && index < songs.Count);
            var adopted = Adopt(db, songs, queueSource?.Kind != "fm");
            Archive(db, current);
            long serial = current.Serial;
            var entries = adopted.DistinctBy(song => song.SongId).Select(song => new MusicQueueEntryRecord("entry-" + checked(++serial), song.SongId,
                context ?? MusicPlayContextRecord.Empty)).ToArray();
            return new(entries.First(entry => entry.SongId == adopted[index].SongId).EntryId, serial, current.Revision, queueSource, entries, []);
        }, expectedVersion, cancellationToken, clearRecommendation: true);

    public Task<MusicQueueStateRecord> AppendQueueAsync(IReadOnlyList<MusicSongRecord> songs,
        MusicPlayContextRecord? context = null, bool next = false, long? expectedVersion = null,
        CancellationToken cancellationToken = default) => MutateAsync((db, current) =>
        {
            MusicRules.Require(songs.Count > 0);
            long serial = current.Serial;
            var existing = current.Entries.ToDictionary(entry => entry.SongId);
            var added = new List<MusicQueueEntryRecord>();
            foreach (var song in Adopt(db, songs, current.Source?.Kind != "fm").DistinctBy(song => song.SongId))
            {
                if (!existing.TryGetValue(song.SongId, out var entry))
                    added.Add(new("entry-" + checked(++serial), song.SongId, context ?? MusicPlayContextRecord.Empty));
                else if (next && entry.EntryId != current.CurrentId) added.Add(entry);
            }
            if (added.Count == 0) return current;
            var moved = added.Select(entry => entry.EntryId).ToHashSet();
            var retained = current.Entries.Where(entry => !moved.Contains(entry.EntryId)).ToList();
            int index = next && current.CurrentId is not null
                ? retained.FindIndex(entry => entry.EntryId == current.CurrentId) + 1 : retained.Count;
            retained.InsertRange(index, added);
            return current with { Serial = serial, CurrentId = current.CurrentId ?? added[0].EntryId,
                Entries = retained.ToArray(),
                Priority = next ? added.Select(entry => entry.EntryId).Where(id => id != (current.CurrentId ?? added[0].EntryId))
                    .Concat(current.Priority.Where(id => !moved.Contains(id))).ToArray() : current.Priority };
        }, expectedVersion, cancellationToken);

    public Task<MusicQueueStateRecord> SelectQueueEntryAsync(string id, CancellationToken cancellationToken = default) =>
        MutateAsync((_, current) =>
        {
            MusicRules.Require(current.Entries.Any(entry => entry.EntryId == id), "ENTRY_NOT_FOUND");
            return current with { CurrentId = id, Priority = current.Priority.Where(key => key != id).ToArray() };
        }, null, cancellationToken);

    public async Task<MusicQueueStateRecord?> AdvanceQueueAsync(string expectedCurrentId,
        Func<MusicQueueStateRecord, string?> selectTarget, CancellationToken cancellationToken = default)
    {
        MusicQueueStateRecord? nextQueue = null;
        var saved = await database.WriteAsync<MusicQueueStateRecord?>(db =>
        {
            Load(db);
            var current = queue!;
            if (!string.Equals(current.CurrentId, expectedCurrentId, StringComparison.Ordinal))
                return null;
            var target = selectTarget(current);
            if (string.IsNullOrEmpty(target) || !current.Entries.Any(entry => entry.EntryId == target))
                return null;
            var next = current with
            {
                CurrentId = target,
                Priority = current.Priority.Where(key => key != target).ToArray(),
                Revision = checked(current.Revision + 1)
            };
            Validate(next);
            Persist(db, next, recommendationSession, checkpoints);
            nextQueue = next;
            return next;
        }, cancellationToken, commit: commit =>
        {
            commit();
            if (nextQueue is not null) queue = nextQueue;
        }).ConfigureAwait(false);
        if (saved is not null) QueueChanged?.Invoke(saved);
        return saved;
    }

    public Task<MusicQueueStateRecord> RemoveQueueEntryAsync(string id, CancellationToken cancellationToken = default) =>
        MutateAsync((_, current) =>
        {
            int index = Array.FindIndex(current.Entries, entry => entry.EntryId == id);
            MusicRules.Require(index >= 0, "ENTRY_NOT_FOUND");
            var entries = current.Entries.Where(entry => entry.EntryId != id).ToArray();
            return current with { Entries = entries, Priority = current.Priority.Where(key => key != id).ToArray(),
                CurrentId = current.CurrentId != id ? current.CurrentId : entries.Length == 0 ? null : entries[Math.Min(index, entries.Length - 1)].EntryId };
        }, null, cancellationToken);

    public Task<MusicQueueStateRecord> ClearQueueAsync(CancellationToken cancellationToken = default) =>
        MutateAsync((_, current) => Empty with { Serial = current.Serial }, null, cancellationToken, clearRecommendation: true);

    public Task<MusicQueueStateRecord> SaveQueueAsync(MusicQueueStateRecord next, long ifRevision, CancellationToken token = default) =>
        MutateAsync((_, _) => next, ifRevision, token);

    private async Task<MusicQueueStateRecord> MutateAsync(Func<DatabaseSession, MusicQueueStateRecord, MusicQueueStateRecord> mutate,
        long? expectedVersion, CancellationToken token, bool clearRecommendation = false)
    {
        var cleared = clearRecommendation ? new Dictionary<string, MusicRecommendationCheckpointRecord>(StringComparer.Ordinal) : null;
        var saved = await database.WriteAsync(db =>
        {
            Load(db);
            var current = queue!;
            if (expectedVersion is { } expected) MusicRules.Require(current.Revision == expected, "REVISION_CONFLICT");
            transactionRollbacks = [];
            try
            {
                var candidate = mutate(db, current);
                var next = candidate with { Revision = checked(current.Revision + 1), Serial = Math.Max(current.Serial, candidate.Serial) };
                Validate(next);
                Persist(db, next, clearRecommendation ? null : recommendationSession, cleared ?? checkpoints);
                pendingQueue = next;
                return next;
            }
            catch { RollbackAdoptions(); throw; }
        }, token, commit: commit =>
        {
            try
            {
                commit();
                if (cleared is not null) { recommendationSession = null; checkpoints = cleared; }
                queue = pendingQueue; pendingQueue = null; transactionRollbacks.Clear(); history.CommitArchive();
            }
            catch { RollbackAdoptions(); throw; }
        }).ConfigureAwait(false);
        QueueChanged?.Invoke(saved);
        return saved;
    }
    private MusicQueueStateRecord? pendingQueue;
    private List<Action> transactionRollbacks = [];
    private MusicSongRecord[] Adopt(DatabaseSession db, IReadOnlyList<MusicSongRecord> songs, bool durable)
    {
        var result = songsService.AdoptInTransaction(db, songs, durable: durable);
        transactionRollbacks.Add(result.Rollback);
        return result.Songs;
    }
    private void PersistReferencedSongs(DatabaseSession db, MusicQueueStateRecord next,
        IReadOnlyDictionary<string, MusicRecommendationCheckpointRecord> values)
    {
        var ids = new List<string>();
        if (next.Source?.Kind != "fm") ids.AddRange(next.Entries.Select(entry => entry.SongId));
        foreach (var value in values.Values)
            if (value.Queue.Source?.Kind != "fm") ids.AddRange(value.Queue.Entries.Select(entry => entry.SongId));
        if (ids.Count == 0) return;
        var persisted = MusicSongStore.FilterPersistedSongIds(db, ids);
        var pending = ids.Distinct(StringComparer.Ordinal).Where(id => !persisted.Contains(id))
            .Select(id => songsService.ReadRecordOrTemporary(db, id)).OfType<MusicSongRecord>().ToArray();
        if (pending.Length > 0) Adopt(db, pending, durable: true);
    }
    private void RollbackAdoptions()
    {
        foreach (var rollback in transactionRollbacks.AsEnumerable().Reverse()) rollback();
        history.RollbackArchive();
    }
    public async Task SaveRecommendationSessionAsync(MusicRecommendationSessionRecord? session, CancellationToken token = default)
    {
        var cleared = session is null ? new Dictionary<string, MusicRecommendationCheckpointRecord>(StringComparer.Ordinal) : null;
        await database.WriteAsync(db => { Load(db); Persist(db, queue!, session, cleared ?? checkpoints); return true; }, token,
            commit: commit => { commit(); recommendationSession = session; if (cleared is not null) checkpoints = cleared; }).ConfigureAwait(false);
    }

    public Task<int> GetPlaybackModeAsync(CancellationToken token = default) =>
        database.ReadAsync(db => (int)(MusicSettingsStore.ReadPlaybackMode(db, scope)?.Mode ?? 1), token);

    public async Task<int> SetPlaybackModeAsync(int mode, CancellationToken token = default)
    {
        MusicRules.Require(mode is >= 1 and <= 3);
        var saved = await database.WriteAsync(db =>
        {
            MusicSettingsStore.WritePlaybackMode(db, scope, new(mode));
            SyncOutboxHelper.EnqueueInTransaction(db, "music_settings", "singleton", "upsert");
            Load(db); return queue!;
        }, token).ConfigureAwait(false);
        SyncOutboxHelper.NotifyCommitted("music_settings", "singleton");
        QueueChanged?.Invoke(saved);
        return mode;
    }

    /// <summary>Commits recommendation queue, checkpoint mutations and session together.</summary>
    public async Task<MusicQueueStateRecord> SaveRecommendationStateAsync(long ifRevision, MusicQueueStateRecord queue,
        MusicRecommendationSessionRecord? session, IReadOnlyList<MusicRecommendationCheckpointMutation> checkpoints,
        CancellationToken token = default)
    {
        Dictionary<string, MusicRecommendationCheckpointRecord>? updated = null;
        var saved = await database.WriteAsync(db =>
        {
            Load(db);
            var previous = this.queue!;
            MusicRules.Require(previous.Revision == ifRevision, "REVISION_CONFLICT");
            var next = queue with { Revision = checked(previous.Revision + 1), Serial = Math.Max(previous.Serial, queue.Serial) };
            Validate(next);
            var nextCheckpoints = new Dictionary<string, MusicRecommendationCheckpointRecord>(this.checkpoints, StringComparer.Ordinal);
            foreach (var mutation in checkpoints)
                if (mutation.Next is { } value) nextCheckpoints[mutation.CheckpointId] = value;
                else nextCheckpoints.Remove(mutation.CheckpointId);
            foreach (var id in nextCheckpoints.Keys.Where(id => id != session?.CheckpointId).ToArray())
                nextCheckpoints.Remove(id);
            updated = nextCheckpoints;
            transactionRollbacks = [];
            try
            {
                PersistReferencedSongs(db, next, nextCheckpoints);
                Persist(db, next, session, nextCheckpoints);
                return next;
            }
            catch { RollbackAdoptions(); throw; }
        }, token, commit: commit =>
        {
            try
            {
                commit(); this.queue = queue with { Revision = checked(ifRevision + 1), Serial = Math.Max(this.queue!.Serial, queue.Serial) };
                this.checkpoints = updated!; recommendationSession = session; transactionRollbacks.Clear();
            }
            catch { RollbackAdoptions(); throw; }
        }).ConfigureAwait(false);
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

    private void Archive(DatabaseSession db, MusicQueueStateRecord current) => history.ArchiveInTransaction(db, current);
}
