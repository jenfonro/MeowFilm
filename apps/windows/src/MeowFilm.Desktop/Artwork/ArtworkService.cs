using MeowFilm.Core.Debug;
using MeowFilm.Platform.Storage;
using System.Net.Http;
using System.Text.Json.Serialization;

namespace MeowFilm.Desktop.Artwork;

public interface IArtworkLease : IDisposable
{
    ArtworkPixels Image { get; }
}

public sealed record ArtworkCacheStats(
    [property: JsonPropertyName("memoryEntryCount")] int MemoryEntryCount,
    [property: JsonPropertyName("memoryBytes")] long MemoryBytes,
    [property: JsonPropertyName("memoryCapacityBytes")] long MemoryCapacityBytes,
    [property: JsonPropertyName("activeLeases")] int ActiveLeases,
    [property: JsonPropertyName("activeFlights")] int ActiveFlights,
    [property: JsonPropertyName("diskEntryCount")] int DiskEntryCount,
    [property: JsonPropertyName("diskBytes")] long DiskBytes,
    [property: JsonPropertyName("diskCapacityBytes")] long DiskCapacityBytes,
    [property: JsonPropertyName("closed")] bool Closed);

public sealed class ArtworkException(string code) : Exception(code)
{
    public string Code { get; } = code;
}

/// <summary>One App cache; public URLs and host-injected trusted relative resources share pixel ownership.</summary>
public sealed class ArtworkService : IAsyncDisposable
{
    private readonly record struct ArtworkKey(string Address, ArtworkPixelTier Tier);
    public const int MaximumCacheEntryBytes = 4 * 1024 * 1024, CacheBytes = 64 * 1024 * 1024;
    private readonly object gate = new();
    private readonly ArtworkHttp http;
    private readonly SQLiteArtworkDiskStore? diskStore;
    private readonly Func<string, CancellationToken, Task<byte[]>>? readTrusted;
    private readonly Dictionary<string, Func<string, CancellationToken, Task<byte[]>>> trustedPrefixes = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource activeScope;
    private readonly Dictionary<ArtworkKey, Flight> flights = [];
    private readonly Dictionary<ArtworkKey, Entry> cache = [];
    private readonly Dictionary<ArtworkKey, Entry> leased = [];
    private readonly LinkedList<Entry> lru = new();
    private TaskCompletionSource drained = Completed(), released = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private TaskCompletionSource? clearing;
    private int pending;
    private long bytes;
    private bool closed;

    private sealed class Flight(CancellationToken scopeToken)
    {
        internal readonly CancellationTokenSource Cancellation = CancellationTokenSource.CreateLinkedTokenSource(scopeToken);
        internal Task<Entry> Work = null!;
        internal bool Retired;
    }

    private sealed class Entry
    {
        internal readonly ArtworkKey Key;
        internal readonly ArtworkPixels Image;
        internal readonly long Cost;
        internal readonly WeakReference<byte[]> Encoding;
        internal readonly LinkedListNode<Entry> Node;
        internal int Leases;

        internal Entry(ArtworkKey key, ArtworkPixels image, long cost, byte[] encoded)
        {
            Key = key;
            Image = image;
            Encoding = new(encoded);
            Cost = cost;
            Node = new LinkedListNode<Entry>(this);
        }
    }

    private sealed class Lease(ArtworkService owner, ArtworkKey key, Entry entry) : IArtworkLease
    {
        private Entry? value = entry;
        private ArtworkService? service = owner;
        internal ArtworkKey Key => key;
        internal Entry? CurrentEntry => Volatile.Read(ref value);
        public ArtworkPixels Image => Volatile.Read(ref value)?.Image ?? throw new ObjectDisposedException(nameof(Lease));
        public void Dispose()
        {
            if (Interlocked.Exchange(ref value, null) is { } prior)
                Interlocked.Exchange(ref service, null)!.Release(key, prior);
        }
    }

    public ArtworkService(
        HttpMessageHandler? handler = null,
        Func<string, CancellationToken, Task<byte[]>>? readTrusted = null,
        SQLiteArtworkDiskStore? diskStore = null)
    {
        http = new(handler);
        this.readTrusted = readTrusted;
        this.diskStore = diskStore;
        activeScope = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
    }

    public void RegisterTrustedPrefix(string prefix, Func<string, CancellationToken, Task<byte[]>> handler)
    {
        lock (gate)
        {
            CheckOpen();
            trustedPrefixes.Add(prefix, handler);
        }
    }


    private Task<byte[]> ReadTrustedAsync(string address, CancellationToken token)
    {
        Func<string, CancellationToken, Task<byte[]>> handler;
        lock (gate)
            handler = trustedPrefixes.FirstOrDefault(pair => address.StartsWith(pair.Key, StringComparison.Ordinal)).Value
                ?? readTrusted ?? throw new ArtworkException("ARTWORK_ADDRESS");
        return handler(address, token);
    }

    public IArtworkLease? TryAcquireCached(string address, ArtworkPixelTier tier = ArtworkPixelTier.Regular)
    {
        if (string.IsNullOrWhiteSpace(address)) return null;
                bool trusted = address.StartsWith("/", StringComparison.Ordinal);
        Uri? uri;
        try { uri = trusted ? null : ArtworkHttp.Parse(address); }
        catch (ArtworkException) { return null; }
        var key = new ArtworkKey(uri?.AbsoluteUri ?? address, tier);
        lock (gate)
        {
            if (closed) return null;
            if (tier == ArtworkPixelTier.Compact && (cache.TryGetValue(new(key.Address, ArtworkPixelTier.Regular), out var regular) || leased.TryGetValue(new(key.Address, ArtworkPixelTier.Regular), out regular)) && !regular.Image.Invalidated) return Own(new(key.Address, ArtworkPixelTier.Regular), regular);
            if ((cache.TryGetValue(key, out var hit) || leased.TryGetValue(key, out hit)) && !hit.Image.Invalidated)
                return Own(key, hit);
            return null;
        }
    }

    public async Task<IArtworkLease> AcquireAsync(string address, CancellationToken cancellationToken = default, ArtworkPixelTier tier = ArtworkPixelTier.Regular)
    {
        cancellationToken.ThrowIfCancellationRequested();
                bool trusted = address.StartsWith("/", StringComparison.Ordinal);
        var uri = trusted ? null : ArtworkHttp.Parse(address);
        var key = new ArtworkKey(uri?.AbsoluteUri ?? address, tier);
        for (;;)
        {
            Flight? flight = null;
            Task? clear;
            lock (gate)
            {
                CheckOpen();
                if (tier == ArtworkPixelTier.Compact && (cache.TryGetValue(new(key.Address, ArtworkPixelTier.Regular), out var regular) || leased.TryGetValue(new(key.Address, ArtworkPixelTier.Regular), out regular)) && !regular.Image.Invalidated) return Own(new(key.Address, ArtworkPixelTier.Regular), regular);
                if ((cache.TryGetValue(key, out var hit) || leased.TryGetValue(key, out hit)) && !hit.Image.Invalidated)
                    return Own(key, hit);

                clear = clearing?.Task;
                if (clear is null && !flights.TryGetValue(key, out flight))
                {
                    flight = new(activeScope.Token);
                    flights.Add(key, flight);
                    if (pending++ == 0) drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
                    flight.Work = Task.Run(() => LoadCoreAsync(key, uri, flight));
                    _ = flight.Work.ContinueWith(t =>
                    {
                        _ = t.Exception;
                        lock (gate)
                        {
                            if (flights.TryGetValue(key, out var current) && ReferenceEquals(current, flight))
                                flights.Remove(key);
                            flight.Cancellation.Dispose();
                            if (--pending == 0) drained.TrySetResult();
                        }
                    }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
                }
            }
            if (flight is null)
            {
                await clear!.WaitAsync(cancellationToken).ConfigureAwait(false);
                continue;
            }
            Entry entry;
            try { entry = await flight.Work.WaitAsync(cancellationToken).ConfigureAwait(false); }
            catch (ArtworkException error) when (error.Code == "ARTWORK_CLEARED")
            {
                cancellationToken.ThrowIfCancellationRequested();
                continue;
            }
            lock (gate)
            {
                CheckOpen();
                cancellationToken.ThrowIfCancellationRequested();
                if (flight.Retired || entry.Image.Invalidated) continue;
                return Own(key, entry);
            }
        }
    }

    private async Task<Entry> LoadCoreAsync(ArtworkKey key, Uri? uri, Flight flight)
    {
        var request = flight.Cancellation;
        request.CancelAfter(TimeSpan.FromSeconds(30));
        byte[]? cached = null;
        ArtworkPixels? image = null;
        bool ownedByEntry = false;
        try
        {
            request.Token.ThrowIfCancellationRequested();
            string address = key.Address;
            if (diskStore is not null)
            {
                try { cached = await diskStore.ReadAsync(address, request.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) when (request.IsCancellationRequested) { throw; }
                catch (StorageException error) when (error.Error == StorageError.Closed) { }
                catch (StorageException error) when (error.Error == StorageError.Corrupt) { DebugLog.Error(DebugCategories.Storage, "artwork", "storage.corrupt", error: error); throw new ArtworkException("ARTWORK_STORAGE_CORRUPT"); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "artwork", "disk.read.failed", error: error); }
            }
            if (cached is not null)
            {
                try
                {
                    if (cached.Length > MaximumCacheEntryBytes) throw new ArtworkException("ARTWORK_LIMIT");
                    image = Decode(cached, request.Token, key.Tier);
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception decodeError)
                {
                    DebugLog.Warn(DebugCategories.Storage, "artwork", "disk.decode.failed", error: decodeError);
                    try
                    {
                        if (diskStore is not null)
                            await diskStore.RemoveAsync(address, request.Token).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException) when (request.IsCancellationRequested) { throw; }
                    catch (StorageException error) when (error.Error == StorageError.Closed) { }
                    catch (StorageException error) when (error.Error == StorageError.Corrupt) { DebugLog.Error(DebugCategories.Storage, "artwork", "storage.corrupt", error: error); throw new ArtworkException("ARTWORK_STORAGE_CORRUPT"); }
                    catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "artwork", "disk.remove.failed", error: error); }
                }
            }
            if (image is null)
            {
                byte[] encoded = uri is null
                    ? await ReadTrustedAsync(address, request.Token).ConfigureAwait(false)
                    : await http.ReadAsync(uri, request.Token).ConfigureAwait(false);
                cached = encoded;
                image = Decode(encoded, request.Token, key.Tier);
                request.Token.ThrowIfCancellationRequested();
                if (diskStore is not null && encoded.Length <= MaximumCacheEntryBytes)
                {
                    bool shouldPersist;
                    lock (gate) shouldPersist = !closed && !flight.Retired;
                    if (shouldPersist)
                        diskStore.EnqueueWrite(address, encoded);
                }
            }
            request.Token.ThrowIfCancellationRequested();
            var decoded = image!;
            long cost = decoded.Cost;
            lock (gate)
            {
                CheckOpen();
                request.Token.ThrowIfCancellationRequested();
                if (flight.Retired) throw new ArtworkException("ARTWORK_CLEARED");
                var entry = new Entry(key, decoded, cost, cached!);
                RemoveFromCache(key);
                while (bytes + cost > CacheBytes && lru.Last is { } oldest)
                    RemoveFromCache(oldest.Value.Key);
                if (cost <= CacheBytes)
                {
                    cache.Add(key, entry);
                    lru.AddFirst(entry.Node);
                    bytes += cost;
                }
                ownedByEntry = true;
                return entry;
            }
        }
        catch (OperationCanceledException)
        {
            lock (gate)
            {
                if (closed) throw new ArtworkException("ARTWORK_CLOSED");
                if (flight.Retired) throw new ArtworkException("ARTWORK_CLEARED");
            }
            throw new ArtworkException(request.IsCancellationRequested ? "ARTWORK_TIMEOUT" : "ARTWORK_FAILED");
        }
        catch (ArtworkException) { throw; }
        catch { throw new ArtworkException("ARTWORK_FAILED"); }
        finally { if (!ownedByEntry) image?.ReleaseStaging(); }
    }

    private static ArtworkPixels Decode(ReadOnlySpan<byte> bytes, CancellationToken token, ArtworkPixelTier tier)
    {
        token.ThrowIfCancellationRequested();
        return ArtworkRaster.Decode(bytes, tier);
    }

    private void RetireLocked()
    {
        foreach (var flight in flights.Values) flight.Retired = true;
        flights.Clear();
        foreach (var entry in cache.Values.Concat(leased.Values)) entry.Image.Invalidated = true;
        lru.Clear();
        cache.Clear();
        leased.Clear();
        bytes = 0;
    }

    public void ClearMemory()
    {
        lock (gate)
        {
            CheckOpen();
            RetireLocked();
        }
    }

    private void TouchLru(Entry entry)
    {
        if (entry.Node.List is not null && !ReferenceEquals(lru.First, entry.Node))
        {
            lru.Remove(entry.Node);
            lru.AddFirst(entry.Node);
        }
    }

    private void RemoveFromCache(ArtworkKey key)
    {
        if (!cache.Remove(key, out var existing)) return;
        if (existing.Node.List is not null) lru.Remove(existing.Node);
        bytes -= existing.Cost;
    }

    public Task ClearDiskAsync(CancellationToken cancellationToken = default)
    {
        lock (gate)
        {
            CheckOpen();
            if (clearing is not null) return clearing.Task.WaitAsync(cancellationToken);
            var completion = clearing = new(TaskCreationOptions.RunContinuationsAsynchronously);
            _ = ClearDiskCoreAsync(completion);
            return completion.Task.WaitAsync(cancellationToken);
        }
    }

    private async Task ClearDiskCoreAsync(TaskCompletionSource completion)
    {
        CancellationTokenSource priorScope;
        Task drain;
        lock (gate)
        {
            CheckOpen();
            RetireLocked();
            priorScope = activeScope;
            activeScope = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            drain = drained.Task;
        }
        await Task.Yield();
        try
        {
            Cancel(priorScope);
            await drain.ConfigureAwait(false);
            if (diskStore is not null) await diskStore.ClearAsync().ConfigureAwait(false);
            completion.TrySetResult();
        }
        catch (Exception error) { completion.TrySetException(error); }
        finally
        {
            priorScope.Dispose();
            lock (gate) clearing = null;
        }
    }

    public async Task<ArtworkCacheStats> GetStatsAsync(CancellationToken cancellationToken = default)
    {
        if (diskStore is not null) await diskStore.GetStatsAsync(cancellationToken).ConfigureAwait(false);
        return GetStats();
    }

    public ArtworkCacheStats GetStats()
    {
        var diskStats = diskStore?.GetStats();
        lock (gate)
        {
            return new ArtworkCacheStats(
                MemoryEntryCount: cache.Count,
                MemoryBytes: bytes,
                MemoryCapacityBytes: CacheBytes,
                ActiveLeases: leased.Count,
                ActiveFlights: flights.Count,
                DiskEntryCount: diskStats?.EntryCount ?? 0,
                DiskBytes: diskStats?.TotalBytes ?? 0,
                DiskCapacityBytes: diskStats?.CapacityBytes ?? 0,
                Closed: closed);
        }
    }

    public Task<byte[]?> ReadCachedEncodingAsync(IArtworkLease lease)
    {
        if (lease is not Lease owned || owned.CurrentEntry is not { } entry)
            throw new ObjectDisposedException(nameof(lease));
        if (entry.Encoding.TryGetTarget(out var bytes)) return Task.FromResult<byte[]?>(bytes);
        return diskStore is null ? Task.FromResult<byte[]?>(null) : diskStore.ReadAsync(entry.Key.Address);
    }

    internal IArtworkLease? TryCloneLease(IArtworkLease lease)
    {
        lock (gate)
        {
            if (closed || lease is not Lease owned || owned.CurrentEntry is not { } entry || entry.Image.Invalidated || entry.Leases <= 0) return null;
            return Own(owned.Key, entry);
        }
    }

    private IArtworkLease Own(ArtworkKey key, Entry entry)
    {
        TouchLru(entry);
        entry.Leases++;
        leased[key] = entry;
        return new Lease(this, key, entry);
    }

    private void Release(ArtworkKey key, Entry entry)
    {
        lock (gate)
        {
            if (--entry.Leases == 0 && leased.TryGetValue(key, out var current) && ReferenceEquals(current, entry))
                leased.Remove(key);
        }
    }

    private static void Cancel(CancellationTokenSource source)
    {
        try { source.Cancel(); }
        catch (ObjectDisposedException) { }
        catch (AggregateException) { }
    }

    private void CheckOpen() { if (closed) throw new ArtworkException("ARTWORK_CLOSED"); }

    private static TaskCompletionSource Completed()
    {
        var result = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        result.SetResult();
        return result;
    }

    public async ValueTask DisposeAsync()
    {
        Task drain;
        bool owner;
        lock (gate)
        {
            owner = !closed;
            closed = true;
            drain = clearing?.Task ?? drained.Task;
        }
        if (!owner) { await released.Task.ConfigureAwait(false); return; }
        try
        {
            Cancel(lifetime);
            await drain.ConfigureAwait(false);
            http.Dispose();
            if (diskStore is not null) await diskStore.DisposeAsync().ConfigureAwait(false);
            lock (gate) { lru.Clear(); cache.Clear(); leased.Clear(); bytes = 0; }
            activeScope.Dispose();
            lifetime.Dispose();
            released.TrySetResult();
        }
        catch (Exception error) { released.TrySetException(error); throw; }
    }
}
