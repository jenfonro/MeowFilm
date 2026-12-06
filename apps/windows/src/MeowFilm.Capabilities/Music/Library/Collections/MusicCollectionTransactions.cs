using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed record MusicCollectionSyncSnapshot(MusicLibraryAreaRecord Library, MusicLibrarySyncStateRecord State);

public sealed partial class MusicCollectionService(IStorageDatabase database)
{
    private const string scope = "local";
    internal static readonly string[] SyncPlatforms = ["wy", "tx", "kg"];
    public event Action? LocalCollectionsChanged;
    private Task<T> ReadAsync<T>(Func<DatabaseSession, T> read, CancellationToken token) => database.ReadSnapshotAsync(read, token);
    private async Task<T> WriteAsync<T>(Func<DatabaseSession, (T Result, bool Mutate)> write, CancellationToken token)
    {
        var result = await database.WriteAsync(write, token).ConfigureAwait(false);
        if (result.Mutate) LocalCollectionsChanged?.Invoke();
        return result.Result;
    }

    private static MusicSongRecord[] AdoptSongs(DatabaseSession db, IReadOnlyList<MusicSongRecord> songs) =>
        MusicSongService.Adopt(db, songs).Songs;
    private static MusicSongRecord SongReference(DatabaseSession db, string songId) =>
        MusicSongService.Project(db, MusicSongStore.ReadRecord(db, songId) ?? throw new MusicLibraryException("SONG_NOT_FOUND"));
    private static void SaveLibrary(DatabaseSession db, MusicLibraryAreaRecord next) =>
        MusicCollectionsStore.Save(db, scope, MusicCollectionsStore.ReadRecord(db, scope), next);

    internal static MusicLibrarySyncStateRecord EmptyLibrarySync() => new(0,
        SyncPlatforms.ToDictionary(platform => platform, _ => new MusicSyncPlatformRecord(false, false, ""), StringComparer.Ordinal),
        null, null, null, "idle", 0, "", []);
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
        database.WriteAsync(db =>
        {
            CheckSync(db, expected);
            foreach (var row in songs) MusicSongService.Adopt(db, [row.Song], row.HasMetadata);
            return new MusicCollectionSyncSnapshot(LibraryState(db), LibrarySync(db));
        }, token);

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
            if (changed) SaveLibrary(db, library);
            MusicSettingsStore.WriteLibrarySync(db, scope, MusicSettingsStore.ReadLibrarySync(db, scope), state);
            return (Snapshot: new MusicCollectionSyncSnapshot(library, state), Changed: changed);
        }, token).ConfigureAwait(false);
        if (result.Changed) LocalCollectionsChanged?.Invoke();
        return result.Snapshot;
    }
}
