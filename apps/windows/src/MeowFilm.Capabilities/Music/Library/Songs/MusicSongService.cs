using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

/// <summary>Permanent recording identity and metadata, with artwork projected from the current policy.</summary>
public sealed class MusicSongService(IStorageDatabase database)
{
    public event Action<IReadOnlySet<string>>? SongMetadataChanged;

    public Task<MusicSongRecord?> ReadSongAsync(string songId, CancellationToken token = default) =>
        database.ReadSnapshotAsync<MusicSongRecord?>(db => MusicSongStore.ReadRecord(db, songId) is { } song ? Project(db, song) : null, token);

    public Task<IReadOnlyDictionary<string, MusicSongRecord>> ReadSongsAsync(IReadOnlyList<string> songIds,
        CancellationToken token = default) => database.ReadSnapshotAsync<IReadOnlyDictionary<string, MusicSongRecord>>(
            db => ProjectBatch(db, MusicSongStore.LoadSongsBatch(db, songIds)), token);

    public Task<IReadOnlyDictionary<string, MusicSongRecord>> FindSourceSongsAsync(IReadOnlyList<MusicSongSourceRecord> sources,
        CancellationToken token = default) => database.ReadSnapshotAsync<IReadOnlyDictionary<string, MusicSongRecord>>(
            db => ProjectBatch(db, MusicSongStore.FindSourceSongsBatch(db, sources)), token);

    public Task<IReadOnlySet<string>> ReadCollectedSongIdsAsync(IReadOnlyList<string> songIds, CancellationToken token = default) =>
        database.ReadSnapshotAsync<IReadOnlySet<string>>(db => MusicSongStore.ReadCollectedSongIds(db, songIds), token);

    public Task<string?> FindSourceSongIdAsync(string sourceKey, CancellationToken token = default) =>
        database.ReadAsync(db => db.Scalar<string>("SELECT song_id FROM music_song_sources WHERE source_key=$key", ("$key", sourceKey)), token);

    public async Task<MusicSongRecord[]> AdoptSongsAsync(IReadOnlyList<MusicSongRecord> songs, bool authoritative = false,
        CancellationToken token = default)
    {
        var result = await database.WriteAsync(db => Adopt(db, songs, authoritative), token).ConfigureAwait(false);
        if (result.Changed.Count > 0) SongMetadataChanged?.Invoke(result.Changed);
        return result.Songs;
    }

    internal static (MusicSongRecord[] Songs, HashSet<string> Changed) Adopt(DatabaseSession db,
        IReadOnlyList<MusicSongRecord> songs, bool authoritative = false)
    {
        var result = new List<MusicSongRecord>();
        var changed = new HashSet<string>(StringComparer.Ordinal);
        foreach (var raw in songs)
        {
            var incoming = NativeMusicSong.Normalize(raw);
            MusicRules.Require(incoming.Sources.Length > 0 || incoming.LocalFileId is { Length: > 0 }, "RECORDING_UNAVAILABLE");
            MusicRules.Require(incoming.Sources.Select(source => source.SourceKey).Distinct(StringComparer.Ordinal).Count() == incoming.Sources.Length &&
                incoming.Sources.All(source => NativeMusicSong.Platforms.Contains(source.Platform) && source.InfoSource == source.Platform &&
                    NativeMusicSong.InfoId(source).Length > 0 && source.SourceKey == NativeMusicSong.InfoKey(source)), "RECORDING_UNAVAILABLE");
            string? id = null;
            foreach (var source in incoming.Sources)
            {
                id = db.Scalar<string>("SELECT song_id FROM music_song_sources WHERE source_key=$key", ("$key", source.SourceKey));
                if (id is not null) break;
            }
            if (id is null && incoming.LocalFileId is { Length: > 0 } file)
                id = db.Scalar<string>("SELECT song_id FROM windows_music_song_local_files WHERE local_file_id=$file", ("$file", file));
            if (id is null && incoming.SongId.Length > 0)
                id = db.Scalar<string>("SELECT song_id FROM music_songs WHERE song_id=$id", ("$id", incoming.SongId));
            if (id is null && NativeMusicSong.IsOnline(incoming))
            {
                var identity = NativeMusicSong.ReadIdentity(incoming);
                IReadOnlyList<string> candidates = identity.Fingerprint.Length == 0 || identity.Duration <= 0 ? [] : db.Query("SELECT song_id FROM music_songs WHERE match_key=$key AND baseline_duration BETWEEN $low AND $high ORDER BY song_id",
                    row => row.GetString(0), ("$key", identity.Fingerprint), ("$low", identity.Duration - 5.001), ("$high", identity.Duration + 5.001));
                var matches = MusicSongStore.LoadSongsBatch(db, candidates).Values.Where(song =>
                    NativeMusicSong.IsOnline(song) && NativeMusicSong.ReadIdentity(song).Compatible(identity)).ToArray();
                if (matches.Length == 1) id = matches[0].SongId;
            }
            var previous = id is null ? null : MusicSongStore.ReadRecord(db, id);
            var next = new NativeMusicSong.Recordings(previous ?? incoming) { Id = id ?? Guid.NewGuid().ToString("D") };
            if (previous is not null)
            {
                var eligible = incoming.Sources.Where(source => db.Scalar<string>(
                    "SELECT song_id FROM music_song_sources WHERE source_key=$key", ("$key", source.SourceKey)) is not { } owner || owner == id);
                next.TryMerge(new NativeMusicSong.Recordings(incoming, eligible) { Id = id! }, authoritative);
            }
            var saved = next.ToSong();
            if (!saved.ContentEquals(previous))
            {
                MusicSongStore.SaveIncremental(db, saved, previous, NativeMusicSong.Fingerprint(saved),
                    NativeMusicSong.NormalText((saved.Title + " " + saved.Artist).Trim()));
                changed.Add(saved.SongId);
            }
            result.Add(Project(db, saved));
        }
        return (result.ToArray(), changed);
    }

    private static IReadOnlyDictionary<string, MusicSongRecord> ProjectBatch(DatabaseSession db, Dictionary<string, MusicSongRecord> songs)
    {
        var policy = ReadMetadataPolicy(db);
        return songs.ToDictionary(pair => pair.Key, pair => Project(pair.Value, policy), StringComparer.Ordinal);
    }

    private static MusicMetadataPolicyRecord ReadMetadataPolicy(DatabaseSession db) =>
        MusicSettingsStore.ReadMetadataPolicy(db, "local") ?? new MusicMetadataPolicyRecord(0,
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
