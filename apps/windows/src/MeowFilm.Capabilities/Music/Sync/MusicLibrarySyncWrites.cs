// SPDX-License-Identifier: GPL-3.0-only
using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities.Sync;

internal sealed partial class MusicLibrarySyncEngine
{
    private async Task Push(string cid, MusicSyncAdapter adapter)
    {
        var c = Collection(cid);
        var binding = c.Bindings.SingleOrDefault(b => b.Platform == adapter.Platform && b.AccountId == adapter.AccountId);
        SyncRemote? remote = null;
        if (binding is not null)
        {
            remote = pulls[adapter.Platform].Collections.SingleOrDefault(r => r.Id == binding.RemoteId);
            if (remote is null) { Issue(adapter.Platform, cid, "READ_ONLY"); return; }
            MusicRules.Require(binding.Baseline.SequenceEqual(remote.Keys), "REMOTE_CHANGED");
        }
        if (c.Deleted)
        {
            if (remote is not null)
            {
                MusicRules.Require(remote.Kind != "favorites", "FAVORITES_PROTECTED");
                await Perform(cid, adapter, remote, "delete", [], []);
            }
            return;
        }
        var (desired, sources) = await DesiredMembers(c, adapter, remote, binding?.Map, preserveUnresolved: true);
        bool rename = remote is { Kind: "playlist", SystemDefault: false } && !c.RenameConflict && c.Name != remote.Name;
        await PushTarget(adapter, new(cid, remote, c.Name, false, rename, desired, sources));
    }

    private async Task<(string[] Desired, Dictionary<string, MusicSongSourceRecord> Sources)> DesiredMembers(
        MusicCollectionRecord c, MusicSyncAdapter adapter, SyncRemote? remote, IReadOnlyDictionary<string, string>? map, bool preserveUnresolved = false)
    {
        var desired = new List<string>();
        var sources = new Dictionary<string, MusicSongSourceRecord>(StringComparer.Ordinal);
        var existing = (remote?.Members ?? []).GroupBy(m => map?.GetValueOrDefault(m.Key) ?? "")
            .ToDictionary(g => g.Key, g => g.Select(m => m.Id));
        var songs = await songService.ReadSongsAsync(c.Order, token);
        foreach (string id in c.Order)
        {
            if (existing.TryGetValue(id, out var occurrences)) { desired.AddRange(occurrences); continue; }
            var song = songs.GetValueOrDefault(id) ?? throw new MusicLibraryException("SONG_NOT_FOUND");
            var source = song.Sources.FirstOrDefault(s => adapter.NativeId(s) is not null && !IsSourceExcluded(id, adapter.Platform, s.SourceKey));
            if (source is null) continue;
            string native = adapter.NativeId(source)!;
            desired.Add(native);
            sources[native] = source;
        }
        // Normal merges never infer removal from an unavailable edition.
        if (remote is not null && preserveUnresolved)
        {
            var wanted = desired.ToHashSet();
            foreach (var member in remote.Members)
                if (!wanted.Contains(member.Id) && (map?.GetValueOrDefault(member.Key) is not { } id ||
                    !c.Intents.TryGetValue(id, out var intent) || intent.Present))
                    desired.Add(member.Id);
        }
        return (desired.ToArray(), sources);
    }

    private async Task PushTarget(MusicSyncAdapter adapter, CollectionTarget target)
    {
        string cid = target.CollectionId;
        var current = target.Remote;
        if (current is null)
        {
            MusicRules.Require(Collection(cid).Kind != "favorites", "FAVORITES_UNCONFIRMED");
            await Journal(cid, adapter, null, "create", [], [], pulls[adapter.Platform].Directory.Select(r => r.Id).ToArray());
            SyncCreation created;
            try { created = await adapter.CreateAsync(target.Name); }
            catch (MusicSyncWriteException error) when (error.Status is "notSent" or "rejected")
            { await SetPendingReceipt(null); throw; }
            catch (MusicSyncWriteException error) when (error.Status == "unknown")
            { throw new MusicLibraryException("CREATE_UNCONFIRMED"); }
            MusicRules.Require(!string.IsNullOrEmpty(created.Id), "CREATE_UNCONFIRMED");
            await SetPendingReceipt(state.Pending! with { AcknowledgedId = created.Id, AcknowledgedName = created.Name });
            current = (await RecoverPending())!;
            MusicRules.Require(current.Members.Count == 0, "REMOTE_CHANGED");
        }
        if (target.Rename) current = (await Perform(cid, adapter, current, "rename", [], []))!;
        var desired = target.Desired;
        foreach (var operation in new[] { "remove", "add" })
        {
            var values = (operation == "remove" ? current.Ids.Except(desired) : desired.Except(current.Ids)).ToArray();
            foreach (var chunk in values.Chunk(adapter.Platform == "wy" && current.Kind == "favorites" ? 1 : 100))
            {
                string[] next = operation == "remove" ? current.Ids.Where(id => !chunk.Contains(id)).ToArray() : [.. current.Ids, .. chunk];
                current = (await Perform(cid, adapter, current, operation, chunk, next, target.Sources))!;
            }
        }
        MusicRules.Require(current.Ids.Order(StringComparer.Ordinal).SequenceEqual(desired.Order(StringComparer.Ordinal)), "MEMBERS_UNCONFIRMED");
        if (adapter.Platform == "tx" || current.Ids.SequenceEqual(desired)) return;
        var map = Binding(cid, BindingKey(adapter.Platform, adapter.AccountId, current.Id)).Map;
        var actual = current.Keys.Select(k => map[k]).Distinct().ToArray();
        if (overwrite is not null || !actual.SequenceEqual(Collection(cid).Order.Where(actual.Contains)))
            await Perform(cid, adapter, current, "order", [], desired);
    }

    private async Task Journal(string cid, MusicSyncAdapter adapter, SyncRemote? remote, string operation,
        string[] ids, string[] desired, string[]? directory = null)
    {
        MusicRules.Require(state.Pending is null, "PENDING_WRITE");
        adapter.CheckWriteCapability(operation);
        state = state with
        {
            Pending = new MusicSyncPendingRecord(
                adapter.Platform, adapter.AccountId, cid, remote?.Id ?? "", operation,
                null, null, operation == "delete" ? remote!.Name : Collection(cid).Name, null, null, null,
                remote?.Ids ?? [], desired, ids, directory ?? [], adapter.AccountScope, null, null,
                remote?.SystemDefault == true, overwrite is not null)
        };
        Status("pushing");
        await Save();
    }

    private async Task<SyncRemote?> Perform(string cid, MusicSyncAdapter adapter, SyncRemote remote, string operation,
        string[] ids, string[] desired, IReadOnlyDictionary<string, MusicSongSourceRecord>? songs = null)
    {
        MusicRules.Require(remote.Writable && remote.Owner == adapter.AccountId, "READ_ONLY");
        await Journal(cid, adapter, remote, operation, ids, desired);
        try
        {
            if (operation == "delete") await adapter.DeleteAsync(remote);
            else if (operation == "rename") await adapter.RenameAsync(remote, Collection(cid).Name);
            else if (operation == "order") await adapter.OrderAsync(remote, desired);
            else await adapter.ChangeAsync(remote, operation == "add", ids, songs!);
        }
        catch (MusicSyncWriteException error) when (error.Status is "notSent" or "rejected")
        { await SetPendingReceipt(null); throw; }
        catch (Exception error) when (!Fatal(error))
        {
            // The durable fence, not a transport response, decides the outcome.
            MeowFilm.Core.Debug.DebugLog.Warn(MeowFilm.Core.Debug.DebugCategories.MusicLibrary, "sync",
                "sync_write_unknown", new { operation, code = Error(error) });
        }
        return await RecoverPending();
    }

    private async Task SetPendingReceipt(MusicSyncPendingRecord? pending)
    {
        state = await owner.SaveSyncLedgerAsync(snapshot.State.Revision, previous => previous with { Pending = pending });
        snapshot = snapshot with { State = state };
    }

    private async Task SettlePending(MusicSyncPendingRecord pending)
    {
        state = state with { Pending = null };
        if (pending.FromOverwrite && overwrite is null)
        {
            var row = state.Platforms[pending.Platform];
            SetPlatform(pending.Platform, row with
            {
                Favorites = row.Favorites && PendingKind(pending) != "favorites",
                Playlists = row.Playlists && PendingKind(pending) != "playlist",
                OverwriteFavoritesDigest = null, OverwritePlaylistsDigest = null
            });
            Status("blocked", "CONFIRMATION_EXPIRED");
        }
        await Save();
    }

    private async Task<SyncRemote?> RecoverPending()
    {
        var w = state.Pending!;
        string platform = w.Platform, cid = w.CollectionId, operation = w.Operation;
        MusicRules.Require(adapters.TryGetValue(platform, out var adapter) && adapter.AccountId == w.AccountId &&
            adapter.AccountScope == w.AccountScope, "PENDING_ACCOUNT_CHANGED");
        await Guard();
        if (operation is "subscribe" or "unsubscribe")
        {
            await RecoverSubscriptionPending(adapter);
            return null;
        }
        string? target = operation == "create" ? w.AcknowledgedId : w.RemoteId;
        MusicRules.Require(!string.IsNullOrEmpty(target), "CREATE_UNCONFIRMED");
        var data = await adapter.ReadCollectionAsync(target);
        Validate(data, adapter, target);
        var actual = data.Collections.SingleOrDefault();
        if (pulls.TryGetValue(platform, out var previous))
            pulls[platform] = previous with
            {
                Directory = data.Directory,
                Collections = [.. previous.Collections.Where(r => r.Id != target), .. data.Collections]
            };
        string key = BindingKey(platform, adapter.AccountId, target);
        if (operation == "create")
        {
            MusicRules.Require(actual is { Kind: "playlist", SystemDefault: false } && !w.Directory.Contains(target) &&
                !library.Collections.Any(c => c.Bindings.Any(b => BindingKey(b) == key)), "CREATE_UNCONFIRMED");
            var c = Collection(cid);
            ReplaceCollection(c with { Bindings = [.. c.Bindings, NewBinding(adapter, actual)] });
        }
        else if (operation == "delete")
        {
            MusicRules.Require(w.SystemDefault ? actual is { SystemDefault: true, Members.Count: 0 } :
                !data.Directory.Any(d => d.Id == target), "DELETE_UNCONFIRMED");
            var c = library.Collections.SingleOrDefault(c => c.CollectionId == cid);
            if (c is not null)
                ReplaceCollection(c with { Bindings = c.Bindings.Where(b => BindingKey(b) != key).ToArray() });
            if (w.SystemDefault && !Suppressed(platform, w.AccountId, target))
                library = library with { SuppressedRemoteCollections = [.. library.SuppressedRemoteCollections, new(platform, w.AccountId, target)] };
            await SettlePending(w);
            return null;
        }
        MusicRules.Require(actual is not null, "WRITE_UNCONFIRMED");
        if (operation == "rename")
        {
            MusicRules.Require(actual.Name == w.Name, "WRITE_UNCONFIRMED");
            MusicRules.Require(actual.Ids.SequenceEqual(w.Before), "REMOTE_CHANGED_DURING_WRITE");
        }
        else if (operation is "add" or "remove" or "order")
        {
            bool complete = operation == "order" ? actual.Ids.SequenceEqual(w.Desired) :
                actual.Ids.Order(StringComparer.Ordinal).SequenceEqual(w.Desired.Order(StringComparer.Ordinal));
            if (!complete)
            {
                // Commit only observed parts of the requested delta. Never consume unrelated changes.
                bool unexpected = w.Before.Except(actual.Ids).Any(id => operation != "remove" || !w.Ids.Contains(id)) ||
                    actual.Ids.Except(w.Before).Any(id => operation != "add" || !w.Ids.Contains(id));
                MusicRules.Require(!unexpected, "REMOTE_CHANGED_DURING_WRITE");
                if (operation != "order")
                {
                    await UpdateBaseline(cid, key, actual);
                    Acknowledge();
                    await Save();
                }
                throw new MusicLibraryException("WRITE_UNCONFIRMED");
            }
        }
        await UpdateBaseline(cid, key, actual);
        Acknowledge();
        await SettlePending(w);
        return actual;
    }

    private async Task UpdateBaseline(string cid, string key, SyncRemote remote)
    {
        await AdoptMembers(remote.Members);
        var b = Binding(cid, key);
        var map = new Dictionary<string, string>(b.Map, StringComparer.Ordinal);
        foreach (var m in remote.Members) map[m.Key] = await MergeMember(m);
        ReplaceBinding(cid, key, b with { Map = map, Baseline = remote.Keys, Writable = remote.Writable, Name = remote.Name, SystemDefault = remote.SystemDefault });
    }
}
