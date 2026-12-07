using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Capabilities.Scripting;

namespace MeowFilm.Capabilities;

public sealed record MusicSourceChoice(string Key, string Provider, string Platform, string Quality, string State,
    bool Current, bool Selectable, string QualitySymbol = "", string Recording = "", string Level = "")
{
    public string Key { get; } = Key;
    public string Provider { get; } = Provider;
    public string Platform { get; } = Platform;
    public string Quality { get; } = Quality;
    public string State { get; } = State;
    public bool Current { get; } = Current;
    public bool Selectable { get; } = Selectable;

    public string QualitySymbol { get; } = QualitySymbol;
    public string Recording { get; } = Recording;
    public string Level { get; } = Level;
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
    internal string Key => Cached ? MusicRules.CanonicalArray(Provider, Platform, SourceKey, Quality, "cache") :
        MusicRules.CanonicalArray(Provider, Platform, SourceKey, Quality);
}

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
        if (media.Uri is null) return;
        var current = await songs.ReadSongAsync(song.SongId);
        var recording = current!.Sources.Single(row => row.SourceKey == media.Candidate.SourceKey);
        if (media.Candidate.Provider == "official") { await official.ConfirmAsync(media, recording); return; }
        var info = media.Receipt;
        await cache.ConfirmAsync(media.Scope, song.SongId, media.Signature,
            new(media.Signature, 0, 0, 0, true, info.Kind, info.Platform, info.SourceKey, info.Scope, null,
                info.Quality, info.ActualQuality, info.QualityVerified, true, info.QualityPolicySignature,
                info.QualityCacheSignature, media.Uri.AbsoluteUri, media.ExpiresAt, info.Duration, info.Size,
                info.Full, info.Delivery, info.RequestedQuality, null), recording, CancellationToken.None);
    }
    internal async Task<MusicSourceSession> CreateAsync(MusicSongRecord song, string? quality = null, bool explore = false)
    {
        var policy = await preferences.GetQualityPolicyAsync();
        var enabled = await preferences.GetOfficialSourcesAsync();
        var excluded = (await exclusions.ListSourceExclusionsAsync(song.SongId)).Items;
        var installations = await scripts.ListSourcesAsync();
        var platforms = enabled.Enabled.Concat(installations.Items.Where(item => item.Enabled).SelectMany(item =>
            item.Sites?.Where(site => site.Value.SupportsAction("musicUrl")).Select(site => site.Key) ?? NativeMusicSong.Platforms))
            .Distinct(StringComparer.Ordinal).ToArray();
        foreach (string platform in platforms)
        {
            if (!explore && song.Sources.Any(row => row.Platform == platform)) continue;
            await matcher.MatchAsync(song, platform, "playback", contentFailed: explore);
        }
        song = (await songs.ReadSongAsync(song.SongId))!;
        var scriptHistory = await audioFiles.ReadScriptHistoryAsync(song.SongId, CancellationToken.None);
        MusicQualityPolicy.Tier[] tiers = explore ? MusicQualityPolicy.SourceTiers : quality is null ? MusicQualityPolicy.Tiers(policy.Settings) :
            MusicQualityPolicy.Exact(quality, policy.Settings) is { } exact ? [exact] : [];
        var candidates = new List<MusicAudioCandidate[]>();
        foreach (var tier in tiers)
        {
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
            if (cachedItems.Count > 0) candidates.Add(cachedItems.DistinctBy(item => item.Key).ToArray());
            foreach (var level in tier.Levels)
            foreach (var row in song.Sources)
            {
                bool Excluded(string provider) => excluded.Any(item => item.Platform == row.Platform &&
                    (item.SourceKey is { } key ? key == row.SourceKey : item.Provider == provider));
                if (enabled.Enabled.Contains(row.Platform) && MusicQualityPolicy.SupportsOfficialQuality(row.Platform, level) && !Excluded("official"))
                {
                    MusicAudioCandidate candidate = null!;
                    candidate = new("official", MusicSourceRow.OfficialName(row.Platform), row.Platform, row.SourceKey, level,
                        () => official.ResolveAsync(song, row, level, policy.Signature, candidate));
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
                            song.Duration is > 0 && double.IsFinite(song.Duration.Value) ? song.Duration.Value :
                            row.Duration is > 0 && double.IsFinite(row.Duration.Value) ? row.Duration.Value : 0d;
                        string signature = MusicRules.CanonicalTupleHash(installation.ExecutionHash, policy.Signature,
                            song.SongId, row.SourceKey, level, MusicNodeSongCodec.MusicInfoToElement(row).GetRawText());
                        var cached = await cache.ReadAsync(scope, song.SongId, signature, CancellationToken.None);
                        if (cached is not null)
                        {
                            var cachedReceipt = new AudioFileInfoRecord("script", row.Platform, song.SongId, row.SourceKey,
                                fileScope, null, installation.InstallationId, installation.Name, level, level, "", false,
                                false, policy.Signature, fileSignature, ExpectedDuration(cached.Duration), 0L, true,
                                "script", null, null, null, null, null, null);
                            return new ResolvedMusic(new(cached.Url!), new Dictionary<string, string>(), candidate, scope,
                                signature, cachedReceipt, cached.ExpiresAt, FileScope: fileScope, FileSignature: fileSignature);
                        }
                        var reply = await scripts.ResolveOnlineAsync(installation.InstallationId, row.Platform, song,
                            level, row.SourceKey, policy.Signature);
                        if (reply.Duration is { } actual && song.Duration is { } expected && expected > 0 && Math.Abs(actual - expected) > 10)
                            throw new MusicOperationException("RECORDING_MISMATCH");
                        var receipt = new AudioFileInfoRecord("script", row.Platform, song.SongId, row.SourceKey,
                            fileScope, null, installation.InstallationId, installation.Name,
                            level, level, "", false, false, policy.Signature, fileSignature,
                            ExpectedDuration(reply.Duration), 0L, true, "script", null, null, null, null, null, null);
                        if (reply.Headers.Count == 0)
                            await cache.PutAsync(scope, song.SongId, signature,
                                new(signature, 0, 0, 0, true, "script", row.Platform, row.SourceKey, scope, null,
                                    level, "", false, false, policy.Signature, reply.QualityCacheSignature,
                                    reply.Uri.AbsoluteUri, reply.ExpiresAt, reply.Duration, null, null, "script", level, null),
                                CancellationToken.None);
                        return new(reply.Uri, reply.Headers, candidate, scope, signature, receipt, reply.ExpiresAt,
                            FileScope: fileScope, FileSignature: fileSignature);
                    });
                    var history = await cache.ReadHistoryAsync("script:" + installation.InstallationId, song.SongId,
                        policy.Signature, level, CancellationToken.None);
                    if (history?.SourceKey == row.SourceKey) items.Insert(0, candidate);
                    else items.Add(candidate);
                }
            }
            candidates.Add(items.DistinctBy(item => item.Key).ToArray());
        }
        return new(song, policy, candidates.ToArray(), explore ? null : async () =>
            await CreateAsync(song, quality, explore: true));
    }
}
