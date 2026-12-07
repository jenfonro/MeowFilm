using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.PlaybackCache;

namespace MeowFilm.Capabilities;

/// <summary>A chorus read survives track changes and writes its recording-bound result to cache.</summary>
internal sealed class MusicChorusClient(MusicPlatformCatalog catalog, MusicChorusCache cache)
{
    internal async Task<(double Start, double End)?> ReadAsync(MusicChorusKey key)
    {
        if (await cache.ReadAsync(key, CancellationToken.None) is { } cached) return cached;
        var result = await catalog.ChorusAsync(key.Platform, key.NativeId, CancellationToken.None);
        var point = result.GetProperty("point");
        if (point.ValueKind == System.Text.Json.JsonValueKind.Null) return null;
        double start = point.GetProperty("start").GetDouble(), end = point.GetProperty("end").GetDouble();
        MusicRules.Require(start >= 0 && end > start && end <= key.RecordingDuration, "INVALID_RESPONSE");
        await cache.PutAsync(key, start, end, CancellationToken.None);
        return (start, end);
    }
}
