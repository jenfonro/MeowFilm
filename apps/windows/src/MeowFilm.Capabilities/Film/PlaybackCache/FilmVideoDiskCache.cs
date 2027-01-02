using MeowFilm.Core.Debug;
using MeowFilm.Capabilities;
using Microsoft.Win32.SafeHandles;
using System.Buffers;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;

namespace MeowFilm.Capabilities.Film.PlaybackCache;

internal sealed record FilmVideoSource(Uri Url, IReadOnlyDictionary<string, string> Headers, string RouteKey, Uri? DisplayAddress = null);
internal sealed class FilmVideoUpstreamExpiredException : IOException { }
internal sealed record FilmVideoIdentity(string EntityId, long TotalBytes, string ContentType, string HeadSha256, string TailSha256);
internal sealed record FilmVideoFastStartCandidate(FilmVideoEpisodeEntityRecord Record, FilmVideoIdentity Identity,
    long StartBlock, bool CompleteToTail, bool IsFullyCached = false);
internal enum UpstreamBindingState { Pending, Standby, StandbyDeferred, Active, Expired }

internal sealed class UpstreamBinding(CancellationToken sessionToken, Func<string, CancellationToken, Task<bool>>? onStandbyActivationNeeded)
{
    internal readonly Guid BindingId = Guid.NewGuid();
    internal readonly CancellationTokenSource Session = CancellationTokenSource.CreateLinkedTokenSource(sessionToken);
    internal readonly TaskCompletionSource<FilmVideoSource> Ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal readonly object Gate = new();
    internal UpstreamBindingState State = UpstreamBindingState.Pending;
    internal FilmVideoSource? Source;
    internal bool DownloadTriggered;
    internal int Waiters;
    internal bool Activating;
    internal readonly Func<string, CancellationToken, Task<bool>>? OnStandbyActivationNeeded = onStandbyActivationNeeded;
}

/// <summary>Range-based disk cache, independent of the script runtime lifetime.</summary>
internal sealed class FilmVideoDiskCache : IAsyncDisposable
{
    internal const int ShortVideoPrewarmBlocks = 7;
    private const int StreamReadBufferSize = 256 * 1024;
    private const long TouchThrottleMs = 30_000;
    internal sealed record ShortVideoPausedPosition(string? EntityId, double PositionSeconds, double DurationSeconds);
    private sealed record ShortVideoEvictionContext(Guid SessionId, string TargetId, int CurrentEpisodeOrder,
        int LastSwipeDirection, Dictionary<string, int> EntityEpisodeOrders,
        Dictionary<int, ShortVideoPausedPosition> EpisodePausedPositions, string? ActiveEntityId = null);
    private readonly object shortVideoContextGate = new();
    private ShortVideoEvictionContext? shortVideoEviction;
    internal const int BlockSize = 2 * 1024 * 1024;
    private readonly FilmVideoCacheStore store;
    private readonly string root;
    private readonly HttpClient http = new(new SocketsHttpHandler { AutomaticDecompression = DecompressionMethods.None, ConnectTimeout = TimeSpan.FromSeconds(20) });
    private readonly FilmVideoLoopbackProxy proxy;
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly SemaphoreSlim blockWriteGate = new(1, 1);
    private readonly Dictionary<string, (FilmVideoCacheEntity Entity, FilmVideoSource Source, bool AssociateRoute)> sources = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<(string EntityId, long Index), Lazy<Task<byte[]>>> inflightBlocks = new();
    private readonly ConcurrentDictionary<string, Lazy<Task<FilmVideoSource?>>> inflightRefreshes = new(StringComparer.Ordinal);
    private readonly Dictionary<string, HashSet<long>> coverageByEntity = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Dictionary<long, (string Filename, long ByteLength)>> blockMetaByEntity = new(StringComparer.Ordinal);
    private readonly Dictionary<(string EntityId, long Index), int> readingBlocks = [];
    private readonly ConcurrentDictionary<(string EntityId, long Index), long> lastTouches = new();
    private readonly object coverageGate = new();

    internal sealed class PreparedBlockRead : IDisposable
    {
        private FilmVideoDiskCache? owner;
        internal SafeFileHandle? Handle { get; private set; }
        internal byte[]? MemoryBytes { get; private set; }
        internal string EntityId { get; }
        internal long BlockIndex { get; }

        internal PreparedBlockRead(string entityId, long blockIndex, SafeFileHandle handle, FilmVideoDiskCache owner)
        {
            EntityId = entityId;
            BlockIndex = blockIndex;
            Handle = handle;
            this.owner = owner;
        }

        internal PreparedBlockRead(string entityId, long blockIndex, byte[] bytes)
        {
            EntityId = entityId;
            BlockIndex = blockIndex;
            MemoryBytes = bytes;
        }

        public void Dispose()
        {
            var handle = Handle;
            Handle = null;
            MemoryBytes = null;
            handle?.Dispose();
            var cacheOwner = Interlocked.Exchange(ref owner, null);
            cacheOwner?.ReleaseBlockRead(EntityId, BlockIndex);
        }
    }
    private readonly Dictionary<string, Func<FilmVideoIdentity, FilmVideoSource, int?, CancellationToken, Task<FilmVideoSource?>>> refreshHandlers = new(StringComparer.Ordinal);
    private readonly HashSet<string> expiredEntities = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> failureStatuses = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, UpstreamBinding> upstreamBindings = new(StringComparer.Ordinal);
    private long limitBytes;
    private long? cachedStoredBytes;
    private readonly CancellationTokenSource disposeCts = new();
    private CancellationTokenSource? prefetchCts;
    private Task? prefetchTask;
    private int disposed;
    private sealed record Window(FilmVideoCacheEntity Entity, long Center, long First, long Last,
        long Tail, CancellationToken Playback, bool CompleteToTail)
    {
        internal bool Pins(string id, long index) => id == Entity.EntityId &&
            (index == 0 || index == Tail || (index >= First && index <= Last));
    }
    // gate serializes window transitions. Block writers share the published pins under blockWriteGate.
    private Window? window;

    internal FilmVideoDiskCache(string root, FilmVideoCacheStore store, long limitBytes)
    {
        this.root = root; this.store = store; this.limitBytes = limitBytes;
        Directory.CreateDirectory(root);
        proxy = new FilmVideoLoopbackProxy(this);
    }

    internal bool Enabled => Volatile.Read(ref limitBytes) > 0;

    internal async Task<FilmVideoIdentity> ProbeIdentityAsync(FilmVideoSource source, CancellationToken token = default)
    {
        var head = await FetchRangeAsync(source, 0, 65535, token);
        long total = head.TotalBytes;
        var tailStart = Math.Max(0, total - 65536);
        var tail = await FetchRangeAsync(source, tailStart, total - 1, token);
        var headHash = Convert.ToHexString(SHA256.HashData(head.Bytes)).ToLowerInvariant();
        var tailHash = Convert.ToHexString(SHA256.HashData(tail.Bytes)).ToLowerInvariant();
        var id = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes($"v1:{total}:{headHash}:{tailHash}"))).ToLowerInvariant();
        return new(id, total, head.ContentType, headHash, tailHash);
    }

    internal async Task<FilmVideoIdentity> IdentifyAsync(FilmVideoSource source, CancellationToken token = default,
        bool associateRoute = true)
    {
        var identity = await ProbeIdentityAsync(source, token);
        var entity = new FilmVideoCacheEntity(identity.EntityId, identity.TotalBytes, BlockSize, identity.HeadSha256,
            identity.TailSha256, identity.ContentType, 0, Now(), Now());
        await blockWriteGate.WaitAsync(token);
        try
        {
            if (Enabled)
            {
                await store.SaveEntityAsync(entity, token);
                if (associateRoute) await store.SaveRouteEntityAsync(source.RouteKey, identity.EntityId, token);
            }
            lock (expiredEntities) expiredEntities.Remove(identity.EntityId);
            bool routeAssociated = associateRoute;
            lock (sources)
            {
                if (sources.TryGetValue(identity.EntityId, out var prior)) routeAssociated |= prior.AssociateRoute;
                sources[identity.EntityId] = (entity, source, routeAssociated);
            }
            await WarmCoverageLockedAsync(identity.EntityId, token);
        }
        finally { blockWriteGate.Release(); }
        return identity;
    }

    internal async Task<FilmVideoFastStartCandidate?> TryFindFastStartCandidate(string targetId, string contentKind,
        int season, int episode, int globalEpisode, string? directCandidateId, double positionSeconds,
        double durationSeconds, CancellationToken token = default, string? preferredCandidateId = null,
        FilmPreferences? preferences = null, bool includePartialCandidates = true, long? maxBytes = null)
    {
        if (!Enabled) return null;
        double requestedPosition = double.IsFinite(positionSeconds) && positionSeconds > 0 ? positionSeconds : 0;
        double requestedDuration = double.IsFinite(durationSeconds) && durationSeconds > 0 ? durationSeconds : 0;
        var records = await store.ListEpisodeEntities(targetId, contentKind, season, episode, globalEpisode, directCandidateId, token);
        int QualityRank(FilmVideoEpisodeEntityRecord record)
        {
            string quality = record.QualityKey.ToLowerInvariant();
            return quality switch { "4k" or "2160p" => 0, "1080p" => 1, "720p" => 2, "480p" => 3, _ => int.MaxValue };
        }
        int PanRank(FilmVideoEpisodeEntityRecord record)
        {
            int rank = Array.IndexOf(preferences?.PanOrder ?? [], record.PanProvider);
            return rank >= 0 ? rank : int.MaxValue;
        }
        int KeywordRank(FilmVideoEpisodeEntityRecord record)
        {
            string haystack = $"{record.FileName} {record.FilePath} {record.LineLabel}";
            int rank = Array.FindIndex(preferences?.Keywords ?? [], keyword => haystack.Contains(keyword, StringComparison.OrdinalIgnoreCase));
            return rank >= 0 ? rank : int.MaxValue;
        }
        var orderedRecords = records.OrderBy(record => record, Comparer<FilmVideoEpisodeEntityRecord>.Create((left, right) =>
        {
            bool leftPreferred = left.CandidateId == preferredCandidateId, rightPreferred = right.CandidateId == preferredCandidateId;
            if (leftPreferred != rightPreferred) return leftPreferred ? -1 : 1;
            foreach (string rule in preferences?.RuleOrder ?? [])
            {
                int leftRank = rule switch { "quality" => QualityRank(left), "pan" => PanRank(left), "keyword" => KeywordRank(left), _ => int.MaxValue };
                int rightRank = rule switch { "quality" => QualityRank(right), "pan" => PanRank(right), "keyword" => KeywordRank(right), _ => int.MaxValue };
                if (leftRank != rightRank) return leftRank.CompareTo(rightRank);
            }
            return right.UpdatedAtMs.CompareTo(left.UpdatedAtMs);
        }));
        FilmVideoFastStartCandidate? partial = null;
        foreach (var record in orderedRecords)
        {
            var entity = await WarmCoverageForFastStartAsync(record.EntityId, requestedPosition, requestedDuration,
                record.DurationSec, includePartialCandidates, maxBytes, token);
            if (entity is null || entity.TotalBytes <= 0 || maxBytes is { } max && entity.TotalBytes > max) continue;
            double effectiveDuration = requestedDuration > 0 ? requestedDuration : record.DurationSec > 0 ? record.DurationSec : 0;
            double effectivePosition = requestedPosition > 0 && effectiveDuration > 0 ? Math.Clamp(requestedPosition, 0, effectiveDuration) : 0;
            long startByte = effectiveDuration > 0 && effectivePosition > 0
                ? Math.Min(entity.TotalBytes - 1, Math.Max(0, (long)(entity.TotalBytes * effectivePosition / effectiveDuration)))
                : 0;
            long startBlock = startByte / entity.BlockSizeBytes;
            long tail = (entity.TotalBytes - 1) / entity.BlockSizeBytes;
            HashSet<long> blocks;
            lock (coverageGate) blocks = new HashSet<long>(coverageByEntity.GetValueOrDefault(entity.EntityId) ?? []);
            bool fullyCached = blocks.Count == tail + 1 && Enumerable.Range(0, checked((int)(tail + 1))).All(block => blocks.Contains(block));
            if (maxBytes is { } maxBytesLimit && entity.TotalBytes > maxBytesLimit || !fullyCached && (!includePartialCandidates || partial is not null)) continue;
            if (!fullyCached && (!blocks.Contains(0) || !blocks.Contains(tail) || !blocks.Contains(startBlock))) continue;
            if (!Uri.TryCreate(record.DisplayUrl, UriKind.Absolute, out var fallbackAddress)) continue;
            lock (sources) sources.TryAdd(entity.EntityId, (entity,
                new FilmVideoSource(fallbackAddress, new Dictionary<string, string>(), record.RouteKey), false));
            long contiguous = startBlock;
            while (contiguous < tail && blocks.Contains(contiguous + 1)) contiguous++;
            bool complete = contiguous == tail;
            long cachedBytes = Math.Min(entity.TotalBytes, (contiguous + 1) * entity.BlockSizeBytes) - startByte;
            if (!fullyCached && !complete && cachedBytes < FastStartThreshold(entity.TotalBytes)) continue;
            var candidate = new FilmVideoFastStartCandidate(record, new(entity.EntityId, entity.TotalBytes, entity.ContentType,
                entity.HeadSha256, entity.TailSha256), startBlock, complete, fullyCached);
            if (fullyCached) return candidate;
            partial = candidate;
        }
        return partial;
    }

    internal Task<FilmVideoFastStartCandidate?> TryFindFullyCachedEpisodeEntityAsync(string targetId, string contentKind,
        int season, int episode, int globalEpisode, long? maxBytes, CancellationToken token,
        string? preferredCandidateId = null, FilmPreferences? preferences = null) =>
        TryFindFastStartCandidate(targetId, contentKind, season, episode, globalEpisode, null, 0, 0, token,
            preferredCandidateId, preferences, includePartialCandidates: false, maxBytes: maxBytes);

    private async Task<FilmVideoCacheEntity?> WarmCoverageAsync(string entityId, CancellationToken token)
    {
        await blockWriteGate.WaitAsync(token);
        try
        {
            return await WarmCoverageLockedAsync(entityId, token);
        }
        finally { blockWriteGate.Release(); }
    }

    private async Task<FilmVideoCacheEntity?> WarmCoverageForFastStartAsync(string entityId, double requestedPosition,
        double requestedDuration, double recordDuration, bool includePartialCandidates, long? maxBytes, CancellationToken token)
    {
        await blockWriteGate.WaitAsync(token);
        try
        {
            return await WarmCoverageLockedAsync(entityId, token, requestedPosition, requestedDuration, recordDuration,
                includePartialCandidates, maxBytes);
        }
        finally { blockWriteGate.Release(); }
    }

    private async Task<FilmVideoCacheEntity?> WarmCoverageLockedAsync(string entityId, CancellationToken token,
        double requestedPosition = 0, double requestedDuration = 0, double recordDuration = 0,
        bool includePartialCandidates = true, long? maxBytes = null)
    {
        bool alreadyWarmed;
        lock (coverageGate) alreadyWarmed = coverageByEntity.ContainsKey(entityId);
        if (alreadyWarmed)
        {
            FilmVideoCacheEntity? existingEntity = null;
            lock (sources) if (sources.TryGetValue(entityId, out var prior)) existingEntity = prior.Entity;
            return existingEntity ?? await store.ReadEntityAsync(entityId, token);
        }
        var entity = await store.ReadEntityAsync(entityId, token);
        if (entity is null || entity.TotalBytes <= 0 || (maxBytes is { } max && entity.TotalBytes > max)) return entity;
        long tail = (entity.TotalBytes - 1) / entity.BlockSizeBytes;
        var rows = await store.ReadBlocksAsync(entityId, token);
        bool verifyAll = rows.Count == tail + 1;
        if (!verifyAll && !includePartialCandidates) return null;
        double effectiveDuration = requestedDuration > 0 ? requestedDuration : recordDuration > 0 ? recordDuration : 0;
        double effectivePosition = requestedPosition > 0 && effectiveDuration > 0 ? Math.Clamp(requestedPosition, 0, effectiveDuration) : 0;
        long startByte = effectiveDuration > 0 && effectivePosition > 0
            ? Math.Min(entity.TotalBytes - 1, Math.Max(0, (long)(entity.TotalBytes * effectivePosition / effectiveDuration)))
            : 0;
        long startBlock = startByte / entity.BlockSizeBytes;
        long thresholdEndByte = Math.Min(entity.TotalBytes - 1, startByte + FastStartThreshold(entity.TotalBytes) - 1);
        long thresholdEndBlock = thresholdEndByte / entity.BlockSizeBytes;
        var blocks = new HashSet<long>();
        var meta = new Dictionary<long, (string Filename, long ByteLength)>();
        foreach (var block in rows)
        {
            if (block.BlockIndex < 0 || block.BlockIndex > tail) continue;
            long expected = Math.Min(entity.BlockSizeBytes, entity.TotalBytes - block.BlockIndex * entity.BlockSizeBytes);
            if (block.ByteLength != expected) continue;
            bool mustVerify = verifyAll || block.BlockIndex == 0 || block.BlockIndex == tail ||
                (block.BlockIndex >= startBlock && block.BlockIndex <= thresholdEndBlock);
            if (mustVerify)
            {
                var file = new FileInfo(Path.Combine(root, block.Filename));
                if (!file.Exists || file.Length != block.ByteLength) continue;
            }
            blocks.Add(block.BlockIndex);
            meta[block.BlockIndex] = (block.Filename, block.ByteLength);
        }
        lock (coverageGate)
        {
            coverageByEntity[entityId] = blocks;
            blockMetaByEntity[entityId] = meta;
        }
        return entity;
    }

    internal long? TryGetTotalBytes(string entityId)
    {
        lock (sources) return sources.TryGetValue(entityId, out var source) ? source.Entity.TotalBytes : null;
    }

    internal bool IsFullyCached(string entityId)
    {
        if (!Enabled || TryGetTotalBytes(entityId) is not long total || total <= 0) return false;
        long last = (total - 1) / BlockSize;
        lock (coverageGate) return coverageByEntity.TryGetValue(entityId, out var blocks) &&
            blocks.Count == last + 1 && Enumerable.Range(0, checked((int)(last + 1))).All(block => blocks.Contains(block));
    }

    internal async Task PrefetchBoundedAsync(FilmVideoIdentity identity, FilmVideoSource source,
        int maxBlocks = ShortVideoPrewarmBlocks, CancellationToken token = default)
    {
        var entity = await WarmCoverageAsync(identity.EntityId, token);
        if (!Enabled || entity is null) return;
        long tail = (identity.TotalBytes - 1) / BlockSize;
        for (long block = 0; block <= Math.Min(tail, maxBlocks - 1); block++) await FetchMissingAsync(block);
        if (tail >= maxBlocks) await FetchMissingAsync(tail);

        async Task FetchMissingAsync(long block)
        {
            token.ThrowIfCancellationRequested();
            if (HasBlock(identity.EntityId, block)) return;
            var bytes = await FetchSingleFlightAsync(entity, block, token);
            await SaveBlockAsync(entity, block, bytes, token);
        }
    }

    private static long FastStartThreshold(long totalBytes)
    {
        long mb = 1024L * 1024, gb = 1024L * mb;
        if (totalBytes <= 200 * mb) return Math.Max(4 * mb, Math.Min(16 * mb, (long)(totalBytes * 0.15)));
        if (totalBytes <= 2 * gb) return 24 * mb;
        if (totalBytes <= 10 * gb) return 48 * mb;
        return 80 * mb;
    }

    internal Task RecordEpisodeEntityAsync(FilmVideoEpisodeEntityRecord record, CancellationToken token = default) =>
        store.UpsertEpisodeEntity(record, token);

    internal Task UpdateEpisodeDisplayUrlAsync(string entityId, string routeKey, string displayUrl, CancellationToken token = default) =>
        store.UpdateEpisodeDisplayUrlAsync(entityId, routeKey, displayUrl, token);

    internal Task<Uri> OpenAsync(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token) =>
        proxy.OpenAsync(identity, source, token);

    internal async Task<Uri> OpenPendingAsync(FilmVideoFastStartCandidate candidate, CancellationToken sessionToken,
        Func<string, Uri, CancellationToken, Task>? onRemoteDownloadTriggered,
        Func<string, CancellationToken, Task<bool>>? onStandbyActivationNeeded = null)
    {
        var binding = new UpstreamBinding(sessionToken, onStandbyActivationNeeded);
        if (upstreamBindings.TryGetValue(candidate.Identity.EntityId, out var prior)) prior.Session.Cancel();
        upstreamBindings[candidate.Identity.EntityId] = binding;
        return await proxy.OpenPending(candidate.Identity, binding, onRemoteDownloadTriggered, sessionToken);
    }

    internal void InstallStandbyDeferred(string entityId)
    {
        if (!upstreamBindings.TryGetValue(entityId, out var binding)) return;
        lock (binding.Gate)
        {
            if (binding.State != UpstreamBindingState.Pending) return;
            binding.State = UpstreamBindingState.StandbyDeferred;
            StartDeferredActivation(entityId, binding);
        }
    }

    // Called under binding.Gate. A request that arrived before the metadata-only receipt also starts activation.
    private static void StartDeferredActivation(string entityId, UpstreamBinding binding)
    {
        if (binding.State != UpstreamBindingState.StandbyDeferred || binding.Activating || binding.Waiters == 0) return;
        binding.Activating = true;
        _ = Task.Run(async () =>
        {
            try
            {
                if (binding.OnStandbyActivationNeeded is { } activate && await activate(entityId, binding.Session.Token)) return;
                lock (binding.Gate)
                {
                    binding.State = UpstreamBindingState.Expired;
                    binding.Ready.TrySetException(new FilmVideoUpstreamExpiredException());
                }
            }
            catch (OperationCanceledException) when (binding.Session.IsCancellationRequested) { }
            catch (Exception error)
            {
                lock (binding.Gate)
                {
                    binding.State = UpstreamBindingState.Expired;
                    binding.Ready.TrySetException(error);
                }
            }
        });
    }

    internal void InstallStandbyUpstream(string entityId, FilmVideoSource source)
    {
        if (!upstreamBindings.TryGetValue(entityId, out var binding)) return;
        lock (binding.Gate)
        {
            if (binding.State is UpstreamBindingState.Expired) return;
            binding.Source = source;
            binding.State = UpstreamBindingState.Standby;
            binding.Ready.TrySetResult(source);
        }
    }

    internal void CancelBinding(string entityId)
    {
        if (!upstreamBindings.TryGetValue(entityId, out var binding)) return;
        binding.Session.Cancel();
        lock (binding.Gate)
        {
            binding.State = UpstreamBindingState.Expired;
            binding.Ready.TrySetCanceled(binding.Session.Token);
        }
    }

    internal void ExpireBinding(string entityId)
    {
        if (!upstreamBindings.TryGetValue(entityId, out var binding)) return;
        lock (binding.Gate)
        {
            binding.State = UpstreamBindingState.Expired;
            binding.Ready.TrySetException(new FilmVideoUpstreamExpiredException());
        }
    }

    internal Task SwapUpstream(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token) =>
        HotSwapUpstreamAsync(identity, source, token);

    internal async Task DiscardEntityAsync(string entityId, CancellationToken token)
    {
        await gate.WaitAsync(token);
        try
        {
            await DrainPrefetchAsync();
            if (upstreamBindings.TryRemove(entityId, out var binding))
            {
                binding.Session.Cancel();
                lock (binding.Gate) { binding.State = UpstreamBindingState.Expired; binding.Ready.TrySetCanceled(binding.Session.Token); }
            }
            await blockWriteGate.WaitAsync(token);
            try
            {
                var blocks = await store.ReadBlocksAsync(entityId, token);
                await store.DeleteEntityCascade(entityId, token);
                cachedStoredBytes = null;
                foreach (var block in blocks)
                {
                    string path = Path.Combine(root, block.Filename);
                    if (File.Exists(path)) File.Delete(path);
                }
                lock (sources) sources.Remove(entityId);
                lock (coverageGate)
                {
                    coverageByEntity.Remove(entityId);
                    blockMetaByEntity.Remove(entityId);
                }
                lock (expiredEntities) expiredEntities.Remove(entityId);
                RemovePausedPositionsForEntity(entityId);
            }
            finally { blockWriteGate.Release(); }
            binding?.Session.Dispose();
            proxy.DiscardEntity(entityId);
        }
        finally { gate.Release(); }
    }

    internal event Action<string, Uri>? UpstreamSwapped;

    internal async Task HotSwapUpstreamAsync(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token)
    {
        bool associate;
        lock (sources)
        {
            var prior = sources[identity.EntityId];
            associate = prior.AssociateRoute;
            sources[identity.EntityId] = (prior.Entity, source, associate);
            lock (expiredEntities) expiredEntities.Remove(identity.EntityId);
        }
        if (associate && source.RouteKey.Length > 0) await store.SaveRouteEntityAsync(source.RouteKey, identity.EntityId, token);
        if (upstreamBindings.TryGetValue(identity.EntityId, out var binding))
        {
            lock (binding.Gate)
            {
                binding.Source = source;
                binding.State = UpstreamBindingState.Active;
                binding.Ready.TrySetResult(source);
            }
        }
        await proxy.HotSwapUpstreamAsync(identity.EntityId, source, token);
        UpstreamSwapped?.Invoke(identity.EntityId, source.DisplayAddress ?? source.Url);
    }

    internal void SetUpstreamRefreshHandler(string entityId, Func<FilmVideoIdentity, FilmVideoSource, int?, CancellationToken, Task<FilmVideoSource?>>? handler)
    {
        lock (refreshHandlers)
        {
            if (handler is null) refreshHandlers.Remove(entityId);
            else refreshHandlers[entityId] = handler;
        }
    }

    internal bool IsUpstreamExpired(string? entityId)
    {
        if (entityId is null) return false;
        lock (expiredEntities) return expiredEntities.Contains(entityId);
    }

    private void MarkUpstreamExpired(string entityId)
    {
        lock (expiredEntities) expiredEntities.Add(entityId);
        if (upstreamBindings.TryGetValue(entityId, out var binding))
        {
            lock (binding.Gate) binding.State = UpstreamBindingState.Expired;
        }
    }

    private async Task<FilmVideoSource> ResolveDownloadSourceAsync(string entityId, CancellationToken requestToken)
    {
        if (!upstreamBindings.TryGetValue(entityId, out var binding))
        {
            lock (sources) return sources[entityId].Source;
        }
        lock (binding.Gate)
        {
            binding.Waiters++;
            StartDeferredActivation(entityId, binding);
        }
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(requestToken, binding.Session.Token);
        FilmVideoSource source;
        try { source = await binding.Ready.Task.WaitAsync(linked.Token); }
        finally { lock (binding.Gate) binding.Waiters--; }
        bool trigger = false;
        lock (binding.Gate)
        {
            if (binding.State == UpstreamBindingState.Expired) throw new FilmVideoUpstreamExpiredException();
            source = binding.Source ?? source;
            if (binding.State == UpstreamBindingState.Standby)
            {
                binding.State = UpstreamBindingState.Active;
                if (!binding.DownloadTriggered) { binding.DownloadTriggered = true; trigger = true; }
            }
        }
        lock (sources)
        {
            if (sources.TryGetValue(entityId, out var prior)) sources[entityId] = (prior.Entity, source, true);
        }
        if (trigger && source.RouteKey.Length > 0) await store.SaveRouteEntityAsync(source.RouteKey, entityId, linked.Token);
        if (trigger)
        {
            try { await proxy.NotifyRemoteDownloadTriggeredAsync(entityId, source.DisplayAddress ?? source.Url, linked.Token); }
            catch
            {
                lock (binding.Gate) binding.State = UpstreamBindingState.Expired;
                lock (expiredEntities) expiredEntities.Add(entityId);
                throw;
            }
        }
        return source;
    }

    private static bool IsUpstreamExpiredError(HttpRequestException error) =>
        error.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.Gone;

    private async Task<byte[]> FetchBlockAsync(FilmVideoCacheEntity entity, long index, CancellationToken token)
    {
        if (IsUpstreamExpired(entity.EntityId)) throw new FilmVideoUpstreamExpiredException();
        FilmVideoSource source = await ResolveDownloadSourceAsync(entity.EntityId, token);
        long start = index * entity.BlockSizeBytes;
        long end = Math.Min(entity.TotalBytes - 1, start + entity.BlockSizeBytes - 1);
        try { return (await FetchRangeAsync(source, start, end, token)).Bytes; }
        catch (OperationCanceledException) { throw; }
        catch (HttpRequestException error) when (IsUpstreamExpiredError(error))
        {
            var status = TakeFailureStatus(source.RouteKey) ?? (int?)error.StatusCode;
            Func<FilmVideoIdentity, FilmVideoSource, int?, CancellationToken, Task<FilmVideoSource?>>? refresh;
            lock (refreshHandlers) refreshHandlers.TryGetValue(entity.EntityId, out refresh);
            FilmVideoSource? refreshed = null;
            if (refresh is not null)
            {
                var flight = inflightRefreshes.GetOrAdd(entity.EntityId, _ => new Lazy<Task<FilmVideoSource?>>(() => RefreshAsync(), LazyThreadSafetyMode.ExecutionAndPublication));
                try { refreshed = await flight.Value; }
                finally
                {
                    if (inflightRefreshes.TryGetValue(entity.EntityId, out var current) && ReferenceEquals(current, flight))
                        inflightRefreshes.TryRemove(entity.EntityId, out _);
                }
                async Task<FilmVideoSource?> RefreshAsync()
                {
                    try
                    {
                        var identity = new FilmVideoIdentity(entity.EntityId, entity.TotalBytes, entity.ContentType, entity.HeadSha256, entity.TailSha256);
                        var next = await refresh(identity, source, status, token);
                        if (next is null) return null;
                        var verified = await ProbeIdentityAsync(next, token);
                        if (verified.EntityId != identity.EntityId || verified.TotalBytes != identity.TotalBytes) return null;
                        await HotSwapUpstreamAsync(verified, next, token);
                        return next;
                    }
                    catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
                    catch { return null; }
                }
            }
            if (refreshed is not null)
            {
                try { return (await FetchRangeAsync(refreshed, start, end, token)).Bytes; }
                catch (OperationCanceledException) { throw; }
                catch (HttpRequestException retryError) when (IsUpstreamExpiredError(retryError))
                {
                    lock (sources)
                        if (sources.TryGetValue(entity.EntityId, out var active) && ReferenceEquals(active.Source, refreshed))
                            MarkUpstreamExpired(entity.EntityId);
                    throw new FilmVideoUpstreamExpiredException();
                }
            }
            MarkUpstreamExpired(entity.EntityId);
            throw new FilmVideoUpstreamExpiredException();
        }
    }

    private async Task<byte[]> FetchSingleFlightAsync(FilmVideoCacheEntity entity, long index, CancellationToken token)
    {
        var key = (entity.EntityId, index);
        var flight = inflightBlocks.GetOrAdd(key, _ => new Lazy<Task<byte[]>>(() => FetchBlockAsync(entity, index, disposeCts.Token), LazyThreadSafetyMode.ExecutionAndPublication));
        try { return await flight.Value.WaitAsync(token); }
        finally { if (flight.IsValueCreated && flight.Value.IsCompleted) RemoveBlockFlight(key, flight); }
    }

    private void RemoveBlockFlight((string EntityId, long Index) key, Lazy<Task<byte[]>> flight)
    {
        if (inflightBlocks.TryGetValue(key, out var current) && ReferenceEquals(current, flight))
            inflightBlocks.TryRemove(key, out _);
    }

    internal bool HasBlock(string entityId, long index)
    {
        lock (coverageGate) return coverageByEntity.TryGetValue(entityId, out var blocks) && blocks.Contains(index);
    }

    internal bool IsTailCached(string entityId)
    {
        FilmVideoCacheEntity entity;
        lock (sources) if (!sources.TryGetValue(entityId, out var item)) return false; else entity = item.Entity;
        return HasBlock(entityId, (entity.TotalBytes - 1) / entity.BlockSizeBytes);
    }

    internal double? GetContiguousBufferedSeconds(string entityId, double positionSeconds, double durationSeconds)
    {
        if (durationSeconds <= 0 || !double.IsFinite(durationSeconds) || !double.IsFinite(positionSeconds)) return null;
        FilmVideoCacheEntity entity;
        lock (sources) if (!sources.TryGetValue(entityId, out var item)) return null; else entity = item.Entity;
        double pos = Math.Clamp(positionSeconds, 0, durationSeconds);
        long posBytes = Math.Min(entity.TotalBytes - 1, Math.Max(0, (long)(entity.TotalBytes * pos / durationSeconds)));
        long start = posBytes / entity.BlockSizeBytes, last = (entity.TotalBytes - 1) / entity.BlockSizeBytes, end = start;
        lock (coverageGate)
        {
            if (!coverageByEntity.TryGetValue(entityId, out var blocks) || !blocks.Contains(start)) return null;
            while (end < last && blocks.Contains(end + 1)) end++;
        }
        if (end == last) return durationSeconds;
        long bytesEnd = Math.Min(entity.TotalBytes, (end + 1) * entity.BlockSizeBytes);
        return Math.Min(durationSeconds, Math.Max(pos, durationSeconds * bytesEnd / entity.TotalBytes));
    }

    internal event Action<string>? CoverageChanged;

    internal int? TakeFailureStatus(string? routeKey)
    {
        if (routeKey is null) return null;
        lock (failureStatuses)
        {
            if (!failureStatuses.Remove(routeKey, out int status)) return null;
            return status;
        }
    }

    internal async Task UpdateLimitAsync(long bytes, CancellationToken token = default)
    {
        await gate.WaitAsync(token);
        try
        {
            ObjectDisposedException.ThrowIf(disposed != 0, this);
            await DrainPrefetchAsync();
            await DrainInflightAsync();
            await blockWriteGate.WaitAsync(token);
            try
            {
                Volatile.Write(ref limitBytes, bytes);
                if (bytes == 0) await DeleteCacheAsync(token);
                else if (window is { } active && !active.Playback.IsCancellationRequested)
                    await PublishWindowAsync(active.Entity, active.Center, active.Playback, active.CompleteToTail);
                else await ReleaseWindowAsync();
            }
            finally { blockWriteGate.Release(); }
        }
        finally { gate.Release(); }
    }

    internal async Task ClearAsync(CancellationToken token = default)
    {
        await gate.WaitAsync(token);
        try
        {
            await ClearCoreAsync(token);
        }
        finally { gate.Release(); }
    }

    private async Task ClearCoreAsync(CancellationToken token)
    {
        await DrainPrefetchAsync();
        await DrainInflightAsync();
        await blockWriteGate.WaitAsync(token);
        try { await DeleteCacheAsync(token); }
        finally { blockWriteGate.Release(); }
    }

    private async Task DeleteCacheAsync(CancellationToken token)
    {
        window = null;
        lock (shortVideoContextGate) Volatile.Write(ref shortVideoEviction, null);
        string[] affected;
        lock (coverageGate)
        {
            affected = coverageByEntity.Keys.ToArray();
            coverageByEntity.Clear();
            blockMetaByEntity.Clear();
        }
        lastTouches.Clear();
        await store.ClearAsync(token);
        cachedStoredBytes = 0;
        foreach (string entityId in affected) CoverageChanged?.Invoke(entityId);
        foreach (var path in Directory.EnumerateFiles(root)) File.Delete(path);
        lock (expiredEntities) expiredEntities.Clear();
    }

    internal Task<FilmVideoCacheStats> GetStatsAsync(CancellationToken token = default) => store.ReadStatsAsync(Volatile.Read(ref limitBytes), token);

    private void ReleaseBlockRead(string entityId, long index)
    {
        lock (coverageGate)
        {
            var key = (entityId, index);
            if (readingBlocks.TryGetValue(key, out int count))
            {
                if (count <= 1) readingBlocks.Remove(key);
                else readingBlocks[key] = count - 1;
            }
        }
    }

    private void ScheduleThrottledTouch(string entityId, long index)
    {
        long now = Now();
        var key = (entityId, index);
        if (lastTouches.TryGetValue(key, out long previous) && now - previous < TouchThrottleMs) return;
        lastTouches[key] = now;
        _ = Task.Run(async () =>
        {
            try { await store.TouchAsync(entityId, index, now, disposeCts.Token).ConfigureAwait(false); }
            catch { }
        });
    }

    private (SafeFileHandle? Handle, bool NeedsRepair) TryOpenCachedBlockHandle(FilmVideoCacheEntity entity, long index)
    {
        (string Filename, long ByteLength) meta;
        lock (coverageGate)
        {
            if (!blockMetaByEntity.TryGetValue(entity.EntityId, out var map) || !map.TryGetValue(index, out meta))
                return (null, false);
            var key = (entity.EntityId, index);
            readingBlocks[key] = readingBlocks.TryGetValue(key, out int readers) ? readers + 1 : 1;
        }
        long expected = Math.Min((long)entity.BlockSizeBytes, entity.TotalBytes - index * entity.BlockSizeBytes);
        string path = Path.Combine(root, meta.Filename);
        SafeFileHandle? handle = null;
        try
        {
            if (meta.ByteLength != expected || !File.Exists(path))
            {
                ReleaseBlockRead(entity.EntityId, index);
                return (null, true);
            }
            handle = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete,
                FileOptions.Asynchronous | FileOptions.RandomAccess);
            if (RandomAccess.GetLength(handle) != expected)
            {
                handle.Dispose();
                ReleaseBlockRead(entity.EntityId, index);
                return (null, true);
            }
            ScheduleThrottledTouch(entity.EntityId, index);
            return (handle, false);
        }
        catch (IOException)
        {
            handle?.Dispose();
            ReleaseBlockRead(entity.EntityId, index);
            return (null, true);
        }
        catch (UnauthorizedAccessException)
        {
            handle?.Dispose();
            ReleaseBlockRead(entity.EntityId, index);
            return (null, true);
        }
    }

    private async Task RepairCorruptBlockAsync(string entityId, long index, CancellationToken token)
    {
        await blockWriteGate.WaitAsync(token);
        try
        {
            var block = await store.ReadBlockAsync(entityId, index, token);
            if (block is not null)
            {
                string path = Path.Combine(root, block.Filename);
                try { if (File.Exists(path)) File.Delete(path); } catch (IOException) { }
                bool entityRemoved = await store.DeleteBlockAsync(block, token);
                if (cachedStoredBytes is { } stored) cachedStoredBytes = Math.Max(0, stored - block.ByteLength);
                if (entityRemoved) RemovePausedPositionsForEntity(entityId);
            }
            lock (coverageGate)
            {
                if (coverageByEntity.TryGetValue(entityId, out var blocks)) blocks.Remove(index);
                if (blockMetaByEntity.TryGetValue(entityId, out var meta)) meta.Remove(index);
            }
            lastTouches.TryRemove((entityId, index), out _);
            CoverageChanged?.Invoke(entityId);
        }
        finally { blockWriteGate.Release(); }
    }

    internal async Task<PreparedBlockRead> PrepareFirstBlockAsync(string entityId, long firstBlock, CancellationToken token)
    {
        FilmVideoCacheEntity entity;
        lock (sources) entity = sources[entityId].Entity;
        var (handle, needsRepair) = TryOpenCachedBlockHandle(entity, firstBlock);
        if (handle is not null) return new PreparedBlockRead(entityId, firstBlock, handle, this);
        if (needsRepair) await RepairCorruptBlockAsync(entityId, firstBlock, token);
        await ResolveDownloadSourceAsync(entityId, token);
        var bytes = await FetchSingleFlightAsync(entity, firstBlock, token);
        if (Enabled) await SaveBlockAsync(entity, firstBlock, bytes, token);
        return new PreparedBlockRead(entityId, firstBlock, bytes);
    }

    private static async Task StreamHandleSliceAsync(SafeFileHandle handle, long fileOffset, int count,
        byte[] buffer, Stream destination, CancellationToken token)
    {
        int remaining = count;
        long pos = fileOffset;
        while (remaining > 0)
        {
            int toRead = Math.Min(remaining, buffer.Length);
            int read = await RandomAccess.ReadAsync(handle, buffer.AsMemory(0, toRead), pos, token);
            if (read <= 0) throw new EndOfStreamException("Cached block ended unexpectedly.");
            await destination.WriteAsync(buffer.AsMemory(0, read), token);
            pos += read;
            remaining -= read;
        }
    }

    internal async Task StreamRangeAsync(string entityId, long start, long end, Stream destination,
        PreparedBlockRead? firstBlockRead, CancellationToken token)
    {
        // Open proxy routes remain playable when their on-disk blocks are cleared or evicted.
        FilmVideoCacheEntity entity;
        lock (sources) entity = sources[entityId].Entity;
        if (start < 0 || end < start || end >= entity.TotalBytes) throw new ArgumentOutOfRangeException(nameof(start));
        byte[] poolBuffer = ArrayPool<byte>.Shared.Rent(StreamReadBufferSize);
        try
        {
            long cursor = start;
            while (cursor <= end)
            {
                token.ThrowIfCancellationRequested();
                long index = cursor / entity.BlockSizeBytes;
                long blockStart = index * entity.BlockSizeBytes;
                long blockEnd = Math.Min(entity.TotalBytes - 1, blockStart + entity.BlockSizeBytes - 1);
                int offset = checked((int)(cursor - blockStart));
                int count = checked((int)(Math.Min(end, blockEnd) - cursor + 1));

                if (firstBlockRead is not null && firstBlockRead.BlockIndex == index)
                {
                    var prepared = firstBlockRead;
                    firstBlockRead = null;
                    try
                    {
                        if (prepared.MemoryBytes is { } memBytes)
                            await destination.WriteAsync(memBytes.AsMemory(offset, count), token);
                        else if (prepared.Handle is { } preparedHandle)
                            await StreamHandleSliceAsync(preparedHandle, offset, count, poolBuffer, destination, token);
                    }
                    finally { prepared.Dispose(); }
                    cursor += count;
                    continue;
                }

                var (handle, needsRepair) = TryOpenCachedBlockHandle(entity, index);
                if (handle is not null)
                {
                    try { await StreamHandleSliceAsync(handle, offset, count, poolBuffer, destination, token); }
                    finally
                    {
                        handle.Dispose();
                        ReleaseBlockRead(entityId, index);
                    }
                    cursor += count;
                    continue;
                }

                if (needsRepair) await RepairCorruptBlockAsync(entityId, index, token);
                var bytes = await FetchSingleFlightAsync(entity, index, token);
                if (Enabled) await SaveBlockAsync(entity, index, bytes, token);
                await destination.WriteAsync(bytes.AsMemory(offset, count), token);
                cursor += count;
            }
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(poolBuffer);
        }
    }

    private async Task PrefetchAsync(FilmVideoCacheEntity entity, long first, long last, CancellationToken token)
    {
        try
        {
            long limit = Volatile.Read(ref limitBytes);
            var indices = new List<long>();
            for (long index = first; index <= last; index++) indices.Add(index);
            if (entity.TotalBytes <= limit && first > 0)
                for (long index = 0; index < first; index++) indices.Add(index);
            if (indices.Count == 0) return;

            using var groupCts = CancellationTokenSource.CreateLinkedTokenSource(token);
            int cursor = -1;
            int workerCount = Math.Min(3, indices.Count);
            Exception? fatal = null;

            async Task WorkerAsync()
            {
                while (!groupCts.IsCancellationRequested)
                {
                    int slot = Interlocked.Increment(ref cursor);
                    if (slot >= indices.Count) return;
                    long index = indices[slot];
                    if (HasBlock(entity.EntityId, index)) continue;
                    try
                    {
                        var fetched = await FetchSingleFlightAsync(entity, index, groupCts.Token);
                        await SaveBlockAsync(entity, index, fetched, groupCts.Token);
                    }
                    catch (OperationCanceledException) when (groupCts.IsCancellationRequested)
                    {
                        return;
                    }
                    catch (FilmVideoUpstreamExpiredException)
                    {
                        groupCts.Cancel();
                        return;
                    }
                    catch (Exception error)
                    {
                        Interlocked.CompareExchange(ref fatal, error, null);
                        groupCts.Cancel();
                        return;
                    }
                }
            }

            var workers = new Task[workerCount];
            for (int i = 0; i < workerCount; i++) workers[i] = WorkerAsync();
            await Task.WhenAll(workers);
            if (fatal is not null && !token.IsCancellationRequested)
                DebugLog.Warn(DebugCategories.FilmPlayback, "cache", "prefetch.failed", error: fatal);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (FilmVideoUpstreamExpiredException) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "cache", "prefetch.failed", error: error);
        }
    }

    private async Task DrainInflightAsync()
    {
        var tasks = inflightBlocks.Values.Where(value => value.IsValueCreated).Select(value => (Task)value.Value)
            .Concat(inflightRefreshes.Values.Where(value => value.IsValueCreated).Select(value => (Task)value.Value)).ToArray();
        if (tasks.Length > 0)
            try { await Task.WhenAll(tasks); } catch (Exception) { }
        inflightBlocks.Clear();
        inflightRefreshes.Clear();
    }

    private async Task DrainPrefetchAsync()
    {
        prefetchCts?.Cancel();
        try { if (prefetchTask is not null) await prefetchTask; }
        catch (OperationCanceledException) { }
        finally
        {
            prefetchCts?.Dispose();
            prefetchCts = null;
            prefetchTask = null;
        }
    }

    internal async Task UpdatePlaybackWindowAsync(string entityId, long positionByte, CancellationToken token, bool completeToTail = false)
    {
        await gate.WaitAsync(token);
        try
        {
            if (!Enabled || disposed != 0 || token.IsCancellationRequested) return;
            long center = positionByte / BlockSize;
            if (window is { } active && active.Entity.EntityId == entityId && active.Playback == token &&
                ((active.Center == center && prefetchTask is not null) ||
                 (active.First == 0 && active.Last == active.Tail && IsFullyCached(entityId)))) return;
            await DrainPrefetchAsync();
            await blockWriteGate.WaitAsync(token);
            try
            {
                var entity = await store.ReadEntityAsync(entityId, token);
                if (entity is null)
                {
                    // The previous input could still own the full budget during native handoff.
                    bool associateRoute;
                    lock (sources)
                    {
                        var sourceInfo = sources[entityId];
                        entity = sourceInfo.Entity;
                        associateRoute = sourceInfo.AssociateRoute;
                    }
                    await store.SaveEntityAsync(entity, token);
                    if (associateRoute)
                    {
                        FilmVideoSource source;
                        lock (sources) source = sources[entityId].Source;
                        await store.SaveRouteEntityAsync(source.RouteKey, entityId, token);
                    }
                }
                await PublishWindowAsync(entity, center, token, completeToTail);
            }
            finally { blockWriteGate.Release(); }
        }
        finally { gate.Release(); }
    }

    private async Task PublishWindowAsync(FilmVideoCacheEntity entity, long center, CancellationToken playback, bool completeToTail = false)
    {
        long tail = (entity.TotalBytes - 1) / entity.BlockSizeBytes;
        long endpoints = Math.Min(entity.TotalBytes, entity.BlockSizeBytes) + (tail == 0 ? 0 : entity.TotalBytes - tail * entity.BlockSizeBytes);
        if (endpoints > limitBytes)
        {
            await ReleaseWindowAsync();
            return;
        }
        long budget = Math.Max(2, limitBytes / entity.BlockSizeBytes);
        long interior = budget - 2;
        long back = Math.Min(interior, budget / 4);
        bool whole = entity.TotalBytes <= limitBytes;
        long first = whole ? 0 : Math.Max(1, center - back);
        long last = whole ? tail : Math.Min(tail - 1, center + interior - back);
        if (!whole && last - first + 1 < interior) first = Math.Max(1, last - interior + 1);
        var next = new Window(entity, center, first, last, tail, playback, completeToTail);
        await store.SetWindowPinsAsync(entity.EntityId, first, last, tail, playback);
        window = next;
        await EvictAsync(CancellationToken.None);
        if (playback.IsCancellationRequested || (completeToTail && upstreamBindings.TryGetValue(entity.EntityId, out var binding) &&
            binding.State is UpstreamBindingState.Pending or UpstreamBindingState.Standby or UpstreamBindingState.StandbyDeferred)) return;
        long end = whole ? tail : last;
        prefetchCts = CancellationTokenSource.CreateLinkedTokenSource(disposeCts.Token, playback);
        prefetchTask = PrefetchAsync(entity, whole ? center : first, end, prefetchCts.Token);
    }

    internal async Task EndPlaybackAsync()
    {
        await gate.WaitAsync();
        try
        {
            await DrainPrefetchAsync();
            foreach (var binding in upstreamBindings.Values.Where(value => value.State == UpstreamBindingState.Pending)) binding.Session.Cancel();
            await blockWriteGate.WaitAsync();
            try { await ReleaseWindowAsync(); }
            finally { blockWriteGate.Release(); }
        }
        finally { gate.Release(); }
    }

    private async Task ReleaseWindowAsync()
    {
        window = null;
        await store.ReleasePinsAsync();
        await EvictAsync(CancellationToken.None);
    }

    private async Task SaveBlockAsync(FilmVideoCacheEntity entity, long index, byte[] bytes, CancellationToken token)
    {
        await blockWriteGate.WaitAsync(token);
        try
        {
            if (!Enabled) return;
            if (await store.ReadEntityAsync(entity.EntityId, token) is null) return;
            bool pinned = window?.Pins(entity.EntityId, index) == true;
            string file = $"{entity.EntityId}-{index}.blk";
            string path = Path.Combine(root, file), temp = path + ".tmp";
            // Once writing starts, finish the file and SQLite receipt together before releasing the gate.
            await File.WriteAllBytesAsync(temp, bytes);
            File.Move(temp, path, true);
            long delta = await store.SaveBlockAsync(new(entity.EntityId, index, file, bytes.LongLength, pinned, Now()));
            if (cachedStoredBytes is { } stored) cachedStoredBytes = Math.Max(0, stored + delta);
            lock (coverageGate)
            {
                if (!coverageByEntity.TryGetValue(entity.EntityId, out var blocks)) coverageByEntity[entity.EntityId] = blocks = [];
                blocks.Add(index);
                if (!blockMetaByEntity.TryGetValue(entity.EntityId, out var meta)) blockMetaByEntity[entity.EntityId] = meta = [];
                meta[index] = (file, bytes.LongLength);
            }
            CoverageChanged?.Invoke(entity.EntityId);
            await EvictAsync(CancellationToken.None);
        }
        finally { blockWriteGate.Release(); }
    }

    internal static int EpisodeOrder(int season, int episode, int globalEpisode, int fallback = 1) =>
        globalEpisode > 0 ? globalEpisode : episode > 0 ? (season > 1 ? (season - 1) * 10_000 : 0) + episode : fallback;

    internal async Task EnterShortVideoSessionAsync(Guid sessionId, string targetId, int episodeOrder, int direction, CancellationToken token)
    {
        var existing = Volatile.Read(ref shortVideoEviction);
        Dictionary<string, int>? orders = null;
        if (existing?.SessionId != sessionId)
        {
            orders = new(StringComparer.Ordinal);
            foreach (var row in await store.ListSeriesEntitiesAsync(targetId, token))
                orders[row.EntityId] = EpisodeOrder(row.Season, row.Episode, row.GlobalEpisode);
        }
        lock (shortVideoContextGate)
        {
            var context = shortVideoEviction;
            if (context?.SessionId != sessionId)
                context = new(sessionId, targetId, episodeOrder, direction, orders ?? new(StringComparer.Ordinal), []);
            Volatile.Write(ref shortVideoEviction, context with
            {
                CurrentEpisodeOrder = episodeOrder,
                LastSwipeDirection = direction == 0 ? context.LastSwipeDirection : direction
            });
        }
    }

    internal Task RegisterShortVideoEntityAsync(Guid sessionId, string entityId, int episodeOrder, bool isCurrent,
        string? replacedEntityId, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        lock (shortVideoContextGate)
        {
            if (shortVideoEviction is not { } context || context.SessionId != sessionId) return Task.CompletedTask;
            var orders = new Dictionary<string, int>(context.EntityEpisodeOrders, StringComparer.Ordinal);
            if (replacedEntityId is not null && replacedEntityId != entityId) orders.Remove(replacedEntityId);
            orders[entityId] = episodeOrder;
            Volatile.Write(ref shortVideoEviction, context with
            {
                EntityEpisodeOrders = orders,
                ActiveEntityId = isCurrent ? entityId : context.ActiveEntityId
            });
        }
        return Task.CompletedTask;
    }

    internal void RecordShortVideoPausedPosition(Guid sessionId, int episodeOrder, string? entityId,
        double positionSeconds, double durationSeconds, bool eofReached)
    {
        if (episodeOrder <= 0) return;
        lock (shortVideoContextGate)
        {
            if (shortVideoEviction is not { } context || context.SessionId != sessionId) return;
            var positions = new Dictionary<int, ShortVideoPausedPosition>(context.EpisodePausedPositions);
            if (eofReached || !double.IsFinite(positionSeconds) || positionSeconds <= 0.5 ||
                (double.IsFinite(durationSeconds) && durationSeconds > 0 && positionSeconds >= durationSeconds - 1.5))
            {
                if (!positions.Remove(episodeOrder)) return;
            }
            else
            {
                double safeDuration = double.IsFinite(durationSeconds) && durationSeconds > 0 ? durationSeconds : 0;
                positions[episodeOrder] = new(entityId, positionSeconds, safeDuration);
            }
            Volatile.Write(ref shortVideoEviction, context with { EpisodePausedPositions = positions });
        }
    }

    internal void ClearShortVideoPausedPosition(Guid sessionId, int episodeOrder) =>
        RecordShortVideoPausedPosition(sessionId, episodeOrder, null, 0, 0, eofReached: true);

    internal ShortVideoPausedPosition? TryGetShortVideoPausedPosition(Guid sessionId, int episodeOrder)
    {
        if (episodeOrder <= 0) return null;
        if (Volatile.Read(ref shortVideoEviction) is not { } context || context.SessionId != sessionId) return null;
        return context.EpisodePausedPositions.TryGetValue(episodeOrder, out var entry) ? entry : null;
    }

    private void RemovePausedPositionsForEntity(string entityId)
    {
        if (string.IsNullOrEmpty(entityId)) return;
        lock (shortVideoContextGate)
        {
            if (shortVideoEviction is not { } context || context.EpisodePausedPositions.Count == 0) return;
            var toRemove = context.EpisodePausedPositions
                .Where(pair => string.Equals(pair.Value.EntityId, entityId, StringComparison.Ordinal))
                .Select(pair => pair.Key).ToArray();
            if (toRemove.Length == 0) return;
            var positions = new Dictionary<int, ShortVideoPausedPosition>(context.EpisodePausedPositions);
            foreach (int key in toRemove) positions.Remove(key);
            Volatile.Write(ref shortVideoEviction, context with { EpisodePausedPositions = positions });
        }
    }

    internal Task ExitShortVideoSessionAsync(Guid sessionId)
    {
        lock (shortVideoContextGate)
        {
            if (shortVideoEviction?.SessionId == sessionId) Volatile.Write(ref shortVideoEviction, null);
        }
        return Task.CompletedTask;
    }

    internal object? GetShortVideoEvictionSnapshot() => Volatile.Read(ref shortVideoEviction) is { } context ? new
    {
        sessionId = context.SessionId, targetId = context.TargetId, currentEpisodeOrder = context.CurrentEpisodeOrder,
        lastSwipeDirection = context.LastSwipeDirection, entityEpisodeOrders = context.EntityEpisodeOrders,
        episodePausedPositions = context.EpisodePausedPositions.ToDictionary(
            pair => pair.Key,
            pair => new { entityId = pair.Value.EntityId, positionSec = Math.Round(pair.Value.PositionSeconds, 3), durationSec = Math.Round(pair.Value.DurationSeconds, 3) })
    } : null;

    private async Task<long> GetStoredBytesLockedAsync(CancellationToken token)
    {
        if (cachedStoredBytes is { } bytes) return bytes;
        var stats = await store.ReadStatsAsync(Volatile.Read(ref limitBytes), token);
        cachedStoredBytes = stats.StoredBytes;
        return stats.StoredBytes;
    }

    private async Task EvictAsync(CancellationToken token)
    {
        long limit = Volatile.Read(ref limitBytes);
        long storedBytes = await GetStoredBytesLockedAsync(token);
        long excess = storedBytes - limit;
        if (excess <= 0) return;
        var context = Volatile.Read(ref shortVideoEviction);
        if (context is null)
        {
            FilmVideoCacheBlock? cursor = null;
            while (excess > 0)
            {
                var rows = await store.ReadEvictionCandidatesPageAsync(cursor, 64, token);
                foreach (var block in rows)
                {
                    await DeleteAsync(block);
                    if (excess <= 0) return;
                }
                if (rows.Count < 64) break;
                cursor = rows[^1];
            }
            return;
        }
        var protectedIds = context.EntityEpisodeOrders.Keys.ToHashSet(StringComparer.Ordinal);
        if (window is { } active) protectedIds.Add(active.Entity.EntityId);
        if (context.ActiveEntityId is { } currentId) protectedIds.Add(currentId);
        if (protectedIds.Count <= 500)
        {
            FilmVideoCacheBlock? cursor = null;
            while (excess > 0)
            {
                var rows = await store.ReadOtherSeriesEvictionPageAsync(protectedIds, cursor, token);
                foreach (var block in rows)
                {
                    await DeleteAsync(block);
                    if (excess <= 0) return;
                }
                if (rows.Count < 64) break;
                cursor = rows[^1];
            }
        }
        else
        {
            FilmVideoCacheBlock? cursor = null;
            while (excess > 0)
            {
                var rows = await store.ReadEvictionCandidatesPageAsync(cursor, 64, token);
                foreach (var block in rows)
                {
                    if (protectedIds.Contains(block.EntityId)) continue;
                    await DeleteAsync(block);
                    if (excess <= 0) return;
                }
                if (rows.Count < 64) break;
                cursor = rows[^1];
            }
        }
        var seriesBlocks = new List<FilmVideoCacheBlock>();
        foreach (string entityId in context.EntityEpisodeOrders.Keys)
        {
            if (entityId == window?.Entity.EntityId || entityId == context.ActiveEntityId) continue;
            foreach (var block in await store.ReadBlocksAsync(entityId, token))
                if (!block.Pinned) seriesBlocks.Add(block);
        }
        var orderedSeriesBlocks = seriesBlocks
            .OrderByDescending(block => Math.Abs((long)context.EntityEpisodeOrders[block.EntityId] - context.CurrentEpisodeOrder))
            .ThenByDescending(block => context.LastSwipeDirection < 0
                ? context.EntityEpisodeOrders[block.EntityId] > context.CurrentEpisodeOrder
                : context.EntityEpisodeOrders[block.EntityId] < context.CurrentEpisodeOrder)
            .ThenBy(block => block.LastAccessedAtMs).ThenByDescending(block => block.BlockIndex);
        foreach (var block in orderedSeriesBlocks)
        {
            await DeleteAsync(block);
            if (excess <= 0) break;
        }

        async Task DeleteAsync(FilmVideoCacheBlock block)
        {
            lock (coverageGate)
            {
                if (readingBlocks.TryGetValue((block.EntityId, block.BlockIndex), out int readers) && readers > 0)
                    return;
                if (coverageByEntity.TryGetValue(block.EntityId, out var blocks)) blocks.Remove(block.BlockIndex);
                if (blockMetaByEntity.TryGetValue(block.EntityId, out var meta)) meta.Remove(block.BlockIndex);
            }
            lastTouches.TryRemove((block.EntityId, block.BlockIndex), out _);
            string path = Path.Combine(root, block.Filename);
            try { if (File.Exists(path)) File.Delete(path); } catch (IOException) { }
            bool entityRemoved = await store.DeleteBlockAsync(block, token);
            if (cachedStoredBytes is { } stored) cachedStoredBytes = Math.Max(0, stored - block.ByteLength);
            if (entityRemoved) RemovePausedPositionsForEntity(block.EntityId);
            CoverageChanged?.Invoke(block.EntityId);
            excess -= block.ByteLength;
        }
    }

    private async Task<(byte[] Bytes, long TotalBytes, string ContentType)> FetchRangeAsync(FilmVideoSource source, long start, long end, CancellationToken token)
    {
        long cursor = start;
        long? total = null;
        long targetEnd = end;
        string contentType = "application/octet-stream";
        byte[]? result = null;
        bool hasAcceptEncoding = source.Headers.Keys.Any(k => k.Equals("Accept-Encoding", StringComparison.OrdinalIgnoreCase));
        while (true)
        {
            token.ThrowIfCancellationRequested();
            using var request = new HttpRequestMessage(HttpMethod.Get, source.Url);
            request.Headers.Range = new RangeHeaderValue(cursor, targetEnd);
            if (!hasAcceptEncoding) request.Headers.TryAddWithoutValidation("Accept-Encoding", "identity");
            foreach (var header in source.Headers) request.Headers.TryAddWithoutValidation(header.Key, header.Value);
            using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
            if (!response.IsSuccessStatusCode)
            {
                if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.Gone)
                    lock (failureStatuses) failureStatuses[source.RouteKey] = (int)response.StatusCode;
                response.EnsureSuccessStatusCode();
            }
            var contentRange = response.Content.Headers.ContentRange;
            if (response.StatusCode != HttpStatusCode.PartialContent || contentRange is null ||
                contentRange.From != cursor || contentRange.To is null || contentRange.Length is null ||
                contentRange.Length.Value <= 0)
                throw new InvalidDataException("The upstream did not satisfy the requested byte range.");
            long chunkTotal = contentRange.Length.Value;
            if (total is null)
            {
                total = chunkTotal;
                targetEnd = Math.Min(end, total.Value - 1);
                if (targetEnd < start)
                    throw new InvalidDataException("The upstream did not satisfy the requested byte range.");
                contentType = response.Content.Headers.ContentType?.MediaType ?? "application/octet-stream";
            }
            else if (chunkTotal != total.Value)
            {
                throw new InvalidDataException("The upstream changed content length mid-range.");
            }
            long actualEnd = contentRange.To.Value;
            if (actualEnd < cursor || actualEnd > targetEnd)
                throw new InvalidDataException("The upstream returned an out-of-bounds byte range.");
            var bytes = await response.Content.ReadAsByteArrayAsync(token);
            if (bytes.LongLength != actualEnd - cursor + 1)
                throw new InvalidDataException("The upstream returned an incomplete byte range.");
            if (cursor == start && actualEnd == targetEnd)
                return (bytes, total.Value, contentType);
            result ??= new byte[checked((int)(targetEnd - start + 1))];
            Buffer.BlockCopy(bytes, 0, result, checked((int)(cursor - start)), bytes.Length);
            cursor = actualEnd + 1;
            if (cursor > targetEnd)
                return (result, total.Value, contentType);
        }
    }
    private static long Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        disposeCts.Cancel();
        foreach (var binding in upstreamBindings.Values) binding.Session.Cancel();
        await gate.WaitAsync();
        try
        {
            await DrainPrefetchAsync();
            await DrainInflightAsync();
            await proxy.DisposeAsync();
            await store.ReleasePinsAsync();
            foreach (var binding in upstreamBindings.Values) binding.Session.Dispose();
            upstreamBindings.Clear();
        }
        finally
        {
            http.Dispose();
            disposeCts.Dispose();
            blockWriteGate.Dispose();
            gate.Dispose();
        }
    }
}
