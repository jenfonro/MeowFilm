using System.Collections.Concurrent;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.PlaybackCache;

namespace MeowFilm.Capabilities;

/// <summary>Owns candidate observations and the progressive stream, independently of pause and view lifetime.</summary>
internal sealed class MusicSourceSession(MusicSongRecord song, MusicQualitySettingsResult policy,
    MusicTierCandidates[] tiers, Func<Task<(MusicSongRecord Song, MusicTierCandidates[] Tiers)>>? discoverMissing = null,
    Func<Task<MusicSourceSession>>? complete = null) : IAsyncDisposable
{
    private MusicSourceSession? completed;
    private Task<MusicSourceSession>? completion;
    internal MusicSongRecord Song { get; private set; } = song;
    private MusicTierCandidates[] activeTiers = tiers;
    private Task<(MusicSongRecord Song, MusicTierCandidates[] Tiers)>? discoveryFlight;
    private readonly object discoveryGate = new();
    internal MusicQualitySettingsResult Policy { get; } = policy;
    internal readonly ConcurrentDictionary<string, ResolvedMusic> Resolved = new(StringComparer.Ordinal);
    internal readonly ConcurrentDictionary<string, string> Failures = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Lazy<Task<ResolvedMusic>>> flights = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<Task, byte> probes = new();
    private readonly ConcurrentDictionary<Task, byte> streams = new();
    private readonly ConcurrentDictionary<string, byte> rejected = new(StringComparer.Ordinal);
    private MusicAudioFileCache.PreparedFile? prepared;
    private volatile bool retired;
    internal event Action<Exception>? Failed;
    internal bool IsActive => !retired;
    internal MusicAudioFileCache.PreparedFile? PreparedFile => prepared;
    internal void Own(MusicAudioFileCache.PreparedFile value)
    {
        streams.TryAdd(value.Work, 0);
        Interlocked.Exchange(ref prepared, value)?.Dispose();
        if (retired) Interlocked.Exchange(ref prepared, null)?.Dispose();
    }
    internal void Reject(ResolvedMusic media)
    {
        rejected.TryAdd(media.Candidate.Key, 0);
        completed?.Reject(media);
    }
    internal async Task<ResolvedMusic> ResolveAsync(string? selectedKey = null, bool collect = false)
    {
        async Task<ResolvedMusic?> ProbeCandidates(MusicAudioCandidate[] tier)
        {
            var candidates = tier.Where(item => !rejected.ContainsKey(item.Key) &&
                (selectedKey is null || selectedKey == item.Key)).ToArray();
            var first = new TaskCompletionSource<ResolvedMusic>(TaskCreationOptions.RunContinuationsAsynchronously);
            int cursor = -1;
            async Task Probe()
            {
                while (!retired && (collect || !first.Task.IsCompleted))
                {
                    int index = Interlocked.Increment(ref cursor);
                    if (index >= candidates.Length) return;
                    var candidate = candidates[index];
                    try
                    {
                        var result = await flights.GetOrAdd(candidate.Key, _ => new(() => Resolve(candidate),
                            LazyThreadSafetyMode.ExecutionAndPublication)).Value;
                        first.TrySetResult(result);
                    }
                    catch (Exception error) when (MusicErrors.ErrorCode(error) is { } code && code is not
                        ("CLOSED" or "STORAGE_UNAVAILABLE" or "CORRUPT_STORAGE"))
                    { Failures[candidate.Key] = code; }
                }
            }
            async Task<ResolvedMusic> Resolve(MusicAudioCandidate candidate)
            {
                var result = await candidate.Resolve();
                Resolved[candidate.Key] = result;
                return result;
            }
            var completed = Task.WhenAll(Enumerable.Range(0, Math.Min(3, candidates.Length)).Select(_ => Probe()));
            probes.TryAdd(completed, 0);
            if (!collect && await Task.WhenAny(first.Task, completed) == first.Task)
            {
                _ = ObserveRemainingAsync(completed);
                return await first.Task;
            }
            await completed;
            if (!collect && first.Task.IsCompletedSuccessfully) return await first.Task;
            if (retired) throw new OperationCanceledException();
            return null;
        }
        for (int tierIndex = 0; tierIndex < activeTiers.Length; tierIndex++)
        {
            if (await ProbeCandidates(activeTiers[tierIndex].Cached) is { } cached) return cached;
            if (await ProbeCandidates(activeTiers[tierIndex].Live) is { } live) return live;
            if (discoverMissing is not null)
            {
                lock (discoveryGate)
                {
                    discoveryFlight ??= discoverMissing();
                }
                var discovered = await discoveryFlight;
                Song = discovered.Song; activeTiers = discovered.Tiers;
                if (await ProbeCandidates(activeTiers[tierIndex].Live.Where(candidate => !flights.ContainsKey(candidate.Key)).ToArray()) is { } added) return added;
            }
        }
        if (collect && Resolved.Values.FirstOrDefault(item => !rejected.ContainsKey(item.Candidate.Key)) is { } available) return available;
        if (!retired && complete is not null)
        {
            completed ??= await (completion ??= complete());
            if (retired) { await completed.DisposeAsync(); throw new OperationCanceledException(); }
            foreach (var key in rejected.Keys) completed.rejected.TryAdd(key, 0);
            var result = await completed.ResolveAsync(selectedKey, collect);
            foreach (var row in completed.Resolved) Resolved[row.Key] = row.Value;
            return result;
        }
        throw new MusicOperationException(Failures.Values.FirstOrDefault() ?? "PLAYBACK_UNAVAILABLE");
    }
    private async Task ObserveRemainingAsync(Task pending)
    {
        try { await pending; }
        catch (Exception error) { Failed?.Invoke(error); }
    }
    internal Task DrainProbesAsync() => Task.WhenAll(probes.Keys);
    internal async Task DrainAsync()
    {
        if (discoveryFlight is not null) await discoveryFlight;
        await DrainProbesAsync();
        await Task.WhenAll(streams.Keys);
        if (completion is not null)
        {
            var child = await completion;
            await child.DrainAsync();
        }
    }
    public ValueTask DisposeAsync()
    {
        retired = true;
        Interlocked.Exchange(ref prepared, null)?.Dispose();
        if (completed is not null) return completed.DisposeAsync();
        return ValueTask.CompletedTask;
    }
}
