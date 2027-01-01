using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

internal sealed partial class MusicPersonalDataTransfer(IStorageDatabase database, MusicSongService songs)
{
    private const string Scope = "local";

    public Task<JsonObject> ExportAsync(CancellationToken ct = default) => database.ReadSnapshotAsync(db =>
    {
        var queue = MusicQueueStore.ReadRecord(db, Scope);
        var queueHistory = db.Query("""
            SELECT item_value FROM music_queue_list_items
            WHERE scope=$scope AND list_kind='history' ORDER BY position
            """, r => r.GetString(0), ("$scope", Scope));
        if (queue?.Source?.Kind == "fm") queue = null;
        var days = MusicHistoryStore.ReadDaySummaries(db, Scope)
            .Select(x => MusicHistoryStore.ReadDay(db, Scope, x.DayDate)).Where(x => x is not null).ToArray();
        var histories = MusicHistoryStore.ReadPlaylistSummaries(db, Scope)
            .Select(x => MusicHistoryStore.ReadPlaylist(db, Scope, x.PlaylistId)).Where(x => x is not null).ToArray();
        var library = MusicCollectionsStore.ReadRecord(db, Scope);
        var ids = new HashSet<string>(StringComparer.Ordinal);
        if (queue is not null) ids.UnionWith(queue.Entries.Select(x => x.SongId));
        foreach (var day in days) ids.UnionWith(day!.Songs.Select(x => x.SongId));
        foreach (var history in histories) ids.UnionWith(history!.Entries.Select(x => x.SongId));
        if (library is not null) foreach (var c in library.Collections.Where(x => !x.Deleted)) ids.UnionWith(c.Order);
        var online = db.Query("SELECT DISTINCT song_id FROM music_song_sources", r => r.GetString(0)).ToHashSet(StringComparer.Ordinal);
        var songs = MusicSongStore.LoadSongsBatch(db, ids.Where(online.Contains).ToArray());
        var refs = songs.Keys.Order(StringComparer.Ordinal).Select((id, i) => (id, reference: "s_" + (i + 1)))
            .ToDictionary(x => x.id, x => x.reference, StringComparer.Ordinal);
        var contextRefs = new Dictionary<MusicPlayContextRecord, string>();
        string? Context(MusicPlayContextRecord context)
        {
            if (context.IsEmpty) return null;
            if (!contextRefs.TryGetValue(context, out var reference)) contextRefs[context] = reference = "c_" + (contextRefs.Count + 1);
            return reference;
        }
        JsonArray Strings(IEnumerable<string> values) => new(values.Select(x => (JsonNode?)JsonValue.Create(x)).ToArray());
        JsonArray Entries(IEnumerable<MusicQueueEntryRecord> values) => new(values.Where(x => refs.ContainsKey(x.SongId)).Select(x => (JsonNode?)new JsonObject
        { ["entryId"] = x.EntryId, ["songRef"] = refs[x.SongId], ["contextRef"] = Context(x.Context) }).ToArray());
        JsonObject Source(MusicQueueSourceRecord? source) => source is null ? new() : new JsonObject
        { ["id"] = source.Id, ["title"] = source.Title, ["platform"] = source.Platform, ["kind"] = source.Kind };
        var songsJson = new JsonObject();
        foreach (var (id, record) in songs)
        {
            var node = MusicSyncCodec.EncodeSong(record);
            node["baselineDuration"] = record.BaselineDuration;
            node["artworkSourceKey"] = record.ArtworkSourceKey;
            node["artworkSourceImage"] = record.ArtworkSourceImage;
            if (node["sources"] is JsonArray sourceNodes)
            {
                for (int i = 0; i < record.Sources.Length; i++)
                {
                    var source = record.Sources[i];
                    var sourceNode = (JsonObject)sourceNodes[i]!;
                    sourceNode["qualityKnown"] = source.QualityKnown;
                    sourceNode["artists"] = Strings(source.ArtistNames);
                    sourceNode["extras"] = source.WireExtras is null ? new JsonObject() : JsonNode.Parse(StorageValueJson.ToJsonString(source.WireExtras));
                }
            }
            songsJson[refs[id]] = node;
        }
        var contextsJson = new JsonObject();
        void AddContext(MusicPlayContextRecord c)
        {
            string? reference = Context(c);
            if (reference is null || contextsJson.ContainsKey(reference)) return;
            contextsJson[reference] = new JsonObject { ["sourceTitle"] = c.SourceTitle, ["playlist"] = c.Playlist,
                ["sourceType"] = c.SourceType, ["sourceId"] = c.SourceId, ["searchKeyword"] = c.SearchKeyword,
                ["dailyBranch"] = c.DailyBranch, ["windowsExtras"] = new JsonObject { ["playlistId"] = c.PlaylistId,
                    ["sourcePlatform"] = c.SourcePlatform, ["heartbeatPlaylistId"] = c.HeartbeatPlaylistId,
                    ["heartbeatAccountId"] = c.HeartbeatAccountId } };
        }
        if (queue is not null) foreach (var e in queue.Entries) AddContext(e.Context);
        foreach (var day in days) foreach (var e in day!.Songs) AddContext(e.Context);
        foreach (var history in histories) foreach (var e in history!.Entries) AddContext(e.Context);
        var queueJson = queue is null ? null : new JsonObject { ["currentEntryId"] = queue.CurrentId,
            ["source"] = Source(queue.Source), ["entries"] = Entries(queue.Entries), ["priority"] = Strings(queue.Priority), ["history"] = Strings(queueHistory) };
        var daysJson = new JsonArray(days.Select(day => (JsonNode?)new JsonObject { ["dayDate"] = day!.DayDate,
            ["updatedAtMs"] = day.UpdatedAtMs, ["songs"] = new JsonArray(day.Songs.Where(x => refs.ContainsKey(x.SongId)).Select(x => (JsonNode?)new JsonObject
            { ["songRef"] = refs[x.SongId], ["playedAtMs"] = x.PlayedAtMs, ["contextRef"] = Context(x.Context) }).ToArray()) }).ToArray());
        var historiesJson = new JsonArray(histories.Select(h => (JsonNode?)new JsonObject { ["playlistId"] = h!.PlaylistId,
            ["playedAtMs"] = h.PlayedAtMs, ["title"] = h.Title, ["currentEntryId"] = h.CurrentId,
            ["source"] = Source(h.Source), ["entries"] = Entries(h.Entries), ["priority"] = Strings(h.Priority), ["history"] = Strings(h.History) }).ToArray());
        var collectionsJson = new JsonArray();
        if (library is not null) foreach (var c in library.Collections.Where(x => !x.Deleted))
            collectionsJson.Add(new JsonObject { ["collectionId"] = c.CollectionId, ["name"] = c.Name, ["kind"] = c.Kind,
                ["manualOrder"] = c.ManualOrder, ["locallyCreated"] = c.LocallyCreated, ["renameConflict"] = c.RenameConflict,
                ["songRefs"] = Strings(c.Order.Where(refs.ContainsKey).Select(id => refs[id])),
                ["bindings"] = new JsonArray(c.Bindings.Select(b => (JsonNode?)new JsonObject { ["platform"] = b.Platform,
                    ["accountId"] = b.AccountId, ["remoteId"] = b.RemoteId, ["writable"] = b.Writable,
                    ["name"] = b.Name, ["systemDefault"] = b.SystemDefault }).ToArray()) });
        var network = new JsonArray((library?.NetworkPlaylists ?? []).Where(p => p.Present).Select(p => (JsonNode?)new JsonObject
        { ["platform"] = p.Platform, ["remoteId"] = p.RemoteId, ["name"] = p.Name, ["creator"] = null,
            ["artwork"] = p.Cover, ["songCount"] = p.SongCount }).ToArray());
        var result = new JsonObject { ["songs"] = songsJson, ["playContexts"] = contextsJson,
            ["historyDays"] = daysJson, ["historyPlaylists"] = historiesJson, ["collections"] = collectionsJson,
            ["networkPlaylists"] = network };
        if (queueJson is not null) result["queue"] = queueJson;
        return result;
    }, ct);

    public Task<SettingsTransferReceipt> ImportAsync(JsonElement block, CancellationToken ct = default) =>
        ImportSectionsAsync(block, ct);
}
