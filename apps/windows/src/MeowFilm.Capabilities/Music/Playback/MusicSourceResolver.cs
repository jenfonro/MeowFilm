using MeowFilm.Audio;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Capabilities.Scripting;

namespace MeowFilm.Capabilities;

public sealed record MusicSourceChoice(string Key, string Provider, string Platform, string Quality, string State,
    bool Current, bool Selectable, string QualitySymbol = "", string Recording = "", string Level = "", string PlatformId = "", string ProviderId = "", bool CanExclude = false, string Title = "", string Detail = "")
{
    public string Key { get; } = Key;
    public string Provider { get; } = Provider;
    public string Platform { get; } = Platform;
    public string Quality { get; } = Quality;
    public string State { get; } = State;
    public bool Current { get; } = Current;
    public bool Selectable { get; } = Selectable;

    public string? OfficialPlatform => ProviderId == "official" ? PlatformId : null;
    public string QualitySymbol { get; } = QualitySymbol;
    public bool Badge => OfficialPlatform is null;
    public string Recording { get; } = Recording;
    public string Level { get; } = Level;
    public string PlatformId { get; } = PlatformId;
    public string ProviderId { get; } = ProviderId;
    public bool CanExclude { get; } = CanExclude;
    public string Title { get; } = string.IsNullOrEmpty(Title) ? Provider : Title;
    public string Detail { get; } = string.IsNullOrEmpty(Detail) ? (string.IsNullOrEmpty(Platform) ? Provider : $"{Platform} · {Provider}") : Detail;
    public string SourceDescription => string.IsNullOrEmpty(Platform) ? Provider : $"{Platform} · {Provider}";
}
public sealed record MusicQualityChoice(string Key, string Label, bool Current)
{
    public string Key { get; } = Key;
    public string Label { get; } = Label;
    public bool Current { get; } = Current;
}

internal sealed record MusicAudioCandidate(string Provider, string ProviderName, string Platform,
    string SourceKey, string Quality, Func<Task<ResolvedMusic>> Resolve, bool Cached = false)
{
    internal string Key => MusicRules.CanonicalArray(Provider, Platform, SourceKey, Quality);
}

internal sealed record MusicTierCandidates(MusicAudioCandidate[] Cached, MusicAudioCandidate[] Live);

internal sealed record ResolvedMusic(Uri? Uri, IReadOnlyDictionary<string, string> Headers,
    MusicAudioCandidate Candidate, string Scope, string Signature, AudioFileInfoRecord Receipt, long? ExpiresAt = null,
    Action? Authority = null, string? FileScope = null, string? FileSignature = null)
{
    internal string EffectiveFileScope => FileScope ?? Scope;
    internal string EffectiveFileSignature => FileSignature ?? Signature;
}

/// <summary>Builds policy-ordered candidates; short resolutions are never owned by a player surface.</summary>
internal sealed class MusicSourceResolver(MusicPreferencesService preferences, MusicExclusionService exclusions,
    MusicScriptOwner scripts, MusicOfficialAudioClient official, MusicSongMatcher matcher, MusicSongService songs,
    MusicSourceCache cache, MusicAudioFileCache audioFiles)
{
    internal async Task ConfirmAsync(ResolvedMusic media, MusicSongRecord song)
    {
        if (media.Candidate.Provider == "official" && media.Uri is null) return;
        var current = await songs.ReadSongAsync(song.SongId) ?? song;
        var recording = current.Sources.Single(row => row.SourceKey == media.Candidate.SourceKey);
        if (media.Candidate.Provider == "official") { await official.ConfirmAsync(media, recording); return; }
        var info = media.Receipt;
        await cache.ConfirmAsync(media.Scope, song.SongId, media.Signature,
            new(media.Signature, 0, 0, 0, true, info.Kind, info.Platform, info.SourceKey, info.Scope, null,
                info.Quality, info.ActualQuality, info.QualityVerified, true, info.QualityPolicySignature,
                info.QualityCacheSignature, media.Uri?.AbsoluteUri ?? "", media.ExpiresAt, info.Duration, info.Size,
                info.Full, info.Delivery, info.RequestedQuality, null), recording, CancellationToken.None);
    }
    internal Task<PlaybackSourceEntry?> ReadLatestConfirmedPointerAsync(string songId, CancellationToken token = default) =>
        cache.ReadLatestConfirmedPointerAsync(songId, token);
    private async Task<MusicScriptSourceSnapshot> AvailableScriptsAsync(CancellationToken token)
    {
        return await scripts.ListSourcesAsync().WaitAsync(token);
    }
    internal async Task<bool> ScriptEnabledAsync(string provider, CancellationToken token) =>
        (await AvailableScriptsAsync(token)).Items.Any(item => item.InstallationId == provider && item.Enabled);
    internal Task<bool> IsOfficialScopeAuthorizedAsync(string platform, string scope, CancellationToken token) =>
        official.IsOfficialScopeAuthorizedAsync(platform, scope, token);

    internal async Task<MusicSourceSession> CreateAsync(MusicSongRecord song, string? quality = null, CancellationToken token = default)
    {
        song = await songs.ReadSongAsync(song.SongId, token) ?? song;
        var policy = await preferences.GetQualityPolicyAsync(token);
        var enabled = await preferences.GetOfficialSourcesAsync(token);
        var excluded = (await exclusions.ListSourceExclusionsAsync(song.SongId, null, token)).Items;
        var installations = await AvailableScriptsAsync(token);
        var platforms = enabled.Enabled.Concat(installations.Items.Where(item => item.Enabled).SelectMany(item =>
            item.Sites?.Where(site => site.Value.SupportsAction("musicUrl")).Select(site => site.Key) ?? NativeMusicSong.Platforms))
            .Distinct(StringComparer.Ordinal).ToArray();

        var scriptHistory = await audioFiles.ReadScriptHistoryAsync(song.SongId, token);
        MusicQualityPolicy.Tier[] playbackTiers = quality is null ? MusicQualityPolicy.Tiers(policy.Settings) :
            MusicQualityPolicy.Exact(quality, policy.Settings) is { } exact ? [exact] : [];
        async Task<MusicTierCandidates[]> BuildTiersAsync(MusicSongRecord targetSong, MusicQualityPolicy.Tier[] tiers, CancellationToken buildToken = default)
        {
            var candidates = new List<MusicTierCandidates>();
            foreach (var tier in tiers)
            {
                buildToken.ThrowIfCancellationRequested();
                var items = new List<MusicAudioCandidate>();
                var cachedItems = new List<MusicAudioCandidate>();
                foreach (var level in tier.Levels)
                foreach (var info in scriptHistory.Where(info => info.Quality == level &&
                    !excluded.Any(item => item.Platform == info.Platform &&
                        (item.SourceKey is { } key ? key == info.SourceKey : item.Provider == info.InstallationId))))
                {
                    MusicAudioCandidate candidate = null!;
                    candidate = new(info.InstallationId!, info.ProviderName!, info.Platform!, info.SourceKey!, level,
                        () => Task.FromResult(new ResolvedMusic(null, new Dictionary<string, string>(), candidate,
                            info.Scope!, info.QualityCacheSignature!, info, FileScope: info.Scope,
                            FileSignature: info.QualityCacheSignature)), Cached: true);
                    cachedItems.Add(candidate);
                }
                foreach (var level in tier.Levels)
                foreach (var row in targetSong.Sources)
                {
                    bool Excluded(string provider) => excluded.Any(item => item.Platform == row.Platform &&
                        (item.SourceKey is { } key ? key == row.SourceKey : item.Provider == provider));
                    if (enabled.Enabled.Contains(row.Platform) && MusicQualityPolicy.SupportsOfficialQuality(row.Platform, level) && !Excluded("official"))
                    {
                        MusicAudioCandidate candidate = null!;
                        candidate = new("official", MusicSourceRow.OfficialName(row.Platform), row.Platform, row.SourceKey, level,
                            () => official.ResolveAsync(targetSong, row, level, policy.Signature, candidate));
                        items.Add(candidate);
                    }
                    if (!MusicQualityPolicy.LxTypes.Contains(level) || !NativeMusicSong.HasRecordingQuality(row, level)) continue;
                    foreach (var installation in installations.Items.Where(item => item.Enabled && !Excluded(item.InstallationId)))
                    {
                        if (installation.Sites is { } sites && (!sites.TryGetValue(row.Platform, out var site) ||
                            !site.SupportsAction("musicUrl") || !site.SupportsQuality(level))) continue;
                        MusicAudioCandidate candidate = null!;
                        candidate = new(installation.InstallationId, installation.Name, row.Platform, row.SourceKey, level, async () =>
                        {
                            string scope = "script:" + installation.InstallationId;
                            string fileSignature = MusicAudioFileCache.ScriptSignature(installation.InstallationId, row.Platform, row.SourceKey, level);
                            string fileScope = "script:" + fileSignature;
                            double ExpectedDuration(double? duration) => duration is > 0 && double.IsFinite(duration.Value) ? duration.Value :
                                targetSong.Duration is > 0 && double.IsFinite(targetSong.Duration.Value) ? targetSong.Duration.Value :
                                row.Duration is > 0 && double.IsFinite(row.Duration.Value) ? row.Duration.Value : 0d;
                            double baseline = ExpectedDuration(null);
                            string signature = MusicRules.CanonicalTupleHash(installation.ExecutionHash, policy.Signature,
                                targetSong.SongId, row.SourceKey, level, MusicNodeSongCodec.MusicInfoToElement(row).GetRawText());
                            var cached = await cache.ReadAsync(scope, targetSong.SongId, signature, CancellationToken.None);
                            if (cached is not null)
                            {
                                var cachedReceipt = new AudioFileInfoRecord("script", row.Platform, targetSong.SongId, row.SourceKey,
                                    fileScope, null, installation.InstallationId, installation.Name, level, level, cached.ActualQuality ?? "", cached.QualityVerified == true,
                                    false, policy.Signature, fileSignature, ExpectedDuration(cached.Duration), 0L, true,
                                    "script", null, null, null, null, null, null);
                                if (cached.QualityVerified != true)
                                {
                                    try { cachedReceipt = await MusicHeaderVerification.VerifyAsync(cachedReceipt, new Uri(cached.Url!), cached.Headers, baseline, CancellationToken.None); }
                                    catch (Exception error) when (error is not OperationCanceledException)
                                    {
                                        await cache.InvalidateAsync(scope, targetSong.SongId, signature, CancellationToken.None);
                                        throw;
                                    }
                                    await cache.PutAsync(scope, targetSong.SongId, signature,
                                        cached with { ActualQuality = cachedReceipt.ActualQuality, QualityVerified = cachedReceipt.QualityVerified,
                                            Duration = cachedReceipt.Duration, Size = cachedReceipt.Size },
                                        CancellationToken.None);
                                }
                                return new ResolvedMusic(new(cached.Url!), cached.Headers, candidate, scope,
                                    signature, cachedReceipt, cached.ExpiresAt, FileScope: fileScope, FileSignature: fileSignature);
                            }
                            var reply = await scripts.ResolveOnlineAsync(installation.InstallationId, row.Platform, targetSong,
                                level, row.SourceKey, policy.Signature);
                            if (reply.Duration is { } actual && targetSong.Duration is { } expected && expected > 0 && Math.Abs(actual - expected) > 10)
                                throw new MusicOperationException("RECORDING_MISMATCH");
                            var receipt = await MusicHeaderVerification.VerifyAsync(
                                new AudioFileInfoRecord("script", row.Platform, targetSong.SongId, row.SourceKey,
                                    fileScope, null, installation.InstallationId, installation.Name,
                                    level, level, "", false, false, policy.Signature, fileSignature,
                                    ExpectedDuration(reply.Duration), 0L, true, "script", null, null, null, null, null, null),
                                reply.Uri, reply.Headers, baseline, CancellationToken.None);
                            await cache.PutAsync(scope, targetSong.SongId, signature,
                                    new(signature, 0, 0, 0, true, "script", row.Platform, row.SourceKey, scope, null,
                                        level, receipt.ActualQuality ?? "", receipt.QualityVerified == true, false, policy.Signature,
                                        reply.QualityCacheSignature, reply.Uri.AbsoluteUri, reply.ExpiresAt, receipt.Duration, receipt.Size,
                                        null, "script", level, null) { Headers = reply.Headers },
                                    CancellationToken.None);
                            return new(reply.Uri, reply.Headers, candidate, scope, signature, receipt, reply.ExpiresAt,
                                FileScope: fileScope, FileSignature: fileSignature);
                        });
                        var history = await cache.ReadHistoryAsync("script:" + installation.InstallationId, targetSong.SongId,
                            policy.Signature, level, buildToken);
                        if (history?.SourceKey == row.SourceKey) items.Insert(0, candidate);
                        else items.Add(candidate);
                    }
                }
                candidates.Add(new(cachedItems.DistinctBy(item => item.Key).ToArray(), items.DistinctBy(item => item.Key).ToArray()));
            }
            return candidates.ToArray();
        }
        Func<bool, Func<bool>, MusicSourceSession, Task<(MusicSongRecord Song, MusicTierCandidates[] Tiers, MusicTierCandidates[] BrowseTiers, bool CompletedAll)>>? discover = null;
        if (platforms.Length > 0)
            discover = async (includeKnownPlatforms, canSchedule, session) =>
            {
                var current = await songs.ReadSongAsync(song.SongId) ?? song;
                var pending = platforms.Where(platform => !session.IsPlatformExcluded(platform) &&
                    (includeKnownPlatforms || !current.Sources.Any(row => row.Platform == platform))).ToArray();
                foreach (var batch in pending.Chunk(4))
                {
                    if (!canSchedule()) break;
                    await Task.WhenAll(batch.Select(platform => matcher.MatchAsync(current, platform, "playback", contentFailed: includeKnownPlatforms)));
                    current = await songs.ReadSongAsync(song.SongId) ?? current;
                }
                bool completedAll = canSchedule();
                return (current, await BuildTiersAsync(current, playbackTiers),
                    await BuildTiersAsync(current, MusicQualityPolicy.SourceTiers), completedAll);
            };
        var initialPlaybackTiers = await BuildTiersAsync(song, playbackTiers, token);
        var initialBrowseTiers = await BuildTiersAsync(song, MusicQualityPolicy.SourceTiers, token);
        return new(song, policy, initialPlaybackTiers, initialBrowseTiers, discover);
    }
}

/// <summary>Header-only verification shared by official and script resolution before a URL is cached or returned.</summary>
internal static class MusicHeaderVerification
{
    internal static async Task<AudioFileInfoRecord> VerifyAsync(AudioFileInfoRecord receipt, Uri uri,
        IReadOnlyDictionary<string, string>? headers, double baselineDuration, CancellationToken token)
    {
        var probe = await NativeAudioHeaderProbe.ProbeAsync(uri, headers, token).ConfigureAwait(false);
        if (!probe.DurationEstimated && probe.DurationSeconds is { } seconds && baselineDuration > 0 &&
            Math.Abs(seconds - baselineDuration) > 10)
            throw new MusicOperationException("RECORDING_MISMATCH");
        double duration = probe.DurationSeconds ?? baselineDuration;
        var measured = MusicAudioQualityClassifier.ApplyMeasured(receipt, probe.Stream, probe.TotalBytes, duration, "header_probe");
        return measured with
        {
            Duration = probe.DurationSeconds ?? measured.Duration,
            Size = probe.TotalBytes ?? measured.Size
        };
    }
}
