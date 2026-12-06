using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;

namespace MeowFilm.Core.Media;

/// <summary>Bounded complete progressive transfer using controlled HTTP transport.</summary>
public static class NativeHttpMediaTransfer
{
    public static async Task<long> CopyCompleteAsync(Uri uri, IEnumerable<KeyValuePair<string, string>>? headers,
        Stream destination, long maximumBytes, NativeHttpMediaOptions? options = null,
        CancellationToken token = default, Action<long>? progress = null, Action<long?>? opened = null)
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
            throw new PlaybackException(NativeHttpMediaPolicy.Classify(error));
        }
        finally
        {
            if (ownsClient) { try { client.Dispose(); } catch { } }
        }
    }

    private static async Task<long> CopyCompleteCoreAsync(HttpClient client, Uri initialUri,
        Dictionary<string, string> headers, Stream destination, long maximumBytes,
        NativeHttpMediaOptions options, CancellationToken token,
        Action<long>? progress, Action<long?>? opened)
    {
        var buffer = new byte[NativeAvioHttpTransport.BufferCapacity];
        var visited = new HashSet<string>(StringComparer.Ordinal);
        var currentUri = initialUri;
        HttpResponseMessage? response = null;
        long? totalLength = null;
        long? responseEnd = null;
        long position = 0;

        try
        {
            using (var openDeadline = CancellationTokenSource.CreateLinkedTokenSource(token))
            {
                openDeadline.CancelAfter(options.RequestTimeout);
                var openToken = openDeadline.Token;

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
                    request.Headers.Range = new RangeHeaderValue(0, null);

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
                        currentUri = next;
                        candidate.Dispose();
                        continue;
                    }

                    if (status is not (200 or 206))
                    {
                        candidate.Dispose();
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
                    if (candidate.Content.Headers.ContentEncoding.Any(value =>
                        !value.Equals("identity", StringComparison.OrdinalIgnoreCase)))
                    {
                        candidate.Dispose();
                        throw new PlaybackException(PlaybackError.HttpEncodingUnsupported);
                    }
                    if (candidate.Content.Headers.ContentType?.MediaType?.StartsWith("multipart/",
                        StringComparison.OrdinalIgnoreCase) == true)
                    {
                        candidate.Dispose();
                        throw new PlaybackException(PlaybackError.HttpInvalidRange);
                    }
                    string mediaType = candidate.Content.Headers.ContentType?.MediaType?.ToLowerInvariant() ?? "";
                    if (mediaType.Contains("mpegurl", StringComparison.Ordinal) ||
                        mediaType.Contains("dash", StringComparison.Ordinal) ||
                        mediaType.Contains("vnd.ms-sstr", StringComparison.Ordinal))
                    {
                        candidate.Dispose();
                        throw new PlaybackException(PlaybackError.UnsupportedAdaptive);
                    }

                    if (status == 206)
                    {
                        var range = candidate.Content.Headers.ContentRange;
                        if (range is null || !string.Equals(range.Unit, "bytes", StringComparison.OrdinalIgnoreCase) ||
                            !range.HasRange || range.From != 0 || range.To < 0 ||
                            (range.HasLength && (range.Length <= 0 || range.To >= range.Length)) ||
                            (candidate.Content.Headers.ContentLength is { } count && count != range.To - range.From + 1))
                        {
                            candidate.Dispose();
                            throw new PlaybackException(PlaybackError.HttpInvalidRange);
                        }
                        totalLength = range.HasLength ? range.Length : null;
                        responseEnd = range.To + 1;
                    }
                    else
                    {
                        if (candidate.Content.Headers.ContentRange is not null)
                        {
                            candidate.Dispose();
                            throw new PlaybackException(PlaybackError.HttpInvalidRange);
                        }
                        totalLength = candidate.Content.Headers.ContentLength;
                        responseEnd = totalLength;
                    }

                    if (totalLength > maximumBytes)
                    {
                        candidate.Dispose();
                        throw new PlaybackException(PlaybackError.InvalidRequest);
                    }

                    response = candidate;
                    break;
                }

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
                opened?.Invoke(totalLength);

                long written = 0;
                if (prefix > 0)
                {
                    if (prefix > maximumBytes) throw new PlaybackException(PlaybackError.InvalidRequest);
                    await destination.WriteAsync(buffer.AsMemory(0, prefix), token).ConfigureAwait(false);
                    written += prefix;
                    progress?.Invoke(written);
                }

                while (true)
                {
                    token.ThrowIfCancellationRequested();
                    if (totalLength == position) break;
                    if (responseEnd is { } end && position == end)
                    {
                        throw new PlaybackException(PlaybackError.HttpTruncated);
                    }

                    int limit = responseEnd is { } sliceEnd ? (int)Math.Min(buffer.Length, sliceEnd - position) : buffer.Length;
                    using var readDeadline = CancellationTokenSource.CreateLinkedTokenSource(token);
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
