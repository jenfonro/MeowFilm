namespace MeowFilm.Capabilities.Library;

public enum MusicSourceExclusionTier
{
    ProviderPlatform,
    Recording
}

public sealed record MusicSourceExclusionListResult(
    long Revision,
    IReadOnlyList<MusicSourceExclusionRecord> Items);

public sealed record MusicSourceExclusionChangeResult(
    long Revision,
    bool Changed);

internal static class MusicSourceExclusionsOwner
{
    internal const string OfficialProvider = "official";
    internal static MusicSourceExclusionTier TierOf(MusicSourceExclusionRecord record) =>
        record.SourceKey is { Length: > 0 } ? MusicSourceExclusionTier.Recording : MusicSourceExclusionTier.ProviderPlatform;

    internal static MusicSourceExclusionListResult List(
        MusicLibrarySession doc,
        string? songId = null,
        MusicSourceExclusionTier? tier = null)
    {
        long savedRev = doc.ReadSourceExclusionsRevision() ?? 0;
        var rows = doc.ReadSourceExclusions();
        var selected = new List<MusicSourceExclusionRecord>(rows.Count);
        foreach (var item in rows)
        {
            if (songId is not null && item.SongId != songId) continue;
            if (tier is { } filter && TierOf(item) != filter) continue;
            selected.Add(item);
        }
        return new MusicSourceExclusionListResult(savedRev, selected);
    }

    internal static (MusicSourceExclusionChangeResult Result, bool Mutate) Mutate(
        MusicLibrarySession doc,
        bool add,
        string songId,
        string provider,
        string platform,
        string providerName = "",
        string title = "",
        string artist = "",
        string? sourceKey = null)
    {
        MusicRules.Require(
            MusicRules.IsValidId(songId, null) &&
            (sourceKey is null ? provider.Trim().Length > 0 : sourceKey.Trim().Length > 0) &&
            NativeMusicSong.Platforms.Contains(platform),
            "INVALID_REQUEST");
        long savedRev = doc.ReadSourceExclusionsRevision() ?? 0;
        var rows = doc.ReadSourceExclusions();
        var existing = rows.FirstOrDefault(row => row.SongId == songId && row.Platform == platform &&
            (sourceKey is null ? row.SourceKey is null && row.Provider == provider : row.SourceKey == sourceKey));

        if (add == (existing is not null))
            return (new MusicSourceExclusionChangeResult(savedRev, false), false);

        if (add && sourceKey is { } recordingKey &&
            doc.Songs.Read(songId) is { } song)
        {
            var excludedRecordings = rows
                .Where(row => row.SongId == songId)
                .Where(row => row.SourceKey is not null)
                .Select(row => (row.SourceKey, row.Platform))
                .ToHashSet();
            bool hasOtherUnexcluded = song.Sources.Any(src =>
                (src.SourceKey != recordingKey || src.Platform != platform) &&
                !excludedRecordings.Contains((src.SourceKey, src.Platform)) &&
                !rows.Any(row => row.SongId == songId && row.SourceKey is null &&
                    row.Provider == provider && row.Platform == src.Platform));
            MusicRules.Require(hasOtherUnexcluded, "INVALID_REQUEST");
        }

        int nextOrdinal = existing?.Ordinal ?? (rows.Count == 0 ? 0 : rows.Max(r => r.Ordinal) + 1);
        string exclusionId = existing?.ExclusionId ?? Guid.NewGuid().ToString("D");

        MusicSourceExclusionRecord? next = add
            ? new MusicSourceExclusionRecord(
                exclusionId,
                nextOrdinal,
                songId,
                provider,
                platform,
                providerName,
                title,
                artist,
                DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), sourceKey)
            : null;

        long nextRev = checked(savedRev + 1);
        doc.SetSourceExclusionsRevision(nextRev);
        doc.StageSourceExclusion(new MusicSourceExclusionMutation(exclusionId, next, nextOrdinal));
        return (new MusicSourceExclusionChangeResult(nextRev, true), true);
    }

    internal static (HashSet<(string SongId, string Provider, string Platform)> ProviderPlatforms,
        HashSet<(string SongId, string SourceKey, string Platform)> RecordingKeys) ReadSyncSnapshot(MusicLibrarySession doc)
    {
        var providerPlatforms = new HashSet<(string SongId, string Provider, string Platform)>();
        var recordingKeys = new HashSet<(string SongId, string SourceKey, string Platform)>();
        foreach (var row in doc.ReadSourceExclusions())
        {
            if (row.SourceKey is { Length: > 0 } sourceKey)
                recordingKeys.Add((row.SongId, sourceKey, row.Platform));
            else
                providerPlatforms.Add((row.SongId, row.Provider, row.Platform));
        }
        return (providerPlatforms, recordingKeys);
    }
}
