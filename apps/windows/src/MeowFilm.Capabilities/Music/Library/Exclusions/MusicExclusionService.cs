using MeowFilm.Platform.Storage;
using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;

namespace MeowFilm.Capabilities.Library;

public sealed class MusicExclusionService(IStorageDatabase database, MusicSongService songs)
{
    private const string scope = "local";
    public const string OfficialProvider = "official";
    public static string NormalizeProvider(string provider) => provider == OfficialProvider || provider.StartsWith("official:", StringComparison.Ordinal) ? OfficialProvider : provider;
    public event Action? SourceExclusionsChanged;
    private (MusicSourceExclusionChangeResult Result, bool Mutate) Mutate(
        DatabaseSession doc,
        bool add,
        string songId,
        string provider,
        string platform,
        string providerName = "",
        string title = "",
        string artist = "",
        string? sourceKey = null)
    {
        provider = NormalizeProvider(provider);
        MusicRules.Require(
            MusicRules.IsValidId(songId, null) &&
            (sourceKey is null ? provider.Trim().Length > 0 : sourceKey.Trim().Length > 0) &&
            NativeMusicSong.Platforms.Contains(platform),
            "INVALID_REQUEST");
        long savedRev = MusicSettingsStore.ReadSourceExclusionsRevision(doc, scope) ?? 0;
        var rows = MusicSettingsStore.ReadSourceExclusions(doc, scope);
        var existing = rows.FirstOrDefault(row => row.SongId == songId && row.Platform == platform &&
            (sourceKey is null ? row.SourceKey is null && row.Provider == provider : row.SourceKey == sourceKey));
        // The write transaction performs the authoritative existence check, including NULL semantics.
        bool exists = sourceKey is null
            ? doc.Scalar<long?>("SELECT 1 FROM windows_music_source_exclusions WHERE scope=$scope AND song_id=$song AND platform=$platform AND provider=$provider AND source_key IS NULL LIMIT 1", ("$scope", scope), ("$song", songId), ("$platform", platform), ("$provider", provider)) is not null
            : doc.Scalar<long?>("SELECT 1 FROM windows_music_source_exclusions WHERE scope=$scope AND song_id=$song AND platform=$platform AND source_key=$source LIMIT 1", ("$scope", scope), ("$song", songId), ("$platform", platform), ("$source", sourceKey)) is not null;
        if (exists != (existing is not null)) existing = exists ? existing : throw new MusicLibraryException("CORRUPT_EXCLUSIONS");

        if (add == (existing is not null))
            return (new MusicSourceExclusionChangeResult(savedRev, false), false);

        if (add && sourceKey is { } recordingKey &&
            songs.ReadRecordOrTemporary(doc, songId) is { } song)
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
        MusicSettingsStore.WriteSourceExclusionsRevision(doc, scope, nextRev);
        MusicSettingsStore.ApplySourceExclusionMutation(doc, scope, new MusicSourceExclusionMutation(exclusionId, next, nextOrdinal));
        return (new MusicSourceExclusionChangeResult(nextRev, true), true);
    }

    public Task<MusicSourceExclusionListResult> ListSourceExclusionsAsync(
        string? songId = null,
        MusicSourceExclusionTier? tier = null,
        CancellationToken cancellationToken = default) =>
        database.ReadSnapshotAsync(db => new MusicSourceExclusionListResult(MusicSettingsStore.ReadSourceExclusionsRevision(db, scope) ?? 0,
            MusicSettingsStore.ReadSourceExclusions(db, scope).Where(row => (songId is null || row.SongId == songId) &&
                (tier is null || (row.SourceKey is null ? MusicSourceExclusionTier.ProviderPlatform : MusicSourceExclusionTier.Recording) == tier)).ToArray()), cancellationToken);

    public async Task<MusicSourceExclusionChangeResult> AddSourceExclusionAsync(
        string songId,
        string provider,
        string platform,
        string providerName,
        string title,
        string artist,
        CancellationToken cancellationToken = default)
    {
        var result = await WriteAsync(
            doc => Mutate(doc, add: true, songId, provider, platform, providerName, title, artist),
            cancellationToken).ConfigureAwait(false);
        if (result.Changed) SourceExclusionsChanged?.Invoke();
        return result;
    }

    public async Task<MusicSourceExclusionChangeResult> RemoveSourceExclusionAsync(
        string songId,
        string provider,
        string platform,
        CancellationToken cancellationToken = default)
    {
        var result = await WriteAsync(
            doc => Mutate(doc, add: false, songId, provider, platform),
            cancellationToken).ConfigureAwait(false);
        if (result.Changed) SourceExclusionsChanged?.Invoke();
        return result;
    }

    public async Task<MusicSourceExclusionChangeResult> AddRecordingExclusionAsync(
        string songId,
        string provider,
        string sourceKey,
        string platform,
        string providerName,
        string title,
        string artist,
        CancellationToken cancellationToken = default)
    {
        var result = await WriteAsync(doc => Mutate(
            doc, true, songId, provider, platform, providerName, title, artist, sourceKey), cancellationToken).ConfigureAwait(false);
        if (result.Changed) SourceExclusionsChanged?.Invoke();
        return result;
    }

    public async Task<MusicSourceExclusionChangeResult> RemoveRecordingExclusionAsync(
        string songId,
        string provider,
        string sourceKey,
        string platform,
        CancellationToken cancellationToken = default)
    {
        var result = await WriteAsync(doc => Mutate(
            doc, false, songId, provider, platform, sourceKey: sourceKey), cancellationToken).ConfigureAwait(false);
        if (result.Changed) SourceExclusionsChanged?.Invoke();
        return result;
    }

    private async Task<MusicSourceExclusionChangeResult> WriteAsync(Func<DatabaseSession, (MusicSourceExclusionChangeResult Result, bool Mutate)> write, CancellationToken token) =>
        (await database.WriteAsync(write, token).ConfigureAwait(false)).Result;

    public async Task<JsonArray> ExportTransferJsonAsync(CancellationToken token = default)
    {
        var rows = await database.ReadSnapshotAsync(db => MusicSettingsStore.ReadSourceExclusions(db, scope), token);
        return new JsonArray(rows.Select(item => (JsonNode)new JsonObject {
            ["songId"] = item.SongId, ["provider"] = item.Provider, ["platform"] = item.Platform,
            ["providerName"] = item.ProviderName, ["title"] = item.Title, ["artist"] = item.Artist,
            ["sourceKey"] = item.SourceKey, ["excludedAtMs"] = item.ExcludedAtMs }).ToArray());
    }

    public async Task ClearAsync(CancellationToken token = default)
    {
        await database.WriteAsync(db =>
        {
            db.Execute("DELETE FROM music_source_exclusions WHERE scope=$scope", ("$scope", scope));
            MusicSettingsStore.WriteSourceExclusionsRevision(db, scope, checked((MusicSettingsStore.ReadSourceExclusionsRevision(db, scope) ?? 0) + 1));
            return true;
        }, token).ConfigureAwait(false);
        SourceExclusionsChanged?.Invoke();
    }

    public async Task ImportTransferJsonAsync(JsonElement exclusionsEl, CancellationToken token = default)
    {
        await database.WriteAsync(db =>
        {
            long revision = MusicSettingsStore.ReadSourceExclusionsRevision(db, scope) ?? 0;
            db.Execute("DELETE FROM music_source_exclusions WHERE scope=$scope", ("$scope", scope));
            var seen = new HashSet<(string Song, string Provider, string Platform, string? Source)>();
            int ordinal = 0;
            foreach (var item in exclusionsEl.EnumerateArray())
            {
                string? key = TryGetString(item, "sourceKey", out var sourceKey) && !string.IsNullOrWhiteSpace(sourceKey) ? sourceKey : null;
                if (!TryGetString(item, "songId", out var songId) || !MusicRules.IsValidId(songId, null) ||
                    !TryGetString(item, "platform", out var platform) || !NativeMusicSong.Platforms.Contains(platform)) continue;
                string provider = NormalizeProvider(TryGetString(item, "provider", out var rawProvider) ? rawProvider : "");
                if (key is null && string.IsNullOrWhiteSpace(provider)) continue;
                if (!seen.Add((songId, key is null ? provider : "", platform, key))) continue;
                TryGetString(item, "providerName", out var name); TryGetString(item, "title", out var title); TryGetString(item, "artist", out var artist);
                long at = TryGetInt64(item, "excludedAtMs", out long time) && time >= 0 ? time : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                string id = Guid.NewGuid().ToString("D");
                var row = new MusicSourceExclusionRecord(id, ordinal, songId, provider, platform, name, title, artist, at, key);
                MusicSettingsStore.ApplySourceExclusionMutation(db, scope, new(id, row, ordinal++));
            }
            MusicSettingsStore.WriteSourceExclusionsRevision(db, scope, checked(revision + 1));
            return true;
        }, token).ConfigureAwait(false);
        SourceExclusionsChanged?.Invoke();
    }

    public Task<(HashSet<(string SongId, string Provider, string Platform)> ProviderPlatforms,
        HashSet<(string SongId, string SourceKey, string Platform)> RecordingKeys)> ReadSyncExclusionSnapshotAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db =>
        {
            var rows = MusicSettingsStore.ReadSourceExclusions(db, scope);
            return (rows.Where(row => row.SourceKey is null).Select(row => (row.SongId, row.Provider, row.Platform)).ToHashSet(),
                rows.Where(row => row.SourceKey is not null).Select(row => (row.SongId, row.SourceKey!, row.Platform)).ToHashSet());
        }, token);
}
