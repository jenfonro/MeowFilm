using System.Text.Json;
using System.Text.RegularExpressions;
using MeowFilm.Core.Media;
using MeowFilm.Media;

namespace MeowFilm.Capabilities;

internal static class PlayPayloadResolver
{
    internal static IReadOnlyList<FilmPlaybackCandidate> Read(JsonElement play)
    {
        if (play.ValueKind != JsonValueKind.Object) throw new FilmPlaybackException("INVALID_RESPONSE");
        JsonElement rawUrl = FilmJson.Member(play, "url");
        var topHeader = FilmJson.Member(play, "header");
        var topHeaders = FilmJson.Member(play, "headers");
        var headers = ReadHeaders(topHeader, topHeaders);
        var candidates = new List<(string Label, string Url, IReadOnlyDictionary<string, string> Headers, string? Upstream)>();
        if (rawUrl.ValueKind == JsonValueKind.String)
        {
            candidates.Add(("", rawUrl.GetString()!, headers, null));
        }
        else if (rawUrl.ValueKind == JsonValueKind.Array)
        {
            var rows = FilmJson.Array(rawUrl);
            bool alternating = rows.Length > 0 && rows.Length % 2 == 0 &&
                Enumerable.Range(0, rows.Length / 2).All(index =>
                    rows[index * 2].ValueKind == JsonValueKind.String &&
                    FilmJson.String(rows[index * 2]).Length > 0 &&
                    rows[index * 2 + 1].ValueKind == JsonValueKind.String &&
                    !(Uri.TryCreate(FilmJson.String(rows[index * 2]), UriKind.Absolute, out var labelUri) && labelUri.Scheme is ("http" or "https")) &&
                    Uri.TryCreate(FilmJson.String(rows[index * 2 + 1]), UriKind.Absolute, out var mediaUri) &&
                    mediaUri.Scheme is "http" or "https");
            if (alternating)
            {
                for (int index = 0; index < rows.Length; index += 2)
                    candidates.Add((FilmJson.String(rows[index]), FilmJson.String(rows[index + 1]), headers, null));
            }
            else
            {
                foreach (var row in rows)
                {
                    if (row.ValueKind == JsonValueKind.String) candidates.Add(("", FilmJson.String(row), headers, null));
                    else if (row.ValueKind == JsonValueKind.Object &&
                        FilmJson.Text(row, "url") is { Length: > 0 } objectUrl)
                        candidates.Add((FilmJson.Text(row, "name") is { Length: > 0 } name ? name : FilmJson.Text(row, "label"), objectUrl,
                            ReadHeaders(topHeader, topHeaders, FilmJson.Member(row, "header"), FilmJson.Member(row, "headers")), OptionalText(row, "upstreamUrl")));
                    else throw new FilmPlaybackException("INVALID_RESPONSE");
                }
            }
        }
        else if (rawUrl.ValueKind == JsonValueKind.Object)
        {
            if (rawUrl.TryGetProperty("url", out var objectUrl) && objectUrl.ValueKind == JsonValueKind.String)
            {
                string label = FilmJson.Text(rawUrl, "name");
                if (label.Length == 0) label = FilmJson.Text(rawUrl, "label");
                candidates.Add((label, objectUrl.GetString()!, ReadHeaders(topHeader, topHeaders, FilmJson.Member(rawUrl, "header"), FilmJson.Member(rawUrl, "headers")), OptionalText(rawUrl, "upstreamUrl")));
            }
            else
            {
                foreach (var property in rawUrl.EnumerateObject())
                {
                    if (property.Value.ValueKind != JsonValueKind.String)
                        throw new FilmPlaybackException("INVALID_RESPONSE");
                    candidates.Add((property.Name, property.Value.GetString()!, headers, null));
                }
            }
        }
        else throw new FilmPlaybackException("INVALID_RESPONSE");

        var addresses = new List<(string Label, Uri Address, IReadOnlyDictionary<string, string> Headers, Uri? DisplayAddress)>(candidates.Count);
        foreach (var (label, value, candidateHeaders, upstream) in candidates)
        {
            if (!Uri.TryCreate(value, UriKind.Absolute, out var address) ||
                address.Scheme is not ("http" or "https"))
                throw new FilmPlaybackException("INVALID_RESPONSE");
            Uri? displayAddress = null;
            if (upstream is not null && (!Uri.TryCreate(upstream, UriKind.Absolute, out displayAddress) || displayAddress.Scheme is not ("http" or "https")))
                throw new FilmPlaybackException("INVALID_RESPONSE");
            if (displayAddress is null && !address.IsLoopback) displayAddress = address;
            addresses.Add((label, address, candidateHeaders, displayAddress));
        }
        if (addresses.Count == 0) throw new FilmPlaybackException("MEDIA_UNAVAILABLE");

        var drm = FilmJson.Member(play, "drm");
        if (HasDrm(drm))
        {
            bool clearKey = IsDrmValue(drm, "type", "clearkey") || IsDrmValue(drm, "keySystem", "org.w3.clearkey");
            if (!clearKey && !addresses.Any(row => IsCleanCencAddress(row.Address)))
                throw new FilmPlaybackException("MEDIA_DRM_UNSUPPORTED");
            if (clearKey && addresses.Any(row => IsCleanCencAddress(row.Address)))
                addresses.RemoveAll(row => row.Label == "raw" && !IsCleanCencAddress(row.Address));
        }
        return addresses.Select((row, index) => new FilmPlaybackCandidate($"address:{index}", row.Address, row.Headers, row.DisplayAddress)).ToArray();
    }

    private static string? OptionalText(JsonElement value, string name)
    {
        var member = FilmJson.Member(value, name);
        if (member.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null) return null;
        if (member.ValueKind != JsonValueKind.String) throw new FilmPlaybackException("INVALID_RESPONSE");
        return member.GetString();
    }

    private static bool IsDrmValue(JsonElement drm, string name, string expected) =>
        string.Equals(FilmJson.Text(drm, name).Trim(FilmJson.InputWhitespace), expected, StringComparison.OrdinalIgnoreCase);

    private static bool HasDrm(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.Undefined or JsonValueKind.Null or JsonValueKind.False => false,
        JsonValueKind.Object => value.EnumerateObject().Any(),
        JsonValueKind.Array => value.GetArrayLength() > 0,
        JsonValueKind.String => value.GetString()!.Length > 0,
        JsonValueKind.Number => value.GetDouble() != 0,
        _ => true
    };
    private static bool IsCleanCencAddress(Uri address) =>
        address.Scheme == "http" && address.Host == "127.0.0.1" && !address.IsDefaultPort &&
        address.Query.Length == 0 && address.Fragment.Length == 0 &&
        Regex.IsMatch(address.AbsolutePath, @"\A/cenc/[A-Za-z0-9_-]{32}/[A-Za-z0-9_-]{32}/(?:stream\.mp4|manifest\.mpd)\z");

    private static IReadOnlyDictionary<string, string> ReadHeaders(params JsonElement[] headers)
    {
        var rawHeaders = new List<KeyValuePair<string, string>>();
        foreach (var header in headers) Add(header);
        return NativeHttpMediaPolicy.NormalizeHeaders(rawHeaders);

        void Add(JsonElement raw)
        {
            if (raw.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null) return;
            if (raw.ValueKind != JsonValueKind.Object) throw new FilmPlaybackException("INVALID_RESPONSE");
            foreach (var property in raw.EnumerateObject())
            {
                if (property.Value.ValueKind != JsonValueKind.String)
                    throw new FilmPlaybackException("INVALID_RESPONSE");
                rawHeaders.Add(new KeyValuePair<string, string>(property.Name, property.Value.GetString()!));
            }
        }
    }

}
