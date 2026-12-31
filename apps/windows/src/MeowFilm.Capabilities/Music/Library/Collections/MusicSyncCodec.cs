using System.Text.Json;
using System.Text.Json.Nodes;

namespace MeowFilm.Capabilities.Library;

/// <summary>
/// Serializes/deserializes inline song and collection payloads for cross-device sync (G7).
/// </summary>
public static class MusicSyncCodec
{
    public static JsonObject EncodeSong(MusicSongRecord song)
    {
        var artists = new JsonArray();
        foreach (var a in song.ArtistNames) artists.Add(a);

        var sources = new JsonArray();
        foreach (var s in song.Sources)
        {
            var srcObj = new JsonObject
            {
                ["sourceKey"] = s.SourceKey,
                ["platform"] = s.Platform,
                ["infoSource"] = s.InfoSource
            };
            if (s.SongMid is not null) srcObj["songmid"] = s.SongMid;
            if (s.Mid is not null) srcObj["mid"] = s.Mid;
            if (s.NativeId is not null) srcObj["nativeId"] = s.NativeId;
            if (s.Hash is not null) srcObj["hash"] = s.Hash;
            if (s.Name is not null) srcObj["name"] = s.Name;
            if (s.Singer is not null) srcObj["singer"] = s.Singer;
            if (s.AlbumName is not null) srcObj["albumName"] = s.AlbumName;
            if (s.Duration is { } dur && double.IsFinite(dur)) srcObj["duration"] = dur;
            if (s.Img is not null) srcObj["img"] = s.Img;
            sources.Add(srcObj);
        }

        var obj = new JsonObject
        {
            ["songId"] = song.SongId,
            ["title"] = song.Title,
            ["artist"] = song.Artist,
            ["artists"] = artists,
            ["album"] = song.Album,
            ["coverUrl"] = song.CoverUrl,
            ["sources"] = sources
        };
        if (song.Duration is { } d && double.IsFinite(d)) obj["duration"] = d;
        return obj;
    }

    public static MusicSongRecord? TryDecodeSong(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object) return null;
        string title = el.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString()! : "";
        string artist = el.TryGetProperty("artist", out var ar) && ar.ValueKind == JsonValueKind.String ? ar.GetString()! : "";
        string album = el.TryGetProperty("album", out var al) && al.ValueKind == JsonValueKind.String ? al.GetString()! : "";
        string coverUrl = el.TryGetProperty("coverUrl", out var cv) && cv.ValueKind == JsonValueKind.String ? cv.GetString()! : "";
        double? duration = el.TryGetProperty("duration", out var dur) && dur.ValueKind == JsonValueKind.Number && dur.TryGetDouble(out double d) && double.IsFinite(d) ? d : null;

        var artists = new List<string>();
        if (el.TryGetProperty("artists", out var arArr) && arArr.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in arArr.EnumerateArray())
                if (item.ValueKind == JsonValueKind.String && item.GetString() is { Length: > 0 } name)
                    artists.Add(name);
        }

        var sources = new List<MusicSongSourceRecord>();
        if (el.TryGetProperty("sources", out var srcArr) && srcArr.ValueKind == JsonValueKind.Array)
        {
            foreach (var s in srcArr.EnumerateArray())
            {
                if (s.ValueKind != JsonValueKind.Object) continue;
                string platform = s.TryGetProperty("platform", out var pl) && pl.ValueKind == JsonValueKind.String ? pl.GetString()! : "";
                if (!NativeMusicSong.Platforms.Contains(platform)) continue;
                string infoSource = s.TryGetProperty("infoSource", out var isrc) && isrc.ValueKind == JsonValueKind.String ? isrc.GetString()! : platform;
                string? songmid = s.TryGetProperty("songmid", out var sm) && sm.ValueKind == JsonValueKind.String ? sm.GetString() : null;
                string? mid = s.TryGetProperty("mid", out var md) && md.ValueKind == JsonValueKind.String ? md.GetString() : null;
                string? nativeId = s.TryGetProperty("nativeId", out var nid) && nid.ValueKind == JsonValueKind.String ? nid.GetString() : null;
                string? hash = s.TryGetProperty("hash", out var hs) && hs.ValueKind == JsonValueKind.String ? hs.GetString() : null;
                string? name = s.TryGetProperty("name", out var nm) && nm.ValueKind == JsonValueKind.String ? nm.GetString() : title;
                string? singer = s.TryGetProperty("singer", out var sg) && sg.ValueKind == JsonValueKind.String ? sg.GetString() : artist;
                string? albumName = s.TryGetProperty("albumName", out var an) && an.ValueKind == JsonValueKind.String ? an.GetString() : album;
                double? sDur = s.TryGetProperty("duration", out var sd) && sd.ValueKind == JsonValueKind.Number && sd.TryGetDouble(out double sdVal) && double.IsFinite(sdVal) ? sdVal : duration;
                string? img = s.TryGetProperty("img", out var im) && im.ValueKind == JsonValueKind.String ? im.GetString() : coverUrl;

                var temp = new MusicSongSourceRecord("", platform, platform, songmid, mid, nativeId, hash, name, singer, albumName, sDur, img, null, artists.ToArray(), null);
                if (NativeMusicSong.InfoId(temp).Length == 0) continue;
                string key = NativeMusicSong.InfoKey(temp);
                sources.Add(temp with { SourceKey = key, InfoSource = platform });
            }
        }

        if (sources.Count == 0) return null;
        // #23: NEVER trust remote local songId; clear to "" so MusicSongService claims strictly by sources/fingerprint.
        return new MusicSongRecord(
            "", title, artist, album, duration, duration, coverUrl,
            null, null, null, artists.ToArray(), sources.DistinctBy(x => x.SourceKey).ToArray());
    }

    public static JsonObject EncodeCollection(MusicCollectionRecord col, IReadOnlyDictionary<string, MusicSongRecord> songsById)
    {
        var tracks = new JsonArray();
        foreach (var songId in col.Order)
        {
            if (songsById.TryGetValue(songId, out var song) && song.Sources.Length > 0)
                tracks.Add(EncodeSong(song));
        }

        var bindings = new JsonArray();
        for (int i = 0; i < col.Bindings.Length; i++)
        {
            var b = col.Bindings[i];
            bindings.Add(new JsonObject
            {
                ["bindingIndex"] = i,
                ["platform"] = b.Platform,
                ["accountId"] = b.AccountId,
                ["remoteId"] = b.RemoteId,
                ["writable"] = b.Writable,
                ["name"] = b.Name,
                ["systemDefault"] = b.SystemDefault
            });
        }

        return new JsonObject
        {
            ["collectionId"] = col.CollectionId,
            ["name"] = col.Name,
            ["kind"] = col.Kind,
            ["manualOrder"] = col.ManualOrder,
            ["locallyCreated"] = col.LocallyCreated,
            ["renameConflict"] = col.RenameConflict,
            ["bindings"] = bindings,
            ["tracks"] = tracks
        };
    }
}
