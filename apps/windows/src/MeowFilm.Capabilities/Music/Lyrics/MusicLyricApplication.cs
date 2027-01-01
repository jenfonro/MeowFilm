using System.Collections.Concurrent;
using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Capabilities.Scripting;

namespace MeowFilm.Capabilities;

internal sealed class MusicLyricApplication(MusicPreferencesService preferences, MusicLocalLyricsService local,
    MusicLyricsCache cache, MusicPlatformClient platform, MusicScriptOwner scripts, MusicSongService songs) : IAsyncDisposable
{
    private readonly ConcurrentDictionary<(string Song, string Policy), Lazy<Task<MusicLyricLookupResult>>> reads = new();
    private readonly SemaphoreSlim slots = new(4);
    private readonly ConcurrentDictionary<Task, byte> candidates = [];
    private bool closed;

    internal async Task<MusicLyricLookupResult> LookupAsync(MusicSongRecord song, string? sourceKey,
        string? providerLabel, string? activeSourceKey, string? activePlatform, string[] priority, Func<bool> active,
        bool allowOnline = true)
    {
        MusicRules.Require(!closed, "CLOSED");
        if (sourceKey is null)
        {
            var imported = await local.GetLocalLyricsAsync(song);
            if (imported.State == "disabled") return imported;
            if (imported.State == "local") return imported with { HasKaraoke = imported.Lines.Any(line => line.Words.Length > 0) };
        }
        if (activeSourceKey is not null && !song.Sources.Any(row => row.SourceKey == activeSourceKey) &&
            await songs.ReadSongAsync(song.SongId) is { } resolved) song = resolved;
        string policy = string.Join("-", priority) + "-" + (priority[0] == "origin" ? activePlatform : "");
        if (!allowOnline)
            return await ReadCachedAsync(song, sourceKey, providerLabel, policy) ?? new("none", []);
        var key = (song.SongId, MusicRules.CanonicalArray(policy, sourceKey ?? "", providerLabel ?? "",
            activeSourceKey ?? "", MusicRules.CanonicalArray(song.Sources.Select(item => item.SourceKey).ToArray())));
        var flight = reads.GetOrAdd(key, _ => new(() => LoadAsync(song, sourceKey, providerLabel, activePlatform, priority, policy, active)));
        try { return await flight.Value; }
        finally { reads.TryRemove(new KeyValuePair<(string, string), Lazy<Task<MusicLyricLookupResult>>>(key, flight)); }
    }

    private async Task<MusicLyricLookupResult?> ReadCachedAsync(MusicSongRecord song, string? selected, string? label, string policy)
    {
        if (await cache.ReadAsync(song.SongId) is not { } cached) return null;
        var key = cached.SourceKey.Split(':', 4);
        if (key.Length == 4 &&
            (key[0] == "manual" || key[0] == policy && song.Sources.Any(row => row.SourceKey == key[3])) &&
            (selected is null || selected == key[3]) &&
            (label is null || label == cached.ProviderLabel))
        {
            var lines = cached.Lines.Select(line => new MusicLyricLineRecord(line.TimeSec, line.Text, line.Translation,
                line.Romanization, line.EndSec, line.Words?.Select(word => new MusicLyricWordRecord(word.TimeSec,
                word.Text, word.DurationSec, word.OffsetSec)).ToArray() ?? [])).ToArray();
            return Result(key[3], key[1], key[2] == "official", cached.ProviderLabel, lines);
        }
        return null;
    }

    private async Task<MusicLyricLookupResult> LoadAsync(MusicSongRecord song, string? selected, string? label,
        string? origin, string[] priority, string policy, Func<bool> active)
    {
        if (await ReadCachedAsync(song, selected, label, policy) is { } cachedResult)
            return cachedResult;
        int Score(MusicLyricLookupResult value) => priority.Aggregate(0, (rank, feature) => rank * 2 + ((feature switch
        {
            "karaoke" => value.HasKaraoke,
            "translation" => value.Lines.Any(line => !string.IsNullOrWhiteSpace(line.Translation)),
            "romanization" => value.Lines.Any(line => !string.IsNullOrWhiteSpace(line.Romanization)),
            "origin" => value.Platform == origin,
            _ => throw new InvalidOperationException()
        }) ? 1 : 0));
        if (!active() || priority[0] == "origin" && origin is null && selected is null && song.LocalFileId is null)
            return new("none", []);
        var rows = song.Sources.Where(row => selected is null || row.SourceKey == selected);
        var sources = await ScriptSourcesAsync();
        foreach (var group in rows.GroupBy(row => priority[0] == "origin" && row.Platform == origin).OrderByDescending(g => g.Key))
        {
            var values = await FetchAsync(song, group, sources, active);
            if (values.Where(v => label is null || v.ProviderLabel == label).MaxBy(Score) is { } best)
            {
                await SaveAsync(song.SongId, best, policy);
                return best;
            }
        }
        return new("none", []);
    }

    internal async Task<IReadOnlyList<MusicLyricLookupResult>> GetCandidatesAsync(MusicSongRecord song, string keyword, Func<bool> active)
    {
        MusicRules.Require(!closed, "CLOSED");
        var work = SearchAsync(song, keyword, active);
        candidates.TryAdd(work, 0);
        try { return await work; }
        finally { candidates.TryRemove(work, out _); }
    }

    private async Task<IReadOnlyList<MusicLyricLookupResult>> SearchAsync(MusicSongRecord song, string keyword, Func<bool> active)
    {
        if (keyword.Length == 0) return await FetchAsync(song, song.Sources, await ScriptSourcesAsync(), active);
        var policy = await preferences.GetSearchPolicyAsync(null);
        var failures = new ConcurrentQueue<MusicPlatformException>();
        var matches = await Task.WhenAll(policy.Songs.Enabled.Select(async name =>
        {
            var list = new List<MusicSongRecord>();
            if (!active()) return list;
            try
            {
                var page = await platform.ReadAsync(name, "search", new { keyword, kind = "songs", page = 1, limit = 5, pages = 1 }, CancellationToken.None);
                MusicCatalogSongs.CollectPlatformRecordings(page, MusicPlatformSongShape.Page, list);
            }
            catch (MusicPlatformException error) { failures.Enqueue(error); }
            return list.Take(5).ToList();
        }));
        if (failures.Count == matches.Length && failures.TryPeek(out var failure)) throw failure;
        var tasks = matches.SelectMany(list => list).SelectMany(match => match.Sources.Take(1)
            .Select(row => FetchOneAsync(match, row, null, match.Title + " · " + match.Artist + " · " + MusicSourceRow.PlatformName(row.Platform), active)));
        return (await Task.WhenAll(tasks)).OfType<MusicLyricLookupResult>().ToArray();
    }

    private async Task<MusicScriptSourceSnapshot> ScriptSourcesAsync()
    {
        try { return await scripts.ListSourcesAsync(); }
        catch (MusicLibraryException error) when (!closed)
        {
            DebugLog.Warn(DebugCategories.MusicPlayback, "lyrics", "scripts.list.failed", error: error);
            return new(0, []);
        }
    }

    private async Task<MusicLyricLookupResult[]> FetchAsync(MusicSongRecord song, IEnumerable<MusicSongSourceRecord> rows,
        MusicScriptSourceSnapshot sources, Func<bool>? active = null)
    {
        var tasks = new List<Task<MusicLyricLookupResult?>>();
        foreach (var row in rows)
        {
            string name = MusicSourceRow.PlatformName(row.Platform);
            if (row.Platform is "wy" or "tx" or "kg" or "kw" or "mg")
                tasks.Add(FetchOneAsync(song, row, null, name, active));
            foreach (var installation in sources.Items.Where(item => item.Enabled))
            {
                if (installation.Capabilities is { } caps && (!caps.TryGetValue(row.Platform, out var capability) || !capability.SupportsAction("lyric"))) continue;
                tasks.Add(FetchOneAsync(song, row, installation.InstallationId, name + " · " + installation.Name + " · 脚本", active));
            }
        }
        return (await Task.WhenAll(tasks)).OfType<MusicLyricLookupResult>().ToArray();
    }

    private async Task<MusicLyricLookupResult?> FetchOneAsync(MusicSongRecord song, MusicSongSourceRecord row,
        string? installationId, string label, Func<bool>? active)
    {
        await slots.WaitAsync();
        try
        {
            if (closed || active?.Invoke() == false) return null;
            MusicLyricLineRecord[] lines;
            if (installationId is null)
            {
                string id = row.Platform == "kg" ? row.Hash!.ToUpperInvariant() : row.Platform == "tx" ? row.SongMid! : NativeMusicSong.InfoId(row);
                var album = StorageValueJson.Field(row.WireExtras, "albumAudioId");
                var value = await platform.ReadAsync(row.Platform, "lyrics", new { id, musicInfo = new
                    { songmid = id, hash = row.Hash, albumAudioId = album is null ? null : StorageValueJson.ScalarText(album) } }, CancellationToken.None);
                lines = MusicLyricTiming.ParseLinesRecord(value.GetProperty("text").GetString()!, value.GetProperty("translation").GetString()!,
                        row.Duration ?? song.Duration ?? 0, value.GetProperty("romanization").GetString()!);
            }
            else
            {
                JsonElement value;
                value = await scripts.InvokeLyricsAsync(installationId, row.Platform, song, row.SourceKey);
                string Text(string field) => value.TryGetProperty(field, out var text) ? text.GetString()! : "";
                lines = value.ValueKind == JsonValueKind.String
                    ? MusicLyricTiming.ParseLinesRecord(value.GetString()!, duration: song.Duration ?? 0)
                    : MusicLyricTiming.ParseLinesRecord(Text("lyric"), Text("tlyric"), song.Duration ?? 0, Text("rlyric"));

            }
            return lines.Length == 0 ? null : Result(row.SourceKey, row.Platform, installationId is null, label, lines);
        }
        catch (Exception error) when (!closed && error is not OperationCanceledException)
        {
            DebugLog.Warn(DebugCategories.MusicPlayback, "lyrics", "candidate.failed", new { row.Platform }, error: error);
            return null;
        }
        finally { slots.Release(); }
    }

    private static MusicLyricLookupResult Result(string key, string platform, bool official, string label, MusicLyricLineRecord[] lines) =>
        new("ready", lines, key, ProviderLabel: label, HasKaraoke: lines.Any(line => line.Words.Length > 0),
            Platform: platform, IsOfficial: official);

    internal Task SaveAsync(string songId, MusicLyricLookupResult value, string policy = "manual") =>
        cache.SaveAsync(songId, $"{policy}:{value.Platform}:{(value.IsOfficial ? "official" : "script")}:{value.SourceKey}",
            value.ProviderLabel!, value.Lines.Select(line => new CachedLyricLine(line.TimeSec, line.Text, line.Translation,
                line.Romanization, line.EndSec, line.Words.Select(word => new CachedLyricWord(word.TimeSec, word.Text,
                    word.DurationSec, word.OffsetSec)).ToArray())).ToArray(), policy == "manual");

    internal object GetCacheStats() => new { inFlightCount = reads.Count, closed };
    internal Task TouchAsync(string songId, long confirmedAtMs) => cache.TouchAsync(songId, confirmedAtMs);
    internal async Task InvalidateAsync(string? platform = null)
    {
        await DrainAsync();
        await cache.InvalidateAsync(platform);
    }
    internal async Task InvalidateScriptsAsync()
    {
        await DrainAsync();
        await cache.InvalidateScriptsAsync();
    }
    internal async Task ClearAllAsync()
    {
        await DrainAsync();
        await cache.ClearAllAsync();
    }
    internal Task DrainAsync() => Task.WhenAll(candidates.Keys.Concat(reads.Values.Where(item => item.IsValueCreated).Select(item => item.Value)));
    public async ValueTask DisposeAsync() { closed = true; await DrainAsync(); }
}
