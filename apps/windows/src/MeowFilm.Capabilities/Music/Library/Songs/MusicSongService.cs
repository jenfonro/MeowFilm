using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

/// <summary>Recording identity and metadata, with artwork projected from the current policy.</summary>
public sealed class MusicSongService(IStorageDatabase database)
{
    private readonly object tempGate = new();
    private readonly Dictionary<string, MusicSongRecord> temporary = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> tempSourceOwners = new(StringComparer.Ordinal);
    private const int TemporarySongLimit = 2048;
    public event Action<IReadOnlySet<string>>? SongMetadataChanged;

    public Task<MusicSongRecord?> ReadSongAsync(string songId, CancellationToken token = default) =>
        database.ReadSnapshotAsync<MusicSongRecord?>(db =>
        {
            var song = MusicSongStore.ReadRecord(db, songId);
            if (song is null) lock (tempGate) temporary.TryGetValue(songId, out song);
            return song is { } value ? Project(db, value) : null;
        }, token);

    public Task<IReadOnlyList<MusicSongRecord>> SearchLocalSongsAsync(string keyword, int limit = 100, CancellationToken token = default) =>
        database.ReadSnapshotAsync<IReadOnlyList<MusicSongRecord>>(db =>
        {
            string query = $"%{keyword.Trim()}%";
            var ids = db.Query("SELECT song_id FROM music_songs WHERE title LIKE $query OR artist LIKE $query OR album LIKE $query ORDER BY title,artist,song_id LIMIT $limit",
                row => row.GetString(0), ("$query", query), ("$limit", limit));
            var songs = MusicSongStore.LoadSongsBatch(db, ids);
            return ProjectBatch(db, songs).Values.OrderBy(song => song.Title, StringComparer.CurrentCultureIgnoreCase).ToArray();
        }, token);

    public Task<IReadOnlyDictionary<string, MusicSongRecord>> ReadSongsAsync(IReadOnlyList<string> songIds,
        CancellationToken token = default) => database.ReadSnapshotAsync<IReadOnlyDictionary<string, MusicSongRecord>>(
            db =>
            {
                var songs = MusicSongStore.LoadSongsBatch(db, songIds);
                lock (tempGate)
                    foreach (var id in songIds)
                        if (!songs.ContainsKey(id) && temporary.TryGetValue(id, out var song)) songs[id] = song;
                return ProjectBatch(db, songs);
            }, token);

    public Task<IReadOnlyDictionary<string, MusicSongRecord>> FindSourceSongsAsync(IReadOnlyList<MusicSongSourceRecord> sources,
        CancellationToken token = default) => database.ReadSnapshotAsync<IReadOnlyDictionary<string, MusicSongRecord>>(
            db =>
            {
                var songs = MusicSongStore.FindSourceSongsBatch(db, sources);
                lock (tempGate)
                    foreach (var source in sources)
                        if (tempSourceOwners.TryGetValue(source.SourceKey, out var id) && temporary.TryGetValue(id, out var song)) songs[id] = song;
                return ProjectBatch(db, songs);
            }, token);

    public Task<IReadOnlySet<string>> ReadCollectedSongIdsAsync(IReadOnlyList<string> songIds, CancellationToken token = default) =>
        database.ReadSnapshotAsync<IReadOnlySet<string>>(db => MusicSongStore.ReadCollectedSongIds(db, songIds), token);

    internal static void PruneUnreferencedSongs(DatabaseSession db)
    {
        db.Execute("""
            DELETE FROM music_songs
            WHERE NOT EXISTS (SELECT 1 FROM music_collection_songs WHERE song_id=music_songs.song_id)
              AND NOT EXISTS (SELECT 1 FROM music_collection_binding_map WHERE song_id=music_songs.song_id)
              AND NOT EXISTS (SELECT 1 FROM music_queue_entries WHERE song_id=music_songs.song_id)
              AND NOT EXISTS (SELECT 1 FROM music_history_playlist_entries WHERE song_id=music_songs.song_id)
              AND NOT EXISTS (SELECT 1 FROM music_history_day_songs WHERE song_id=music_songs.song_id)
              AND NOT EXISTS (SELECT 1 FROM windows_music_local_lyrics WHERE song_id=music_songs.song_id)
              AND NOT EXISTS (SELECT 1 FROM windows_music_recommendation_checkpoint_entries WHERE song_id=music_songs.song_id)
              AND NOT EXISTS (SELECT 1 FROM music_source_exclusions WHERE song_id=music_songs.song_id)
            """);
    }

    public Task<string?> FindSourceSongIdAsync(string sourceKey, CancellationToken token = default) =>
        database.ReadAsync(db =>
        {
            var id = db.Scalar<string>("SELECT song_id FROM music_song_sources WHERE source_key=$key", ("$key", sourceKey));
            if (id is not null) return id;
            lock (tempGate) return tempSourceOwners.GetValueOrDefault(sourceKey);
        }, token);

    public async Task<MusicSongRecord[]> AdoptSongsAsync(IReadOnlyList<MusicSongRecord> songs, bool authoritative = false,
        bool durable = false, CancellationToken token = default)
    {
        Action rollback = static () => { };
        var result = await database.WriteAsync(db =>
        {
            var adopted = AdoptInTransaction(db, songs, authoritative, durable);
            rollback = adopted.Rollback;
            return adopted;
        }, token, commit: commit =>
        {
            try { commit(); }
            catch { rollback(); throw; }
        }).ConfigureAwait(false);
        if (result.Changed.Count > 0) SongMetadataChanged?.Invoke(result.Changed);
        return result.Songs;
    }

    internal Task<string?> MatchSyncMemberAsync(MusicSongRecord raw, CancellationToken token) =>
        database.ReadSnapshotAsync(db =>
        {
            lock (tempGate)
            {
                var song = NativeMusicSong.Normalize(raw);
                var key = NativeMusicSong.SourceKey(song);
                var owner = db.Scalar<string>("SELECT song_id FROM music_song_sources WHERE source_key=$key", ("$key", key))
                    ?? tempSourceOwners.GetValueOrDefault(key);
                return owner ?? UniqueFingerprintMatch(db, song);
            }
        }, token);

    private string? UniqueFingerprintMatch(DatabaseSession db, MusicSongRecord incoming)
    {
        if (!NativeMusicSong.IsOnline(incoming)) return null;
        var identity = NativeMusicSong.ReadIdentity(incoming);
        if (identity.Fingerprint.Length == 0) return null;
        var candidates = db.Query("SELECT song_id FROM music_songs WHERE match_key=$key ORDER BY song_id",
            row => row.GetString(0), ("$key", identity.Fingerprint));
        var matches = MusicSongStore.LoadSongsBatch(db, candidates).Values.Concat(temporary.Values)
            .Where(song => NativeMusicSong.IsOnline(song) && NativeMusicSong.ReadIdentity(song).Compatible(identity))
            .DistinctBy(song => song.SongId).ToArray();
        return matches.Length == 1 ? matches[0].SongId : null;
    }

    internal MusicSongRecord? ReadRecordOrTemporary(DatabaseSession db, string songId)
    {
        var song = MusicSongStore.ReadRecord(db, songId);
        if (song is not null) return song;
        lock (tempGate) return temporary.GetValueOrDefault(songId);
    }

    internal Action? PersistTemporaryInTransaction(DatabaseSession db, string songId)
    {
        lock (tempGate)
        {
            var song = MusicSongStore.ReadRecord(db, songId) is null ? temporary.GetValueOrDefault(songId) : null;
            if (song is null) return null;
            MusicSongStore.SaveIncremental(db, song, null, NativeMusicSong.Fingerprint(song),
                NativeMusicSong.NormalText((song.Title + " " + song.Artist).Trim()));
            return () =>
            {
                lock (tempGate)
                {
                    temporary.Remove(songId);
                    foreach (var key in tempSourceOwners.Where(pair => pair.Value == songId).Select(pair => pair.Key).ToArray())
                        tempSourceOwners.Remove(key);
                }
            };
        }
    }

    internal (MusicSongRecord[] Songs, HashSet<string> Changed, Action Rollback) AdoptInTransaction(
        DatabaseSession db, IReadOnlyList<MusicSongRecord> songs, bool authoritative = false, bool durable = false)
    {
        lock (tempGate)
        {
            var undo = new Dictionary<string, (bool HadSong, MusicSongRecord? Song)>(StringComparer.Ordinal);
            var ownerUndo = new Dictionary<string, (bool HadOwner, string? Owner)>(StringComparer.Ordinal);
            void Rollback()
            {
                lock (tempGate)
                {
                    foreach (var (id, state) in undo) { if (state.HadSong) temporary[id] = state.Song!; else temporary.Remove(id); }
                    foreach (var (key, state) in ownerUndo) { if (state.HadOwner) tempSourceOwners[key] = state.Owner!; else tempSourceOwners.Remove(key); }
                }
            }
            void TrackSong(string id) { if (!undo.ContainsKey(id)) undo[id] = (temporary.TryGetValue(id, out var song), song); }
            void TrackOwner(string key) { if (!ownerUndo.ContainsKey(key)) ownerUndo[key] = (tempSourceOwners.TryGetValue(key, out var owner), owner); }
            try
            {
                var policy = ReadMetadataPolicy(db);
                string? Owner(string key) => db.Scalar<string>("SELECT song_id FROM music_song_sources WHERE source_key=$key", ("$key", key)) ?? tempSourceOwners.GetValueOrDefault(key);
                var result = new List<MusicSongRecord>();
                var changed = new HashSet<string>(StringComparer.Ordinal);
                foreach (var raw in songs)
                {
                    var incoming = NativeMusicSong.Normalize(raw);
                    MusicRules.Require(incoming.Sources.Length > 0 || incoming.LocalFileId is { Length: > 0 }, "RECORDING_UNAVAILABLE");
                    MusicRules.Require(incoming.Sources.Select(source => source.SourceKey).Distinct(StringComparer.Ordinal).Count() == incoming.Sources.Length &&
                        incoming.Sources.All(source => NativeMusicSong.Platforms.Contains(source.Platform) && source.InfoSource == source.Platform &&
                            NativeMusicSong.InfoId(source).Length > 0 && source.SourceKey == NativeMusicSong.InfoKey(source)), "RECORDING_UNAVAILABLE");
                    var owners = incoming.Sources.Select(source => Owner(source.SourceKey)).OfType<string>().Distinct().ToArray();
                    MusicRules.Require(owners.Length <= 1, "SONG_ID_CONFLICT");
                    string? id = owners.SingleOrDefault();
                    if (id is null && incoming.LocalFileId is { Length: > 0 } file)
                        id = db.Scalar<string>("SELECT song_id FROM windows_music_song_local_files WHERE local_file_id=$file", ("$file", file)) ??
                            temporary.Values.FirstOrDefault(song => song.LocalFileId == file)?.SongId;
                    if (id is null && incoming.SongId.Length > 0 && ReadRecordOrTemporary(db, incoming.SongId) is not null) id = incoming.SongId;
                    id ??= UniqueFingerprintMatch(db, incoming);
                    var persistedPrev = id is null ? null : MusicSongStore.ReadRecord(db, id);
                    var previous = persistedPrev ?? (id is null ? null : temporary.GetValueOrDefault(id));
                    id ??= Guid.NewGuid().ToString("D");
                    var eligible = incoming.Sources;
                    var next = new NativeMusicSong.Recordings(previous ?? incoming, previous?.Sources ?? eligible) { Id = id };
                    if (previous is not null) next.TryMerge(new NativeMusicSong.Recordings(incoming, eligible) { Id = id }, authoritative);
                    var saved = next.ToSong();
                    bool shouldPersist = durable || persistedPrev is not null || saved.LocalFileId is { Length: > 0 };
                    if (shouldPersist)
                    {
                        if (!saved.ContentEquals(persistedPrev)) MusicSongStore.SaveIncremental(db, saved, persistedPrev, NativeMusicSong.Fingerprint(saved),
                            NativeMusicSong.NormalText((saved.Title + " " + saved.Artist).Trim()));
                        TrackSong(id);
                        temporary.Remove(id);
                        foreach (string key in tempSourceOwners.Where(pair => pair.Value == id).Select(pair => pair.Key).ToArray()) { TrackOwner(key); tempSourceOwners.Remove(key); }
                    }
                    else
                    {
                        TrackSong(id);
                        temporary[id] = saved;
                        foreach (var source in saved.Sources) { TrackOwner(source.SourceKey); tempSourceOwners[source.SourceKey] = id; }
                        EvictTemporaryLocked();
                    }
                    if (!saved.ContentEquals(previous)) changed.Add(id);
                    result.Add(Project(saved, policy));
                }
                return (result.ToArray(), changed, Rollback);
            }
            catch { Rollback(); throw; }
        }
    }

    private void EvictTemporaryLocked()
    {
        while (temporary.Count > TemporarySongLimit)
        {
            string? victim = temporary.Keys.FirstOrDefault(id => !tempSourceOwners.Values.Contains(id, StringComparer.Ordinal));
            if (victim is null) break;
            temporary.Remove(victim);
        }
    }

    private static IReadOnlyDictionary<string, MusicSongRecord> ProjectBatch(DatabaseSession db, Dictionary<string, MusicSongRecord> songs)
    {
        var policy = ReadMetadataPolicy(db);
        return songs.ToDictionary(pair => pair.Key, pair => Project(pair.Value, policy), StringComparer.Ordinal);
    }

    private static MusicMetadataPolicyRecord ReadMetadataPolicy(DatabaseSession db) =>
        MusicSettingsStore.ReadMetadataPolicy(db, "local") ?? new MusicMetadataPolicyRecord(0, MusicPreferencesService.LyricCriteria,
            ["wy", "tx", "kg", "kw", "mg"], ["wy", "tx", "kg", "kw", "mg"]);

    internal static MusicSongRecord Project(DatabaseSession db, MusicSongRecord song) => Project(song, ReadMetadataPolicy(db));

    private static MusicSongRecord Project(MusicSongRecord song, MusicMetadataPolicyRecord policy)
    {
        var recordings = new NativeMusicSong.Recordings(song);
        recordings.SelectArtwork(policy.Platforms.Concat(policy.Enabled.Except(policy.Platforms, StringComparer.Ordinal)).ToArray(),
            policy.Enabled.ToHashSet(StringComparer.Ordinal), force: true);
        return recordings.ToSong();
    }
}
