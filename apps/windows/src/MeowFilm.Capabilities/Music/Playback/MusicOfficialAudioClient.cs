using MeowFilm.Capabilities.Accounts;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.PlaybackCache;

namespace MeowFilm.Capabilities;

/// <summary>An active shared VIP lease from another user in the server pool.</summary>
public sealed record MusicSharedVipLease(
    string Platform,
    string AccountId,
    string Cookie,
    string CookieHashPrefix,
    long VipExpiresAtMs);

/// <summary>Read-only shared VIP pool port injected by SyncCoordinator into MusicOfficialAudioClient.</summary>
public interface IMusicSharedVipLeaseProvider
{
    MusicSharedVipLease? TryGetLease(string platform);
    bool IsLeaseActive(string platform, string cookieHashPrefix);
    event Action<string?>? SharedPoolChanged;
}

/// <summary>Official audio authorization and URL caching, with account authority checked at actual consumption.</summary>
internal sealed class MusicOfficialAudioClient(IMusicAudioCredentials accounts, MusicPlatformClient platform,
    MusicSourceCache cache)
{
    private readonly object sharedGate = new();
    private readonly Dictionary<string, CancellationTokenSource> sharedAudioCts = new(StringComparer.Ordinal);
    private Task sharedClearTail = Task.CompletedTask;
    private IMusicSharedVipLeaseProvider? sharedVip;

    internal void AttachSharedVipProvider(IMusicSharedVipLeaseProvider? provider)
    {
        IMusicSharedVipLeaseProvider? previous;
        lock (sharedGate)
        {
            previous = sharedVip;
            sharedVip = provider;
        }
        if (previous is not null) previous.SharedPoolChanged -= OnSharedPoolChanged;
        if (provider is not null) provider.SharedPoolChanged += OnSharedPoolChanged;
    }

    internal Task WaitSharedRevocationSettledAsync(CancellationToken token = default)
    {
        Task tail;
        lock (sharedGate) tail = sharedClearTail;
        return tail.WaitAsync(token);
    }

    internal async Task<bool> IsOfficialScopeAuthorizedAsync(string platform, string scope, CancellationToken token)
    {
        if (string.IsNullOrEmpty(platform) || string.IsNullOrEmpty(scope)) return false;
        string sharedPrefix = $"shared:{platform}:";
        if (scope.StartsWith(sharedPrefix, StringComparison.Ordinal))
        {
            string cookieHashPrefix = scope[sharedPrefix.Length..];
            if (cookieHashPrefix.Length == 0) return false;
            IMusicSharedVipLeaseProvider? provider;
            lock (sharedGate) provider = sharedVip;
            return provider?.IsLeaseActive(platform, cookieHashPrefix) == true;
        }
        var account = await accounts.AcquireOfficialAsync(platform, allowGuest: true, token).ConfigureAwait(false);
        return account is not null && string.Equals(account.Scope, scope, StringComparison.Ordinal);
    }

    private void OnSharedPoolChanged(string? targetPlatform)
    {
        List<CancellationTokenSource> toCancel = [];
        lock (sharedGate)
        {
            if (string.IsNullOrEmpty(targetPlatform))
            {
                toCancel.AddRange(sharedAudioCts.Values);
                sharedAudioCts.Clear();
            }
            else if (sharedAudioCts.Remove(targetPlatform, out var cts))
            {
                toCancel.Add(cts);
            }
            // Serialize "shared:" URL cache clearing so subsequent reads wait for revocation to finish.
            var previousClear = sharedClearTail;
            sharedClearTail = ClearSharedSerialAsync(previousClear, targetPlatform);
        }
        foreach (var cts in toCancel)
        {
            try { cts.Cancel(); } catch { }
            cts.Dispose();
        }
    }

    private async Task ClearSharedSerialAsync(Task previous, string? targetPlatform)
    {
        try { await previous.ConfigureAwait(false); } catch { }
        try { await cache.ClearSharedPrefixAsync(targetPlatform, CancellationToken.None).ConfigureAwait(false); } catch { }
    }

    private CancellationToken GetSharedAudioToken(string targetPlatform)
    {
        lock (sharedGate)
        {
            if (!sharedAudioCts.TryGetValue(targetPlatform, out var cts) || cts.IsCancellationRequested)
            {
                cts = new CancellationTokenSource();
                sharedAudioCts[targetPlatform] = cts;
            }
            return cts.Token;
        }
    }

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
        var account = await accounts.AcquireOfficialAsync(recording.Platform, allowGuest, CancellationToken.None);
        var sharedProvider = sharedVip;
        var sharedLease = sharedProvider?.TryGetLease(recording.Platform);

        // If user has no personal signed-in session (or guest-only) and a shared VIP lease is available, use the isolated shared VIP path.
        if ((account is null || account.UserId == "0") && sharedLease is not null && sharedProvider is not null)
        {
            try
            {
                return await ResolveWithSharedLeaseAsync(song, recording, quality, policy, candidate, sharedProvider, sharedLease).ConfigureAwait(false);
            }
            catch (Exception) when (account is not null)
            {
                // Fall back to guest own account if shared lease fails.
            }
        }

        if (account is null)
            throw new MusicOperationException("AUTH_REQUIRED");

        try
        {
            var ownResolved = await ResolveWithOwnAccountAsync(song, recording, quality, policy, candidate, account).ConfigureAwait(false);
            // If user's personal non-VIP account only yielded a trial preview (full == false), try shared VIP lease for full track.
            if (ownResolved.Receipt.Full == false && sharedLease is not null && sharedProvider is not null)
            {
                try
                {
                    return await ResolveWithSharedLeaseAsync(song, recording, quality, policy, candidate, sharedProvider, sharedLease).ConfigureAwait(false);
                }
                catch
                {
                    return ownResolved;
                }
            }
            return ownResolved;
        }
        catch (Exception error) when (error is not OperationCanceledException &&
            MusicErrors.ErrorCode(error) != "AUTH_CHANGED" &&
            sharedLease is not null && sharedProvider is not null)
        {
            return await ResolveWithSharedLeaseAsync(song, recording, quality, policy, candidate, sharedProvider, sharedLease).ConfigureAwait(false);
        }
    }

    private async Task<ResolvedMusic> ResolveWithOwnAccountAsync(MusicSongRecord song, MusicSongSourceRecord recording,
        string quality, string policy, MusicAudioCandidate candidate, MusicPlatformSession account)
    {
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
            var cachedReceipt = Receipt(account.Scope, signature, cached.ActualQuality ?? "", cached.QualityVerified == true, cached.Duration, cached.Size, cached.Full);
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
        return await FinalizeAudioResultAsync(song, recording, quality, policy, candidate, account.Scope, signature, baseline, value, Current, CancellationToken.None).ConfigureAwait(false);

        AudioFileInfoRecord Receipt(string scope, string sig, string actualQuality, bool qualityVerified, double? seconds, long? bytes, bool? complete) =>
            new("official", recording.Platform, song.SongId, recording.SourceKey, scope, null, null, null,
                quality, quality, actualQuality, qualityVerified, false, policy, sig, seconds, bytes, complete,
                recording.Platform + "-official", null, null, null, null, null, null);
    }

    /// <summary>
    /// Isolated single-request shared VIP audio path (M7 + F8 + G2):
    /// - Calls MusicPlatformClient.CandidateAsync directly (NEVER RequestAsync or session.update).
    /// - Uses cache scope "shared:&lt;platform&gt;:&lt;cookieHashPrefix&gt;".
    /// - Double-checks lease validity before cache write AND before returning ResolvedMusic (zero generation/epoch tickets).
    /// </summary>
    private async Task<ResolvedMusic> ResolveWithSharedLeaseAsync(
        MusicSongRecord song,
        MusicSongSourceRecord recording,
        string quality,
        string policy,
        MusicAudioCandidate candidate,
        IMusicSharedVipLeaseProvider provider,
        MusicSharedVipLease lease)
    {
        string sharedScope = $"shared:{recording.Platform}:{lease.CookieHashPrefix}";
        void EnsureLeaseValid()
        {
            if (!provider.IsLeaseActive(recording.Platform, lease.CookieHashPrefix))
                throw new MusicOperationException("AUTH_CHANGED");
        }
        EnsureLeaseValid();
        CancellationToken sharedToken = GetSharedAudioToken(recording.Platform);
        await WaitSharedRevocationSettledAsync(sharedToken).ConfigureAwait(false);
        EnsureLeaseValid();
        string signature = MusicRules.CanonicalTupleHash(sharedScope, song.SongId, recording.SourceKey, quality);
        double baseline = recording.Duration is > 0 && double.IsFinite(recording.Duration.Value) ? recording.Duration.Value
            : song.Duration is > 0 && double.IsFinite(song.Duration.Value) ? song.Duration.Value : 0d;

        var cached = await cache.ReadAsync(sharedScope, song.SongId, signature, sharedToken).ConfigureAwait(false);
        if (cached is not null)
        {
            EnsureLeaseValid();
            var cachedUri = new Uri(cached.Url!);
            var cachedReceipt = new AudioFileInfoRecord("official", recording.Platform, song.SongId, recording.SourceKey, sharedScope,
                null, null, null, quality, quality, cached.ActualQuality ?? "", cached.QualityVerified == true, false,
                policy, signature, cached.Duration, cached.Size, cached.Full, recording.Platform + "-official",
                null, null, null, null, null, null);
            if (NeedsProbe(recording.Platform, cached.QualityVerified == true))
            {
                try { cachedReceipt = await MusicHeaderVerification.VerifyAsync(cachedReceipt, cachedUri, cached.Headers, baseline, sharedToken).ConfigureAwait(false); }
                catch (Exception error) when (error is not OperationCanceledException)
                {
                    await cache.InvalidateAsync(sharedScope, song.SongId, signature, CancellationToken.None).ConfigureAwait(false);
                    throw;
                }
                EnsureLeaseValid();
                await cache.PutAsync(sharedScope, song.SongId, signature,
                    new PlaybackSourceEntry(signature, 0, 0, 0, true, "official", recording.Platform, recording.SourceKey,
                        sharedScope, null, quality, cachedReceipt.ActualQuality ?? "", cachedReceipt.QualityVerified == true,
                        false, policy, signature, cachedUri.AbsoluteUri, cached.ExpiresAt, cachedReceipt.Duration,
                        cachedReceipt.Size, cached.Full, recording.Platform + "-official", quality, null) { Headers = cached.Headers },
                    CancellationToken.None).ConfigureAwait(false);
            }
            EnsureLeaseValid();
            return new(cachedUri, cached.Headers, candidate, sharedScope, signature, cachedReceipt, cached.ExpiresAt, EnsureLeaseValid);
        }

        // Single-request isolated candidate dispatch: NEVER mutates platform session.
        var value = await platform.CandidateAsync(
            recording.Platform,
            "audio",
            new { id = NativeMusicSong.InfoId(recording), musicInfo = MusicNodeSongCodec.MusicInfoToElement(recording), qualities = new[] { quality } },
            lease.Cookie,
            lease.AccountId,
            sharedToken).ConfigureAwait(false);

        EnsureLeaseValid();
        return await FinalizeAudioResultAsync(song, recording, quality, policy, candidate, sharedScope, signature, baseline, value, EnsureLeaseValid, sharedToken).ConfigureAwait(false);
    }

    private async Task<ResolvedMusic> FinalizeAudioResultAsync(
        MusicSongRecord song,
        MusicSongSourceRecord recording,
        string quality,
        string policy,
        MusicAudioCandidate candidate,
        string scope,
        string signature,
        double baseline,
        JsonElement value,
        Action verifyAuthority,
        CancellationToken probeToken)
    {
        string url = value.GetProperty("url").GetString()!;
        var uri = new Uri(url, UriKind.Absolute);
        MusicRules.Require(uri.Scheme is "http" or "https", "INVALID_MEDIA_CANDIDATE");
        string actual = value.GetProperty("actualQuality").GetString()!;
        bool verified = value.GetProperty("qualityVerified").GetBoolean();
        double? duration = value.GetProperty("duration").ValueKind == JsonValueKind.Null ? null : value.GetProperty("duration").GetDouble();
        duration ??= recording.Duration is > 0 ? recording.Duration : song.Duration is > 0 ? song.Duration : null;
        if (duration is { } durationValue && !double.IsFinite(durationValue)) throw new MusicOperationException("INVALID_MEDIA_CANDIDATE");
        long size = value.GetProperty("size").GetInt64();
        bool full = value.GetProperty("full").GetBoolean();
        long? expires = value.GetProperty("expiresAt").ValueKind == JsonValueKind.Null ? null : value.GetProperty("expiresAt").GetInt64();
        var receipt = new AudioFileInfoRecord("official", recording.Platform, song.SongId, recording.SourceKey, scope,
            null, null, null, quality, quality, actual, verified, false, policy, signature, duration, size, full,
            recording.Platform + "-official", null, null, null, null, null, null);
        var headers = value.TryGetProperty("headers", out var fields) && fields.ValueKind == JsonValueKind.Object
            ? fields.EnumerateObject().ToDictionary(field => field.Name, field => field.Value.GetString()!, StringComparer.OrdinalIgnoreCase)
            : new Dictionary<string, string>();
        if (NeedsProbe(recording.Platform, verified))
            receipt = await MusicHeaderVerification.VerifyAsync(receipt, uri, headers, baseline, probeToken).ConfigureAwait(false);

        // Secondary verification BEFORE writing urlCache! (G2)
        verifyAuthority();
        var entry = new PlaybackSourceEntry(signature, 0, 0, 0, true, "official", recording.Platform,
            recording.SourceKey, scope, null, quality, receipt.ActualQuality ?? "", receipt.QualityVerified == true,
            false, policy, signature, url, expires, receipt.Duration, receipt.Size, full,
            recording.Platform + "-official", quality, null) { Headers = headers };
        await cache.PutAsync(scope, song.SongId, signature, entry, CancellationToken.None).ConfigureAwait(false);

        // Secondary verification BEFORE delivering to playback! (G2)
        verifyAuthority();
        return new(uri, headers, candidate, scope, signature, receipt, expires, verifyAuthority);
    }

    /// <summary>NetEase official receipts already carry a verified actual quality; every other source is header-probed.</summary>
    private static bool NeedsProbe(string platform, bool verified) => !verified;
}
