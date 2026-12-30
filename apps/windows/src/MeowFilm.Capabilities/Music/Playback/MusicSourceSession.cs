using System.Collections.Concurrent;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.PlaybackCache;

namespace MeowFilm.Capabilities;

/// <summary>Owns candidate observations and the progressive stream, independently of pause and view lifetime.</summary>
internal sealed class MusicSourceSession(MusicSongRecord song, MusicQualitySettingsResult policy,
    MusicTierCandidates[] tiers, MusicTierCandidates[] browseTiers,
    Func<bool, Func<bool>, MusicSourceSession, Task<(MusicSongRecord Song, MusicTierCandidates[] Tiers, MusicTierCandidates[] BrowseTiers, bool CompletedAll)>>? discover = null) : IAsyncDisposable
{
    internal MusicSongRecord Song { get; private set; } = song;
    private MusicTierCandidates[] activeTiers = tiers;
    private MusicTierCandidates[] activeBrowseTiers = browseTiers;
    private readonly SemaphoreSlim discoveryGate = new(1, 1);
    private readonly SemaphoreSlim browseGate = new(1, 1);
    internal MusicQualitySettingsResult Policy { get; } = policy;
    internal readonly ConcurrentDictionary<string, ResolvedMusic> Resolved = new(StringComparer.Ordinal);
    internal readonly ConcurrentDictionary<string, string> Failures = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, byte> noCopyrightPlatforms = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<(string Key, bool Cached), Lazy<Task<ResolvedMusic>>> flights = new();
    private readonly ConcurrentDictionary<Task, byte> probes = new();
    private readonly ConcurrentDictionary<Task, (string Provider, string Platform)> candidateWork = new();
    private readonly ConcurrentDictionary<Task, byte> discoveries = new();
    private readonly ConcurrentDictionary<Task, MusicAudioFileCache.PreparedFile> streams = new();
    private readonly ConcurrentDictionary<(string Key, bool Cached), byte> rejected = new();
    private readonly ConcurrentDictionary<string, byte> excludedSourceKeys = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, byte> excludedProviders = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, byte> excludedPlatforms = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<(string Provider, string Platform), byte> excludedChannels = new();
    private readonly object admissionGate = new();
    private MusicAudioFileCache.PreparedFile? prepared;
    private int browsedTierCount;
    private bool discoveredMissing;
    private bool discoveredAll;
    private volatile bool retired;
    internal event Action<Exception>? Failed;
    internal event Action? CandidateResolved;
    internal bool IsActive => !retired;
    internal bool IsPlatformExcluded(string platform) => excludedPlatforms.ContainsKey(platform);
    internal void RemoveByProviderAndPlatform(string provider, string platform)
    {
        lock (admissionGate) excludedChannels.TryAdd((MusicExclusionService.NormalizeProvider(provider), platform), 0);
        RemoveExcluded();
    }
    internal bool IsExcluded(MusicAudioCandidate item) => excludedSourceKeys.ContainsKey(item.SourceKey) ||
        excludedProviders.ContainsKey(item.Provider) || excludedPlatforms.ContainsKey(item.Platform) ||
        excludedChannels.ContainsKey((MusicExclusionService.NormalizeProvider(item.Provider), item.Platform));
    private void RemoveExcluded()
    {
        foreach (var item in Resolved.Where(pair => IsExcluded(pair.Value.Candidate)))
        {
            Resolved.TryRemove(item.Key, out _);
            Failures.TryRemove(item.Key + "\0" + true, out _);
            Failures.TryRemove(item.Key + "\0" + false, out _);
        }
    }
    internal bool HasMoreTiers
    {
        get
        {
            if (retired) return false;
            if (discover is not null && !discoveredAll) return true;
            for (int tierIndex = browsedTierCount; tierIndex < activeBrowseTiers.Length; tierIndex++)
            {
                var tier = activeBrowseTiers[tierIndex];
                if (FilterEligible(tier.Cached, skipAttempted: true).Length > 0 ||
                    FilterEligible(tier.Live, skipAttempted: true).Length > 0) return true;
            }
            return false;
        }
    }
    internal MusicAudioFileCache.PreparedFile? PreparedFile => prepared;
    internal void ReleasePrepared() => Interlocked.Exchange(ref prepared, null)?.Dispose();
    internal void Own(MusicAudioFileCache.PreparedFile value)
    {
        TrackStream(value);
        AdoptPrepared(value);
    }
    internal void AdoptPrepared(MusicAudioFileCache.PreparedFile? value)
    {
        Interlocked.Exchange(ref prepared, value)?.Dispose();
        if (retired) ReleasePrepared();
    }
    internal void TrackStream(MusicAudioFileCache.PreparedFile value)
    {
        var work = value.Work;
        streams.TryAdd(work, value);
        _ = work.ContinueWith(t => { streams.TryRemove(work, out _); _ = t.Exception; }, TaskScheduler.Default);
    }
    internal void Reject(ResolvedMusic media)
    {
        rejected.TryAdd((media.Candidate.Key, media.Candidate.Cached), 0);
        if (Resolved.TryGetValue(media.Candidate.Key, out var current) && ReferenceEquals(current, media))
            Resolved.TryRemove(KeyValuePair.Create(media.Candidate.Key, current));
    }
    internal async Task<ResolvedMusic> ResolveAsync(string? selectedKey = null, bool collect = false, CancellationToken cancellationToken = default)
    {
        for (int tierIndex = 0; tierIndex < activeTiers.Length; tierIndex++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (retired) throw new OperationCanceledException();
            if (FindResolved(activeTiers[tierIndex].Cached, selectedKey) is { } cachedResolved) return cachedResolved;
            if (FindResolved(activeTiers[tierIndex].Live, selectedKey) is { } liveResolved) return liveResolved;
            if (await ProbeTierCandidatesAsync(FilterEligible(activeTiers[tierIndex].Cached, skipAttempted: false), selectedKey, collect, cancellationToken) is { } cached) return cached;
            if (await ProbeTierCandidatesAsync(FilterEligible(activeTiers[tierIndex].Live, skipAttempted: false), selectedKey, collect, cancellationToken) is { } live) return live;
            if (discover is not null)
            {
                await DiscoverAsync(includeKnownPlatforms: false, cancellationToken);
                if (await ProbeTierCandidatesAsync(FilterEligible(activeTiers[tierIndex].Live, skipAttempted: true), selectedKey, collect, cancellationToken) is { } added) return added;
            }
        }
        if (collect && Resolved.Values.FirstOrDefault(item => !rejected.ContainsKey((item.Candidate.Key, item.Candidate.Cached)) &&
            !IsExcluded(item.Candidate)) is { } available) return available;
        var allCodes = Failures.Values.ToArray();
        var codes = allCodes.Where(code => code != "RATE_LIMITED").ToArray();
        if (Song.Sources.FirstOrDefault()?.Platform is { Length: > 0 } primaryPlatform &&
            noCopyrightPlatforms.ContainsKey(primaryPlatform))
            throw new MusicNoCopyrightException(primaryPlatform);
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
    private ResolvedMusic? FindResolved(MusicAudioCandidate[] tier, string? selectedKey) => tier
        .Where(item => (selectedKey is null || selectedKey == item.Key) && Resolved.ContainsKey(item.Key))
        .Select(item => Resolved.TryGetValue(item.Key, out var resolved) ? resolved : null)
        .FirstOrDefault(item => item is not null && !rejected.ContainsKey((item.Candidate.Key, item.Candidate.Cached)) &&
            !IsExcluded(item.Candidate));

    private MusicAudioCandidate[] FilterEligible(MusicAudioCandidate[] tier, bool skipAttempted) =>
        tier.Where(item => !rejected.ContainsKey((item.Key, item.Cached)) &&
            !IsExcluded(item) &&
            (item.Cached
                ? !skipAttempted || !flights.ContainsKey((item.Key, true))
                : !Resolved.ContainsKey(item.Key) &&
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
                    Task<ResolvedMusic>? flight;
                    lock (admissionGate)
                    {
                        if (retired || cancellationToken.IsCancellationRequested) return;
                        if (IsExcluded(candidate)) continue;
                        flight = flights.GetOrAdd((candidate.Key, candidate.Cached), _ => new(() => Resolve(candidate),
                            LazyThreadSafetyMode.ExecutionAndPublication)).Value;
                        candidateWork.TryAdd(flight, (candidate.Provider, candidate.Platform));
                    }
                    var result = await flight;
                    if (!IsExcluded(candidate))
                        first.TrySetResult(result);
                }
                catch (Exception error) when (MusicErrors.ErrorCode(error) is { } code && code is not
                    ("CLOSED" or "STORAGE_UNAVAILABLE" or "CORRUPT_STORAGE"))
                {
                    Failures[$"{candidate.Key}\0{candidate.Cached}"] = code;
                    if (code == "NO_COPYRIGHT") noCopyrightPlatforms.TryAdd(candidate.Platform, 0);
                }
                finally
                {
                    if (flights.TryGetValue((candidate.Key, candidate.Cached), out var flight) &&
                        flight.IsValueCreated && flight.Value.IsCompleted)
                        candidateWork.TryRemove(flight.Value, out _);
                }
            }
        }
        async Task<ResolvedMusic> Resolve(MusicAudioCandidate candidate)
        {
            var result = await candidate.Resolve();
            lock (admissionGate)
            {
                if (retired || IsExcluded(candidate)) return result;
                Resolved[candidate.Key] = result;
            }
            CandidateResolved?.Invoke();
            return result;
        }
        var completed = Task.WhenAll(Enumerable.Range(0, Math.Min(3, candidates.Length)).Select(_ => Probe()));
        probes.TryAdd(completed, 0);
        _ = completed.ContinueWith(t => { probes.TryRemove(completed, out _); _ = t.Exception; }, TaskScheduler.Default);
        var canceledSource = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var cancellationRegistration = cancellationToken.Register(() => canceledSource.TrySetResult());
        var canceled = canceledSource.Task;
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
    private async Task DiscoverAsync(bool includeKnownPlatforms, CancellationToken cancellationToken)
    {
        var operation = DiscoverCoreAsync(includeKnownPlatforms, cancellationToken);
        discoveries.TryAdd(operation, 0);
        _ = operation.ContinueWith(t => { discoveries.TryRemove(t, out _); _ = t.Exception; }, TaskScheduler.Default);
        await operation.WaitAsync(cancellationToken);
    }
    private async Task DiscoverCoreAsync(bool includeKnownPlatforms, CancellationToken cancellationToken)
    {
        await discoveryGate.WaitAsync(cancellationToken);
        try
        {
            if (retired || discover is null || (includeKnownPlatforms ? discoveredAll : discoveredMissing)) return;
            Task<(MusicSongRecord Song, MusicTierCandidates[] Tiers, MusicTierCandidates[] BrowseTiers, bool CompletedAll)> flight;
            lock (admissionGate)
            {
                if (retired) return;
                flight = discover(includeKnownPlatforms, () => !retired && !cancellationToken.IsCancellationRequested, this);
            }
            var snapshot = await flight;
            Song = snapshot.Song;
            activeTiers = snapshot.Tiers;
            activeBrowseTiers = snapshot.BrowseTiers;
            if (snapshot.CompletedAll)
            {
                if (includeKnownPlatforms) discoveredAll = true;
                else discoveredMissing = true;
            }
        }
        finally { discoveryGate.Release(); }
    }
    internal async Task<bool> ExploreNextTierAsync(Func<ResolvedMusic, bool>? countsAsNew = null, CancellationToken browseToken = default)
    {
        await browseGate.WaitAsync();
        try
        {
            if (retired || browseToken.IsCancellationRequested) return false;
            await DiscoverAsync(includeKnownPlatforms: true, browseToken);
            while (!retired && !browseToken.IsCancellationRequested && browsedTierCount < activeBrowseTiers.Length)
            {
                int index = browsedTierCount;
                var tier = activeBrowseTiers[index];
                var cached = FilterEligible(tier.Cached, skipAttempted: true);
                var live = FilterEligible(tier.Live, skipAttempted: true);
                if (retired || browseToken.IsCancellationRequested) return false;
                if (cached.Length == 0 && live.Length == 0) { browsedTierCount = index + 1; continue; }
                var before = Resolved.Keys.ToHashSet(StringComparer.Ordinal);
                if (cached.Length > 0) await ProbeTierCandidatesAsync(cached, null, collect: true, browseToken);
                if (!retired && !browseToken.IsCancellationRequested && live.Length > 0) await ProbeTierCandidatesAsync(live, null, collect: true, browseToken);
                if (retired || browseToken.IsCancellationRequested || (discover is not null && !discoveredAll)) return false;
                browsedTierCount = index + 1;
                bool produced = Resolved.Values.Any(item => !before.Contains(item.Candidate.Key) &&
                    !IsExcluded(item.Candidate) &&
                    (countsAsNew is null || countsAsNew(item)));
                if (produced) return true;
            }
            return false;
        }
        finally { browseGate.Release(); }
    }
    private async Task ObserveRemainingAsync(Task pending)
    {
        try { await pending; }
        catch (Exception error) { Failed?.Invoke(error); }
    }
    internal Task DrainProbesAsync() => Task.WhenAll(probes.Keys);
    internal void RemoveBySourceKey(string sourceKey)
    {
        lock (admissionGate) excludedSourceKeys.TryAdd(sourceKey, 0);
        RemoveExcluded();
    }
    internal void RemoveByProvider(string provider)
    {
        lock (admissionGate) excludedProviders.TryAdd(provider, 0);
        RemoveExcluded();
    }
    internal void RemoveByPlatform(string platform)
    {
        lock (admissionGate) excludedPlatforms.TryAdd(platform, 0);
        RemoveExcluded();
    }
    internal async Task DrainProviderAsync(string provider) => await DrainMutationWorkAsync(item => item.Provider == provider);
    internal async Task DrainPlatformAsync(string platform) => await DrainMutationWorkAsync(item => item.Platform == platform);
    private async Task DrainMutationWorkAsync(Func<(string Provider, string Platform), bool> predicate)
    {
        var failures = new List<Exception>();
        try { await Task.WhenAll(discoveries.Keys.ToArray()); }
        catch (Exception error) { failures.Add(error); }
        try { await DrainCandidateWorkAsync(predicate); }
        catch (Exception error) { failures.Add(error); }
        if (failures.Count == 1) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failures[0]).Throw();
        if (failures.Count > 1) throw new AggregateException(failures);
    }
    private async Task DrainCandidateWorkAsync(Func<(string Provider, string Platform), bool> predicate)
    {
        var pending = candidateWork.Where(item => predicate(item.Value)).Select(item => (Task)item.Key).ToArray();
        if (pending.Length > 0) await Task.WhenAll(pending);
    }
    internal async Task DrainAsync()
    {
        var failures = new List<Exception>();
        static bool IsFatalDrainFailure(Exception error, bool isRetired) => error switch
        {
            OperationCanceledException when isRetired => false,
            _ when MusicErrors.ErrorCode(error) is { } code &&
                   code is not ("STORAGE_UNAVAILABLE" or "CORRUPT_STORAGE") => false,
            _ => true
        };
        async Task DrainSetAsync(IEnumerable<Task> tasks)
        {
            foreach (var task in tasks.ToArray())
            {
                try { await task; }
                catch (Exception error)
                {
                    if (IsFatalDrainFailure(error, retired)) failures.Add(error);
                }
            }
        }
        await DrainSetAsync(discoveries.Keys);
        await DrainSetAsync(probes.Keys);
        await DrainSetAsync(candidateWork.Keys);
        await DrainSetAsync(streams.Where(pair => pair.Value.Speculative || pair.Key.IsCompleted).Select(pair => pair.Key));
        if (failures.Count == 1) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failures[0]).Throw();
        if (failures.Count > 1) throw new AggregateException(failures);
    }
    internal void Retire()
    {
        lock (admissionGate) retired = true;
        ReleasePrepared();
    }
    public ValueTask DisposeAsync()
    {
        Retire();
        return ValueTask.CompletedTask;
    }
}
