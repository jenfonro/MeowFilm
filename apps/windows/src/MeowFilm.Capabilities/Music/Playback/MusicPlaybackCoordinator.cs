using System.Collections.ObjectModel;
using System.Collections.Concurrent;
using System.Globalization;
using MeowFilm.Audio;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Capabilities.Library;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using MeowFilm.Platform.Files;
using MeowFilm.Threading;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

/// <summary>Owns the active queue occurrence and native transport. Sampling never runs on the UI dispatcher.</summary>
public sealed partial class MusicPlaybackCoordinator : MusicStateObject, IAsyncDisposable
{
    private readonly NativeAudioPlayback audio;
    private readonly MusicSongService songs;
    private readonly MusicQueueService queue;
    private readonly MusicHistoryService history;
    private readonly MusicNativeCatalogOwner catalog;
    private readonly MusicCollectionService collections;
    private readonly MusicPreferencesService preferences;
    private readonly MusicExclusionService exclusions;
    private readonly MusicSourceResolver resolver;
    private readonly PlaybackCache.MusicAudioFileCache files;
    private readonly GrantedMediaFiles localFiles;
    private readonly OwnerDispatcher dispatcher;
    private readonly MusicPlayerAppearance appearance;
    private readonly MusicPlaybackRecovery recovery;
    private readonly MusicPreloadCacheObserver preload;
    private readonly MusicChorusClient chorus;
    private readonly CancellationTokenSource lifetime = new();
    private readonly ConcurrentDictionary<Task, byte> work = new();
    private readonly ConcurrentDictionary<MusicSourceSession, Task> retired = new();
    private readonly ConcurrentDictionary<Task<MusicSourceSession>, byte> resolutions = new();
    private readonly HashSet<MusicSourceSession> replacements = [];
    private readonly Task sampling;
    private readonly SemaphoreSlim playQueueGate = new(1, 1);
    private volatile bool desiredPlaying;
    private SongRow? current;
    private MusicSourceSession? source;
    private sealed record SourceCreation(SongRow Song, string? Quality, Task<MusicSourceSession> Task);
    private SourceCreation? sourceCreation;
    private MusicAppearanceRecord? appearanceSettings;
    private Brush? coverPalette;
    private ResolvedMusic? media;
    private MusicQueueStateRecord? state;
    private bool closed, favorite, loadingSources, sourceChoicesOpen, sourcesExhausted;
    private CancellationTokenSource browseCancellation = new();
    private Task? qualitySwitch;
    private string? cachedFileName;
    private PlaybackCache.MusicAudioFileCache.PreparedFile? cachedPrepared;
    private PlaybackCache.MusicAudioFileCache.PreparedFile? observedPrepared;
    private int cacheProgressQueued;
    private bool visible;
    private bool auxiliaryVisible;
    private double? chorusStart;
    private int mode = 1;
    private volatile bool highFrequencyLyricsSampling;
    private string? recordedEntry;
    private string? restoredQualityLabel;
    private PlayAttemptToken? activePlay;
    private CancellationTokenSource? matchingCurrentCancellation;
    private sealed class PlayAttemptToken(CancellationTokenSource cancellation)
    {
        internal CancellationTokenSource Cancellation { get; } = cancellation;
        internal CancellationToken Token => Cancellation.Token;
        internal string? EntryId { get; set; }
    }
    private bool IsCurrentPlayAttempt(PlayAttemptToken token) => ReferenceEquals(activePlay, token) && !token.Cancellation.IsCancellationRequested && !closed;
    private double CurrentCacheFraction => !OwnsCurrent || current is null ? 0 : !current.IsOnline || cachedFileName is not null ? 1.0 : (observedPrepared ?? source?.PreparedFile)?.BufferedFraction ?? 0;

    private void ReleaseCachedPrepared() => Interlocked.Exchange(ref cachedPrepared, null)?.Dispose();

    private void ObservePreparedFile(PlaybackCache.MusicAudioFileCache.PreparedFile? next)
    {
        if (ReferenceEquals(observedPrepared, next)) return;
        if (observedPrepared is { } old) old.ProgressChanged -= OnPreparedProgressChanged;
        observedPrepared = next;
        if (next is not null) next.ProgressChanged += OnPreparedProgressChanged;
    }

    private void OnPreparedProgressChanged()
    {
        if (closed || dispatcher.IsClosing) return;
        if (Interlocked.Exchange(ref cacheProgressQueued, 1) == 0)
            Track(dispatcher.EnqueueAsync(() => { Interlocked.Exchange(ref cacheProgressQueued, 0); if (!closed) Clock.UpdateCacheFraction(CurrentCacheFraction); }));
    }

    internal MusicPlaybackCoordinator(NativeAudioPlayback audio, MusicSongService songs, MusicQueueService queue,
        MusicHistoryService history, MusicCollectionService collections, MusicPreferencesService preferences,
        MusicExclusionService exclusions, MusicSourceResolver resolver, PlaybackCache.MusicAudioFileCache files,
        GrantedMediaFiles localFiles, ArtworkService artwork, OwnerDispatcher dispatcher, MusicChorusClient chorus, MusicNativeCatalogOwner catalog)
    {
        this.audio = audio; this.songs = songs; this.queue = queue; this.history = history; this.collections = collections;
        this.preferences = preferences; this.exclusions = exclusions; this.resolver = resolver; this.files = files;
        this.localFiles = localFiles; this.dispatcher = dispatcher; this.chorus = chorus; this.catalog = catalog;
        appearance = new(artwork); appearance.PaletteChanged += palette => RefreshPlayerAppearance(palette); recovery = new(); preload = new(queue, songs, resolver, files);
        preferences.AppearanceChanged += AppearanceChanged;
        collections.LocalCollectionsChanged += CollectionsChanged;
        songs.SongMetadataChanged += MetadataChanged;
        audio.StateChanged += AudioChanged; audio.Started += AudioStarted; audio.Ended += AudioEnded; audio.Failed += AudioFailed;
        queue.QueueChanged += QueueArtworkChanged;
        queue.QueueChanged += OnQueueChanged;
        sampling = Task.Run(SampleAsync);
    }
    public MusicPlaybackClock Clock { get; } = new();
    public event Action<Exception>? Failed;
    public event Action? CurrentChanged;
    /// <summary>Off-UI feedback receipt; composition binds this to MusicFeedbackService.Observe.</summary>
    public event Action<string, double, double, bool, double, int>? Sampled;
    public Func<Task>? RetireRecommendationContinue { get; set; }
    public event Action<MusicQueueEntryRecord, MusicSongRecord>? Selected;
    public event Action<string, double, double, double, int>? Started;
    public event Action<string>? Finished;
    public Func<Task>? OpenDetail { get; set; }
    public Func<Task>? OpenQueue { get; set; }
    public Func<string, Task<string?>>? TryConsumeTailRecommendation { get; set; }
    public Func<string, Task<string?>>? AdvanceRestrictedRecommendation { get; set; }
    public Func<string?, bool>? IsRecommendationContinueActive { get; set; }
    public Func<MediaShortcutAction, Task>? MediaShortcut { get; set; }
    public SongRow? CurrentSong => current;
    public string CurrentSongId => current?.Id ?? "";
    public string CurrentTitle => current?.Title ?? "未在播放";
    public string CurrentArtist => current?.Artist ?? "";
    public string CurrentAlbum => current?.Album ?? "";
    public string CurrentArtwork => current?.Cover ?? "";
    public string CurrentArtworkIdentity => CurrentSongId;
    public string CurrentTrackIdentity => current is null ? "" : current.EntryId + "\0" + current.Id;
    public string PlaybackPresentationKey => CurrentTrackIdentity;
    internal string? ActiveSourceKey => media?.Candidate.SourceKey;
    internal string? ActiveSourcePlatform => media?.Candidate.Platform;
    public string? CurrentOfficialPlatform => media?.Candidate.Provider == "official" ? media.Candidate.Platform : null;
    public string CurrentSource => media?.Candidate.ProviderName ?? (current is { IsOnline: false } ? "本地音乐" : "");
    public string CurrentSourceDescription => media is null ? CurrentSource
        : media.Candidate.Provider == "official" ? CurrentSource
        : MusicSourceRow.PlatformName(media.Candidate.Platform) + " · " + CurrentSource;
    public string CurrentQualityLabel => media is null ? "" : media.Receipt.QualityVerified == true && !string.IsNullOrEmpty(media.Receipt.ActualQuality)
        ? (MusicQualityPolicy.Category(media.Receipt.ActualQuality) == "spatial" ? MusicQualityLabels.Name(media.Receipt.ActualQuality) : MusicQualityLabels.Name(MusicQualityPolicy.Category(media.Receipt.ActualQuality)))
        : "音质未知";
    private static string LocalizedQualityLabel(string? quality)
    {
        if (string.IsNullOrEmpty(quality)) return "";
        string category = MusicQualityPolicy.Category(quality);
        return category.Length == 0 ? "音质未知" : MusicQualityLabels.Name(category == "spatial" ? quality : category);
    }
    public string CurrentSourceQuality => CurrentQualityLabel;
    public bool CurrentBadge => CurrentOfficialPlatform is null;
    public string CurrentSourceSymbol => QualitySymbolFor(media?.Receipt.ActualQuality, media?.Receipt.QualityVerified == true);
    private static string QualitySymbolFor(string? actualQuality, bool verified)
    {
        if (!verified || string.IsNullOrEmpty(actualQuality)) return "";
        return actualQuality switch
        {
            "dolby" => "DA", "sky" => "环", "vivid" => "AV", "dts_x" => "DTS", "sony360" => "360",
            "qq_atmos" or "viper_atmos" => "全",
            _ => MusicQualityPolicy.Category(actualQuality) switch
            { "standard" => "标", "high" => "HQ", "lossless" => "SQ", "hires" => "HR", "master" => "M", "enhanced" => "臻", "spatial" => "3D", _ => "" }
        };
    }
    public bool HasQualityButton => current is not null;
    public bool HasCurrentSourceSummary => current?.IsOnline == true && media is not null;
    public enum SourcesFooterState { Hidden, InitialLoading, LoadMore, NoMore }
    public SourcesFooterState SourceFooter => !sourceChoicesOpen ? SourcesFooterState.Hidden : loadingSources && SourceChoices.Count == 0 ? SourcesFooterState.InitialLoading : !sourcesExhausted ? SourcesFooterState.LoadMore : SourcesFooterState.NoMore;
    public bool ShowInitialSourcesLoading => SourceFooter == SourcesFooterState.InitialLoading;
    public bool ShowLoadMoreSources => SourceFooter == SourcesFooterState.LoadMore;
    public bool ShowNoMoreSources => SourceFooter == SourcesFooterState.NoMore;
    public bool IsMatchingSource => !closed && current is { IsOnline: true } && (IsOpening || sourceCreation is not null || qualitySwitch is not null || matchingCurrentCancellation is not null);
    public bool CanOpenQualityMenu => HasCurrent && current!.IsOnline && !closed;
    public async Task EnsureSourceSessionForMenuAsync()
    {
        if (source is { IsActive: true } && current is { IsOnline: true }) return;
        if (!CanOpenQualityMenu || current is not { } selected) return;
        await EnsureSourceSessionAsync(selected);
        Publish();
    }
    private async Task<MusicSourceSession?> EnsureSourceSessionAsync(SongRow selected, string? quality = null, CancellationToken token = default)
    {
        if (closed || !ReferenceEquals(current, selected)) return null;
        token.ThrowIfCancellationRequested();
        if (source is { IsActive: true }) return source;
        var creation = sourceCreation;
        if (creation is null || !ReferenceEquals(creation.Song, selected) || (quality is not null && creation.Quality != quality))
        {
            var task = resolver.CreateAsync(selected.Record, quality, token);
            creation = new(selected, quality, task);
            sourceCreation = creation;
            resolutions.TryAdd(task, 0);
            Publish();
        }
        try
        {
            MusicSourceSession session;
            try { session = await creation.Task; }
            finally { resolutions.TryRemove(creation.Task, out _); }
            if (ReferenceEquals(sourceCreation, creation) && ReferenceEquals(current, selected) && !closed && !token.IsCancellationRequested)
            {
                sourceCreation = null;
                source = session;
                session.Failed += Report;
                session.CandidateResolved += OnSourceCandidateResolved;
                return session;
            }
            if (ReferenceEquals(sourceCreation, creation)) sourceCreation = null;
            if (ReferenceEquals(source, session) && ReferenceEquals(current, selected) && session.IsActive) return session;
            Track(RetireSessionAsync(session));
            return null;
        }
        catch
        {
            if (ReferenceEquals(sourceCreation, creation)) sourceCreation = null;
            throw;
        }
        finally { Publish(); }
    }
    public string QualityButtonLabel => current is null ? "" : IsMatchingSource ? "匹配中"
        : media is not null ? CurrentQualityLabel
        : restoredQualityLabel is { Length: > 0 } ? restoredQualityLabel
        : current.IsOnline ? "暂无音源" : "本地";
    public bool HasCurrent => current is not null;
    public MusicQueueSourceRecord? CurrentQueueSource => state?.Source;
    public bool OwnsCurrent => current?.EntryId is { } id && audio.Identity == id;
    public bool IsPlaying => OwnsCurrent && audio.IsPlaying;
    public bool IsClockAdvancing => OwnsCurrent && audio.IsClockAdvancing;
    public bool IsBuffering => OwnsCurrent && audio.IsBuffering;
    public bool IsOpening => !closed && state?.CurrentId is { } id && activePlay?.EntryId == id;
    public bool IsPlaybackBusy => IsOpening || IsBuffering;
    public bool CanPlay => !closed && HasCurrent;
    public bool DesiredPlaying => desiredPlaying;
    public bool CanTogglePlayback => CanPlay;
    public bool CanStep => CanPlay;
    public bool CanSeek => !closed && OwnsCurrent && audio.HasMedia && audio.CanSeek;
    public bool CanChangePlaybackRate => CanSeek;
    public bool CanFavoriteCurrent => CanPlay;
    public bool CanAddCurrentToPlaylist => CanPlay;
    public bool IsCurrentFavorite => favorite;
    public string CurrentFavoriteLabel => favorite ? "取消收藏" : "收藏";
    public int Mode => mode;
    public string ModeText => mode switch { 2 => "随机播放", 3 => "单曲循环", _ => "列表循环" };
    public double PositionSeconds => OwnsCurrent ? audio.PositionSeconds : 0;
    public double DurationSeconds => OwnsCurrent ? audio.DurationSeconds : current?.Record.Duration ?? 0;
    public double PlaybackRate => audio.Rate;
    public double? AcceptedPlaybackRate => OwnsCurrent && audio.HasMedia ? audio.Rate : null;
    public string PlaybackRateText => PlaybackRate.ToString("0.0", CultureInfo.InvariantCulture) + "×";
    public int Volume { get => audio.Volume; set => audio.Volume = value; }
    public Brush PlayerBackground => appearance.Background;
    public Brush PlayerProgressBrush => appearance.Progress;
    public ArtworkService ArtworkLoader => appearance.Artwork;
    public bool HasChorus => chorusStart is not null;
    public double ChorusPositionSeconds => chorusStart ?? double.NaN;
    public ObservableCollection<MusicSourceChoice> SourceChoices { get; } = [];
    public bool HasSourceChoices => sourceChoicesOpen;
    public bool IsLoadingSources => loadingSources;
    public bool CanSwitchSource => source is { IsActive: true } && !closed;
    public bool CanExcludeCurrentRecording => CanSwitchSource && media is not null;
    public bool CanLoadMoreSources => CanSwitchSource && !loadingSources && !sourcesExhausted;

    public async Task InitializeAsync()
    {
        appearanceSettings = await preferences.GetAppearanceAsync();
        if (appearanceSettings?.ColorMode == "fixed") { appearance.AcceptPalette(MusicAppearancePalette.Brush(appearanceSettings.ColorPalette)); Publish(); }
        Volume = checked((int)(await preferences.GetDeviceSettingsAsync()).Volume);
        mode = await queue.GetPlaybackModeAsync();
        var initial = await queue.ReadQueueAsync();
        QueueArtworkChanged(initial);
        await ApplyQueueAsync(initial);
    }
    public async Task RefreshPreferencesAfterImportAsync()
    {
        appearanceSettings = await preferences.GetAppearanceAsync();
        if (appearanceSettings?.ColorMode == "fixed")
            appearance.AcceptPalette(MusicAppearancePalette.Brush(appearanceSettings.ColorPalette));
        else if (coverPalette is { } palette)
            appearance.AcceptPalette(palette);
        Volume = checked((int)(await preferences.GetDeviceSettingsAsync()).Volume);
        mode = await queue.GetPlaybackModeAsync();
        Publish();
    }
    public void SetVisible(bool value) { visible = value; if (value) Publish(); }
    internal void SetDesktopLyricsVisible(bool value) { auxiliaryVisible = value; if (value) Publish(); }
    internal void SetHighFrequencyLyricsSampling(bool enabled) => highFrequencyLyricsSampling = enabled;
    public Task PlayQueueAsync(MusicQueueStateRecord next) => PlayQueueCoreAsync(next);
    private async Task PlayQueueCoreAsync(MusicQueueStateRecord next)
    {
        if (closed || state is { } prior && next.Revision < prior.Revision) return;
        recovery.Dispose();
        sourceCreation = null;
        activePlay?.Cancellation.Cancel();
        matchingCurrentCancellation?.Cancel();
        matchingCurrentCancellation = null;
        var attempt = new PlayAttemptToken(CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token));
        attempt.EntryId = next.CurrentId;
        activePlay = attempt;
        desiredPlaying = next.CurrentId is not null;
        state = next;
        Publish();
        await playQueueGate.WaitAsync();
        var restrictedFailed = new HashSet<string>(StringComparer.Ordinal);
        string? attemptEntry = null;
        try
        {
            while (IsCurrentPlayAttempt(attempt))
            {
                attemptEntry = next.CurrentId;
                attempt.EntryId = attemptEntry;
                state = next; Publish();
                Exception? restricted = null;
                try
                {
                    if (await PlayAttemptAsync(next, attempt)) return;
                }
                catch (Exception error) when (IsRestrictedFailure(error) && !IsPlayQueueReplaced(attempt, next))
                {
                    restricted = error;
                    if (error is MusicNoCopyrightException) Report(error);
                }
                if (restricted is null) return;
                if (string.IsNullOrEmpty(attemptEntry)) throw restricted;
                restrictedFailed.Add(attemptEntry);
                var following = await SelectAfterRestrictedAsync(next, restrictedFailed, attempt);
                if (following is null)
                {
                    if (restricted is MusicNoCopyrightException) { desiredPlaying = false; Publish(); return; }
                    throw restricted;
                }
                next = following;
            }
        }
        catch (Exception) when (IsPlayQueueReplaced(attempt, next)) { }
        catch (Exception)
        {
            desiredPlaying = false;
            Publish();
            throw;
        }
        finally
        {
            if (ReferenceEquals(activePlay, attempt)) { activePlay = null; Publish(); }
            attempt.Cancellation.Dispose();
            playQueueGate.Release();
        }
    }
    private async Task<bool> PlayAttemptAsync(MusicQueueStateRecord next, PlayAttemptToken attempt)
    {
        var token = attempt.Token;
        preload.Retire();
        await audio.StopAsync();
        token.ThrowIfCancellationRequested();
        if (current?.EntryId != next.CurrentId || media is not null && !await IsCurrentMediaAuthorizedAsync(token))
        {
            token.ThrowIfCancellationRequested();
            RetireCurrentSource();
        }
        else { ObservePreparedFile(null); ReleaseCachedPrepared(); source?.ReleasePrepared(); media = null; cachedFileName = null; }
        if (state?.CurrentId != next.CurrentId || !IsCurrentPlayAttempt(attempt)) return true;
        await ApplyQueueAsync(next);
        if (state?.CurrentId != next.CurrentId || !IsCurrentPlayAttempt(attempt)) return true;
        var selected = current;
        if (selected is null) { Finished?.Invoke("ui"); return false; }
        recordedEntry = null; Finished?.Invoke("ui");
        var entry = next.Entries.Single(item => item.EntryId == selected.EntryId);
        Selected?.Invoke(entry, selected.Record);
        if (!selected.IsOnline)
        {
            var uri = await localFiles.ResolveAsync(selected.Record.LocalFileId!);
            token.ThrowIfCancellationRequested();
            if (ReferenceEquals(current, selected) && IsCurrentPlayAttempt(attempt))
                await audio.OpenAsync(selected.EntryId!, uri, selected.Title, token, shouldStartPaused: () => !desiredPlaying,
                    validateDuration: duration => ValidateDuration(selected.Record, duration));
            return false;
        }
        var policy = await preferences.GetQualityPolicyAsync(token);
        var cachedAudio = await files.TryOpenBestForSongAsync(selected.Id, policy.Settings,
            info => IsCachedMediaAuthorizedAsync(selected.Id, info, token), token);
        if (cachedAudio is not null)
        {
            if (!ReferenceEquals(current, selected) || !IsCurrentPlayAttempt(attempt))
            {
                await cachedAudio.Lease.DisposeAsync();
                cachedAudio.Prepared?.Dispose();
                return true;
            }
            string provider = cachedAudio.Info.Kind == "official" ? "official" : cachedAudio.Info.InstallationId!;
            string providerName = cachedAudio.Info.ProviderName ?? (provider == "official" ? MusicSourceRow.OfficialName(cachedAudio.Info.Platform!) : MusicPlatformInfo.DisplayName(cachedAudio.Info.Platform!));
            MusicAudioCandidate candidate = null!;
            candidate = new(provider, providerName, cachedAudio.Info.Platform!, cachedAudio.Info.SourceKey!,
                cachedAudio.Info.ActualQuality is { Length: > 0 } actual ? actual : cachedAudio.Info.Quality!,
                () => Task.FromResult(new ResolvedMusic(null, new Dictionary<string, string>(), candidate, cachedAudio.Scope,
                    cachedAudio.Signature, cachedAudio.Info, FileScope: cachedAudio.Scope, FileSignature: cachedAudio.Signature)), Cached: true);
            var cachedResolved = new ResolvedMusic(null, new Dictionary<string, string>(), candidate, cachedAudio.Scope,
                cachedAudio.Signature, cachedAudio.Info, FileScope: cachedAudio.Scope, FileSignature: cachedAudio.Signature);
            long? cachedLength = cachedAudio.Lease.Length is > 0 ? cachedAudio.Lease.Length : null;
            media = cachedResolved;
            cachedFileName = cachedAudio.FileName;
            ReleaseCachedPrepared();
            cachedPrepared = cachedAudio.Prepared;
            ObservePreparedFile(cachedAudio.Prepared);
            Publish();
            void ReleaseAttemptPrepared()
            {
                if (cachedAudio.Prepared is { } prepared &&
                    ReferenceEquals(Interlocked.CompareExchange(ref cachedPrepared, null, prepared), prepared))
                {
                    if (ReferenceEquals(observedPrepared, prepared)) ObservePreparedFile(null);
                    prepared.Dispose();
                }
            }
            bool opened = false;
            try
            {
                await audio.OpenReadAsync(selected.EntryId!, cachedAudio.Lease, selected.Title, token,
                    () => !desiredPlaying, duration => ValidateDuration(selected.Record, duration));
                opened = true;
            }
            catch (Exception error) when (IsInvalidFile(MusicErrors.ErrorCode(error)))
            {
                await cachedAudio.Lease.DisposeAsync();
                ReleaseAttemptPrepared();
                if (cachedAudio.FileName is { } fileName)
                    await files.EraseFailedAsync(cachedAudio.Scope, selected.Id, cachedAudio.Signature, fileName);
                if (!ReferenceEquals(current, selected) || IsPlayQueueReplaced(attempt, next)) return true;
                media = null;
                cachedFileName = null;
            }
            catch
            {
                await cachedAudio.Lease.DisposeAsync();
                ReleaseAttemptPrepared();
                if (ReferenceEquals(media, cachedResolved))
                {
                    media = null;
                    cachedFileName = null;
                }
                throw;
            }
            if (opened)
            {
                if (!ReferenceEquals(current, selected) || !IsCurrentPlayAttempt(attempt) || !ReferenceEquals(media, cachedResolved))
                {
                    ReleaseAttemptPrepared();
                    return true;
                }
                media = ApplyMeasuredQuality(cachedResolved, cachedLength, source);
                BackfillDuration(selected.Record);
                Publish();
                return false;
            }
        }
        var session = await EnsureSourceSessionAsync(selected, token: token);
        if (session is null || !ReferenceEquals(current, selected) || !IsCurrentPlayAttempt(attempt)) return true;
        while (true)
        {
            var resolved = await session.ResolveAsync(cancellationToken: token);
            if (!ReferenceEquals(source, session) || !session.IsActive || !ReferenceEquals(current, selected) || !IsCurrentPlayAttempt(attempt)) return true;
            try
            {
                if (!IsCurrentPlayAttempt(attempt)) return true;
                await OpenAsync(session, resolved, selected, token, () => IsCurrentPlayAttempt(attempt));
                break;
            }
            catch (Exception error) when (error is not OperationCanceledException &&
                MusicErrors.ErrorCode(error) is { } code && code is not
                    ("CANCELLED" or "AUTH_CHANGED" or "CLOSED" or "STORAGE_UNAVAILABLE" or "CORRUPT_STORAGE" or
                     "CORRUPT_QUEUE" or "CORRUPT_HISTORY" or "CORRUPT_LIBRARY" or
                     PlaybackError.AudioDeviceUnavailable or PlaybackError.NativeUnavailable or PlaybackError.Disposed or
                     PlaybackError.DispatcherUnavailable or PlaybackError.WrongThread))
            {
                if (!ReferenceEquals(source, session) || !IsCurrentPlayAttempt(attempt)) return true;
                media = null;
                cachedFileName = null; ObservePreparedFile(null);
                session.ReleasePrepared();
                session.Reject(resolved);
                if (!ReferenceEquals(source, session) || !session.IsActive || !ReferenceEquals(current, selected) || !IsCurrentPlayAttempt(attempt)) return true;
            }
        }
        return false;
    }
    private static bool IsRestrictedFailure(Exception error) => error is MusicNoCopyrightException ||
        MusicErrors.ErrorCode(error) is "TRIAL_ONLY" or "PLAYBACK_RESTRICTED";
    private async Task<MusicQueueStateRecord?> SelectAfterRestrictedAsync(MusicQueueStateRecord current, HashSet<string> failed, PlayAttemptToken attempt)
    {
        if (string.IsNullOrEmpty(current.CurrentId)) return null;
        var token = attempt.Token;
        string expectedCurrentId = current.CurrentId;
        string? recommendedTarget = null;
        bool hasPriorityCandidate = current.Priority.Length > 0 && !failed.Contains(current.Priority[0]);
        if (!hasPriorityCandidate && IsRecommendationContinueActive?.Invoke(current.Source?.Id) == true)
            recommendedTarget = await NextRecommendationEntryAsync(current, failed, token);
        if (!IsCurrentPlayAttempt(attempt)) return null;
        int playbackMode = mode;
        var selected = await queue.AdvanceQueueAsync(expectedCurrentId, latest =>
        {
            if (latest.Entries.Length == 0 || latest.Source?.Id != current.Source?.Id) return null;
            if (latest.Priority.Length > 0 && !failed.Contains(latest.Priority[0]) &&
                latest.Entries.Any(item => item.EntryId == latest.Priority[0]))
                return latest.Priority[0];
            if (recommendedTarget is not null && !failed.Contains(recommendedTarget) &&
                latest.Entries.Any(item => item.EntryId == recommendedTarget))
                return recommendedTarget;
            if (IsRecommendationContinueActive?.Invoke(latest.Source?.Id) == true)
            {
                int index = Array.FindIndex(latest.Entries, item => item.EntryId == latest.CurrentId);
                for (int i = Math.Max(0, index + 1); i < latest.Entries.Length; i++)
                {
                    var candidate = latest.Entries[i].EntryId;
                    if (!failed.Contains(candidate)) return candidate;
                }
                return null;
            }
            return NextStaticEntry(latest, failed, playbackMode);
        }, token);
        return IsCurrentPlayAttempt(attempt) ? selected : null;
    }
    private async Task<string?> NextRecommendationEntryAsync(MusicQueueStateRecord current, HashSet<string> failed, CancellationToken token)
    {
        int index = Array.FindIndex(current.Entries, item => item.EntryId == current.CurrentId);
        for (int i = Math.Max(0, index + 1); i < current.Entries.Length; i++)
        {
            var candidate = current.Entries[i].EntryId;
            if (!failed.Contains(candidate)) return candidate;
        }
        if (AdvanceRestrictedRecommendation is null || string.IsNullOrEmpty(current.CurrentId)) return null;
        var pending = AdvanceRestrictedRecommendation(current.CurrentId);
        string? added;
        try { added = await pending.WaitAsync(token); }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            Track(pending);
            throw;
        }
        token.ThrowIfCancellationRequested();
        return added is not null && !failed.Contains(added) ? added : null;
    }
    private static string? NextStaticEntry(MusicQueueStateRecord current, HashSet<string> failed, int playbackMode)
    {
        var entries = current.Entries;
        if (entries.Length == 0) return null;
        if (playbackMode == 2)
        {
            var candidates = entries.Where(item => !failed.Contains(item.EntryId)).ToArray();
            return candidates.Length == 0 ? null : candidates[Random.Shared.Next(candidates.Length)].EntryId;
        }
        int index = Array.FindIndex(entries, item => item.EntryId == current.CurrentId);
        for (int step = 1; step <= entries.Length; step++)
        {
            var candidate = entries[(index + step + entries.Length) % entries.Length].EntryId;
            if (!failed.Contains(candidate)) return candidate;
        }
        return null;
    }
    private bool IsPlayQueueReplaced(PlayAttemptToken attempt, MusicQueueStateRecord next) =>
        !IsCurrentPlayAttempt(attempt) || state?.CurrentId != next.CurrentId;
    internal async Task AdoptActiveQueueAsync(MusicQueueStateRecord next)
    {
        if (OwnsCurrent && current?.EntryId == next.CurrentId) { state = next; Publish(); return; }
        await PlayQueueAsync(next);
    }
    private async Task ApplyQueueAsync(MusicQueueStateRecord next)
    {
        if (activePlay is null || next.CurrentId != activePlay.EntryId)
        {
            matchingCurrentCancellation?.Cancel();
            matchingCurrentCancellation = null;
        }
        state = next;
        var entry = next.Entries.FirstOrDefault(item => item.EntryId == next.CurrentId);
        var record = entry is null ? null : await songs.ReadSongAsync(entry.SongId);
        if (state?.CurrentId != next.CurrentId) return;
        if (record is not null && current?.EntryId == entry!.EntryId && current.Record.ContentEquals(record)) { Publish(); return; }
        if (source is not null || sourceCreation is not null) RetireCurrentSource();
        media = null; cachedFileName = null; ObservePreparedFile(null); ReleaseCachedPrepared();
        current = record is null ? null : SongRow.FromRecord(record, entry!.EntryId);
        var selectedCurrent = current;
        var pointer = record is null ? null : await resolver.ReadLatestConfirmedPointerAsync(record.SongId);
        if (closed || !ReferenceEquals(current, selectedCurrent) || state?.CurrentId != next.CurrentId) return;
        string? pointerQuality = pointer?.QualityVerified == true ? pointer.ActualQuality : null;
        if (string.IsNullOrEmpty(pointerQuality) && selectedCurrent is { IsOnline: true } && record is not null)
        {
            var policy = await preferences.GetQualityPolicyAsync(lifetime.Token);
            if (closed || !ReferenceEquals(current, selectedCurrent) || state?.CurrentId != next.CurrentId) return;
            pointerQuality = await files.ReadLatestVerifiedQualityAsync(record.SongId, policy.Settings,
                info => IsCachedMediaAuthorizedAsync(record.SongId, info, lifetime.Token), lifetime.Token);
            if (closed || !ReferenceEquals(current, selectedCurrent) || state?.CurrentId != next.CurrentId) return;
        }
        restoredQualityLabel = string.IsNullOrEmpty(pointerQuality) ? null : LocalizedQualityLabel(pointerQuality);
        if (activePlay is null && selectedCurrent is { IsOnline: true } && string.IsNullOrEmpty(pointerQuality))
            Track(MatchCurrentWithoutPlayingAsync(selectedCurrent));
        chorusStart = null; favorite = false;
        CurrentChanged?.Invoke(); Publish();
        if (current is { } selected)
        {
            Track(appearance.LoadAsync(selected.Cover));
            var membership = await collections.GetCollectionMembershipAsync("favorites", selected.Record);
            if (ReferenceEquals(selected, current)) { favorite = membership.Present; Publish(); }
        }
    }
    private async Task MatchCurrentWithoutPlayingAsync(SongRow selected)
    {
        matchingCurrentCancellation?.Cancel();
        var cancellation = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        matchingCurrentCancellation = cancellation;
        Publish();
        MusicSourceSession? session = null;
        try
        {
            session = await EnsureSourceSessionAsync(selected, token: cancellation.Token);
            if (session is null) return;
            if (!ReferenceEquals(source, session) || !ReferenceEquals(current, selected) || closed ||
                !ReferenceEquals(matchingCurrentCancellation, cancellation)) return;
            try
            {
                var resolved = await session.ResolveAsync(cancellationToken: cancellation.Token);
                if (!ReferenceEquals(current, selected) || closed || !ReferenceEquals(matchingCurrentCancellation, cancellation)) return;
                string? quality = resolved.Receipt.QualityVerified == true && !string.IsNullOrEmpty(resolved.Receipt.ActualQuality)
                    ? resolved.Receipt.ActualQuality : null;
                restoredQualityLabel = string.IsNullOrEmpty(quality) ? null : LocalizedQualityLabel(quality);
            }
            catch (MusicOperationException)
            {
                if (ReferenceEquals(current, selected) && !closed && ReferenceEquals(matchingCurrentCancellation, cancellation))
                    restoredQualityLabel = null;
            }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        finally
        {
            if (ReferenceEquals(matchingCurrentCancellation, cancellation)) matchingCurrentCancellation = null;
            cancellation.Dispose();
            Publish();
        }
    }
    private ResolvedMusic ApplyMeasuredQuality(ResolvedMusic resolved, long? cachedLength, MusicSourceSession? session)
    {
        var activePrepared = observedPrepared ?? session?.PreparedFile;
        long? totalBytes = resolved.Receipt.Size is > 0 ? resolved.Receipt.Size
            : activePrepared?.TotalLength is > 0 ? activePrepared.TotalLength
            : cachedLength is > 0 ? cachedLength : null;
        double duration = audio.DurationSeconds > 0 ? audio.DurationSeconds : resolved.Receipt.Duration ?? 0;
        var measuredReceipt = MusicAudioQualityClassifier.ApplyMeasured(
            resolved.Receipt, audio.CurrentStreamInfo, totalBytes, duration, "decoded_stream");
        var measured = resolved with { Receipt = measuredReceipt };
        session?.Resolved.TryUpdate(measured.Candidate.Key, measured, resolved);
        return measured;
    }
    private static void ValidateDuration(MusicSongRecord song, double decoded)
    {
        if (song.Duration is > 0 && decoded > 0 && Math.Abs(decoded - song.Duration.Value) > 10)
        {
            DebugLog.Debug(DebugCategories.MusicPlayback, "source", "candidate.rejected",
                new { code = "RECORDING_MISMATCH", expected = song.Duration, decoded });
            throw new MusicOperationException("RECORDING_MISMATCH");
        }
    }
    private static void EnsureCandidateNotExpired(ResolvedMusic resolved)
    {
        if (!resolved.Candidate.Cached && resolved.ExpiresAt is > 0 &&
            resolved.ExpiresAt.Value <= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds())
        {
            DebugLog.Debug(DebugCategories.MusicPlayback, "source", "candidate.rejected", new { code = "EXPIRED_MEDIA_CANDIDATE" });
            throw new MusicOperationException("EXPIRED_MEDIA_CANDIDATE");
        }
    }
    private static bool IsInvalidFile(string? code) => code is PlaybackError.OpenFailed or PlaybackError.PlaybackFailed or
        PlaybackError.ReadFailed or PlaybackError.ReadTruncated or PlaybackError.ReadFormatUnsupported or "RECORDING_MISMATCH";

    private async Task OpenAsync(MusicSourceSession session, ResolvedMusic resolved, SongRow selected,
        CancellationToken token, Func<bool> isCurrent, bool handoff = false, bool replacement = false, bool useFile = true)
    {
        bool Current() => isCurrent() && !closed && session.IsActive && ReferenceEquals(current, selected) &&
            (replacement || ReferenceEquals(source, session));
        void Validate()
        {
            token.ThrowIfCancellationRequested();
            if (!Current()) throw new OperationCanceledException(token);
            if (session.IsExcluded(resolved.Candidate)) throw new MusicOperationException("PLAYBACK_UNAVAILABLE");
            resolved.Authority?.Invoke();
            EnsureCandidateNotExpired(resolved);
        }
        async Task CheckExclusionAsync()
        {
            Validate();
            if (await IsExcludedAsync(selected.Id, resolved.Candidate, token))
                throw new MusicOperationException("PLAYBACK_UNAVAILABLE");
            Validate();
        }
        await CheckExclusionAsync();
        var cached = useFile
            ? await files.OpenAsync(resolved.EffectiveFileScope, selected.Id, resolved.EffectiveFileSignature, token)
            : null;
        long? cachedLength = cached?.Length;
        INativeMediaReadLease? lease = cached;
        MusicAudioFileCache.PreparedFile? nextPrepared = null;
        bool committed = false;
        bool preparedDecoder = false;
        void Commit()
        {
            committed = true;
            var oldSource = source;
            if (replacement)
            {
                replacements.Remove(session);
                source = session;
                session.Failed += Report;
                session.CandidateResolved += OnSourceCandidateResolved;
                loadingSources = false;
                sourcesExhausted = !session.HasMoreTiers;
            }
            media = resolved;
            cachedFileName = cached?.FileName;
            ReleaseCachedPrepared();
            ObservePreparedFile(nextPrepared);
            session.AdoptPrepared(nextPrepared);
            if (replacement && oldSource is not null)
            {
                oldSource.Failed -= Report;
                oldSource.CandidateResolved -= OnSourceCandidateResolved;
                Track(RetireSessionAsync(oldSource));
            }
        }
        try
        {
            Validate();
            if (cached is null)
            {
                if (resolved.Uri is not { } uri) throw new PlaybackException(PlaybackError.ReadFailed);
                if (resolved.Receipt.Size is not > MusicAudioFileCache.Capacity && System.IO.Path.GetExtension(uri.AbsolutePath).ToLowerInvariant() is not (".m3u" or ".m3u8") &&
                    source?.PreparedFile?.Matches(resolved.EffectiveFileScope, selected.Id, resolved.EffectiveFileSignature) != true)
                {
                    nextPrepared = files.Prepare(resolved.EffectiveFileScope, selected.Id, resolved.EffectiveFileSignature,
                        new(true, uri.AbsoluteUri, resolved.Headers, resolved.ExpiresAt, resolved.Receipt),
                        () => session.IsActive && !closed, CancellationToken.None, speculative: false);
                    session.TrackStream(nextPrepared);
                    lease = await nextPrepared.OpenAsync(token);
                }
            }
            await CheckExclusionAsync();
            var input = lease;
            lease = null;
            if (handoff)
            {
                if (input is not null) await audio.PrepareReadHandoffAsync(input, token);
                else await audio.PrepareHandoffAsync(resolved.Uri!, resolved.Headers, token);
                preparedDecoder = true;
                Validate();
                ValidateDuration(selected.Record, audio.PreparedHandoffDurationSeconds);
                await audio.CommitHandoffAsync(Commit, token, swap => dispatcher.EnqueueAsync(async () =>
                {
                    await CheckExclusionAsync();
                    swap();
                }));
            }
            else
            {
                void Admit(double duration) { Validate(); ValidateDuration(selected.Record, duration); }
                media = resolved;
                cachedFileName = cached?.FileName;
                if (input is not null)
                    await audio.OpenReadAsync(selected.EntryId!, input, selected.Title, token, () => !desiredPlaying, Admit);
                else
                    await audio.OpenAsync(selected.EntryId!, resolved.Uri!, selected.Title, resolved.Headers, token, () => !desiredPlaying, Admit);
                if (!Current()) return;
                Commit();
            }
        }
        catch (Exception error) when (!committed && cached is not null && IsInvalidFile(MusicErrors.ErrorCode(error)))
        {
            await files.EraseFailedAsync(resolved.EffectiveFileScope, selected.Id, resolved.EffectiveFileSignature, cached.FileName);
            if (resolved.Uri is null || MusicErrors.ErrorCode(error) == "RECORDING_MISMATCH") throw;
            if (preparedDecoder) { await audio.DiscardHandoffAsync(token); preparedDecoder = false; }
            await OpenAsync(session, resolved, selected, token, isCurrent, handoff, replacement, useFile: false);
            return;
        }
        finally
        {
            if (!committed)
            {
                nextPrepared?.Dispose();
                if (lease is not null) await lease.DisposeAsync();
                if (preparedDecoder) await audio.DiscardHandoffAsync(token);
            }
        }
        if (!Current() || !ReferenceEquals(media, resolved)) return;
        var measured = ApplyMeasuredQuality(resolved, cachedLength, session);
        media = measured;
        BackfillDuration(selected.Record);
        if (handoff || recordedEntry == selected.EntryId)
            session.PreparedFile?.ConfirmPlayed(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        if (handoff || !IsOpening && recordedEntry == selected.EntryId)
        {
            if (session.PreparedFile is null)
                Track(files.TouchAsync(measured.EffectiveFileScope, selected.Id, measured.EffectiveFileSignature, CancellationToken.None));
            Track(resolver.ConfirmAsync(measured, session.Song));
        }
        if (sourceChoicesOpen) UpdateChoices();
        else Publish();
        Track(ReadChorusAsync(session, measured));
    }
    private void BackfillDuration(MusicSongRecord song)
    {
        double measured = audio.DurationSeconds;
        if (measured <= 0 || song.Duration is > 0) return;
        Track(songs.AdoptSongsAsync([song with { Duration = measured }], authoritative: false, durable: false));
    }
    private async Task ReadChorusAsync(MusicSourceSession session, ResolvedMusic resolved)
    {
        var song = await songs.ReadSongAsync(session.Song.SongId);
        var recording = song!.Sources.Single(item => item.SourceKey == resolved.Candidate.SourceKey);
        string id = recording.Platform == "kg" ? recording.Hash ?? "" : recording.SongMid ?? "";
        if (id.Length == 0 || recording.Platform is not ("wy" or "tx" or "kg") || recording.Duration is not > 0) return;
        var point = await chorus.ReadAsync(new(resolved.Scope, recording.Platform, id, recording.Duration.Value));
        if (ReferenceEquals(source, session) && media == resolved) { chorusStart = point?.Start; Publish(); }
    }
    public async Task RefreshQueueAsync(MusicQueueStateRecord value)
    {
        if (closed || state is { } saved && value.Revision < saved.Revision) return;
        if (value.CurrentId != current?.EntryId) await PlayQueueAsync(value);
        else { state = value; Publish(); }
    }
    public Task StopAsync()
    {
        if (dispatcher.HasThreadAccess) return StopCoreAsync();
        if (closed || dispatcher.IsClosing) return audio.StopAsync();
        return dispatcher.EnqueueAsync(StopCoreAsync);
    }
    private async Task StopCoreAsync()
    {
        desiredPlaying = false;
        activePlay?.Cancellation.Cancel();
        activePlay = null;
        matchingCurrentCancellation?.Cancel();
        matchingCurrentCancellation = null;
        bool retireUnsettled = (sourceCreation is not null || source is not null) && media is null;
        preload.Retire();
        recovery.Dispose();
        if (retireUnsettled) RetireCurrentSource();
        else { ObservePreparedFile(null); ReleaseCachedPrepared(); source?.ReleasePrepared(); }
        await audio.StopAsync();
        Finished?.Invoke("ui");
        Publish();
    }
    internal async Task RestoreQueueAsync(MusicQueueStateRecord restored)
    {
        RetireCurrentSource();
        await StopCoreAsync();
        await ApplyQueueAsync(restored);
    }
    public Task TogglePlaybackAsync() => TogglePlaybackCoreAsync();
    private Task TogglePlaybackCoreAsync()
    {
        if (!CanPlay) return Task.CompletedTask;
        bool shouldPause = OwnsCurrent && audio.HasMedia ? audio.IsPlaying : IsOpening && desiredPlaying;
        return shouldPause ? PausePlaybackAsync() : ResumePlaybackAsync();
    }
    private async Task<bool> IsCurrentMediaAuthorizedAsync(CancellationToken token)
    {
        if (media is not { } active || current is not { } selected) return current is { IsOnline: false };
        var candidate = active.Candidate;
        if (await IsExcludedAsync(selected.Id, candidate, token)) return false;
        if (source is not null && source.IsExcluded(candidate)) return false;
        if (candidate.Provider == MusicExclusionService.OfficialProvider)
        {
            try { active.Authority?.Invoke(); }
            catch (MusicOperationException error) when (error.Code == "AUTH_CHANGED") { return false; }
            if (!(await preferences.GetOfficialSourcesAsync(token)).Enabled.Contains(candidate.Platform)) return false;
            return active.Authority is not null ||
                await resolver.IsOfficialScopeAuthorizedAsync(candidate.Platform, active.EffectiveFileScope, token);
        }
        if (cachedFileName is not null || candidate.Cached) return true;
        return await resolver.ScriptEnabledAsync(candidate.Provider, token);
    }
    private async Task<bool> IsCachedMediaAuthorizedAsync(string songId, AudioFileInfoRecord info, CancellationToken token)
    {
        if (info.SongId != songId || info.Kind is not ("official" or "script") ||
            info.Platform is not { Length: > 0 } platform || info.SourceKey is not { Length: > 0 }) return false;
        string provider = info.Kind == "official" ? MusicExclusionService.OfficialProvider : info.InstallationId ?? "";
        if (provider.Length == 0 || await IsExcludedAsync(songId,
            new(provider, info.ProviderName ?? "", platform, info.SourceKey, info.Quality ?? "", () => throw new InvalidOperationException()), token)) return false;
        if (provider == MusicExclusionService.OfficialProvider)
        {
            if (info.Scope is not { Length: > 0 } scope) return false;
            return (await preferences.GetOfficialSourcesAsync(token)).Enabled.Contains(platform) &&
                await resolver.IsOfficialScopeAuthorizedAsync(platform, scope, token);
        }
        return true;
    }
    private async Task<bool> IsExcludedAsync(string songId, MusicAudioCandidate candidate, CancellationToken token) =>
        (await exclusions.ListSourceExclusionsAsync(songId, null, token)).Items.Any(item =>
            item.SourceKey is { } key ? key == candidate.SourceKey :
                item.Provider == MusicExclusionService.NormalizeProvider(candidate.Provider) && item.Platform == candidate.Platform);

    public async Task ResumePlaybackAsync()
    {
        if (!CanPlay) return;
        var selected = current;
        var active = media;
        desiredPlaying = true;
        Publish();
        if (OwnsCurrent && audio.HasMedia)
        {
            bool authorized;
            try { authorized = await IsCurrentMediaAuthorizedAsync(lifetime.Token); }
            catch
            {
                if (ReferenceEquals(media, active) && ReferenceEquals(current, selected)) { desiredPlaying = false; Publish(); }
                throw;
            }
            if (!desiredPlaying || closed || !ReferenceEquals(current, selected) || !ReferenceEquals(media, active) || !OwnsCurrent) return;
            if (authorized) { await audio.ResumeAsync(); return; }
            recovery.Dispose();
            await audio.StopAsync();
            if (closed || !ReferenceEquals(current, selected) || !ReferenceEquals(media, active)) return;
            RetireCurrentSource();
        }
        if (IsOpening || !desiredPlaying) return;
        var snapshot = await queue.ReadQueueAsync();
        if (!desiredPlaying || closed || IsOpening || !ReferenceEquals(selected, current)) return;
        if (snapshot.CurrentId is null && snapshot.Entries.Length > 0)
            snapshot = await queue.SelectQueueEntryAsync(snapshot.Entries[0].EntryId);
        if (desiredPlaying && !IsOpening && ReferenceEquals(selected, current) && snapshot.Entries.Length > 0)
            await PlayQueueAsync(snapshot);
    }
    public async Task PausePlaybackAsync()
    {
        desiredPlaying = false;
        Publish();
        if (OwnsCurrent && audio.HasMedia) await audio.PauseAsync();
    }
    public Task SeekAsync(double seconds) => audio.SeekAsync(seconds);
    public Task ChangePlaybackRateAsync(double rate) => current?.EntryId is { } id ? audio.SetRateAsync(id, rate) : Task.CompletedTask;
    public async Task StepAsync(bool next, string reason = "manual")
    {
        var activeAttempt = activePlay;
        if (state is not { CurrentId: { Length: > 0 } expectedCurrentId }) return;
        bool Current() => !closed && ReferenceEquals(activePlay, activeAttempt) && state?.CurrentId == expectedCurrentId;
        var snapshot = await queue.ReadQueueAsync(lifetime.Token);
        if (!Current() || snapshot.Entries.Length == 0 || snapshot.CurrentId != expectedCurrentId)
        {
            if (reason == "ended" && Current()) { desiredPlaying = false; Publish(); }
            return;
        }
        int index = Array.FindIndex(snapshot.Entries, item => item.EntryId == expectedCurrentId);
        bool continuingRecommendation = IsRecommendationContinueActive?.Invoke(snapshot.Source?.Id) == true;
        string? added = null;
        if (next && snapshot.Priority.Length == 0 && continuingRecommendation && index == snapshot.Entries.Length - 1 &&
            TryConsumeTailRecommendation is { } consume)
        {
            added = await consume(expectedCurrentId);
            if (!Current()) return;
        }
        int playbackMode = mode;
        var result = await queue.AdvanceQueueAsync(expectedCurrentId,
            latest => ComputeStepTarget(latest, next, reason, added, playbackMode), lifetime.Token);
        if (!Current()) return;
        if (result is not null)
        {
            await PlayQueueAsync(result);
            return;
        }
        if (reason == "ended")
        {
            desiredPlaying = false;
            Publish();
        }
    }
    private string? ComputeStepTarget(MusicQueueStateRecord latest, bool next, string reason, string? added, int playbackMode)
    {
        if (latest.Entries.Length == 0) return null;
        if (added is not null && latest.Entries.Any(item => item.EntryId == added))
            return added;
        if (next && latest.Priority.Length > 0 && latest.Entries.Any(item => item.EntryId == latest.Priority[0]))
            return latest.Priority[0];
        bool continuingRecommendation = IsRecommendationContinueActive?.Invoke(latest.Source?.Id) == true;
        if (!continuingRecommendation && playbackMode == 3 && reason == "ended" && latest.CurrentId is { } same)
            return same;
        int index = Array.FindIndex(latest.Entries, item => item.EntryId == latest.CurrentId);
        int targetIndex = !continuingRecommendation && playbackMode == 2 && latest.Entries.Length > 1
            ? Random.Shared.Next(latest.Entries.Length - 1)
            : index < 0 ? 0 : (index + (next ? 1 : -1) + latest.Entries.Length) % latest.Entries.Length;
        if (!continuingRecommendation && playbackMode == 2 && latest.Entries.Length > 1 && index >= 0 && targetIndex >= index)
            targetIndex++;
        return latest.Entries[targetIndex].EntryId;
    }
    public Task StepFromPresentationAsync(bool next, string key) => key == PlaybackPresentationKey ? StepAsync(next) : Task.CompletedTask;
    public async Task ChangeModeAsync(int value) { if (RetireRecommendationContinue is { } retire) await retire(); mode = await queue.SetPlaybackModeAsync(value); Publish(); }
    public async Task StepVolumeAsync(int delta) { Volume += delta; await SaveVolumeAsync(); }
    public async Task SaveVolumeAsync()
    {
        var settings = await preferences.GetDeviceSettingsAsync();
        await preferences.SaveDeviceSettingsAsync(settings.Revision, Volume);
    }
    public async Task ToggleCurrentFavoriteAsync()
    {
        if (current is not { } selected) return;
        var membership = await collections.GetCollectionMembershipAsync("favorites", selected.Record);
        if (membership.Present) await collections.RemoveSongFromCollectionAsync("favorites", membership.Revision, membership.SongId!);
        else await collections.AddSongsToCollectionAsync("favorites", membership.Revision, [selected.Record]);
        if (ReferenceEquals(current, selected)) { favorite = !membership.Present; Publish(); }
    }
    public async Task AddCurrentToPlaylistAsync(string id)
    {
        if (current is not { } selected) return;
        var detail = await collections.GetCollectionDetailAsync(id, 0, 1);
        await collections.AddSongsToCollectionAsync(id, detail.Collection.Revision, [selected.Record]);
    }
    public Task OpenPlayerDetailAsync() => OpenDetail?.Invoke() ?? Task.CompletedTask;
    public Task OpenPlayQueueAsync() => OpenQueue?.Invoke() ?? Task.CompletedTask;
    public Task ExecuteMediaShortcutAsync(MediaShortcutAction action) => MediaShortcut?.Invoke(action) ?? Task.CompletedTask;
    public void RefreshPlayerAppearance(Brush palette, bool animate = false)
    {
        coverPalette = palette;
        appearance.AcceptPalette(appearanceSettings?.ColorMode == "fixed" ? MusicAppearancePalette.Brush(appearanceSettings.ColorPalette) : palette);
        Publish();
    }
    private void AppearanceChanged(MusicAppearanceRecord value) => Track(dispatcher.EnqueueAsync(() =>
    {
        appearanceSettings = value;
        if (appearanceSettings?.ColorMode == "fixed") { appearance.AcceptPalette(MusicAppearancePalette.Brush(appearanceSettings.ColorPalette)); Publish(); }
        else if (coverPalette is { } palette) RefreshPlayerAppearance(palette);
    }));
    private void CollectionsChanged() => Track(dispatcher.EnqueueAsync(async () =>
    {
        if (current is not { } selected) return;
        var membership = await collections.GetCollectionMembershipAsync("favorites", selected.Record);
        if (ReferenceEquals(current, selected)) { favorite = membership.Present; Publish(); }
    }));
    private void MetadataChanged(IReadOnlySet<string> ids) => Track(dispatcher.EnqueueAsync(async () =>
    {
        if (current is not { } selected || !ids.Contains(selected.Id)) return;
        var record = await songs.ReadSongAsync(selected.Id);
        if (ReferenceEquals(current, selected) && record is not null)
        {
            string previous = selected.Cover;
            selected.ApplyRepository(record);
            if (previous != selected.Cover)
            {
                Track(appearance.LoadAsync(selected.Cover));
                if (neighbors.GetValueOrDefault(selected.Id) is { } old && old.Address != selected.Cover)
                {
                    old.Lease.Dispose();
                    neighbors[selected.Id] = null;
                    Track(WarmAsync(selected.Id));
                }
            }
            Publish();
        }
    }));
    public IReadOnlyList<MusicQualityChoice> QualityChoices() => source is null ? [] : MusicQualityPolicy.Categories
        .Where(category => category != "spatial" && MusicQualityPolicy.Exact(category, source.Policy.Settings) is not null)
        .Select(category => new MusicQualityChoice(category, MusicQualityLabels.Name(category),
            media?.Receipt.QualityVerified == true && !string.IsNullOrEmpty(media.Receipt.ActualQuality) &&
            MusicQualityPolicy.Category(media.Receipt.ActualQuality) == category)).ToArray();
    public IReadOnlyList<MusicQualityChoice> SpatialChoices() => source is null ? [] : source.Policy.Settings.SpatialEnabled
        .Select(level => new MusicQualityChoice(level, MusicQualityLabels.Name(level),
            media?.Receipt.QualityVerified == true && media.Receipt.ActualQuality == level)).ToArray();
    public async Task SwitchQualityAsync(string quality)
    {
        if (current is not { } selected) return;
        var operation = SwitchQualityCoreAsync(selected, quality);
        qualitySwitch = operation;
        Publish();
        try { await operation; }
        finally { if (ReferenceEquals(qualitySwitch, operation)) { qualitySwitch = null; Publish(); } }
    }
    private async Task SwitchQualityCoreAsync(SongRow selected, string quality)
    {
        if (OwnsCurrent && audio.HasMedia)
        {
            await recovery.HandoffAsync(false, async (token, handoffCurrent) =>
            {
                MusicSourceSession? nextSession = null;
                try
                {
                    nextSession = await CreateReplacementSourceSessionAsync(selected, quality, token);
                    await RecoverAsync(nextSession, selected, false, null, token, handoffCurrent, isReplacementSession: true);
                }
                catch (OperationCanceledException) when (!handoffCurrent() || closed) { }
                finally
                {
                    if (nextSession is not null)
                    {
                        replacements.Remove(nextSession);
                        if (!ReferenceEquals(source, nextSession)) Track(RetireSessionAsync(nextSession));
                    }
                }
            });
            return;
        }
        RetireCurrentSource();
        var session = await EnsureSourceSessionAsync(selected, quality);
        if (session is null || !ReferenceEquals(current, selected)) return;
        await RecoverAsync(session, automatic: false);
    }
    private async Task<MusicSourceSession> CreateReplacementSourceSessionAsync(SongRow selected, string quality, CancellationToken token)
    {
        var task = resolver.CreateAsync(selected.Record, quality, token);
        resolutions.TryAdd(task, 0);
        try
        {
            var next = await task;
            if (!token.IsCancellationRequested) replacements.Add(next);
            return next;
        }
        finally { resolutions.TryRemove(task, out _); }
    }
    private Task RecoverAsync(MusicSourceSession session, bool automatic, ResolvedMusic? choice = null)
    {
        if (current is not { } selected) return Task.CompletedTask;
        return recovery.HandoffAsync(automatic, (token, handoffCurrent) =>
            RecoverAsync(session, selected, automatic, choice, token, handoffCurrent, isReplacementSession: false));
    }
    private async Task RecoverAsync(MusicSourceSession session, SongRow selected, bool automatic, ResolvedMusic? choice,
        CancellationToken token, Func<bool> handoffCurrent, bool isReplacementSession)
    {
        bool Current() => handoffCurrent() && ReferenceEquals(current, selected) && session.IsActive && !closed &&
            (isReplacementSession || ReferenceEquals(source, session));
        while (Current())
        {
            ResolvedMusic? attempted = null;
            bool handoff = automatic || isReplacementSession || OwnsCurrent && audio.HasMedia;
            try
            {
                attempted = choice ?? await session.ResolveAsync(cancellationToken: token);
                if (!Current()) return;
                await OpenAsync(session, attempted, selected, token, Current, handoff, isReplacementSession);
                return;
            }
            catch (OperationCanceledException) when (!Current()) { return; }
            catch (Exception error) when (Current() && attempted is not null &&
                MusicErrors.ErrorCode(error) is { } code && code is not
                    ("CANCELLED" or "AUTH_CHANGED" or "CLOSED" or "STORAGE_UNAVAILABLE" or "CORRUPT_STORAGE" or
                     "CORRUPT_QUEUE" or "CORRUPT_HISTORY" or "CORRUPT_LIBRARY" or PlaybackError.AudioDeviceUnavailable or
                     PlaybackError.NativeUnavailable or PlaybackError.Disposed or PlaybackError.ReleaseFailed or
                     PlaybackError.DispatcherUnavailable or PlaybackError.WrongThread))
            {
                if (handoff && ReferenceEquals(media, attempted)) throw;
                if (!handoff) { media = null; cachedFileName = null; Publish(); }
                session.Reject(attempted);
                if (choice is not null) { if (sourceChoicesOpen) UpdateChoices(); throw; }
            }
        }
    }
    public void OpenSourceChoices()
    {
        if (source is { } active && current?.Record.SongId == active.Song.SongId)
            sourcesExhausted = !active.HasMoreTiers;
        sourceChoicesOpen = true; UpdateChoices();
    }
    public void CloseSourceChoices()
    {
        sourceChoicesOpen = false;
        browseCancellation.Cancel();
        browseCancellation.Dispose();
        browseCancellation = new();
        SourceChoices.Clear();
        Publish();
    }
    private void OnSourceCandidateResolved()
    {
        if (closed || dispatcher.IsClosing) return;
        dispatcher.Queue.TryEnqueue(() =>
        {
            if (!closed && sourceChoicesOpen) UpdateChoices();
        });
    }
    private void UpdateChoices()
    {
        if (!sourceChoicesOpen || source is null) return;
        var merged = new Dictionary<string, ResolvedMusic>(StringComparer.Ordinal);
        void AddCandidate(ResolvedMusic item)
        {
            string key = ChoiceDedupeKey(item);
            if (!merged.TryGetValue(key, out var existing) || PreferChoice(item, existing))
                merged[key] = item;
        }
        foreach (var item in source.Resolved.Values) AddCandidate(item);
        if (media is { } activeMedia) merged[ChoiceDedupeKey(activeMedia)] = activeMedia;

        static int CategoryRank(ResolvedMusic item)
        {
            string level = item.Receipt.QualityVerified == true && !string.IsNullOrEmpty(item.Receipt.ActualQuality)
                ? item.Receipt.ActualQuality : item.Candidate.Quality;
            int idx = Array.IndexOf(MusicQualityPolicy.Categories, MusicQualityPolicy.Category(level));
            return idx >= 0 ? idx : MusicQualityPolicy.Categories.Length;
        }

        var sources = current?.Record.Sources;
        MusicSourceChoice BuildChoice(ResolvedMusic item)
        {
            bool isCurrent = media is not null && item.Candidate.Key == media.Candidate.Key;
            bool verified = item.Receipt.QualityVerified == true && !string.IsNullOrEmpty(item.Receipt.ActualQuality);
            string effectiveLevel = verified ? item.Receipt.ActualQuality! : item.Candidate.Quality;
            string category = MusicQualityPolicy.Category(effectiveLevel);
            string qualityText = verified
                ? (category == "spatial" ? MusicQualityLabels.Name(effectiveLevel) : MusicQualityLabels.Name(category))
                : "音质未知";
            string qualitySymbol = QualitySymbolFor(item.Receipt.ActualQuality, verified);
            bool isOfficial = item.Candidate.Provider == "official";
            string platformName = MusicSourceRow.PlatformName(item.Candidate.Platform);
            string providerName = ProviderNameFor(item.Candidate);
            string detail = isOfficial
                ? providerName
                : (string.IsNullOrEmpty(platformName) ? providerName : $"{platformName} · {providerName}");
            bool canExclude = sources is { Length: > 0 } && (sources.Length > 1 || sources[0].SourceKey != item.Candidate.SourceKey);
            return new MusicSourceChoice(
                item.Candidate.Key,
                providerName,
                platformName,
                qualityText,
                isCurrent ? "当前" : "",
                isCurrent,
                true,
                QualitySymbol: qualitySymbol,
                Recording: item.Candidate.SourceKey,
                Level: item.Candidate.Quality,
                PlatformId: item.Candidate.Platform,
                ProviderId: item.Candidate.Provider,
                CanExclude: canExclude,
                Title: qualityText,
                Detail: detail);
        }

        var choices = merged.Values
            .OrderBy(CategoryRank)
            .ThenByDescending(item => media is not null && item.Candidate.Key == media.Candidate.Key)
            .ThenByDescending(item => item.Receipt.QualityVerified == true)
            .ThenByDescending(item => item.Candidate.Provider == "official" || item.Candidate.Cached)
            .ThenBy(item => item.Candidate.Platform, StringComparer.Ordinal)
            .ThenBy(item => item.Candidate.Key, StringComparer.Ordinal)
            .Select(BuildChoice)
            .ToArray();
        MusicContentController.Reconcile(SourceChoices, choices, item => item.Key);
        Publish();
    }
    /// <summary>Real source identity: measured quality when verified, otherwise the requested level.</summary>
    private static string ChoiceDedupeKey(ResolvedMusic item)
    {
        bool verified = item.Receipt.QualityVerified == true && !string.IsNullOrEmpty(item.Receipt.ActualQuality);
        string level = verified ? item.Receipt.ActualQuality! : item.Candidate.Quality;
        return MusicRules.CanonicalArray(item.Candidate.Provider, item.Candidate.Platform, item.Candidate.SourceKey, level);
    }
    private bool PreferChoice(ResolvedMusic candidate, ResolvedMusic existing)
    {
        bool candidateCurrent = media is not null && candidate.Candidate.Key == media.Candidate.Key;
        bool existingCurrent = media is not null && existing.Candidate.Key == media.Candidate.Key;
        if (candidateCurrent != existingCurrent) return candidateCurrent;
        if (candidate.Candidate.Cached != existing.Candidate.Cached) return candidate.Candidate.Cached;
        bool candidateVerified = candidate.Receipt.QualityVerified == true && !string.IsNullOrEmpty(candidate.Receipt.ActualQuality);
        bool existingVerified = existing.Receipt.QualityVerified == true && !string.IsNullOrEmpty(existing.Receipt.ActualQuality);
        return candidateVerified && !existingVerified;
    }
    private static string ProviderNameFor(MusicAudioCandidate candidate)
    {
        if (!string.IsNullOrEmpty(candidate.ProviderName)) return candidate.ProviderName;
        return candidate.Provider == "official"
            ? MusicSourceRow.OfficialName(candidate.Platform)
            : MusicPlatformInfo.DisplayName(candidate.Platform);
    }
    public async Task LoadMoreSourcesAsync()
    {
        if (!sourceChoicesOpen || source is not { } active || loadingSources || sourcesExhausted) return;
        loadingSources = true; Publish();
        try
        {
            var existing = new HashSet<string>(StringComparer.Ordinal);
            foreach (var item in active.Resolved.Values) existing.Add(ChoiceDedupeKey(item));
            if (media is { } activeMedia) existing.Add(ChoiceDedupeKey(activeMedia));
            await active.ExploreNextTierAsync(item => !existing.Contains(ChoiceDedupeKey(item)), browseCancellation.Token);
            if (ReferenceEquals(source, active))
            {
                sourcesExhausted = !active.HasMoreTiers;
                if (sourceChoicesOpen) UpdateChoices();
            }
        }
        finally
        {
            if (ReferenceEquals(source, active)) { loadingSources = false; Publish(); }
        }
    }
    public async Task ExcludeSourceChoiceRecordingAsync(MusicSourceChoice choice)
    {
        if (current is not { } selected || string.IsNullOrEmpty(choice.Recording)) return;
        if (selected.Record.Sources.Length <= 1 && selected.Record.Sources.FirstOrDefault()?.SourceKey == choice.Recording) return;
        await ExcludeAsync(selected, choice.ProviderId, choice.PlatformId, choice.Provider, choice.Recording);
    }
    public async Task SelectSourceChoiceAsync(MusicSourceChoice choice)
    {
        if (current is not { } selected || source is not { } previous) return;
        if (media is not null && choice.Key == media.Candidate.Key) return;
        if (!previous.Resolved.TryGetValue(choice.Key, out var resolved)) return;
        await RecoverAsync(previous, automatic: false, resolved);
        if (ReferenceEquals(source, previous) && ReferenceEquals(current, selected)) Publish();
    }
    public Task ReportWrongSourceAsync() => ReportWrongAsync(recording: false);
    public Task ReportWrongRecordingAsync() => ReportWrongAsync(recording: true);
    private async Task ReportWrongAsync(bool recording)
    {
        if (media is not { Candidate: var candidate } || current is not { } selected) return;
        if (source is null) await EnsureSourceSessionAsync(selected);
        if (current is not { } active || !ReferenceEquals(active, selected) || source is not { } session) return;
        if (!session.Resolved.ContainsKey(candidate.Key)) session.Resolved[candidate.Key] = media!;
        await ExcludeAsync(selected, candidate.Provider, candidate.Platform, candidate.ProviderName,
            recording ? candidate.SourceKey : null);
    }
    private async Task ExcludeAsync(SongRow selected, string provider, string platform, string name, string? recording)
    {
        if (source is not { } active) return;
        var rejected = media;
        bool stop = rejected is not null && (recording is null || rejected.Candidate.SourceKey == recording);
        var attempt = activePlay;
        bool Current() => !closed && ReferenceEquals(current, selected) && ReferenceEquals(source, active) && active.IsActive &&
            ReferenceEquals(attempt, activePlay);
        if (stop)
        {
            recovery.Dispose();
            await audio.StopAsync();
            if (Current() && ReferenceEquals(media, rejected))
            {
                media = null;
                cachedFileName = null;
                ObservePreparedFile(null);
                ReleaseCachedPrepared();
                active.ReleasePrepared();
                Publish();
            }
        }
        try
        {
            if (recording is null)
                await exclusions.AddSourceExclusionAsync(selected.Id, provider, platform, name, selected.Title, selected.Artist);
            else
                await exclusions.AddRecordingExclusionAsync(selected.Id, provider, recording, platform, name, selected.Title, selected.Artist);
        }
        catch
        {
            if (stop && Current() && media is null) { desiredPlaying = false; Publish(); }
            throw;
        }
        if (!Current()) return;
        if (recording is null) active.RemoveByProviderAndPlatform(provider, platform);
        else active.RemoveBySourceKey(recording);
        if (sourceChoicesOpen) UpdateChoices();
        if (stop && media is null && !IsOpening)
        {
            try { await RecoverAsync(active, automatic: false); }
            catch
            {
                if (Current() && !audio.HasMedia) { desiredPlaying = false; Publish(); }
                throw;
            }
        }
    }
    /// <summary>Source mutation boundary: revoke next-track preload and drain active probes without interrupting current audio.</summary>
    public async Task RevokeSourceAsync(string provider)
    {
        await DrainSourceWorkAsync(session => session.RemoveByProvider(provider), session => session.DrainProviderAsync(provider));
    }
    /// <summary>Account reset boundary: retire next-track preload without interrupting current audio.</summary>
    public async Task InvalidatePlatformAsync(string provider)
    {
        await DrainSourceWorkAsync(session => session.RemoveByPlatform(provider), session => session.DrainPlatformAsync(provider));
    }
    private async Task DrainSourceWorkAsync(Action<MusicSourceSession> exclude, Func<MusicSourceSession, Task> drain)
    {
        var failures = new List<Exception>();
        preload.Retire();
        var active = source is { IsActive: true } currentSource ? currentSource : null;
        if (active is not null) exclude(active);
        var replacing = replacements.ToArray();
        foreach (var next in replacing) exclude(next);
        var retiredSessions = retired.ToArray();
        foreach (var retiredSession in retiredSessions) exclude(retiredSession.Key);
        var pendingResolutions = resolutions.Keys.ToArray();
        var pending = new List<Task> { preload.DrainAsync() };
        if (active is not null) pending.Add(drain(active));
        pending.AddRange(replacing.Select(drain));
        pending.AddRange(retiredSessions.Select(async item =>
        {
            await drain(item.Key);
            await item.Value;
        }));
        pending.AddRange(pendingResolutions.Select(async task =>
        {
            var session = await task;
            bool belongsToCurrent = ReferenceEquals(source, session) || replacements.Contains(session) ||
                sourceCreation is { } creation && ReferenceEquals(creation.Task, task) && ReferenceEquals(current, creation.Song);
            if (belongsToCurrent)
            {
                exclude(session);
                await drain(session);
            }
            else await RetireSessionAsync(session);
        }));
        foreach (var task in pending)
        {
            try { await task; }
            catch (Exception error) { failures.Add(error); }
        }
        if (active is not null && ReferenceEquals(source, active) && active.IsActive)
        {
            sourcesExhausted = !active.HasMoreTiers;
            if (sourceChoicesOpen) UpdateChoices();
            else Publish();
        }
        if (failures.Count == 1) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failures[0]).Throw();
        if (failures.Count > 1) throw new AggregateException(failures);
    }
    private sealed record Neighbor(IArtworkLease Lease, string Address, byte[]? Encoding);
    private readonly Dictionary<string, Neighbor?> neighbors = [];
    public byte[]? SystemArtwork => OwnsCurrent && neighbors.GetValueOrDefault(CurrentSongId) is { } item &&
        item.Address == CurrentArtwork ? item.Encoding : null;
    private void OnQueueChanged(MusicQueueStateRecord saved) => Track(dispatcher.EnqueueAsync(() =>
    {
        if (closed) return;
        if (saved.CurrentId == current?.EntryId && (state is null || saved.Revision > state.Revision))
        {
            state = saved;
            Publish();
        }
    }));
    private void QueueArtworkChanged(MusicQueueStateRecord value) => Track(dispatcher.EnqueueAsync(async () =>
    {
        if (closed) return;
        int index = Array.FindIndex(value.Entries, entry => entry.EntryId == value.CurrentId);
        var wanted = new HashSet<string>();
        if (index >= 0)
        {
            foreach (var offset in new[] { -1, 0, 1 })
                wanted.Add(value.Entries[(index + offset + value.Entries.Length) % value.Entries.Length].SongId);
            if (value.Priority.FirstOrDefault() is { } priority &&
                value.Entries.FirstOrDefault(entry => entry.EntryId == priority) is { } next) wanted.Add(next.SongId);
        }
        foreach (var key in neighbors.Keys.Except(wanted).ToArray())
        {
            neighbors[key]?.Lease.Dispose();
            neighbors.Remove(key);
        }
        await Task.WhenAll(wanted.Where(id => neighbors.TryAdd(id, null)).Select(WarmAsync));
    }));

    private async Task WarmAsync(string id)
    {
        try
        {
            var song = await songs.ReadSongAsync(id);
            if (closed || !neighbors.ContainsKey(id) || song is null) return;
            if (song.CoverUrl.Length == 0 && song.Sources.Length > 0)
            {
                var policy = await preferences.GetMetadataPolicyAsync();
                var source = policy.Platforms.Where(policy.Enabled.Contains)
                    .Select(platform => song.Sources.FirstOrDefault(item => item.Platform == platform)).FirstOrDefault(item => item is not null);
                if (source is null || closed || !neighbors.ContainsKey(id)) return;
                await catalog.SongAsync(source.Platform, NativeMusicSong.InfoId(source));
                song = await songs.ReadSongAsync(id);
            }
            if (closed || !neighbors.ContainsKey(id) || song is null || song.CoverUrl.Length == 0) return;
            var lease = await appearance.Artwork.AcquireAsync(song.CoverUrl);
            if (closed || !neighbors.TryGetValue(id, out var prior) || prior is not null) lease.Dispose();
            else
            {
                neighbors[id] = new(lease, song.CoverUrl, null);
                var bytes = await appearance.Artwork.ReadCachedEncodingAsync(lease);
                if (neighbors.GetValueOrDefault(id)?.Lease == lease)
                {
                    neighbors[id] = new(lease, song.CoverUrl, bytes);
                    if (CurrentSongId == id) RaisePropertyChanged(nameof(SystemArtwork));
                }
            }
        }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.MusicPlayback, "artwork", "preload.failed", error: error);
        }
    }

    private readonly SemaphoreSlim clockStarted = new(0, 1);
    private async Task SampleAsync()
    {
        int feedbackTicks = 0;
        string? lastEntry = null;
        double lastPosition = double.NaN;
        try
        {
            while (true)
            {
                if (!IsClockAdvancing)
                {
                    await clockStarted.WaitAsync(lifetime.Token);
                    continue;
                }
                bool highFrequency = highFrequencyLyricsSampling;
                var period = TimeSpan.FromMilliseconds(highFrequency ? 25 : 50);
                await Task.Delay(period, lifetime.Token);
                if (!IsClockAdvancing) continue;
                if (current?.EntryId is not { } entry || !OwnsCurrent)
                { lastEntry = null; lastPosition = double.NaN; feedbackTicks = 0; continue; }
                double position = audio.PositionSeconds;
                if (++feedbackTicks >= (highFrequency ? 8 : 4))
                {
                    feedbackTicks = 0;
                    Sampled?.Invoke(entry, position, audio.DurationSeconds, audio.IsClockAdvancing, audio.Rate, mode);
                    preload.Observe(entry, position, audio.DurationSeconds);
                }
                if ((visible || auxiliaryVisible) && (entry != lastEntry || !double.IsFinite(lastPosition) || Math.Abs(position - lastPosition) >= 0.01))
                { lastEntry = entry; lastPosition = position; await dispatcher.EnqueueAsync(PublishClock); }
            }
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
    }
    private void AudioChanged(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(Publish));
    private void AudioStarted(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(async () =>
    {
        if (!OwnsCurrent || current?.EntryId is not { } entry || recordedEntry == entry) return;
        recordedEntry = entry;
        if (current is { } startedSong && audio.DurationSeconds > 0) BackfillDuration(startedSong.Record);
        (observedPrepared ?? source?.PreparedFile)?.ConfirmPlayed(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        Started?.Invoke(entry, PositionSeconds, DurationSeconds, audio.Rate, mode);
        var accepted = media;
        await history.RecordPlayedHistoryAsync(entry, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        if (accepted is not null && media is { } playing && ReferenceEquals(playing.Candidate, accepted.Candidate) && current is { } selected && selected.EntryId == entry)
        {
            if ((observedPrepared ?? source?.PreparedFile) is null)
                Track(files.TouchAsync(playing.EffectiveFileScope, selected.Id, playing.EffectiveFileSignature, CancellationToken.None));
            await resolver.ConfirmAsync(playing, selected.Record);
        }
    }));
    private void AudioEnded(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(async () => { if (!OwnsCurrent) return; Finished?.Invoke("end"); await StepAsync(true, "ended"); }));
    private void AudioFailed(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(async () =>
    {
        if (!OwnsCurrent || audio.HasMedia) return;
        var session = source;
        if (current is not { } selected || media is not { } failed)
        {
            ObservePreparedFile(null);
            ReleaseCachedPrepared();
            desiredPlaying = false; Publish(); Report(new MusicOperationException(audio.LastErrorCode ?? "PLAYBACK_UNAVAILABLE")); return;
        }
        try
        {
            ObservePreparedFile(null);
            ReleaseCachedPrepared();
            if (cachedFileName is { } fileName && IsInvalidFile(audio.LastErrorCode))
            {
                await files.EraseFailedAsync(failed.EffectiveFileScope, selected.Id, failed.EffectiveFileSignature, fileName);
                if (!ReferenceEquals(current, selected) || !ReferenceEquals(media, failed)) return;
                cachedFileName = null;
            }
            if (session is null)
            {
                session = await EnsureSourceSessionAsync(selected, token: lifetime.Token);
                if (session is null || !ReferenceEquals(current, selected) || !ReferenceEquals(media, failed)) return;
            }
            if (!ReferenceEquals(source, session)) return;
            session.Reject(failed);
            session.ReleasePrepared();
            // Handoff preserves an already-started occurrence; a failed startup still needs Started.
            await RecoverAsync(session, automatic: !failed.Candidate.Cached || recordedEntry == selected.EntryId);
        }
        catch
        {
            if (ReferenceEquals(current, selected) && ReferenceEquals(source, session) && !audio.HasMedia)
            { desiredPlaying = false; Publish(); }
            throw;
        }
    }));
    private void PublishClock() => Clock.Update(PositionSeconds, DurationSeconds, CurrentCacheFraction);
    private readonly struct PlaybackSnapshot(MusicPlaybackCoordinator player)
    {
        internal readonly SongRow? CurrentSong = player.CurrentSong;
        internal readonly string CurrentSongId = player.CurrentSongId;
        internal readonly string CurrentTitle = player.CurrentTitle;
        internal readonly string CurrentArtist = player.CurrentArtist;
        internal readonly string CurrentAlbum = player.CurrentAlbum;
        internal readonly string CurrentArtwork = player.CurrentArtwork;
        internal readonly string CurrentArtworkIdentity = player.CurrentArtworkIdentity;
        internal readonly string CurrentTrackIdentity = player.CurrentTrackIdentity;
        internal readonly string PlaybackPresentationKey = player.PlaybackPresentationKey;
        internal readonly string? CurrentOfficialPlatform = player.CurrentOfficialPlatform;
        internal readonly string? ActiveSourceKey = player.ActiveSourceKey;
        internal readonly string CurrentSource = player.CurrentSource;
        internal readonly string CurrentSourceDescription = player.CurrentSourceDescription;
        internal readonly string CurrentQualityLabel = player.CurrentQualityLabel;
        internal readonly string CurrentSourceQuality = player.CurrentSourceQuality;
        internal readonly string CurrentSourceSymbol = player.CurrentSourceSymbol;
        internal readonly bool HasQualityButton = player.HasQualityButton;
        internal readonly bool HasCurrentSourceSummary = player.HasCurrentSourceSummary;
        internal readonly SourcesFooterState SourceFooter = player.SourceFooter;
        internal readonly bool ShowInitialSourcesLoading = player.ShowInitialSourcesLoading;
        internal readonly bool ShowLoadMoreSources = player.ShowLoadMoreSources;
        internal readonly bool ShowNoMoreSources = player.ShowNoMoreSources;
        internal readonly bool IsMatchingSource = player.IsMatchingSource;
        internal readonly bool CanOpenQualityMenu = player.CanOpenQualityMenu;
        internal readonly string QualityButtonLabel = player.QualityButtonLabel;
        internal readonly bool HasCurrent = player.HasCurrent;
        internal readonly MusicQueueSourceRecord? CurrentQueueSource = player.CurrentQueueSource;
        internal readonly bool OwnsCurrent = player.OwnsCurrent;
        internal readonly bool IsPlaying = player.IsPlaying;
        internal readonly bool IsClockAdvancing = player.IsClockAdvancing;
        internal readonly bool IsBuffering = player.IsBuffering;
        internal readonly bool IsOpening = player.IsOpening;
        internal readonly bool IsPlaybackBusy = player.IsPlaybackBusy;
        internal readonly bool CanPlay = player.CanPlay;
        internal readonly bool DesiredPlaying = player.DesiredPlaying;
        internal readonly bool CanTogglePlayback = player.CanTogglePlayback;
        internal readonly bool CanStep = player.CanStep;
        internal readonly bool CanSeek = player.CanSeek;
        internal readonly bool CanChangePlaybackRate = player.CanChangePlaybackRate;
        internal readonly bool CanFavoriteCurrent = player.CanFavoriteCurrent;
        internal readonly bool CanAddCurrentToPlaylist = player.CanAddCurrentToPlaylist;
        internal readonly bool IsCurrentFavorite = player.IsCurrentFavorite;
        internal readonly string CurrentFavoriteLabel = player.CurrentFavoriteLabel;
        internal readonly int Mode = player.Mode;
        internal readonly string ModeText = player.ModeText;
        internal readonly double PlaybackRate = player.PlaybackRate;
        internal readonly double? AcceptedPlaybackRate = player.AcceptedPlaybackRate;
        internal readonly string PlaybackRateText = player.PlaybackRateText;
        internal readonly Brush PlayerBackground = player.PlayerBackground;
        internal readonly Brush PlayerProgressBrush = player.PlayerProgressBrush;
        internal readonly bool HasChorus = player.HasChorus;
        internal readonly double ChorusPositionSeconds = player.ChorusPositionSeconds;
        internal readonly bool HasSourceChoices = player.HasSourceChoices;
        internal readonly bool IsLoadingSources = player.IsLoadingSources;
        internal readonly bool CanSwitchSource = player.CanSwitchSource;
        internal readonly bool CanExcludeCurrentRecording = player.CanExcludeCurrentRecording;
        internal readonly bool CanLoadMoreSources = player.CanLoadMoreSources;
        internal readonly int Volume = player.Volume;
    }
    private PlaybackSnapshot? published;
    private void Publish()
    {
        if (closed) return;
        if (IsClockAdvancing && clockStarted.CurrentCount == 0) clockStarted.Release();
        PublishClock();
        var previous = published;
        var before = previous.GetValueOrDefault();
        var next = new PlaybackSnapshot(this);
        published = next;
        void Notify<T>(T oldValue, T newValue, string property)
        {
            if (!previous.HasValue || !EqualityComparer<T>.Default.Equals(oldValue, newValue))
                RaisePropertyChanged(property);
        }
        Notify(before.CurrentSong, next.CurrentSong, nameof(CurrentSong));
        Notify(before.CurrentSongId, next.CurrentSongId, nameof(CurrentSongId));
        Notify(before.CurrentTitle, next.CurrentTitle, nameof(CurrentTitle));
        Notify(before.CurrentArtist, next.CurrentArtist, nameof(CurrentArtist));
        Notify(before.CurrentAlbum, next.CurrentAlbum, nameof(CurrentAlbum));
        Notify(before.CurrentArtwork, next.CurrentArtwork, nameof(CurrentArtwork));
        Notify(before.CurrentArtworkIdentity, next.CurrentArtworkIdentity, nameof(CurrentArtworkIdentity));
        Notify(before.CurrentTrackIdentity, next.CurrentTrackIdentity, nameof(CurrentTrackIdentity));
        Notify(before.PlaybackPresentationKey, next.PlaybackPresentationKey, nameof(PlaybackPresentationKey));
        Notify(before.CurrentOfficialPlatform, next.CurrentOfficialPlatform, nameof(CurrentOfficialPlatform));
        Notify(before.ActiveSourceKey, next.ActiveSourceKey, nameof(ActiveSourceKey));
        Notify(before.CurrentOfficialPlatform is null, next.CurrentOfficialPlatform is null, nameof(CurrentBadge));
        Notify(before.CurrentSource, next.CurrentSource, nameof(CurrentSource));
        Notify(before.CurrentSourceDescription, next.CurrentSourceDescription, nameof(CurrentSourceDescription));
        Notify(before.CurrentQualityLabel, next.CurrentQualityLabel, nameof(CurrentQualityLabel));
        Notify(before.CurrentSourceQuality, next.CurrentSourceQuality, nameof(CurrentSourceQuality));
        Notify(before.CurrentSourceSymbol, next.CurrentSourceSymbol, nameof(CurrentSourceSymbol));
        Notify(before.HasQualityButton, next.HasQualityButton, nameof(HasQualityButton));
        Notify(before.HasCurrentSourceSummary, next.HasCurrentSourceSummary, nameof(HasCurrentSourceSummary));
        Notify(before.SourceFooter, next.SourceFooter, nameof(SourceFooter));
        Notify(before.ShowInitialSourcesLoading, next.ShowInitialSourcesLoading, nameof(ShowInitialSourcesLoading));
        Notify(before.ShowLoadMoreSources, next.ShowLoadMoreSources, nameof(ShowLoadMoreSources));
        Notify(before.ShowNoMoreSources, next.ShowNoMoreSources, nameof(ShowNoMoreSources));
        Notify(before.IsMatchingSource, next.IsMatchingSource, nameof(IsMatchingSource));
        Notify(before.CanOpenQualityMenu, next.CanOpenQualityMenu, nameof(CanOpenQualityMenu));
        Notify(before.QualityButtonLabel, next.QualityButtonLabel, nameof(QualityButtonLabel));
        Notify(before.HasCurrent, next.HasCurrent, nameof(HasCurrent));
        Notify(before.CurrentQueueSource, next.CurrentQueueSource, nameof(CurrentQueueSource));
        Notify(before.OwnsCurrent, next.OwnsCurrent, nameof(OwnsCurrent));
        Notify(before.IsPlaying, next.IsPlaying, nameof(IsPlaying));
        Notify(before.IsClockAdvancing, next.IsClockAdvancing, nameof(IsClockAdvancing));
        Notify(before.IsBuffering, next.IsBuffering, nameof(IsBuffering));
        Notify(before.IsOpening, next.IsOpening, nameof(IsOpening));
        Notify(before.IsPlaybackBusy, next.IsPlaybackBusy, nameof(IsPlaybackBusy));
        Notify(before.CanPlay, next.CanPlay, nameof(CanPlay));
        Notify(before.DesiredPlaying, next.DesiredPlaying, nameof(DesiredPlaying));
        Notify(before.CanTogglePlayback, next.CanTogglePlayback, nameof(CanTogglePlayback));
        Notify(before.CanStep, next.CanStep, nameof(CanStep));
        Notify(before.CanSeek, next.CanSeek, nameof(CanSeek));
        Notify(before.CanChangePlaybackRate, next.CanChangePlaybackRate, nameof(CanChangePlaybackRate));
        Notify(before.CanFavoriteCurrent, next.CanFavoriteCurrent, nameof(CanFavoriteCurrent));
        Notify(before.CanAddCurrentToPlaylist, next.CanAddCurrentToPlaylist, nameof(CanAddCurrentToPlaylist));
        Notify(before.IsCurrentFavorite, next.IsCurrentFavorite, nameof(IsCurrentFavorite));
        Notify(before.CurrentFavoriteLabel, next.CurrentFavoriteLabel, nameof(CurrentFavoriteLabel));
        Notify(before.Mode, next.Mode, nameof(Mode));
        Notify(before.ModeText, next.ModeText, nameof(ModeText));
        Notify(before.PlaybackRate, next.PlaybackRate, nameof(PlaybackRate));
        Notify(before.AcceptedPlaybackRate, next.AcceptedPlaybackRate, nameof(AcceptedPlaybackRate));
        Notify(before.PlaybackRateText, next.PlaybackRateText, nameof(PlaybackRateText));
        Notify(before.PlayerBackground, next.PlayerBackground, nameof(PlayerBackground));
        Notify(before.PlayerProgressBrush, next.PlayerProgressBrush, nameof(PlayerProgressBrush));
        Notify(before.HasChorus, next.HasChorus, nameof(HasChorus));
        Notify(before.ChorusPositionSeconds, next.ChorusPositionSeconds, nameof(ChorusPositionSeconds));
        Notify(before.HasSourceChoices, next.HasSourceChoices, nameof(HasSourceChoices));
        Notify(before.IsLoadingSources, next.IsLoadingSources, nameof(IsLoadingSources));
        Notify(before.CanSwitchSource, next.CanSwitchSource, nameof(CanSwitchSource));
        Notify(before.CanExcludeCurrentRecording, next.CanExcludeCurrentRecording, nameof(CanExcludeCurrentRecording));
        Notify(before.CanLoadMoreSources, next.CanLoadMoreSources, nameof(CanLoadMoreSources));
        Notify(before.Volume, next.Volume, nameof(Volume));
    }
    private void Report(Exception error) => Failed?.Invoke(error);
    private bool IsReplacedCancellation() => closed || state?.CurrentId != current?.EntryId;
    private void Track(Task task)
    {
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        work.TryAdd(completion.Task, 0); _ = Observe();
        async Task Observe() { try { await task; } catch (OperationCanceledException) when (closed || IsReplacedCancellation()) { } catch (OperationCanceledException error) { Report(error); } catch (Exception error) { if (MusicErrors.ErrorCode(error) == "CANCELLED" && IsReplacedCancellation()) { } else Report(error); } finally { work.TryRemove(completion.Task, out _); completion.TrySetResult(); } }
    }
    private Task RetireSessionAsync(MusicSourceSession session)
    {
        session.Retire();
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var shared = retired.GetOrAdd(session, completion.Task);
        if (ReferenceEquals(shared, completion.Task)) _ = DrainRetiredSessionAsync(session, completion);
        return shared;
    }
    private async Task DrainRetiredSessionAsync(MusicSourceSession session, TaskCompletionSource completion)
    {
        try { await session.DrainAsync(); completion.TrySetResult(); }
        catch (Exception error) { completion.TrySetException(error); }
        finally
        {
            if (retired.TryGetValue(session, out var registered) && ReferenceEquals(registered, completion.Task))
                retired.TryRemove(session, out _);
        }
    }
    private void RetireCurrentSource()
    {
        recovery.Dispose(); sourceCreation = null;
        browseCancellation.Cancel();
        SourceChoices.Clear(); sourceChoicesOpen = false; loadingSources = false; sourcesExhausted = false;
        cachedFileName = null; ObservePreparedFile(null); ReleaseCachedPrepared();
        media = null;
        if (source is not { } previous) return;
        source = null; previous.Failed -= Report; previous.CandidateResolved -= OnSourceCandidateResolved;
        Track(RetireSessionAsync(previous));
    }
    public async ValueTask DisposeAsync()
    {
        var failures = new List<Exception>();
        async Task Drain(Task task)
        {
            try { await task; }
            catch (OperationCanceledException) when (closed) { }
            catch (Exception error) { failures.Add(error); }
        }
        closed = true; activePlay?.Cancellation.Cancel(); activePlay = null;
        await Drain(lifetime.CancelAsync());
        await Drain(sampling);
        preferences.AppearanceChanged -= AppearanceChanged;
        queue.QueueChanged -= QueueArtworkChanged;
        queue.QueueChanged -= OnQueueChanged;
        foreach (var item in neighbors.Values) item?.Lease.Dispose();
        neighbors.Clear();
        collections.LocalCollectionsChanged -= CollectionsChanged;
        songs.SongMetadataChanged -= MetadataChanged;
        audio.StateChanged -= AudioChanged; audio.Started -= AudioStarted; audio.Ended -= AudioEnded; audio.Failed -= AudioFailed;
        RetireCurrentSource();
        await Drain(audio.StopAsync());
        if (qualitySwitch is { } switching) await Drain(switching);
        ReleaseCachedPrepared();
        await Drain(preload.DisposeAsync().AsTask());
        await Drain(Task.WhenAll(work.Keys.ToArray()));
        foreach (var pending in resolutions.Keys.ToArray())
        {
            try
            {
                var session = await pending;
                await Drain(RetireSessionAsync(session));
            }
            catch (OperationCanceledException) when (closed) { }
            catch (Exception error) { failures.Add(error); }
        }
        while (retired.Count > 0) await Drain(Task.WhenAll(retired.Values.ToArray()));
        appearance.Dispose(); lifetime.Dispose();
        if (failures.Count == 1) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failures[0]).Throw();
        if (failures.Count > 1) throw new AggregateException(failures);
    }
}
