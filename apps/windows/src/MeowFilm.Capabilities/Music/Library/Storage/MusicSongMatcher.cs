using System.Collections.Concurrent;
using System.Text.Json;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities.Library;

/// <summary>Semantic match flights adopt recordings into the sole song repository.</summary>
internal sealed class MusicSongMatcher(MusicSongService songs, MusicSongMatchStore store,
    MusicPlatformCatalog catalog) : IDisposable
{
    internal const long Freshness = 7L * 86400000, NotFoundRetry = 86400000;
    private readonly ConcurrentDictionary<(string Song, string Platform, string Query), Lazy<Task<MatchResult>>> flights = new();
    private readonly ConcurrentDictionary<(string Song, string Platform), SongMatchPlatformState> states = new();
    private readonly ConcurrentDictionary<string, byte> dirtySongs = new(StringComparer.Ordinal);
    private readonly HashSet<string> persistedSongs = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim storage = new(1, 1);
    private readonly object gate = new();
    private readonly Dictionary<Task, string> active = [];
    private bool loaded, closed;
    internal sealed record MatchResult(MusicSongRecord Song, string? Error = null);
    internal static string Query(MusicSongRecord song) => NativeMusicSong.NormalText((song.Title + " " + song.Artist).Trim());
    internal async Task InitializeAsync(CancellationToken token)
    {
        await storage.WaitAsync(token).ConfigureAwait(false);
        try
        {
            if (loaded) return;
            var saved = await store.ReadAsync(token).ConfigureAwait(false);
            var collected = await songs.ReadCollectedSongIdsAsync(saved.Select(item => item.SongId).ToArray(), token).ConfigureAwait(false);
            foreach (var item in saved.Where(item => collected.Contains(item.SongId)))
            {
                persistedSongs.Add(item.SongId);
                foreach (var row in item.Platforms) states[(item.SongId, row.Key)] = row.Value;
            }
            await store.ApplyChangesAsync([], saved.Where(item => !collected.Contains(item.SongId)).Select(item => item.SongId).ToArray(), token).ConfigureAwait(false);
            loaded = true;
        }
        finally { storage.Release(); }
    }
    internal Task<MatchResult> MatchAsync(MusicSongRecord song, string platform, string context,
        CancellationToken token = default, bool contentFailed = false)
    {
        token.ThrowIfCancellationRequested();
        Task<MatchResult> work;
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(closed, this);
            async Task<MatchResult> Run()
            {
                await Task.Yield();
                return await MatchCoreAsync(song, platform, context, contentFailed, token).ConfigureAwait(false);
            }
            work = Run(); active.Add(work, platform);
        }
        _ = work.ContinueWith(done => { _ = done.Exception; lock (gate) active.Remove(work); },
            CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        return work.WaitAsync(token);
    }
    private async Task<MatchResult> MatchCoreAsync(MusicSongRecord song, string platform, string context, bool contentFailed,
        CancellationToken caller)
    {
        var token = CancellationToken.None;
        await InitializeAsync(token).ConfigureAwait(false);
        song = (await songs.AdoptSongsAsync([song], durable: false, token: token).ConfigureAwait(false))[0];
        string query = Query(song);
        var status = states.GetValueOrDefault((song.SongId, platform));
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        if (song.Sources.Any(row => row.Platform == platform) && !contentFailed ||
            status is { State: "notFound" } && status.Context == context && status.Query == query && now - status.CheckedAt < NotFoundRetry ||
            contentFailed && status?.MatchedAt is { } at && now - at < Freshness)
            return new(song);
        var key = (song.SongId, platform, query);
        var original = song;
        Lazy<Task<MatchResult>> proposed = null!;
        proposed = new(async () =>
        {
            try { return await RunAsync(original, platform, context, caller).ConfigureAwait(false); }
            finally { flights.TryRemove(new(key, proposed)); }
        }, LazyThreadSafetyMode.ExecutionAndPublication);
        var flight = flights.GetOrAdd(key, proposed);
        return await flight.Value.WaitAsync(token).ConfigureAwait(false);
    }
    private async Task<MatchResult> RunAsync(MusicSongRecord song, string platform, string context, CancellationToken caller)
    {
        string? error = null;
        try
        {
            var page = await catalog.SearchAsync(new(platform, Query(song)), CancellationToken.None).ConfigureAwait(false);
            var candidates = page.GetProperty("items").EnumerateArray().Select(item =>
                MusicNodeSongCodec.ReadSong(item.TryGetProperty("song", out var nested) ? nested : item)).ToArray();
            await songs.AdoptSongsAsync(candidates, durable: false, token: CancellationToken.None).ConfigureAwait(false);
        }
        catch (MusicPlatformException failure) { error = failure.Code; }
        catch (OperationCanceledException) when (!caller.IsCancellationRequested) { error = "CANCELLED"; }
        catch (JsonException) when (!caller.IsCancellationRequested) { error = "INVALID_RESPONSE"; }
        var known = (await songs.ReadSongAsync(song.SongId).ConfigureAwait(false))!;
        bool found = known.Sources.Any(row => row.Platform == platform);
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var previous = states.GetValueOrDefault((song.SongId, platform));
        states[(song.SongId, platform)] = new(error is not null ? "failed" : found ? "matched" : "notFound", now,
            context, Query(song), error ?? "", found ? now : previous?.MatchedAt);
        dirtySongs[song.SongId] = 0;
        await PersistSongsAsync([song.SongId], CancellationToken.None).ConfigureAwait(false);
        return new(known, error);
    }
    internal async Task InvalidateAsync(string platform)
    {
        try
        {
            Task[] pending;
            lock (gate) pending = active.Where(item => item.Value == platform).Select(item => item.Key).ToArray();
            await Task.WhenAll(pending).ConfigureAwait(false);
        }
        finally
        {
            var affected = new HashSet<string>(StringComparer.Ordinal);
            foreach (var key in states.Keys.Where(key => key.Platform == platform))
                if (states.TryRemove(key, out _))
                {
                    affected.Add(key.Song);
                    dirtySongs[key.Song] = 0;
                }
            if (affected.Count > 0)
                await PersistSongsAsync(affected.ToArray(), CancellationToken.None).ConfigureAwait(false);
        }
    }
    private async Task PersistSongsAsync(string[] songIds, CancellationToken token)
    {
        if (songIds.Length == 0) return;
        await storage.WaitAsync(token).ConfigureAwait(false);
        try
        {
            var collected = await songs.ReadCollectedSongIdsAsync(songIds, token).ConfigureAwait(false);
            var updated = new List<SongMatchRecord>();
            var removed = new List<string>();
            foreach (string songId in songIds)
            {
                if (!collected.Contains(songId))
                {
                    if (persistedSongs.Contains(songId)) removed.Add(songId);
                    continue;
                }
                var platforms = new Dictionary<string, SongMatchPlatformState>(StringComparer.Ordinal);
                foreach (var pair in states)
                    if (pair.Key.Song == songId) platforms[pair.Key.Platform] = pair.Value;
                if (platforms.Count > 0) updated.Add(new SongMatchRecord(songId, platforms));
                else if (persistedSongs.Contains(songId)) removed.Add(songId);
            }
            if (updated.Count > 0 || removed.Count > 0)
                await store.ApplyChangesAsync(updated, removed, token).ConfigureAwait(false);
            foreach (var item in updated)
            {
                persistedSongs.Add(item.SongId);
                dirtySongs.TryRemove(item.SongId, out _);
            }
            foreach (var songId in removed)
            {
                persistedSongs.Remove(songId);
                dirtySongs.TryRemove(songId, out _);
            }
        }
        finally { storage.Release(); }
    }
    internal async Task PersistAsync(CancellationToken token)
    {
        await storage.WaitAsync(token).ConfigureAwait(false);
        try
        {
            var groups = states.ToArray().GroupBy(pair => pair.Key.Song)
                .ToDictionary(group => group.Key, group => group.ToDictionary(pair => pair.Key.Platform, pair => pair.Value), StringComparer.Ordinal);
            var candidateIds = groups.Keys.Union(persistedSongs, StringComparer.Ordinal).ToArray();
            if (candidateIds.Length == 0) return;
            var collected = await songs.ReadCollectedSongIdsAsync(candidateIds, token).ConfigureAwait(false);
            var updated = new List<SongMatchRecord>();
            var removed = new List<string>();
            foreach (var (songId, platforms) in groups)
            {
                if (collected.Contains(songId) && (dirtySongs.ContainsKey(songId) || !persistedSongs.Contains(songId)))
                    updated.Add(new SongMatchRecord(songId, platforms));
            }
            foreach (string songId in persistedSongs)
            {
                if (!collected.Contains(songId) || !groups.ContainsKey(songId))
                    removed.Add(songId);
            }
            if (updated.Count > 0 || removed.Count > 0)
                await store.ApplyChangesAsync(updated, removed, token).ConfigureAwait(false);
            foreach (var item in updated)
            {
                persistedSongs.Add(item.SongId);
                dirtySongs.TryRemove(item.SongId, out _);
            }
            foreach (var songId in removed)
            {
                persistedSongs.Remove(songId);
                dirtySongs.TryRemove(songId, out _);
            }
        }
        finally { storage.Release(); }
    }
    internal async Task ClearAsync(CancellationToken token)
    {
        Task[] pending;
        lock (gate) pending = active.Keys.ToArray();
        await Task.WhenAll(pending).ConfigureAwait(false);
        await storage.WaitAsync(token).ConfigureAwait(false);
        try { states.Clear(); persistedSongs.Clear(); dirtySongs.Clear(); await store.ClearAsync(token).ConfigureAwait(false); }
        finally { storage.Release(); }
    }
    internal Task<(int SongCount, long StoredBytes, long MaximumBytes)> GetStatsAsync(CancellationToken token = default) => store.GetStatsAsync(token);
    internal async Task DrainAsync()
    {
        Task[] pending;
        lock (gate) { closed = true; pending = active.Keys.ToArray(); }
        await Task.WhenAll(pending).ConfigureAwait(false);
        if (loaded || !states.IsEmpty) await PersistAsync(CancellationToken.None).ConfigureAwait(false);
    }
    public void Dispose() { closed = true; store.Dispose(); storage.Dispose(); }
}
