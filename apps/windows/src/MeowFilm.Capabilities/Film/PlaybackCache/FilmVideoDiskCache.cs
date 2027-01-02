using MeowFilm.Core.Debug;
using MeowFilm.Capabilities;
using Microsoft.Win32.SafeHandles;
using System.Buffers;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using System.Runtime.ExceptionServices;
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
    internal const int SmallBlockSize = 2 * 1024 * 1024;
    internal const int LargeBlockSize = 8 * 1024 * 1024;
    internal const long LargeBlockThresholdBytes = 200L * 1024 * 1024;
    private const int StreamReadBufferSize = 64 * 1024;
    private const int ProgressiveAttachMaxAheadBytes = 512 * 1024;
    private const long KeepSlidingPrefetchDistanceBytes = 64L * 1024 * 1024;
    private const long TouchThrottleMs = 30_000;
    internal static int ResolveBlockSizeBytes(long totalBytes) =>
        totalBytes > LargeBlockThresholdBytes ? LargeBlockSize : SmallBlockSize;
    internal sealed record ShortVideoPausedPosition(string? EntityId, double PositionSeconds, double DurationSeconds);
    private sealed record ShortVideoEvictionContext(Guid SessionId, string TargetId, int CurrentEpisodeOrder,
        int LastSwipeDirection, Dictionary<string, int> EntityEpisodeOrders,
        Dictionary<int, ShortVideoPausedPosition> EpisodePausedPositions, string? ActiveEntityId = null);
    private readonly object shortVideoContextGate = new();
    private ShortVideoEvictionContext? shortVideoEviction;
    private readonly FilmVideoCacheStore store;
    private readonly string root;
    private readonly HttpClient http = new(new SocketsHttpHandler { AutomaticDecompression = DecompressionMethods.None, ConnectTimeout = TimeSpan.FromSeconds(20) });
    private readonly FilmVideoLoopbackProxy proxy;
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly SemaphoreSlim blockWriteGate = new(1, 1);
    private readonly Dictionary<string, (FilmVideoCacheEntity Entity, FilmVideoSource Source, bool AssociateRoute)> sources = new(StringComparer.Ordinal);
    private readonly object inflightGate = new();
    private readonly Dictionary<(string EntityId, long Index), BlockFlight> inflightBlocks = [];
    private readonly ConcurrentDictionary<string, Lazy<Task<FilmVideoSource?>>> inflightRefreshes = new(StringComparer.Ordinal);
    private readonly Dictionary<string, HashSet<long>> coverageByEntity = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Dictionary<long, (string Filename, long ByteLength)>> blockMetaByEntity = new(StringComparer.Ordinal);
    private readonly Dictionary<(string EntityId, long Index), int> readingBlocks = [];
    private readonly ConcurrentDictionary<(string EntityId, long Index), long> lastTouches = new();
    private readonly object coverageGate = new();

    internal enum BlockFlightState { Starting, Streaming, Committed, CompletedWithoutCommit, Failed }

    internal sealed class BlockFlight
    {
        private readonly object flightGate = new();
        private readonly TaskCompletionSource headersTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private TaskCompletionSource progressTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private BlockFlightState state = BlockFlightState.Starting;
        private string? tempPath;
        private long expectedLength;
        private long writtenBytes;
        private Exception? failure;

        internal Task CompletionTask { get; }

        internal BlockFlight(FilmVideoDiskCache owner, FilmVideoCacheEntity entity, long index, (string EntityId, long Index) key)
        {
            CompletionTask = Task.Run(() => owner.RunBlockFlightAsync(entity, index, key, this, owner.disposeCts.Token));
            _ = CompletionTask.ContinueWith(static t => _ = t.Exception, CancellationToken.None,
                TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        }

        internal (BlockFlightState State, string? TempPath, long ExpectedLength, long WrittenBytes) Snapshot()
        {
            lock (flightGate) return (state, tempPath, expectedLength, writtenBytes);
        }

        internal long WrittenBytes
        {
            get { lock (flightGate) return writtenBytes; }
        }

        internal void MarkStreaming(string path, long totalLength)
        {
            TaskCompletionSource progressToWake;
            lock (flightGate)
            {
                if (state != BlockFlightState.Starting) return;
                tempPath = path;
                expectedLength = totalLength;
                state = BlockFlightState.Streaming;
                progressToWake = progressTcs;
                progressTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            headersTcs.TrySetResult();
            progressToWake.TrySetResult();
        }

        internal void AdvanceWritten(long totalWritten)
        {
            TaskCompletionSource progressToWake;
            lock (flightGate)
            {
                if (totalWritten <= writtenBytes) return;
                writtenBytes = totalWritten;
                progressToWake = progressTcs;
                progressTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            progressToWake.TrySetResult();
        }

        internal void MarkCommitted()
        {
            TaskCompletionSource progressToWake;
            lock (flightGate)
            {
                state = BlockFlightState.Committed;
                progressToWake = progressTcs;
                progressTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            headersTcs.TrySetResult();
            progressToWake.TrySetResult();
        }

        internal void MarkCompletedWithoutCommit()
        {
            TaskCompletionSource progressToWake;
            lock (flightGate)
            {
                state = BlockFlightState.CompletedWithoutCommit;
                progressToWake = progressTcs;
                progressTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            headersTcs.TrySetResult();
            progressToWake.TrySetResult();
        }

        internal void MarkFailed(Exception error)
        {
            TaskCompletionSource progressToWake;
            lock (flightGate)
            {
                if (state is BlockFlightState.Committed or BlockFlightState.CompletedWithoutCommit or BlockFlightState.Failed)
                    return;
                failure = error;
                state = BlockFlightState.Failed;
                progressToWake = progressTcs;
                progressTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            headersTcs.TrySetResult();
            progressToWake.TrySetResult();
        }

        internal async Task WaitForHeadersReadyAsync(CancellationToken token)
        {
            await headersTcs.Task.WaitAsync(token);
            lock (flightGate)
            {
                if (state == BlockFlightState.Failed)
                    ExceptionDispatchInfo.Capture(failure ?? new IOException("Block download failed.")).Throw();
            }
        }

        internal async Task<long> WaitForBytesAsync(long minBytes, CancellationToken token)
        {
            while (true)
            {
                Task waitTask;
                lock (flightGate)
                {
                    if (writtenBytes >= minBytes) return writtenBytes;
                    if (state == BlockFlightState.Failed)
                        ExceptionDispatchInfo.Capture(failure ?? new IOException("Block download failed.")).Throw();
                    if (state is BlockFlightState.Committed or BlockFlightState.CompletedWithoutCommit)
                        return writtenBytes;
                    waitTask = progressTcs.Task;
                }
                await waitTask.WaitAsync(token);
            }
        }
    }

    internal sealed class PreparedBlockRead : IDisposable
    {
        private FilmVideoDiskCache? owner;
        internal SafeFileHandle? Handle { get; private set; }
        internal BlockFlight? Flight { get; private set; }
        internal HttpResponseMessage? HttpResponse { get; private set; }
        internal Stream? NetworkStream { get; private set; }
        internal string? EntityId { get; }
        internal long BlockIndex { get; }
        internal long BlockStart { get; }
        internal long StreamStart { get; }
        internal long StreamEnd { get; }

        internal PreparedBlockRead(string entityId, long blockIndex, SafeFileHandle handle, FilmVideoDiskCache owner)
        {
            EntityId = entityId;
            BlockIndex = blockIndex;
            Handle = handle;
            this.owner = owner;
        }

        internal PreparedBlockRead(long blockIndex, long blockStart, SafeFileHandle handle, BlockFlight flight)
        {
            BlockIndex = blockIndex;
            BlockStart = blockStart;
            Handle = handle;
            Flight = flight;
        }

        internal PreparedBlockRead(HttpResponseMessage response, Stream stream, long streamStart, long streamEnd)
        {
            BlockIndex = -1;
            HttpResponse = response;
            NetworkStream = stream;
            StreamStart = streamStart;
            StreamEnd = streamEnd;
        }

        public void Dispose()
        {
            var handle = Handle;
            Handle = null;
            Flight = null;
            handle?.Dispose();

            var stream = NetworkStream;
            NetworkStream = null;
            stream?.Dispose();

            var response = HttpResponse;
            HttpResponse = null;
            response?.Dispose();

            var cacheOwner = Interlocked.Exchange(ref owner, null);
            if (cacheOwner is not null && EntityId is not null)
                cacheOwner.ReleaseBlockRead(EntityId, BlockIndex);
        }
    }
    private readonly Dictionary<string, Func<FilmVideoIdentity, FilmVideoSource, int?, CancellationToken, Task<FilmVideoSource?>>> refreshHandlers = new(StringComparer.Ordinal);
    private readonly HashSet<string> expiredEntities = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> failureStatuses = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, UpstreamBinding> upstreamBindings = new(StringComparer.Ordinal);
    private long limitBytes;
    private long? cachedStoredBytes;
    private readonly CancellationTokenSource disposeCts = new();
    private readonly object prefetchGate = new();
    private CancellationTokenSource? prefetchCts;
    private Task? prefetchTask;
    private TaskCompletionSource? prefetchWake;
    private readonly HashSet<long> claimedPrefetchBlocks = [];
    private int disposed;
    private sealed record Window(FilmVideoCacheEntity Entity, long Center, long First, long Last,
        long Tail, CancellationToken Playback, bool CompleteToTail)
    {
        internal bool Pins(string id, long index) => id == Entity.EntityId &&
            (index == 0 || index == Tail || (index >= First && index <= Last));
    }
    // gate serializes window transitions. prefetchGate protects window & dynamic prefetch coordination.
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
        await blockWriteGate.WaitAsync(token);
        try
        {
            var existing = await store.ReadEntityAsync(identity.EntityId, token);
            int blockSizeBytes = existing?.BlockSizeBytes ?? ResolveBlockSizeBytes(identity.TotalBytes);
            long now = Now();
            var entity = new FilmVideoCacheEntity(identity.EntityId, identity.TotalBytes, blockSizeBytes, identity.HeadSha256,
                identity.TailSha256, identity.ContentType, existing?.StoredBytes ?? 0, existing?.CreatedAtMs ?? now, now);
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

    internal int? TryGetBlockSizeBytes(string entityId)
    {
        lock (sources) return sources.TryGetValue(entityId, out var source) ? source.Entity.BlockSizeBytes : null;
    }

    internal bool IsFullyCached(string entityId)
    {
        if (!Enabled) return false;
        long total;
        int blockSize;
        lock (sources)
        {
            if (!sources.TryGetValue(entityId, out var source)) return false;
            total = source.Entity.TotalBytes;
            blockSize = source.Entity.BlockSizeBytes;
        }
        if (total <= 0 || blockSize <= 0) return false;
        long last = (total - 1) / blockSize;
        lock (coverageGate) return coverageByEntity.TryGetValue(entityId, out var blocks) &&
            blocks.Count == last + 1 && Enumerable.Range(0, checked((int)(last + 1))).All(block => blocks.Contains(block));
    }

    internal async Task PrefetchBoundedAsync(FilmVideoIdentity identity, FilmVideoSource source,
        int maxBlocks = ShortVideoPrewarmBlocks, CancellationToken token = default)
    {
        var entity = await WarmCoverageAsync(identity.EntityId, token);
        if (!Enabled || entity is null) return;
        long tail = (entity.TotalBytes - 1) / entity.BlockSizeBytes;
        for (long block = 0; block <= Math.Min(tail, maxBlocks - 1); block++) await FetchMissingAsync(block);
        if (tail >= maxBlocks) await FetchMissingAsync(tail);

        async Task FetchMissingAsync(long block)
        {
            token.ThrowIfCancellationRequested();
            if (HasBlock(identity.EntityId, block)) return;
            await EnsureBlockCachedAsync(entity, block, token);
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
                lock (prefetchGate)
                {
                    if (window?.Entity.EntityId == entityId) window = null;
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

    private async Task<T> ExecuteWithUpstreamRefreshAsync<T>(FilmVideoCacheEntity entity,
        Func<FilmVideoSource, CancellationToken, Task<T>> operation, CancellationToken token)
    {
        if (IsUpstreamExpired(entity.EntityId)) throw new FilmVideoUpstreamExpiredException();
        FilmVideoSource source = await ResolveDownloadSourceAsync(entity.EntityId, token);
        try { return await operation(source, token); }
        catch (OperationCanceledException) { throw; }
        catch (HttpRequestException error) when (IsUpstreamExpiredError(error))
        {
            var status = TakeFailureStatus(source.RouteKey) ?? (int?)error.StatusCode;
            Func<FilmVideoIdentity, FilmVideoSource, int?, CancellationToken, Task<FilmVideoSource?>>? refresh;
            lock (refreshHandlers) refreshHandlers.TryGetValue(entity.EntityId, out refresh);
            FilmVideoSource? refreshed = null;
            if (refresh is not null)
            {
                Lazy<Task<FilmVideoSource?>>? created = null;
                var flight = inflightRefreshes.GetOrAdd(entity.EntityId, _ =>
                {
                    created = new Lazy<Task<FilmVideoSource?>>(() => RefreshWithCleanupAsync(), LazyThreadSafetyMode.ExecutionAndPublication);
                    return created;
                });
                async Task<FilmVideoSource?> RefreshWithCleanupAsync()
                {
                    try
                    {
                        var identity = new FilmVideoIdentity(entity.EntityId, entity.TotalBytes, entity.ContentType, entity.HeadSha256, entity.TailSha256);
                        var next = await refresh(identity, source, status, disposeCts.Token);
                        if (next is null) return null;
                        var verified = await ProbeIdentityAsync(next, disposeCts.Token);
                        if (verified.EntityId != identity.EntityId || verified.TotalBytes != identity.TotalBytes) return null;
                        await HotSwapUpstreamAsync(verified, next, disposeCts.Token);
                        return next;
                    }
                    catch (OperationCanceledException) when (disposeCts.IsCancellationRequested) { throw; }
                    catch { return null; }
                    finally
                    {
                        if (created is not null && inflightRefreshes.TryGetValue(entity.EntityId, out var current) && ReferenceEquals(current, created))
                            inflightRefreshes.TryRemove(entity.EntityId, out _);
                    }
                }
                refreshed = await flight.Value.WaitAsync(token);
            }
            if (refreshed is not null)
            {
                try { return await operation(refreshed, token); }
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

    private async Task<(HttpResponseMessage Response, Stream Stream, long ActualEnd)> OpenRangeHttpSegmentAsync(
        FilmVideoSource source, long start, long end, long expectedTotalBytes, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        using var request = new HttpRequestMessage(HttpMethod.Get, source.Url);
        request.Headers.Range = new RangeHeaderValue(start, end);
        if (!source.Headers.Keys.Any(k => k.Equals("Accept-Encoding", StringComparison.OrdinalIgnoreCase)))
            request.Headers.TryAddWithoutValidation("Accept-Encoding", "identity");
        foreach (var header in source.Headers) request.Headers.TryAddWithoutValidation(header.Key, header.Value);

        HttpResponseMessage? response = null;
        try
        {
            response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
            if (!response.IsSuccessStatusCode)
            {
                if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.Gone)
                    lock (failureStatuses) failureStatuses[source.RouteKey] = (int)response.StatusCode;
                response.EnsureSuccessStatusCode();
            }
            var contentRange = response.Content.Headers.ContentRange;
            if (response.StatusCode != HttpStatusCode.PartialContent || contentRange is null ||
                contentRange.From != start || contentRange.To is null || contentRange.Length is null ||
                contentRange.Length.Value <= 0)
                throw new InvalidDataException("The upstream did not satisfy the requested byte range.");
            if (contentRange.Length.Value != expectedTotalBytes)
                throw new InvalidDataException("The upstream changed content length mid-range.");
            long actualEnd = contentRange.To.Value;
            if (actualEnd < start || actualEnd > end)
                throw new InvalidDataException("The upstream returned an out-of-bounds byte range.");
            var stream = await response.Content.ReadAsStreamAsync(token);
            var ownedResponse = response;
            response = null;
            return (ownedResponse, stream, actualEnd);
        }
        finally
        {
            response?.Dispose();
        }
    }

    private async Task<PreparedBlockRead> OpenUncachedRangeStreamAsync(
        FilmVideoCacheEntity entity, long start, long end, CancellationToken token)
    {
        var (response, stream, actualEnd) = await ExecuteWithUpstreamRefreshAsync(
            entity,
            (src, ct) => OpenRangeHttpSegmentAsync(src, start, end, entity.TotalBytes, ct),
            token);
        return new PreparedBlockRead(response, stream, start, actualEnd);
    }

    private BlockFlight GetOrStartBlockFlight(FilmVideoCacheEntity entity, long index)
    {
        var key = (entity.EntityId, index);
        lock (inflightGate)
        {
            if (inflightBlocks.TryGetValue(key, out var existing))
                return existing;
            var created = new BlockFlight(this, entity, index, key);
            inflightBlocks[key] = created;
            return created;
        }
    }

    private void RemoveBlockFlight((string EntityId, long Index) key, BlockFlight flight)
    {
        lock (inflightGate)
        {
            if (inflightBlocks.TryGetValue(key, out var current) && ReferenceEquals(current, flight))
                inflightBlocks.Remove(key);
        }
    }

    private async Task RunBlockFlightAsync(FilmVideoCacheEntity entity, long index, (string EntityId, long Index) key,
        BlockFlight flight, CancellationToken token)
    {
        try
        {
            await FetchAndStoreBlockAsync(entity, index, flight, token);
        }
        catch (Exception error)
        {
            flight.MarkFailed(error);
            throw;
        }
        finally
        {
            RemoveBlockFlight(key, flight);
        }
    }

    private async Task FetchAndStoreBlockAsync(FilmVideoCacheEntity entity, long index, BlockFlight flight, CancellationToken token)
    {
        long blockStart = index * entity.BlockSizeBytes;
        long blockEnd = Math.Min(entity.TotalBytes - 1, blockStart + entity.BlockSizeBytes - 1);
        long expectedLength = blockEnd - blockStart + 1;
        string tempPath = Path.Combine(root, $"{entity.EntityId}-{index}.{Guid.NewGuid():N}.tmp");
        bool moved = false;
        SafeFileHandle? writeHandle = null;
        byte[]? poolBuffer = null;

        try
        {
            poolBuffer = ArrayPool<byte>.Shared.Rent(StreamReadBufferSize);
            long cursor = blockStart;
            long written = 0;

            while (cursor <= blockEnd)
            {
                token.ThrowIfCancellationRequested();
                var (response, stream, actualEnd) = await ExecuteWithUpstreamRefreshAsync(
                    entity,
                    (src, ct) => OpenRangeHttpSegmentAsync(src, cursor, blockEnd, entity.TotalBytes, ct),
                    token);
                using (response)
                await using (stream)
                {
                    if (writeHandle is null)
                    {
                        writeHandle = File.OpenHandle(tempPath, FileMode.CreateNew, FileAccess.Write,
                            FileShare.Read | FileShare.Delete, FileOptions.Asynchronous | FileOptions.SequentialScan);
                        flight.MarkStreaming(tempPath, expectedLength);
                    }

                    long segmentExpected = actualEnd - cursor + 1;
                    long segmentRead = 0;
                    while (segmentRead < segmentExpected)
                    {
                        int toRead = checked((int)Math.Min(poolBuffer.Length, segmentExpected - segmentRead));
                        int read = await stream.ReadAsync(poolBuffer.AsMemory(0, toRead), token);
                        if (read <= 0)
                            throw new InvalidDataException("The upstream returned an incomplete byte range.");
                        await RandomAccess.WriteAsync(writeHandle, poolBuffer.AsMemory(0, read), written, token);
                        written += read;
                        segmentRead += read;
                        flight.AdvanceWritten(written);
                    }
                    cursor = actualEnd + 1;
                }
            }

            if (written != expectedLength)
                throw new InvalidDataException("The upstream returned an incomplete byte range.");

            writeHandle?.Dispose();
            writeHandle = null;

            bool committed = await CommitTempBlockAsync(entity, index, tempPath, expectedLength, flight, () => moved = true, token);
            if (!committed)
                flight.MarkCompletedWithoutCommit();
        }
        finally
        {
            writeHandle?.Dispose();
            if (poolBuffer is not null) ArrayPool<byte>.Shared.Return(poolBuffer);
            if (!moved) TryDeleteTempFile(tempPath);
        }
    }

    private async Task<bool> CommitTempBlockAsync(FilmVideoCacheEntity entity, long index, string tempPath,
        long expectedLength, BlockFlight flight, Action onMoved, CancellationToken token)
    {
        await blockWriteGate.WaitAsync(token);
        try
        {
            if (!Enabled) return false;
            if (HasBlock(entity.EntityId, index)) return false;
            if (await store.ReadEntityAsync(entity.EntityId, token) is null) return false;
            if (!File.Exists(tempPath)) return false;

            bool pinned;
            lock (prefetchGate) pinned = window?.Pins(entity.EntityId, index) == true;
            string file = $"{entity.EntityId}-{index}.blk";
            string blkPath = Path.Combine(root, file);
            File.Move(tempPath, blkPath, overwrite: true);
            onMoved();

            long now = Now();
            long delta;
            try
            {
                delta = await store.SaveBlockAsync(new(entity.EntityId, index, file, expectedLength, pinned, now), CancellationToken.None);
            }
            catch
            {
                TryDeleteTempFile(blkPath);
                throw;
            }

            if (cachedStoredBytes is { } stored) cachedStoredBytes = Math.Max(0, stored + delta);
            lock (coverageGate)
            {
                if (!coverageByEntity.TryGetValue(entity.EntityId, out var blocks)) coverageByEntity[entity.EntityId] = blocks = [];
                blocks.Add(index);
                if (!blockMetaByEntity.TryGetValue(entity.EntityId, out var meta)) blockMetaByEntity[entity.EntityId] = meta = [];
                meta[index] = (file, expectedLength);
            }
            lastTouches[(entity.EntityId, index)] = now;
            flight.MarkCommitted();
            CoverageChanged?.Invoke(entity.EntityId);
            await EvictAsync(CancellationToken.None);
            return true;
        }
        finally { blockWriteGate.Release(); }
    }

    private async Task EnsureBlockCachedAsync(FilmVideoCacheEntity entity, long index, CancellationToken token)
    {
        if (HasBlock(entity.EntityId, index)) return;
        var flight = GetOrStartBlockFlight(entity, index);
        await flight.CompletionTask.WaitAsync(token);
    }

    private static void TryDeleteTempFile(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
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
            if (bytes == 0) Volatile.Write(ref limitBytes, 0);
            await DrainPrefetchAsync();
            await DrainInflightAsync();
            await blockWriteGate.WaitAsync(token);
            try
            {
                Volatile.Write(ref limitBytes, bytes);
                if (bytes == 0) await DeleteCacheAsync(token);
                else
                {
                    Window? active;
                    lock (prefetchGate) active = window;
                    if (active is not null && !active.Playback.IsCancellationRequested)
                        await PublishWindowAsync(active.Entity, active.Center, active.Playback, active.CompleteToTail);
                    else await ReleaseWindowAsync();
                }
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
        lock (prefetchGate) window = null;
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
        foreach (var path in Directory.EnumerateFiles(root))
        {
            if (path.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase))
            {
                TryDeleteTempFile(path);
                continue;
            }
            File.Delete(path);
        }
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
                var (removedBytes, removedEntities) = await store.DeleteBlocksAsync([block], token);
                if (cachedStoredBytes is { } stored) cachedStoredBytes = Math.Max(0, stored - removedBytes);
                string path = Path.Combine(root, block.Filename);
                try { if (File.Exists(path)) File.Delete(path); } catch (IOException) { }
                foreach (string removedEntityId in removedEntities) RemovePausedPositionsForEntity(removedEntityId);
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

    internal Task<PreparedBlockRead> PrepareFirstBlockAsync(string entityId, long start, long end, CancellationToken token)
    {
        FilmVideoCacheEntity entity;
        lock (sources) entity = sources[entityId].Entity;
        if (start < 0 || end < start || end >= entity.TotalBytes) throw new ArgumentOutOfRangeException(nameof(start));
        return PrepareBlockReadAsync(entity, start, end, token);
    }

    private async Task<PreparedBlockRead> PrepareBlockReadAsync(FilmVideoCacheEntity entity, long cursor, long end, CancellationToken token)
    {
        long index = cursor / entity.BlockSizeBytes;
        long blockStart = index * entity.BlockSizeBytes;
        long blockEnd = Math.Min(entity.TotalBytes - 1, blockStart + entity.BlockSizeBytes - 1);
        long offset = cursor - blockStart;

        var (handle, needsRepair) = TryOpenCachedBlockHandle(entity, index);
        if (handle is not null) return new PreparedBlockRead(entity.EntityId, index, handle, this);
        if (needsRepair) await RepairCorruptBlockAsync(entity.EntityId, index, token);

        if (!Enabled)
            return await OpenUncachedRangeStreamAsync(entity, cursor, end, token);

        if (offset > ProgressiveAttachMaxAheadBytes)
        {
            BlockFlight? existingFlight;
            lock (inflightGate) inflightBlocks.TryGetValue((entity.EntityId, index), out existingFlight);
            if (existingFlight is null || existingFlight.WrittenBytes + ProgressiveAttachMaxAheadBytes < offset)
                return await OpenUncachedRangeStreamAsync(entity, cursor, Math.Min(end, blockEnd), token);
        }

        var flight = GetOrStartBlockFlight(entity, index);
        await flight.WaitForHeadersReadyAsync(token);

        var (state, tempPath, _, _) = flight.Snapshot();
        if (state == BlockFlightState.Committed)
        {
            var (committedHandle, committedNeedsRepair) = TryOpenCachedBlockHandle(entity, index);
            if (committedHandle is not null) return new PreparedBlockRead(entity.EntityId, index, committedHandle, this);
            if (committedNeedsRepair) await RepairCorruptBlockAsync(entity.EntityId, index, token);
            return await OpenUncachedRangeStreamAsync(entity, cursor, Math.Min(end, blockEnd), token);
        }

        if (tempPath is not null)
        {
            try
            {
                var tempHandle = File.OpenHandle(tempPath, FileMode.Open, FileAccess.Read,
                    FileShare.ReadWrite | FileShare.Delete, FileOptions.Asynchronous | FileOptions.RandomAccess);
                return new PreparedBlockRead(index, blockStart, tempHandle, flight);
            }
            catch (Exception error) when (error is FileNotFoundException or UnauthorizedAccessException or IOException)
            {
                try { await flight.CompletionTask.WaitAsync(token); }
                catch (OperationCanceledException) when (token.IsCancellationRequested || disposeCts.IsCancellationRequested) { throw; }
                catch (FilmVideoUpstreamExpiredException) { throw; }
                catch (Exception) { }
            }
        }
        else
        {
            try { await flight.CompletionTask.WaitAsync(token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested || disposeCts.IsCancellationRequested) { throw; }
            catch (FilmVideoUpstreamExpiredException) { throw; }
            catch (Exception) { }
        }

        var (afterHandle, afterNeedsRepair) = TryOpenCachedBlockHandle(entity, index);
        if (afterHandle is not null) return new PreparedBlockRead(entity.EntityId, index, afterHandle, this);
        if (afterNeedsRepair) await RepairCorruptBlockAsync(entity.EntityId, index, token);
        return await OpenUncachedRangeStreamAsync(entity, cursor, Math.Min(end, blockEnd), token);
    }

    private static async Task StreamHandleSliceAsync(SafeFileHandle handle, long fileOffset, long count,
        byte[] buffer, Stream destination, CancellationToken token)
    {
        long remaining = count;
        long pos = fileOffset;
        while (remaining > 0)
        {
            int toRead = checked((int)Math.Min(remaining, buffer.Length));
            int read = await RandomAccess.ReadAsync(handle, buffer.AsMemory(0, toRead), pos, token);
            if (read <= 0) throw new EndOfStreamException("Cached block ended unexpectedly.");
            await destination.WriteAsync(buffer.AsMemory(0, read), token);
            pos += read;
            remaining -= read;
        }
    }

    private static async Task StreamProgressiveSliceAsync(SafeFileHandle handle, BlockFlight flight,
        long fileOffset, long count, byte[] buffer, Stream destination, CancellationToken token)
    {
        long remaining = count;
        long pos = fileOffset;
        while (remaining > 0)
        {
            long written = await flight.WaitForBytesAsync(pos + 1, token);
            if (written <= pos) throw new EndOfStreamException("Progressive block ended unexpectedly.");
            int toRead = checked((int)Math.Min(remaining, Math.Min(buffer.Length, written - pos)));
            int read = await RandomAccess.ReadAsync(handle, buffer.AsMemory(0, toRead), pos, token);
            if (read <= 0) throw new EndOfStreamException("Progressive block ended unexpectedly.");
            await destination.WriteAsync(buffer.AsMemory(0, read), token);
            pos += read;
            remaining -= read;
        }
    }

    private static async Task StreamNetworkSliceAsync(Stream source, long count, byte[] buffer, Stream destination,
        CancellationToken token)
    {
        long remaining = count;
        while (remaining > 0)
        {
            int toRead = checked((int)Math.Min(remaining, buffer.Length));
            int read = await source.ReadAsync(buffer.AsMemory(0, toRead), token);
            if (read <= 0) throw new InvalidDataException("The upstream returned an incomplete byte range.");
            await destination.WriteAsync(buffer.AsMemory(0, read), token);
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
                PreparedBlockRead prepared;
                if (firstBlockRead is not null)
                {
                    prepared = firstBlockRead;
                    firstBlockRead = null;
                }
                else
                {
                    prepared = await PrepareBlockReadAsync(entity, cursor, end, token);
                }

                try
                {
                    if (prepared.NetworkStream is { } networkStream)
                    {
                        long segmentEnd = Math.Min(end, prepared.StreamEnd);
                        long count = segmentEnd - cursor + 1;
                        await StreamNetworkSliceAsync(networkStream, count, poolBuffer, destination, token);
                        cursor += count;
                    }
                    else if (prepared.Flight is { } flight && prepared.Handle is { } tempHandle)
                    {
                        long blockStart = prepared.BlockStart;
                        long blockEnd = Math.Min(entity.TotalBytes - 1, blockStart + entity.BlockSizeBytes - 1);
                        long fileOffset = cursor - blockStart;
                        long count = Math.Min(end, blockEnd) - cursor + 1;
                        await StreamProgressiveSliceAsync(tempHandle, flight, fileOffset, count, poolBuffer, destination, token);
                        cursor += count;
                    }
                    else if (prepared.Handle is { } cachedHandle)
                    {
                        long blockStart = prepared.BlockIndex * entity.BlockSizeBytes;
                        long blockEnd = Math.Min(entity.TotalBytes - 1, blockStart + entity.BlockSizeBytes - 1);
                        long fileOffset = cursor - blockStart;
                        long count = Math.Min(end, blockEnd) - cursor + 1;
                        await StreamHandleSliceAsync(cachedHandle, fileOffset, count, poolBuffer, destination, token);
                        cursor += count;
                    }
                }
                finally
                {
                    prepared.Dispose();
                }
            }
        }
        finally
        {
            firstBlockRead?.Dispose();
            ArrayPool<byte>.Shared.Return(poolBuffer);
        }
    }

    private bool ShouldSkipPrefetch(FilmVideoCacheEntity entity, CancellationToken playback, bool completeToTail) =>
        playback.IsCancellationRequested ||
        (completeToTail && upstreamBindings.TryGetValue(entity.EntityId, out var binding) &&
         binding.State is UpstreamBindingState.Pending or UpstreamBindingState.Standby or UpstreamBindingState.StandbyDeferred);

    private bool HasAnyPrefetchCandidateLocked(string entityId)
    {
        if (window is not { } active || active.Entity.EntityId != entityId) return false;
        lock (coverageGate)
        {
            coverageByEntity.TryGetValue(entityId, out var cached);
            bool Needs(long index) =>
                index >= 0 && index <= active.Tail &&
                active.Pins(entityId, index) &&
                !claimedPrefetchBlocks.Contains(index) &&
                (cached is null || !cached.Contains(index));

            if (Needs(0) || Needs(active.Tail)) return true;
            for (long i = active.First; i <= active.Last; i++)
                if (Needs(i)) return true;
        }
        return false;
    }

    private bool TryClaimNextPrefetchBlockLocked(string entityId, out long index)
    {
        index = -1;
        if (window is not { } active || active.Entity.EntityId != entityId) return false;

        lock (coverageGate)
        {
            coverageByEntity.TryGetValue(entityId, out var cached);

            bool TryPick(long candidate)
            {
                if (candidate < 0 || candidate > active.Tail) return false;
                if (!active.Pins(entityId, candidate)) return false;
                if (claimedPrefetchBlocks.Contains(candidate)) return false;
                if (cached is not null && cached.Contains(candidate)) return false;
                claimedPrefetchBlocks.Add(candidate);
                return true;
            }

            long immediateEnd = Math.Min(active.Last, active.Center + 2);
            for (long i = active.Center; i <= immediateEnd; i++)
            {
                if (TryPick(i)) { index = i; return true; }
            }
            if (active.Center == active.Tail && TryPick(active.Tail))
            {
                index = active.Tail;
                return true;
            }

            if (TryPick(0)) { index = 0; return true; }
            if (TryPick(active.Tail)) { index = active.Tail; return true; }

            long forwardStart = Math.Max(active.First, active.Center + 3);
            for (long i = forwardStart; i <= active.Last; i++)
            {
                if (TryPick(i)) { index = i; return true; }
            }

            long backwardStart = Math.Min(active.Last, active.Center - 1);
            for (long i = backwardStart; i >= active.First; i--)
            {
                if (TryPick(i)) { index = i; return true; }
            }
        }
        return false;
    }

    private void StartPrefetchLocked(FilmVideoCacheEntity entity, CancellationToken playback)
    {
        if (prefetchTask is not null || playback.IsCancellationRequested || disposed != 0) return;
        if (!HasAnyPrefetchCandidateLocked(entity.EntityId)) return;
        var cts = CancellationTokenSource.CreateLinkedTokenSource(disposeCts.Token, playback);
        prefetchCts = cts;
        prefetchWake = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        prefetchTask = PrefetchLoopAsync(entity, playback, cts);
    }

    private async Task PrefetchLoopAsync(FilmVideoCacheEntity entity, CancellationToken playback, CancellationTokenSource myCts)
    {
        var token = myCts.Token;
        var activeTasks = new List<Task>(3);
        bool ownsDispose = false;
        Exception? fatal = null;
        try
        {
            while (!token.IsCancellationRequested)
            {
                Task? wakeTask = null;
                lock (prefetchGate)
                {
                    if (!ReferenceEquals(prefetchCts, myCts) || window is null || window.Entity.EntityId != entity.EntityId)
                        break;

                    while (activeTasks.Count < 3 && TryClaimNextPrefetchBlockLocked(entity.EntityId, out long nextIndex))
                    {
                        activeTasks.Add(RunPrefetchWorkerAsync(entity, nextIndex, myCts));
                    }

                    if (activeTasks.Count == 0)
                    {
                        if (ReferenceEquals(prefetchCts, myCts))
                        {
                            prefetchCts = null;
                            prefetchTask = null;
                            prefetchWake = null;
                            ownsDispose = true;
                        }
                        break;
                    }

                    if (activeTasks.Count < 3)
                    {
                        if (prefetchWake is null || prefetchWake.Task.IsCompleted)
                            prefetchWake = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                        wakeTask = prefetchWake.Task;
                    }
                }

                if (wakeTask is not null)
                {
                    var waitList = new List<Task>(activeTasks.Count + 1);
                    waitList.AddRange(activeTasks);
                    waitList.Add(wakeTask);
                    await Task.WhenAny(waitList);
                }
                else
                {
                    await Task.WhenAny(activeTasks);
                }

                for (int i = activeTasks.Count - 1; i >= 0; i--)
                {
                    if (!activeTasks[i].IsCompleted) continue;
                    var finished = activeTasks[i];
                    activeTasks.RemoveAt(i);
                    try { await finished; }
                    catch (OperationCanceledException) when (token.IsCancellationRequested) { }
                    catch (FilmVideoUpstreamExpiredException) { myCts.Cancel(); }
                    catch (Exception error)
                    {
                        fatal ??= error;
                        myCts.Cancel();
                    }
                }
            }

            if (activeTasks.Count > 0)
            {
                try { await Task.WhenAll(activeTasks); }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { }
                catch (FilmVideoUpstreamExpiredException) { }
                catch (Exception error) { fatal ??= error; }
            }

            if (fatal is not null && !disposeCts.IsCancellationRequested && !playback.IsCancellationRequested)
                DebugLog.Warn(DebugCategories.FilmPlayback, "cache", "prefetch.failed", error: fatal);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (FilmVideoUpstreamExpiredException) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "cache", "prefetch.failed", error: error);
        }
        finally
        {
            if (!ownsDispose)
            {
                lock (prefetchGate)
                {
                    if (ReferenceEquals(prefetchCts, myCts))
                    {
                        prefetchCts = null;
                        prefetchTask = null;
                        prefetchWake = null;
                        ownsDispose = true;
                    }
                }
            }
            if (ownsDispose) myCts.Dispose();
        }
    }

    private async Task RunPrefetchWorkerAsync(FilmVideoCacheEntity entity, long index, CancellationTokenSource myCts)
    {
        try
        {
            await EnsureBlockCachedAsync(entity, index, myCts.Token);
        }
        finally
        {
            lock (prefetchGate) claimedPrefetchBlocks.Remove(index);
        }
    }

    private async Task DrainInflightAsync()
    {
        Task[] blockTasks;
        lock (inflightGate)
            blockTasks = inflightBlocks.Values.Select(flight => flight.CompletionTask).ToArray();
        var refreshTasks = inflightRefreshes.Values.Where(value => value.IsValueCreated).Select(value => (Task)value.Value).ToArray();
        if (blockTasks.Length > 0 || refreshTasks.Length > 0)
            try { await Task.WhenAll(blockTasks.Concat(refreshTasks)); } catch (Exception) { }
        inflightRefreshes.Clear();
    }

    private async Task DrainPrefetchAsync()
    {
        CancellationTokenSource? cts;
        Task? task;
        lock (prefetchGate)
        {
            cts = prefetchCts;
            task = prefetchTask;
            prefetchCts = null;
            prefetchTask = null;
            prefetchWake?.TrySetResult();
            prefetchWake = null;
        }
        if (cts is not null)
        {
            try { cts.Cancel(); } catch (ObjectDisposedException) { }
        }
        if (task is not null)
        {
            try { await task; }
            catch (OperationCanceledException) { }
        }
        cts?.Dispose();
    }

    private static bool TryComputeWindowBounds(FilmVideoCacheEntity entity, long center, long limit,
        out long tail, out bool whole, out long first, out long last)
    {
        tail = (entity.TotalBytes - 1) / entity.BlockSizeBytes;
        long endpoints = Math.Min(entity.TotalBytes, entity.BlockSizeBytes) +
            (tail == 0 ? 0 : entity.TotalBytes - tail * entity.BlockSizeBytes);
        if (endpoints > limit)
        {
            whole = false;
            first = 1;
            last = 0;
            return false;
        }
        whole = entity.TotalBytes <= limit;
        if (whole)
        {
            first = 0;
            last = tail;
            return true;
        }
        long budget = Math.Max(2, limit / entity.BlockSizeBytes);
        long interior = budget - 2;
        if (interior <= 0 || tail <= 1)
        {
            first = 1;
            last = 0;
            return true;
        }
        long back = Math.Min(interior, budget / 4);
        first = Math.Max(1, center - back);
        last = Math.Min(tail - 1, first + interior - 1);
        if (last - first + 1 < interior)
            first = Math.Max(1, last - interior + 1);
        return true;
    }

    internal async Task UpdatePlaybackWindowAsync(string entityId, long positionByte, CancellationToken token, bool completeToTail = false)
    {
        await gate.WaitAsync(token);
        try
        {
            if (!Enabled || disposed != 0 || token.IsCancellationRequested) return;
            long limit = Volatile.Read(ref limitBytes);
            FilmVideoCacheEntity? knownEntity = null;
            lock (sources)
            {
                if (sources.TryGetValue(entityId, out var sourceInfo))
                    knownEntity = sourceInfo.Entity;
            }
            if (knownEntity is not null)
            {
                long fastCenter = Math.Clamp(positionByte, 0, Math.Max(0, knownEntity.TotalBytes - 1)) / knownEntity.BlockSizeBytes;
                bool validBounds = TryComputeWindowBounds(knownEntity, fastCenter, limit,
                    out long fastTail, out _, out long fastFirst, out long fastLast);
                lock (prefetchGate)
                {
                    if (validBounds && window is { } active &&
                        active.Entity.EntityId == entityId && active.Playback == token &&
                        active.First == fastFirst && active.Last == fastLast && active.Tail == fastTail)
                    {
                        window = active with { Center = fastCenter, CompleteToTail = completeToTail };
                        if (!ShouldSkipPrefetch(knownEntity, token, completeToTail))
                        {
                            if (prefetchTask is not null)
                                prefetchWake?.TrySetResult();
                            else
                                StartPrefetchLocked(knownEntity, token);
                        }
                        return;
                    }
                }
            }

            bool keepPrefetch;
            lock (prefetchGate)
            {
                if (window is { } active && active.Entity.EntityId == entityId && active.Playback == token)
                {
                    long centerForDistance = Math.Clamp(positionByte, 0, Math.Max(0, active.Entity.TotalBytes - 1)) / active.Entity.BlockSizeBytes;
                    long keepDistanceBlocks = Math.Max(1, KeepSlidingPrefetchDistanceBytes / active.Entity.BlockSizeBytes);
                    keepPrefetch = Math.Abs(centerForDistance - active.Center) <= keepDistanceBlocks;
                }
                else
                {
                    keepPrefetch = false;
                }
            }

            if (!keepPrefetch)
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
                long center = Math.Clamp(positionByte, 0, Math.Max(0, entity.TotalBytes - 1)) / entity.BlockSizeBytes;
                await PublishWindowAsync(entity, center, token, completeToTail);
            }
            finally { blockWriteGate.Release(); }
        }
        finally { gate.Release(); }
    }

    private async Task PublishWindowAsync(FilmVideoCacheEntity entity, long center, CancellationToken playback, bool completeToTail = false)
    {
        long limit = Volatile.Read(ref limitBytes);
        if (!TryComputeWindowBounds(entity, center, limit, out long tail, out _, out long first, out long last))
        {
            await ReleaseWindowAsync();
            return;
        }
        var next = new Window(entity, center, first, last, tail, playback, completeToTail);
        await store.SetWindowPinsAsync(entity.EntityId, first, last, tail, playback);
        lock (prefetchGate) window = next;
        await EvictAsync(CancellationToken.None);
        lock (prefetchGate)
        {
            if (window != next || ShouldSkipPrefetch(entity, playback, completeToTail))
                return;
            if (prefetchTask is not null)
                prefetchWake?.TrySetResult();
            else
                StartPrefetchLocked(entity, playback);
        }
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
        lock (prefetchGate) window = null;
        await store.ReleasePinsAsync();
        await EvictAsync(CancellationToken.None);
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

        var candidates = new List<FilmVideoCacheBlock>();
        var seen = new HashSet<(string EntityId, long BlockIndex)>();
        long plannedBytes = 0;

        bool TryCollect(FilmVideoCacheBlock block)
        {
            var key = (block.EntityId, block.BlockIndex);
            if (!seen.Add(key)) return false;
            lock (coverageGate)
            {
                if (readingBlocks.TryGetValue(key, out int readers) && readers > 0)
                    return false;
            }
            candidates.Add(block);
            plannedBytes += block.ByteLength;
            return plannedBytes >= excess;
        }

        var context = Volatile.Read(ref shortVideoEviction);
        if (context is null)
        {
            FilmVideoCacheBlock? cursor = null;
            while (plannedBytes < excess)
            {
                var rows = await store.ReadEvictionCandidatesPageAsync(cursor, 64, token);
                foreach (var block in rows)
                {
                    if (TryCollect(block)) break;
                }
                if (rows.Count < 64) break;
                cursor = rows[^1];
            }
        }
        else
        {
            string? activeWindowEntityId;
            lock (prefetchGate) activeWindowEntityId = window?.Entity.EntityId;
            var protectedIds = context.EntityEpisodeOrders.Keys.ToHashSet(StringComparer.Ordinal);
            if (activeWindowEntityId is not null) protectedIds.Add(activeWindowEntityId);
            if (context.ActiveEntityId is { } currentId) protectedIds.Add(currentId);
            if (protectedIds.Count <= 500)
            {
                FilmVideoCacheBlock? cursor = null;
                while (plannedBytes < excess)
                {
                    var rows = await store.ReadOtherSeriesEvictionPageAsync(protectedIds, cursor, token);
                    foreach (var block in rows)
                    {
                        if (TryCollect(block)) break;
                    }
                    if (rows.Count < 64) break;
                    cursor = rows[^1];
                }
            }
            else
            {
                FilmVideoCacheBlock? cursor = null;
                while (plannedBytes < excess)
                {
                    var rows = await store.ReadEvictionCandidatesPageAsync(cursor, 64, token);
                    foreach (var block in rows)
                    {
                        if (protectedIds.Contains(block.EntityId)) continue;
                        if (TryCollect(block)) break;
                    }
                    if (rows.Count < 64) break;
                    cursor = rows[^1];
                }
            }
            if (plannedBytes < excess)
            {
                var seriesBlocks = new List<FilmVideoCacheBlock>();
                foreach (string entityId in context.EntityEpisodeOrders.Keys)
                {
                    if (entityId == activeWindowEntityId || entityId == context.ActiveEntityId) continue;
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
                    if (TryCollect(block)) break;
                }
            }
        }

        if (candidates.Count == 0) return;

        var toDelete = new List<FilmVideoCacheBlock>(candidates.Count);
        var removedMeta = new List<(FilmVideoCacheBlock Block, bool HadCoverage, (string Filename, long ByteLength)? Meta)>(candidates.Count);
        lock (coverageGate)
        {
            foreach (var block in candidates)
            {
                var key = (block.EntityId, block.BlockIndex);
                if (readingBlocks.TryGetValue(key, out int readers) && readers > 0)
                    continue;
                bool hadCoverage = coverageByEntity.TryGetValue(block.EntityId, out var blocks) && blocks.Remove(block.BlockIndex);
                (string Filename, long ByteLength)? priorMeta = null;
                if (blockMetaByEntity.TryGetValue(block.EntityId, out var meta) && meta.Remove(block.BlockIndex, out var entry))
                    priorMeta = entry;
                toDelete.Add(block);
                removedMeta.Add((block, hadCoverage, priorMeta));
            }
        }

        if (toDelete.Count == 0) return;

        long removedBytes;
        IReadOnlyList<string> removedEntities;
        try
        {
            (removedBytes, removedEntities) = await store.DeleteBlocksAsync(toDelete, token);
        }
        catch
        {
            lock (coverageGate)
            {
                foreach (var (block, hadCoverage, priorMeta) in removedMeta)
                {
                    if (hadCoverage)
                    {
                        if (!coverageByEntity.TryGetValue(block.EntityId, out var blocks))
                            coverageByEntity[block.EntityId] = blocks = [];
                        blocks.Add(block.BlockIndex);
                    }
                    if (priorMeta is { } entry)
                    {
                        if (!blockMetaByEntity.TryGetValue(block.EntityId, out var meta))
                            blockMetaByEntity[block.EntityId] = meta = [];
                        meta[block.BlockIndex] = entry;
                    }
                }
            }
            cachedStoredBytes = null;
            throw;
        }

        if (cachedStoredBytes is { } stored) cachedStoredBytes = Math.Max(0, stored - removedBytes);
        var affectedEntities = new HashSet<string>(StringComparer.Ordinal);
        foreach (var block in toDelete)
        {
            lastTouches.TryRemove((block.EntityId, block.BlockIndex), out _);
            string path = Path.Combine(root, block.Filename);
            try { if (File.Exists(path)) File.Delete(path); } catch (IOException) { }
            affectedEntities.Add(block.EntityId);
        }
        foreach (string removedEntityId in removedEntities) RemovePausedPositionsForEntity(removedEntityId);
        foreach (string affectedEntityId in affectedEntities) CoverageChanged?.Invoke(affectedEntityId);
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
