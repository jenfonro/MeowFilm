using System.Collections.Concurrent;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.PlaybackCache;

namespace MeowFilm.Capabilities;

/// <summary>Owns candidate observations and the progressive stream, independently of pause and view lifetime.</summary>
internal sealed class MusicSourceSession(MusicSongRecord song, MusicQualitySettingsResult policy,
    MusicTierCandidates[] tiers, Func<Task<(MusicSongRecord Song, MusicTierCandidates[] Tiers)>>? discoverMissing = null,
    Action<string>? markPlatformRateLimited = null, IReadOnlySet<string>? skipKeys = null) : IAsyncDisposable
{
    internal MusicSongRecord Song { get; private set; } = song;
    private MusicTierCandidates[] activeTiers = tiers;
    private Task<(MusicSongRecord Song, MusicTierCandidates[] Tiers)>? discoveryFlight;
    private readonly object discoveryGate = new();
    internal MusicQualitySettingsResult Policy { get; } = policy;
    internal readonly ConcurrentDictionary<string, ResolvedMusic> Resolved = new(StringComparer.Ordinal);
    internal readonly ConcurrentDictionary<string, string> Failures = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<(string Key, bool Cached), Lazy<Task<ResolvedMusic>>> flights = new();
    private readonly ConcurrentDictionary<Task, byte> probes = new();
    private readonly ConcurrentDictionary<Task, byte> streams = new();
    private readonly ConcurrentDictionary<(string Key, bool Cached), byte> rejected = new();
    private readonly ConcurrentDictionary<string, byte> excludedSourceKeys = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, byte> excludedProviders = new(StringComparer.Ordinal);
    private MusicAudioFileCache.PreparedFile? prepared;
    private int exploredTierCount;
    private volatile bool retired;
    internal event Action<Exception>? Failed;
    internal event Action? CandidateResolved;
    internal bool IsActive => !retired;
    internal bool HasMoreTiers
    {
        get
        {
            if (retired) return false;
            for (int tierIndex = exploredTierCount; tierIndex < activeTiers.Length; tierIndex++)
            {
                var tier = activeTiers[tierIndex];
                if (FilterEligible(tier.Cached, skipAttempted: true).Length > 0 ||
                    FilterEligible(tier.Live, skipAttempted: true).Length > 0) return true;
            }
            return false;
        }
    }
    internal MusicAudioFileCache.PreparedFile? PreparedFile => prepared;
    internal void Own(MusicAudioFileCache.PreparedFile value)
    {
        streams.TryAdd(value.Work, 0);
        Interlocked.Exchange(ref prepared, value)?.Dispose();
        if (retired) Interlocked.Exchange(ref prepared, null)?.Dispose();
    }
    internal void Reject(ResolvedMusic media)
    {
        rejected.TryAdd((media.Candidate.Key, media.Candidate.Cached), 0);
    }
    internal async Task<ResolvedMusic> ResolveAsync(string? selectedKey = null, bool collect = false, CancellationToken cancellationToken = default)
    {
        for (int tierIndex = 0; tierIndex < activeTiers.Length; tierIndex++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (await ProbeTierCandidatesAsync(FilterEligible(activeTiers[tierIndex].Cached, skipAttempted: false), selectedKey, collect, cancellationToken) is { } cached) return cached;
            if (await ProbeTierCandidatesAsync(FilterEligible(activeTiers[tierIndex].Live, skipAttempted: false), selectedKey, collect, cancellationToken) is { } live) return live;
            if (discoverMissing is not null)
            {
                lock (discoveryGate)
                {
                    discoveryFlight ??= discoverMissing();
                }
                var discovered = await discoveryFlight.WaitAsync(cancellationToken);
                Song = discovered.Song; activeTiers = discovered.Tiers;
                if (await ProbeTierCandidatesAsync(FilterEligible(activeTiers[tierIndex].Live, skipAttempted: true), selectedKey, collect, cancellationToken) is { } added) return added;
            }
        }
        if (collect && Resolved.Values.FirstOrDefault(item => !rejected.ContainsKey((item.Candidate.Key, item.Candidate.Cached)) &&
            !excludedSourceKeys.ContainsKey(item.Candidate.SourceKey) && !excludedProviders.ContainsKey(item.Candidate.Provider)) is { } available) return available;
        var allCodes = Failures.Values.ToArray();
        var codes = allCodes.Where(code => code != "RATE_LIMITED").ToArray();
        string exhaustionCode = allCodes.Length > 0 && allCodes.All(c => c == "RATE_LIMITED") ? "RATE_LIMITED"
            : codes.Any(c => c is "TRIAL_ONLY" or "VIP_REQUIRED" or "PLAYBACK_RESTRICTED") ? "TRIAL_ONLY"
            : codes.Length > 0 && codes.All(c => c == "AUTH_REQUIRED") ? "AUTH_REQUIRED"
            : codes.Length > 0 && codes.All(c => c == "VERIFICATION_REQUIRED") ? "VERIFICATION_REQUIRED"
            : codes.Length > 0 && codes.All(c => c is "NETWORK_ERROR" or "TIMEOUT")
                ? codes.Contains("TIMEOUT") ? "TIMEOUT" : "NETWORK_ERROR"
            : codes.Length > 0 && codes.All(c => c == "UPSTREAM_ERROR") ? "UPSTREAM_ERROR"
            : "PLAYBACK_UNAVAILABLE";
        throw new MusicOperationException(exhaustionCode);
    }
    private MusicAudioCandidate[] FilterEligible(MusicAudioCandidate[] tier, bool skipAttempted) =>
        tier.Where(item => !rejected.ContainsKey((item.Key, item.Cached)) &&
            !excludedSourceKeys.ContainsKey(item.SourceKey) && !excludedProviders.ContainsKey(item.Provider) &&
            (item.Cached
                ? !skipAttempted || !flights.ContainsKey((item.Key, true))
                : !Resolved.ContainsKey(item.Key) && skipKeys?.Contains(item.Key) != true &&
                  (!skipAttempted || !flights.ContainsKey((item.Key, false))))).ToArray();
    private async Task<ResolvedMusic?> ProbeTierCandidatesAsync(MusicAudioCandidate[] candidates, string? selectedKey, bool collect, CancellationToken cancellationToken = default)
    {
        if (selectedKey is not null) candidates = candidates.Where(item => selectedKey == item.Key).ToArray();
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
                    var result = await flights.GetOrAdd((candidate.Key, candidate.Cached), _ => new(() => Resolve(candidate),
                        LazyThreadSafetyMode.ExecutionAndPublication)).Value;
                    if (!excludedSourceKeys.ContainsKey(candidate.SourceKey) && !excludedProviders.ContainsKey(candidate.Provider))
                        first.TrySetResult(result);
                }
                catch (Exception error) when (MusicErrors.ErrorCode(error) is { } code && code is not
                    ("CLOSED" or "STORAGE_UNAVAILABLE" or "CORRUPT_STORAGE"))
                {
                    Failures[candidate.Key] = code;
                    if (code == "RATE_LIMITED" && candidate.Provider == "official")
                        markPlatformRateLimited?.Invoke(candidate.Platform);
                }
            }
        }
        async Task<ResolvedMusic> Resolve(MusicAudioCandidate candidate)
        {
            var result = await candidate.Resolve();
            if (!excludedSourceKeys.ContainsKey(candidate.SourceKey) && !excludedProviders.ContainsKey(candidate.Provider))
            {
                Resolved[candidate.Key] = result;
                CandidateResolved?.Invoke();
            }
            return result;
        }
        var completed = Task.WhenAll(Enumerable.Range(0, Math.Min(3, candidates.Length)).Select(_ => Probe()));
        probes.TryAdd(completed, 0);
        var canceled = Task.Delay(Timeout.Infinite, cancellationToken);
        var winner = await Task.WhenAny(first.Task, completed, canceled);
        if (winner == canceled) cancellationToken.ThrowIfCancellationRequested();
        if (!collect && winner == first.Task)
        {
            _ = ObserveRemainingAsync(completed);
            return await first.Task;
        }
        await completed;
        if (!collect && first.Task.IsCompletedSuccessfully) return await first.Task;
        if (retired) throw new OperationCanceledException();
        return null;
    }
    internal async Task<bool> ExploreNextTierAsync(Func<ResolvedMusic, bool>? countsAsNew = null)
    {
        while (!retired && exploredTierCount < activeTiers.Length)
        {
            var tier = activeTiers[exploredTierCount++];
            var cached = FilterEligible(tier.Cached, skipAttempted: true);
            var live = FilterEligible(tier.Live, skipAttempted: true);
            if (cached.Length == 0 && live.Length == 0) continue;
            var before = Resolved.Keys.ToHashSet(StringComparer.Ordinal);
            if (cached.Length > 0) await ProbeTierCandidatesAsync(cached, null, collect: true);
            if (!retired && live.Length > 0) await ProbeTierCandidatesAsync(live, null, collect: true);
            bool produced = Resolved.Values.Any(item => !before.Contains(item.Candidate.Key) &&
                !excludedSourceKeys.ContainsKey(item.Candidate.SourceKey) &&
                !excludedProviders.ContainsKey(item.Candidate.Provider) &&
                (countsAsNew is null || countsAsNew(item)));
            if (produced) return true;
        }
        return false;
    }
    private async Task ObserveRemainingAsync(Task pending)
    {
        try { await pending; }
        catch (Exception error) { Failed?.Invoke(error); }
    }
    internal Task DrainProbesAsync() => Task.WhenAll(probes.Keys);
    internal void RemoveBySourceKey(string sourceKey)
    {
        excludedSourceKeys.TryAdd(sourceKey, 0);
        foreach (var item in Resolved.Where(item => item.Value.Candidate.SourceKey == sourceKey).Select(item => item.Key).ToArray()) Resolved.TryRemove(item, out _);
    }
    internal void RemoveByProvider(string provider)
    {
        excludedProviders.TryAdd(provider, 0);
        foreach (var item in Resolved.Where(item => item.Value.Candidate.Provider == provider).Select(item => item.Key).ToArray()) Resolved.TryRemove(item, out _);
    }
    internal async Task DrainAsync()
    {
        if (discoveryFlight is not null) await discoveryFlight;
        await DrainProbesAsync();
        await Task.WhenAll(streams.Keys);
    }
    public ValueTask DisposeAsync()
    {
        retired = true;
        Interlocked.Exchange(ref prepared, null)?.Dispose();
        return ValueTask.CompletedTask;
    }
}
