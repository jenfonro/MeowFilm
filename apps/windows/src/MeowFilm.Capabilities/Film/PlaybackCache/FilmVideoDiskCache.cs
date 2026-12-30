using MeowFilm.Core.Debug;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;

namespace MeowFilm.Capabilities.Film.PlaybackCache;

internal sealed record FilmVideoSource(Uri Url, IReadOnlyDictionary<string, string> Headers, string RouteKey);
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
    private readonly Dictionary<string, (FilmVideoCacheEntity Entity, FilmVideoSource Source)> sources = new(StringComparer.Ordinal);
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
            lock (sources) sources[id] = (entity, source);
        }
        finally { blockWriteGate.Release(); }
        return new(id, total, head.ContentType, headHash, tailHash);
    }

    internal Task<Uri> OpenAsync(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token) =>
        proxy.OpenAsync(identity, source, token);

    internal Task HotSwapUpstreamAsync(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token) =>
        proxy.HotSwapUpstreamAsync(identity.EntityId, source, token);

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
        await blockWriteGate.WaitAsync(token);
        try { await DeleteCacheAsync(token); }
        finally { blockWriteGate.Release(); }
    }

    private async Task DeleteCacheAsync(CancellationToken token)
    {
        window = null;
        await store.ClearAsync(token);
        foreach (var path in Directory.EnumerateFiles(root)) File.Delete(path);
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
                FilmVideoSource source;
                lock (sources) source = sources[entityId].Source;
                var fetched = await FetchRangeAsync(source, blockStart, blockEnd, token);
                bytes = fetched.Bytes;
                if (Enabled) await SaveBlockAsync(entity, index, bytes, token);
            }
            int offset = checked((int)(cursor - blockStart));
            int count = checked((int)(Math.Min(end, blockEnd) - cursor + 1));
            await destination.WriteAsync(bytes.AsMemory(offset, count), token);
            cursor += count;
        }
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
            for (long index = first; index <= last; index++)
            {
                token.ThrowIfCancellationRequested();
                var blocks = await store.ReadBlocksAsync(entity.EntityId, token);
                if (blocks.Any(b => b.BlockIndex == index)) continue;
                FilmVideoSource source;
                lock (sources) source = sources[entity.EntityId].Source;
                long start = index * entity.BlockSizeBytes;
                var fetched = await FetchRangeAsync(source, start, Math.Min(entity.TotalBytes - 1, start + entity.BlockSizeBytes - 1), token);
                await SaveBlockAsync(entity, index, fetched.Bytes, token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "cache", "prefetch.failed", error: error);
        }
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
                    FilmVideoSource source;
                    lock (sources) (entity, source) = sources[entityId];
                    await store.SaveEntityAsync(entity, token);
                    await store.SaveRouteEntityAsync(source.RouteKey, entityId, token);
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
        long last = whole ? tail : Math.Min(center, tail - 1);
        long first = whole ? 0 : Math.Max(Math.Max(1, center - back), last - interior + 1);
        var next = new Window(entity, center, first, last, tail, playback);
        await store.SetWindowPinsAsync(entity.EntityId, first, last, tail, playback);
        window = next;
        await EvictAsync(CancellationToken.None);
        if (playback.IsCancellationRequested) return;
        long forward = interior - Math.Max(0, last - first + 1);
        long end = whole ? tail : Math.Min(tail, center + forward);
        prefetchCts = CancellationTokenSource.CreateLinkedTokenSource(disposeCts.Token, playback);
        prefetchTask = PrefetchAsync(entity, whole ? 0 : center, end, prefetchCts.Token);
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
