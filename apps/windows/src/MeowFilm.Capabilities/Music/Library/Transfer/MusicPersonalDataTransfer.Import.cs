using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

internal sealed partial class MusicPersonalDataTransfer
{
    private Task<SettingsTransferReceipt> ImportSectionsAsync(JsonElement block, CancellationToken ct)
    {
        var receipt = new SettingsTransferReceipt();
        if (block.ValueKind is JsonValueKind.Null or JsonValueKind.Undefined)
            return Task.FromResult(receipt);
        if (block.ValueKind != JsonValueKind.Object)
        {
            receipt.Add(new SettingsTransferGroupResult("personalData", "music").AddUnadopted("INVALID_SECTION"));
            return Task.FromResult(receipt);
        }

        // Keep the import transaction-scoped: context IDs and all dependent records are
        // created together so no partially adopted references can be observed.
        return ImportCoreAsync(block, ct);
    }

    private async Task<SettingsTransferReceipt> ImportCoreAsync(JsonElement block, CancellationToken ct)
    {
        var receipt = new SettingsTransferReceipt();
        var groups = new Dictionary<string, SettingsTransferGroupResult>(StringComparer.Ordinal);
        SettingsTransferGroupResult Group(string key)
        {
            if (!groups.TryGetValue(key, out var value))
                groups[key] = value = new SettingsTransferGroupResult("personalData", "music." + key);
            return value;
        }

        // The data format is intentionally handled as independently optional sections.
        // Malformed section kinds are reported without changing their existing rows.
        foreach (string key in new[] { "songs", "playContexts", "collections", "networkPlaylists", "queue", "historyDays", "historyPlaylists" })
        {
            if (!block.TryGetProperty(key, out var value) || value.ValueKind == JsonValueKind.Null) continue;
            bool objectExpected = key is "songs" or "playContexts" or "queue";
            bool arrayExpected = !objectExpected;
            if ((objectExpected && value.ValueKind != JsonValueKind.Object) ||
                (arrayExpected && value.ValueKind != JsonValueKind.Array))
                Group(key).AddUnadopted("INVALID_SECTION");
        }

        var outboxIds = new Dictionary<string, string>(StringComparer.Ordinal);
        Action rollbackSongs = static () => { };
        try
        {
        await database.WriteAsync(db =>
        {
            var songIds = new Dictionary<string, string>(StringComparer.Ordinal);
            var contextMap = new Dictionary<string, MusicPlayContextRecord>(StringComparer.Ordinal);
            if (block.TryGetProperty("songs", out var songSection) && songSection.ValueKind == JsonValueKind.Object)
            {
                var pendingSongs = new List<(string Reference, MusicSongRecord Song)>();
                foreach (var item in songSection.EnumerateObject())
                {
                    var node = item.Value;
                    if (node.ValueKind != JsonValueKind.Object || !node.TryGetProperty("sources", out var sourceArray) || sourceArray.ValueKind != JsonValueKind.Array)
                    { Group("songs").AddUnadopted("INVALID_SONG"); continue; }
                    var sourceRecords = new List<MusicSongSourceRecord>();
                    foreach (var sourceNode in sourceArray.EnumerateArray())
                    {
                        if (sourceNode.ValueKind != JsonValueKind.Object) continue;
                        string platform = Text(sourceNode, "platform") ?? "";
                        string info = Text(sourceNode, "infoSource") ?? platform;
                        string? songMid = Text(sourceNode, "songmid"), mid = Text(sourceNode, "mid"), nativeId = Text(sourceNode, "nativeId"), hash = Text(sourceNode, "hash");
                        string sourceKey = Text(sourceNode, "sourceKey") ?? (info + ":" + (songMid ?? mid ?? nativeId ?? hash ?? ""));
                        StorageValue? extras = sourceNode.TryGetProperty("extras", out var extraValue)
                            ? StorageValueJson.FromJsonElement(extraValue) : null;
                        sourceRecords.Add(new(sourceKey, platform, info, songMid, mid, nativeId, hash, Text(sourceNode, "name"), Text(sourceNode, "singer"), Text(sourceNode, "albumName"), PositiveNumber(sourceNode, "duration"), Text(sourceNode, "img"), Bool(sourceNode, "qualityKnown"), Strings(sourceNode, "artists"), extras));
                    }
                    if (sourceRecords.Count == 0) { Group("songs").AddUnadopted("NO_ONLINE_SOURCES"); continue; }
                    var record = new MusicSongRecord(Guid.NewGuid().ToString("D"), Text(node, "title") ?? "", Text(node, "artist") ?? "", Text(node, "album") ?? "", PositiveNumber(node, "duration"), PositiveNumber(node, "baselineDuration"), Text(node, "coverUrl") ?? "", null, Text(node, "artworkSourceKey"), Text(node, "artworkSourceImage"), Strings(node, "artists"), sourceRecords.ToArray());
                    pendingSongs.Add((item.Name, record));
                }
                if (pendingSongs.Count > 0)
                {
                    var adopted = songs.AdoptInTransaction(db, pendingSongs.Select(x => x.Song).ToArray(), authoritative: true, durable: true);
                    rollbackSongs = adopted.Rollback;
                    for (int i = 0; i < pendingSongs.Count; i++)
                    {
                        songIds[pendingSongs[i].Reference] = adopted.Songs[i].SongId;
                        Group("songs").Applied++;
                    }
                }
            }
            if (block.TryGetProperty("playContexts", out var contexts) && contexts.ValueKind == JsonValueKind.Object)
            {
                foreach (var item in contexts.EnumerateObject())
                {
                    var x = item.Value;
                    if (x.ValueKind != JsonValueKind.Object) { Group("playContexts").AddUnadopted("INVALID_CONTEXT"); continue; }
                    var extra = x.TryGetProperty("windowsExtras", out var e) && e.ValueKind == JsonValueKind.Object ? e : default;
                    var c = new MusicPlayContextRecord(Text(extra, "playlistId"), Text(x, "sourceTitle"), Text(x, "playlist"), Text(x, "sourceType"), Text(x, "sourceId"), Text(extra, "sourcePlatform"), Text(x, "searchKeyword"), Text(x, "dailyBranch"), Text(extra, "heartbeatPlaylistId"), Text(extra, "heartbeatAccountId"));
                    MusicPlayContextStore.Ensure(db, c);
                    contextMap[item.Name] = c;
                    Group("playContexts").Applied++;
                }
            }
            ImportCollections(db, block, songIds, Group, outboxIds);
            ImportNetworkPlaylists(db, block, Group);
            ImportPlaybackSections(block, db, songIds, contextMap, Group);
            MusicPlayContextStore.PruneOrphans(db);
            MusicSongService.PruneUnreferencedSongs(db);
            return true;
        }, ct, commit: commit => commit()).ConfigureAwait(false);
        }
        catch
        {
            rollbackSongs();
            throw;
        }

        foreach (string cid in outboxIds.Keys)
            SyncOutboxHelper.NotifyCommitted("music_collection", cid);
        foreach (var group in groups.Values) receipt.Add(group);
        return receipt;
    }


    private static void ImportCollections(DatabaseSession db, JsonElement block,
        IReadOnlyDictionary<string, string> songIds, Func<string, SettingsTransferGroupResult> group,
        IDictionary<string, string> outboxIds)
    {
        if (!block.TryGetProperty("collections", out var section) || section.ValueKind != JsonValueKind.Array) return;
        db.Execute("INSERT OR IGNORE INTO music_library_state(scope) VALUES($scope)", ("$scope", Scope));
        var previous = MusicCollectionsStore.ReadRecord(db, Scope);
        bool syncEnabled = db.Scalar<long?>("SELECT enabled FROM sync_profile WHERE singleton=1") == 1;
        var current = previous?.Collections.ToList() ?? [];
        if (section.GetArrayLength() == 0)
        {
            var favorites = current.FirstOrDefault(c => c.CollectionId == "favorites") ??
                new MusicCollectionRecord("favorites", "我的收藏", "favorites", 0, false, false, false, [], [], new Dictionary<string, MusicCollectionIntentRecord>(StringComparer.Ordinal));
            if (syncEnabled)
            {
                foreach (var collection in current)
                    if (collection.CollectionId != "favorites") outboxIds[collection.CollectionId] = "delete";
                outboxIds["favorites"] = "upsert";
            }
            current = [favorites with { Order = [], Revision = checked(favorites.Revision + 1) }];
            group("collections").ExplicitlyCleared = true;
            group("collections").Removed += Math.Max(1, previous?.Collections.Count(c => c.CollectionId != "favorites") ?? 0);
        }
        else
        {
            foreach (var item in section.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object || Text(item, "collectionId") is not { Length: > 0 } id)
                { group("collections").AddUnadopted("INVALID_COLLECTION"); continue; }
                var old = current.FirstOrDefault(c => c.CollectionId == id);
                var importedRefs = Strings(item, "songRefs");
                var order = (old?.Order ?? []).ToList();
                foreach (string reference in importedRefs)
                    if (songIds.TryGetValue(reference, out string? songId) && !order.Contains(songId, StringComparer.Ordinal)) order.Add(songId);
                var bindings = new List<MusicCollectionBindingRecord>();
                if (item.TryGetProperty("bindings", out var bindingArray) && bindingArray.ValueKind == JsonValueKind.Array)
                    foreach (var binding in bindingArray.EnumerateArray())
                        if (binding.ValueKind == JsonValueKind.Object && Text(binding, "platform") is { Length: > 0 } platform && Text(binding, "accountId") is { Length: > 0 } account && Text(binding, "remoteId") is { Length: > 0 } remote)
                            bindings.Add(new(platform, account, remote, Bool(binding, "writable") ?? false, Text(binding, "name") ?? "", [], new Dictionary<string, string>(StringComparer.Ordinal), Bool(binding, "systemDefault") ?? false));
                var merged = old is null
                    ? new MusicCollectionRecord(id, Text(item, "name") ?? "", Text(item, "kind") ?? "playlist", 1, Bool(item, "manualOrder") ?? false, false, Bool(item, "locallyCreated") ?? true, order.ToArray(), bindings.ToArray(), new Dictionary<string, MusicCollectionIntentRecord>(StringComparer.Ordinal), Bool(item, "renameConflict") ?? false)
                    : old with { Name = Text(item, "name") ?? old.Name, Kind = Text(item, "kind") ?? old.Kind, Revision = checked(old.Revision + 1), ManualOrder = Bool(item, "manualOrder") ?? old.ManualOrder, LocallyCreated = Bool(item, "locallyCreated") ?? old.LocallyCreated, Order = order.ToArray(), Bindings = bindings.ToArray(), RenameConflict = Bool(item, "renameConflict") ?? old.RenameConflict };
                current.RemoveAll(c => c.CollectionId == id);
                current.Add(merged);
                group("collections").Applied++;
                if (syncEnabled) outboxIds[id] = "upsert";
            }
        }
        var state = previous ?? new MusicLibraryAreaRecord(0, "", 0, 1, new Dictionary<string, string>(StringComparer.Ordinal), [], [], []);
        var next = state with { StateRevision = checked(state.StateRevision + 1), LibraryRevision = checked(state.LibraryRevision + 1), Collections = current.ToArray() };
        using (SyncOutboxHelper.BeginApplyingRemote())
            MusicCollectionsStore.Save(db, Scope, previous, next);
        foreach (var (cid, op) in outboxIds)
            SyncOutboxHelper.EnqueueInTransaction(db, "music_collection", cid, op, availableAtMs: 0);
    }

    private static void ImportNetworkPlaylists(DatabaseSession db, JsonElement block,
        Func<string, SettingsTransferGroupResult> group)
    {
        if (!block.TryGetProperty("networkPlaylists", out var section) || section.ValueKind != JsonValueKind.Array) return;
        db.Execute("INSERT OR IGNORE INTO music_library_state(scope) VALUES($scope)", ("$scope", Scope));
        if (section.GetArrayLength() == 0)
        {
            db.Execute("UPDATE windows_music_network_playlists SET present=0 WHERE scope=$scope", ("$scope", Scope));
            group("networkPlaylists").ExplicitlyCleared = true;
            return;
        }
        int position = 0;
        foreach (var item in section.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object || Text(item, "platform") is not { Length: > 0 } platform || Text(item, "remoteId") is not { Length: > 0 } remote)
            { group("networkPlaylists").AddUnadopted("INVALID_NETWORK_PLAYLIST"); continue; }
            string id = MusicCollectionService.NetworkPlaylistId(platform, remote);
            db.Execute("""
                INSERT INTO windows_music_network_playlists(scope,playlist_id,position,platform,remote_id,name,cover,song_count,revision,present,sub_account_id,sub_present,sub_list_id,sub_creator_id,sub_creator_list_id,intent_account_id,intent_present)
                VALUES($scope,$id,$position,$platform,$remote,$name,$cover,$count,1,1,NULL,NULL,NULL,NULL,NULL,NULL,NULL)
                ON CONFLICT(scope,playlist_id) DO UPDATE SET position=excluded.position,platform=excluded.platform,remote_id=excluded.remote_id,name=excluded.name,cover=excluded.cover,song_count=excluded.song_count,revision=windows_music_network_playlists.revision+1,present=1,sub_account_id=NULL,sub_present=NULL,sub_list_id=NULL,sub_creator_id=NULL,sub_creator_list_id=NULL,intent_account_id=NULL,intent_present=NULL
                """, ("$scope", Scope), ("$id", id), ("$position", position++), ("$platform", platform), ("$remote", remote), ("$name", Text(item, "name") ?? ""), ("$cover", Text(item, "artwork") ?? ""), ("$count", Integer(item, "songCount") ?? 0));
            group("networkPlaylists").Applied++;
        }
    }

    private static string? Text(JsonElement value, string name) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var item) && item.ValueKind == JsonValueKind.String ? item.GetString() : null;
    private static double? Number(JsonElement value, string name) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var item) && item.ValueKind == JsonValueKind.Number ? item.GetDouble() : null;
    private static double? PositiveNumber(JsonElement value, string name)
    {
        double? number = Number(value, name);
        return number is > 0 ? number : null;
    }
    private static long? Integer(JsonElement value, string name) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var item) && item.ValueKind == JsonValueKind.Number && item.TryGetInt64(out long number) ? number : null;
    private static bool? Bool(JsonElement value, string name) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var item) && item.ValueKind is JsonValueKind.True or JsonValueKind.False ? item.GetBoolean() : null;
    private static string[] Strings(JsonElement value, string name) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var item) && item.ValueKind == JsonValueKind.Array ? item.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!).ToArray() : [];
}
