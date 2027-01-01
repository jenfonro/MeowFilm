using MeowFilm.Core.Debug;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;

namespace MeowFilm.Capabilities.Film.PlaybackCache;

internal sealed record FilmVideoSource(Uri Url, IReadOnlyDictionary<string, string> Headers, string RouteKey);
internal sealed class FilmVideoUpstreamExpiredException : IOException { }
internal sealed record FilmVideoIdentity(string EntityId, long TotalBytes, string ContentType, string HeadSha256, string TailSha256);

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
    private long upstreamGeneration;
    private readonly Dictionary<string, int> failureStatuses = new(StringComparer.Ordinal);
    private long limitBytes;
    private readonly CancellationTokenSource disposeCts = new();
    private CancellationTokenSource? prefetchCts;
    private Task? prefetchTask;
    private int disposed;
    private sealed record Window(FilmVideoCacheEntity Entity, long Center, long First, long Last,
        long Tail, CancellationToken Playback)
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

    internal Task<Uri> OpenAsync(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token) =>
        proxy.OpenAsync(identity, source, token);

    internal event Action<string, Uri>? UpstreamSwapped;

    internal async Task HotSwapUpstreamAsync(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token)
    {
        bool associate;
        lock (sources)
        {
            var prior = sources[identity.EntityId];
            associate = prior.AssociateRoute;
            sources[identity.EntityId] = (prior.Entity, source, associate);
            Interlocked.Increment(ref upstreamGeneration);
            lock (expiredEntities) expiredEntities.Remove(identity.EntityId);
        }
        await proxy.HotSwapUpstreamAsync(identity.EntityId, source, token);
        UpstreamSwapped?.Invoke(identity.EntityId, source.Url);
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
    }

    private async Task<byte[]> FetchBlockAsync(FilmVideoCacheEntity entity, long index, CancellationToken token)
    {
        if (IsUpstreamExpired(entity.EntityId)) throw new FilmVideoUpstreamExpiredException();
        FilmVideoSource source;
        lock (sources) source = sources[entity.EntityId].Source;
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
                long generation = Volatile.Read(ref upstreamGeneration);
                try { return (await FetchRangeAsync(refreshed, start, end, token)).Bytes; }
                catch (OperationCanceledException) { throw; }
                catch
                {
                    if (generation == Volatile.Read(ref upstreamGeneration)) MarkUpstreamExpired(entity.EntityId);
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
                    await PublishWindowAsync(active.Entity, active.Center, active.Playback);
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

    internal async Task UpdatePlaybackWindowAsync(string entityId, long positionByte, CancellationToken token)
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
                await PublishWindowAsync(entity, center, token);
            }
            finally { blockWriteGate.Release(); }
        }
        finally { gate.Release(); }
    }

    private async Task PublishWindowAsync(FilmVideoCacheEntity entity, long center, CancellationToken playback)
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
        var next = new Window(entity, center, first, last, tail, playback);
        await store.SetWindowPinsAsync(entity.EntityId, first, last, tail, playback);
        window = next;
        await EvictAsync(CancellationToken.None);
        if (playback.IsCancellationRequested) return;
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
        await gate.WaitAsync();
        try
        {
            await DrainPrefetchAsync();
            await DrainInflightAsync();
            await proxy.DisposeAsync();
            await store.ReleasePinsAsync();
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
