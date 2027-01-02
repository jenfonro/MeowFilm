using System.Text.Json;
using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities.Sync;

public enum MusicSyncConfirmationMode { OverwriteRemote, DestructiveSync }
public enum MusicSyncDiffAction
{
    CreatePlaylist, UpdatePlaylist, DeletePlaylist, ClearDefaultCollection, UpdateFavorites,
    SubscribeNetwork, UnsubscribeNetwork, DeleteLocalPlaylist, BulkRemoteRemove
}
public enum MusicSyncSongAction { Add, Remove, DeleteWithPlaylist, ClearWithDefaultCollection }

public sealed record MusicSyncDiffSong(string SongId, string Title, string Artist, MusicSyncSongAction Action, string TargetPlatform);
public sealed record MusicSyncDiffGroup(string Id, string Title, MusicSyncDiffAction Action, string TargetPlatform,
    string BadgeText, string SummaryText, IReadOnlyList<MusicSyncDiffSong> Songs);
public sealed record MusicSyncConfirmationPreview(MusicSyncConfirmationMode Mode, string Platform, string AccountId,
    string AccountScope, string Kind, string PlanDigest, string WarningText, IReadOnlyList<MusicSyncDiffGroup> Groups, long Revision);

internal sealed partial class MusicLibrarySyncEngine
{
    private sealed record CollectionTarget(string CollectionId, SyncRemote? Remote, string Name,
        bool Delete, bool Rename, string[] Desired, Dictionary<string, MusicSongSourceRecord> Sources);
    private sealed record SubscriptionTarget(SyncSubscription Remote, bool Subscribe);
    private sealed record OverwriteExecutionPlan(MusicSyncConfirmationPreview Preview, CollectionTarget[] Collections,
        SubscriptionTarget[] Subscriptions);

    private static string Digest<T>(T evidence) =>
        MusicRules.HashUtf8(JsonSerializer.SerializeToUtf8Bytes(evidence));

    internal async Task<MusicSyncConfirmationPreview> PreviewAsync(string? platform, string? kind)
    {
        await Initialize(token);
        var confirmation = state.Confirmation;
        bool destructive = platform is null;
        if (destructive)
        {
            MusicRules.Require(confirmation is not null, "CONFIRMATION_EXPIRED");
            platform = confirmation.Platform;
            kind = "all";
        }
        MusicRules.Require(platform is not null && MusicCollectionService.SyncPlatforms.Contains(platform));
        var settings = state.Platforms[platform];
        MusicSyncAdapter adapter;
        try { adapter = await Acquire(platform, requireSelection: false); }
        catch (MusicLibraryException error) when (destructive && error.Code is "ACCOUNT_REBIND_REQUIRED" or "AUTH_REQUIRED")
        {
            await ExpirePull(platform, settings);
            throw new MusicLibraryException("CONFIRMATION_EXPIRED");
        }
        if (confirmation is not null && destructive)
        {
            if (adapter.AccountId == confirmation.AccountId && adapter.AccountScope == confirmation.AccountScope &&
                settings.AccountId == adapter.AccountId && settings.AccountScope == adapter.AccountScope && Kinds(platform).Length != 0)
            {
                var data = await adapter.ReadAsync(Kinds(platform));
                Validate(data, adapter);
                var result = await PullWarning(adapter, data);
                await Guard();
                if (result is { } warning && warning.Confirmation.Token == confirmation.Token) return warning.Preview;
            }
            await ExpirePull(platform, settings);
            throw new MusicLibraryException("CONFIRMATION_EXPIRED");
        }

        MusicRules.Require(kind is "favorites" or "playlists");
        MusicRules.Require(state.Pending is null, "PENDING_WRITE");
        MusicRules.Require(!(kind == "favorites" ? settings.Favorites : settings.Playlists), "REVISION_CONFLICT");
        MusicRules.Require(MusicLibrarySyncService.HasContent(library, platform, kind), "INVALID_REQUEST");
        var pull = await adapter.ReadAsync(OverwriteKinds(kind));
        Validate(pull, adapter, kinds: OverwriteKinds(kind));
        var plan = await BuildOverwritePlanReadOnly(adapter, pull, kind);
        await Guard();
        return plan.Preview;
    }

    private async Task ExpirePull(string platform, MusicSyncPlatformRecord settings)
    {
        SetPlatform(platform, settings with { ApprovedConfirmationToken = null });
        state = state with { Confirmation = null };
        Status("blocked", "CONFIRMATION_EXPIRED");
        await Save();
    }

    private static string[] OverwriteKinds(string kind) => kind == "favorites" ? ["favorites"] : ["favorites", "playlist"];

    private async Task<OverwriteExecutionPlan> BuildOverwritePlanReadOnly(MusicSyncAdapter adapter, SyncDirectory pull, string kind)
    {
        string platform = adapter.Platform;
        string targetKind = kind == "favorites" ? "favorites" : "playlist";
        exclusionSnapshot = await exclusions.ReadSyncExclusionSnapshotAsync(token);
        var groups = new List<MusicSyncDiffGroup>();
        var targets = new List<CollectionTarget>();
        var relationships = new List<SubscriptionTarget>();
        var local = library.Collections.Where(c => c.Kind == targetKind).ToArray();
        var rows = pull.Collections.Where(r => r.Kind == targetKind).OrderBy(r => r.Id, StringComparer.Ordinal).ToArray();
        var seen = new HashSet<string>();
        foreach (var remote in rows)
        {
            var c = targetKind == "favorites" ? Collection("favorites") :
                local.SingleOrDefault(c => c.Bindings.Any(b => b.Platform == platform && b.AccountId == adapter.AccountId && b.RemoteId == remote.Id));
            if (c is not null) seen.Add(c.CollectionId);
            if (c is null || c.Deleted)
            {
                if (remote.SystemDefault && remote.Members.Count == 0 && c is null) continue;
                bool clear = remote.SystemDefault;
                string id = c?.CollectionId ?? "remote:" + remote.Id;
                var songs = remote.Members.Select(m => new MusicSyncDiffSong(m.Id, m.Song.Title, m.Song.Artist,
                    clear ? MusicSyncSongAction.ClearWithDefaultCollection : MusicSyncSongAction.DeleteWithPlaylist, platform)).ToArray();
                targets.Add(new(id, remote, remote.Name, true, false, [], []));
                groups.Add(new(id, remote.Name, clear ? MusicSyncDiffAction.ClearDefaultCollection : MusicSyncDiffAction.DeletePlaylist,
                    platform, clear ? "清空歌曲" : "删除歌单", $"{songs.Length} 首", songs));
            }
            else await PlanCollection(c, remote);
        }
        foreach (var c in local.Where(c => !c.Deleted && !seen.Contains(c.CollectionId)).OrderBy(c => c.CollectionId, StringComparer.Ordinal))
        {
            if (c.Bindings.Any(b => b.Platform == platform && pull.Directory.Any(d => d.Id == b.RemoteId))) continue;
            await PlanCollection(c, null);
        }

        async Task PlanCollection(MusicCollectionRecord c, SyncRemote? remote)
        {
            var binding = c.Bindings.SingleOrDefault(b => b.Platform == platform && b.RemoteId == remote?.Id);
            var mapped = new Dictionary<string, string>();
            foreach (var m in remote?.Members ?? [])
            {
                var id = binding?.Map.GetValueOrDefault(m.Key) ?? await songService.MatchSyncMemberAsync(m.Song, token);
                if (id is not null) mapped[m.Key] = id;
            }
            var (desired, sources) = await DesiredMembers(c, adapter, remote, mapped);
            var current = remote?.Ids ?? [];
            var changes = new List<MusicSyncDiffSong>();
            foreach (var m in remote?.Members ?? [])
                if (!desired.Contains(m.Id))
                    changes.Add(new(m.Id, m.Song.Title, m.Song.Artist, MusicSyncSongAction.Remove, platform));
            foreach (var id in desired.Except(current))
            {
                var source = sources[id];
                changes.Add(new(id, source.Name ?? id, source.Singer ?? "", MusicSyncSongAction.Add, platform));
            }
            bool rename = remote is { Kind: "playlist", SystemDefault: false } && !c.RenameConflict && remote.Name != c.Name;
            bool order = platform != "tx" && !current.SequenceEqual(desired);
            targets.Add(new(c.CollectionId, remote, c.Name, false, rename, desired, sources));
            if (remote is not null && changes.Count == 0 && !rename && !order) return;
            var action = remote is null ? MusicSyncDiffAction.CreatePlaylist : targetKind == "favorites"
                ? MusicSyncDiffAction.UpdateFavorites : MusicSyncDiffAction.UpdatePlaylist;
            groups.Add(new(c.CollectionId, c.Name, action, platform,
                remote is null ? "新增歌单" : targetKind == "favorites" ? "更新收藏" : "更新歌单",
                (rename ? $"{remote!.Name} → {c.Name} · " : "") + (order && changes.Count == 0 ? "调整顺序" : $"{changes.Count} 首变更"), changes));
        }

        if (kind == "playlists")
        {
            var refs = library.NetworkPlaylists.Where(r => r.Platform == platform && r.Present).ToDictionary(r => r.RemoteId);
            foreach (var remote in pull.Subscriptions.OrderBy(r => r.Id, StringComparer.Ordinal))
            {
                if (refs.Remove(remote.Id)) continue;
                relationships.Add(new(remote, false));
                groups.Add(new(remote.Id, remote.Name, MusicSyncDiffAction.UnsubscribeNetwork, platform, "退订歌单", "取消平台订阅", []));
            }
            var orderedRefs = refs.Values.OrderBy(r => r.RemoteId, StringComparer.Ordinal).ToArray();
            foreach (var r in orderedRefs)
                MusicRules.Require(!pull.Directory.Any(d => d.Owned && d.Id == r.RemoteId), "READ_ONLY");
            if (orderedRefs.Length > 0)
            {
                var resolved = new SyncSubscription[orderedRefs.Length];
                using var gate = new SemaphoreSlim(4, 4);
                var tasks = new Task[orderedRefs.Length];
                for (int i = 0; i < orderedRefs.Length; i++)
                {
                    int index = i;
                    var r = orderedRefs[index];
                    tasks[index] = ResolveTargetAsync(index, r);
                }
                await Task.WhenAll(tasks).ConfigureAwait(false);
                for (int i = 0; i < orderedRefs.Length; i++)
                {
                    var r = orderedRefs[i];
                    var target = resolved[i];
                    MusicRules.Require(target.Id == r.RemoteId, "IDENTITY_MISMATCH");
                    relationships.Add(new(target, true));
                    groups.Add(new(r.PlaylistId, r.Name, MusicSyncDiffAction.SubscribeNetwork, platform, "订阅歌单", "新增平台订阅", []));
                }

                async Task ResolveTargetAsync(int index, MusicNetworkPlaylistRecord r)
                {
                    await gate.WaitAsync(token).ConfigureAwait(false);
                    try
                    {
                        resolved[index] = await adapter.SubscriptionTargetAsync(r.RemoteId, r.Name, r.Cover, r.SongCount).ConfigureAwait(false);
                    }
                    finally
                    {
                        gate.Release();
                    }
                }
            }
        }

        string digest = Digest(new
        {
            platform, adapter.AccountId, adapter.AccountScope, kind,
            directory = pull.Directory.Where(d => kind == "playlists" ? d.Kind != "favorites" : d.Kind == "favorites").OrderBy(d => d.Id, StringComparer.Ordinal),
            signatures = rows.Select(r => r.Signature),
            subscriptions = pull.Subscriptions.Where(_ => kind == "playlists").OrderBy(r => r.Id, StringComparer.Ordinal).Select(r => new { r.Id, r.Name, r.Locator }),
            actions = targets.OrderBy(t => t.CollectionId, StringComparer.Ordinal).Select(t => new
            {
                t.CollectionId, remote = t.Remote?.Id, t.Name, t.Delete, t.Rename, t.Desired
            }),
            relationships = relationships.Select(t => new { t.Subscribe, t.Remote.Id, t.Remote.Locator })
        });
        return new(new(MusicSyncConfirmationMode.OverwriteRemote, platform, adapter.AccountId, adapter.AccountScope,
            kind, digest, "将以本地内容覆盖平台，可能删除歌单、退订或清空平台歌曲。", groups.ToArray(), state.Revision),
            targets.ToArray(), relationships.ToArray());
    }

    private async Task<(MusicSyncConfirmationRecord Confirmation, MusicSyncConfirmationPreview Preview)?> PullWarning(
        MusicSyncAdapter adapter, SyncDirectory pull)
    {
        string platform = adapter.Platform;
        var known = library.Collections.Where(c => !c.Deleted && Enabled(platform, c.Kind))
            .SelectMany(c => c.Bindings.Where(b => b.Platform == platform && b.AccountId == adapter.AccountId && b.Writable)
                .Select(b => (Collection: c, Binding: b))).OrderBy(x => x.Binding.RemoteId, StringComparer.Ordinal).ToArray();
        int missing = known.Count(x => !pull.Directory.Any(d => d.Id == x.Binding.RemoteId));
        bool empty = missing > 0 && missing == known.Length;
        var groups = new List<MusicSyncDiffGroup>();
        var evidence = new List<(string RemoteId, string? Signature, long Revision, string[] Removed)>();
        int count = 0;
        foreach (var (c, b) in known)
        {
            var remote = pull.Collections.SingleOrDefault(r => r.Id == b.RemoteId);
            string[] removed;
            if (remote is null)
            {
                if (pull.Directory.Any(d => d.Id == b.RemoteId) || missing != known.Length && missing < 20) continue;
                removed = c.Order;
                count++;
            }
            else
            {
                var present = new HashSet<string>();
                foreach (var m in remote.Members)
                {
                    var id = b.Map.GetValueOrDefault(m.Key) ?? await songService.MatchSyncMemberAsync(m.Song, token);
                    if (id is not null) present.Add(id);
                }
                removed = b.Baseline.Select(k => b.Map.GetValueOrDefault(k, k)).Except(present).Order(StringComparer.Ordinal).ToArray();
                bool cleared = b.Baseline.Length > 0 && remote.Members.Count == 0;
                if (!cleared && removed.Length < 20) continue;
                empty |= cleared;
                count += removed.Length;
            }
            evidence.Add((b.RemoteId, remote?.Signature, c.Revision, removed));
            var songs = await songService.ReadSongsAsync(removed, token);
            bool deleted = remote is null;
            groups.Add(new(c.CollectionId, c.Name, deleted ? MusicSyncDiffAction.DeleteLocalPlaylist : MusicSyncDiffAction.BulkRemoteRemove,
                platform, deleted ? c.Bindings.Length > 1 ? "平台歌单缺失" : "删除本地歌单" : "平台移出歌曲",
                $"{removed.Length} 首", removed.Select(id => new MusicSyncDiffSong(id, songs.GetValueOrDefault(id)?.Title ?? id,
                    songs.GetValueOrDefault(id)?.Artist ?? "", deleted ? MusicSyncSongAction.DeleteWithPlaylist : MusicSyncSongAction.Remove,
                    platform)).ToArray()));
        }
        if (groups.Count == 0) return null;
        string code = empty ? "EMPTY_REMOTE" : "BULK_REMOTE_DELETE";
        string digest = Digest(new
        {
            platform, adapter.AccountId, adapter.AccountScope, code,
            changes = evidence.Select(e => new { e.RemoteId, e.Signature, e.Revision, e.Removed })
        });
        return (new(digest, code, count, platform, adapter.AccountId, adapter.AccountScope),
            new(MusicSyncConfirmationMode.DestructiveSync, platform, adapter.AccountId, adapter.AccountScope, "all",
                digest, "平台内容异常减少，继续同步可能移除本地及其他同步平台的内容。", groups.ToArray(), state.Revision));
    }

    private async Task ProtectPull()
    {
        foreach (var (platform, pull) in pulls)
        {
            var warning = await PullWarning(adapters[platform], pull);
            var settings = state.Platforms[platform];
            if (warning is null || warning.Value.Confirmation.Token == settings.ApprovedConfirmationToken) continue;
            SetPlatform(platform, settings with { ApprovedConfirmationToken = null });
            state = state with { Confirmation = warning.Value.Confirmation };
            Status("blocked", "CONFIRMATION_REQUIRED");
            await Save();
            throw new MusicLibraryException("CONFIRMATION_REQUIRED");
        }
    }
}
