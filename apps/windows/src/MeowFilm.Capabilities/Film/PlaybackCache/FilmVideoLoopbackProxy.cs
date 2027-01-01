using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Collections.Concurrent;

namespace MeowFilm.Capabilities.Film.PlaybackCache;

/// <summary>Minimal local HTTP Range endpoint backed by the persistent block cache.</summary>
internal sealed class FilmVideoLoopbackProxy(FilmVideoDiskCache cache) : IAsyncDisposable
{
    private sealed class Route(FilmVideoIdentity identity, FilmVideoSource? source, UpstreamBinding? binding = null)
    {
        internal FilmVideoIdentity Identity = identity;
        internal FilmVideoSource? Source = source;
        internal UpstreamBinding? Binding = binding;
    }
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly ConcurrentDictionary<string, Route> routes = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource stop = new();
    private readonly ConcurrentDictionary<Task, byte> clients = new();
    private readonly ConcurrentDictionary<string, Func<string, Uri, CancellationToken, Task>> downloadCallbacks = new(StringComparer.Ordinal);
    private Task? acceptTask;
    private bool closed;

    internal Task StartAsync(CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (acceptTask is not null) return Task.CompletedTask;
        listener.Start();
        acceptTask = AcceptAsync();
        return Task.CompletedTask;
    }

    internal async Task<Uri> OpenAsync(FilmVideoIdentity identity, FilmVideoSource source, CancellationToken token = default)
    {
        await StartAsync(token);
        ObjectDisposedException.ThrowIf(closed, this);
        string id = Guid.NewGuid().ToString("N"); routes[id] = new(identity, source);
        return new Uri($"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}/{id}");
    }

    internal async Task<Uri> OpenPending(FilmVideoIdentity identity, UpstreamBinding binding,
        Func<string, Uri, CancellationToken, Task>? onDownloadTriggered, CancellationToken token = default)
    {
        await StartAsync(token);
        ObjectDisposedException.ThrowIf(closed, this);
        string id = identity.EntityId;
        routes[id] = new(identity, null, binding);
        if (onDownloadTriggered is not null) downloadCallbacks[identity.EntityId] = onDownloadTriggered;
        return new Uri($"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}/{id}");
    }

    internal void SwapUpstream(string entityId, FilmVideoSource source)
    {
        foreach (var route in routes.Values.Where(route => route.Identity.EntityId == entityId))
        {
            route.Source = source;
            route.Binding = null;
        }
    }

    internal void DiscardEntity(string entityId)
    {
        foreach (var pair in routes.Where(pair => pair.Value.Identity.EntityId == entityId).ToArray())
            routes.TryRemove(pair.Key, out _);
        downloadCallbacks.TryRemove(entityId, out _);
    }

    internal Task NotifyRemoteDownloadTriggeredAsync(string entityId, Uri address, CancellationToken token)
    {
        return downloadCallbacks.TryRemove(entityId, out var callback) ? callback(entityId, address, token) : Task.CompletedTask;
    }

    internal Task HotSwapUpstreamAsync(string entityId, FilmVideoSource source, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        foreach (var route in routes.Values.Where(route => route.Identity.EntityId == entityId)) route.Source = source;
        return Task.CompletedTask;
    }

    private async Task AcceptAsync()
    {
        while (!stop.IsCancellationRequested)
        {
            TcpClient client;
            try { client = await listener.AcceptTcpClientAsync(stop.Token); }
            catch (OperationCanceledException) { break; }
            catch (ObjectDisposedException) { break; }
            var task = HandleAsync(client, stop.Token);
            clients.TryAdd(task, 0);
            _ = task.ContinueWith(completed => clients.TryRemove(completed, out _), CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        }
    }

    private async Task HandleAsync(TcpClient client, CancellationToken token)
    {
        using (client)
        using (var requestLifetime = CancellationTokenSource.CreateLinkedTokenSource(token))
        {
          Task? disconnectWatcher = null;
          FilmVideoDiskCache.PreparedBlockRead? preparedFirst = null;
          try
          {
            client.NoDelay = true;
            var stream = client.GetStream();
            CancellationToken requestToken = requestLifetime.Token;
            using var reader = new StreamReader(stream, Encoding.ASCII, false, 4096, leaveOpen: true);
            string? line = await reader.ReadLineAsync(requestToken);
            if (line is null) return;
            string[] request = line.Split(' ', 3);
            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            while (!string.IsNullOrEmpty(line = await reader.ReadLineAsync(requestToken)))
            {
                int colon = line.IndexOf(':'); if (colon > 0) headers[line[..colon].Trim()] = line[(colon + 1)..].Trim();
            }
            disconnectWatcher = WatchDisconnectAsync(stream, requestLifetime);
            if (request.Length < 2 || !routes.TryGetValue(request[1].Trim('/'), out var route))
            { await WriteHeader(stream, "404 Not Found", 0, null, requestToken); return; }
            bool head = request[0] == "HEAD";
            if (request[0] is not ("GET" or "HEAD")) { await WriteHeader(stream, "405 Method Not Allowed", 0, "Allow: GET, HEAD\r\n", requestToken); return; }
            long start = 0, end = route.Identity.TotalBytes - 1;
            bool partial = false;
            if (headers.TryGetValue("Range", out var range) && range.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase))
            {
                var parts = range[6..].Split('-', 2);
                if (parts.Length != 2 || range.Contains(',')) { await WriteUnsatisfied(stream, route.Identity.TotalBytes, requestToken); return; }
                if (parts[0].Length == 0)
                {
                    if (!long.TryParse(parts[1], out long suffix) || suffix <= 0 || route.Identity.TotalBytes <= 0)
                    { await WriteUnsatisfied(stream, route.Identity.TotalBytes, requestToken); return; }
                    start = Math.Max(0, route.Identity.TotalBytes - suffix);
                }
                else
                {
                    if (!long.TryParse(parts[0], out start) || start < 0 || start >= route.Identity.TotalBytes ||
                        (parts[1].Length > 0 && (!long.TryParse(parts[1], out end) || end < start)))
                    { await WriteUnsatisfied(stream, route.Identity.TotalBytes, requestToken); return; }
                }
                partial = true;
            }
            end = Math.Min(end, route.Identity.TotalBytes - 1);
            if (start < 0 || end < start) { await WriteUnsatisfied(stream, route.Identity.TotalBytes, requestToken); return; }
            if (!head)
            {
                try
                {
                    long firstBlock = start / FilmVideoDiskCache.BlockSize;
                    preparedFirst = await cache.PrepareFirstBlockAsync(route.Identity.EntityId, firstBlock, requestToken);
                }
                catch (FilmVideoUpstreamExpiredException)
                {
                    await WriteHeader(stream, "410 Gone", 0, "X-MeowFilm-Error: MEDIA_URL_EXPIRED\r\n", requestToken);
                    return;
                }
            }
            string status = partial ? "206 Partial Content" : "200 OK";
            long length = end - start + 1;
            string extras = $"Content-Type: {route.Identity.ContentType}\r\nAccept-Ranges: bytes\r\n" +
                (partial ? $"Content-Range: bytes {start}-{end}/{route.Identity.TotalBytes}\r\n" : "");
            await WriteHeader(stream, status, length, extras, requestToken);
            if (head) return;
            try { await cache.StreamRangeAsync(route.Identity.EntityId, start, end, stream, preparedFirst, requestToken); }
            catch (OperationCanceledException) { }
            catch (IOException) { }
            catch (SocketException) { }
            catch (HttpRequestException) { }
          }
          catch (OperationCanceledException) { }
          catch (IOException) { }
          catch (SocketException) { }
          finally
          {
              preparedFirst?.Dispose();
              requestLifetime.Cancel();
              if (disconnectWatcher is not null)
                  try { await disconnectWatcher; } catch (OperationCanceledException) { } catch (IOException) { } catch (SocketException) { } catch (ObjectDisposedException) { }
          }
        }
    }

    private static async Task WatchDisconnectAsync(NetworkStream stream, CancellationTokenSource requestLifetime)
    {
        byte[] buffer = new byte[1];
        try
        {
            while (await stream.ReadAsync(buffer, requestLifetime.Token) != 0) { }
            requestLifetime.Cancel();
        }
        catch (OperationCanceledException) { }
        catch (IOException) { }
        catch (SocketException) { }
        catch (ObjectDisposedException) { }
    }

    private static Task WriteUnsatisfied(NetworkStream stream, long totalBytes, CancellationToken token) =>
        WriteHeader(stream, "416 Range Not Satisfiable", 0, $"Accept-Ranges: bytes\r\nContent-Range: bytes */{totalBytes}\r\n", token);

    private static async Task WriteHeader(NetworkStream stream, string status, long length, string? extras, CancellationToken token)
    {
        byte[] header = Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nContent-Length: {length}\r\nConnection: close\r\n{extras}Access-Control-Allow-Origin: *\r\n\r\n");
        await stream.WriteAsync(header, token);
    }

    public async ValueTask DisposeAsync()
    {
        if (closed) return; closed = true; stop.Cancel(); listener.Stop();
        if (acceptTask is not null) await acceptTask;
        await Task.WhenAll(clients.Keys);
        routes.Clear(); stop.Dispose();
    }
}
