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
    public const int MaximumCacheEntryBytes = 4 * 1024 * 1024, CacheBytes = 64 * 1024 * 1024;
    private readonly object gate = new();
    private readonly ArtworkHttp http;
    private readonly SQLiteArtworkDiskStore? diskStore;
    private readonly Func<string, CancellationToken, Task<byte[]>>? readTrusted;
    private readonly Dictionary<string, Func<string, CancellationToken, Task<byte[]>>> trustedPrefixes = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource activeScope;
    private readonly Dictionary<string, Flight> flights = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Entry> cache = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Entry> leased = new(StringComparer.Ordinal);
    private readonly LinkedList<Entry> lru = new();
    private TaskCompletionSource drained = Completed(), released = new(TaskCreationOptions.RunContinuationsAsynchronously);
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
        internal readonly string Key;
        internal readonly ArtworkPixels Image;
        internal readonly long Cost;
        internal readonly LinkedListNode<Entry> Node;
        internal int Leases;

        internal Entry(string key, ArtworkPixels image, long cost)
        {
            Key = key;
            Image = image;
            Cost = cost;
            Node = new LinkedListNode<Entry>(this);
        }
    }

    private sealed class Lease(ArtworkService owner, string key, Entry entry) : IArtworkLease
    {
        private Entry? value = entry;
        private ArtworkService? service = owner;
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

    private static string NormalizeAddress(string address) =>
        address.StartsWith("meowfilm-novel-cover://", StringComparison.OrdinalIgnoreCase)
            ? new Uri(address).PathAndQuery : address;

    private Task<byte[]> ReadTrustedAsync(string address, CancellationToken token)
    {
        Func<string, CancellationToken, Task<byte[]>> handler;
        lock (gate)
            handler = trustedPrefixes.FirstOrDefault(pair => address.StartsWith(pair.Key, StringComparison.Ordinal)).Value
                ?? readTrusted ?? throw new ArtworkException("ARTWORK_ADDRESS");
        return handler(address, token);
    }

    public IArtworkLease? TryAcquireCached(string address)
    {
        if (string.IsNullOrWhiteSpace(address)) return null;
        address = NormalizeAddress(address);
        bool trusted = address.StartsWith("/", StringComparison.Ordinal);
        Uri? uri;
        try { uri = trusted ? null : ArtworkHttp.Parse(address); }
        catch (ArtworkException) { return null; }
        string key = uri?.AbsoluteUri ?? address;
        lock (gate)
        {
            if (closed) return null;
            if (cache.TryGetValue(key, out var hit) || leased.TryGetValue(key, out hit))
                return Own(key, hit);
            return null;
        }
    }

    public async Task<IArtworkLease> AcquireAsync(string address, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        address = NormalizeAddress(address);
        bool trusted = address.StartsWith("/", StringComparison.Ordinal);
        var uri = trusted ? null : ArtworkHttp.Parse(address);
        string key = uri?.AbsoluteUri ?? address;
        for (;;)
        {
            Flight flight;
            bool retiring;
            lock (gate)
            {
                CheckOpen();
                if (cache.TryGetValue(key, out var hit) || leased.TryGetValue(key, out hit))
                    return Own(key, hit);

                bool registered = flights.TryGetValue(key, out flight!);
                retiring = registered && flight.Retired;
                if (retiring && flight.Work.IsCompleted)
                {
                    flights.Remove(key);
                    registered = retiring = false;
                }
                if (!retiring && !registered)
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
            if (retiring)
            {
                try { await flight.Work.WaitAsync(cancellationToken).ConfigureAwait(false); }
                catch (Exception) when (!cancellationToken.IsCancellationRequested) { }
                cancellationToken.ThrowIfCancellationRequested();
                continue;
            }
            var entry = await flight.Work.WaitAsync(cancellationToken).ConfigureAwait(false);
            lock (gate)
            {
                CheckOpen();
                cancellationToken.ThrowIfCancellationRequested();
                return Own(key, entry);
            }
        }
    }

    private async Task<Entry> LoadCoreAsync(string key, Uri? uri, Flight flight)
    {
        var request = flight.Cancellation;
        request.CancelAfter(TimeSpan.FromSeconds(30));
        byte[]? cached = null;
        ArtworkPixels? image = null;
        bool ownedByEntry = false;
        try
        {
            request.Token.ThrowIfCancellationRequested();
            if (diskStore is not null)
            {
                try { cached = await diskStore.ReadAsync(key, request.Token).ConfigureAwait(false); }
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
                    image = Decode(cached, request.Token);
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception decodeError)
                {
                    DebugLog.Warn(DebugCategories.Storage, "artwork", "disk.decode.failed", error: decodeError);
                    try
                    {
                        if (diskStore is not null)
                            await diskStore.RemoveAsync(key, request.Token).ConfigureAwait(false);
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
                    ? await ReadTrustedAsync(key, request.Token).ConfigureAwait(false)
                    : await http.ReadAsync(uri, request.Token).ConfigureAwait(false);
                image = Decode(encoded, request.Token);
                request.Token.ThrowIfCancellationRequested();
                if (diskStore is not null && encoded.Length <= MaximumCacheEntryBytes)
                {
                    bool shouldPersist;
                    lock (gate) shouldPersist = !closed && !flight.Retired;
                    if (shouldPersist)
                        diskStore.EnqueueWrite(key, encoded);
                }
            }
            request.Token.ThrowIfCancellationRequested();
            var decoded = image!;
            long cost = decoded.Cost;
            lock (gate)
            {
                CheckOpen();
                request.Token.ThrowIfCancellationRequested();
                var entry = new Entry(key, decoded, cost);
                if (!flight.Retired)
                {
                    RemoveFromCache(key);
                    while (bytes + cost > CacheBytes && lru.Last is { } oldest)
                        RemoveFromCache(oldest.Value.Key);
                    if (cost <= CacheBytes)
                    {
                        cache.Add(key, entry);
                        lru.AddFirst(entry.Node);
                        bytes += cost;
                    }
                }
                ownedByEntry = true;
                return entry;
            }
        }
        catch (OperationCanceledException)
        {
            lock (gate) if (closed) throw new ArtworkException("ARTWORK_CLOSED");
            throw new ArtworkException(request.IsCancellationRequested ? "ARTWORK_TIMEOUT" : "ARTWORK_FAILED");
        }
        catch (ArtworkException) { throw; }
        catch { throw new ArtworkException("ARTWORK_FAILED"); }
        finally { if (!ownedByEntry) image?.ReleaseStaging(); }
    }

    private static ArtworkPixels Decode(ReadOnlySpan<byte> bytes, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        return ArtworkRaster.Decode(bytes);
    }

    public void ClearMemory()
    {
        lock (gate)
        {
            CheckOpen();
            lru.Clear();
            cache.Clear();
            leased.Clear();
            bytes = 0;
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

    private void RemoveFromCache(string key)
    {
        if (!cache.Remove(key, out var existing)) return;
        if (existing.Node.List is not null) lru.Remove(existing.Node);
        bytes -= existing.Cost;
    }

    public async Task ClearDiskAsync(CancellationToken cancellationToken = default)
    {
        CancellationTokenSource priorScope;
        Task drain;
        lock (gate)
        {
            CheckOpen();
            foreach (var flight in flights.Values)
                flight.Retired = true;
            priorScope = activeScope;
            activeScope = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            drain = drained.Task;
            lru.Clear();
            cache.Clear();
            leased.Clear();
            bytes = 0;
        }
        Cancel(priorScope);
        await drain.WaitAsync(cancellationToken).ConfigureAwait(false);
        priorScope.Dispose();

        if (diskStore is not null)
            await diskStore.ClearAsync(cancellationToken).ConfigureAwait(false);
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

    private IArtworkLease Own(string key, Entry entry)
    {
        TouchLru(entry);
        entry.Leases++;
        leased[key] = entry;
        return new Lease(this, key, entry);
    }

    private void Release(string key, Entry entry)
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
            drain = drained.Task;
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
