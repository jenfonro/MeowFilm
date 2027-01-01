using MeowFilm.Core.Debug;
using MeowFilm.Capabilities;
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
    long StartBlock, bool CompleteToTail);
internal enum UpstreamBindingState { Pending, Standby, Active, Expired }

internal sealed class UpstreamBinding(CancellationToken sessionToken)
{
    internal readonly Guid BindingId = Guid.NewGuid();
    internal readonly CancellationTokenSource Session = CancellationTokenSource.CreateLinkedTokenSource(sessionToken);
    internal readonly TaskCompletionSource<FilmVideoSource> Ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal readonly object Gate = new();
    internal UpstreamBindingState State = UpstreamBindingState.Pending;
    internal FilmVideoSource? Source;
    internal bool DownloadTriggered;
}

/// <summary>Range-based disk cache, independent of the script runtime lifetime.</summary>
internal sealed class FilmVideoDiskCache : IAsyncDisposable
{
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
    private readonly object coverageGate = new();
    private readonly Dictionary<string, Func<FilmVideoIdentity, FilmVideoSource, int?, CancellationToken, Task<FilmVideoSource?>>> refreshHandlers = new(StringComparer.Ordinal);
    private readonly HashSet<string> expiredEntities = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> failureStatuses = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, UpstreamBinding> upstreamBindings = new(StringComparer.Ordinal);
    private long limitBytes;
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

    internal async Task<FilmVideoIdentity> IdentifyAsync(FilmVideoSource source, CancellationToken token = default,
        bool associateRoute = true)
    {
        var head = await FetchRangeAsync(source, 0, 65535, token);
        long total = head.TotalBytes;
        var tailStart = Math.Max(0, total - 65536);
        var tail = await FetchRangeAsync(source, tailStart, total - 1, token);
        var headHash = Convert.ToHexString(SHA256.HashData(head.Bytes)).ToLowerInvariant();
        var tailHash = Convert.ToHexString(SHA256.HashData(tail.Bytes)).ToLowerInvariant();
        var id = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes($"v1:{total}:{headHash}:{tailHash}"))).ToLowerInvariant();
        var entity = new FilmVideoCacheEntity(id, total, BlockSize, headHash, tailHash, head.ContentType, 0, Now(), Now());
        await blockWriteGate.WaitAsync(token);
        try
        {
            if (Enabled)
            {
                await store.SaveEntityAsync(entity, token);
                if (associateRoute) await store.SaveRouteEntityAsync(source.RouteKey, id, token);
            }
            lock (expiredEntities) expiredEntities.Remove(id);
            bool routeAssociated = associateRoute;
            lock (sources)
            {
                if (sources.TryGetValue(id, out var prior)) routeAssociated |= prior.AssociateRoute;
                sources[id] = (entity, source, routeAssociated);
            }
            var cachedBlocks = await store.ReadBlocksAsync(id, token);
            lock (coverageGate) coverageByEntity[id] = cachedBlocks.Select(block => block.BlockIndex).ToHashSet();
        }
        finally { blockWriteGate.Release(); }
        return new(id, total, head.ContentType, headHash, tailHash);
    }

    internal async Task<FilmVideoFastStartCandidate?> TryFindFastStartCandidate(string targetId, string contentKind,
        int season, int episode, int globalEpisode, string? directCandidateId, double positionSeconds,
        double durationSeconds, CancellationToken token = default, string? preferredCandidateId = null,
        FilmPreferences? preferences = null)
    {
        if (!Enabled) return null;
        bool hasHistory = double.IsFinite(positionSeconds) && double.IsFinite(durationSeconds) && durationSeconds > 0 && positionSeconds > 0;
        if (!hasHistory) { positionSeconds = 0; durationSeconds = 1; }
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
        foreach (var record in orderedRecords)
        {
            var entity = await store.ReadEntityAsync(record.EntityId, token);
            if (entity is null || entity.TotalBytes <= 0) continue;
            long startByte = Math.Min(entity.TotalBytes - 1, Math.Max(0, (long)(entity.TotalBytes * Math.Clamp(positionSeconds, 0, durationSeconds) / durationSeconds)));
            long startBlock = startByte / entity.BlockSizeBytes;
            long tail = (entity.TotalBytes - 1) / entity.BlockSizeBytes;
            var storedBlocks = await store.ReadBlocksAsync(entity.EntityId, token);
            var blocks = storedBlocks.Where(block =>
            {
                string path = Path.Combine(root, block.Filename);
                long expectedBytes = Math.Min(entity.TotalBytes, (block.BlockIndex + 1) * entity.BlockSizeBytes) - block.BlockIndex * entity.BlockSizeBytes;
                return File.Exists(path) && new FileInfo(path).Length == block.ByteLength && block.ByteLength == expectedBytes;
            }).Select(block => block.BlockIndex).ToHashSet();
            lock (coverageGate) coverageByEntity[entity.EntityId] = blocks;
            if (!blocks.Contains(0) || !blocks.Contains(tail) || !blocks.Contains(startBlock)) continue;
            if (!Uri.TryCreate(record.DisplayUrl, UriKind.Absolute, out var fallbackAddress)) continue;
            lock (sources) sources[entity.EntityId] = (entity,
                new FilmVideoSource(fallbackAddress, new Dictionary<string, string>(), record.RouteKey), false);
            long contiguous = startBlock;
            while (contiguous < tail && blocks.Contains(contiguous + 1)) contiguous++;
            bool complete = contiguous == tail;
            long cachedBytes = Math.Min(entity.TotalBytes, (contiguous + 1) * entity.BlockSizeBytes) - startByte;
            if (!complete && cachedBytes < FastStartThreshold(entity.TotalBytes)) continue;
            return new(record, new(entity.EntityId, entity.TotalBytes, entity.ContentType, entity.HeadSha256, entity.TailSha256), startBlock, complete);
        }
        return null;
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
        Func<string, Uri, CancellationToken, Task>? onRemoteDownloadTriggered)
    {
        var binding = new UpstreamBinding(sessionToken);
        if (upstreamBindings.TryGetValue(candidate.Identity.EntityId, out var prior)) prior.Session.Cancel();
        upstreamBindings[candidate.Identity.EntityId] = binding;
        return await proxy.OpenPending(candidate.Identity, candidate.CompleteToTail, binding, onRemoteDownloadTriggered, sessionToken);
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

    internal async Task SwapUpstream(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token)
    {
        await HotSwapUpstreamAsync(identity, source, token);
        if (upstreamBindings.TryGetValue(identity.EntityId, out var binding))
        {
            lock (binding.Gate)
            {
                binding.Source = source;
                binding.State = UpstreamBindingState.Active;
                binding.Ready.TrySetResult(source);
            }
            proxy.SwapUpstream(identity.EntityId, source);
        }
    }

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
                foreach (var block in blocks)
                {
                    string path = Path.Combine(root, block.Filename);
                    if (File.Exists(path)) File.Delete(path);
                }
                lock (sources) sources.Remove(entityId);
                lock (coverageGate) coverageByEntity.Remove(entityId);
                lock (expiredEntities) expiredEntities.Remove(entityId);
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
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(requestToken, binding.Session.Token);
        FilmVideoSource source;
        try { source = await binding.Ready.Task.WaitAsync(linked.Token); }
        catch (OperationCanceledException) { throw; }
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

    private async Task<byte[]> FetchBlockAsync(FilmVideoCacheEntity entity, long index, CancellationToken token)
    {
        if (IsUpstreamExpired(entity.EntityId)) throw new FilmVideoUpstreamExpiredException();
        FilmVideoSource source = await ResolveDownloadSourceAsync(entity.EntityId, token);
        long start = index * entity.BlockSizeBytes;
        long end = Math.Min(entity.TotalBytes - 1, start + entity.BlockSizeBytes - 1);
        try { return (await FetchRangeAsync(source, start, end, token)).Bytes; }
        catch (OperationCanceledException) { throw; }
        catch (Exception)
        {
            var status = TakeFailureStatus(source.RouteKey);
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
                        var verified = await IdentifyAsync(next, token, associateRoute: false);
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
                catch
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
        string[] affected;
        lock (coverageGate) { affected = coverageByEntity.Keys.ToArray(); coverageByEntity.Clear(); }
        await store.ClearAsync(token);
        foreach (string entityId in affected) CoverageChanged?.Invoke(entityId);
        foreach (var path in Directory.EnumerateFiles(root)) File.Delete(path);
        lock (expiredEntities) expiredEntities.Clear();
    }

    internal Task<FilmVideoCacheStats> GetStatsAsync(CancellationToken token = default) => store.ReadStatsAsync(Volatile.Read(ref limitBytes), token);

    internal async Task StreamRangeAsync(string entityId, long start, long end, Stream destination, CancellationToken token)
    {
        // Open proxy routes remain playable when their on-disk blocks are cleared or evicted.
        FilmVideoCacheEntity entity;
        lock (sources) entity = sources[entityId].Entity;
        if (start < 0 || end < start || end >= entity.TotalBytes) throw new ArgumentOutOfRangeException(nameof(start));
        long cursor = start;
        while (cursor <= end)
        {
            token.ThrowIfCancellationRequested();
            long index = cursor / entity.BlockSizeBytes;
            long blockStart = index * entity.BlockSizeBytes;
            long blockEnd = Math.Min(entity.TotalBytes - 1, blockStart + entity.BlockSizeBytes - 1);
            var bytes = await ReadBlockAsync(entityId, index, token);
            if (bytes is null)
            {
                await ResolveDownloadSourceAsync(entityId, token);
                bytes = await FetchSingleFlightAsync(entity, index, token);
                if (Enabled) await SaveBlockAsync(entity, index, bytes, token);
            }
            int offset = checked((int)(cursor - blockStart));
            int count = checked((int)(Math.Min(end, blockEnd) - cursor + 1));
            await destination.WriteAsync(bytes.AsMemory(offset, count), token);
            cursor += count;
        }
    }

    internal async Task EnsureBlockForReadAsync(string entityId, long index, CancellationToken token)
    {
        if (await ReadBlockAsync(entityId, index, token) is not null) return;
        await ResolveDownloadSourceAsync(entityId, token);
        FilmVideoCacheEntity entity;
        lock (sources) entity = sources[entityId].Entity;
        var bytes = await FetchSingleFlightAsync(entity, index, token);
        if (Enabled) await SaveBlockAsync(entity, index, bytes, token);
    }

    private async Task<byte[]?> ReadBlockAsync(string entityId, long index, CancellationToken token)
    {
        await blockWriteGate.WaitAsync(token);
        try
        {
            var block = (await store.ReadBlocksAsync(entityId, token)).FirstOrDefault(b => b.BlockIndex == index);
            if (block is null) return null;
            string path = Path.Combine(root, block.Filename);
            if (!File.Exists(path))
            {
                await store.DeleteBlockAsync(block, token);
                lock (coverageGate) if (coverageByEntity.TryGetValue(entityId, out var blocks)) blocks.Remove(index);
                CoverageChanged?.Invoke(entityId);
                return null;
            }
            var bytes = await File.ReadAllBytesAsync(path, token);
            await store.TouchAsync(entityId, index, Now(), token);
            return bytes;
        }
        finally { blockWriteGate.Release(); }
    }

    private async Task PrefetchAsync(FilmVideoCacheEntity entity, long first, long last, CancellationToken token)
    {
        try
        {
            long tail = (entity.TotalBytes - 1) / entity.BlockSizeBytes;
            for (long index = first; index <= last; index++) await PrefetchBlockAsync(entity, index, token);
            if (entity.TotalBytes <= limitBytes && first > 0)
                for (long index = 0; index < first; index++) await PrefetchBlockAsync(entity, index, token);

            async Task PrefetchBlockAsync(FilmVideoCacheEntity item, long index, CancellationToken ct)
            {
                ct.ThrowIfCancellationRequested();
                var blocks = await store.ReadBlocksAsync(item.EntityId, ct);
                if (blocks.Any(b => b.BlockIndex == index)) return;
                var fetched = await FetchSingleFlightAsync(item, index, ct);
                await SaveBlockAsync(item, index, fetched, ct);
            }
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
            if (window is { } active && active.Entity.EntityId == entityId && active.Center == center &&
                active.Playback == token && prefetchTask is not null) return;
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
            binding.State is UpstreamBindingState.Pending or UpstreamBindingState.Standby)) return;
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
            await store.SaveBlockAsync(new(entity.EntityId, index, file, bytes.LongLength, pinned, Now()));
            lock (coverageGate) { if (!coverageByEntity.TryGetValue(entity.EntityId, out var blocks)) coverageByEntity[entity.EntityId] = blocks = []; blocks.Add(index); }
            CoverageChanged?.Invoke(entity.EntityId);
            await EvictAsync(CancellationToken.None);
        }
        finally { blockWriteGate.Release(); }
    }

    private async Task EvictAsync(CancellationToken token)
    {
        var stats = await store.ReadStatsAsync(limitBytes, token);
        long excess = stats.StoredBytes - limitBytes;
        if (excess <= 0) return;
        foreach (var block in await store.ReadEvictionCandidatesAsync(token))
        {
            if (excess <= 0) break;
            var path = Path.Combine(root, block.Filename);
            if (File.Exists(path)) File.Delete(path);
            await store.DeleteBlockAsync(block, token);
            lock (coverageGate) if (coverageByEntity.TryGetValue(block.EntityId, out var blocks)) blocks.Remove(block.BlockIndex);
            CoverageChanged?.Invoke(block.EntityId);
            excess -= block.ByteLength;
        }
    }

    private async Task<(byte[] Bytes, long TotalBytes, string ContentType)> FetchRangeAsync(FilmVideoSource source, long start, long end, CancellationToken token)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, source.Url);
        request.Headers.Range = new RangeHeaderValue(start, end);
        foreach (var header in source.Headers) request.Headers.TryAddWithoutValidation(header.Key, header.Value);
        using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
        if (!response.IsSuccessStatusCode)
        {
            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.Gone)
                lock (failureStatuses) failureStatuses[source.RouteKey] = (int)response.StatusCode;
            response.EnsureSuccessStatusCode();
        }
        var contentRange = response.Content.Headers.ContentRange;
        if (response.StatusCode != HttpStatusCode.PartialContent || contentRange is null || contentRange.From != start ||
            contentRange.Length is null || contentRange.To != Math.Min(end, contentRange.Length.Value - 1))
            throw new InvalidDataException("The upstream did not satisfy the requested byte range.");
        var bytes = await response.Content.ReadAsByteArrayAsync(token);
        if (bytes.LongLength != contentRange.To - start + 1)
            throw new InvalidDataException("The upstream returned an incomplete byte range.");
        long total = contentRange.Length.Value;
        return (bytes, total, response.Content.Headers.ContentType?.MediaType ?? "application/octet-stream");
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
