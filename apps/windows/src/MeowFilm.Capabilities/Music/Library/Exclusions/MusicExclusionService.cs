using MeowFilm.Platform.Storage;
using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Core;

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
            ? doc.Scalar<long?>("SELECT 1 FROM music_source_exclusions WHERE scope=$scope AND song_id=$song AND platform=$platform AND provider=$provider AND source_key IS NULL LIMIT 1", ("$scope", scope), ("$song", songId), ("$platform", platform), ("$provider", provider)) is not null
            : doc.Scalar<long?>("SELECT 1 FROM music_source_exclusions WHERE scope=$scope AND song_id=$song AND platform=$platform AND source_key=$source LIMIT 1", ("$scope", scope), ("$song", songId), ("$platform", platform), ("$source", sourceKey)) is not null;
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
        SyncOutboxHelper.EnqueueInTransaction(doc, "music_settings", "singleton", "upsert");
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
        Action? persisted = null;
        var result = await WriteAsync(
            doc =>
            {
                persisted = songs.PersistTemporaryInTransaction(doc, songId);
                return Mutate(doc, add: true, songId, provider, platform, providerName, title, artist);
            },
            cancellationToken, onCommitted: () => persisted?.Invoke()).ConfigureAwait(false);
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
        Action? persisted = null;
        var result = await WriteAsync(doc =>
        {
            persisted = songs.PersistTemporaryInTransaction(doc, songId);
            return Mutate(doc, true, songId, provider, platform, providerName, title, artist, sourceKey);
        }, cancellationToken, onCommitted: () => persisted?.Invoke()).ConfigureAwait(false);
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

    public async Task<MusicSourceExclusionChangeResult> AddSourceExclusionsAsync(string songId,
        IReadOnlyList<(string Provider, string Platform, string ProviderName)> items, string title, string artist,
        CancellationToken token = default)
    {
        Action? persisted = null;
        var saved = await database.WriteAsync<(MusicSourceExclusionChangeResult Result, bool Mutate)>(db =>
        {
            persisted = songs.PersistTemporaryInTransaction(db, songId);
            MusicRules.Require(MusicRules.IsValidId(songId, null), "INVALID_REQUEST");
            long revision = MusicSettingsStore.ReadSourceExclusionsRevision(db, scope) ?? 0;
            var rows = MusicSettingsStore.ReadSourceExclusions(db, scope).ToList();
            var additions = new List<MusicSourceExclusionRecord>();
            foreach (var value in items)
            {
                string provider = NormalizeProvider(value.Provider);
                MusicRules.Require(provider.Trim().Length > 0 && NativeMusicSong.Platforms.Contains(value.Platform), "INVALID_REQUEST");
                if (rows.Any(row => row.SongId == songId && row.Provider == provider && row.Platform == value.Platform && row.SourceKey is null)) continue;
                var next = new MusicSourceExclusionRecord(Guid.NewGuid().ToString("D"), rows.Count == 0 ? 0 : rows.Max(row => row.Ordinal) + 1,
                    songId, provider, value.Platform, value.ProviderName, title, artist, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), null);
                MusicSettingsStore.ApplySourceExclusionMutation(db, scope, new(next.ExclusionId, next, next.Ordinal));
                rows.Add(next); additions.Add(next);
            }
            if (additions.Count == 0) return (Result: new MusicSourceExclusionChangeResult(revision, false), Mutate: false);
            long nextRevision = checked(revision + 1);
            MusicSettingsStore.WriteSourceExclusionsRevision(db, scope, nextRevision);
            SyncOutboxHelper.EnqueueInTransaction(db, "music_settings", "singleton", "upsert");
            return (Result: new MusicSourceExclusionChangeResult(nextRevision, true), Mutate: true);
        }, token).ConfigureAwait(false);
        persisted?.Invoke();
        if (saved.Mutate) SyncOutboxHelper.NotifyCommitted("music_settings", "singleton");
        if (saved.Result.Changed) SourceExclusionsChanged?.Invoke();
        return saved.Result;
    }

    public async Task<MusicSourceExclusionChangeResult> RemoveSongExclusionsAsync(string songId, CancellationToken token = default)
    {
        var saved = await database.WriteAsync<(MusicSourceExclusionChangeResult Result, bool Mutate)>(db =>
        {
            MusicRules.Require(MusicRules.IsValidId(songId, null), "INVALID_REQUEST");
            long revision = MusicSettingsStore.ReadSourceExclusionsRevision(db, scope) ?? 0;
            var rows = MusicSettingsStore.ReadSourceExclusions(db, scope).Where(row => row.SongId == songId).ToArray();
            if (rows.Length == 0) return (Result: new MusicSourceExclusionChangeResult(revision, false), Mutate: false);
            foreach (var row in rows) MusicSettingsStore.ApplySourceExclusionMutation(db, scope, new(row.ExclusionId, null, row.Ordinal));
            long nextRevision = checked(revision + 1);
            MusicSettingsStore.WriteSourceExclusionsRevision(db, scope, nextRevision);
            SyncOutboxHelper.EnqueueInTransaction(db, "music_settings", "singleton", "upsert");
            return (Result: new MusicSourceExclusionChangeResult(nextRevision, true), Mutate: true);
        }, token).ConfigureAwait(false);
        if (saved.Mutate) SyncOutboxHelper.NotifyCommitted("music_settings", "singleton");
        if (saved.Result.Changed) SourceExclusionsChanged?.Invoke();
        return saved.Result;
    }

    private async Task<MusicSourceExclusionChangeResult> WriteAsync(Func<DatabaseSession, (MusicSourceExclusionChangeResult Result, bool Mutate)> write, CancellationToken token, Action? onCommitted = null)
    {
        var saved = await database.WriteAsync(write, token).ConfigureAwait(false);
        onCommitted?.Invoke();
        if (saved.Mutate) SyncOutboxHelper.NotifyCommitted("music_settings", "singleton");
        return saved.Result;
    }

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
            SyncOutboxHelper.EnqueueInTransaction(db, "music_settings", "singleton", "upsert");
            return true;
        }, token).ConfigureAwait(false);
        SyncOutboxHelper.NotifyCommitted("music_settings", "singleton");
        SourceExclusionsChanged?.Invoke();
    }

    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement exclusionsEl, CancellationToken token = default)
    {
        var group = new SettingsTransferGroupResult("music", "sourceExclusions");
        var valid = new List<MusicSourceExclusionRecord>(); var validKeys = new HashSet<string>(StringComparer.Ordinal); int invalid = 0;
        foreach (var item in exclusionsEl.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object || !TryGetString(item, "songId", out var songId) || !MusicRules.IsValidId(songId, null) ||
                !TryGetString(item, "platform", out var platform) || !NativeMusicSong.Platforms.Contains(platform) ||
                !TryGetInt64(item, "excludedAtMs", out long at) || at < 0) { invalid++; continue; }
            string? key = TryGetString(item, "sourceKey", out var sourceKey) && !string.IsNullOrWhiteSpace(sourceKey) ? sourceKey : null;
            string provider = NormalizeProvider(TryGetString(item, "provider", out var rawProvider) ? rawProvider : "");
            if (key is null && string.IsNullOrWhiteSpace(provider)) { invalid++; continue; }
            TryGetString(item, "providerName", out var name); TryGetString(item, "title", out var title); TryGetString(item, "artist", out var artist);
            var candidate = new MusicSourceExclusionRecord("", valid.Count, songId, provider, platform, name, title, artist, at, key);
            string identity = ExclusionKey(candidate);
            if (!validKeys.Add(identity)) { invalid++; continue; }
            valid.Add(candidate);
        }
        var changed = await database.WriteAsync(db =>
        {
            long revision = MusicSettingsStore.ReadSourceExclusionsRevision(db, scope) ?? 0;
            var rows = MusicSettingsStore.ReadSourceExclusions(db, scope);
            var existing = rows.GroupBy(ExclusionKey, StringComparer.Ordinal).ToDictionary(group => group.Key, group => group.First(), StringComparer.Ordinal);
            var normalized = valid.Select(item => existing.TryGetValue(ExclusionKey(item), out var old) ? item with { ExclusionId = old.ExclusionId } : item with { ExclusionId = Guid.NewGuid().ToString("D") }).ToArray();
            var plan = SettingsTransferListPlanner.Plan(exclusionsEl.GetArrayLength() == 0, normalized, invalid, existing, ExclusionKey,
                (a,b) => a.SongId == b.SongId && a.Provider == b.Provider && a.Platform == b.Platform && a.ProviderName == b.ProviderName && a.Title == b.Title && a.Artist == b.Artist && a.ExcludedAtMs == b.ExcludedAtMs && a.SourceKey == b.SourceKey);
            var desired = plan.Mode switch
            {
                SettingsTransferListMode.ClearTransferable => Array.Empty<MusicSourceExclusionRecord>(),
                SettingsTransferListMode.RejectAllInvalid => rows.ToArray(),
                SettingsTransferListMode.ReplaceTransferable => normalized,
                _ => rows.Select(row => existing.TryGetValue(ExclusionKey(row), out var first) && first.ExclusionId == row.ExclusionId &&
                        plan.Updated.FirstOrDefault(updated => ExclusionKey(updated) == ExclusionKey(row)) is { } updated
                        ? updated with { ExclusionId = row.ExclusionId, Ordinal = row.Ordinal } : row)
                    .Concat(plan.Added.Select((item, index) => item with { Ordinal = (rows.Count == 0 ? -1 : rows.Max(row => row.Ordinal)) + index + 1 }))
                    .ToArray()
            };
            static bool SameContent(MusicSourceExclusionRecord left, MusicSourceExclusionRecord right) =>
                left.SongId == right.SongId && left.Provider == right.Provider && left.Platform == right.Platform &&
                left.ProviderName == right.ProviderName && left.Title == right.Title && left.Artist == right.Artist &&
                left.ExcludedAtMs == right.ExcludedAtMs && left.SourceKey == right.SourceKey;
            var retainedIds = plan.Mode == SettingsTransferListMode.ReplaceTransferable
                ? normalized.Where(item => existing.ContainsKey(ExclusionKey(item))).Select(item => existing[ExclusionKey(item)].ExclusionId).ToHashSet(StringComparer.Ordinal)
                : new HashSet<string>(StringComparer.Ordinal);
            int removedRows = plan.Mode switch
            {
                SettingsTransferListMode.ClearTransferable => rows.Count,
                SettingsTransferListMode.ReplaceTransferable => rows.Count(row => !retainedIds.Contains(row.ExclusionId)),
                _ => 0
            };
            var survivingOld = rows.Where(row => plan.Mode != SettingsTransferListMode.ReplaceTransferable || retainedIds.Contains(row.ExclusionId)).ToArray();
            bool changed = plan.Mode switch
            {
                SettingsTransferListMode.ClearTransferable => rows.Count > 0,
                SettingsTransferListMode.RejectAllInvalid => false,
                SettingsTransferListMode.ReplaceTransferable => removedRows > 0 || desired.Length != survivingOld.Length ||
                    desired.Where((item, ordinal) => ordinal < survivingOld.Length)
                        .Select((item, ordinal) => item.ExclusionId != survivingOld[ordinal].ExclusionId ||
                            !SameContent(item, survivingOld[ordinal])).Any(value => value),
                _ => plan.Applied > 0 || plan.Removed > 0
            };
            bool pureReorder = plan.Mode == SettingsTransferListMode.ReplaceTransferable && changed && plan.Applied == 0 && removedRows == 0;
            var oldSequence = survivingOld.Select((row, index) => (Key: ExclusionKey(row), Index: index))
                .GroupBy(pair => pair.Key, StringComparer.Ordinal).ToDictionary(group => group.Key, group => group.First().Index, StringComparer.Ordinal);
            int movedUnchanged = pureReorder
                ? desired.Select((item, ordinal) => (item, ordinal))
                    .Count(pair => oldSequence.TryGetValue(ExclusionKey(pair.item), out var oldIndex) && oldIndex != pair.ordinal)
                : 0;
            if (changed)
            {
                var desiredIds = desired.Select(item => item.ExclusionId).ToHashSet(StringComparer.Ordinal);
                foreach (var removed in rows.Where(row => !desiredIds.Contains(row.ExclusionId)))
                    MusicSettingsStore.ApplySourceExclusionMutation(db, scope, new(removed.ExclusionId, null, removed.Ordinal));
                for (int ordinal = 0; ordinal < desired.Length; ordinal++)
                {
                    var item = desired[ordinal];
                    var old = rows.FirstOrDefault(row => row.ExclusionId == item.ExclusionId);
                    if (old is not null && old.Ordinal == (plan.Mode == SettingsTransferListMode.ReplaceTransferable ? ordinal : item.Ordinal) && SameContent(old, item)) continue;
                    int position = plan.Mode == SettingsTransferListMode.ReplaceTransferable ? ordinal : item.Ordinal;
                    MusicSettingsStore.ApplySourceExclusionMutation(db, scope, new(item.ExclusionId, item with { Ordinal = position }, position));
                }
                MusicSettingsStore.WriteSourceExclusionsRevision(db, scope, checked(revision + 1));
                SyncOutboxHelper.EnqueueInTransaction(db, "music_settings", "singleton", "upsert");
            }
            group.Applied = plan.Applied + movedUnchanged;
            group.Removed = removedRows;
            group.Unchanged = plan.Unchanged - movedUnchanged;
            group.Unadopted = plan.Unadopted;
            group.ExplicitlyCleared = plan.ExplicitlyCleared;
            return changed;
        }, token).ConfigureAwait(false);
        if (changed)
        {
            SyncOutboxHelper.NotifyCommitted("music_settings", "singleton");
            SourceExclusionsChanged?.Invoke();
        }
        return group;
    }

    private static string ExclusionKey(MusicSourceExclusionRecord row) => row.SourceKey is { } recording
        ? "recording\0" + row.SongId + "\0" + row.Platform + "\0" + recording
        : "provider\0" + row.SongId + "\0" + row.Platform + "\0" + row.Provider;

    public Task<(HashSet<(string SongId, string Provider, string Platform)> ProviderPlatforms,
        HashSet<(string SongId, string SourceKey, string Platform)> RecordingKeys)> ReadSyncExclusionSnapshotAsync(CancellationToken token = default) =>
        database.ReadSnapshotAsync(db =>
        {
            var rows = MusicSettingsStore.ReadSourceExclusions(db, scope);
            return (rows.Where(row => row.SourceKey is null).Select(row => (row.SongId, row.Provider, row.Platform)).ToHashSet(),
                rows.Where(row => row.SourceKey is not null).Select(row => (row.SongId, row.SourceKey!, row.Platform)).ToHashSet());
        }, token);
}
