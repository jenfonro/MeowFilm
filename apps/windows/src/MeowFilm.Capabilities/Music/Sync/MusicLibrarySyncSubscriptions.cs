using System.Runtime.ExceptionServices;
using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities.Sync;

internal sealed partial class MusicLibrarySyncEngine
{
    private void ReplaceNetworkPlaylist(MusicNetworkPlaylistRecord updated)
    {
        var list = library.NetworkPlaylists.ToArray();
        int idx = Array.FindIndex(list, r => r.PlaylistId == updated.PlaylistId);
        list[idx] = updated;
        library = library with { NetworkPlaylists = list };
    }

    private static MusicNetworkPlaylistRecord ApplySubscriptionBaseline(
        MusicNetworkPlaylistRecord reference, MusicSyncAdapter adapter, SyncSubscription? actual) =>
        reference with
        {
            SubAccountId = adapter.AccountId,
            SubPresent = actual is not null,
            SubListId = actual?.Locator.ListId,
            SubCreatorId = actual?.Locator.CreatorId,
            SubCreatorListId = actual?.Locator.CreatorListId
        };

    private void MergeSubscriptions(Dictionary<string, SyncDirectory> pulls)
    {
        foreach (var (platform, pull) in pulls)
        {
            if (!Enabled(platform, "playlist")) continue;
            SetAccount(platform, pull.AccountId);
            var adapter = adapters[platform];
            var actual = pull.Subscriptions.ToDictionary(subscription => subscription.Id, StringComparer.Ordinal);
            foreach (var reference in library.NetworkPlaylists.Where(r => r.Platform == platform).ToArray())
            {
                var before = reference;
                var next = reference;
                actual.TryGetValue(reference.RemoteId, out var remote);
                if (next.IntentAccountId is not null)
                    MusicRules.Require(next.IntentAccountId == adapter.AccountId, "ACCOUNT_REBIND_REQUIRED");
                else if (next.SubAccountId is not null)
                {
                    MusicRules.Require(next.SubAccountId == adapter.AccountId, "ACCOUNT_REBIND_REQUIRED");
                    if ((next.SubPresent == true) != (remote is not null))
                        next = next with { Present = remote is not null };
                }
                else if (remote is null && next.Present)
                    next = next with { IntentAccountId = adapter.AccountId, IntentPresent = true };
                else if (remote is not null)
                    next = next with { Present = true };

                if (remote is not null)
                    next = next with { Name = remote.Name, Cover = remote.Cover, SongCount = remote.Count };

                next = ApplySubscriptionBaseline(next, adapter, remote);
                if (next.IntentAccountId == adapter.AccountId && next.IntentPresent == next.SubPresent)
                    next = next with { IntentAccountId = null, IntentPresent = null };
                if (next != before) next = next with { Revision = checked(next.Revision + 1) };
                ReplaceNetworkPlaylist(next);
                actual.Remove(reference.RemoteId);
            }
            foreach (var remote in actual.Values)
            {
                var created = ApplySubscriptionBaseline(
                    MusicCollectionService.NewNetworkPlaylist(library, platform, remote.Id, remote.Name, remote.Cover, remote.Count),
                    adapter, remote);
                library = library with { NetworkPlaylists = [.. library.NetworkPlaylists, created] };
            }
        }
    }

    private async Task<SyncDirectory> ReadSubscriptions(MusicSyncAdapter adapter)
    {
        var actual = await adapter.ReadSubscriptionsAsync();
        MusicRules.Require(actual.AccountId == adapter.AccountId, "IDENTITY_MISMATCH");
        await Guard();
        return actual;
    }

    private void ImportSubscriptions(MusicSyncAdapter adapter, IReadOnlyList<SyncSubscription> subscriptions)
    {
        foreach (var remote in subscriptions)
        {
            var existing = library.NetworkPlaylists.SingleOrDefault(r => r.Platform == adapter.Platform && r.RemoteId == remote.Id);
            var row = existing ?? MusicCollectionService.NewNetworkPlaylist(library, adapter.Platform, remote.Id, remote.Name, remote.Cover, remote.Count);
            var next = ApplySubscriptionBaseline(row, adapter, remote) with
            {
                Present = true, Name = remote.Name, Cover = remote.Cover, SongCount = remote.Count,
                IntentAccountId = null, IntentPresent = null
            };
            if (existing is null) library = library with { NetworkPlaylists = [.. library.NetworkPlaylists, next] };
            else if (next != existing) ReplaceNetworkPlaylist(next with { Revision = checked(row.Revision + 1) });
        }
    }

    private void MergeOverwriteSubscriptions(MusicSyncAdapter adapter, SyncDirectory pull)
    {
        foreach (var row in library.NetworkPlaylists.Where(r => r.Platform == adapter.Platform))
        {
            var remote = pull.Subscriptions.SingleOrDefault(r => r.Id == row.RemoteId);
            var next = ApplySubscriptionBaseline(row, adapter, remote);
            if (row.Present == (remote is not null))
                next = next with { IntentAccountId = null, IntentPresent = null };
            if (next != row) ReplaceNetworkPlaylist(next with { Revision = checked(row.Revision + 1) });
        }
    }

    private async Task PushSubscriptions(MusicSyncAdapter adapter)
    {
        var pendingRefs = library.NetworkPlaylists
            .Where(r => r.Platform == adapter.Platform && r.IntentAccountId is not null)
            .ToArray();
        if (pendingRefs.Length == 0) return;

        var initialDirectory = pulls[adapter.Platform];
        var toResolve = new List<MusicNetworkPlaylistRecord>();
        foreach (var reference in pendingRefs)
        {
            if (reference.IntentAccountId != adapter.AccountId) continue;
            if (initialDirectory.Directory.Any(row => row.Owned && row.Id == reference.RemoteId)) continue;
            var actual = initialDirectory.Subscriptions.SingleOrDefault(s => s.Id == reference.RemoteId);
            bool desired = reference.IntentPresent == true;
            if (actual is null && desired && reference.SubAccountId == adapter.AccountId && reference.SubPresent != true)
                toResolve.Add(reference);
        }

        Dictionary<string, (SyncSubscription? Target, Exception? Error)>? resolvedTargets = null;
        if (toResolve.Count > 0)
        {
            var resolvedSlots = new (SyncSubscription? Target, Exception? Error)[toResolve.Count];
            using (var gate = new SemaphoreSlim(4, 4))
            {
                var tasks = new Task[toResolve.Count];
                for (int i = 0; i < toResolve.Count; i++)
                {
                    int index = i;
                    var reference = toResolve[index];
                    tasks[index] = ResolveSubscriptionTargetAsync(index, reference);
                }
                await Task.WhenAll(tasks).ConfigureAwait(false);

                async Task ResolveSubscriptionTargetAsync(int index, MusicNetworkPlaylistRecord reference)
                {
                    await gate.WaitAsync(token).ConfigureAwait(false);
                    try
                    {
                        var target = await adapter.SubscriptionTargetAsync(reference.RemoteId, reference.Name, reference.Cover, reference.SongCount).ConfigureAwait(false);
                        resolvedSlots[index] = (target, null);
                    }
                    catch (Exception error) when (!Fatal(error))
                    {
                        resolvedSlots[index] = (null, error);
                    }
                    finally
                    {
                        gate.Release();
                    }
                }
            }
            resolvedTargets = new Dictionary<string, (SyncSubscription? Target, Exception? Error)>(toResolve.Count, StringComparer.Ordinal);
            for (int i = 0; i < toResolve.Count; i++)
                resolvedTargets[toResolve[i].PlaylistId] = resolvedSlots[i];
        }

        foreach (var reference in pendingRefs)
        {
            try
            {
                MusicRules.Require(reference.IntentAccountId == adapter.AccountId, "ACCOUNT_REBIND_REQUIRED");
                var directory = pulls[adapter.Platform];
                MusicRules.Require(!directory.Directory.Any(row => row.Owned && row.Id == reference.RemoteId), "READ_ONLY");
                var actual = directory.Subscriptions.SingleOrDefault(s => s.Id == reference.RemoteId);
                bool desired = reference.IntentPresent == true;
                if ((actual is not null) == desired)
                {
                    ReplaceNetworkPlaylist(ApplySubscriptionBaseline(reference, adapter, actual) with
                    {
                        IntentAccountId = null, IntentPresent = null, Revision = checked(reference.Revision + 1)
                    });
                    await Save();
                    continue;
                }
                MusicRules.Require(reference.SubAccountId == adapter.AccountId &&
                    (reference.SubPresent == true) == (actual is not null), "REMOTE_CHANGED");
                SyncSubscription target;
                if (actual is not null)
                {
                    target = actual;
                }
                else if (resolvedTargets is not null && resolvedTargets.TryGetValue(reference.PlaylistId, out var preResolved))
                {
                    if (preResolved.Error is not null) ExceptionDispatchInfo.Throw(preResolved.Error);
                    target = preResolved.Target!;
                }
                else
                {
                    target = await adapter.SubscriptionTargetAsync(reference.RemoteId, reference.Name, reference.Cover, reference.SongCount);
                }
                MusicRules.Require(target.Id == reference.RemoteId, "IDENTITY_MISMATCH");
                await DispatchSubscription(adapter, target, desired);
            }
            catch (Exception error) when (!Fatal(error))
            {
                Issue(adapter.Platform, reference.PlaylistId, Error(error));
                if (state.Pending is not null) throw;
            }
        }
    }

    private async Task DispatchSubscription(MusicSyncAdapter adapter, SyncSubscription target, bool desired)
    {
        var directory = pulls[adapter.Platform];
        MusicRules.Require(!directory.Directory.Any(row => row.Owned && row.Id == target.Id), "READ_ONLY");
        var actual = directory.Subscriptions.SingleOrDefault(s => s.Id == target.Id);
        MusicRules.Require(desired ? actual is null : actual?.Locator == target.Locator, "REMOTE_CHANGED");
        var dispatch = await adapter.PrepareSubscriptionAsync(target, desired);
        MusicRules.Require(state.Pending is null, "PENDING_WRITE");
        string id = MusicCollectionService.NetworkPlaylistId(adapter.Platform, target.Id);
        state = state with
        {
            Pending = new MusicSyncPendingRecord(
                adapter.Platform, adapter.AccountId, id, target.Id, desired ? "subscribe" : "unsubscribe",
                actual is not null, desired, target.Name,
                target.Locator.ListId, target.Locator.CreatorId, target.Locator.CreatorListId,
                [], [], [], [], adapter.AccountScope, null, null, false, overwrite is not null)
        };
        Status("pushing");
        await Save();
        try { await dispatch(); }
        catch (MusicSyncWriteException error) when (error.Status is "notSent" or "rejected")
        { await SetPendingReceipt(null); throw; }
        catch (Exception error) when (!Fatal(error)) { Issue(adapter.Platform, id, Error(error)); }
        await RecoverSubscriptionPending(adapter);
    }

    private async Task RecoverSubscriptionPending(MusicSyncAdapter adapter)
    {
        var pending = state.Pending!;
        var directory = await ReadSubscriptions(adapter);
        if (pulls.TryGetValue(adapter.Platform, out var previous))
            pulls[adapter.Platform] = previous with { Directory = directory.Directory, Subscriptions = directory.Subscriptions };
        MusicRules.Require(!directory.Directory.Any(row => row.Owned && row.Id == pending.RemoteId), "READ_ONLY");
        var actual = directory.Subscriptions.SingleOrDefault(s => s.Id == pending.RemoteId);
        bool desired = pending.DesiredPresent == true;
        MusicRules.Require((actual is not null) == desired, "WRITE_UNCONFIRMED");
        var reference = library.NetworkPlaylists.SingleOrDefault(r => r.PlaylistId == pending.CollectionId);
        if (reference is not null)
        {
            bool pendingEdit = reference.Present != desired;
            var next = ApplySubscriptionBaseline(reference, adapter, actual) with
            {
                Revision = checked(reference.Revision + 1),
                IntentAccountId = pendingEdit ? adapter.AccountId : null,
                IntentPresent = pendingEdit ? reference.Present : null
            };
            ReplaceNetworkPlaylist(next);
        }
        await SettlePending(pending);
    }
}
