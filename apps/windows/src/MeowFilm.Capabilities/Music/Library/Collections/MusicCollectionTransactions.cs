using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

internal abstract record MusicSyncTriggerScope
{
    internal sealed record Full : MusicSyncTriggerScope;
    internal sealed record OrderOnly(string CollectionId) : MusicSyncTriggerScope;
    internal sealed record SubscriptionsOnly(string[] Platforms) : MusicSyncTriggerScope;

    internal static MusicSyncTriggerScope Combine(MusicSyncTriggerScope? current, MusicSyncTriggerScope next) =>
        (current, next) switch
        {
            (null, _) => next,
            (OrderOnly a, OrderOnly b) when a == b => a,
            (SubscriptionsOnly a, SubscriptionsOnly b) => new SubscriptionsOnly(a.Platforms.Union(b.Platforms).ToArray()),
            _ => new Full()
        };
}

public sealed record MusicCollectionSyncSnapshot(MusicLibraryAreaRecord Library, MusicLibrarySyncStateRecord State);

public sealed partial class MusicCollectionService(IStorageDatabase database, MusicSongService songsService)
{
    private const string scope = "local";
    internal static readonly string[] SyncPlatforms = ["wy", "tx", "kg"];
    public event Action? LocalCollectionsChanged;
    internal event Action<MusicSyncTriggerScope>? LocalEditRecorded;
    private Task<T> ReadAsync<T>(Func<DatabaseSession, T> read, CancellationToken token) => database.ReadSnapshotAsync(read, token);
    private Task<T> WriteTransactionAsync<T>(Func<DatabaseSession, T> write, CancellationToken token)
    {
        var rollbacks = new List<Action>();
        return database.WriteAsync(db =>
        {
            transactionRollbacks.Value = rollbacks;
            try { return write(db); }
            catch { foreach (var rollback in rollbacks.AsEnumerable().Reverse()) rollback(); throw; }
            finally { transactionRollbacks.Value = null; }
        }, token, commit: commit =>
        {
            transactionRollbacks.Value = rollbacks;
            try { commit(); rollbacks.Clear(); }
            catch { foreach (var rollback in rollbacks.AsEnumerable().Reverse()) rollback(); throw; }
            finally { transactionRollbacks.Value = null; }
        });
    }
    private async Task<T> WriteAsync<T>(Func<DatabaseSession, (T Result, bool Mutate)> write, CancellationToken token,
        MusicSyncTriggerScope? trigger = null)
    {
        var result = await WriteTransactionAsync(write, token).ConfigureAwait(false);
        if (result.Mutate)
        {
            SyncOutboxHelper.NotifyCommitted("music_collection", "");
            LocalCollectionsChanged?.Invoke();
            if (trigger is not MusicSyncTriggerScope.SubscriptionsOnly { Platforms.Length: 0 })
                LocalEditRecorded?.Invoke(trigger ?? new MusicSyncTriggerScope.Full());
        }
        return result.Result;
    }

    private static readonly AsyncLocal<List<Action>?> transactionRollbacks = new();
    private MusicSongRecord[] AdoptSongs(DatabaseSession db, IReadOnlyList<MusicSongRecord> songs, bool authoritative = false)
    {
        var adopted = songsService.AdoptInTransaction(db, songs, authoritative, durable: true);
        transactionRollbacks.Value?.Add(adopted.Rollback);
        return adopted.Songs;
    }
    private static MusicSongRecord SongReference(DatabaseSession db, string songId) =>
        MusicSongService.Project(db, MusicSongStore.ReadRecord(db, songId) ?? throw new MusicLibraryException("SONG_NOT_FOUND"));
    private static void SaveLibrary(DatabaseSession db, MusicLibraryAreaRecord previous, MusicLibraryAreaRecord next) =>
        MusicCollectionsStore.Save(db, scope, previous, next);

    internal static MusicLibrarySyncStateRecord EmptyLibrarySync() => new(0,
        SyncPlatforms.ToDictionary(platform => platform, _ => new MusicSyncPlatformRecord(false, false, ""), StringComparer.Ordinal),
        null, null, "idle", 0, "", []);
    private static MusicLibrarySyncStateRecord LibrarySync(DatabaseSession db) => MusicSettingsStore.ReadLibrarySync(db, scope) ?? EmptyLibrarySync();

    public Task<MusicCollectionSyncSnapshot> ReadLibrarySyncAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => new MusicCollectionSyncSnapshot(LibraryState(db), LibrarySync(db)), token);

    public Task CheckLibrarySyncAsync(MusicCollectionSyncSnapshot expected, CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => { CheckSync(db, expected); return true; }, token);

    private void CheckSync(DatabaseSession db, MusicCollectionSyncSnapshot expected) => MusicRules.Require(
        LibraryState(db).LibraryRevision == expected.Library.LibraryRevision && LibrarySync(db).Revision == expected.State.Revision,
        "SYNC_SUPERSEDED");

    public Task<MusicCollectionSyncSnapshot> AdoptLibrarySyncSongsAsync(MusicCollectionSyncSnapshot expected,
        IReadOnlyList<(MusicSongRecord Song, bool HasMetadata)> songs, CancellationToken token = default) =>
        WriteTransactionAsync(db =>
        {
            CheckSync(db, expected);
            foreach (var row in songs) AdoptSongs(db, [row.Song], row.HasMetadata);
            return new MusicCollectionSyncSnapshot(LibraryState(db), LibrarySync(db));
        }, token);

    internal async Task<MusicCollectionSyncSnapshot> ImportDownloadAsync(MusicCollectionSyncSnapshot expected,
        Func<Func<MusicSongRecord, bool, string>, MusicLibraryAreaRecord> import, CancellationToken token)
    {
        var result = await WriteTransactionAsync(db =>
        {
            CheckSync(db, expected);
            var next = import((song, metadata) => AdoptSongs(db, [song], metadata)[0].SongId);
            if (LibraryAreaEquals(expected.Library, next)) return expected;
            long revision = checked(expected.Library.LibraryRevision + 1);
            next = next with { StateRevision = revision, LibraryRevision = revision };
            SaveLibrary(db, expected.Library, next);
            return expected with { Library = next };
        }, token).ConfigureAwait(false);
        if (result != expected)
        {
            SyncOutboxHelper.NotifyCommitted("music_collection", "");
            LocalCollectionsChanged?.Invoke();
        }
        return result;
    }

    // Receipt and authorization cleanup must survive a simultaneous local library edit.
    // Only the sync ledger revision is owned here; never write an old library snapshot back.
    internal Task<MusicLibrarySyncStateRecord> SaveSyncLedgerAsync(long revision,
        Func<MusicLibrarySyncStateRecord, MusicLibrarySyncStateRecord> update) =>
        database.WriteAsync(db =>
        {
            var previous = LibrarySync(db);
            MusicRules.Require(previous.Revision == revision, "SYNC_SUPERSEDED");
            var next = update(previous) with { Revision = checked(revision + 1) };
            MusicSettingsStore.WriteLibrarySync(db, scope, previous, next);
            return next;
        }, CancellationToken.None);

    internal async Task ApplySyncTransitionAsync(Func<MusicLibraryAreaRecord, MusicLibrarySyncStateRecord,
        (MusicLibraryAreaRecord Library, MusicLibrarySyncStateRecord State)> transition)
    {
        bool changed = await database.WriteAsync(db =>
        {
            var data = LibraryState(db);
            var previous = MusicSettingsStore.ReadLibrarySync(db, scope);
            var state = previous ?? EmptyLibrarySync();
            var next = transition(data, state);
            bool mutate = !LibraryAreaEquals(data, next.Library);
            if (mutate)
            {
                long revision = checked(data.LibraryRevision + 1);
                SaveLibrary(db, data, next.Library with { StateRevision = revision, LibraryRevision = revision });
            }
            if (mutate || next.State != state)
                MusicSettingsStore.WriteLibrarySync(db, scope, previous, next.State with { Revision = checked(state.Revision + 1) });
            return mutate;
        }, CancellationToken.None).ConfigureAwait(false);
        if (changed)
        {
            SyncOutboxHelper.NotifyCommitted("music_collection", "");
            LocalCollectionsChanged?.Invoke();
        }
    }

    internal void NotifyCollectionsChanged() => LocalCollectionsChanged?.Invoke();

    public async Task<MusicCollectionSyncSnapshot> CommitLibrarySyncAsync(MusicCollectionSyncSnapshot expected,
        MusicLibraryAreaRecord nextLibrary, MusicLibrarySyncStateRecord nextState, CancellationToken token = default)
    {
        var result = await database.WriteAsync(db =>
        {
            CheckSync(db, expected);
            MusicRules.Require(nextLibrary.LibraryRevision == expected.Library.LibraryRevision && nextState.Revision == expected.State.Revision,
                "SYNC_SUPERSEDED");
            bool changed = !LibraryAreaEquals(nextLibrary, expected.Library);
            long revision = checked(expected.Library.LibraryRevision + (changed ? 1 : 0));
            var library = nextLibrary with { StateRevision = revision, LibraryRevision = revision };
            var state = nextState with { Revision = checked(nextState.Revision + 1) };
            if (changed) SaveLibrary(db, expected.Library, library);
            MusicSettingsStore.WriteLibrarySync(db, scope, MusicSettingsStore.ReadLibrarySync(db, scope), state);
            return (Snapshot: new MusicCollectionSyncSnapshot(library, state), Changed: changed);
        }, token).ConfigureAwait(false);
        if (result.Changed)
        {
            SyncOutboxHelper.NotifyCommitted("music_collection", "");
            LocalCollectionsChanged?.Invoke();
        }
        return result.Snapshot;
    }
}
