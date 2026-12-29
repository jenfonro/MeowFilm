using System.Collections.Concurrent;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Capabilities.Scripting;

namespace MeowFilm.Capabilities;

/// <summary>Coalesces semantic lyric reads; caller visibility never cancels an admitted short request.</summary>
internal sealed class MusicLyricApplication(MusicPreferencesService preferences, MusicLocalLyricsService local,
    MusicLyricsCache cache, MusicPlatformClient platform, MusicScriptOwner scripts) : IAsyncDisposable
{
    private readonly ConcurrentDictionary<(string Song, string Policy), Lazy<Task<MusicLyricLookupResult>>> reads = new();
    private bool closed;
    internal async Task<MusicLyricLookupResult> LookupAsync(MusicSongRecord song, string? sourceKey = null,
        CancellationToken cancellationToken = default)
    {
        MusicRules.Require(!closed, "CLOSED");
        var online = await preferences.GetOnlineSettingsAsync(cancellationToken);
        var policy = await preferences.GetMetadataPolicyAsync(cancellationToken);
        if (!online.LyricsEnabled) return new("disabled", []);
        if (sourceKey is null)
        {
            var imported = await local.GetLocalLyricsAsync(song, cancellationToken);
            if (imported.State == "local") return imported;
        }
        MusicScriptSourceSnapshot sources;
        try { sources = await scripts.ListSourcesAsync(cancellationToken); }
        catch (Exception error) when (error is not OperationCanceledException) { sources = new MusicScriptSourceSnapshot(0, []); }
        string signature = MusicRules.CanonicalArray(MusicRules.CanonicalArray(policy.Platforms), MusicRules.CanonicalArray(policy.Enabled),
            MusicRules.CanonicalArray(sources.Items.Where(item => item.Enabled)
                .Select(item => MusicRules.CanonicalArray(item.InstallationId, item.ExecutionHash)).ToArray()),
            sourceKey ?? "", MusicRules.CanonicalArray(song.Sources.Select(item => item.SourceKey).ToArray()));
        var key = (song.SongId, signature);
        var entry = reads.GetOrAdd(key, _ => new(() => ReadAsync(song, policy, sourceKey, sources), LazyThreadSafetyMode.ExecutionAndPublication));
        try { return await entry.Value.WaitAsync(cancellationToken); }
        finally { if (entry.IsValueCreated && entry.Value.IsCompleted) reads.TryRemove(new KeyValuePair<(string, string), Lazy<Task<MusicLyricLookupResult>>>(key, entry)); }
    }
    private async Task<MusicLyricLookupResult> ReadAsync(MusicSongRecord song, MusicMetadataPolicyRecord policy, string? selected, MusicScriptSourceSnapshot sources)
    {
        var ordered = policy.Platforms.Concat(policy.Enabled.Except(policy.Platforms)).Where(policy.Enabled.Contains)
            .SelectMany(name => song.Sources.Where(item => item.Platform == name && (selected is null || item.SourceKey == selected))).ToArray();
        if (await cache.ReadAsync(song.SongId) is { } cached && ordered.Any(item => item.SourceKey == cached.SourceKey))
            return new("ready", cached.Lines.Select(line => new MusicLyricLineRecord(line.TimeSec, line.Text, line.Translation,
                line.Romanization, line.EndSec, line.Words?.Select(word => new MusicLyricWordRecord(word.TimeSec, word.Text, word.DurationSec, word.OffsetSec)).ToArray() ?? [])).ToArray(), cached.SourceKey);
        var installations = sources;
        foreach (var row in ordered)
        {
            MusicLyricLineRecord[] lines = [];
            if (row.Platform is "wy" or "tx" or "kg")
            {
                string id = row.Platform == "kg" ? row.Hash!.ToUpperInvariant() : row.Platform == "tx" ? row.SongMid! : NativeMusicSong.InfoId(row);
                var album = StorageValueJson.Field(row.WireExtras, "albumAudioId");
                try
                {
                    var value = await platform.ReadAsync(row.Platform, "lyrics", new { id, musicInfo = new
                    { songmid = id, hash = row.Hash, albumAudioId = album is null ? null : StorageValueJson.ScalarText(album) } }, CancellationToken.None);
                    lines = MusicLyricTiming.ParseLinesRecord(value.GetProperty("text").GetString()!, value.GetProperty("translation").GetString()!,
                        row.Duration ?? song.Duration ?? 0, value.GetProperty("romanization").GetString()!);
                }
                catch (Exception) when (!closed) { lines = []; }
            }
            if (lines.Length == 0 && row.Platform is ("wy" or "kw" or "mg"))
            {
                foreach (var installation in installations.Items.Where(item => item.Enabled))
                {
                    if (installation.Capabilities is { } caps && (!caps.TryGetValue(row.Platform, out var capability) || !capability.SupportsAction("lyric"))) continue;
                    JsonElement value;
                    try { value = await scripts.InvokeLyricsAsync(installation.InstallationId, row.Platform, song, row.SourceKey); }
                    catch (Exception) when (!closed) { continue; }
                    string Text(string field) => value.TryGetProperty(field, out var text) ? text.GetString()! : "";
                    lines = value.ValueKind == JsonValueKind.String
                        ? MusicLyricTiming.ParseLinesRecord(value.GetString()!, duration: song.Duration ?? 0)
                        : MusicLyricTiming.ParseLinesRecord(Text("lyric"), Text("tlyric"), song.Duration ?? 0, Text("rlyric"));
                    if (lines.Length > 0) break;
                }
            }
            if (lines.Length == 0) continue;
            await cache.SaveAsync(song.SongId, row.SourceKey, lines.Select(line => new CachedLyricLine(line.TimeSec, line.Text,
                line.Translation, line.Romanization, line.EndSec, line.Words.Select(word => new CachedLyricWord(word.TimeSec,
                    word.Text, word.DurationSec, word.OffsetSec)).ToArray())).ToArray());
            return new("ready", lines, row.SourceKey);
        }
        return new("none", []);
    }
    internal object GetCacheStats() => new { inFlightCount = reads.Count, closed };
    internal async Task InvalidateAsync(string? platform = null)
    {
        await DrainAsync();
        await cache.ClearAllAsync();
    }
    internal Task DrainAsync() => Task.WhenAll(reads.Values.Where(item => item.IsValueCreated).Select(item => item.Value));
    public async ValueTask DisposeAsync() { closed = true; await DrainAsync(); }
}
