using System.Text.Json;
using MeowFilm.Media;

namespace MeowFilm.Capabilities;

/// <summary>Trusted receipt adapter. Key material never becomes a media URL or native string option.</summary>
internal static class FilmVideoInput
{
    internal static NativeVideoInput Read(JsonElement format, JsonElement drm)
    {
        var selected = ReadFormat(format);
        if (drm.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null) return new(selected);
        var keys = NativeClearKeySet.FromHex(ReadClearKeys(drm));
        try { return new(selected, keys); }
        catch { keys.Dispose(); throw; }
    }

    internal static NativeVideoFormat ReadFormat(JsonElement value)
    {
        if (value.ValueKind is JsonValueKind.Null or JsonValueKind.Undefined) return NativeVideoFormat.Auto;
        if (value.ValueKind != JsonValueKind.String) throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        // Format is a provider hint. Other containers use the same demuxer's normal probing.
        return value.GetString()!.ToLowerInvariant() switch
        {
            "hls" or "m3u8" or "application/vnd.apple.mpegurl" or "application/x-mpegurl" => NativeVideoFormat.Hls,
            "dash" or "mpd" or "application/dash+xml" => NativeVideoFormat.Dash,
            "mp4" or "video/mp4" or "progressive" => NativeVideoFormat.Progressive,
            _ => NativeVideoFormat.Auto
        };
    }

    internal static IReadOnlyDictionary<string, string> ReadClearKeys(JsonElement drm)
    {
        if (drm.ValueKind != JsonValueKind.Object)
            throw new FilmPlaybackException(PlaybackError.AdaptiveDrmUnsupported);
        bool hasType = TryMatch(drm, "type", "clearkey", out bool typeValid);
        bool hasKeySystem = TryMatch(drm, "keySystem", "org.w3.clearkey", out bool keySystemValid);
        if (!typeValid || !keySystemValid || (!hasType && !hasKeySystem))
            throw new FilmPlaybackException(PlaybackError.AdaptiveDrmUnsupported);
        var pairs = new Dictionary<string, string>(StringComparer.Ordinal);
        var hex = FilmJson.Member(drm, "clearKeys");
        var jwk = FilmJson.Member(drm, "keys");
        var rawKey = FilmJson.Member(drm, "key");
        int keyForms = Present(hex) + Present(jwk) + Present(rawKey);
        if (keyForms != 1)
            throw new FilmPlaybackException(PlaybackError.AdaptiveDrmUnsupported);

        if (hex.ValueKind == JsonValueKind.Object)
        {
            foreach (var entry in hex.EnumerateObject())
            {
                if (entry.Value.ValueKind != JsonValueKind.String || !pairs.TryAdd(entry.Name, entry.Value.GetString()!))
                    throw new FilmPlaybackException(PlaybackError.InvalidRequest);
            }
        }
        else if (jwk.ValueKind == JsonValueKind.Array)
        {
            ReadJwk(jwk, pairs);
        }
        else if (rawKey.ValueKind == JsonValueKind.String)
            ReadRawKey(rawKey.GetString()!, pairs);
        else throw new FilmPlaybackException(PlaybackError.AdaptiveDrmUnsupported);
        if (pairs.Count == 0) throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        return pairs;
    }

    private static int Present(JsonElement value) =>
        value.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null ? 0 : 1;

    private static void ReadRawKey(string value, Dictionary<string, string> pairs)
    {
        string keyText = value.Trim();
        if (keyText.Length == 0) throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        if (keyText.StartsWith('{'))
        {
            try
            {
                using var document = JsonDocument.Parse(keyText);
                if (document.RootElement.ValueKind != JsonValueKind.Object ||
                    !document.RootElement.TryGetProperty("keys", out var jwk))
                    throw new FilmPlaybackException(PlaybackError.InvalidRequest);
                ReadJwk(jwk, pairs);
            }
            catch (JsonException)
            {
                throw new FilmPlaybackException(PlaybackError.InvalidRequest);
            }
            return;
        }

        foreach (string part in keyText.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            string[] values = part.Split(':');
            if (values.Length != 2 || values[0].Length == 0 || values[1].Length == 0 ||
                !pairs.TryAdd(KeyHex(values[0], allowHex: true, allowUuid: true),
                    KeyHex(values[1], allowHex: true)))
                throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        }
    }

    private static void ReadJwk(JsonElement jwk, Dictionary<string, string> pairs)
    {
        if (jwk.ValueKind != JsonValueKind.Array)
            throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        foreach (var entry in jwk.EnumerateArray())
        {
            if (FilmJson.Text(entry, "kty") != "oct" ||
                !pairs.TryAdd(JwkHex(FilmJson.Member(entry, "kid")), JwkHex(FilmJson.Member(entry, "k"))))
                throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        }
    }

    private static bool TryMatch(JsonElement value, string name, string expected, out bool valid)
    {
        var field = FilmJson.Member(value, name);
        if (field.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null)
        {
            valid = true;
            return false;
        }
        valid = field.ValueKind == JsonValueKind.String &&
            string.Equals(field.GetString(), expected, StringComparison.OrdinalIgnoreCase);
        return valid;
    }

    private static string JwkHex(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.String) throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        return KeyHex(value.GetString()!);
    }

    private static string KeyHex(string text, bool allowHex = false, bool allowUuid = false)
    {
        if (allowUuid && text.Length == 36 && text[8] == '-' && text[13] == '-' &&
            text[18] == '-' && text[23] == '-' &&
            text.Where((_, index) => index != 8 && index != 13 && index != 18 && index != 23)
                .All(character => Uri.IsHexDigit(character)))
            text = text.Replace("-", string.Empty, StringComparison.Ordinal);
        if (allowHex && text.Length == 32 && text.All(Uri.IsHexDigit))
            return Convert.ToHexString(Convert.FromHexString(text));

        bool padded = text.Length == 24 && text.EndsWith("==", StringComparison.Ordinal);
        string token = padded ? text[..^2] : text;
        if (token.Length != 22 || token.Any(character =>
            !(char.IsAsciiLetterOrDigit(character) || character is '+' or '/' or '-' or '_')))
            throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        byte[] bytes;
        try { bytes = Convert.FromBase64String(token.Replace('-', '+').Replace('_', '/') + "=="); }
        catch (FormatException) { throw new FilmPlaybackException(PlaybackError.InvalidRequest); }
        string standard = Convert.ToBase64String(bytes).TrimEnd('=');
        string url = standard.Replace('+', '-').Replace('/', '_');
        if (bytes.Length != 16 || text != standard && text != standard + "==" && text != url && text != url + "==")
            throw new FilmPlaybackException(PlaybackError.InvalidRequest);
        return Convert.ToHexString(bytes);
    }
}
