using System.Collections.ObjectModel;
using System.Collections.Concurrent;
using System.Globalization;
using MeowFilm.Audio;
using MeowFilm.Capabilities.Library;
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
    private readonly Task sampling;
    private readonly SemaphoreSlim playQueueGate = new(1, 1);
    private volatile bool desiredPlaying = true;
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
    private bool switchingQuality;
    private bool mediaFromCache;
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
    private double CurrentCacheFraction => !OwnsCurrent || current is null ? 0 : !current.IsOnline || mediaFromCache ? 1.0 : source?.PreparedFile?.BufferedFraction ?? 0;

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
        GrantedMediaFiles localFiles, ArtworkService artwork, OwnerDispatcher dispatcher, MusicChorusClient chorus)
    {
        this.audio = audio; this.songs = songs; this.queue = queue; this.history = history; this.collections = collections;
        this.preferences = preferences; this.exclusions = exclusions; this.resolver = resolver; this.files = files;
        this.localFiles = localFiles; this.dispatcher = dispatcher; this.chorus = chorus;
        appearance = new(artwork); appearance.PaletteChanged += palette => RefreshPlayerAppearance(palette); recovery = new(); preload = new(queue, songs, resolver, files);
        preferences.AppearanceChanged += AppearanceChanged;
        collections.LocalCollectionsChanged += CollectionsChanged;
        songs.SongMetadataChanged += MetadataChanged;
        audio.StateChanged += AudioChanged; audio.Started += AudioStarted; audio.Ended += AudioEnded; audio.Failed += AudioFailed;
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
    public Func<string, bool, Task<string?>>? AdvanceRecommendation { get; set; }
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
    public bool IsMatchingSource => !closed && current is { IsOnline: true } && (IsOpening || sourceCreation is not null || switchingQuality || matchingCurrentCancellation is not null);
    public bool CanOpenQualityMenu => HasCurrent && current!.IsOnline && !closed;
    public async Task EnsureSourceSessionForMenuAsync()
    {
        if (source is { IsActive: true } && current is { IsOnline: true }) return;
        if (!CanOpenQualityMenu || current is not { } selected) return;
        await EnsureSourceSessionAsync(selected);
        Publish();
    }
    private async Task<MusicSourceSession?> EnsureSourceSessionAsync(SongRow selected, string? quality = null)
    {
        if (closed || !ReferenceEquals(current, selected)) return null;
        if (source is { IsActive: true }) return source;
        var creation = sourceCreation;
        if (creation is null || !ReferenceEquals(creation.Song, selected) || (quality is not null && creation.Quality != quality))
        {
            var task = resolver.CreateAsync(selected.Record, quality);
            creation = new(selected, quality, task);
            sourceCreation = creation;
            resolutions.TryAdd(task, 0);
        }
        try
        {
            MusicSourceSession session;
            try { session = await creation.Task; }
            finally { resolutions.TryRemove(creation.Task, out _); }
            if (ReferenceEquals(sourceCreation, creation) && ReferenceEquals(current, selected) && !closed)
            {
                sourceCreation = null;
                source = session;
                session.Failed += Report;
                session.CandidateResolved += OnSourceCandidateResolved;
                return session;
            }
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
        await ApplyQueueAsync(await queue.ReadQueueAsync());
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
        await playQueueGate.WaitAsync();
        try
        {
        if (closed || state is { } prior && next.Revision < prior.Revision) return;
        activePlay?.Cancellation.Cancel();
        matchingCurrentCancellation?.Cancel();
        matchingCurrentCancellation = null;
        var attempt = new PlayAttemptToken(CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token));
        activePlay = attempt;
        var restrictedFailed = new HashSet<string>(StringComparer.Ordinal);
        string? attemptEntry = null;
        try
        {
            while (true)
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
                { restricted = error; }
                if (restricted is null) return;
                if (string.IsNullOrEmpty(attemptEntry)) throw restricted;
                restrictedFailed.Add(attemptEntry);
                var following = await SelectAfterRestrictedAsync(next, restrictedFailed, attempt);
                if (following is null) throw restricted;
                next = following;
            }
        }
        catch (Exception) when (IsPlayQueueReplaced(attempt, next)) { }
        catch (Exception)
        {
            Publish();
            throw;
        }
        finally
        {
            if (ReferenceEquals(activePlay, attempt)) { activePlay = null; Publish(); }
            attempt.Cancellation.Dispose();
        }
        }
        finally { playQueueGate.Release(); }
    }
    private async Task<bool> PlayAttemptAsync(MusicQueueStateRecord next, PlayAttemptToken attempt)
    {
        var token = attempt.Token;
        desiredPlaying = true;
        RaisePropertyChanged(nameof(DesiredPlaying));
        preload.Retire();
        await audio.StopAsync();
        if (!string.Equals(current?.EntryId, next.CurrentId, StringComparison.Ordinal)) RetireCurrentSource();
        token.ThrowIfCancellationRequested();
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
                await audio.OpenAsync(selected.EntryId!, uri, selected.Title, token, shouldStartPaused: () => !desiredPlaying);
            return false;
        }
        var session = await EnsureSourceSessionAsync(selected);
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
                var failed = media ?? resolved;
                media = null;
                mediaFromCache = false; ObservePreparedFile(null);
                session.PreparedFile?.Dispose();
                session.Reject(failed);
                if (!ReferenceEquals(failed, resolved)) session.Reject(resolved);
                if (!ReferenceEquals(source, session) || !session.IsActive || !ReferenceEquals(current, selected) || !IsCurrentPlayAttempt(attempt)) return true;
            }
        }
        return false;
    }
    private static bool IsRestrictedFailure(Exception error) => MusicErrors.ErrorCode(error) is "TRIAL_ONLY" or "PLAYBACK_RESTRICTED";
    private async Task<MusicQueueStateRecord?> SelectAfterRestrictedAsync(MusicQueueStateRecord current, HashSet<string> failed, PlayAttemptToken attempt)
    {
        var token = attempt.Token;
        string? target = null;
        if (current.Priority.Length > 0 && !failed.Contains(current.Priority[0])) target = current.Priority[0];
        if (target is null && IsRecommendationContinueActive?.Invoke(current.Source?.Id) == true)
            target = await NextRecommendationEntryAsync(current, failed, token);
        if (target is null && IsRecommendationContinueActive?.Invoke(current.Source?.Id) != true)
            target = NextStaticEntry(current, failed);
        if (target is null) return null;
        var latest = await queue.ReadQueueAsync(token);
        if (!IsCurrentPlayAttempt(attempt) || latest.CurrentId != current.CurrentId || latest.Revision < current.Revision) return null;
        token.ThrowIfCancellationRequested();
        return await queue.SelectQueueEntryAsync(target);
    }
    private async Task<string?> NextRecommendationEntryAsync(MusicQueueStateRecord current, HashSet<string> failed, CancellationToken token)
    {
        int index = Array.FindIndex(current.Entries, item => item.EntryId == current.CurrentId);
        for (int i = Math.Max(0, index + 1); i < current.Entries.Length; i++)
        {
            var candidate = current.Entries[i].EntryId;
            if (!failed.Contains(candidate)) return candidate;
        }
        if (AdvanceRecommendation is null || string.IsNullOrEmpty(current.CurrentId)) return null;
        var added = await AdvanceRecommendation(current.CurrentId, true);
        token.ThrowIfCancellationRequested();
        return added is not null && !failed.Contains(added) ? added : null;
    }
    private string? NextStaticEntry(MusicQueueStateRecord current, HashSet<string> failed)
    {
        var entries = current.Entries;
        if (entries.Length == 0) return null;
        if (mode == 2)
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
    private bool IsPlayQueueReplaced(PlayAttemptToken attempt, MusicQueueStateRecord next) => closed ||
        !ReferenceEquals(activePlay, attempt) || state?.CurrentId != next.CurrentId || current?.EntryId != next.CurrentId;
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
        media = null; mediaFromCache = false; ObservePreparedFile(null);
        current = record is null ? null : SongRow.FromRecord(record, entry!.EntryId);
        var selectedCurrent = current;
        var pointer = record is null ? null : await resolver.ReadLatestConfirmedPointerAsync(record.SongId);
        if (!ReferenceEquals(current, selectedCurrent) || state?.CurrentId != next.CurrentId) return;
        string? pointerQuality = pointer?.QualityVerified == true ? pointer.ActualQuality : null;
        restoredQualityLabel = string.IsNullOrEmpty(pointerQuality) ? null : LocalizedQualityLabel(pointerQuality);
        if (activePlay is null && selectedCurrent is { IsOnline: true } && (pointer?.QualityVerified != true || string.IsNullOrEmpty(pointer?.ActualQuality)))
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
            session = await EnsureSourceSessionAsync(selected);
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
    private ResolvedMusic ApplyMeasuredQuality(ResolvedMusic resolved, long? cachedLength, MusicSourceSession session)
    {
        long? totalBytes = resolved.Receipt.Size is > 0 ? resolved.Receipt.Size
            : session.PreparedFile?.TotalLength is > 0 ? session.PreparedFile.TotalLength
            : cachedLength is > 0 ? cachedLength : null;
        double duration = audio.DurationSeconds > 0 ? audio.DurationSeconds : resolved.Receipt.Duration ?? 0;
        var measuredReceipt = MusicAudioQualityClassifier.ApplyMeasured(
            resolved.Receipt, audio.CurrentStreamInfo, totalBytes, duration, "decoded_stream");
        var measured = resolved with { Receipt = measuredReceipt };
        if (session.Resolved.ContainsKey(measured.Candidate.Key)) session.Resolved[measured.Candidate.Key] = measured;
        return measured;
    }
    private async Task OpenAsync(MusicSourceSession session, ResolvedMusic resolved, SongRow selected,
        CancellationToken token = default, Func<bool>? isCurrent = null)
    {
        bool StillCurrent() => ReferenceEquals(source, session) && session.IsActive && !token.IsCancellationRequested && (isCurrent is null || isCurrent());
        var opened = await OpenCachedAsync(session, resolved, token);
        resolved = opened.Media;
        var cached = opened.Lease;
        long? cachedLength = cached?.Length;
        if (!StillCurrent()) { if (cached is not null) await cached.DisposeAsync(); return; }
        resolved.Authority?.Invoke();
        media = resolved;
        mediaFromCache = cached is not null;
        ObservePreparedFile(null);
        if (cached is not null) await audio.OpenReadAsync(selected.EntryId!, cached, selected.Title, token, shouldStartPaused: () => !desiredPlaying);
        else if (System.IO.Path.GetExtension(resolved.Uri!.AbsolutePath).ToLowerInvariant() is ".m3u" or ".m3u8")
            await audio.OpenAsync(selected.EntryId!, resolved.Uri!, selected.Title, resolved.Headers, token, shouldStartPaused: () => !desiredPlaying);
        else
        {
            var prepared = files.Prepare(resolved.EffectiveFileScope, selected.Id, resolved.EffectiveFileSignature,
                new(true, resolved.Uri!.AbsoluteUri, resolved.Headers, resolved.ExpiresAt, resolved.Receipt),
                () => ReferenceEquals(source, session) && session.IsActive, CancellationToken.None, speculative: false);
            session.Own(prepared);
            ObservePreparedFile(prepared);
            var lease = await prepared.OpenAsync(token);
            if (!StillCurrent()) { if (lease is not null) await lease.DisposeAsync(); return; }
            if (lease is not null) await audio.OpenReadAsync(selected.EntryId!, lease, selected.Title, token, shouldStartPaused: () => !desiredPlaying);
            else await audio.OpenAsync(selected.EntryId!, resolved.Uri!, selected.Title, resolved.Headers, token, shouldStartPaused: () => !desiredPlaying);
        }
        if (!StillCurrent() || !ReferenceEquals(current, selected)) return;
        var measured = ApplyMeasuredQuality(resolved, cachedLength, session);
        media = measured;
        BackfillDuration(selected.Record);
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
    private async Task<(ResolvedMusic Media, MeowFilm.Core.Media.INativeMediaReadLease? Lease)> OpenCachedAsync(
        MusicSourceSession session, ResolvedMusic resolved, CancellationToken token)
    {
        while (true)
        {
            resolved.Authority?.Invoke();
            try
            {
                var cached = await files.OpenAsync(resolved.EffectiveFileScope, session.Song.SongId,
                    resolved.EffectiveFileSignature, token);
                if (cached is null && resolved.Uri is null)
                    throw new System.IO.IOException(MeowFilm.Core.Media.PlaybackError.ReadFailed);
                return (resolved, cached);
            }
            catch (System.IO.IOException error) when (resolved.Uri is null &&
                error.Message == MeowFilm.Core.Media.PlaybackError.ReadFailed)
            {
                session.Reject(resolved);
                resolved = await session.ResolveAsync(cancellationToken: token);
            }
        }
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
        else state = value;
    }
    public Task StopAsync()
    {
        if (dispatcher.HasThreadAccess) return StopCoreAsync();
        if (closed || dispatcher.IsClosing) return audio.StopAsync();
        return dispatcher.EnqueueAsync(StopCoreAsync);
    }
    private async Task StopCoreAsync()
    {
        activePlay?.Cancellation.Cancel();
        activePlay = null;
        matchingCurrentCancellation?.Cancel();
        matchingCurrentCancellation?.Dispose();
        matchingCurrentCancellation = null;
        bool retireUnsettled = (sourceCreation is not null || source is not null) && media is null;
        preload.Retire();
        recovery.Dispose();
        if (retireUnsettled) RetireCurrentSource();
        else { ObservePreparedFile(null); source?.PreparedFile?.Dispose(); }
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
    private async Task TogglePlaybackCoreAsync()
    {
        if (!CanPlay) return;
        desiredPlaying = !desiredPlaying;
        Publish();
        if (OwnsCurrent && audio.HasMedia)
        {
            if (desiredPlaying) await audio.ResumeAsync(); else await audio.PauseAsync();
            return;
        }
        if (IsOpening || !desiredPlaying) return;
        var snapshot = await queue.ReadQueueAsync();
        if (snapshot.CurrentId is null && snapshot.Entries.Length > 0)
            snapshot = await queue.SelectQueueEntryAsync(snapshot.Entries[0].EntryId);
        if (snapshot.Entries.Length > 0) await PlayQueueAsync(snapshot);
    }
    public async Task ResumePlaybackAsync()
    {
        if (!OwnsCurrent || !audio.HasMedia)
        {
            if (!desiredPlaying) await TogglePlaybackCoreAsync();
            else if (!IsOpening && CanPlay)
            {
                var snapshot = await queue.ReadQueueAsync();
                if (snapshot.CurrentId is null && snapshot.Entries.Length > 0)
                    snapshot = await queue.SelectQueueEntryAsync(snapshot.Entries[0].EntryId);
                if (snapshot.Entries.Length > 0) await PlayQueueAsync(snapshot);
            }
            return;
        }
        if (!desiredPlaying)
        {
            desiredPlaying = true;
            Publish();
        }
        await audio.ResumeAsync();
    }
    public async Task PausePlaybackAsync()
    {
        if (desiredPlaying)
        {
            desiredPlaying = false;
            Publish();
        }
        if (OwnsCurrent && audio.HasMedia) await audio.PauseAsync();
    }
    public Task SeekAsync(double seconds) => audio.SeekAsync(seconds);
    public Task ChangePlaybackRateAsync(double rate) => current?.EntryId is { } id ? audio.SetRateAsync(id, rate) : Task.CompletedTask;
    public async Task StepAsync(bool next, string reason = "manual")
    {
        var snapshot = await queue.ReadQueueAsync();
        if (snapshot.Entries.Length == 0) return;
        var activeAttempt = activePlay;
        int index = Array.FindIndex(snapshot.Entries, item => item.EntryId == snapshot.CurrentId);
        bool continuingRecommendation = IsRecommendationContinueActive?.Invoke(snapshot.Source?.Id) == true;
        string target;
        if (next && snapshot.Priority.Length > 0) target = snapshot.Priority[0];
        else if (!continuingRecommendation && mode == 3 && reason == "ended" && snapshot.CurrentId is { } same) target = same;
        else if (next && snapshot.CurrentId is { } selected && AdvanceRecommendation is { } advance && await advance(selected, false) is { } added)
        {
            if (!ReferenceEquals(activePlay, activeAttempt)) return;
            var latest = await queue.ReadQueueAsync();
            if (latest.CurrentId != snapshot.CurrentId || latest.Revision < snapshot.Revision) return;
            await PlayQueueAsync(await queue.SelectQueueEntryAsync(added)); return;
        }
        else
        {
            int targetIndex = !continuingRecommendation && mode == 2 && snapshot.Entries.Length > 1
                ? Random.Shared.Next(snapshot.Entries.Length - 1) : index < 0 ? 0 :
                    (index + (next ? 1 : -1) + snapshot.Entries.Length) % snapshot.Entries.Length;
            if (!continuingRecommendation && mode == 2 && snapshot.Entries.Length > 1 && index >= 0 && targetIndex >= index) targetIndex++;
            target = snapshot.Entries[targetIndex].EntryId;
        }
        await PlayQueueAsync(await queue.SelectQueueEntryAsync(target));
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
        if (ReferenceEquals(current, selected) && record is not null) { selected.ApplyRepository(record); Publish(); }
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
        switchingQuality = true; Publish();
        try { await SwitchQualityCoreAsync(selected, quality); }
        finally { switchingQuality = false; Publish(); }
    }
    private async Task SwitchQualityCoreAsync(SongRow selected, string quality)
    {
        RetireCurrentSource();
        var session = await EnsureSourceSessionAsync(selected, quality);
        if (session is null || !ReferenceEquals(current, selected)) return;
        await RecoverAsync(session, automatic: false);
        Publish();
    }
    private Task RecoverAsync(MusicSourceSession session, bool automatic, ResolvedMusic? choice = null) =>
        recovery.HandoffAsync(automatic, async (token, handoffCurrent) =>
        {
            ResolvedMusic? candidate = choice;
            while (true)
            {
                ResolvedMusic? attempted = null;
            try
            {
                var resolved = candidate ?? await session.ResolveAsync(cancellationToken: token);
                attempted = resolved;
                bool Current() => handoffCurrent() && ReferenceEquals(source, session) && session.IsActive && !closed;
                if (!Current()) return;
                resolved.Authority?.Invoke();
                if (!automatic && (!OwnsCurrent || !audio.HasMedia) && current is { } selected)
                {
                    var previousMedia = media;
                    var previousFromCache = mediaFromCache;
                    try { await OpenAsync(session, resolved, selected, token, Current); }
                    catch when (!audio.HasMedia && ReferenceEquals(source, session))
                    {
                        media = previousMedia;
                        mediaFromCache = previousFromCache;
                        Publish();
                        throw;
                    }
                    if (Current() && media is { } openedMedia)
                    {
                        session.PreparedFile?.Played.TrySetResult(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                        if (session.PreparedFile is null)
                            Track(files.TouchAsync(openedMedia.EffectiveFileScope, selected.Id, openedMedia.EffectiveFileSignature, CancellationToken.None));
                        await resolver.ConfirmAsync(openedMedia, session.Song);
                    }
                    return;
                }
                ObservePreparedFile(null); session.PreparedFile?.Dispose();
                var opened = await OpenCachedAsync(session, resolved, token);
                resolved = opened.Media;
                var cached = opened.Lease;
                long? cachedLength = cached?.Length;
                if (!Current()) { if (cached is not null) await cached.DisposeAsync(); return; }
                if (cached is not null) await audio.PrepareReadHandoffAsync(cached, token);
                else if (System.IO.Path.GetExtension(resolved.Uri!.AbsolutePath).ToLowerInvariant() is ".m3u" or ".m3u8")
                    await audio.PrepareHandoffAsync(resolved.Uri!, resolved.Headers, token);
                else
                {
                    var prepared = files.Prepare(resolved.EffectiveFileScope, session.Song.SongId, resolved.EffectiveFileSignature,
                        new(true, resolved.Uri!.AbsoluteUri, resolved.Headers, resolved.ExpiresAt, resolved.Receipt),
                        () => ReferenceEquals(source, session) && session.IsActive && !closed,
                        CancellationToken.None, speculative: false);
                    session.Own(prepared);
                    ObservePreparedFile(prepared);
                    var lease = await prepared.OpenAsync(token);
                    if (!Current()) { if (lease is not null) await lease.DisposeAsync(); return; }
                    if (lease is not null) await audio.PrepareReadHandoffAsync(lease, token);
                    else await audio.PrepareHandoffAsync(resolved.Uri!, resolved.Headers, token);
                }
                if (!Current()) return;
                resolved.Authority?.Invoke();
                await audio.CommitHandoffAsync(() => { media = resolved; mediaFromCache = cached is not null; }, token);
                var measured = ApplyMeasuredQuality(resolved, cachedLength, session);
                media = measured;
                BackfillDuration(session.Song);
                session.PreparedFile?.Played.TrySetResult(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                await resolver.ConfirmAsync(measured, session.Song);
                if (sourceChoicesOpen) UpdateChoices();
                else Publish();
                Track(ReadChorusAsync(session, measured));
                return;
            }
            catch (OperationCanceledException) when (!handoffCurrent() || !ReferenceEquals(source, session) || !session.IsActive || closed) { return; }
            catch (Exception error)
            {
                if (handoffCurrent() && ReferenceEquals(source, session))
                { ObservePreparedFile(null); session.PreparedFile?.Dispose(); await audio.DiscardHandoffAsync(); }
                if (automatic && attempted is not null && MusicErrors.ErrorCode(error) is { } code && code is not
                    ("AUTH_CHANGED" or "CLOSED" or "STORAGE_UNAVAILABLE" or "CORRUPT_STORAGE" or "CORRUPT_QUEUE" or "CORRUPT_HISTORY" or "CORRUPT_LIBRARY" or PlaybackError.AudioDeviceUnavailable or PlaybackError.NativeUnavailable or PlaybackError.Disposed or PlaybackError.DispatcherUnavailable or PlaybackError.WrongThread) &&
                    handoffCurrent() && ReferenceEquals(source, session) && session.IsActive && !closed)
                {
                    session.Reject(attempted);
                    candidate = null;
                    continue;
                }
                throw;
            }
            }
        });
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
        await exclusions.AddRecordingExclusionAsync(selected.Id, choice.ProviderId, choice.Recording,
            choice.PlatformId, choice.Provider, selected.Title, selected.Artist);
        if (!ReferenceEquals(current, selected)) return;
        source?.RemoveBySourceKey(choice.Recording);
        if (sourceChoicesOpen) UpdateChoices();
        if (media?.Candidate.SourceKey == choice.Recording && source is { IsActive: true } active)
        {
            active.Reject(media);
            ObservePreparedFile(null);
            active.PreparedFile?.Dispose();
            await RecoverAsync(active, automatic: false);
        }
    }
    public async Task SelectSourceChoiceAsync(MusicSourceChoice choice)
    {
        if (current is not { } selected || source is not { } previous) return;
        if (media is not null && choice.Key == media.Candidate.Key) return;
        ObservePreparedFile(null); previous.PreparedFile?.Dispose();
        if (!previous.Resolved.TryGetValue(choice.Key, out var resolved)) return;
        await RecoverAsync(previous, automatic: false, resolved);
        if (ReferenceEquals(source, previous) && ReferenceEquals(current, selected)) Publish();
    }
    public async Task ReportWrongSourceAsync()
    {
        if (media is not { } selected || current is null) return;
        await exclusions.AddSourceExclusionAsync(current.Id, selected.Candidate.Provider, selected.Candidate.Platform,
            selected.Candidate.ProviderName, current.Title, current.Artist);
        if (source is { } active) { active.Reject(selected); ObservePreparedFile(null); active.PreparedFile?.Dispose(); await RecoverAsync(active, automatic: false); }
    }
    public async Task ReportWrongRecordingAsync()
    {
        if (media is not { } selected || current is null) return;
        await exclusions.AddRecordingExclusionAsync(current.Id, selected.Candidate.Provider, selected.Candidate.SourceKey,
            selected.Candidate.Platform, selected.Candidate.ProviderName, current.Title, current.Artist);
        if (source is { } active) { active.Reject(selected); ObservePreparedFile(null); active.PreparedFile?.Dispose(); await RecoverAsync(active, automatic: false); }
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
        var retiredSessions = retired.ToArray();
        foreach (var retiredSession in retiredSessions) exclude(retiredSession.Key);
        var pendingResolutions = resolutions.Keys.ToArray();
        var pending = new List<Task> { preload.DrainAsync() };
        if (active is not null) pending.Add(drain(active));
        pending.AddRange(retiredSessions.Select(async item =>
        {
            await drain(item.Key);
            await item.Value;
        }));
        pending.AddRange(pendingResolutions.Select(async task =>
        {
            var session = await task;
            bool belongsToCurrent = ReferenceEquals(source, session) ||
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
    private async Task SampleAsync()
    {
        using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(50));
        int feedbackTicks = 0;
        string? lastEntry = null;
        double lastPosition = double.NaN;
        try
        {
            while (true)
            {
                bool highFrequency = highFrequencyLyricsSampling;
                var period = TimeSpan.FromMilliseconds(highFrequency ? 25 : 50);
                if (timer.Period != period) timer.Period = period;
                if (!await timer.WaitForNextTickAsync(lifetime.Token)) break;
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
        source?.PreparedFile?.Played.TrySetResult(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        Started?.Invoke(entry, PositionSeconds, DurationSeconds, audio.Rate, mode);
        await history.RecordPlayedHistoryAsync(entry, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        if (media is { } accepted && current is { } selected)
        {
            if (source?.PreparedFile is null)
                Track(files.TouchAsync(accepted.EffectiveFileScope, selected.Id, accepted.EffectiveFileSignature, CancellationToken.None));
            await resolver.ConfirmAsync(accepted, selected.Record);
        }
    }));
    private void AudioEnded(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(async () => { if (!OwnsCurrent) return; Finished?.Invoke("end"); await StepAsync(true, "ended"); }));
    private void AudioFailed(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(async () =>
    {
        if (!OwnsCurrent) return;
        if (source is not { } session || media is not { } failed)
        { Report(new MusicOperationException(audio.LastErrorCode ?? "PLAYBACK_UNAVAILABLE")); return; }
        session.Reject(failed); ObservePreparedFile(null); session.PreparedFile?.Dispose();
        await RecoverAsync(session, automatic: true);
    }));
    private void PublishClock() => Clock.Update(PositionSeconds, DurationSeconds, CurrentCacheFraction);
    private void Publish() { if (closed) return; PublishClock();
        foreach (var name in new[] { nameof(CurrentSong), nameof(CurrentTitle), nameof(CurrentArtist), nameof(CurrentAlbum), nameof(CurrentArtwork), nameof(CurrentSource), nameof(CurrentQualityLabel), nameof(CurrentQueueSource), nameof(IsPlaying), nameof(IsBuffering), nameof(IsOpening), nameof(DesiredPlaying), nameof(IsCurrentFavorite), nameof(CanFavoriteCurrent), nameof(CurrentFavoriteLabel), nameof(SourceFooter), nameof(SourceChoices), nameof(IsLoadingSources), nameof(CanLoadMoreSources), nameof(HasCurrent), nameof(CurrentTrackIdentity), nameof(PlaybackPresentationKey) }) RaisePropertyChanged(name);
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
        mediaFromCache = false; ObservePreparedFile(null);
        if (source is not { } previous) return;
        source = null; media = null; previous.Failed -= Report; previous.CandidateResolved -= OnSourceCandidateResolved;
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
        collections.LocalCollectionsChanged -= CollectionsChanged;
        songs.SongMetadataChanged -= MetadataChanged;
        audio.StateChanged -= AudioChanged; audio.Started -= AudioStarted; audio.Ended -= AudioEnded; audio.Failed -= AudioFailed;
        RetireCurrentSource();
        await Drain(audio.StopAsync());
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
