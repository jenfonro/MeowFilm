using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed partial class MusicCollectionService
{
    public Task<bool> IsFavoritesEmptyAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(db => db.Scalar<long?>("SELECT 1 FROM music_collection_songs WHERE scope=$scope AND collection_id='favorites' LIMIT 1", ("$scope", scope)) is null, cancellationToken);

    public Task<bool> IsLocalLibraryEmptyAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(db => db.Scalar<long?>("""
            SELECT 1 WHERE EXISTS (SELECT 1 FROM music_collection_songs WHERE scope=$scope AND collection_id='favorites')
               OR EXISTS (SELECT 1 FROM music_collections WHERE scope=$scope AND kind='playlist' AND deleted=0)
               OR EXISTS (SELECT 1 FROM windows_music_network_playlists WHERE scope=$scope AND present=1)
            """, ("$scope", scope)) is null, cancellationToken);
    public Task<HashSet<string>> ReadFavoriteIndexAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(db =>
        {
            var index = db.Query("""
                SELECT song_id FROM music_collection_songs
                WHERE scope=$scope AND collection_id='favorites'
                """, row => row.GetString(0), ("$scope", scope)).ToHashSet(StringComparer.Ordinal);
            foreach (string sourceKey in db.Query("""
                SELECT DISTINCT s.source_key FROM music_song_sources s
                INNER JOIN music_collection_songs c ON c.song_id=s.song_id
                WHERE c.scope=$scope AND c.collection_id='favorites'
                """, row => row.GetString(0), ("$scope", scope)))
                index.Add(sourceKey);
            return index;
        }, cancellationToken);

    private static TOut[] SlicePage<TIn, TOut>(IReadOnlyList<TIn> values, long offset, int limit, Func<TIn, TOut> project)
    {
        MusicRules.Require(offset is >= 0 and <= MusicRules.MaxInteger && limit is >= 1 and <= 100);
        if (offset >= values.Count) return [];
        int start = (int)offset;
        int end = Math.Min(values.Count, start + limit);
        var page = new TOut[end - start];
        for (int i = start; i < end; i++) page[i - start] = project(values[i]);
        return page;
    }

    public Task<MusicCollectionsPage> ListCollectionsAsync(long offset = 0, int limit = 50, CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            var library = LibraryState(doc);
            var visibleCollections = library.Collections.Where(c => !c.Deleted).ToArray();
            var visibleNetwork = library.NetworkPlaylists.Where(r => r.Present).ToArray();
            MusicRules.Require(offset is >= 0 and <= MusicRules.MaxInteger && limit is >= 1 and <= 100);
            int total = visibleCollections.Length + visibleNetwork.Length;
            int start = (int)Math.Min(total, offset);
            int end = (int)Math.Min(total, offset + limit);
            var items = new MusicCollectionSummaryRecord[Math.Max(0, end - start)];
            for (int i = start; i < end; i++)
            {
                items[i - start] = i < visibleCollections.Length
                    ? MusicCollectionSummaryRecord.FromCollection(visibleCollections[i])
                    : MusicCollectionSummaryRecord.FromNetworkPlaylist(visibleNetwork[i - visibleCollections.Length]);
            }
            return new MusicCollectionsPage(items, total, offset, limit, library.LibraryRevision);
        }, cancellationToken);

    private MusicCollectionRecord ReadSingleCollection(DatabaseSession doc, string id)
    {
        var c = MusicCollectionsStore.ReadCollection(doc, scope, id);
        if (c is null && id == "favorites" && !MusicCollectionsStore.HasLibraryState(doc, scope))
            return FreshCollection("favorites", "我的收藏", "favorites");
        if (c is null || c.Deleted)
            throw new MusicLibraryException("COLLECTION_NOT_FOUND");
        return c;
    }

    private MusicCollectionRecord AtSingleCollectionRevision(DatabaseSession doc, string id, long? ifRevision)
    {
        MusicRules.Require(MusicRules.IsValidId(id));
        MusicRules.Require(!MusicCollectionsStore.IsNetworkPlaylist(doc, scope, id), "READ_ONLY");
        var c = ReadSingleCollection(doc, id);
        if (ifRevision is { } expected)
            MusicRules.Require(c.Revision == expected, "REVISION_CONFLICT");
        return c;
    }

    public Task<MusicCollectionDetail> GetCollectionDetailAsync(string id, long offset = 0, int limit = 50, CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            MusicRules.Require(MusicRules.IsValidId(id));
            MusicRules.Require(!MusicCollectionsStore.IsNetworkPlaylist(doc, scope, id), "READ_ONLY");
            var c = ReadSingleCollection(doc, id);
            var pageIds = c.Order.Skip((int)Math.Min(offset, c.Order.Length)).Take(limit).ToArray();
            var batch = MusicSongStore.LoadSongsBatch(doc, pageIds);
            if (batch.Count != pageIds.Length) throw new MusicLibraryException("CORRUPT_LIBRARY");
            var songs = pageIds.Select(songId => MusicSongService.Project(doc, batch[songId])).ToArray();
            return new MusicCollectionDetail(
                MusicCollectionSummaryRecord.FromCollection(c),
                songs,
                c.Order.Length,
                offset,
                limit);
        }, cancellationToken);

    public Task<MusicCollectionMembership> GetCollectionMembershipAsync(string id, MusicSongRecord song, CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            MusicRules.Require(MusicRules.IsValidId(id));
            var deleted = MusicCollectionsStore.TryReadCollectionDeleted(doc, scope, id);
            if (deleted is null)
            {
                if (id == "favorites" && !MusicCollectionsStore.HasLibraryState(doc, scope))
                    return new MusicCollectionMembership(false, null, 0);
                throw new MusicLibraryException("COLLECTION_NOT_FOUND");
            }
            if (deleted.Value)
                throw new MusicLibraryException("COLLECTION_NOT_FOUND");
            return MusicCollectionsStore.GetCollectionMembership(doc, scope, id, song.SongId, song.Sources.Select(s => s.SourceKey).ToArray());
        }, cancellationToken);

    public Task<MusicLibrarySearchPage> SearchLibraryAsync(string query, long offset = 0, int limit = 50, CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            MusicRules.Require(MusicRules.IsValidId(query, null));
            string lowered = query.ToLowerInvariant();
            var library = LibraryState(doc);
            var matches = library.Collections.Where(c => !c.Deleted)
                .SelectMany(c => c.Order)
                .Distinct(StringComparer.Ordinal)
                .Select(songId => SongReference(doc, songId))
                .Where(s =>
                    s.Title.Contains(lowered, StringComparison.OrdinalIgnoreCase) ||
                    s.Artist.Contains(lowered, StringComparison.OrdinalIgnoreCase) ||
                    s.Album.Contains(lowered, StringComparison.OrdinalIgnoreCase))
                .ToArray();
            var page = SlicePage(matches, offset, limit, static s => s);
            return new MusicLibrarySearchPage(page, matches.Length, offset, limit, library.LibraryRevision);
        }, cancellationToken);

    public Task<MusicCollectionSummaryRecord> CreatePlaylistAsync(string name, IReadOnlyList<MusicSongRecord>? songs = null, CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            MusicRules.Require(MusicRules.IsValidId(name, null));
            var library = LibraryState(doc);
            var collections = library.Collections.ToList();
            long nextId = library.NextId;
            MusicRules.Require(nextId < MusicRules.MaxInteger, "LIMIT");
            string newId = "playlist:" + Guid.NewGuid().ToString("D");
            nextId++;
            var order = songs is { Count: > 0 }
                ? AdoptSongs(doc, songs).Select(s => s.SongId).Distinct(StringComparer.Ordinal).ToArray()
                : [];
            var intents = new Dictionary<string, MusicCollectionIntentRecord>(order.Length, StringComparer.Ordinal);
            foreach (string songId in order)
                intents[songId] = new MusicCollectionIntentRecord(true, true, "local", []);
            var created = new MusicCollectionRecord(newId, name, "playlist", 1, true, false, true, order, [], intents);
            collections.Add(created);
            long nextLibRev = checked(library.LibraryRevision + 1);
            SaveLibrary(doc, library, library with
            {
                StateRevision = nextLibRev,
                LibraryRevision = nextLibRev,
                NextId = nextId,
                Collections = collections.ToArray()
            });
            return (MusicCollectionSummaryRecord.FromCollection(created), true);
        }, cancellationToken);

    public Task<bool> RemoveCollectionAsync(string id, long ifRevision, CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            var c = AtSingleCollectionRevision(doc, id, ifRevision);
            MusicRules.Require(c.Kind != "favorites", "FAVORITES_PROTECTED");
            var updated = c with { Deleted = true, Revision = checked(c.Revision + 1) };
            MusicCollectionsStore.UpdateCollectionMeta(doc, scope, c, updated);
            return (true, true);
        }, cancellationToken);

    public Task<MusicCollectionSummaryRecord> EditCollectionAsync(string id, long ifRevision, string? name = null,
        IReadOnlyList<MusicSongRecord>? songs = null, string[]? order = null, CancellationToken cancellationToken = default) =>
        MutateCollectionAsync(id, ifRevision, (doc, c) =>
        {
            MusicRules.Require(name is not null || songs is not null || order is not null);
            string nextName = c.Name;
            string[] next = c.Order;
            if (songs is not null)
                next = AdoptSongs(doc, songs).Select(s => s.SongId).Distinct(StringComparer.Ordinal).ToArray();
            if (order is not null)
            {
                MusicRules.Require(order.Length == next.Length &&
                    order.Distinct(StringComparer.Ordinal).Count() == next.Length &&
                    order.All(next.Contains), "INVALID_ORDER");
                next = order.ToArray();
            }
            if (name is not null)
            {
                MusicRules.Require(c.Kind != "favorites", "INVALID_NAME");
                MusicRules.Require(MusicRules.IsValidId(name, null));
                nextName = name;
            }
            return (nextName, next, true);
        }, cancellationToken);

    public Task<MusicCollectionSummaryRecord> AddSongsToCollectionAsync(string id, long? ifRevision, IReadOnlyList<MusicSongRecord> songs,
        CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            MusicRules.Require(songs is not null && songs.Count > 0, "INVALID_REQUEST");
            var c = AtSingleCollectionRevision(doc, id, ifRevision);
            var existingSet = new HashSet<string>(c.Order, StringComparer.Ordinal);
            var appended = AdoptSongs(doc, songs).Select(s => s.SongId).Where(existingSet.Add).ToArray();
            string[] nextOrder = appended.Length == 0 ? c.Order : [.. c.Order, .. appended];
            IReadOnlyDictionary<string, MusicCollectionIntentRecord> intents = c.Intents;
            if (appended.Length > 0)
            {
                var mutableIntents = new Dictionary<string, MusicCollectionIntentRecord>(c.Intents, StringComparer.Ordinal);
                foreach (string songId in appended)
                    mutableIntents[songId] = new MusicCollectionIntentRecord(true, true, "local", []);
                intents = mutableIntents;
            }
            var updated = c with
            {
                Order = nextOrder,
                ManualOrder = true,
                Revision = checked(c.Revision + 1),
                Intents = intents
            };
            MusicCollectionsStore.AppendSongs(doc, scope, c, updated, appended);
            return (MusicCollectionSummaryRecord.FromCollection(updated), true);
        }, cancellationToken);

    public Task<MusicCollectionSummaryRecord> RemoveSongFromCollectionAsync(string id, long ifRevision, string songId,
        CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            MusicRules.Require(MusicRules.IsValidId(songId));
            var c = AtSingleCollectionRevision(doc, id, ifRevision);
            int index = Array.IndexOf(c.Order, songId);
            MusicRules.Require(index >= 0, "SONG_NOT_FOUND");
            var nextOrder = new string[c.Order.Length - 1];
            if (index > 0) Array.Copy(c.Order, 0, nextOrder, 0, index);
            if (index < nextOrder.Length) Array.Copy(c.Order, index + 1, nextOrder, index, nextOrder.Length - index);
            var mutableIntents = new Dictionary<string, MusicCollectionIntentRecord>(c.Intents, StringComparer.Ordinal);
            if (c.Bindings.All(b => !b.Writable)) mutableIntents.Remove(songId);
            else mutableIntents[songId] = new MusicCollectionIntentRecord(false, true, "local", []);
            var updated = c with
            {
                Order = nextOrder,
                ManualOrder = true,
                Revision = checked(c.Revision + 1),
                Intents = mutableIntents
            };
            MusicCollectionsStore.RemoveSong(doc, scope, c, updated, index);
            return (MusicCollectionSummaryRecord.FromCollection(updated), true);
        }, cancellationToken);

    public Task<MusicCollectionSummaryRecord> ReorderSongInCollectionAsync(string id, long ifRevision, string songId, string targetId,
        bool after, CancellationToken cancellationToken = default) =>
        MutateCollectionAsync(id, ifRevision, (_, c) =>
        {
            MusicRules.Require(MusicRules.IsValidId(songId) && MusicRules.IsValidId(targetId));
            MusicRules.Require(songId != targetId, "INVALID_ORDER");
            var list = c.Order.ToList();
            int sourceIndex = list.IndexOf(songId);
            int targetIndex = list.IndexOf(targetId);
            MusicRules.Require(sourceIndex >= 0 && targetIndex >= 0, "SONG_NOT_FOUND");
            list.RemoveAt(sourceIndex);
            targetIndex = list.IndexOf(targetId);
            list.Insert(targetIndex + (after ? 1 : 0), songId);
            return (c.Name, list.ToArray(), false);
        }, cancellationToken, new MusicSyncTriggerScope.OrderOnly(id));

    private Task<MusicCollectionSummaryRecord> MutateCollectionAsync(
        string id,
        long? ifRevision,
        Func<DatabaseSession, MusicCollectionRecord, (string Name, string[] Order, bool UpdateIntents)> transform,
        CancellationToken cancellationToken, MusicSyncTriggerScope? trigger = null) =>
        WriteAsync(doc =>
        {
            var c = AtSingleCollectionRevision(doc, id, ifRevision);
            var (nextName, nextOrder, updateIntents) = transform(doc, c);
            IReadOnlyDictionary<string, MusicCollectionIntentRecord> intents = c.Intents;
            if (updateIntents)
            {
                var beforeSet = new HashSet<string>(c.Order, StringComparer.Ordinal);
                var nextSet = new HashSet<string>(nextOrder, StringComparer.Ordinal);
                var mutableIntents = new Dictionary<string, MusicCollectionIntentRecord>(c.Intents, StringComparer.Ordinal);
                bool unbound = c.Bindings.All(b => !b.Writable);
                foreach (string songId in beforeSet)
                {
                    if (!nextSet.Contains(songId))
                    {
                        if (unbound) mutableIntents.Remove(songId);
                        else mutableIntents[songId] = new MusicCollectionIntentRecord(false, true, "local", []);
                    }
                }
                foreach (string songId in nextSet)
                {
                    if (!beforeSet.Contains(songId))
                        mutableIntents[songId] = new MusicCollectionIntentRecord(true, true, "local", []);
                }
                intents = mutableIntents;
            }
            var updated = c with
            {
                Name = nextName,
                RenameConflict = nextName == c.Name && c.RenameConflict,
                Order = nextOrder,
                ManualOrder = true,
                Revision = checked(c.Revision + 1),
                Intents = intents
            };
            MusicCollectionsStore.UpdateCollectionMeta(doc, scope, c, updated);
            return (MusicCollectionSummaryRecord.FromCollection(updated), true);
        }, cancellationToken, trigger);

    /// <summary>Projects a single collection with inline song metadata inside an active SQLite session (for G6-fix2 outbox claim).</summary>
    public static System.Text.Json.JsonElement? ProjectCollectionInSession(DatabaseSession db, string collectionId)
    {
        var col = MusicCollectionsStore.ReadCollection(db, scope, collectionId);
        if (col is null || col.Deleted) return null;
        var songs = MusicSongStore.LoadSongsBatch(db, col.Order);
        var encoded = MusicSyncCodec.EncodeCollection(col, songs);
        return System.Text.Json.JsonSerializer.SerializeToElement(encoded);
    }

    /// <summary>Exports all active collections with inline song metadata for initial use_local upload.</summary>
    public Task<IReadOnlyList<(string CollectionId, System.Text.Json.JsonElement Payload)>> ExportAllForSyncAsync(CancellationToken token = default) =>
        ReadAsync<IReadOnlyList<(string CollectionId, System.Text.Json.JsonElement Payload)>>(db =>
        {
            var library = LibraryState(db);
            var result = new List<(string, System.Text.Json.JsonElement)>();
            foreach (var col in library.Collections)
            {
                if (col.Deleted) continue;
                var songs = MusicSongStore.LoadSongsBatch(db, col.Order);
                var encoded = MusicSyncCodec.EncodeCollection(col, songs);
                result.Add((col.CollectionId, System.Text.Json.JsonSerializer.SerializeToElement(encoded)));
            }
            return result;
        }, token);

    /// <summary>Applies a remote collection payload under isApplyingRemote guard: adopts inline songs first via MusicSongService and rebinds matching source exclusions.</summary>
    public Task ApplyRemoteCollectionAsync(string collectionId, System.Text.Json.JsonElement? payload, bool deleted, long afterSeq = 0, bool forceOverwrite = false, CancellationToken token = default) =>
        WriteAsync<bool>(db =>
        {
            if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "music_collection", collectionId, afterSeq))
                return (false, false);

            var library = LibraryState(db);
            var collections = library.Collections.ToList();
            int existingIdx = collections.FindIndex(c => c.CollectionId == collectionId);

            if (deleted || payload is not { ValueKind: System.Text.Json.JsonValueKind.Object } obj)
            {
                if (collectionId == "favorites")
                {
                    if (existingIdx < 0) return (false, false);
                    var fav = collections[existingIdx];
                    if (fav.Order.Length == 0) return (false, false);
                    collections[existingIdx] = fav with { Order = [], Revision = checked(fav.Revision + 1) };
                }
                else
                {
                    if (existingIdx < 0 || collections[existingIdx].Deleted) return (false, false);
                    collections[existingIdx] = collections[existingIdx] with { Deleted = true, Revision = checked(collections[existingIdx].Revision + 1) };
                }
                long nextRev = checked(library.LibraryRevision + 1);
                SaveLibrary(db, library, library with { StateRevision = nextRev, LibraryRevision = nextRev, Collections = collections.ToArray() });
                return (true, true);
            }

            // Section 3 #1: strictly validate tracks array before replacing music_collection_songs.
            if (!obj.TryGetProperty("tracks", out var tracksArr) || tracksArr.ValueKind != System.Text.Json.JsonValueKind.Array)
                return (false, false);

            string kind = collectionId == "favorites"
                ? "favorites"
                : (obj.TryGetProperty("kind", out var kp) && kp.ValueKind == System.Text.Json.JsonValueKind.String ? kp.GetString()! : "playlist");
            string name = obj.TryGetProperty("name", out var np) && np.ValueKind == System.Text.Json.JsonValueKind.String
                ? np.GetString()! : (kind == "favorites" ? "我的收藏" : "歌单");
            bool manualOrder = obj.TryGetProperty("manualOrder", out var mo) && mo.ValueKind == System.Text.Json.JsonValueKind.True;
            bool locallyCreated = obj.TryGetProperty("locallyCreated", out var lc) && lc.ValueKind == System.Text.Json.JsonValueKind.True;
            bool renameConflict = obj.TryGetProperty("renameConflict", out var rc) && rc.ValueKind == System.Text.Json.JsonValueKind.True;

            // G7 + #20: adopt inline songs into local durable song_ids before writing music_collection_songs,
            // and rebind any music_source_exclusions whose source_key matches the newly adopted songs!
            var incomingSongs = new List<MusicSongRecord>();
            foreach (var item in tracksArr.EnumerateArray())
                if (MusicSyncCodec.TryDecodeSong(item) is { } decoded)
                    incomingSongs.Add(decoded);
            MusicSongRecord[] adopted = incomingSongs.Count > 0
                ? AdoptSongs(db, incomingSongs, authoritative: false)
                : [];
            string[] order = adopted.Select(s => s.SongId).Distinct(StringComparer.Ordinal).ToArray();
            if (adopted.Length > 0)
            {
                db.Execute("""
                    UPDATE music_source_exclusions
                    SET song_id = (
                        SELECT s.song_id FROM music_song_sources s
                        WHERE s.source_key = music_source_exclusions.source_key
                        LIMIT 1
                    )
                    WHERE scope = $scope
                      AND source_key IS NOT NULL
                      AND EXISTS (SELECT 1 FROM music_song_sources s WHERE s.source_key = music_source_exclusions.source_key)
                      AND song_id <> (SELECT s.song_id FROM music_song_sources s WHERE s.source_key = music_source_exclusions.source_key LIMIT 1)
                    """, ("$scope", scope));
            }

            var bindings = new List<MusicCollectionBindingRecord>();
            bool hasBindingsProp = obj.TryGetProperty("bindings", out var bindArr) && bindArr.ValueKind == System.Text.Json.JsonValueKind.Array;
            if (hasBindingsProp)
            {
                foreach (var b in bindArr.EnumerateArray())
                {
                    if (b.ValueKind != System.Text.Json.JsonValueKind.Object) continue;
                    string bPlat = b.TryGetProperty("platform", out var bp) && bp.ValueKind == System.Text.Json.JsonValueKind.String ? bp.GetString()! : "";
                    string bAcc = b.TryGetProperty("accountId", out var ba) && ba.ValueKind == System.Text.Json.JsonValueKind.String ? ba.GetString()! : "";
                    string bRid = b.TryGetProperty("remoteId", out var br) && br.ValueKind == System.Text.Json.JsonValueKind.String ? br.GetString()! : "";
                    if (bPlat.Length == 0 || bRid.Length == 0) continue;
                    bool bWritable = b.TryGetProperty("writable", out var bw) && bw.ValueKind == System.Text.Json.JsonValueKind.True;
                    string bName = b.TryGetProperty("name", out var bn) && bn.ValueKind == System.Text.Json.JsonValueKind.String ? bn.GetString()! : name;
                    bool bSys = b.TryGetProperty("systemDefault", out var bs) && bs.ValueKind == System.Text.Json.JsonValueKind.True;
                    bindings.Add(new MusicCollectionBindingRecord(bPlat, bAcc, bRid, bWritable, bName, [], new Dictionary<string, string>(StringComparer.Ordinal), bSys));
                }
            }

            if (existingIdx >= 0)
            {
                var cur = collections[existingIdx];
                collections[existingIdx] = cur with
                {
                    Name = kind == "favorites" ? cur.Name : name,
                    ManualOrder = manualOrder,
                    Deleted = false,
                    RenameConflict = renameConflict,
                    Order = order,
                    Bindings = hasBindingsProp ? bindings.ToArray() : cur.Bindings,
                    Revision = checked(cur.Revision + 1)
                };
            }
            else
            {
                collections.Add(new MusicCollectionRecord(
                    collectionId, name, kind, 1, manualOrder, false, locallyCreated, order, bindings.ToArray(),
                    new Dictionary<string, MusicCollectionIntentRecord>(StringComparer.Ordinal), renameConflict));
            }

            long nextLibRev = checked(library.LibraryRevision + 1);
            SaveLibrary(db, library, library with { StateRevision = nextLibRev, LibraryRevision = nextLibRev, Collections = collections.ToArray() });
            return (true, true);
        }, token);

    /// <summary>Prunes non-dirty playlists (and empties favorites tracks if absent) missing from a fullReplace remote snapshot.</summary>
    public Task PruneMissingRemoteCollectionsAsync(IReadOnlySet<string> keepIds, bool respectDirty = true, CancellationToken token = default) =>
        WriteAsync<bool>(db =>
        {
            var library = LibraryState(db);
            var dirty = respectDirty
                ? db.Query("SELECT DISTINCT entity_key FROM sync_outbox_events WHERE domain='music_collection'", r => r.GetString(0)).ToHashSet(StringComparer.Ordinal)
                : new HashSet<string>(StringComparer.Ordinal);
            var collections = library.Collections.ToList();
            bool mutated = false;
            for (int i = 0; i < collections.Count; i++)
            {
                var c = collections[i];
                if (keepIds.Contains(c.CollectionId) || dirty.Contains(c.CollectionId))
                    continue;
                if (c.Kind == "favorites")
                {
                    if (c.Order.Length > 0 || c.Bindings.Length > 0)
                    {
                        collections[i] = c with { Order = [], Bindings = [], Revision = checked(c.Revision + 1) };
                        mutated = true;
                    }
                    continue;
                }
                if (c.Deleted) continue;
                collections[i] = c with { Deleted = true, Revision = checked(c.Revision + 1) };
                mutated = true;
            }
            if (!mutated) return (false, false);
            long nextRev = checked(library.LibraryRevision + 1);
            SaveLibrary(db, library, library with { StateRevision = nextRev, LibraryRevision = nextRev, Collections = collections.ToArray() });
            return (true, true);
        }, token);
}
