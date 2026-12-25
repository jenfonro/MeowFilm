using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;

namespace MeowFilm.Core.Media;

public sealed record NativeHttpStreamMetadata(long? TotalLength, bool AcceptRangesBytes);

/// <summary>One bounded leading slice of a progressive media resource.</summary>
public readonly record struct NativeHttpRangeSlice(byte[] Bytes, long? TotalLength, Uri FinalUri, string? ContentType);

public sealed class NativeHttpRangeStream : IAsyncDisposable
{
    private readonly HttpResponseMessage response;
    private readonly HttpClient? ownedClient;

    internal NativeHttpRangeStream(HttpResponseMessage response, HttpClient? ownedClient, int statusCode, Stream content,
        long? totalLength, long? rangeStart, long? rangeEnd, bool acceptRangesBytes)
    {
        this.response = response; this.ownedClient = ownedClient;
        StatusCode = statusCode; Content = content; TotalLength = totalLength;
        RangeStart = rangeStart; RangeEnd = rangeEnd; AcceptRangesBytes = acceptRangesBytes;
    }

    public int StatusCode { get; }
    public Stream Content { get; }
    public long? TotalLength { get; }
    public long? RangeStart { get; }
    public long? RangeEnd { get; }
    public bool AcceptRangesBytes { get; }
    public ValueTask DisposeAsync()
    {
        response.Dispose();
        ownedClient?.Dispose();
        return default;
    }
}

/// <summary>Bounded complete progressive transfer using controlled HTTP transport.</summary>
public static class NativeHttpMediaTransfer
{
    private const int RangeProbeRedirectLimit = 10;
    private const int RangeProbeChunkBytes = 16 * 1024;

    private static (long? Total, long? Start, long? End) ParseAndValidateMediaResponse(HttpResponseMessage response,
        long requestedStart, bool allowFullResponse)
    {
        int status = (int)response.StatusCode;
        if (status is not (200 or 206)) throw new PlaybackException(StatusError(status));
        if (status == 200)
        {
            if (!allowFullResponse || requestedStart != 0 || response.Content.Headers.ContentRange is not null)
                throw new PlaybackException(PlaybackError.HttpInvalidRange);
            return (response.Content.Headers.ContentLength, null, null);
        }
        var range = response.Content.Headers.ContentRange;
        if (range is not { HasRange: true, From: { } from, To: { } to } ||
            !string.Equals(range.Unit, "bytes", StringComparison.OrdinalIgnoreCase) || from != requestedStart || to < from ||
            range.HasLength && (range.Length is not { } total || total <= to) ||
            response.Content.Headers.ContentLength is { } count && count != to - from + 1)
            throw new PlaybackException(PlaybackError.HttpInvalidRange);
        return (range.HasLength ? range.Length : null, from, to);
    }

    public static async Task<NativeHttpRangeSlice> ReadRangeSliceAsync(Uri uri,
        IEnumerable<KeyValuePair<string, string>>? headers, long startOffset, int maxBytes,
        TimeSpan timeout, CancellationToken token)
    {
        if (startOffset < 0 || maxBytes <= 0 || timeout <= TimeSpan.Zero)
            throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        var normalizedHeaders = NativeHttpMediaPolicy.ValidateRequest(uri, headers, allowAdaptive: false);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(timeout);
        try
        {
            return await ReadRangeSliceCoreAsync(uri, normalizedHeaders, startOffset, maxBytes, deadline.Token)
                .ConfigureAwait(false);
        }
        catch (Exception error)
        {
            token.ThrowIfCancellationRequested();
            throw new PlaybackException(NativeHttpMediaPolicy.Classify(error), error);
        }
    }

    private static async Task<NativeHttpRangeSlice> ReadRangeSliceCoreAsync(Uri initialUri,
        Dictionary<string, string> headers, long startOffset, int maxBytes, CancellationToken token)
    {
        var client = NativeHttpMediaOptions.ProbeClient;
        var (response, finalUri) = await SendRangeRequestAsync(client, initialUri, headers, startOffset, maxBytes,
            includeRange: true, token).ConfigureAwait(false);
        try
        {
            int status = (int)response.StatusCode;
            if (status == 416 && startOffset == 0)
            {
                response.Dispose();
                (response, finalUri) = await SendRangeRequestAsync(client, initialUri, headers, 0, maxBytes,
                    includeRange: false, token).ConfigureAwait(false);
                status = (int)response.StatusCode;
            }
            var parsedRange = ParseAndValidateMediaResponse(response, startOffset, allowFullResponse: startOffset == 0);
            if (response.Content.Headers.ContentEncoding.Any(value =>
                !value.Equals("identity", StringComparison.OrdinalIgnoreCase)))
                throw new PlaybackException(PlaybackError.HttpEncodingUnsupported);
            if (response.Content.Headers.ContentType?.MediaType?.StartsWith("multipart/",
                StringComparison.OrdinalIgnoreCase) == true)
                throw new PlaybackException(PlaybackError.HttpInvalidRange);
            string mediaType = response.Content.Headers.ContentType?.MediaType?.ToLowerInvariant() ?? "";
            if (mediaType.Contains("mpegurl", StringComparison.Ordinal) ||
                mediaType.Contains("dash", StringComparison.Ordinal) ||
                mediaType.Contains("vnd.ms-sstr", StringComparison.Ordinal))
                throw new PlaybackException(PlaybackError.UnsupportedAdaptive);

            long? totalLength = parsedRange.Total;

            byte[] bytes = await ReadBoundedAsync(response, maxBytes, token).ConfigureAwait(false);
            if (startOffset == 0) RequireProgressiveFormat(bytes);
            return new NativeHttpRangeSlice(bytes, totalLength, finalUri,
                response.Content.Headers.ContentType?.MediaType);
        }
        finally
        {
            response.Dispose();
        }
    }

    private static async Task<(HttpResponseMessage Response, Uri FinalUri)> SendRangeRequestAsync(HttpClient client,
        Uri initialUri, Dictionary<string, string> headers, long startOffset, int maxBytes, bool includeRange,
        CancellationToken token)
    {
        var visited = new HashSet<string>(StringComparer.Ordinal);
        var currentUri = initialUri;
        for (int hop = 0; ; hop++)
        {
            token.ThrowIfCancellationRequested();
            NativeHttpMediaOptions.ValidateSyntax(currentUri);
            NativeHttpMediaPolicy.RejectAdaptivePath(currentUri);
            if (!visited.Add(currentUri.AbsoluteUri))
                throw new PlaybackException(PlaybackError.HttpRedirectFailed);
            using var request = new HttpRequestMessage(HttpMethod.Get, currentUri)
            {
                Version = HttpVersion.Version11,
                VersionPolicy = HttpVersionPolicy.RequestVersionOrLower
            };
            foreach (var (name, value) in headers)
                request.Headers.TryAddWithoutValidation(name, value);
            NativeHttpMediaOptions.ApplyUserInfo(request);
            request.Headers.AcceptEncoding.ParseAdd("identity");
            if (includeRange)
                request.Headers.Range = new RangeHeaderValue(startOffset, startOffset + maxBytes - 1);
            var candidate = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token)
                .ConfigureAwait(false);
            int status = (int)candidate.StatusCode;
            if (status is 301 or 302 or 303 or 307 or 308)
            {
                if (hop >= RangeProbeRedirectLimit || candidate.Headers.Location is not { } location)
                {
                    candidate.Dispose();
                    throw new PlaybackException(PlaybackError.HttpRedirectFailed);
                }
                var next = location.IsAbsoluteUri ? location : new Uri(currentUri, location);
                NativeHttpMediaOptions.ValidateSyntax(next);
                using (var redirectRequest = new HttpRequestMessage(HttpMethod.Get, next))
                    NativeHttpMediaPolicy.SanitizeRedirectHeaders(redirectRequest, currentUri, next);
                if (!string.Equals(currentUri.Host, next.Host, StringComparison.OrdinalIgnoreCase) || currentUri.Port != next.Port || !string.Equals(currentUri.Scheme, next.Scheme, StringComparison.OrdinalIgnoreCase))
                { headers.Remove("Authorization"); headers.Remove("Cookie"); }
                currentUri = next;
                candidate.Dispose();
                continue;
            }
            return (candidate, currentUri);
        }
    }

    private static async Task<byte[]> ReadBoundedAsync(HttpResponseMessage response, int maxBytes, CancellationToken token)
    {
        await using var body = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
        var chunk = new byte[Math.Min(maxBytes, RangeProbeChunkBytes)];
        using var collected = new MemoryStream(Math.Min(maxBytes, 64 * 1024));
        while (collected.Length < maxBytes)
        {
            int want = (int)Math.Min(chunk.Length, maxBytes - collected.Length);
            int read = await body.ReadAsync(chunk.AsMemory(0, want), token).ConfigureAwait(false);
            if (read == 0) break;
            collected.Write(chunk, 0, read);
        }
        return collected.ToArray();
    }

    private static string StatusError(int status) => status switch
    {
        401 or 403 => PlaybackError.HttpUnauthorized,
        404 => PlaybackError.HttpNotFound,
        410 => PlaybackError.HttpExpired,
        416 => PlaybackError.HttpRangeRejected,
        429 => PlaybackError.HttpThrottled,
        >= 500 => PlaybackError.HttpServerFailed,
        _ => PlaybackError.HttpStatusFailed
    };

    public static async Task<long> CopyCompleteAsync(Uri uri, IEnumerable<KeyValuePair<string, string>>? headers,
        Stream destination, long maximumBytes, NativeHttpMediaOptions? options = null,
        CancellationToken token = default, Action<long>? progress = null, Action<NativeHttpStreamMetadata>? opened = null)
    {
        if (maximumBytes <= 0) throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        var effectiveOptions = options ?? new NativeHttpMediaOptions();
        var normalizedHeaders = NativeHttpMediaPolicy.ValidateRequest(uri, headers, allowAdaptive: false);
        var (client, ownsClient) = effectiveOptions.AcquireClient();
        try
        {
            return await CopyCompleteCoreAsync(client, uri, normalizedHeaders, destination, maximumBytes,
                effectiveOptions, token, progress, opened).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            token.ThrowIfCancellationRequested();
            throw new PlaybackException(NativeHttpMediaPolicy.Classify(error), error);
        }
        finally
        {
            if (ownsClient) { try { client.Dispose(); } catch { } }
        }
    }

    public static async Task<NativeHttpRangeStream> OpenRangeStreamAsync(Uri uri,
        IEnumerable<KeyValuePair<string, string>>? headers, long startOffset, CancellationToken token = default,
        NativeHttpMediaOptions? options = null)
    {
        if (startOffset < 0) throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        var effectiveOptions = options ?? new NativeHttpMediaOptions();
        var normalizedHeaders = NativeHttpMediaPolicy.ValidateRequest(uri, headers, allowAdaptive: false);
        var (client, ownsClient) = effectiveOptions.AcquireClient();
        bool transferred = false;
        try
        {
            var result = await OpenRangeCoreAsync(client, ownsClient, uri, normalizedHeaders, startOffset,
                effectiveOptions, token).ConfigureAwait(false);
            transferred = true;
            return result;
        }
        catch (Exception error)
        {
            token.ThrowIfCancellationRequested();
            throw new PlaybackException(NativeHttpMediaPolicy.Classify(error), error);
        }
        finally
        {
            if (ownsClient && !transferred) { try { client.Dispose(); } catch { } }
        }
    }

    private static async Task<NativeHttpRangeStream> OpenRangeCoreAsync(HttpClient client, bool ownsClient,
        Uri initialUri, Dictionary<string, string> headers, long startOffset, NativeHttpMediaOptions options,
        CancellationToken token)
    {
        HttpResponseMessage? response = null;
        using var openDeadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        openDeadline.CancelAfter(options.RequestTimeout);
        try
        {
            response = await SendWithRedirectsAsync(client, initialUri, headers, startOffset, options, openDeadline.Token)
                .ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            int statusCode = (int)response.StatusCode;
            if (response.Content.Headers.ContentEncoding.Any(value =>
                !value.Equals("identity", StringComparison.OrdinalIgnoreCase)))
                throw new PlaybackException(PlaybackError.HttpEncodingUnsupported);
            if (response.Content.Headers.ContentType?.MediaType?.StartsWith("multipart/",
                StringComparison.OrdinalIgnoreCase) == true)
                throw new PlaybackException(PlaybackError.HttpInvalidRange);
            string mediaType = response.Content.Headers.ContentType?.MediaType?.ToLowerInvariant() ?? "";
            if (mediaType.Contains("mpegurl", StringComparison.Ordinal) ||
                mediaType.Contains("dash", StringComparison.Ordinal) ||
                mediaType.Contains("vnd.ms-sstr", StringComparison.Ordinal))
                throw new PlaybackException(PlaybackError.UnsupportedAdaptive);

            var parsedRange = ParseAndValidateMediaResponse(response, startOffset, allowFullResponse: startOffset == 0);
            long? totalLength = parsedRange.Total, rangeStart = parsedRange.Start, rangeEnd = parsedRange.End;

            bool acceptRanges = AcceptsByteRanges(response, statusCode);
            var stream = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
            var result = new NativeHttpRangeStream(response, ownsClient ? client : null, statusCode, stream,
                totalLength, rangeStart, rangeEnd, acceptRanges);
            response = null;
            return result;
        }
        finally
        {
            response?.Dispose();
        }
    }

    private static async Task<HttpResponseMessage> SendWithRedirectsAsync(HttpClient client, Uri initialUri,
        Dictionary<string, string> headers, long startOffset, NativeHttpMediaOptions options, CancellationToken openToken)
    {
        var visited = new HashSet<string>(StringComparer.Ordinal);
        var currentUri = initialUri;
        for (int hop = 0; ; hop++)
        {
            openToken.ThrowIfCancellationRequested();
            NativeHttpMediaOptions.ValidateSyntax(currentUri);
            NativeHttpMediaPolicy.RejectAdaptivePath(currentUri);
            if (!visited.Add(currentUri.AbsoluteUri))
                throw new PlaybackException(PlaybackError.HttpRedirectFailed);
            using var request = new HttpRequestMessage(HttpMethod.Get, currentUri)
            {
                Version = HttpVersion.Version20,
                VersionPolicy = HttpVersionPolicy.RequestVersionOrLower
            };
            foreach (var (name, value) in headers)
                request.Headers.TryAddWithoutValidation(name, value);
            NativeHttpMediaOptions.ApplyUserInfo(request);
            request.Headers.AcceptEncoding.ParseAdd("identity");
            request.Headers.Range = new RangeHeaderValue(startOffset, null);
            var candidate = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, openToken)
                .ConfigureAwait(false);
            int status = (int)candidate.StatusCode;
            if (status is 301 or 302 or 303 or 307 or 308)
            {
                if (hop >= options.MaximumRedirects || candidate.Headers.Location is not { } location)
                {
                    candidate.Dispose();
                    throw new PlaybackException(PlaybackError.HttpRedirectFailed);
                }
                var next = location.IsAbsoluteUri ? location : new Uri(currentUri, location);
                NativeHttpMediaOptions.ValidateSyntax(next);
                if (!string.Equals(currentUri.Host, next.Host, StringComparison.OrdinalIgnoreCase) || currentUri.Port != next.Port || !string.Equals(currentUri.Scheme, next.Scheme, StringComparison.OrdinalIgnoreCase))
                { headers.Remove("Authorization"); headers.Remove("Cookie"); }
                currentUri = next;
                candidate.Dispose();
                continue;
            }
            return candidate;
        }
    }

    private static bool AcceptsByteRanges(HttpResponseMessage response, int status) =>
        response.Headers.AcceptRanges.Any(value => string.Equals(value, "bytes", StringComparison.OrdinalIgnoreCase)) ||
        status == 206 && response.Content.Headers.ContentRange is { HasRange: true, Unit: var unit } &&
            string.Equals(unit, "bytes", StringComparison.OrdinalIgnoreCase);

    private static async Task<long> CopyCompleteCoreAsync(HttpClient client, Uri initialUri,
        Dictionary<string, string> headers, Stream destination, long maximumBytes,
        NativeHttpMediaOptions options, CancellationToken token,
        Action<long>? progress, Action<NativeHttpStreamMetadata>? opened)
    {
        var buffer = new byte[NativeAvioHttpTransport.BufferCapacity];
        HttpResponseMessage? response = null;
        long? totalLength = null;
        long? responseEnd = null;
        long position = 0;
        bool acceptRanges = false;

        try
        {
            using (var openDeadline = CancellationTokenSource.CreateLinkedTokenSource(token))
            {
                openDeadline.CancelAfter(options.RequestTimeout);
                var openToken = openDeadline.Token;
                response = await SendWithRedirectsAsync(client, initialUri, headers, 0, options, openToken)
                    .ConfigureAwait(false);
                int status = (int)response.StatusCode;
                var parsedRange = ParseAndValidateMediaResponse(response, 0, allowFullResponse: true);
                if (response.Content.Headers.ContentEncoding.Any(value =>
                    !value.Equals("identity", StringComparison.OrdinalIgnoreCase)))
                {
                    throw new PlaybackException(PlaybackError.HttpEncodingUnsupported);
                }
                if (response.Content.Headers.ContentType?.MediaType?.StartsWith("multipart/",
                    StringComparison.OrdinalIgnoreCase) == true)
                {
                    throw new PlaybackException(PlaybackError.HttpInvalidRange);
                }
                string mediaType = response.Content.Headers.ContentType?.MediaType?.ToLowerInvariant() ?? "";
                if (mediaType.Contains("mpegurl", StringComparison.Ordinal) ||
                    mediaType.Contains("dash", StringComparison.Ordinal) ||
                    mediaType.Contains("vnd.ms-sstr", StringComparison.Ordinal))
                {
                    throw new PlaybackException(PlaybackError.UnsupportedAdaptive);
                }

                totalLength = parsedRange.Total;
                responseEnd = parsedRange.End is { } rangeEnd ? rangeEnd + 1 : totalLength;

                if (totalLength > maximumBytes)
                    throw new PlaybackException(PlaybackError.InvalidRequest);

                acceptRanges = AcceptsByteRanges(response, status);

                var body = await response!.Content.ReadAsStreamAsync(openToken).ConfigureAwait(false);
                int prefix = 0;
                while (prefix < 512)
                {
                    int limit = responseEnd is { } end ? (int)Math.Min(512 - prefix, end - position) : 512 - prefix;
                    if (limit <= 0) break;
                    int read = await body.ReadAsync(buffer.AsMemory(prefix, limit), openToken).ConfigureAwait(false);
                    if (read == 0)
                    {
                        if (responseEnd is { } expectedEnd && position != expectedEnd)
                            throw new PlaybackException(PlaybackError.HttpTruncated);
                        break;
                    }
                    prefix += read;
                    position += read;
                }

                RequireProgressiveFormat(buffer.AsSpan(0, prefix));
                opened?.Invoke(new NativeHttpStreamMetadata(totalLength, acceptRanges));

                long written = 0;
                if (prefix > 0)
                {
                    if (prefix > maximumBytes) throw new PlaybackException(PlaybackError.InvalidRequest);
                    await destination.WriteAsync(buffer.AsMemory(0, prefix), token).ConfigureAwait(false);
                    written += prefix;
                    progress?.Invoke(written);
                }

                int partialRetries = 0;
                using var readDeadline = CancellationTokenSource.CreateLinkedTokenSource(token);
                while (true)
                {
                    token.ThrowIfCancellationRequested();
                    if (totalLength == position) break;
                    if (responseEnd is { } end && position == end)
                    {
                        if (status != 206 || totalLength is not { } fullLength || ++partialRetries > 5)
                            throw new PlaybackException(PlaybackError.HttpTruncated);
                        response.Dispose();
                        response = await SendWithRedirectsAsync(client, initialUri, headers, position, options, openToken)
                            .ConfigureAwait(false);
                        var nextRange = ParseAndValidateMediaResponse(response, position, allowFullResponse: false);
                        if (nextRange.Total != fullLength)
                            throw new PlaybackException(PlaybackError.HttpRepresentationChanged);
                        responseEnd = nextRange.End is { } nextEnd ? nextEnd + 1 : null;
                        body = await response.Content.ReadAsStreamAsync(openToken).ConfigureAwait(false);
                        continue;
                    }

                    int limit = responseEnd is { } sliceEnd ? (int)Math.Min(buffer.Length, sliceEnd - position) : buffer.Length;
                    readDeadline.TryReset();
                    readDeadline.CancelAfter(options.ReadTimeout);
                    int read = await body.ReadAsync(buffer.AsMemory(0, limit), readDeadline.Token).ConfigureAwait(false);
                    if (read == 0)
                    {
                        if (responseEnd is { } expectedEnd && position != expectedEnd)
                            throw new PlaybackException(PlaybackError.HttpTruncated);
                        break;
                    }
                    position += read;
                    if (written + read > maximumBytes) throw new PlaybackException(PlaybackError.InvalidRequest);
                    await destination.WriteAsync(buffer.AsMemory(0, read), token).ConfigureAwait(false);
                    written += read;
                    progress?.Invoke(written);
                }

                if (written == 0 || (totalLength is { } expectedTotal && written != expectedTotal))
                    throw new PlaybackException(PlaybackError.HttpTruncated);
                return written;
            }
        }
        finally
        {
            response?.Dispose();
        }
    }

    private static void RequireProgressiveFormat(ReadOnlySpan<byte> bytes)
    {
        string text = Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF', ' ', '\t', '\r', '\n');
        if (text.StartsWith("#EXTM3U", StringComparison.OrdinalIgnoreCase) ||
            text.Contains("<MPD", StringComparison.OrdinalIgnoreCase) ||
            text.Contains("<SmoothStreamingMedia", StringComparison.OrdinalIgnoreCase))
            throw new PlaybackException(PlaybackError.UnsupportedAdaptive);

        if (bytes.Length >= 12 && (
                (bytes[..4].SequenceEqual("RIFF"u8) && (bytes.Slice(8, 4).SequenceEqual("WAVE"u8) || bytes.Slice(8, 4).SequenceEqual("AVI "u8))) ||
                (bytes[..4].SequenceEqual("FORM"u8) && (bytes.Slice(8, 4).SequenceEqual("AIFF"u8) || bytes.Slice(8, 4).SequenceEqual("AIFC"u8))) ||
                bytes.Slice(4, 4).SequenceEqual("ftyp"u8)) ||
            bytes.StartsWith("fLaC"u8) || bytes.StartsWith("OggS"u8) ||
            bytes.StartsWith("MAC "u8) || bytes.StartsWith("DSD "u8) || bytes.StartsWith("wvpk"u8) ||
            bytes.StartsWith("#!AMR"u8) || bytes.StartsWith("ID3"u8) ||
            bytes.StartsWith((ReadOnlySpan<byte>)[0x1a, 0x45, 0xdf, 0xa3]) ||
            bytes.StartsWith((ReadOnlySpan<byte>)[0x30, 0x26, 0xb2, 0x75]) ||
            bytes.StartsWith((ReadOnlySpan<byte>)[0x0b, 0x77]) ||
            bytes.Length >= 4 && bytes[0] == 0xff &&
            ((bytes[1] & 0xf6) == 0xf0 || (bytes[1] & 0xe0) == 0xe0 && (bytes[1] & 6) != 0))
            return;
        throw new PlaybackException(PlaybackError.HttpFormatUnsupported);
    }
}
