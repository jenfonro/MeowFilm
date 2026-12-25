using System.Net.Http;

namespace MeowFilm.Core.Media;

public static class NativeHttpMediaPolicy
{
    private static readonly HashSet<string> TransportManagedHeaders = new(StringComparer.OrdinalIgnoreCase)
    {
        "Host", "Connection", "Keep-Alive", "TE", "Trailer", "Transfer-Encoding", "Upgrade", "Expect",
        "Range", "Accept-Encoding", "Content-Length", "Proxy-Authorization", "Proxy-Connection"
    };

    private static readonly string[] AdaptiveExtensions = [".m3u8", ".m3u", ".mpd", ".ism", ".isml"];

    public static Dictionary<string, string> NormalizeHeaders(IEnumerable<KeyValuePair<string, string>>? headers)
    {
        var copy = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (headers is null) return copy;

        foreach (var (name, value) in headers)
        {
            if (!IsValidHeaderName(name) || !IsValidHeaderValue(value))
                throw new PlaybackException(PlaybackError.InvalidHeaders);

            if (TransportManagedHeaders.Contains(name))
                continue;

            copy[name] = value;
        }

        return copy;
    }

    public static Dictionary<string, string> ValidateRequest(Uri uri,
        IEnumerable<KeyValuePair<string, string>>? headers, bool allowAdaptive = false)
    {
        NativeHttpMediaOptions.ValidateSyntax(uri);
        if (!allowAdaptive) RejectAdaptivePath(uri);
        return NormalizeHeaders(headers);
    }

    public static void RejectAdaptivePath(Uri uri)
    {
        string path = Uri.UnescapeDataString(uri.AbsolutePath);
        if (AdaptiveExtensions.Any(extension => path.EndsWith(extension, StringComparison.OrdinalIgnoreCase)))
            throw new PlaybackException(PlaybackError.UnsupportedAdaptive);
    }

    public static string Classify(Exception error)
    {
        for (Exception? current = error; current is not null; current = current.InnerException)
            if (current is PlaybackException known) return known.Code;
        return error switch
        {
            UriFormatException => PlaybackError.UnsupportedUri,
            OperationCanceledException => PlaybackError.HttpDeadline,
            HttpRequestException { HttpRequestError: HttpRequestError.SecureConnectionError } => PlaybackError.HttpTlsFailed,
            HttpRequestException { HttpRequestError: HttpRequestError.ResponseEnded } => PlaybackError.HttpTruncated,
            HttpIOException { HttpRequestError: HttpRequestError.ResponseEnded } => PlaybackError.HttpTruncated,
            _ => PlaybackError.HttpNetworkFailed
        };
    }

    internal static void SanitizeRedirectHeaders(HttpRequestMessage request, Uri previous, Uri next)
    {
        bool changed = !string.Equals(previous.Scheme, next.Scheme, StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(previous.Host, next.Host, StringComparison.OrdinalIgnoreCase) || previous.Port != next.Port;
        bool downgrade = previous.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase) && next.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase);
        if (changed || downgrade)
        {
            request.Headers.Remove("Authorization"); request.Headers.Remove("Cookie");
            request.Headers.Remove("Proxy-Authorization");
        }
        request.Headers.Referrer = null;
        request.Headers.Remove("Origin");
    }

    private static bool IsValidHeaderName(string? name)
    {
        if (string.IsNullOrEmpty(name)) return false;
        foreach (char c in name)
        {
            if (!IsTchar(c)) return false;
        }
        return true;
    }

    private static bool IsTchar(char c) =>
        c is (>= '0' and <= '9') or (>= 'A' and <= 'Z') or (>= 'a' and <= 'z')
            or '!' or '#' or '$' or '%' or '&' or '\'' or '*' or '+' or '-' or '.' or '^' or '_' or '`' or '|' or '~';

    private static bool IsValidHeaderValue(string? value)
    {
        if (value is null) return false;
        foreach (char c in value)
        {
            if (c == '\0' || c == '\r' || c == '\n' || c == '\x7f' || (c < 0x20 && c != '\t'))
                return false;
        }
        return true;
    }
}
