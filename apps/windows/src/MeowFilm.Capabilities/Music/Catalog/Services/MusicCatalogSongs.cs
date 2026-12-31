using System.Globalization;
using System.Text.Json;
using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities;

internal enum MusicPlatformSongShape { Page, Catalog, Discovery, None }

/// <summary>Projects only consumed recordings through the permanent song service.</summary>
internal sealed class MusicCatalogSongs(MusicSongService songs)
{
    internal async Task<JsonElement> AdoptAsync(JsonElement result, MusicPlatformSongShape shape, CancellationToken token = default)
    {
        if (shape == MusicPlatformSongShape.None) return result;
        var recordings = new List<MusicSongRecord>();
        CollectPlatformRecordings(result, shape, recordings);
        if (recordings.Count == 0) return result;
        var adopted = await songs.AdoptSongsAsync(recordings, authoritative: true, durable: false, token: token).ConfigureAwait(false);
        int index = 0;
        return RewritePlatformResult(result, shape, item => PlatformRecording(item) is null ? null : adopted[index++]);
    }
    private static bool TryGet(JsonElement obj, string key, out JsonElement value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out value)) return true;
        value = default;
        return false;
    }

    private static string? OptionalStr(JsonElement obj, string key) =>
        TryGet(obj, key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static string Str(JsonElement obj, string key) => OptionalStr(obj, key) ?? "";

    private static double Num(JsonElement value, double fallback = 0) =>
        value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var d) ? d
        : value.ValueKind == JsonValueKind.String && double.TryParse(value.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out d) ? d
        : fallback;

    // Only adoption is conditional on a real recording identity. Display containers
    // are never rewritten or rejected by the permanent song repository.
    internal static MusicSongRecord? PlatformRecording(JsonElement song)
    {
        if (song.ValueKind != JsonValueKind.Object) return null;
        var validSources = new List<MusicSongSourceRecord>();
        if (TryGet(song, "sources", out var sourcesEl) && sourcesEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var srcEl in sourcesEl.EnumerateArray())
            {
                if (srcEl.ValueKind != JsonValueKind.Object) continue;
                if (!TryGet(srcEl, "musicInfo", out var infoEl) || infoEl.ValueKind != JsonValueKind.Object) continue;
                string platform = Str(srcEl, "source");
                string sourceKey = Str(srcEl, "sourceKey");
                if (!NativeMusicSong.Platforms.Contains(platform)) continue;
                var src = MusicNodeSongCodec.ReadSourceFromMusicInfo(sourceKey, platform, infoEl);
                if (src.InfoSource != platform || NativeMusicSong.InfoId(src).Length == 0 ||
                    sourceKey != NativeMusicSong.InfoKey(src))
                    continue;
                validSources.Add(NativeMusicSong.DurableSource(src));
            }
        }
        string? localFileId = TryGet(song, "localFileId", out var lf) && lf.ValueKind == JsonValueKind.String
            ? lf.GetString() : null;
        if (validSources.Count == 0 && string.IsNullOrEmpty(localFileId)) return null;

        string[] artists = TryGet(song, "artistNames", out var artistsEl) && artistsEl.ValueKind == JsonValueKind.Array
            ? artistsEl.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.String && item.GetString() is not null).Select(item => item.GetString()!).ToArray()
            : [];
        double? duration = NativeMusicSong.ValidDuration(TryGet(song, "duration", out var dEl) ? Num(dEl, double.NaN) : null);
        double? baseline = NativeMusicSong.ValidDuration(TryGet(song, "baselineDuration", out var bEl) ? Num(bEl, double.NaN) : null) ?? duration;

        var record = new MusicSongRecord(
            Str(song, "songId"),
            Str(song, "title"),
            Str(song, "artist"),
            Str(song, "album"),
            duration,
            baseline,
            NativeMusicSong.PublicUrl(Str(song, "cover_url")),
            localFileId,
            OptionalStr(song, "artworkSourceKey"),
            OptionalStr(song, "artworkSourceImage"),
            artists,
            validSources.ToArray());
        return NativeMusicSong.Normalize(record);
    }

    internal static void CollectPlatformRecordings(JsonElement root, MusicPlatformSongShape shape, List<MusicSongRecord> target)
    {
        void VisitSong(JsonElement el)
        {
            if (PlatformRecording(el) is { } rec) target.Add(rec);
        }
        void VisitItems(JsonElement container, string name, bool cards)
        {
            if (!TryGet(container, name, out var rows) || rows.ValueKind != JsonValueKind.Array) return;
            foreach (var row in rows.EnumerateArray())
            {
                if (row.ValueKind != JsonValueKind.Object) continue;
                if (!cards) { VisitSong(row); continue; }
                if (TryGet(row, "display", out var display) && display.ValueKind == JsonValueKind.False) continue;
                if (TryGet(row, "song", out var s)) VisitSong(s);
                if (TryGet(row, "preview", out var preview) && preview.ValueKind == JsonValueKind.Array)
                {
                    int taken = 0;
                    foreach (var entry in preview.EnumerateArray())
                    {
                        if (taken++ >= 3) break;
                        if (entry.ValueKind == JsonValueKind.Object && TryGet(entry, "song", out var nested))
                            VisitSong(nested);
                    }
                }
            }
        }

        switch (shape)
        {
            case MusicPlatformSongShape.Page:
                VisitItems(root, "items", false);
                break;
            case MusicPlatformSongShape.Catalog:
                if (TryGet(root, "sections", out var sections) && sections.ValueKind == JsonValueKind.Array)
                    foreach (var section in sections.EnumerateArray())
                    {
                        if (section.ValueKind != JsonValueKind.Object || TryGet(section, "display", out var display) && display.ValueKind == JsonValueKind.False) continue;
                        VisitItems(section, "items", true);
                        if (TryGet(section, "tabs", out var tabs) && tabs.ValueKind == JsonValueKind.Array)
                            foreach (var tab in tabs.EnumerateArray())
                                if (tab.ValueKind == JsonValueKind.Object)
                                    VisitItems(tab, "items", true);
                    }
                break;
            case MusicPlatformSongShape.Discovery:
                if (TryGet(root, "charts", out var charts) && charts.ValueKind == JsonValueKind.Array)
                    foreach (var chart in charts.EnumerateArray())
                        if (chart.ValueKind == JsonValueKind.Object)
                            VisitItems(chart, "songs", false);
                break;
        }
    }

    private static void WriteMergedSong(Utf8JsonWriter w, JsonElement original, MusicSongRecord? replacement)
    {
        if (replacement is null || original.ValueKind != JsonValueKind.Object) { original.WriteTo(w); return; }
        w.WriteStartObject();
        foreach (var prop in original.EnumerateObject())
        {
            if (prop.NameEquals("songId"u8) || prop.NameEquals("title"u8) || prop.NameEquals("artist"u8) ||
                prop.NameEquals("album"u8) || prop.NameEquals("duration"u8) || prop.NameEquals("baselineDuration"u8) ||
                prop.NameEquals("cover_url"u8) || prop.NameEquals("sources"u8) ||
                prop.NameEquals("localFileId"u8) && replacement.LocalFileId is not null ||
                prop.NameEquals("artworkSourceKey"u8) && replacement.ArtworkSourceKey is not null ||
                prop.NameEquals("artworkSourceImage"u8) && replacement.ArtworkSourceImage is not null ||
                prop.NameEquals("artistNames"u8) && replacement.ArtistNames.Length > 0)
                continue;
            prop.WriteTo(w);
        }
        w.WriteString("songId"u8, replacement.SongId);
        w.WriteString("title"u8, replacement.Title);
        w.WriteString("artist"u8, replacement.Artist);
        w.WriteString("album"u8, replacement.Album);
        if (replacement.Duration is { } dur) w.WriteNumber("duration"u8, dur); else w.WriteNull("duration"u8);
        if (replacement.BaselineDuration is { } bdur) w.WriteNumber("baselineDuration"u8, bdur); else w.WriteNull("baselineDuration"u8);
        w.WriteString("cover_url"u8, replacement.CoverUrl);
        if (replacement.LocalFileId is not null) w.WriteString("localFileId"u8, replacement.LocalFileId);
        if (replacement.ArtworkSourceKey is not null) w.WriteString("artworkSourceKey"u8, replacement.ArtworkSourceKey);
        if (replacement.ArtworkSourceImage is not null) w.WriteString("artworkSourceImage"u8, replacement.ArtworkSourceImage);
        if (replacement.ArtistNames.Length > 0) MusicNodeSongCodec.WriteStringArray(w, "artistNames", replacement.ArtistNames);
        w.WritePropertyName("sources"u8);
        w.WriteStartArray();
        foreach (var s in replacement.Sources) MusicNodeSongCodec.WriteSource(w, s);
        w.WriteEndArray();
        w.WriteEndObject();
    }

    private static JsonElement RewritePlatformResult(JsonElement root, MusicPlatformSongShape shape, Func<JsonElement, MusicSongRecord?> transform)
    {
        void WriteItems(Utf8JsonWriter w, JsonElement arr, bool cards)
        {
            w.WriteStartArray();
            foreach (var row in arr.EnumerateArray())
            {
                if (row.ValueKind != JsonValueKind.Object) { row.WriteTo(w); continue; }
                if (!cards) { WriteMergedSong(w, row, transform(row)); continue; }
                if (TryGet(row, "display", out var display) && display.ValueKind == JsonValueKind.False) { row.WriteTo(w); continue; }
                if (!row.TryGetProperty("song"u8, out _) && !row.TryGetProperty("preview"u8, out _))
                {
                    row.WriteTo(w);
                    continue;
                }
                w.WriteStartObject();
                foreach (var prop in row.EnumerateObject())
                {
                    if (prop.NameEquals("song"u8) && prop.Value.ValueKind == JsonValueKind.Object)
                    {
                        w.WritePropertyName("song"u8);
                        WriteMergedSong(w, prop.Value, transform(prop.Value));
                    }
                    else if (prop.NameEquals("preview"u8) && prop.Value.ValueKind == JsonValueKind.Array)
                    {
                        w.WritePropertyName("preview"u8);
                        w.WriteStartArray();
                        int taken = 0;
                        foreach (var entry in prop.Value.EnumerateArray())
                        {
                            if (taken++ < 3 && entry.ValueKind == JsonValueKind.Object && entry.TryGetProperty("song"u8, out _))
                            {
                                w.WriteStartObject();
                                foreach (var ep in entry.EnumerateObject())
                                {
                                    if (ep.NameEquals("song"u8) && ep.Value.ValueKind == JsonValueKind.Object)
                                    {
                                        w.WritePropertyName("song"u8);
                                        WriteMergedSong(w, ep.Value, transform(ep.Value));
                                    }
                                    else ep.WriteTo(w);
                                }
                                w.WriteEndObject();
                            }
                            else entry.WriteTo(w);
                        }
                        w.WriteEndArray();
                    }
                    else prop.WriteTo(w);
                }
                w.WriteEndObject();
            }
            w.WriteEndArray();
        }

        return MusicNodeSongCodec.Build(w =>
        {
            w.WriteStartObject();
            foreach (var prop in root.EnumerateObject())
            {
                if (shape == MusicPlatformSongShape.Page && prop.NameEquals("items"u8) && prop.Value.ValueKind == JsonValueKind.Array)
                {
                    w.WritePropertyName("items"u8);
                    WriteItems(w, prop.Value, false);
                }
                else if (shape == MusicPlatformSongShape.Catalog && prop.NameEquals("sections"u8) && prop.Value.ValueKind == JsonValueKind.Array)
                {
                    w.WritePropertyName("sections"u8);
                    w.WriteStartArray();
                    foreach (var section in prop.Value.EnumerateArray())
                    {
                        if (section.ValueKind != JsonValueKind.Object || TryGet(section, "display", out var display) && display.ValueKind == JsonValueKind.False) { section.WriteTo(w); continue; }
                        w.WriteStartObject();
                        foreach (var sp in section.EnumerateObject())
                        {
                            if (sp.NameEquals("items"u8) && sp.Value.ValueKind == JsonValueKind.Array)
                            {
                                w.WritePropertyName("items"u8);
                                WriteItems(w, sp.Value, true);
                            }
                            else if (sp.NameEquals("tabs"u8) && sp.Value.ValueKind == JsonValueKind.Array)
                            {
                                w.WritePropertyName("tabs"u8);
                                w.WriteStartArray();
                                foreach (var tab in sp.Value.EnumerateArray())
                                {
                                    if (tab.ValueKind != JsonValueKind.Object) { tab.WriteTo(w); continue; }
                                    w.WriteStartObject();
                                    foreach (var tp in tab.EnumerateObject())
                                    {
                                        if (tp.NameEquals("items"u8) && tp.Value.ValueKind == JsonValueKind.Array)
                                        {
                                            w.WritePropertyName("items"u8);
                                            WriteItems(w, tp.Value, true);
                                        }
                                        else tp.WriteTo(w);
                                    }
                                    w.WriteEndObject();
                                }
                                w.WriteEndArray();
                            }
                            else sp.WriteTo(w);
                        }
                        w.WriteEndObject();
                    }
                    w.WriteEndArray();
                }
                else if (shape == MusicPlatformSongShape.Discovery && prop.NameEquals("charts"u8) && prop.Value.ValueKind == JsonValueKind.Array)
                {
                    w.WritePropertyName("charts"u8);
                    w.WriteStartArray();
                    foreach (var chart in prop.Value.EnumerateArray())
                    {
                        if (chart.ValueKind != JsonValueKind.Object) { chart.WriteTo(w); continue; }
                        w.WriteStartObject();
                        foreach (var cp in chart.EnumerateObject())
                        {
                            if (cp.NameEquals("songs"u8) && cp.Value.ValueKind == JsonValueKind.Array)
                            {
                                w.WritePropertyName("songs"u8);
                                WriteItems(w, cp.Value, false);
                            }
                            else cp.WriteTo(w);
                        }
                        w.WriteEndObject();
                    }
                    w.WriteEndArray();
                }
                else prop.WriteTo(w);
            }
            w.WriteEndObject();
        });
    }
}
