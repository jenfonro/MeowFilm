using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;

namespace MeowFilm.Core.Media;

/// <summary>Single-stream AVIO HTTP transport for MeowFilm.Audio.</summary>
public sealed class NativeAvioHttpTransport : IDisposable
{
    public const int BufferCapacity = 64 * 1024;
    private const long MaxForwardSkipBytes = 256 * 1024;

    private readonly object _gate = new();
    private readonly object _io = new();
    private readonly NativeHttpMediaOptions _options;
    private readonly Dictionary<string, string> _headers;
    private readonly HttpClient _client;
    private readonly bool _ownsClient;
    private readonly CancellationTokenSource _lifetime;
    private readonly CancellationToken _lifetimeToken;
    private readonly byte[] _buffer = new byte[BufferCapacity];

    private HttpResponseMessage? _response;
    private Stream? _body;
    private Uri _address;
    private long _position;
    private long _responseStart;
    private long? _responseEnd;
    private bool _rangeSupported;
    private bool _cancelled;
    private bool _disposed;
    private string? _error;

    public string? LastErrorCode => Volatile.Read(ref _error);
    public bool Cancelled => _lifetimeToken.IsCancellationRequested || Volatile.Read(ref _cancelled);
    public long? Length { get; private set; }
    public bool CanSeek { get; private set; }

    public NativeAvioHttpTransport(Uri root, IEnumerable<KeyValuePair<string, string>>? headers,
        NativeHttpMediaOptions? options = null, CancellationToken token = default)
    {
        _options = options ?? new NativeHttpMediaOptions();
        _headers = NativeHttpMediaPolicy.ValidateRequest(root, headers, allowAdaptive: false);
        _address = root;
        _lifetime = CancellationTokenSource.CreateLinkedTokenSource(token);
        _lifetimeToken = _lifetime.Token;
        (_client, _ownsClient) = _options.AcquireClient();
    }

    public void Open(out long length, out bool canSeek)
    {
        lock (_io)
        {
            try
            {
                _lifetimeToken.ThrowIfCancellationRequested();
                OpenAsync(initial: true, CancellationToken.None).GetAwaiter().GetResult();
                length = Length ?? -1;
                canSeek = CanSeek;
            }
            catch (Exception error)
            {
                RecordError("open", error);
                throw;
            }
        }
    }

    public int Read(IntPtr output, int length, CancellationToken token = default)
    {
        lock (_io)
        {
            try
            {
                if (output == IntPtr.Zero || length <= 0)
                    throw new PlaybackException(PlaybackError.ReadFailed);
                int read = ReadAsync(_buffer.AsMemory(0, Math.Min(length, BufferCapacity)), token).GetAwaiter().GetResult();
                if (read > 0) Marshal.Copy(_buffer, 0, output, read);
                return read;
            }
            catch (Exception error)
            {
                if (!token.IsCancellationRequested) RecordError("read", error);
                throw;
            }
        }
    }

    public long Seek(long offset, int whence, CancellationToken token = default)
    {
        lock (_io)
        {
            try
            {
                _lifetimeToken.ThrowIfCancellationRequested();
                token.ThrowIfCancellationRequested();
                if (!CanSeek || Length is not { } length) throw new PlaybackException(PlaybackError.NotSeekable);
                long target = whence switch
                {
                    0 => offset,
                    1 => checked(_position + offset),
                    2 => checked(length + offset),
                    _ => throw new PlaybackException(PlaybackError.InvalidSeek)
                };
                if (target < 0 || target > length)
                    throw new PlaybackException(PlaybackError.InvalidSeek);

                var body = CurrentBody();
                if (target == _position && body is not null) return target;

                if (body is not null && target > _position && target - _position <= MaxForwardSkipBytes &&
                    (_responseEnd is null || target <= _responseEnd.Value))
                {
                    while (_position < target)
                    {
                        int toRead = (int)Math.Min(BufferCapacity, target - _position);
                        int got = ReadAsync(_buffer.AsMemory(0, toRead), token).GetAwaiter().GetResult();
                        if (got == 0) break;
                    }
                    if (_position == target) return target;
                    throw new PlaybackException(PlaybackError.ReadSeekFailed);
                }

                AbortStream();
                _position = target;
                if (target != length) OpenAsync(initial: false, token).GetAwaiter().GetResult();
                return target;
            }
            catch (Exception error)
            {
                if (!token.IsCancellationRequested) RecordError("seek", error);
                throw;
            }
        }
    }

    public void Cancel()
    {
        HttpResponseMessage? response = null;
        lock (_gate)
        {
            if (_cancelled) return;
            _cancelled = true;
            if (!_disposed)
            {
                try { _lifetime.Cancel(); }
                catch (ObjectDisposedException) { }
            }
            _body = null;
            response = _response;
            _response = null;
        }
        response?.Dispose();
    }

    public void Dispose()
    {
        Cancel();
        bool shouldDispose = false;
        lock (_gate)
        {
            if (!_disposed)
            {
                _disposed = true;
                shouldDispose = true;
                _lifetime.Dispose();
            }
        }
        if (shouldDispose)
        {
            if (_ownsClient) { try { _client.Dispose(); } catch { } }
            _headers.Clear();
        }
    }

    private Stream? CurrentBody()
    {
        lock (_gate) return _body;
    }

    private void AbortStream()
    {
        HttpResponseMessage? response;
        lock (_gate)
        {
            _body = null;
            response = _response;
            _response = null;
        }
        response?.Dispose();
    }

    private async Task OpenAsync(bool initial, CancellationToken operation)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(_lifetimeToken, operation);
        deadline.CancelAfter(_options.RequestTimeout);
        var token = deadline.Token;
        var visited = new HashSet<string>(StringComparer.Ordinal);
        var currentUri = _address;

        for (int hop = 0; ; hop++)
        {
            token.ThrowIfCancellationRequested();
            lock (_gate)
            {
                if (_disposed) throw new PlaybackException(PlaybackError.ReadFailed);
            }
            NativeHttpMediaOptions.ValidateSyntax(currentUri);
            NativeHttpMediaPolicy.RejectAdaptivePath(currentUri);
            if (!visited.Add(currentUri.AbsoluteUri))
                throw new PlaybackException(PlaybackError.HttpRedirectFailed);

            using var request = new HttpRequestMessage(HttpMethod.Get, currentUri)
            {
                Version = HttpVersion.Version20,
                VersionPolicy = HttpVersionPolicy.RequestVersionOrLower
            };
            foreach (var (name, value) in _headers)
                request.Headers.TryAddWithoutValidation(name, value);
            NativeHttpMediaOptions.ApplyUserInfo(request);
            request.Headers.AcceptEncoding.ParseAdd("identity");
            request.Headers.Range = new RangeHeaderValue(_position, null);

            var response = await _client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token)
                .ConfigureAwait(false);
            if (token.IsCancellationRequested || Cancelled)
            {
                response.Dispose();
                token.ThrowIfCancellationRequested();
                throw new OperationCanceledException();
            }

            try
            {
                int status = (int)response.StatusCode;
                if (status is 301 or 302 or 303 or 307 or 308)
                {
                    if (hop >= _options.MaximumRedirects || response.Headers.Location is not { } location)
                        throw new PlaybackException(PlaybackError.HttpRedirectFailed);
                    var next = location.IsAbsoluteUri ? location : new Uri(currentUri, location);
                    NativeHttpMediaOptions.ValidateSyntax(next);
                    if (initial || status is 301 or 308) _address = next;
                    currentUri = next;
                    response.Dispose();
                    continue;
                }

                if (!initial && (status == 412 || (status == 200 && _position != 0)))
                    throw new PlaybackException(PlaybackError.HttpRepresentationChanged);
                if (status is not (200 or 206))
                {
                    throw new PlaybackException(status switch
                    {
                        401 or 403 => PlaybackError.HttpUnauthorized,
                        404 => PlaybackError.HttpNotFound,
                        410 => PlaybackError.HttpExpired,
                        416 => PlaybackError.HttpRangeRejected,
                        429 => PlaybackError.HttpThrottled,
                        >= 500 => PlaybackError.HttpServerFailed,
                        _ => PlaybackError.HttpStatusFailed
                    });
                }
                if (response.Content.Headers.ContentEncoding.Any(value =>
                    !value.Equals("identity", StringComparison.OrdinalIgnoreCase)))
                    throw new PlaybackException(PlaybackError.HttpEncodingUnsupported);
                if (response.Content.Headers.ContentType?.MediaType?.StartsWith("multipart/",
                    StringComparison.OrdinalIgnoreCase) == true)
                    throw new PlaybackException(PlaybackError.HttpInvalidRange);

                long? total;
                long? responseEnd;
                if (status == 206)
                {
                    var range = response.Content.Headers.ContentRange;
                    if (range is null || !string.Equals(range.Unit, "bytes", StringComparison.OrdinalIgnoreCase) ||
                        !range.HasRange || range.From != _position || range.To < _position ||
                        (range.HasLength && (range.Length <= 0 || range.To >= range.Length)) ||
                        (response.Content.Headers.ContentLength is { } count && count != range.To - range.From + 1))
                        throw new PlaybackException(PlaybackError.HttpInvalidRange);
                    total = range.HasLength ? range.Length : null;
                    responseEnd = range.To + 1;
                }
                else
                {
                    if (_position != 0 || response.Content.Headers.ContentRange is not null)
                        throw new PlaybackException(PlaybackError.HttpInvalidRange);
                    total = response.Content.Headers.ContentLength;
                    responseEnd = total;
                }
                if (!initial && Length is not null && total is not null && Length != total)
                    throw new PlaybackException(PlaybackError.HttpRepresentationChanged);
                if (initial)
                {
                    Length = total;
                    bool acceptsBytes = response.Headers.AcceptRanges.Any(v =>
                        v.Equals("bytes", StringComparison.OrdinalIgnoreCase));
                    _rangeSupported = status == 206 || acceptsBytes;
                    CanSeek = _rangeSupported && total is > 0;
                }

                var stream = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
                HttpResponseMessage? oldResponse;
                lock (_gate)
                {
                    if (_disposed || _cancelled || token.IsCancellationRequested)
                    {
                        stream.Dispose();
                        response.Dispose();
                        token.ThrowIfCancellationRequested();
                        throw new OperationCanceledException();
                    }
                    oldResponse = _response;
                    _response = response;
                    _body = stream;
                    _responseStart = _position;
                    _responseEnd = responseEnd;
                }
                oldResponse?.Dispose();
                return;
            }
            catch
            {
                response.Dispose();
                throw;
            }
        }
    }

    private async Task<int> ReadAsync(Memory<byte> destination, CancellationToken token)
    {
        while (true)
        {
            _lifetimeToken.ThrowIfCancellationRequested();
            token.ThrowIfCancellationRequested();
            lock (_gate)
            {
                if (_disposed) throw new PlaybackException(PlaybackError.ReadFailed);
            }
            if (Length == _position) return 0;

            var body = CurrentBody();
            if (body is null || (_responseEnd is { } end && _position == end))
            {
                if (!CanSeek && !_rangeSupported) throw new PlaybackException(PlaybackError.HttpTruncated);
                AbortStream();
                try
                {
                    await OpenAsync(initial: false, token).ConfigureAwait(false);
                }
                catch (PlaybackException ex) when (Length is null && ex.Code == PlaybackError.HttpRangeRejected)
                {
                    return 0;
                }
                body = CurrentBody();
                if (body is null)
                {
                    _lifetimeToken.ThrowIfCancellationRequested();
                    token.ThrowIfCancellationRequested();
                    throw new OperationCanceledException();
                }
            }

            int count = destination.Length;
            if (_responseEnd is { } limit) count = (int)Math.Min(count, limit - _position);

            using var readDeadline = CancellationTokenSource.CreateLinkedTokenSource(_lifetimeToken, token);
            readDeadline.CancelAfter(_options.ReadTimeout);

            int read;
            try
            {
                read = await body.ReadAsync(destination[..count], readDeadline.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested && !Cancelled)
            {
                if (CanSeek) AbortStream();
                throw;
            }
            catch (OperationCanceledException) when (Cancelled)
            {
                AbortStream();
                throw;
            }
            catch (Exception ex) when (ex is IOException or HttpRequestException &&
                CanSeek && _position > _responseStart && !Cancelled && !token.IsCancellationRequested)
            {
                AbortStream();
                continue;
            }

            if (read == 0 && _responseEnd is { } expected && _position != expected)
            {
                if (CanSeek && _position > _responseStart && !Cancelled && !token.IsCancellationRequested)
                {
                    AbortStream();
                    continue;
                }
                throw new PlaybackException(PlaybackError.HttpTruncated);
            }
            _position += read;
            return read;
        }
    }

    private void RecordError(string op, Exception error)
    {
        if (Cancelled) return;
        string code = NativeHttpMediaPolicy.Classify(error);
        Interlocked.CompareExchange(ref _error, code, null);
        if (DebugLog.IsEnabled)
        {
            DebugLog.Warn(DebugCategories.MusicPlayback, "http-transport", "reader.error",
                new { op, code });
        }
    }
}
