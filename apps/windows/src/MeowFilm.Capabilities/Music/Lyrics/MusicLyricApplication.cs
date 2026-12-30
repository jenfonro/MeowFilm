using System.Collections.Concurrent;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Capabilities.Scripting;

namespace MeowFilm.Capabilities;

internal sealed record MusicLyricCandidateResult(string SourceKey, string ProviderLabel, bool HasKaraoke);

/// <summary>Coalesces semantic lyric reads; caller visibility never cancels an admitted short request.</summary>
internal sealed class MusicLyricApplication(MusicPreferencesService preferences, MusicLocalLyricsService local,
    MusicLyricsCache cache, MusicPlatformClient platform, MusicScriptOwner scripts) : IAsyncDisposable
{
    private readonly ConcurrentDictionary<(string Song, string Policy), Lazy<Task<MusicLyricLookupResult>>> reads = new();
    private bool closed;
    internal async Task<MusicLyricLookupResult> LookupAsync(MusicSongRecord song, string? sourceKey = null,
        string? providerLabel = null, bool forceRead = false,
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
            sourceKey ?? "", providerLabel ?? "", forceRead ? "force" : "cache", MusicRules.CanonicalArray(song.Sources.Select(item => item.SourceKey).ToArray()));
        var key = (song.SongId, signature);
        var entry = reads.GetOrAdd(key, _ => new(() => ReadAsync(song, policy, sourceKey, providerLabel, forceRead, sources), LazyThreadSafetyMode.ExecutionAndPublication));
        try { return await entry.Value.WaitAsync(cancellationToken); }
        finally { if (entry.IsValueCreated && entry.Value.IsCompleted) reads.TryRemove(new KeyValuePair<(string, string), Lazy<Task<MusicLyricLookupResult>>>(key, entry)); }
    }
    private async Task<MusicLyricLookupResult> ReadAsync(MusicSongRecord song, MusicMetadataPolicyRecord policy, string? selected,
        string? selectedProviderLabel, bool forceRead, MusicScriptSourceSnapshot sources)
    {
        var ordered = policy.Platforms.Concat(policy.Enabled.Except(policy.Platforms)).Where(policy.Enabled.Contains)
            .SelectMany(name => song.Sources.Where(item => item.Platform == name && (selected is null || item.SourceKey == selected))).ToArray();
        MusicLyricLookupResult? lineFallback = null;
        if (!forceRead && await cache.ReadAsync(song.SongId) is { } cached &&
            (selectedProviderLabel is null || selectedProviderLabel == cached.ProviderLabel))
        {
            bool hasKaraoke = cached.Lines.Any(line => line.Words is { Count: > 0 });
            return new MusicLyricLookupResult("ready", cached.Lines.Select(line => new MusicLyricLineRecord(line.TimeSec, line.Text, line.Translation,
                line.Romanization, line.EndSec, line.Words?.Select(word => new MusicLyricWordRecord(word.TimeSec, word.Text, word.DurationSec, word.OffsetSec)).ToArray() ?? [])).ToArray(), cached.SourceKey,
                ProviderLabel: cached.ProviderLabel, HasKaraoke: hasKaraoke);
        }
        var installations = sources;
        foreach (var row in ordered)
        {
            MusicLyricLineRecord[] lines = [];
            bool allowOfficial = selectedProviderLabel is null || !selectedProviderLabel.Contains("脚本", StringComparison.Ordinal);
            bool allowScripts = selectedProviderLabel is null || selectedProviderLabel.Contains("脚本", StringComparison.Ordinal);
            if (allowOfficial && row.Platform is ("wy" or "tx" or "kg" or "kw" or "mg"))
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
            if (lines.Length > 0)
            {
                bool hasKaraoke = lines.Any(line => line.Words.Length > 0);
                string providerLabel = MusicSourceRow.PlatformName(row.Platform) + (hasKaraoke ? " · 逐字" : " · 逐行");
                if (hasKaraoke) return await SaveCandidateAsync(song, row.SourceKey, providerLabel, lines, true, !forceRead);
                lineFallback ??= new("ready", lines, row.SourceKey, ProviderLabel: providerLabel);
            }
            if (!allowScripts) continue;
            foreach (var installation in installations.Items.Where(item => item.Enabled))
            {
                if (selectedProviderLabel is not null && selectedProviderLabel.Contains("脚本", StringComparison.Ordinal) &&
                    !selectedProviderLabel.Contains(" · " + installation.Name + " · ", StringComparison.Ordinal)) continue;
                if (installation.Capabilities is { } caps && (!caps.TryGetValue(row.Platform, out var capability) || !capability.SupportsAction("lyric"))) continue;
                JsonElement value;
                try { value = await scripts.InvokeLyricsAsync(installation.InstallationId, row.Platform, song, row.SourceKey); }
                catch (Exception) when (!closed) { continue; }
                string Text(string field) => value.TryGetProperty(field, out var text) ? text.GetString()! : "";
                var scriptLines = value.ValueKind == JsonValueKind.String
                    ? MusicLyricTiming.ParseLinesRecord(value.GetString()!, duration: song.Duration ?? 0)
                    : MusicLyricTiming.ParseLinesRecord(Text("lyric"), Text("tlyric"), song.Duration ?? 0, Text("rlyric"));
                if (scriptLines.Length == 0) continue;
                bool scriptKaraoke = scriptLines.Any(line => line.Words.Length > 0);
                string scriptLabel = MusicSourceRow.PlatformName(row.Platform) + " · " + installation.Name + " · 脚本" + (scriptKaraoke ? " · 逐字" : " · 逐行");
                if (scriptKaraoke) return await SaveCandidateAsync(song, row.SourceKey, scriptLabel, scriptLines, true, !forceRead);
                lineFallback ??= new("ready", scriptLines, row.SourceKey, ProviderLabel: scriptLabel);
            }
        }
        if (lineFallback is { } fallback)
        {
            if (!forceRead)
                await cache.SaveAsync(song.SongId, fallback.SourceKey!, fallback.ProviderLabel!, fallback.Lines.Select(line => new CachedLyricLine(line.TimeSec, line.Text,
                    line.Translation, line.Romanization, line.EndSec, line.Words.Select(word => new CachedLyricWord(word.TimeSec, word.Text, word.DurationSec, word.OffsetSec)).ToArray())).ToArray());
            return fallback;
        }
        return new("none", []);
    }
    internal async Task<IReadOnlyList<MusicLyricCandidateResult>> GetCandidatesAsync(MusicSongRecord song)
    {
        var policy = await preferences.GetMetadataPolicyAsync();
        MusicScriptSourceSnapshot sources;
        try { sources = await scripts.ListSourcesAsync(); }
        catch (Exception error) when (error is not OperationCanceledException) { sources = new MusicScriptSourceSnapshot(0, []); }
        var ordered = policy.Platforms.Concat(policy.Enabled.Except(policy.Platforms)).Where(policy.Enabled.Contains)
            .SelectMany(name => song.Sources.Where(item => item.Platform == name)).ToArray();
        var candidates = new List<MusicLyricCandidateResult>();
        foreach (var row in ordered)
        {
            if (row.Platform is "wy" or "tx" or "kg" or "kw" or "mg")
            {
                var result = await LookupAsync(song, row.SourceKey,
                    MusicSourceRow.PlatformName(row.Platform) + " · 逐行", forceRead: true);
                if (result.State == "ready") candidates.Add(new(row.SourceKey, result.ProviderLabel!, result.HasKaraoke));
            }
            foreach (var installation in sources.Items.Where(item => item.Enabled))
            {
                if (installation.Capabilities is { } capabilities &&
                    (!capabilities.TryGetValue(row.Platform, out var capability) || !capability.SupportsAction("lyric"))) continue;
                var result = await LookupAsync(song, row.SourceKey,
                    MusicSourceRow.PlatformName(row.Platform) + " · " + installation.Name + " · 脚本", forceRead: true);
                if (result.State == "ready") candidates.Add(new(row.SourceKey, result.ProviderLabel!, result.HasKaraoke));
            }
        }
        return candidates;
    }
    private async Task<MusicLyricLookupResult> SaveCandidateAsync(MusicSongRecord song, string sourceKey,
        string providerLabel, MusicLyricLineRecord[] lines, bool hasKaraoke, bool persist)
    {
        if (persist)
            await cache.SaveAsync(song.SongId, sourceKey, providerLabel, lines.Select(line => new CachedLyricLine(line.TimeSec, line.Text,
                line.Translation, line.Romanization, line.EndSec, line.Words.Select(word => new CachedLyricWord(word.TimeSec,
                    word.Text, word.DurationSec, word.OffsetSec)).ToArray())).ToArray());
        return new("ready", lines, sourceKey, ProviderLabel: providerLabel, HasKaraoke: hasKaraoke);
    }
    internal object GetCacheStats() => new { inFlightCount = reads.Count, closed };
    internal Task TouchAsync(string songId, long confirmedAtMs) => cache.TouchAsync(songId, confirmedAtMs);
    internal async Task InvalidateAsync(string? platform = null)
    {
        await DrainAsync();
        await cache.ClearAllAsync();
    }
    internal Task DrainAsync() => Task.WhenAll(reads.Values.Where(item => item.IsValueCreated).Select(item => item.Value));
    public async ValueTask DisposeAsync() { closed = true; await DrainAsync(); }
}
