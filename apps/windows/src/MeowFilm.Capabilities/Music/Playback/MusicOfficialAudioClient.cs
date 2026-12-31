using MeowFilm.Capabilities.Accounts;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.PlaybackCache;

namespace MeowFilm.Capabilities;

/// <summary>Official audio authorization and URL caching, with account authority checked at actual consumption.</summary>
internal sealed class MusicOfficialAudioClient(IMusicAudioCredentials accounts, MusicPlatformClient platform,
    MusicSourceCache cache)
{
    internal async Task<MusicOfficialCheckResult> CheckAsync(string provider)
    {
        string id = provider switch { "wy" => "347230", "tx" => "0039MnYb0qxYhV", "kg" => "30ece05c17d4e9ec8ba0ef9f96e7a07c",
            _ => throw new MusicOperationException("INVALID_REQUEST") };
        try
        {
            var account = await accounts.AcquireOfficialAsync(provider, true, CancellationToken.None)
                ?? throw new MusicOperationException("AUTH_REQUIRED");
            void Current() { if (!accounts.IsOfficialCurrent(account)) throw new MusicOperationException("AUTH_CHANGED"); }
            var receipt = await platform.RequestAsync(provider, "audio", new
            {
                id, musicInfo = provider == "kg" ? (object)new { hash = id } : new { songmid = id },
                qualities = new[] { "128k" }
            }, account, CancellationToken.None, Current);
            string address = receipt.GetProperty("url").GetString()!;
            var uri = new Uri(address, UriKind.Absolute);
            MusicRules.Require(uri.Scheme is ("http" or "https") && uri.UserInfo.Length == 0, "INVALID_MEDIA_CANDIDATE");
            return new(provider, "ok", null, "128k", provider + ":" + id);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        { return new(provider, "failed", MusicErrors.ErrorCode(error), "128k", provider + ":" + id); }
    }
    internal Task ConfirmAsync(ResolvedMusic media, MusicSongSourceRecord recording)
    {
        media.Authority?.Invoke();
        var info = media.Receipt;
        var entry = new PlaybackSourceEntry(media.Signature, 0, 0, 0, true, info.Kind, info.Platform,
            info.SourceKey, info.Scope, null, info.Quality, info.ActualQuality, info.QualityVerified, true,
            info.QualityPolicySignature, info.QualityCacheSignature, media.Uri!.AbsoluteUri, media.ExpiresAt,
            info.Duration, info.Size, info.Full, info.Delivery, info.RequestedQuality, null);
        return cache.ConfirmAsync(media.Scope, info.SongId!, media.Signature,
            entry, recording, CancellationToken.None);
    }
    internal async Task<ResolvedMusic> ResolveAsync(MusicSongRecord song, MusicSongSourceRecord recording,
        string quality, string policy, MusicAudioCandidate candidate)
    {
        bool allowGuest = recording.Platform is "tx" or "kg" || (recording.Platform == "wy" && quality == "128k");
        var account = await accounts.AcquireOfficialAsync(recording.Platform, allowGuest, CancellationToken.None)
            ?? throw new MusicOperationException("AUTH_REQUIRED");
        void Current() { if (!accounts.IsOfficialCurrent(account)) throw new MusicOperationException("AUTH_CHANGED"); }
        Current();
        string signature = MusicRules.CanonicalTupleHash(account.Scope, song.SongId, recording.SourceKey, quality);
        double baseline = recording.Duration is > 0 && double.IsFinite(recording.Duration.Value) ? recording.Duration.Value
            : song.Duration is > 0 && double.IsFinite(song.Duration.Value) ? song.Duration.Value : 0d;
        var cached = await cache.ReadAsync(account.Scope, song.SongId, signature, CancellationToken.None);
        if (cached is not null)
        {
            Current();
            var cachedUri = new Uri(cached.Url!);
            var cachedReceipt = Receipt(cached.ActualQuality ?? "", cached.QualityVerified == true, cached.Duration, cached.Size, cached.Full);
            if (NeedsProbe(recording.Platform, cached.QualityVerified == true))
            {
                try { cachedReceipt = await MusicHeaderVerification.VerifyAsync(cachedReceipt, cachedUri, cached.Headers, baseline, CancellationToken.None); }
                catch (Exception error) when (error is not OperationCanceledException)
                {
                    await cache.InvalidateAsync(account.Scope, song.SongId, signature, CancellationToken.None);
                    throw;
                }
                await cache.PutAsync(account.Scope, song.SongId, signature,
                    new PlaybackSourceEntry(signature, 0, 0, 0, true, "official", recording.Platform, recording.SourceKey,
                        account.Scope, null, quality, cachedReceipt.ActualQuality ?? "", cachedReceipt.QualityVerified == true,
                        false, policy, signature, cachedUri.AbsoluteUri, cached.ExpiresAt, cachedReceipt.Duration,
                        cachedReceipt.Size, cached.Full, recording.Platform + "-official", quality, null) { Headers = cached.Headers },
                    CancellationToken.None);
            }
            return new(cachedUri, cached.Headers, candidate, account.Scope, signature,
                cachedReceipt, cached.ExpiresAt, Current);
        }
        var value = await platform.RequestAsync(recording.Platform, "audio", new
        { id = NativeMusicSong.InfoId(recording), musicInfo = MusicNodeSongCodec.MusicInfoToElement(recording), qualities = new[] { quality } },
            account, CancellationToken.None, Current);
        Current();
        string url = value.GetProperty("url").GetString()!;
        var uri = new Uri(url, UriKind.Absolute);
        MusicRules.Require(uri.Scheme is "http" or "https", "INVALID_MEDIA_CANDIDATE");
        string actual = value.GetProperty("actualQuality").GetString()!;
        bool verified = value.GetProperty("qualityVerified").GetBoolean();
        double? duration = value.GetProperty("duration").ValueKind == System.Text.Json.JsonValueKind.Null ? null : value.GetProperty("duration").GetDouble();
        duration ??= recording.Duration is > 0 ? recording.Duration : song.Duration is > 0 ? song.Duration : null;
        if (duration is { } durationValue && !double.IsFinite(durationValue)) throw new MusicOperationException("INVALID_MEDIA_CANDIDATE");
        long size = value.GetProperty("size").GetInt64();
        bool full = value.GetProperty("full").GetBoolean();
        long? expires = value.GetProperty("expiresAt").ValueKind == System.Text.Json.JsonValueKind.Null ? null : value.GetProperty("expiresAt").GetInt64();
        var receipt = Receipt(actual, verified, duration, size, full);
        var headers = value.TryGetProperty("headers", out var fields) && fields.ValueKind == JsonValueKind.Object
            ? fields.EnumerateObject().ToDictionary(field => field.Name, field => field.Value.GetString()!, StringComparer.OrdinalIgnoreCase)
            : new Dictionary<string, string>();
        if (NeedsProbe(recording.Platform, verified))
            receipt = await MusicHeaderVerification.VerifyAsync(receipt, uri, headers, baseline, CancellationToken.None);
        var entry = new PlaybackSourceEntry(signature, 0, 0, 0, true, "official", recording.Platform,
            recording.SourceKey, account.Scope, null, quality, receipt.ActualQuality ?? "", receipt.QualityVerified == true,
            false, policy, signature, url, expires, receipt.Duration, receipt.Size, full,
            recording.Platform + "-official", quality, null) { Headers = headers };
        await cache.PutAsync(account.Scope, song.SongId, signature, entry, CancellationToken.None);
        Current();
        return new(uri, headers, candidate, account.Scope, signature, receipt, expires, Current);

        AudioFileInfoRecord Receipt(string actualQuality, bool qualityVerified, double? seconds, long? bytes, bool? complete) =>
            new("official", recording.Platform, song.SongId, recording.SourceKey, account.Scope, null, null, null,
                quality, quality, actualQuality, qualityVerified, false, policy, signature, seconds, bytes, complete,
                recording.Platform + "-official", null, null, null, null, null, null);
    }

    /// <summary>NetEase official receipts already carry a verified actual quality; every other source is header-probed.</summary>
    private static bool NeedsProbe(string platform, bool verified) => !verified;
}
