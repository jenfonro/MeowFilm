using System.ComponentModel;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;
using MeowFilm.Core.Runtime;
using MeowFilm.Media;
using MeowFilm.Threading;
using MeowFilm.Capabilities.Film.PlaybackCache;
using CacheSource = MeowFilm.Capabilities.Film.PlaybackCache.FilmVideoSource;
using Microsoft.UI.Xaml;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace MeowFilm.Capabilities;

/// <summary>
/// Stable native film owner. Node owns keyword-anchored sessions, source resolution, caching, and library;
/// this class observes snapshots, fences native publication, and reports exact media occurrences.
/// </summary>
internal enum FilmSwitchFeedbackKind { None, Searching, Failed, Succeeded }
internal sealed record SwitchUndoContext(string PreviousCandidateId, string SwitchedOccurrenceId, double FallbackPosition);
internal sealed record SwitchOrigin(string PreviousCandidateId, string PreviousOccurrenceId, double FallbackPosition);
internal sealed record PendingSwitchCancel(string PreviousOccurrenceId, string PreviousCandidateId, double PreviousPosition);

public sealed partial class FilmPlaybackSession : IAsyncDisposable, System.ComponentModel.INotifyPropertyChanged
{
    private sealed record CommittedRecoverySnapshot(string CandidateId, double Position, bool Paused, FilmSourceInfo SourceInfo, string? EntityId, string? RouteKey, IReadOnlyList<FilmPlaybackCandidate> MediaCandidates, bool ProgressConfirmed);
    private sealed class Input(string occurrenceId, string candidateId, FilmSourceInfo sourceInfo)
    {
        internal readonly string OccurrenceId = occurrenceId;
        internal string RuntimeOccurrenceId = occurrenceId;
        internal string CandidateId = candidateId;
        internal FilmSourceInfo SourceInfo = sourceInfo;
        internal string? RouteKey;
        internal string? EntityId;
        internal long TotalBytes;
        internal long? ProbeTotalBytes;
        internal long LastWindowBlock = -1;
        internal bool RuntimeIndependent, IsLocalCenc, FastStartCompleteToTail;
        internal FastStartState FastStartState;
        internal FastStartMeta? FastStartMeta;
        internal FilmVideoEpisodeEntityRecord? FastStartRecord;
        internal FilmSourceInfo? PendingSourceInfo;
        internal CacheSource? PendingUpstream;
        internal FilmVideoIdentity? PendingUpstreamIdentity;
        internal CancellationTokenSource? FastStartLifetime;
        internal IReadOnlyList<FilmPlaybackCandidate> MediaCandidates = [];
        internal IReadOnlyList<FilmMediaChapter> Chapters = [];
        internal double LastConfirmedPosition;
        internal bool Started, TerminalReported, ProgressConfirmed;
        internal (bool Failed, string? Code, bool DuringUserSeek)? DeferredTerminal;
        internal double TargetResumePosition;
        internal Uri? DisplayAddressOverride;
    }

    private const long ProgressIntervalMs = 10_000;
    private readonly Func<bool, CancellationToken, Task<RuntimeConnection>> connectRuntime;
    private readonly FilmPlayback media;
    private readonly FilmVideoStage videoStage;
    private readonly OwnerDispatcher dispatcher;
    private readonly IDisposable? leaseRegistration;
    private readonly object debugStateGate = new();
    private readonly SemaphoreSlim control = new(1, 1);
    private Task nativeTransition = Task.CompletedTask;
    private readonly HashSet<Task> operations = [];
    private RuntimeConnection? connection;
    private Transport? rpc;
    private FilmPlaybackSnapshot? snapshot;
    private readonly record struct FilmDetailCacheKey(string TargetId, string SiteEntryKey, int? Season, int? Episode);
    private readonly Dictionary<FilmDetailCacheKey, (FilmPlaybackSnapshot Snapshot, DateTimeOffset StoredAt)> presentationCache = [];
    private readonly LinkedList<FilmDetailCacheKey> presentationCacheOrder = [];
    private string? activeAttachmentId;
    private FilmPlaybackPage? page;
    private sealed record SessionRequest(FilmPlaybackPage Page, JsonElement Parameters);
    private SessionRequest? openRequest;
    private CancellationTokenSource? observation;
    private CancellationTokenSource? opening;
    private CancellationTokenRegistration runtimeRevoke;
    private Task? observing, closing, disposal;
    private Input? pending, current;
    private CancellationTokenSource? playbackWindow;
    private CancellationTokenSource? pendingPublication;
    private CancellationTokenSource? switchFeedbackLifetime;
    private PendingSwitchCancel? pendingSwitchCancel;
    private SwitchOrigin? activeSwitchOrigin;
    private SwitchUndoContext? switchUndoContext;
    private FilmSwitchFeedbackKind switchFeedbackKind;
    private string? switchFeedbackFailureText;
    private string? commentsLoadedOccurrenceId;
    private string? commentsLoadingOccurrenceId;
    private string processingId = "";
    private SessionRequest? sessionOwner;
    private IReadOnlyDictionary<string, object?>? playbackRequest;
    private string notifiedResolveError = "";
    private bool closed, progressDirty, presenting;
    private CommittedRecoverySnapshot? pendingRuntimeRecovery;
    private long lastProgressSentTick;
    private bool lastProgressPaused;
    private double lastProgressPosition = double.NaN;
    private double lastProgressDuration = double.NaN;
    private string? lastProgressOccurrenceId;
    private MeowFilm.Desktop.DesktopWindow? retainedWindow;
    private Task? progress;
    private readonly FilmLibrary library;
    private readonly FilmPlaybackSettings business;
    internal Action<string>? VerifyPan { get; set; }
    internal FilmDanmakuSettingsStore PlayerSettings => business.Player;
    private readonly FilmVideoDiskCache videoCache;
    private readonly Dictionary<string, FilmPlaybackPage> playbackPages = new(StringComparer.Ordinal);
    private IReadOnlySet<string> retainedNavigationLocations = new HashSet<string>(StringComparer.Ordinal);
    private Task? favoriteRefresh;
    private long lastCoverageNotice;
    private long lastDebugSnapshotTick;
    private long lastProgressNotifyTick;
    private double lastNotifiedPosition = double.NaN;
    private double lastNotifiedDuration = double.NaN;
    private double lastNotifiedDisplayPosition = double.NaN;
    private double lastNotifiedDisplayDuration = double.NaN;
    private double lastNotifiedBufferedFraction = double.NaN;
    private string lastNotifiedProgressLabel = "";
    private bool lastNotifiedProgressConfirmed;
    private bool lastNotifiedSkipIntro;
    private bool lastNotifiedSkipOutro;
    private bool mediaStateInitialized;
    private bool lastNotifiedIsPlaying;
    private bool lastNotifiedIsBuffering;
    private bool lastNotifiedHasOutput;
    private bool lastNotifiedOwnsNativeMedia;
    private bool lastNotifiedCanSeek;
    private bool lastNotifiedIsMuted;
    private int lastNotifiedVolume = -1;
    private double lastNotifiedPlaybackRate = double.NaN;
    private string? lastNotifiedPlaybackAspect;
    private string? lastNotifiedMediaIdentity;
    private string lastNotifiedMediaTitle = "";
    private int lastNotifiedVideoWidth;
    private int lastNotifiedVideoHeight;
    private double lastNotifiedVideoFps = double.NaN;
    private FilmOutputObservation? lastNotifiedOutput;
    private string lastNotifiedCurrentUrl = "";
    private string lastNotifiedEngineVersion = "";
    private bool lastNotifiedIsTransitioning;
    private FastStartState lastNotifiedFastStartState;
    private bool favoriteDirty;
    private int persistedVolumePct = 100;
    public event System.ComponentModel.PropertyChangedEventHandler? PropertyChanged;
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
    private object debugSnapshot = new { hasSession = false, hasOutput = false, pending = false };
    internal string ExecutionError { get; private set; } = "";
    internal FilmSwitchFeedbackKind SwitchFeedbackKind { get => switchFeedbackKind; private set { if (switchFeedbackKind == value) return; switchFeedbackKind = value; Changed(nameof(SwitchFeedbackKind)); Changed(nameof(SwitchFeedbackText)); Changed(nameof(SwitchFeedbackCanCancel)); } }
    internal string SwitchFeedbackText => SwitchFeedbackKind switch { FilmSwitchFeedbackKind.Searching => "正在匹配片源", FilmSwitchFeedbackKind.Failed => switchFeedbackFailureText ?? "暂无匹配片源", FilmSwitchFeedbackKind.Succeeded => "换源成功", _ => "" };
    internal bool SwitchFeedbackCanCancel => SwitchFeedbackKind is FilmSwitchFeedbackKind.Searching or FilmSwitchFeedbackKind.Succeeded;
    private void ClearSwitchFeedback() { switchFeedbackLifetime?.Cancel(); switchFeedbackLifetime = null; pendingSwitchCancel = null; activeSwitchOrigin = null; switchUndoContext = null; switchFeedbackFailureText = null; SwitchFeedbackKind = FilmSwitchFeedbackKind.None; }
    private void ClearSwitchFeedbackVisual() { switchFeedbackLifetime?.Cancel(); switchFeedbackLifetime = null; switchFeedbackFailureText = null; SwitchFeedbackKind = FilmSwitchFeedbackKind.None; }
    private void ArmSwitchFeedbackClear(TimeSpan delay) { switchFeedbackLifetime?.Cancel(); var c = switchFeedbackLifetime = new CancellationTokenSource(); _ = Task.Run(async () => { try { await Task.Delay(delay, c.Token); await dispatcher.EnqueueAsync(ClearSwitchFeedback); } catch (OperationCanceledException) { } }); }
    private double rate = 1;
    // A user command after dispatch takes precedence over the pause value in that reply.
    private bool pauseCommandSinceDispatch;
    private string? aspect;
    private int progressQueued;
    private bool resumePlaybackAfterRuntime;

    private static FilmDetailCacheKey PresentationKey(FilmEntry entry)
    {
        var site = entry.SiteEntry;
        string siteEntryKey = site is null ? "" : string.Join("|", site.SourceKey, site.InstallationId ?? "", site.SiteKey ?? "", site.DetailId.GetRawText());
        return new(entry.TargetId, siteEntryKey, entry.Season, entry.Episode);
    }

    internal FilmPlaybackSnapshot? TryGetCachedPresentation(FilmEntry entry)
    {
        FilmDetailCacheKey key = PresentationKey(entry);
        if (!presentationCache.TryGetValue(key, out var cached)) return null;
        if (DateTimeOffset.UtcNow - cached.StoredAt >= TimeSpan.FromMinutes(30))
        {
            presentationCache.Remove(key);
            presentationCacheOrder.Remove(key);
            return null;
        }
        presentationCacheOrder.Remove(key);
        presentationCacheOrder.AddLast(key);
        return cached.Snapshot;
    }

    internal void RememberPresentation(FilmEntry entry, FilmPlaybackSnapshot value)
    {
        FilmDetailCacheKey key = PresentationKey(entry);
        presentationCache.Remove(key);
        presentationCacheOrder.Remove(key);
        presentationCache[key] = (value, DateTimeOffset.UtcNow);
        presentationCacheOrder.AddLast(key);
        while (presentationCache.Count > 24)
        {
            FilmDetailCacheKey oldest = presentationCacheOrder.First!.Value;
            presentationCacheOrder.RemoveFirst();
            presentationCache.Remove(oldest);
        }
    }

    internal void InvalidatePresentationCache(FilmEntry? entry = null)
    {
        if (entry is null)
        {
            presentationCache.Clear();
            presentationCacheOrder.Clear();
            return;
        }
        FilmDetailCacheKey key = PresentationKey(entry);
        presentationCache.Remove(key);
        presentationCacheOrder.Remove(key);
    }

    internal FilmPlaybackSession(FilmPlayback media, FilmSourceService sources,
        Func<CancellationToken, Task<RuntimeConnection>> capture, OwnerDispatcher dispatcher, FilmLibrary library, FilmPlaybackSettings business,
        FilmVideoDiskCache videoCache)
    {
        this.media = media;
        connectRuntime = (reconnect, token) => ConnectPlaybackRuntimeAsync(sources, capture, reconnect, token);
        this.library = library; this.business = business; this.videoCache = videoCache;
        library.Changed += FavoritesChanged;
        business.Player.Changed += OnPlayerSettingsChanged;
        media.StateChanged += OnNativeVolumeCheck;
        this.dispatcher = dispatcher;
        videoStage = new FilmVideoStage(media);
        media.StateChanged += MediaStateChangedHandler;
        media.ProgressChanged += MediaProgressChangedHandler;
        media.Failed += MediaFailed;
        media.Ended += MediaEnded;
        videoCache.CoverageChanged += OnCoverageChanged;
        videoCache.UpstreamSwapped += OnUpstreamSwapped;
        if (DebugLog.IsEnabled)
        {
            leaseRegistration = DebugLeaseRegistry.Register("film.playback_session", () =>
            {
                lock (debugStateGate) return debugSnapshot;
            });
        }
    }

    private void UpdateDebugSnapshot()
    {
        if (!DebugLog.IsEnabled) return;
        var snap = new
        {
            hasSession = HasSession,
            sessionId = snapshot?.SessionId.ToString(),
            hasOutput = HasOutput,
            ownsNativeMedia = OwnsNativeMedia,
            isPlaying = IsPlaying,
            isBuffering = IsBuffering,
            currentOccurrenceId = current?.OccurrenceId,
            pendingOccurrenceId = pending?.OccurrenceId,
            processingId = processingId.Length > 0 ? processingId : null,
            retainedPip = retainedWindow?.IsVisible == true,
            activeOperations = operations.Count,
            executionError = ExecutionError.Length > 0 ? ExecutionError : null,
            closed
        };
        lock (debugStateGate) debugSnapshot = snap;
    }

    internal event EventHandler<string>? OperationFailed;
    internal bool IsTransitioning => pending is not null || pendingPublication is not null;
    public FrameworkElement? MediaView => videoStage;
    internal FilmVideoStage VideoStage => videoStage;
    internal (double? AvgFrameIntervalMs, double? MaxFrameIntervalMs, ulong StutterFrameCount) FramePacingStats =>
        HasOutput ? media.ReadFramePacingStats() : (null, null, 0UL);
    internal int[] PreviewSlotDirections => media.GetPreviewSlotDirections();
    public double PlaybackProgress => DisplayPosition;
    public bool DesiredPlaying => !media.DesiredPaused;
    public bool IsPlaying => HasOutput && !MediaPaused;
    internal bool IsBuffering => HasOutput && media.IsBuffering;
    private Input? ActiveNativeInput =>
        current is { TerminalReported: false, DeferredTerminal: null } active && HoldsNativeScope(active) ? active
        : pending is { TerminalReported: false, DeferredTerminal: null } starting && HoldsNativeScope(starting) ? starting
        : null;
    public bool HasOutput => ActiveNativeInput is not null && media.HasOutput;
    public bool OwnsNativeMedia =>
        (current is { TerminalReported: false } active && HoldsNativeScope(active)) ||
        (pending is { TerminalReported: false } starting && HoldsNativeScope(starting));
    private bool HoldsNativeScope(Input input) => media.Identity == input.OccurrenceId;
    private bool MediaPaused => media.IsPaused;
    public double Position => HasOutput ? media.PositionSeconds : (current is { Started: true } input ? input.LastConfirmedPosition : 0);
    public double Duration => HasOutput ? media.DurationSeconds : 0;
    public double BufferedUntil
    {
        get
        {
            if (!HasOutput) return 0;
            double memory = media.BufferedUntilSeconds;
            if (ActiveNativeInput?.EntityId is not { } entityId || Duration <= 0) return memory;
            double? disk = videoCache.GetContiguousBufferedSeconds(entityId, Position, Duration);
            return Math.Min(Duration, disk is double value ? Math.Max(memory, value) : memory);
        }
    }
    internal int VideoWidth => HasOutput ? media.VideoWidth : 0;
    internal int VideoHeight => HasOutput ? media.VideoHeight : 0;
    internal double VideoFps => HasOutput ? media.VideoFps : 0;
    internal string CurrentUrl => HasOutput ? (ActiveNativeInput?.DisplayAddressOverride ?? media.CurrentDisplayAddress ?? media.CurrentAddress)?.AbsoluteUri ?? "" : "";
    internal bool IsTransportLoopback => HasOutput && media.CurrentAddress?.Host == "127.0.0.1";
    internal double DisplayPosition => HasOutput && (ProgressConfirmed || ActiveResumePreview is null) ? Position : ActiveResumePreview?.Position ?? Position;
    internal double DisplayDuration => HasOutput && (ProgressConfirmed || ActiveResumePreview is null) ? Duration : ActiveResumePreview?.Duration ?? Duration;
    internal bool ProgressConfirmed => (ActiveNativeInput ?? current)?.ProgressConfirmed == true;
    internal bool IsFastStartDisplay => current is { FastStartState: not FastStartState.None };
    internal string FastStartDisplaySourceLabel => IsFastStartDisplay ? current?.FastStartRecord?.SourceLabel ?? "" : "";
    internal string FastStartDisplayPan => IsFastStartDisplay ? current?.FastStartRecord?.PanProvider ?? "" : "";
    internal string FastStartDisplayQuality => IsFastStartDisplay ? current?.FastStartRecord?.QualityKey ?? "" : "";
    private (double Position, double Duration)? ActiveResumePreview => (snapshot ?? page?.Snapshot)?.Player.ResumePreview;
    private void OnUpstreamSwapped(string entityId, Uri address) => _ = dispatcher.EnqueueAsync(() =>
    {
        if (!address.IsLoopback && current is { IsLocalCenc: false } input && input.EntityId == entityId)
        { input.DisplayAddressOverride = address; Changed(nameof(CurrentUrl)); }
    });
    internal string EngineVersion => media.EngineVersion;
    public bool CanSeek => HasOutput && media.CanSeek;
    public bool IsMuted => media.IsMuted;
    internal FilmOutputObservation? Output => HasOutput ? media.Output : null;
    internal double Rate => rate;
    internal string? Aspect => aspect;
    internal FilmMediaTracks? Tracks => HasOutput ? media.Tracks : null;
    internal IReadOnlyList<FilmMediaChapter> MediaChapters => HasOutput ? media.Chapters : [];
    public int Volume { get => media.Volume; set => media.Volume = value; }
    internal bool CanRetainMedia => retainedWindow?.IsVisible == true && HasOutput;
    internal bool HasSession => snapshot is not null && rpc is not null && connection is { Revoked.IsCancellationRequested: false };
    internal string? MediaIdentity => ActiveNativeInput?.OccurrenceId ?? current?.OccurrenceId;
    internal string MediaTitle => ActiveNativeInput?.SourceInfo.Title ?? current?.SourceInfo.Title ?? snapshot?.Player.Current?.Title ?? "";

    private static bool SameOutputCapabilities(FilmOutputObservation? a, FilmOutputObservation? b) =>
        (a is null && b is null) ||
        (a is not null && b is not null &&
         a.NativeHdr == b.NativeHdr &&
         a.ToneMapped == b.ToneMapped &&
         a.DolbyVision == b.DolbyVision &&
         a.HardwareDecoding == b.HardwareDecoding &&
         a.AudioDegraded == b.AudioDegraded);

    private void NotifyMedia(bool stateChanged = true)
    {
        double currentPos = Position;
        double currentDur = Duration;
        double displayPos = DisplayPosition;
        double displayDur = DisplayDuration;
        double bufferedFrac = BufferedFraction;
        bool confirmed = ProgressConfirmed;
        bool skipIntro = SkipIntroVisible;
        bool skipOutro = SkipOutroVisible;
        string progressLabel = ProgressLabel;

        SyncChapters(MediaChapters, currentPos);

        bool posChanged = currentPos != lastNotifiedPosition;
        bool durChanged = currentDur != lastNotifiedDuration;
        bool displayPosChanged = displayPos != lastNotifiedDisplayPosition;
        bool displayDurChanged = displayDur != lastNotifiedDisplayDuration;
        bool bufferedChanged = bufferedFrac != lastNotifiedBufferedFraction;
        bool confirmedChanged = confirmed != lastNotifiedProgressConfirmed;
        bool skipIntroChanged = skipIntro != lastNotifiedSkipIntro;
        bool skipOutroChanged = skipOutro != lastNotifiedSkipOutro;
        bool labelChanged = !string.Equals(progressLabel, lastNotifiedProgressLabel, StringComparison.Ordinal);
        bool progressChanged = displayPosChanged || displayDurChanged || bufferedChanged ||
            confirmedChanged || skipIntroChanged || skipOutroChanged;

        if (posChanged) { lastNotifiedPosition = currentPos; Changed(nameof(Position)); }
        if (durChanged) { lastNotifiedDuration = currentDur; Changed(nameof(Duration)); }
        if (displayPosChanged) { lastNotifiedDisplayPosition = displayPos; Changed(nameof(DisplayPosition)); }
        if (displayDurChanged) { lastNotifiedDisplayDuration = displayDur; Changed(nameof(DisplayDuration)); }
        if (confirmedChanged) { lastNotifiedProgressConfirmed = confirmed; Changed(nameof(ProgressConfirmed)); }
        if (bufferedChanged) { lastNotifiedBufferedFraction = bufferedFrac; Changed(nameof(BufferedFraction)); }
        if (labelChanged) { lastNotifiedProgressLabel = progressLabel; Changed(nameof(ProgressLabel)); }
        if (skipIntroChanged) { lastNotifiedSkipIntro = skipIntro; Changed(nameof(SkipIntroVisible)); }
        if (skipOutroChanged) { lastNotifiedSkipOutro = skipOutro; Changed(nameof(SkipOutroVisible)); }
        if (progressChanged)
        {
            lastProgressNotifyTick = Environment.TickCount64;
            Changed(nameof(PlaybackProgress));
        }

        if (stateChanged)
        {
            var currentTracks = Tracks;
            bool tracksChanged = !ReferenceEquals(projectedTracks, currentTracks);
            SyncTracks(currentTracks);

            bool isPlaying = IsPlaying;
            bool isBuffering = IsBuffering;
            bool hasOutput = HasOutput;
            bool ownsNativeMedia = OwnsNativeMedia;
            bool canSeek = CanSeek;
            bool isMuted = IsMuted;
            int vol = Volume;
            double playRate = PlaybackRate;
            string? playAspect = PlaybackAspect;
            string? mediaId = MediaIdentity;
            string mediaTitle = MediaTitle;
            int vw = VideoWidth;
            int vh = VideoHeight;
            double vfps = VideoFps;
            var obs = Output;
            string url = CurrentUrl;
            string eng = EngineVersion;
            bool transitioning = IsTransitioning;
            FastStartState fastStart = current?.FastStartState ?? FastStartState.None;

            bool init = !mediaStateInitialized;
            bool anyStateChanged = init || tracksChanged;

            if (init || isPlaying != lastNotifiedIsPlaying) { lastNotifiedIsPlaying = isPlaying; anyStateChanged = true; Changed(nameof(IsPlaying)); }
            if (init || isBuffering != lastNotifiedIsBuffering) { lastNotifiedIsBuffering = isBuffering; anyStateChanged = true; Changed(nameof(IsBuffering)); }
            if (init || hasOutput != lastNotifiedHasOutput) { lastNotifiedHasOutput = hasOutput; anyStateChanged = true; Changed(nameof(HasOutput)); Changed(nameof(NoOutput)); }
            if (init || ownsNativeMedia != lastNotifiedOwnsNativeMedia) { lastNotifiedOwnsNativeMedia = ownsNativeMedia; anyStateChanged = true; Changed(nameof(OwnsNativeMedia)); }
            if (init || canSeek != lastNotifiedCanSeek) { lastNotifiedCanSeek = canSeek; anyStateChanged = true; Changed(nameof(CanSeek)); }
            if (init || isMuted != lastNotifiedIsMuted) { lastNotifiedIsMuted = isMuted; anyStateChanged = true; Changed(nameof(IsMuted)); }
            if (init || vol != lastNotifiedVolume) { lastNotifiedVolume = vol; anyStateChanged = true; Changed(nameof(Volume)); }
            if (init || playRate != lastNotifiedPlaybackRate) { lastNotifiedPlaybackRate = playRate; anyStateChanged = true; Changed(nameof(PlaybackRate)); }
            if (init || !string.Equals(playAspect, lastNotifiedPlaybackAspect, StringComparison.Ordinal)) { lastNotifiedPlaybackAspect = playAspect; anyStateChanged = true; Changed(nameof(PlaybackAspect)); }
            if (init || !string.Equals(mediaId, lastNotifiedMediaIdentity, StringComparison.Ordinal)) { lastNotifiedMediaIdentity = mediaId; anyStateChanged = true; Changed(nameof(MediaIdentity)); }
            if (init || !string.Equals(mediaTitle, lastNotifiedMediaTitle, StringComparison.Ordinal)) { lastNotifiedMediaTitle = mediaTitle; anyStateChanged = true; Changed(nameof(MediaTitle)); }
            if (init || vw != lastNotifiedVideoWidth) { lastNotifiedVideoWidth = vw; anyStateChanged = true; Changed(nameof(VideoWidth)); }
            if (init || vh != lastNotifiedVideoHeight) { lastNotifiedVideoHeight = vh; anyStateChanged = true; Changed(nameof(VideoHeight)); }
            if (init || vfps != lastNotifiedVideoFps) { lastNotifiedVideoFps = vfps; anyStateChanged = true; Changed(nameof(VideoFps)); }
            if (init || !SameOutputCapabilities(obs, lastNotifiedOutput)) { lastNotifiedOutput = obs; anyStateChanged = true; Changed(nameof(Output)); }
            if (init || !string.Equals(url, lastNotifiedCurrentUrl, StringComparison.Ordinal)) { lastNotifiedCurrentUrl = url; anyStateChanged = true; Changed(nameof(CurrentUrl)); }
            if (init || !string.Equals(eng, lastNotifiedEngineVersion, StringComparison.Ordinal)) { lastNotifiedEngineVersion = eng; anyStateChanged = true; Changed(nameof(EngineVersion)); }
            if (init || transitioning != lastNotifiedIsTransitioning) { lastNotifiedIsTransitioning = transitioning; anyStateChanged = true; }
            if (init || fastStart != lastNotifiedFastStartState) { lastNotifiedFastStartState = fastStart; anyStateChanged = true; }

            if (anyStateChanged)
            {
                mediaStateInitialized = true;
                lastDebugSnapshotTick = Environment.TickCount64;
                UpdateDebugSnapshot();
                page?.NotifySessionState();
                Changed(nameof(PlaybackMedia));
            }
            return;
        }
        if (DebugLog.IsEnabled)
        {
            long now = Environment.TickCount64;
            if (now - lastDebugSnapshotTick >= 1000)
            {
                lastDebugSnapshotTick = now;
                UpdateDebugSnapshot();
            }
        }
    }

    private void SetExecutionError(string code)
    {
        if (ExecutionError == code) return;
        ExecutionError = code;
        Changed(nameof(ExecutionError));
        page?.NotifyExecutionError();
    }

    internal void RequirePage(FilmPlaybackPage value)
    {
        if (!IsCurrentPage(value) || !HasSession) throw new FilmPlaybackException("STALE_SESSION");
    }

    internal bool IsCurrentPage(FilmPlaybackPage value) => ReferenceEquals(page, value) && !closed && closing is null;

    internal bool IsOpeningPage(FilmPlaybackPage value) =>
        opening is not null && openRequest is { } request && ReferenceEquals(request.Page, value);

    internal FilmPlaybackSnapshot? SnapshotFor(FilmPlaybackPage value) => IsCurrentPage(value) ? snapshot : null;

    internal void RetainOwner(FilmPlaybackPage value, MeowFilm.Desktop.DesktopWindow? owner)
    {
        if (!ReferenceEquals(page, value)) return;
        if (owner is not null) RequirePage(value);
        if (owner is not null && (!owner.IsVisible || !HasOutput))
            throw new FilmPlaybackException("INVALID_REQUEST");
        retainedWindow = owner;
    }

    internal Task EndRetainedOwnerAsync(FilmPlaybackPage value) =>
        ReferenceEquals(page, value) && !presenting && !CanRetainMedia ? CloseSessionAsync() : Task.CompletedTask;

    internal Task OpenAsync(FilmPlaybackPage targetPage, object openParameters, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (closed) throw new FilmPlaybackException("CLOSED");
        var ownedParameters = FilmJson.Encode(openParameters);
        openRequest = new(targetPage, ownedParameters);
        var retirement = CloseSessionAsync();
        sessionOwner = openRequest;
        var owner = sessionOwner;
        DebugLog.Info(DebugCategories.FilmPlayback, "session", "session.open",
            new { owner = owner?.Page.NavigationIdentity, targetId = targetPage.TargetId, keyword = targetPage.Entry.Keyword });
        return Track(PrepareAsync(targetPage, ownedParameters, token, retirement, owner, reconnect: false));
    }

    private async Task PrepareAsync(FilmPlaybackPage targetPage, JsonElement parameters, CancellationToken token,
        Task retirement, SessionRequest? owner, bool reconnect)
    {
        using var preparation = CancellationTokenSource.CreateLinkedTokenSource(token);
        opening = preparation;
        try { await OpenCoreAsync(targetPage, parameters, preparation.Token, retirement, owner, reconnect); }
        catch (OperationCanceledException) when (preparation.IsCancellationRequested &&
            !token.IsCancellationRequested && !ReferenceEquals(owner, sessionOwner)) { }
        finally { if (ReferenceEquals(opening, preparation)) opening = null; }
    }

    private async Task OpenCoreAsync(FilmPlaybackPage targetPage, JsonElement openParameters, CancellationToken token,
        Task retirement, SessionRequest? owner, bool reconnect)
    {
        await retirement;
        token.ThrowIfCancellationRequested();
        try
        {
            if (!ReferenceEquals(owner, sessionOwner) || closed) return;
            if (!reconnect)
            {
                rate = PlayerSettings.DefaultRate;
                pauseCommandSinceDispatch = false;
                if (!ReferenceEquals(page, targetPage)) SetPauseIntent(false);
            }
            page = targetPage; presenting = true;
            var captured = await connectRuntime(reconnect, token);
            captured.Revoked.ThrowIfCancellationRequested();
            token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(owner, sessionOwner) || closed) return;
            var client = new Transport(captured.Client);
            var opened = new FilmPlaybackSnapshot(await client.CallAsync("session.open", openParameters, captured.Revoked));
            if (!ReferenceEquals(owner, sessionOwner) || token.IsCancellationRequested || closed)
            {
                if (!captured.Revoked.IsCancellationRequested &&
                    !(snapshot?.SessionId == opened.SessionId && activeAttachmentId == opened.AttachmentId))
                    await client.ReleaseAsync(opened.SessionId, attachmentId: opened.AttachmentId, token: captured.Revoked);
                token.ThrowIfCancellationRequested();
                return;
            }
            activeAttachmentId = opened.AttachmentId;
            connection = captured;
            rpc = client;
            runtimeRevoke.Dispose();
            runtimeRevoke = captured.Revoked.Register(() =>
            {
                if (!dispatcher.IsClosing)
                    _ = dispatcher.EnqueueAsync(new Action(() =>
                    {
                        if (ReferenceEquals(owner, sessionOwner))
                        {
                            DebugLog.Warn(DebugCategories.FilmPlayback, "session", "runtime.revoked", new { owner = owner?.Page.NavigationIdentity });
                            if (pending is { } pendingInput)
                                resumePlaybackAfterRuntime = !pendingInput.RuntimeIndependent;
                            else if (current is { RuntimeIndependent: false } active)
                            {
                                if (active.Started) pendingRuntimeRecovery = Snapshot(active, MediaPaused);
                                resumePlaybackAfterRuntime = true;
                            }
                            else if (current is null && playbackRequest is not null)
                                resumePlaybackAfterRuntime = true;
                        }
                    }));
            });
            DebugLog.Info(DebugCategories.FilmPlayback, "session", "session.opened",
                new { owner = owner?.Page.NavigationIdentity, sessionId = opened.SessionId, sequence = opened.Sequence,
                    targetId = opened.TargetId, kind = opened.Work.Kind, reconnect });
            if (FilmJson.Bool(openParameters, "restoreOnly") && !HasOutput && !pauseCommandSinceDispatch && opened.Player.Current is { } restored)
                SetPauseIntent(restored.Paused);
            bool preserveExistingPresentation = reconnect || FilmJson.Bool(openParameters, "restoreOnly");
            Apply(opened, replaceSession: reconnect, preserveExistingPresentation: preserveExistingPresentation);
            if (reconnect && ExecutionError.Length > 0 && (HasOutput || current is null))
                SetExecutionError("");
            StartObserving();
            UpdateDebugSnapshot();
            if (!FilmJson.Bool(openParameters, "restoreOnly") && targetPage.CanPlay)
            {
                SetPauseIntent(false);
                _ = Track(PlayAsync(targetPage, startFresh: true));
            }
        }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "session", "session.open.failed",
                new { owner = owner?.Page.NavigationIdentity, code = Code(error), reconnect }, error: error);
            if (!reconnect && ReferenceEquals(owner, sessionOwner)) targetPage.SetConnectionError(Code(error));
            throw;
        }
    }

    private void StartObserving()
    {
        if (rpc is null || snapshot is null || connection is null || observing is { IsCompleted: false }) return;
        observation?.Dispose();
        observation = CancellationTokenSource.CreateLinkedTokenSource(connection.Revoked);
        observing = ObserveAsync(rpc, snapshot.SessionId, snapshot.Sequence, sessionOwner, observation.Token);
    }

    private async Task ObserveAsync(Transport client, Guid id, long after, SessionRequest? owner, CancellationToken token)
    {
        try
        {
            await foreach (var next in client.ObserveAsync(id, after, token))
            {
                if (token.IsCancellationRequested || !ReferenceEquals(owner, sessionOwner)) break;
                Apply(next);
            }
            if (!token.IsCancellationRequested && ReferenceEquals(owner, sessionOwner))
            {
                DebugLog.Warn(DebugCategories.FilmPlayback, "session", "observe.disconnected", new { owner = owner?.Page.NavigationIdentity, sessionId = id });
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
        }
        catch (Exception error)
        {
            if (ReferenceEquals(owner, sessionOwner))
            {
                DebugLog.Warn(DebugCategories.FilmPlayback, "session", "observe.failed",
                    new { owner = owner?.Page.NavigationIdentity, sessionId = id, code = Code(error) }, error: error);
            }
        }
    }

    internal async Task ReconnectAsync(CancellationToken token = default)
    {
        if (!HasSession)
        {
            token.ThrowIfCancellationRequested();
            if (openRequest is not { } request || closed) throw new FilmPlaybackException("STALE_SESSION");
            DebugLog.Info(DebugCategories.FilmPlayback, "session", "session.reconnect.reopen",
                new { targetId = request.Page.TargetId });
            var restore = JsonNode.Parse(request.Parameters.GetRawText())!.AsObject();
            restore["restoreOnly"] = true;
            restore.Remove("searchReference");
            if (snapshot is { } retained && retained.Hydrate.ValueKind == JsonValueKind.Object)
            {
                var hydrate = JsonNode.Parse(retained.Hydrate.GetRawText())!.AsObject();
                if (pendingRuntimeRecovery is { } recovery)
                {
                    var sourceFilter = new JsonObject
                    {
                        ["sourceKey"] = recovery.SourceInfo.SourceKey,
                        ["detailId"] = JsonNode.Parse(recovery.SourceInfo.DetailId.GetRawText())
                    };
                    if (recovery.SourceInfo.LineId.ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined))
                        sourceFilter["lineId"] = JsonNode.Parse(recovery.SourceInfo.LineId.GetRawText());
                    var playIntent = hydrate["playIntent"] as JsonObject ?? new JsonObject();
                    playIntent["sourceFilter"] = sourceFilter;
                    hydrate["playIntent"] = playIntent;
                    hydrate["affinity"] = sourceFilter.DeepClone();
                    hydrate["position"] = recovery.Position;
                    hydrate["paused"] = recovery.Paused;
                }
                else if (HasOutput)
                {
                    hydrate["position"] = Position;
                    hydrate["paused"] = MediaPaused;
                }
                restore["hydrate"] = hydrate;
            }
            var hydratedRequest = new SessionRequest(request.Page, JsonSerializer.SerializeToElement(restore, FilmJson.Options));
            openRequest = hydratedRequest;
            var reopeningOwner = sessionOwner ?? hydratedRequest;
            sessionOwner = reopeningOwner;
            var priorObservation = observation;
            var priorObserving = observing;
            if (priorObservation is not null) await priorObservation.CancelAsync();
            if (priorObserving is not null) await priorObserving;
            if (closed || closing is not null || !ReferenceEquals(sessionOwner, reopeningOwner))
                throw new FilmPlaybackException("STALE_SESSION");
            runtimeRevoke.Dispose();
            priorObservation?.Dispose();
            observation = null;
            observing = null;
            activeAttachmentId = null;
            rpc = null;
            connection = null;
            var retirement = Task.CompletedTask;
            await Track(PrepareAsync(hydratedRequest.Page, hydratedRequest.Parameters, token, retirement, reopeningOwner,
                reconnect: true), notifyError: false);
            return;
        }
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var state = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        var activeConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        SessionRequest? owner = sessionOwner;
        DebugLog.Info(DebugCategories.FilmPlayback, "session", "session.reconnect",
            new { owner = owner?.Page.NavigationIdentity, sessionId = state.SessionId });
        var oldObservation = observation; var oldObserving = observing;
        if (oldObservation is not null) await oldObservation.CancelAsync();
        if (oldObserving is not null) await oldObserving;
        FilmPlaybackSnapshot latest;
        try
        {
            latest = new FilmPlaybackSnapshot(await client.CallAsync("session.snapshot",
                new { sessionId = state.SessionId.ToString() }, activeConnection.Revoked));
        }
        catch (Exception error) when (Code(error) == "SESSION_NOT_FOUND" && ReferenceEquals(rpc, client))
        {
            rpc = null;
            await ReconnectAsync(token);
            return;
        }
        if (!ReferenceEquals(owner, sessionOwner) || closing is not null) throw new FilmPlaybackException("STALE_SESSION");
        page?.SetConnectionError("");
        Apply(latest);
        if (ExecutionError.Length > 0)
        {
            if (!ReferenceEquals(owner, sessionOwner)) throw new FilmPlaybackException("STALE_SESSION");
            if (HasOutput || current is null)
                SetExecutionError("");
        }
        StartObserving();
    }

    internal Task PrepareRuntimeRecoveryAsync()
    {
        InvalidatePresentationCache();
        if (pending is { } pendingInput)
            resumePlaybackAfterRuntime = !pendingInput.RuntimeIndependent;
        else if (current is { RuntimeIndependent: false })
        {
            if (current.Started) pendingRuntimeRecovery = Snapshot(current, MediaPaused);
            resumePlaybackAfterRuntime = true;
        }
        else if (current is null && playbackRequest is not null)
            resumePlaybackAfterRuntime = true;
        return Task.CompletedTask;
    }

    internal Task ResumePresentationAsync()
    {
        presenting = true;
        if (snapshot is null || (rpc is null && openRequest is null)) return Task.CompletedTask;
        return ResumeCoreAsync();

        async Task ResumeCoreAsync()
        {
            if (observing is not { IsCompleted: false }) await ReconnectAsync();
        }
    }

    private bool ConsumePendingSwitchCancel(FilmPlaybackSnapshot next, bool final = false)
    {
        if (pendingSwitchCancel is not { } cancel) return false;
        if (next.Player.Current is { } currentSnapshot)
        {
            if (currentSnapshot.OccurrenceId == cancel.PreviousOccurrenceId && next.Stage == "playing")
            {
                pendingSwitchCancel = null; SwitchFeedbackKind = FilmSwitchFeedbackKind.None; return true;
            }
            if (currentSnapshot.OccurrenceId != cancel.PreviousOccurrenceId)
            {
                pendingSwitchCancel = null;
                _ = DispatchUndoSwitchAsync(cancel.PreviousCandidateId, cancel.PreviousPosition);
                return true;
            }
            return false;
        }
        if (final)
        {
            pendingSwitchCancel = null;
            _ = DispatchUndoSwitchAsync(cancel.PreviousCandidateId, cancel.PreviousPosition);
            return true;
        }
        return false;
    }

    private static bool IsPureProgressSnapshot(FilmPlaybackSnapshot previous, FilmPlaybackSnapshot next, bool ignoreResumePreview)
    {
        if (next.SessionId != previous.SessionId ||
            next.TargetId != previous.TargetId ||
            next.EntryResolution != previous.EntryResolution ||
            next.Stage != previous.Stage ||
            next.Error != previous.Error ||
            next.ErrorStage != previous.ErrorStage ||
            next.ReportError != previous.ReportError ||
            next.NoSources != previous.NoSources ||
            next.SourcesPending != previous.SourcesPending)
            return false;

        var oldP = previous.Player;
        var newP = next.Player;
        if ((oldP.ShortVideo, oldP.ActiveSeason, oldP.ActiveEpisode, oldP.CanPrevious, oldP.CanNext,
             oldP.CanSwitchSource, oldP.CanAutoSwitch, oldP.CanBlockSource, oldP.ActiveSourceLabel,
             oldP.ActiveEpisodeLabel, oldP.ActiveQuality, oldP.ActivePan, oldP.Mode, oldP.CanRetry,
             oldP.ConstraintAction, oldP.ConstraintProvider, oldP.ConstraintQuality) !=
            (newP.ShortVideo, newP.ActiveSeason, newP.ActiveEpisode, newP.CanPrevious, newP.CanNext,
             newP.CanSwitchSource, newP.CanAutoSwitch, newP.CanBlockSource, newP.ActiveSourceLabel,
             newP.ActiveEpisodeLabel, newP.ActiveQuality, newP.ActivePan, newP.Mode, newP.CanRetry,
             newP.ConstraintAction, newP.ConstraintProvider, newP.ConstraintQuality))
            return false;
        if (!ignoreResumePreview && oldP.ResumePreview != newP.ResumePreview) return false;
        if (!oldP.AvailableQualities.SequenceEqual(newP.AvailableQualities) ||
            !oldP.AvailablePans.SequenceEqual(newP.AvailablePans))
            return false;

        var oldC = oldP.Current;
        var newC = newP.Current;
        if (oldC is null != newC is null) return false;
        if (oldC is not null && newC is not null &&
            (oldC.OccurrenceId != newC.OccurrenceId || oldC.CandidateId != newC.CandidateId ||
             oldC.Title != newC.Title || oldC.Season != newC.Season || oldC.Episode != newC.Episode ||
             oldC.GlobalEpisode != newC.GlobalEpisode || oldC.EpisodeLabel != newC.EpisodeLabel ||
             oldC.SourceLabel != newC.SourceLabel || oldC.Quality != newC.Quality ||
             oldC.Provider != newC.Provider || oldC.SiteLabel != newC.SiteLabel ||
             oldC.LineLabel != newC.LineLabel || oldC.Path != newC.Path ||
             oldC.FileName != newC.FileName || oldC.MediaError != newC.MediaError))
            return false;

        return previous.Work.SameContent(next.Work) &&
            previous.SourceMenu.SameContent(next.SourceMenu) &&
            previous.LineMenu.SameContent(next.LineMenu) &&
            previous.Directory.SameContent(next.Directory);
    }

    private void Apply(FilmPlaybackSnapshot next, bool replaceSession = false, bool preserveExistingPresentation = false)
    {
        var previous = snapshot;
        if (previous is not null &&
            ((!replaceSession && next.SessionId != previous.SessionId) ||
             (next.SessionId == previous.SessionId && next.Sequence <= previous.Sequence))) return;
        snapshot = next;
        bool consumedPendingSwitchCancel = ConsumePendingSwitchCancel(next);
        bool mustStopActive = !consumedPendingSwitchCancel && current is { FastStartState: FastStartState.None } active &&
            !IsTransitioning && next.Player.Current?.OccurrenceId != active.RuntimeOccurrenceId &&
            !(active.RuntimeIndependent && next.Player.Current is null) &&
            !(previous?.Player.Current?.OccurrenceId == next.Player.Current?.OccurrenceId && next.Player.Current is not null);
        if (!replaceSession && previous is not null && !consumedPendingSwitchCancel && !mustStopActive &&
            !resumePlaybackAfterRuntime &&
            IsPureProgressSnapshot(previous, next, ignoreResumePreview: HasOutput && current?.ProgressConfirmed == true))
        {
            if (next.Player.ShortVideo) ConsiderShortVideoPrewarm();
            DebugLog.Debug(DebugCategories.FilmPlayback, "session", "session.snapshot",
                new { sessionId = next.SessionId, sequence = next.Sequence, stage = next.Stage,
                    occurrenceId = next.Player.Current?.OccurrenceId, candidateId = next.Player.Current?.CandidateId });
            NotifyMedia(stateChanged: false);
            return;
        }
        string error = DisplayError(next);
        string previousError = previous is not null ? DisplayError(previous) : "";
        bool recoveredFromNoSources = previous is { NoSources: true } && !next.NoSources;
        bool leavingShortVideo = previous?.Player.ShortVideo == true && !next.Player.ShortVideo;
        media.SetShortVideoEnabled(next.Player.ShortVideo);
        if (!next.Player.ShortVideo) videoStage.SetShortVideoMode(false);
        if (leavingShortVideo) ExitShortVideoSession(next.SessionId);
        if (mustStopActive && current is { } stoppingActive)
        {
            progressDirty = false;
            if (stoppingActive.Started) pendingRuntimeRecovery = Snapshot(stoppingActive, MediaPaused);
            StopCurrentNativeOutput();
        }
        page?.Apply(next, preserveExistingPresentation: preserveExistingPresentation);
        if (next.Player.ShortVideo) ConsiderShortVideoPrewarm();
        page?.SetConnectionError("");
        if (recoveredFromNoSources) notifiedResolveError = "";
        if (resumePlaybackAfterRuntime && page is { CanPlay: true } restorePage && !HasOutput)
        {
            resumePlaybackAfterRuntime = false;
            if (pendingRuntimeRecovery is { } recovery)
            { pendingRuntimeRecovery = null; _ = Track(RecoverCommittedFailureAsync(restorePage, recovery, isRuntimeRebind: true, failureCode: null), notifyError: false); }
            else _ = Track(PlayAsync(restorePage), notifyError: false);
        }
        else if (recoveredFromNoSources && presenting && !HasOutput && !IsTransitioning && DesiredPlaying &&
            page is { CanPlay: true } activePage &&
            !(openRequest is { } req && FilmJson.Bool(req.Parameters, "restoreOnly")))
        {
            _ = Track(PlayAsync(activePage), notifyError: false);
        }
        DebugLog.Debug(DebugCategories.FilmPlayback, "session", "session.snapshot",
            new { sessionId = next.SessionId, sequence = next.Sequence, stage = next.Stage,
                occurrenceId = next.Player.Current?.OccurrenceId, candidateId = next.Player.Current?.CandidateId });
        if (error.Length > 0 && error != previousError && error != notifiedResolveError &&
            (page is null || !IsOverlayPresentingPlaybackError(page)))
        {
            notifiedResolveError = error;
            OperationFailed?.Invoke(this, error);
        }
        NotifyMedia();
    }

    private static string DisplayError(FilmPlaybackSnapshot value)
    {
        if (value.NoSources || value.Error == "NO_VIDEO_SOURCES") return "";
        string error = value.ErrorStage is "prepare" or "playback" && value.Error.Length > 0 ? value.Error
            : value.Directory.Error.Length > 0 ? value.Directory.Error
            : value.Error;
        return FilmPlaybackError.IsCancelled(error) ? "" : error;
    }

    public async Task PreemptAsync()
    {
        if (dispatcher.HasThreadAccess) { await StopNativeAsync(); return; }
        if (dispatcher.IsClosing) return;
        await dispatcher.EnqueueAsync(() => StopNativeAsync()).ConfigureAwait(false);
    }

    private async Task<bool> StopNativeAsync(SessionRequest? expectedOwner = null,
        IReadOnlyDictionary<string, object?>? expectedRequest = null)
    {
        if (expectedOwner is not null &&
            (!ReferenceEquals(expectedOwner, sessionOwner) || !ReferenceEquals(expectedRequest, playbackRequest))) return false;
        pendingPublication?.Cancel();
        await nativeTransition;
        if (expectedOwner is not null &&
            (!ReferenceEquals(expectedOwner, sessionOwner) || !ReferenceEquals(expectedRequest, playbackRequest))) return false;
        if (current is { Started: true } active && media.Identity == active.OccurrenceId)
        {
            try { await FlushProgressAsync(); } catch (Exception error) { DebugLog.Warn(DebugCategories.FilmPlayback, "session", "preempt.progress_failed", error: error); }
            await media.SetPausedAsync(active.OccurrenceId, true);
            await media.StopAsync(active.OccurrenceId);
        }
        SetCurrentInput(null);
        pending = null;
        NotifyMedia();
        return true;
    }

    private void StopNativeOutput()
    {
        pendingPublication?.Cancel();
        StopCurrentNativeOutput();
    }

    private void StopCurrentNativeOutput()
    {
        if (current is { } active && media.Identity == active.OccurrenceId)
        {
            var prior = nativeTransition;
            var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            nativeTransition = completion.Task;
            _ = StopCurrentCoreAsync(prior, active.OccurrenceId, completion);
        }
        SetCurrentInput(null);
        pending = null;
        NotifyMedia();
    }

    private async Task StopCurrentCoreAsync(Task prior, string occurrenceId, TaskCompletionSource completion)
    {
        try
        {
            await prior;
            await media.StopAsync(occurrenceId);
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "session", "stop_current.failed",
                new { occurrenceId, code = Code(error) }, error: error);
        }
        finally { completion.TrySetResult(); }
    }

    internal async Task LeaveAsync(bool retainedOwner)
    {
        presenting = false;
        CancelShortVideoPrefetch();
        observation?.Cancel();
        if (retainedOwner && CanRetainMedia && HasOutput)
        {
            var state = snapshot;
            var client = rpc;
            var activeConnection = connection;
            if (state is not null && client is not null && activeConnection is not null &&
                !activeConnection.Revoked.IsCancellationRequested)
                await client.ReleaseAsync(state.SessionId, keepMedia: true, token: activeConnection.Revoked, attachmentId: activeAttachmentId);
            return;
        }
        await CloseSessionAsync();
    }

    internal Task CloseSessionAsync()
    {
        ClearSwitchFeedback();
        sessionOwner = null; playbackRequest = null; notifiedResolveError = "";
        pendingPublication?.Cancel();
        observation?.Cancel();
        if (closing is not null) return closing;
        string? closingAttachmentId = activeAttachmentId;
        activeAttachmentId = null;
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        closing = completion.Task;
        NotifyMedia();
        _ = FinishAsync();
        return completion.Task;

        async Task FinishAsync()
        {
            try
            {
                await CloseCoreAsync(closingAttachmentId);
                closing = null;
                completion.TrySetResult();
            }
            catch (Exception error)
            {
                closing = null;
                completion.TrySetException(error);
            }
        }
    }

    private async Task CloseCoreAsync(string? closingAttachmentId)
    {
        if (snapshot is { } shortVideoState) ExitShortVideoSession(shortVideoState.SessionId);
        media.SetShortVideoEnabled(false);
        videoStage.SetShortVideoMode(false);
        Exception? failure = null;
        async Task Drain(Task work)
        {
            try { await work; } catch (Exception error) { failure ??= error; }
        }
        async Task ReleaseRuntime(Func<Task> action)
        {
            if (connection?.Revoked.IsCancellationRequested == true) return;
            try { await action(); }
            catch (Exception error) when (connection?.Revoked.IsCancellationRequested == true &&
                Code(error) is "CLOSED" or "CANCELLED") { }
            catch (Exception error) { failure ??= error; }
        }
        if (observation is not null) await Drain(observation.CancelAsync());
        if (observing is not null) await Drain(observing);
        await nativeTransition;
        await control.WaitAsync();
        try
        {
            if (DebugLog.IsEnabled && snapshot is { } closingSnap)
                DebugLog.Info(DebugCategories.FilmPlayback, "session", "session.close",
                    new { sessionId = closingSnap.SessionId.ToString(), hadOutput = current is not null });
            await ReleaseRuntime(FlushProgressAsync);
            await DrainProgressAsync();
            if (current is { } active && media.Identity == active.OccurrenceId) await Drain(media.StopAsync(active.OccurrenceId));
            if (snapshot is { } state && rpc is { } client && connection is { } activeConnection)
                await ReleaseRuntime(() => client.ReleaseAsync(state.SessionId, token: activeConnection.Revoked, attachmentId: closingAttachmentId));
            pending = null; SetCurrentInput(null); processingId = "";
            snapshot = null; rpc = null; connection = null; retainedWindow = null; presenting = false;
            page?.ExecutionEnded();
            aspect = null;
            runtimeRevoke.Dispose();
            pendingPublication = null;
            observation?.Dispose(); observation = null; observing = null;
            NotifyMedia();
            if (failure is not null) throw failure;
            SetExecutionError("");
        }
        finally { control.Release(); }
    }

    private Task Track(Task task, bool notifyError = true)
    {
        var owner = sessionOwner;
        var work = RecoverMissingAsync(task, owner, rpc);
        operations.Add(work);
        _ = SettleAsync(work, notifyError, owner);
        return work;
    }
    private async Task RecoverMissingAsync(Task task, SessionRequest? owner, Transport? client)
    {
        try { await task; }
        catch (Exception error) when (Code(error) == "SESSION_NOT_FOUND" && client is not null)
        {
            if (IsInactiveOwner(owner) || !ReferenceEquals(client, rpc) || opening is not null) return;
            rpc = null;
            await ReconnectAsync();
        }
    }
    private async Task SettleAsync(Task task, bool notifyError, SessionRequest? owner)
    {
        try { await task; }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            string code = Code(error);
            if (closed || IsInactiveOwner(owner) && (IsStaleOrCancelled(code) || code is "CLOSED" or "DISCONNECTED")) return;
            if (notifyError && !FilmPlaybackError.IsCancelled(code)) OperationFailed?.Invoke(this, code);
        }
        finally { operations.Remove(task); UpdateDebugSnapshot(); }
    }

    private static string Code(Exception error) => error switch
    {
        FilmPlaybackException film => film.Code,
        FilmSourceException source => source.Code,
        PlaybackException native => native.Code,
        BridgeException bridge => bridge.Code,
        OperationCanceledException => "CANCELLED",
        _ => "FAILED"
    };

    private bool IsInactiveOwner(SessionRequest? owner) =>
        !ReferenceEquals(owner, sessionOwner) || closing is not null || !presenting;
    private static bool IsStaleOrCancelled(string code) => code is "STALE_SESSION" or "CANCELLED" or "MEDIA_CANCELLED";

    internal static bool IsLocalPlaybackFailure(string code) => code is
        PlaybackError.CommandFailed or PlaybackError.FilmRenderFailed or PlaybackError.FilmDeviceLost or
        PlaybackError.FilmAudioFailed or PlaybackError.AudioDeviceUnavailable or PlaybackError.NativeUnavailable or
        PlaybackError.Disposed or PlaybackError.DispatcherUnavailable or PlaybackError.WrongThread or
        PlaybackError.InvalidRate or PlaybackError.InvalidSeek or PlaybackError.TrackSelectionFailed or
        PlaybackError.TrackMetadataInvalid or PlaybackError.NotSeekable or PlaybackError.ReleaseFailed;

    public ValueTask DisposeAsync() => new(disposal ??= DisposeCoreAsync());

    private async Task DisposeCoreAsync()
    {
        closed = true;
        InvalidatePresentationCache();
        library.Changed -= FavoritesChanged;
        business.Player.Changed -= OnPlayerSettingsChanged;
        media.StateChanged -= OnNativeVolumeCheck;
        foreach (var retained in playbackPages.Values) retained.Release();
        playbackPages.Clear();
        leaseRegistration?.Dispose();
        Exception? failure = null;
        try { await CloseSessionAsync(); } catch (Exception error) { failure = error; }
        try
        {
            while (operations.Count > 0)
            {
                var draining = operations.ToArray();
                try { await Task.WhenAll(draining); }
                catch (Exception error) { failure ??= error; }
                finally { operations.ExceptWith(draining.Where(task => task.IsCompleted)); }
            }
        }
        finally
        {
            videoCache.CoverageChanged -= OnCoverageChanged;
            videoCache.UpstreamSwapped -= OnUpstreamSwapped;
        if (current?.EntityId is { } entityId) videoCache.SetUpstreamRefreshHandler(entityId, null);
        media.StateChanged -= MediaStateChangedHandler;
            media.ProgressChanged -= MediaProgressChangedHandler;
            media.Failed -= MediaFailed;
            media.Ended -= MediaEnded;
            media.AttachTargets(null, null, null);
            videoStage.Dispose();
            control.Dispose();
        }
        if (failure is not null) throw failure;
    }

    internal Task CommandAsync(string action, object? parameters = null)
    {
        if (rpc is null || snapshot is null || connection is null || closed || closing is not null)
            return Task.FromException(new FilmPlaybackException("STALE_SESSION"));
        var state = snapshot;
                switch (action)
        {
            case "play": return PlayAsync(page!);
            case "next": return StepAsync(page!, true);
            case "previous": return StepAsync(page!, false);
            case "switch": return SwitchSourceAsync(page!);
            case "pan": return ChangePanAsync(page!, FilmJson.Text(FilmJson.Encode(parameters ?? new { }), "provider"));
            case "quality": return ChangeQualityAsync(page!, FilmJson.Text(FilmJson.Encode(parameters ?? new { }), "quality"));
            case "media.retry": return RetryAsync(page!);
            case "block": return CurrentOccurrenceId is { Length: > 0 } occurrence
                ? BlockSourceAsync(page!, occurrence, wholeItem: false) : Task.CompletedTask;
            case "stop": return StopAsync(state.SessionId);
            default: break;
        }

        SessionRequest? owner = sessionOwner;
        IReadOnlyDictionary<string, object?>? requestIdentity = playbackRequest;
        var client = rpc;
        var activeConnection = connection;
        return Track(BrowseCommandAsync(client, activeConnection, state.SessionId, owner, requestIdentity,
            action, parameters));
    }

    internal async Task<FilmSourceInspectResult> InspectBrowseSourceAsync(FilmPlaybackPage targetPage,
        string sourceId, bool refresh = false, CancellationToken token = default)
    {
        RequirePage(targetPage);
        if (string.IsNullOrWhiteSpace(sourceId)) throw new FilmPlaybackException("INVALID_REQUEST");
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var state = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        var activeConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        var owner = sessionOwner;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(activeConnection.Revoked, token);
        var value = await client.CallAsync("browse.inspect", new
        {
            sessionId = state.SessionId.ToString(),
            sourceId,
            refresh
        }, linked.Token);
        linked.Token.ThrowIfCancellationRequested();
        if (!ReferenceEquals(owner, sessionOwner) || !IsCurrentPage(targetPage) || snapshot?.SessionId != state.SessionId)
            throw new FilmPlaybackException("STALE_SESSION");
        var result = FilmSourceInspectResult.Read(value);
        if (result.SessionId != state.SessionId || !string.Equals(result.SourceId, sourceId, StringComparison.Ordinal))
            throw new FilmPlaybackException("INVALID_RESPONSE");
        return result;
    }

    internal async Task CommitBrowseSourceAsync(FilmPlaybackPage targetPage, string sourceId,
        string? lineId = null, int? season = null, CancellationToken token = default)
    {
        RequirePage(targetPage);
        if (string.IsNullOrWhiteSpace(sourceId)) throw new FilmPlaybackException("INVALID_REQUEST");
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var state = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        var activeConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        var owner = sessionOwner;
        var parameters = new Dictionary<string, object?> { ["sourceId"] = sourceId };
        if (!string.IsNullOrEmpty(lineId)) parameters["lineId"] = lineId;
        if (season is { } s) parameters["season"] = s;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(activeConnection.Revoked, token);
        var value = await client.CommandAsync(state.SessionId, "browse.source", parameters, linked.Token);
        linked.Token.ThrowIfCancellationRequested();
        if (IsInactiveOwner(owner) || !IsCurrentPage(targetPage) || snapshot?.SessionId != state.SessionId)
            throw new FilmPlaybackException("STALE_SESSION");
                Apply(new FilmPlaybackSnapshot(value));
    }

    internal async Task CommitBrowseLineAsync(FilmPlaybackPage targetPage, string lineId, CancellationToken token = default)
    {
        RequirePage(targetPage);
        if (string.IsNullOrWhiteSpace(lineId)) throw new FilmPlaybackException("INVALID_REQUEST");
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var state = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        var activeConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        var owner = sessionOwner;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(activeConnection.Revoked, token);
        var value = await client.CommandAsync(state.SessionId, "browse.line", new { lineId }, linked.Token);
        linked.Token.ThrowIfCancellationRequested();
        if (IsInactiveOwner(owner) || !IsCurrentPage(targetPage) || snapshot?.SessionId != state.SessionId)
            throw new FilmPlaybackException("STALE_SESSION");
        Apply(new FilmPlaybackSnapshot(value));
    }

    private async Task BrowseCommandAsync(Transport client, RuntimeConnection activeConnection,
        Guid sessionId, SessionRequest? owner, IReadOnlyDictionary<string, object?>? requestIdentity, string action, object? parameters)
    {
        try
        {
            var value = await client.CommandAsync(sessionId, action, parameters, activeConnection.Revoked);
            if (IsInactiveOwner(owner) || !ReferenceEquals(requestIdentity, playbackRequest)) return;
            Apply(new FilmPlaybackSnapshot(value));
        }
        catch (Exception error) when (IsInactiveOwner(owner) && IsStaleOrCancelled(Code(error))) { }
    }

    private async Task StopAsync(Guid sessionId)
    {
        var owner = sessionOwner;
        if (snapshot is null || rpc is null || connection is null)
        {
            await StopNativeAsync(owner);
            return;
        }
        playbackRequest = null; notifiedResolveError = "";
        pendingPublication?.Cancel();
        var client = rpc;
        var activeConnection = connection;
        try
        {
            await control.WaitAsync(activeConnection.Revoked);
            try
            {
                try { await FlushProgressAsync(); }
                catch (OperationCanceledException) when (activeConnection.Revoked.IsCancellationRequested) { }
                catch (Exception) { }
                var value = await client.CommandAsync(sessionId, "stop", token: activeConnection.Revoked);
                Apply(new FilmPlaybackSnapshot(value));
            }
            finally { control.Release(); }
        }
        finally { await StopNativeAsync(owner); }
    }

    internal Task PauseAsync() => HasOutput ? SetPausedAsync(!MediaPaused) : Task.CompletedTask;

    private void SetPauseIntent(bool paused)
    {
        if (media.DesiredPaused == paused) return;
        media.DesiredPaused = paused;
        Changed(nameof(DesiredPlaying));
    }

    internal Task SetPausedAsync(bool paused)
    {
        pauseCommandSinceDispatch = true;
        SetPauseIntent(paused);
        if (!HasOutput)
        {
            if (!paused && !IsTransitioning && page is { CanPlay: true } activePage) return PlayAsync(activePage);
            NotifyMedia();
            return Task.CompletedTask;
        }
        return Track(ControlMediaAsync(async input =>
        {
            await media.SetPausedAsync(input.OccurrenceId, paused);
            NotifyMedia();
            QueueProgress(immediate: true);
        }));
    }

    internal Task SeekAsync(double position)
    {
        if (!double.IsFinite(position) || position < 0 || Duration > 0 && position > Duration)
            throw new FilmPlaybackException("INVALID_REQUEST");
        return Track(ControlMediaAsync(async input =>
        {
            await media.SeekAsync(input.OccurrenceId, position);
            input.ProgressConfirmed = true;
            NotifyMedia();
            QueueProgress(immediate: true);
        }));
    }

    internal Task RateAsync(double value)
    {
        if (!double.IsFinite(value) || value <= 0) throw new FilmPlaybackException("INVALID_REQUEST");
        if (!HasOutput) { rate = value; NotifyMedia(); return Task.CompletedTask; }
        return Track(ControlMediaAsync(async input =>
        {
            await media.RateAsync(input.OccurrenceId, value);
            rate = value; NotifyMedia();
        }));
    }

    internal Task AspectAsync(string? value)
    {
        if (value is not (null or "16:9" or "4:3")) throw new FilmPlaybackException("INVALID_REQUEST");
        return Track(ControlMediaAsync(async input =>
        {
            await media.AspectAsync(input.OccurrenceId, value);
            aspect = value; NotifyMedia();
        }));
    }

    internal Task SetMutedAsync(bool muted) => Track(ControlMediaAsync(async input =>
    {
        await media.SetMutedAsync(input.OccurrenceId, muted);
        NotifyMedia();
    }));

    internal Task<FilmMediaTracks> ReadTracksAsync() =>
        ControlMediaResultAsync(input => media.ReadTracksAsync(input.OccurrenceId));

    internal Task<IReadOnlyList<FilmMediaChapter>> ReadChaptersAsync()
    {
        var owner = sessionOwner;
        return ControlMediaResultAsync(async input =>
        {
            var chapters = await media.ReadChaptersAsync(input.OccurrenceId);
            if (IsInactiveOwner(owner)) throw new FilmPlaybackException("STALE_SESSION");
            input.Chapters = chapters;
            if (chapters.Count == 0)
            {
                ApplyChapterSegments(new FilmChapterSegments([]));
            }
            else if (snapshot is { } state && rpc is { } client && connection is { Revoked.IsCancellationRequested: false } active)
            {
                var segments = await client.RecognizeChaptersAsync(state.SessionId, input.RuntimeOccurrenceId, chapters, active.Revoked);
                if (IsInactiveOwner(owner)) throw new FilmPlaybackException("STALE_SESSION");
                ApplyChapterSegments(segments);
            }
            return chapters;
        });
    }

    internal Task<MpvDiagnostics> ReadDiagnosticsAsync()
    {
        var owner = sessionOwner;
        return ControlMediaResultAsync(async input =>
        {
            var diagnostics = await media.ReadDiagnosticsAsync(input.OccurrenceId);
            if (IsInactiveOwner(owner)) throw new FilmPlaybackException("STALE_SESSION");
            ApplyDiagnostics(diagnostics);
            return diagnostics;
        });
    }

    internal Task SelectVideoTrackAsync(int index) => Track(ControlMediaAsync(async input =>
    {
        await media.SelectVideoTrackAsync(input.OccurrenceId, index); NotifyMedia();
    }));

    internal Task SelectAudioTrackAsync(int index) => Track(ControlMediaAsync(async input =>
    {
        await media.SelectAudioTrackAsync(input.OccurrenceId, index); NotifyMedia();
    }));

    internal Task SelectSubtitleTrackAsync(int? index) => Track(ControlMediaAsync(async input =>
    {
        await media.SelectSubtitleTrackAsync(input.OccurrenceId, index); NotifyMedia();
    }));

    private async Task<T> ControlMediaResultAsync<T>(Func<Input, Task<T>> operation)
    {
        var input = ActiveNativeInput ?? throw new FilmPlaybackException("STALE_SESSION");
        SessionRequest? owner = sessionOwner;
        await control.WaitAsync();
        try
        {
            if (!ReferenceEquals(owner, sessionOwner) || closing is not null || !ReferenceEquals(ActiveNativeInput, input) || !HasOutput)
                throw new FilmPlaybackException("STALE_SESSION");
            var result = await operation(input);
            if (IsInactiveOwner(owner)) throw new OperationCanceledException("The playback page is no longer active.");
            return result;
        }
        catch (Exception error) when (IsInactiveOwner(owner) && IsStaleOrCancelled(Code(error)))
        {
            throw new OperationCanceledException("The playback page is no longer active.", error);
        }
        finally { control.Release(); }
    }

    private async Task ControlMediaAsync(Func<Input, Task> operation)
    {
        var input = ActiveNativeInput ?? throw new FilmPlaybackException("STALE_SESSION");
        SessionRequest? owner = sessionOwner;
        await control.WaitAsync();
        try
        {
            if (!ReferenceEquals(owner, sessionOwner) || closing is not null || !ReferenceEquals(ActiveNativeInput, input) || !HasOutput)
                throw new FilmPlaybackException("STALE_SESSION");
            await operation(input);
        }
        finally { control.Release(); }
    }

    internal Task PlayAsync(FilmPlaybackPage targetPage) => ScheduleSmartAsync(targetPage, "play");

    private Task PlayAsync(FilmPlaybackPage targetPage, bool startFresh) =>
        ScheduleSmartAsync(targetPage, "play", hasOutputIntent: startFresh);

    internal Task PlayEpisodeAsync(FilmPlaybackPage targetPage, int season, int episode)
    {
        if (snapshot is { Player.ShortVideo: true })
        {
            RecordCurrentShortVideoPausedPosition(eofReached: false);
            int order = FilmVideoDiskCache.EpisodeOrder(season, episode, 0);
            if (TryGetShortVideoResumePosition(order) is > 0 and var savedPos)
                return ScheduleSmartAsync(targetPage, "play", new { season, episode, position = savedPos }, immediateSwitch: true);
        }
        return ScheduleSmartAsync(targetPage, "play", new { season, episode }, immediateSwitch: true);
    }

    internal Task PlayEpisodeAsync(FilmPlaybackPage targetPage, int season, int episode, int globalEpisode)
    {
        if (snapshot is { Player.ShortVideo: true })
        {
            RecordCurrentShortVideoPausedPosition(eofReached: false);
            int order = FilmVideoDiskCache.EpisodeOrder(season, episode, globalEpisode);
            if (TryGetShortVideoResumePosition(order) is > 0 and var savedPos)
                return ScheduleSmartAsync(targetPage, "play", new { season, episode, globalEpisode, position = savedPos }, immediateSwitch: true);
        }
        return ScheduleSmartAsync(targetPage, "play", new { season, episode, globalEpisode }, immediateSwitch: true);
    }

    internal Task ResolveDirectAsync(FilmPlaybackPage targetPage, string itemId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(itemId);
        string candidateId = itemId.StartsWith("cand:", StringComparison.Ordinal) ? itemId[5..] : itemId;
        return ScheduleResolve(targetPage, new Dictionary<string, object?>
        {
            ["mode"] = "direct",
            ["itemId"] = candidateId
        }, immediateSwitch: true);
    }

    internal Task ResolveDirectAsync(FilmPlaybackPage targetPage, JsonElement direct)
    {
        if (direct.ValueKind != JsonValueKind.Object) throw new FilmPlaybackException("INVALID_REQUEST");
        return ScheduleResolve(targetPage, new Dictionary<string, object?>
        {
            ["mode"] = "direct",
            ["direct"] = direct.Clone()
        }, immediateSwitch: true);
    }

    private void BeginManualSwitchFeedback()
    {
        if (HasOutput && current is { } old)
        {
            switchUndoContext = null;
            switchFeedbackFailureText = null;
            activeSwitchOrigin = new SwitchOrigin(old.CandidateId, old.RuntimeOccurrenceId, Position);
            SwitchFeedbackKind = FilmSwitchFeedbackKind.Searching;
        }
    }

    internal Task ChangePanAsync(FilmPlaybackPage targetPage, string provider)
    {
        BeginManualSwitchFeedback();
        return ScheduleSmartAsync(targetPage, "pan", new { pan = provider });
    }

    internal Task ChangeQualityAsync(FilmPlaybackPage targetPage, string quality)
    {
        BeginManualSwitchFeedback();
        return ScheduleSmartAsync(targetPage, "quality", new { quality });
    }

    internal Task SwitchSourceAsync(FilmPlaybackPage targetPage)
    {
        BeginManualSwitchFeedback();
        return ScheduleSmartAsync(targetPage, "switch");
    }

    internal Task CancelActiveSourceSwitchAsync()
    {
        if (SwitchFeedbackKind == FilmSwitchFeedbackKind.Searching)
        {
            if (activeSwitchOrigin is { } origin) { pendingSwitchCancel = new PendingSwitchCancel(origin.PreviousOccurrenceId, origin.PreviousCandidateId, origin.FallbackPosition); activeSwitchOrigin = null; }
            pendingPublication?.Cancel();
            ClearSwitchFeedbackVisual();
        }
        else if (SwitchFeedbackKind == FilmSwitchFeedbackKind.Succeeded && switchUndoContext is { } undo)
            return UndoSourceSwitchAsync(undo);
        return Task.CompletedTask;
    }

    private Task UndoSourceSwitchAsync(SwitchUndoContext undo)
    {
        if (switchUndoContext is null || current?.RuntimeOccurrenceId != undo.SwitchedOccurrenceId) return Task.CompletedTask;
        switchUndoContext = null;
        return DispatchUndoSwitchAsync(undo.PreviousCandidateId, undo.FallbackPosition);
    }

    private Task DispatchUndoSwitchAsync(string previousCandidateId, double fallbackPosition)
    {
        double position = Position > 0 ? Position : fallbackPosition;
        ClearSwitchFeedback();
        return ScheduleResolve(page!, new Dictionary<string, object?> { ["mode"] = "smart", ["action"] = "undo_switch", ["candidateId"] = previousCandidateId, ["position"] = position, ["paused"] = media.DesiredPaused }, immediateSwitch: true);
    }

    private Task RestoreLiveDonorRuntimeAsync(Input donor)
    {
        double pos = Position > 0 ? Position : donor.LastConfirmedPosition;
        return ScheduleResolve(page!, new Dictionary<string, object?>
        {
            ["mode"] = "smart",
            ["action"] = "undo_switch",
            ["candidateId"] = donor.CandidateId,
            ["position"] = pos,
            ["paused"] = media.DesiredPaused
        }, immediateSwitch: false, preserveSwitchFeedback: true);
    }

    internal Task BlockSourceAsync(FilmPlaybackPage targetPage, string occurrenceId, bool wholeItem) =>
        Track(BlockAndResolveAsync(targetPage, occurrenceId, wholeItem));

    internal Task RetryAsync(FilmPlaybackPage targetPage)
    {
        var request = new Dictionary<string, object?>
        {
            ["mode"] = "smart", ["action"] = "retry", ["candidateId"] = current?.CandidateId ?? ""
        };
        if (HasOutput && double.IsFinite(Position) && Position >= 0)
            request["position"] = Position;
        return ScheduleResolve(targetPage, request, immediateSwitch: true);
    }

    internal Task StepAsync(FilmPlaybackPage targetPage, bool next)
    {
        if (!IsCurrentPage(targetPage) || !HasSession || rpc is null || snapshot is null || connection is null)
        {
            if (IsCurrentPage(targetPage) && snapshot is { Player.ShortVideo: true })
            {
                StopCurrentNativeOutput();
                SetExecutionError("STALE_SESSION");
            }
            return Task.FromException(new FilmPlaybackException("STALE_SESSION"));
        }
        bool canMove = next ? targetPage.CanNext : targetPage.CanPrevious;
        if (!canMove)
        {
            targetPage.NotifyNotice(next ? "已经是最后一集" : "已经是第一集");
            return Task.CompletedTask;
        }
        if (snapshot is { Player.ShortVideo: true } state)
        {
            RecordCurrentShortVideoPausedPosition(eofReached: false);
            int dir = next ? 1 : -1;
            int targetOrder = ResolveNeighborEpisodeOrder(targetPage, state, dir);
            double? savedPos = TryGetShortVideoResumePosition(targetOrder, dir);
            if (savedPos is > 0)
                return ScheduleSmartAsync(targetPage, next ? "next" : "previous", new { position = savedPos.Value }, immediateSwitch: true);
        }
        return ScheduleSmartAsync(targetPage, next ? "next" : "previous", immediateSwitch: true);
    }

    private Task ScheduleSmartAsync(FilmPlaybackPage targetPage, string action, object? parameters = null,
        bool immediateSwitch = false, bool hasOutputIntent = false)
    {
        var request = new Dictionary<string, object?> { ["mode"] = "smart", ["action"] = action };
        if (parameters is not null)
        {
            foreach (var property in FilmJson.Encode(parameters).EnumerateObject())
                request[property.Name] = property.Value.Clone();
        }
        if (hasOutputIntent) { SetPauseIntent(false); request["paused"] = false; }
        return ScheduleResolve(targetPage, request, immediateSwitch);
    }

    private Task ScheduleResolve(FilmPlaybackPage targetPage, IReadOnlyDictionary<string, object?> input,
        bool immediateSwitch = false, bool preserveSwitchFeedback = false)
    {
        if (!IsCurrentPage(targetPage) || !HasSession || rpc is null || snapshot is null || connection is null)
            return Task.FromException(new FilmPlaybackException("STALE_SESSION"));
        SetExecutionError("");
        if (!preserveSwitchFeedback && (!input.TryGetValue("action", out var scheduleAction) || scheduleAction is not ("switch" or "pan" or "quality"))) ClearSwitchFeedback();
        playbackRequest = null;
        pendingPublication?.Cancel();
        var request = new Dictionary<string, object?>(input, StringComparer.Ordinal);
        if (!request.ContainsKey("paused") && immediateSwitch)
        {
            SetPauseIntent(false);
            request["paused"] = false;
        }
        else if (!request.ContainsKey("paused") && (HasOutput || IsTransitioning || pauseCommandSinceDispatch))
            request["paused"] = media.DesiredPaused;
        pauseCommandSinceDispatch = false;
        playbackRequest = request;
        notifiedResolveError = "";
        return Track(ResolveAndPlayAsync(targetPage, request, request));
    }

    // The cleaner may return a remote raw fallback alongside a local manifest.
    // Only a wholly direct resolution can outlive the runtime.
    private static bool IsDirectPlay(JsonElement raw, IReadOnlyList<FilmPlaybackCandidate> candidates)
    {
        var play = FilmJson.Member(raw, "play");
        var probe = FilmJson.Member(raw, "probeMeta");
        if (FilmJson.Bool(raw, "needsCleaner") || FilmJson.Bool(play, "needsCleaner") ||
            FilmJson.Member(play, "drm").ValueKind == JsonValueKind.Object) return false;

        static bool Manifest(string value) => value is "hls" or "dash" or "cenc" or "m3u8" or "mpd";
        static bool Direct(string value) => value is "direct" or "mp4" or "m4v" or "mkv" or "webm" or "flv" or
            "mov" or "avi" or "wmv" or "ts" or "m2ts" or "mpg" or "mpeg" or "3gp" or "mp3" or "aac" or
            "m4a" or "flac" or "ogg" or "opus" or "wav" or "wma";
        static string Format(JsonElement value) => FilmJson.Text(value, "format").TrimStart('.').ToLowerInvariant();
        static string Extension(Uri address) => Path.GetExtension(address.AbsolutePath).TrimStart('.').ToLowerInvariant();

        var contentType = FilmJson.Text(probe, "contentType");
        if (Manifest(Format(raw)) || Manifest(Format(play)) ||
            contentType.Contains("mpegurl", StringComparison.OrdinalIgnoreCase) ||
            contentType.Contains("dash+xml", StringComparison.OrdinalIgnoreCase)) return false;
        var urls = FilmJson.Member(play, "url");
        if (Manifest(Format(urls)) || (urls.ValueKind == JsonValueKind.Array &&
            urls.EnumerateArray().Any(row => Manifest(Format(row))))) return false;
        bool direct = Direct(Format(raw)) || Direct(Format(play)) || HasPositiveLength(probe) ||
            contentType.StartsWith("video/", StringComparison.OrdinalIgnoreCase) ||
            contentType.StartsWith("audio/", StringComparison.OrdinalIgnoreCase);
        return candidates.All(candidate => !candidate.Address.IsLoopback && !Manifest(Extension(candidate.Address)) &&
            (direct || Direct(Extension(candidate.Address))));
    }

    private async Task<FilmVideoIdentity?> TryIdentifyAsync(CacheSource source, CancellationToken token,
        bool associateRoute, bool allowFailover)
    {
        try { return await videoCache.IdentifyAsync(source, token, associateRoute); }
        catch (InvalidDataException) { return null; }
        catch (HttpRequestException error) when (!allowFailover || error.StatusCode is not
            (System.Net.HttpStatusCode.Unauthorized or System.Net.HttpStatusCode.Forbidden or System.Net.HttpStatusCode.Gone))
        {
            videoCache.TakeFailureStatus(source.RouteKey);
            return null;
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { return null; }
    }

    internal FilmComment[] Comments { get; private set; } = [];
    private async Task ReadCommentsAsync(Input input, Guid id, Transport client, RuntimeConnection captured)
    {
        if (!business.Player.Current.Enabled) return;
        string occurrenceId = input.RuntimeOccurrenceId;
        if (string.IsNullOrEmpty(occurrenceId) ||
            commentsLoadedOccurrenceId == occurrenceId ||
            commentsLoadingOccurrenceId == occurrenceId) return;
        commentsLoadingOccurrenceId = occurrenceId;
        try
        {
            var result = await client.CallAsync("play.danmaku", new { sessionId = id.ToString(), occurrenceId }, captured.Revoked);
            if (FilmJson.Text(result, "sessionId") != id.ToString() || FilmJson.Text(result, "occurrenceId") != occurrenceId) return;
            var rows = await Task.Run(() => FilmComment.Read(result.GetProperty("items")));
            if (closed || snapshot?.SessionId != id || !ReferenceEquals(input, current) || input.RuntimeOccurrenceId != occurrenceId) return;
            commentsLoadedOccurrenceId = occurrenceId;
            Comments = rows;
            PropertyChanged?.Invoke(this, new(nameof(Comments)));
        }
        catch (OperationCanceledException) { }
        catch (Exception error) { DebugLog.Warn(DebugCategories.FilmPlayback, "session", "danmaku.failed", error: error); }
        finally
        {
            if (commentsLoadingOccurrenceId == occurrenceId) commentsLoadingOccurrenceId = null;
        }
    }

    private void OnPlayerSettingsChanged()
    {
        if (dispatcher.IsClosing || closed) return;
        if (!dispatcher.HasThreadAccess)
        {
            _ = dispatcher.EnqueueAsync(OnPlayerSettingsChanged);
            return;
        }
        if (closed || !business.Player.Current.Enabled) return;
        if (current is not { Started: true } input || snapshot is not { } state ||
            rpc is not { } client || connection is not { Revoked.IsCancellationRequested: false } captured) return;
        string occurrenceId = input.RuntimeOccurrenceId;
        if (string.IsNullOrEmpty(occurrenceId) || state.Player.Current?.OccurrenceId != occurrenceId ||
            commentsLoadedOccurrenceId == occurrenceId || commentsLoadingOccurrenceId == occurrenceId) return;
        _ = Track(ReadCommentsAsync(input, state.SessionId, client, captured), notifyError: false);
    }

    private void SetCurrentInput(Input? input)
    {
        if (playbackWindow is not null)
        {
            playbackWindow.Cancel();
            playbackWindow.Dispose();
            playbackWindow = null;
            if (input?.EntityId is null) _ = Track(videoCache.EndPlaybackAsync());
        }
        var priorInput = current;
        if (!ReferenceEquals(priorInput, input))
        {
            lastProgressOccurrenceId = null;
            lastProgressPosition = double.NaN;
            lastProgressDuration = double.NaN;
            if (input is null) progressDirty = false;
            CancelShortVideoPrefetch();
            if (input is null && snapshot is { } stopped) ExitShortVideoSession(stopped.SessionId);
        }
        if (priorInput?.EntityId is { } priorEntity) videoCache.SetUpstreamRefreshHandler(priorEntity, null);
        if (priorInput is not null && !ReferenceEquals(priorInput, input) && priorInput.FastStartLifetime is { } oldFastStart)
        {
            if (priorInput.EntityId is { } oldFastEntity && oldFastEntity != input?.EntityId) videoCache.CancelBinding(oldFastEntity);
            oldFastStart.Cancel(); oldFastStart.Dispose(); priorInput.FastStartLifetime = null;
        }
        current = input;
        if (input?.EntityId is { } entityId &&
            (input.IsLocalCenc || input.RouteKey is { Length: > 0 } || input.FastStartState != FastStartState.None) &&
            snapshot is { } state && rpc is { } client && connection is { Revoked.IsCancellationRequested: false } active)
        {
            videoCache.SetUpstreamRefreshHandler(entityId, async (_, _, _, token) =>
            {
                try
                {
                    if (!ReferenceEquals(current, input) || !ReferenceEquals(rpc, client) || active.Revoked.IsCancellationRequested) return null;
                    string expectedCandidateId = input.CandidateId;
                    var raw = await client.CallAsync("play.resolve", new Dictionary<string, object?>
                    {
                        ["sessionId"] = state.SessionId.ToString(), ["action"] = "refresh_upstream", ["candidateId"] = expectedCandidateId
                    }, token);
                    if (FilmJson.Text(raw, "candidateId") != expectedCandidateId) return null;
                    var play = FilmJson.Member(raw, "play");
                    var drm = FilmJson.Member(play, "drm");
                    string format = FilmJson.Text(play, "format").TrimStart('.').ToLowerInvariant();
                    foreach (var candidate in PlayPayloadResolver.Read(play))
                    {
                        bool localCenc = IsLocalProgressiveCenc(candidate.Address);
                        string extension = Path.GetExtension(candidate.Address.AbsolutePath).TrimStart('.').ToLowerInvariant();
                        bool manifest = format is "hls" or "dash" or "m3u8" or "mpd" || extension is "m3u8" or "mpd";
                        if (!localCenc && (candidate.Address.Scheme is not ("http" or "https") || candidate.Address.IsLoopback || manifest ||
                            drm.ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined))) continue;
                        if (localCenc) input.IsLocalCenc = true;
                        return new CacheSource(candidate.Address, candidate.Headers, localCenc ? "" : (input.RouteKey ?? ""), candidate.DisplayAddress);
                    }
                    return null;
                }
                catch { return null; }
            });
        }
        commentsLoadedOccurrenceId = null;
        commentsLoadingOccurrenceId = null;
        Comments = [];
        PropertyChanged?.Invoke(this, new(nameof(Comments)));
        if (input?.EntityId is not null) playbackWindow = new CancellationTokenSource();
    }

    private void OnCoverageChanged(string entityId)
    {
        if (current?.EntityId != entityId || !HasOutput) return;
        long now = Environment.TickCount64;
        if (now - Interlocked.Read(ref lastCoverageNotice) < 250) return;
        Interlocked.Exchange(ref lastCoverageNotice, now);
        _ = dispatcher.EnqueueAsync(() =>
        {
            if (current?.EntityId != entityId || !HasOutput) return;
            if (IsPlaying && Environment.TickCount64 - lastProgressNotifyTick < 250) return;
            NotifyMedia(stateChanged: false);
        });
    }

    private void UpdateVideoWindow(Input input)
    {
        if (input.EntityId is not { } entityId || playbackWindow is null || !videoCache.Enabled) return;
        double fraction = Duration > 0 ? Math.Clamp(Position / Duration, 0, 1) : 0;
        long positionByte = Math.Min(input.TotalBytes - 1, (long)(input.TotalBytes * fraction));
        int blockSize = videoCache.TryGetBlockSizeBytes(entityId) ?? FilmVideoDiskCache.ResolveBlockSizeBytes(input.TotalBytes);
        long block = positionByte / blockSize;
        if (block == input.LastWindowBlock) return;
        input.LastWindowBlock = block;
        _ = Track(videoCache.UpdatePlaybackWindowAsync(entityId, positionByte, playbackWindow.Token,
            input.FastStartCompleteToTail));
    }

    private async Task<bool> TryStartFastStartAsync(FilmPlaybackPage targetPage, IReadOnlyDictionary<string, object?> request,
        Transport client, RuntimeConnection capturedConnection, FilmPlaybackSnapshot initialSnapshot, CancellationToken token)
    {
        if (initialSnapshot.Player.History is { HasSourceBinding: false }) return false;
        string action = request.TryGetValue("action", out var actionValue) ? actionValue as string ?? "play" : "play";
        int? shortVideoDirection = ShortVideoDirection(initialSnapshot, action);
        bool newEpisode = action is "next" or "previous" || request.ContainsKey("episode");
        string kind = initialSnapshot.Work.Kind == "movie" ? "movie" : "tv";
        var cachedCurrent = initialSnapshot.Player.Current;
        int season = ReadRequestInt(request, "season") ?? initialSnapshot.Player.ActiveSeason ?? cachedCurrent?.Season ?? 0;
        int episode = ReadRequestInt(request, "episode") ?? initialSnapshot.Player.ActiveEpisode ?? cachedCurrent?.Episode ?? 0;
        int globalEpisode = ReadRequestInt(request, "globalEpisode") ?? cachedCurrent?.GlobalEpisode ?? 0;
        int targetIndex = -1;
        if (action is "next" or "previous")
        {
            var episodeItems = targetPage.Episodes;
            var selectedIndex = episodeItems.ToList().FindIndex(item => item.IsPlaying || item.IsSelected);
            targetIndex = selectedIndex + (action == "next" ? 1 : -1);
            if (selectedIndex < 0 || targetIndex < 0 || targetIndex >= episodeItems.Count) return false;
            season = episodeItems[targetIndex].Season ?? season;
            episode = episodeItems[targetIndex].Number ?? 0;
            globalEpisode = 0;
        }
        string? candidateId = request.TryGetValue("mode", out var mode) && mode as string == "direct"
            ? request.TryGetValue("itemId", out var directId) ? directId as string : cachedCurrent?.CandidateId : null;
        double position = newEpisode ? 0 : initialSnapshot.Player.ResumePreview?.Position ?? cachedCurrent?.Position ?? 0;
        double duration = newEpisode ? 0 : initialSnapshot.Player.ResumePreview?.Duration ?? cachedCurrent?.Duration ?? 0;
        if (initialSnapshot.Player.ShortVideo && newEpisode)
        {
            int targetOrder = FilmVideoDiskCache.EpisodeOrder(season, episode, globalEpisode, targetIndex >= 0 ? targetIndex + 1 : 1);
            double? reqPos = ReadRequestDouble(request, "position");
            var retainedProgress = shortVideoDirection is { } svDir ? media.TryGetShortVideoSlotProgress(svDir) : null;
            var pausedEntry = videoCache.TryGetShortVideoPausedPosition(initialSnapshot.SessionId, targetOrder);
            if (reqPos is > 0.5) position = reqPos.Value;
            else if (retainedProgress is { Position: > 0.5 } rp) position = rp.Position;
            else if (pausedEntry is { PositionSeconds: > 0.5 } pp) position = pp.PositionSeconds;
            if (retainedProgress is { Duration: > 0 } rd) duration = rd.Duration;
            else if (pausedEntry is { DurationSeconds: > 0 } pd) duration = pd.DurationSeconds;
        }
        var fast = await videoCache.TryFindFastStartCandidate(initialSnapshot.TargetId, kind, season, episode,
            globalEpisode, candidateId, position, duration, token, candidateId is null ? cachedCurrent?.CandidateId : null,
            business.CachedPreferences, includePartialCandidates: business.CachedPreferences?.HistoryFastStart == true,
            maxBytes: null);
        if (fast is null) return false;

        var record = fast.Record;
        var sourceInfo = new FilmSourceInfo(record.SourceKey, JsonSerializer.SerializeToElement(record.FilePath),
            JsonSerializer.SerializeToElement(record.LineLabel), record.SourceLabel, "", targetPage.Entry.Title,
            record.QualityKey, record.PanProvider.Length > 0 ? record.PanProvider : null);
        string occurrenceId = "fast-start-" + Guid.NewGuid().ToString("N");
        var input = new Input(occurrenceId, record.CandidateId, sourceInfo)
        {
            RuntimeIndependent = false,
            RouteKey = record.RouteKey,
            IsLocalCenc = record.RouteKey.Length == 0 && Uri.TryCreate(record.DisplayUrl, UriKind.Absolute, out var recUri) && IsLocalProgressiveCenc(recUri),
            EntityId = record.EntityId,
            TotalBytes = fast.Identity.TotalBytes,
            TargetResumePosition = position,
            DisplayAddressOverride = Uri.TryCreate(record.DisplayUrl, UriKind.Absolute, out var displayAddress) ? displayAddress : null,
            FastStartState = FastStartState.Pending,
            FastStartCompleteToTail = fast.CompleteToTail,
            FastStartRecord = record,
            FastStartMeta = new(record.SourceKey, record.CandidateId, record.LineLabel, record.FileName, season, episode, globalEpisode),
            FastStartLifetime = CancellationTokenSource.CreateLinkedTokenSource(capturedConnection.Revoked)
        };
        var localAddress = await videoCache.OpenPendingAsync(fast, input.FastStartLifetime!.Token,
            (entityId, address, activationToken) => HandleFastStartDownloadTriggeredAsync(input, client,
                initialSnapshot.SessionId, capturedConnection, entityId, address, activationToken),
            (entityId, activationToken) => ActivateDeferredUpstreamAsync(input, client, initialSnapshot.SessionId,
                capturedConnection, entityId, activationToken));
        var mediaCandidate = new FilmPlaybackCandidate(record.CandidateId, localAddress,
            new Dictionary<string, string>(), Uri.TryCreate(record.DisplayUrl, UriKind.Absolute, out var mediaDisplayAddress) ? mediaDisplayAddress : null);
        var priorNative = nativeTransition;
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        nativeTransition = completion.Task;
        try
        {
            await priorNative;
            if (!IsCurrentPage(targetPage) || !presenting || closing is not null || token.IsCancellationRequested ||
                capturedConnection.Revoked.IsCancellationRequested) return true;
            SetPauseIntent(request.TryGetValue("paused", out var pauseValue) && pauseValue is bool pausedValue ? pausedValue : false);
            pending = input;
            page?.NotifySessionState();
            await media.PlayAsync(input.OccurrenceId, [mediaCandidate], position,
                input.FastStartLifetime!.Token, preserveFrameOnSwitch: false,
                shortVideoDirection: shortVideoDirection);
            if (!media.HasOutput || media.Identity != input.OccurrenceId) throw new FilmPlaybackException(PlaybackError.OpenFailed);
            await media.RateAsync(input.OccurrenceId, rate);
            await media.AspectAsync(input.OccurrenceId, aspect);
            SetCurrentInput(input);
            input.Started = true;
            input.MediaCandidates = [mediaCandidate];
            input.LastConfirmedPosition = Math.Max(0, media.LastConfirmedPosition);
            TryConfirmProgress(input, input.LastConfirmedPosition);
            pending = null;
            await RegisterCurrentShortVideoEntityAsync(initialSnapshot, input,
                FilmVideoDiskCache.EpisodeOrder(season, episode, globalEpisode, targetIndex >= 0 ? targetIndex + 1 : 1),
                shortVideoDirection ?? 0, token);
            UpdateVideoWindow(input);
            NotifyMedia();
            var bgRequest = position > 0 && !request.ContainsKey("position")
                ? new Dictionary<string, object?>(request, StringComparer.Ordinal) { ["position"] = position }
                : request;
            _ = Track(RunBackgroundFastStartResolveAsync(input, bgRequest, client, capturedConnection, initialSnapshot, fast), notifyError: false);
            return true;
        }
        finally
        {
            if (ReferenceEquals(pending, input)) pending = null;
            completion.TrySetResult();
            TrySettleDeferredTerminal();
        }
    }

    private static int? ReadRequestInt(IReadOnlyDictionary<string, object?> request, string key)
    {
        if (!request.TryGetValue(key, out var value)) return null;
        if (value is int number) return number;
        if (value is JsonElement element && element.ValueKind == JsonValueKind.Number && element.TryGetInt32(out int parsed)) return parsed;
        return null;
    }

    private static double? ReadRequestDouble(IReadOnlyDictionary<string, object?> request, string key)
    {
        if (!request.TryGetValue(key, out var value)) return null;
        if (value is double d && double.IsFinite(d)) return d;
        if (value is float f && float.IsFinite(f)) return f;
        if (value is int i) return i;
        if (value is long l) return l;
        if (value is JsonElement element && element.ValueKind == JsonValueKind.Number && element.TryGetDouble(out double parsed) && double.IsFinite(parsed)) return parsed;
        return null;
    }

    private async Task SaveEpisodeEntityAsync(FilmPlayResolution resolution, Input input, FilmPlaybackCandidate candidate,
        FilmVideoIdentity identity, CancellationToken token)
    {
        var currentItem = resolution.Snapshot.Player.Current;
        string kind = resolution.Snapshot.Work.Kind == "movie" ? "movie" : "tv";
        int season = currentItem?.Season ?? resolution.Snapshot.Player.ActiveSeason ?? 0;
        int episode = currentItem?.Episode ?? resolution.Snapshot.Player.ActiveEpisode ?? 0;
        int globalEpisode = currentItem?.GlobalEpisode ?? 0;
        string scope = resolution.Mode == "direct" ? $"direct:{input.CandidateId}" : kind == "movie" ? "movie" : $"tv:s{season}:e{episode}";
        var record = new FilmVideoEpisodeEntityRecord(resolution.Snapshot.TargetId, scope, identity.EntityId,
            kind, season, episode, globalEpisode, input.CandidateId, input.RouteKey ?? "", input.SourceInfo.Quality,
            input.SourceInfo.Pan ?? "", input.SourceInfo.SourceKey, input.SourceInfo.SourceLabel,
            currentItem?.SiteLabel ?? "", currentItem?.LineLabel ?? "", currentItem?.Path ?? "",
            currentItem?.FileName ?? "", (candidate.DisplayAddress ?? candidate.Address).AbsoluteUri,
            currentItem?.Duration ?? 0, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        await videoCache.RecordEpisodeEntityAsync(record, token);
    }

    private async Task RunBackgroundFastStartResolveAsync(Input input, IReadOnlyDictionary<string, object?> request,
        Transport client, RuntimeConnection capturedConnection, FilmPlaybackSnapshot initialSnapshot,
        FilmVideoFastStartCandidate fast)
    {
        try
        {
            if (input.FastStartLifetime is not { } lifetime || lifetime.IsCancellationRequested) return;
            var cacheInput = new FastStartCacheInput(fast.Identity.EntityId, fast.CompleteToTail ? "complete" : "partial",
                fast.Record.CandidateId, fast.Record.RouteKey, fast.Record.QualityKey, fast.Record.PanProvider,
                fast.Record.SourceKey, fast.Record.SourceLabel, fast.Record.SiteLabel, fast.Record.LineLabel,
                fast.Record.FilePath, fast.Record.FileName, fast.Record.DisplayUrl, SkipMediaResolve: fast.IsFullyCached);
            var resolveRequest = new Dictionary<string, object?>(request, StringComparer.Ordinal)
            { ["fastStartCache"] = cacheInput };
            var resolved = await client.ResolvePlayAsync(initialSnapshot.SessionId, resolveRequest, lifetime.Token);
            RequireResolution(resolved.Resolution, initialSnapshot.SessionId);
            if (!resolved.Resolution.MediaResolved)
            {
                await dispatcher.EnqueueAsync(() =>
                {
                    if (!ReferenceEquals(current, input)) return;
                    input.RuntimeOccurrenceId = resolved.Resolution.OccurrenceId;
                    input.CandidateId = resolved.Resolution.CandidateId;
                    input.SourceInfo = resolved.Resolution.SourceInfo;
                    input.RouteKey = resolved.Resolution.RouteKey;
                    input.FastStartState = FastStartState.Standby;
                    Apply(resolved.Resolution.Snapshot);
                    ConsiderShortVideoPrewarm();
                });
                if (!ReferenceEquals(current, input)) return;
                videoCache.InstallStandbyDeferred(fast.Identity.EntityId);
                _ = Track(ReadCommentsAsync(input, initialSnapshot.SessionId, client, capturedConnection), notifyError: false);
                var chapters = await media.ReadChaptersAsync(input.OccurrenceId, lifetime.Token);
                if (!ReferenceEquals(current, input)) return;
                input.Chapters = chapters;
                if (chapters.Count == 0)
                {
                    await dispatcher.EnqueueAsync(() => { if (ReferenceEquals(current, input)) ApplyChapterSegments(new FilmChapterSegments([])); });
                }
                else
                {
                    var segments = await client.RecognizeChaptersAsync(initialSnapshot.SessionId,
                        input.RuntimeOccurrenceId, chapters, lifetime.Token);
                    await dispatcher.EnqueueAsync(() => { if (ReferenceEquals(current, input)) ApplyChapterSegments(segments); });
                }
                return;
            }
            var sourceCandidate = resolved.Resolution.Candidates.FirstOrDefault();
            if (sourceCandidate is null) throw new FilmPlaybackException("MEDIA_URL_EXPIRED");
            var source = new CacheSource(sourceCandidate.Address, sourceCandidate.Headers,
                resolved.Resolution.RouteKey ?? input.RouteKey ?? "", sourceCandidate.DisplayAddress);
            input.PendingUpstream = source;
            if (fast.IsFullyCached)
            {
                await dispatcher.EnqueueAsync(() =>
                {
                    if (!ReferenceEquals(current, input)) return;
                    input.RuntimeOccurrenceId = resolved.Resolution.OccurrenceId;
                    input.CandidateId = resolved.Resolution.CandidateId;
                    input.PendingSourceInfo = resolved.Resolution.SourceInfo;
                    input.FastStartState = FastStartState.Standby;
                    Apply(resolved.Resolution.Snapshot);
                    ConsiderShortVideoPrewarm();
                });
                videoCache.InstallStandbyUpstream(fast.Identity.EntityId, source);
                return;
            }
            var identity = await TryIdentifyAsync(source, lifetime.Token, associateRoute: false, allowFailover: true);
            if (identity is null) throw new FilmPlaybackException("MEDIA_URL_EXPIRED");
            input.PendingUpstreamIdentity = identity;
            if (identity.EntityId == fast.Identity.EntityId)
            {
                await dispatcher.EnqueueAsync(() =>
                {
                    if (!ReferenceEquals(current, input)) return;
                    input.RuntimeOccurrenceId = resolved.Resolution.OccurrenceId;
                    input.CandidateId = resolved.Resolution.CandidateId;
                    input.PendingSourceInfo = resolved.Resolution.SourceInfo;
                    input.FastStartState = FastStartState.Standby;
                    Apply(resolved.Resolution.Snapshot);
                    ConsiderShortVideoPrewarm();
                });
                videoCache.InstallStandbyUpstream(identity.EntityId, source);
                return;
            }
            var next = new Input(resolved.Resolution.OccurrenceId, resolved.Resolution.CandidateId, resolved.Resolution.SourceInfo)
            { RouteKey = resolved.Resolution.RouteKey, EntityId = identity.EntityId, TotalBytes = identity.TotalBytes,
                TargetResumePosition = input.LastConfirmedPosition, FastStartState = FastStartState.Standby,
                FastStartCompleteToTail = false,
                FastStartMeta = input.FastStartMeta is { } oldMeta ? oldMeta with
                {
                    SourceKey = resolved.Resolution.SourceInfo.SourceKey,
                    CandidateId = resolved.Resolution.CandidateId,
                    LineLabel = resolved.Resolution.Snapshot.Player.Current?.LineLabel ?? oldMeta.LineLabel,
                    FileName = resolved.Resolution.Snapshot.Player.Current?.FileName ?? oldMeta.FileName
                } : null,
                FastStartRecord = fast.Record with
                {
                    EntityId = identity.EntityId, CandidateId = resolved.Resolution.CandidateId,
                    RouteKey = resolved.Resolution.RouteKey ?? source.RouteKey,
                    QualityKey = resolved.Resolution.SourceInfo.Quality,
                    PanProvider = resolved.Resolution.SourceInfo.Pan ?? "",
                    SourceKey = resolved.Resolution.SourceInfo.SourceKey,
                    SourceLabel = resolved.Resolution.SourceInfo.SourceLabel,
                    DisplayUrl = source.DisplayAddress?.AbsoluteUri ?? source.Url.AbsoluteUri
                },
                PendingUpstream = source, PendingUpstreamIdentity = identity, PendingSourceInfo = resolved.Resolution.SourceInfo,
                FastStartLifetime = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token) };
            int fastBlockSize = videoCache.TryGetBlockSizeBytes(identity.EntityId) ?? FilmVideoDiskCache.ResolveBlockSizeBytes(identity.TotalBytes);
            var newFast = new FilmVideoFastStartCandidate(fast.Record with { EntityId = identity.EntityId,
                RouteKey = source.RouteKey, CandidateId = resolved.Resolution.CandidateId, DisplayUrl = sourceCandidate.DisplayAddress?.AbsoluteUri ?? sourceCandidate.Address.AbsoluteUri },
                identity, Math.Min(fast.StartBlock, (identity.TotalBytes - 1) / fastBlockSize), false);
            var route = await videoCache.OpenPendingAsync(newFast, next.FastStartLifetime!.Token,
                (entityId, address, activationToken) => HandleFastStartDownloadTriggeredAsync(next, client,
                    initialSnapshot.SessionId, capturedConnection, entityId, address, activationToken));
            next.DisplayAddressOverride = sourceCandidate.DisplayAddress ?? sourceCandidate.Address;
            next.MediaCandidates = [sourceCandidate with { Address = route }];
            var prior = nativeTransition;
            var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            nativeTransition = done.Task;
            try
            {
                await prior;
                if (!ReferenceEquals(current, input)) return;
                if (!initialSnapshot.Player.ShortVideo && HasOutput && input.ProgressConfirmed) next.ProgressConfirmed = true;
                pending = next;
                page?.NotifySessionState();
                videoCache.InstallStandbyUpstream(identity.EntityId, source);
                await media.PlayAsync(next.OccurrenceId, next.MediaCandidates, HasOutput ? Position : next.TargetResumePosition,
                    next.FastStartLifetime!.Token, preserveFrameOnSwitch: !initialSnapshot.Player.ShortVideo);
                if (!media.HasOutput || media.Identity != next.OccurrenceId) throw new FilmPlaybackException(PlaybackError.OpenFailed);
                SetCurrentInput(next); pending = null; next.Started = true;
                await videoCache.DiscardEntityAsync(fast.Identity.EntityId, lifetime.Token);
                await client.CallAsync("session.command", new Dictionary<string, object?>
                {
                    ["sessionId"] = initialSnapshot.SessionId.ToString(), ["action"] = "route.invalidate", ["routeKey"] = fast.Record.RouteKey
                }, lifetime.Token);
                next.LastConfirmedPosition = Math.Max(0, media.LastConfirmedPosition);
                next.ProgressConfirmed = input.ProgressConfirmed && IsResumePositionSettled(next.TargetResumePosition, next.LastConfirmedPosition);
                await dispatcher.EnqueueAsync(() => { if (ReferenceEquals(current, next)) Apply(resolved.Resolution.Snapshot); });
                UpdateVideoWindow(next); NotifyMedia();
            }
            finally
            {
                if (ReferenceEquals(pending, next)) pending = null;
                done.TrySetResult();
                TrySettleDeferredTerminal();
            }
        }
        catch (OperationCanceledException) when (input.FastStartLifetime?.IsCancellationRequested == true || capturedConnection.Revoked.IsCancellationRequested) { }
        catch (Exception)
        {
            if (fast.CompleteToTail)
            {
                videoCache.ExpireBinding(fast.Identity.EntityId);
                input.FastStartState = FastStartState.OfflineComplete;
                if (ReferenceEquals(current, input)) QueueProgress(immediate: true);
            }
            else if (ReferenceEquals(current, input))
            {
                videoCache.ExpireBinding(fast.Identity.EntityId);
                await RecoverUpstreamExpiryAsync(input, initialSnapshot.SessionId,
                    client, capturedConnection, Math.Max(0, input.LastConfirmedPosition), media.IsPaused, expiredAlready: true);
            }
        }
    }

    private async Task HandleFastStartDownloadTriggeredAsync(Input input, Transport client, Guid sessionId,
        RuntimeConnection capturedConnection, string entityId, Uri upstreamAddress, CancellationToken activationToken)
    {
        if ((!ReferenceEquals(current, input) && !ReferenceEquals(pending, input)) || capturedConnection.Revoked.IsCancellationRequested || input.FastStartState == FastStartState.None) return;
        try
        {
            if (input.PendingUpstreamIdentity is { } verified)
            {
                if (verified.EntityId != entityId) throw new FilmVideoUpstreamExpiredException();
            }
            else if (input.PendingUpstream is { } pendingSource)
            {
                var identity = await TryIdentifyAsync(pendingSource, activationToken, associateRoute: false, allowFailover: true);
                if (identity?.EntityId != entityId) throw new FilmVideoUpstreamExpiredException();
                input.PendingUpstreamIdentity = identity;
            }
            var result = await client.CallAsync("session.command", new Dictionary<string, object?>
            {
                ["sessionId"] = sessionId.ToString(), ["action"] = "upstream.activated", ["occurrenceId"] = input.RuntimeOccurrenceId
            }, activationToken);
            var activatedSnapshot = new FilmPlaybackSnapshot(result);
            await dispatcher.EnqueueAsync(() =>
            {
                if ((!ReferenceEquals(current, input) && !ReferenceEquals(pending, input)) || input.EntityId != entityId) return;
                input.FastStartState = FastStartState.None;
                if (input.PendingSourceInfo is { } newSourceInfo) input.SourceInfo = newSourceInfo;
                input.DisplayAddressOverride = upstreamAddress;
                Changed(nameof(CurrentUrl));
                page?.NotifySessionState();
                Apply(activatedSnapshot);
                input.LastWindowBlock = -1;
                UpdateVideoWindow(input);
            });
            if (activatedSnapshot.Player.Current is { } played && input.EntityId == entityId)
            {
                var record = new FilmVideoEpisodeEntityRecord(activatedSnapshot.TargetId,
                    activatedSnapshot.Work.Kind == "movie" ? "movie" : $"tv:s{input.FastStartMeta?.Season ?? 0}:e{input.FastStartMeta?.Episode ?? 0}",
                    entityId, activatedSnapshot.Work.Kind == "movie" ? "movie" : "tv", input.FastStartMeta?.Season ?? 0,
                    input.FastStartMeta?.Episode ?? 0, input.FastStartMeta?.GlobalEpisode ?? 0, input.CandidateId,
                    input.RouteKey ?? "", input.SourceInfo.Quality, input.SourceInfo.Pan ?? "", input.SourceInfo.SourceKey,
                    input.SourceInfo.SourceLabel, played.SiteLabel, played.LineLabel, played.Path, played.FileName,
                    upstreamAddress.AbsoluteUri, media.DurationSeconds, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                await videoCache.RecordEpisodeEntityAsync(record, capturedConnection.Revoked);
                input.FastStartRecord = record;
            }
            _ = result;
        }
        catch (OperationCanceledException) when (capturedConnection.Revoked.IsCancellationRequested) { }
    }

    private async Task ResolveAndPlayAsync(FilmPlaybackPage targetPage,
        IReadOnlyDictionary<string, object?> request, IReadOnlyDictionary<string, object?> requestIdentity)
    {
        bool consumedPendingSwitchCancel = false;
        string? requestedAction = request.TryGetValue("action", out var requested) ? requested as string : null;
        CancelShortVideoPrefetch();
        bool isLockedResolveRequest = string.Equals(requestedAction, "refresh_upstream", StringComparison.Ordinal) || string.Equals(requestedAction, "undo_switch", StringComparison.Ordinal);
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var capturedConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        var initialSnapshot = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        int? shortVideoDirection = ShortVideoDirection(initialSnapshot, requestedAction);
        bool preserveFrame = !initialSnapshot.Player.ShortVideo &&
            requestedAction is "switch" or "quality" or "pan" or "undo_switch" or "refresh_upstream";
        Input? switchDonor = preserveFrame && current is { Started: true } && HasOutput ? current : null;
        var owner = sessionOwner;
        using var publication = new CancellationTokenSource();
        using var runtimeOperation = CancellationTokenSource.CreateLinkedTokenSource(publication.Token, capturedConnection.Revoked);
        pendingPublication = publication;
        string requestId = Guid.NewGuid().ToString("N");
        processingId = requestId;
        try
        {
            string? pan = request.TryGetValue("pan", out var requestedPan) && requestedPan is JsonElement selected
                ? selected.GetString() : initialSnapshot.Player.ActivePan is { Length: > 0 } currentPan
                    ? currentPan : initialSnapshot.Player.Current?.Provider;
            if (pan is { Length: > 0 }) VerifyPan?.Invoke(pan);
            bool forceRemote = requestedAction is "switch" or "quality" or "pan" or "undo_switch" or "refresh_upstream";
            if (!preserveFrame && !initialSnapshot.Player.ShortVideo && current is { Started: true } && HasOutput)
            {
                try { await FlushProgressAsync(); }
                catch (OperationCanceledException) when (runtimeOperation.IsCancellationRequested) { throw; }
                catch (Exception) { }
                if (!IsActive()) return;
            }
            if (!forceRemote && videoCache.Enabled &&
                await TryStartFastStartAsync(targetPage, request, client, capturedConnection, initialSnapshot, publication.Token)) return;
            var (resolution, direct) = await client.ResolvePlayAsync(initialSnapshot.SessionId, request, runtimeOperation.Token);
            while (IsActive())
            {
                RequireResolution(resolution, initialSnapshot.SessionId);
                if (resolution.SourceInfo.Pan is { Length: > 0 } provider && provider != pan)
                    VerifyPan?.Invoke(provider);
                var input = new Input(resolution.OccurrenceId, resolution.CandidateId, resolution.SourceInfo)
                { TargetResumePosition = resolution.ResumePosition, ProbeTotalBytes = ProbeTotalBytes(resolution.ProbeMeta) };
                input.RouteKey = resolution.RouteKey;
                input.RuntimeIndependent = direct && (resolution.Candidates.Count == 0 || !IsLocalProgressiveCenc(resolution.Candidates[0].Address));
                IReadOnlyList<FilmPlaybackCandidate> mediaCandidates = resolution.Candidates;
                (FilmPlayResolution Resolution, bool Direct)? statusFailover = null;
                if (resolution.Candidates.Count > 0 && CanCache(direct, resolution.ProbeMeta, resolution.Candidates[0].Address) && (input.RouteKey is { Length: > 0 } || IsLocalProgressiveCenc(resolution.Candidates[0].Address)))
                {
                    if (!IsActive()) return;
                    var firstCandidate = resolution.Candidates[0];
                    bool localCenc = IsLocalProgressiveCenc(firstCandidate.Address);
                    input.IsLocalCenc = localCenc;
                    var source = new CacheSource(firstCandidate.Address, firstCandidate.Headers, input.RouteKey ?? "", firstCandidate.DisplayAddress);
                    FilmVideoIdentity? identity = null;
                    try { identity = await TryIdentifyAsync(source, runtimeOperation.Token, !localCenc, !localCenc); }
                    catch (HttpRequestException error)
                    {
                        int? failureStatus = videoCache.TakeFailureStatus(input.RouteKey);
                        if (error.StatusCode is not (System.Net.HttpStatusCode.Unauthorized or System.Net.HttpStatusCode.Forbidden or System.Net.HttpStatusCode.Gone) ||
                            failureStatus is not int actualStatus || actualStatus is not (401 or 403 or 410)) throw;
                        if (!IsActive()) return;
                        if (resolution.Mode != "smart" || !resolution.CanAutoSwitch || isLockedResolveRequest) throw;
                        statusFailover = await client.ResolvePlayAsync(initialSnapshot.SessionId, new Dictionary<string, object?>
                        {
                            ["mode"] = "smart", ["action"] = "switch", ["failedCandidateId"] = resolution.CandidateId,
                            ["routeKey"] = input.RouteKey, ["failureStatus"] = actualStatus, ["paused"] = media.DesiredPaused
                        }, runtimeOperation.Token);
                    }
                    if (statusFailover is not null)
                    {
                        (resolution, direct) = statusFailover.Value;
                        continue;
                    }
                    if (!IsActive()) return;
                    if (identity is not null)
                    {
                        input.EntityId = identity.EntityId;
                        input.TotalBytes = identity.TotalBytes;
                        await RegisterCurrentShortVideoEntityAsync(resolution.Snapshot, input, CurrentEpisodeOrder(resolution.Snapshot),
                            shortVideoDirection ?? 0, runtimeOperation.Token);
                        await SaveEpisodeEntityAsync(resolution, input, firstCandidate, identity, runtimeOperation.Token);
                        try { if (!localCenc) await client.CallAsync("play.resolve", new Dictionary<string, object?>
                        {
                            ["sessionId"] = initialSnapshot.SessionId.ToString(), ["mode"] = "smart", ["action"] = "route.identity",
                            ["routeKey"] = input.RouteKey, ["entityId"] = identity.EntityId,
                            ["probeMeta"] = new { contentType = identity.ContentType, totalBytes = identity.TotalBytes, acceptRanges = true }
                        }, runtimeOperation.Token); }
                        catch (Exception) when (capturedConnection.Revoked.IsCancellationRequested) { }
                        if (!IsActive()) return;
                        if (current is { EntityId: { Length: > 0 } oldEntity, Started: true } existing &&
                            HasOutput && oldEntity == identity.EntityId && media.Identity == existing.OccurrenceId)
                        {
                            await videoCache.HotSwapUpstreamAsync(identity, source, capturedConnection.Revoked);
                            if (!IsActive()) return;
                            existing.RuntimeOccurrenceId = input.RuntimeOccurrenceId;
                            existing.CandidateId = input.CandidateId;
                            existing.SourceInfo = input.SourceInfo;
                            existing.RouteKey = input.RouteKey;
                            existing.TotalBytes = identity.TotalBytes;
                            if (activeSwitchOrigin is { } origin)
                            {
                                activeSwitchOrigin = null;
                                if (origin.PreviousOccurrenceId != existing.RuntimeOccurrenceId)
                                {
                                    switchUndoContext = new SwitchUndoContext(origin.PreviousCandidateId, existing.RuntimeOccurrenceId, origin.FallbackPosition);
                                    SwitchFeedbackKind = FilmSwitchFeedbackKind.Succeeded; ArmSwitchFeedbackClear(TimeSpan.FromSeconds(5));
                                }
                                else ClearSwitchFeedbackVisual();
                            }
                            Apply(resolution.Snapshot);
                            commentsLoadedOccurrenceId = null;
                            commentsLoadingOccurrenceId = null;
                            Comments = [];
                            Changed(nameof(Comments));
                            _ = Track(ReadCommentsAsync(existing, initialSnapshot.SessionId, client, capturedConnection), notifyError: false);
                            return;
                        }
                        var cachedCandidates = new List<FilmPlaybackCandidate>(resolution.Candidates.Count)
                        {
                            firstCandidate with { Address = await videoCache.OpenAsync(identity, source, publication.Token) }
                        };
                        for (int candidateIndex = 1; candidateIndex < resolution.Candidates.Count; candidateIndex++)
                            cachedCandidates.Add(resolution.Candidates[candidateIndex]);
                        mediaCandidates = cachedCandidates;
                    }
                }
                if (string.Equals(requestedAction, "undo_switch", StringComparison.Ordinal) &&
                    current is { Started: true, RuntimeIndependent: true } existingDirect &&
                    HasOutput &&
                    existingDirect.CandidateId == resolution.CandidateId &&
                    media.Identity == existingDirect.OccurrenceId &&
                    (input.EntityId is null || existingDirect.EntityId == input.EntityId))
                {
                    existingDirect.RuntimeOccurrenceId = input.RuntimeOccurrenceId;
                    existingDirect.SourceInfo = input.SourceInfo;
                    existingDirect.RouteKey = input.RouteKey;
                    Apply(resolution.Snapshot);
                    return;
                }
                var priorNative = nativeTransition;
                var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                nativeTransition = completion.Task;
                bool outputReady = false;
                string? lastMediaError = null;
                try
                {
                    await priorNative;
                    if (!IsActive()) return;
                    bool liveHandoff = preserveFrame && current is { Started: true } && HasOutput;
                    if (!liveHandoff && !pauseCommandSinceDispatch) SetPauseIntent(resolution.Paused);
                    double initialStartPosition = liveHandoff ? Position : resolution.ResumePosition;
                    bool donorConfirmed = liveHandoff && current is { ProgressConfirmed: true };
                    if (donorConfirmed) input.ProgressConfirmed = true;
                    pending = input;
                    page?.NotifySessionState();
                    await media.PlayAsync(input.OccurrenceId, mediaCandidates, initialStartPosition,
                        input.RuntimeIndependent ? publication.Token : runtimeOperation.Token,
                        preserveFrameOnSwitch: liveHandoff, shortVideoDirection: shortVideoDirection);
                    if (!media.HasOutput || media.Identity != input.OccurrenceId)
                        throw new FilmPlaybackException(PlaybackError.OpenFailed);
                    if (media.Rate != rate) await media.RateAsync(input.OccurrenceId, rate);
                    if (!string.Equals(media.Aspect, aspect, StringComparison.Ordinal)) await media.AspectAsync(input.OccurrenceId, aspect);
                    if (!IsActive()) return;
                    input.MediaCandidates = mediaCandidates;
                    SetCurrentInput(input);
                    pending = null;
                    page?.NotifySessionState();
                    input.LastConfirmedPosition = Math.Max(0, media.LastConfirmedPosition);
                    input.Started = true;
                    if (!donorConfirmed && !MediaPaused && !IsBuffering) TryConfirmProgress(input, input.LastConfirmedPosition);
                    outputReady = true;
                    UpdateVideoWindow(input);
                    Apply(resolution.Snapshot);
                    if (activeSwitchOrigin is { } origin)
                    {
                        activeSwitchOrigin = null;
                        if (origin.PreviousOccurrenceId != input.RuntimeOccurrenceId)
                        {
                            switchUndoContext = new SwitchUndoContext(origin.PreviousCandidateId, input.OccurrenceId, origin.FallbackPosition);
                            SwitchFeedbackKind = FilmSwitchFeedbackKind.Succeeded; ArmSwitchFeedbackClear(TimeSpan.FromSeconds(5));
                        }
                        else ClearSwitchFeedbackVisual();
                    }
                    _ = Track(ReadCommentsAsync(input, initialSnapshot.SessionId, client, capturedConnection), notifyError: false);
                    ConsiderShortVideoPrewarm();
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception error) when (IsActive() && resolution.Mode == "smart" && resolution.CanAutoSwitch && !isLockedResolveRequest && !IsLocalPlaybackFailure(Code(error)))
                {
                    lastMediaError = Code(error);
                }
                finally
                {
                    try
                    {
                        if (!outputReady && ReferenceEquals(pending, input))
                        {
                            if (media.Identity == input.OccurrenceId) await media.StopAsync(input.OccurrenceId);
                            pending = null;
                            page?.NotifySessionState();
                        }
                    }
                    finally { completion.TrySetResult(); }
                }
                if (!IsActive()) return;
                if (!outputReady)
                {
                    (resolution, direct) = await client.SwitchAsync(initialSnapshot.SessionId,
                        resolution.CandidateId, media.DesiredPaused, runtimeOperation.Token, lastMediaError);
                    continue;
                }
                var chapters = await media.ReadChaptersAsync(input.OccurrenceId);
                input.Chapters = chapters;
                if (!IsActive() || !ReferenceEquals(current, input)) return;
                if (chapters.Count == 0)
                {
                    ApplyChapterSegments(new FilmChapterSegments([]));
                }
                else
                {
                    var segments = await client.RecognizeChaptersAsync(initialSnapshot.SessionId,
                        input.RuntimeOccurrenceId, chapters, capturedConnection.Revoked);
                    if (!IsActive() || !ReferenceEquals(current, input)) return;
                    ApplyChapterSegments(segments);
                }
                if (input.ProgressConfirmed) QueueProgress(immediate: true);
                return;
            }
        }
        catch (OperationCanceledException) when (publication.IsCancellationRequested || !IsActive()) { }
        catch (Exception error)
        {
            if (!IsActive()) return;
            string code = Code(error);
            if (code == "SESSION_NOT_FOUND" && ReferenceEquals(client, rpc) && !IsInactiveOwner(owner))
            {
                rpc = null;
                await ReconnectAsync();
                return;
            }
            if (FilmPlaybackError.IsCancelled(code)) return;
            if (shortVideoDirection is not null)
            {
                var priorFailure = nativeTransition;
                var completionFailure = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                nativeTransition = completionFailure.Task;
                try
                {
                    await priorFailure;
                    if (!IsActive()) return;
                    if (current is { } active && media.Identity == active.OccurrenceId)
                        await media.StopAsync(active.OccurrenceId);
                    else if (media.HasOutput || media.GetShortVideoRingSnapshot().ResidentWarmSlotCount > 0)
                        await media.StopAsync();
                }
                finally { completionFailure.TrySetResult(); }
                if (!IsActive()) return;
                SetCurrentInput(null);
            }
            if ((code is not ("NO_MATCH" or "NO_VIDEO_SOURCES") ||
                (shortVideoDirection is not null && targetPage.CurrentSnapshotError != code && !(targetPage.NoSources && !targetPage.SourcesPending))) &&
                (!HasOutput || code is "STALE_SESSION" or "CLOSED"))
                SetExecutionError(code);
            if (code == "NO_MATCH" && HasOutput)
                code = request.TryGetValue("action", out var action) && action is string value ? value switch
                {
                    "pan" => "NO_MATCH_PAN", "quality" => "NO_MATCH_QUALITY", "switch" => "NO_MATCH_SWITCH", _ => code
                } : code;
            bool isManualSwitchAction = requestedAction is "switch" or "pan" or "quality";
            if (code is "NO_MATCH_SWITCH" or "NO_MATCH_PAN" or "NO_MATCH_QUALITY" && HasOutput && isManualSwitchAction)
            {
                activeSwitchOrigin = null;
                ClearSwitchFeedbackVisual();
                switchFeedbackFailureText = FilmPlaybackError.Message(code, "暂无匹配片源");
                SwitchFeedbackKind = FilmSwitchFeedbackKind.Failed;
                Changed(nameof(SwitchFeedbackText));
                ArmSwitchFeedbackClear(TimeSpan.FromSeconds(3));
                return;
            }
            if (isManualSwitchAction && HasOutput && SwitchFeedbackKind == FilmSwitchFeedbackKind.Searching) { activeSwitchOrigin = null; ClearSwitchFeedbackVisual(); }
            if (!IsOverlayPresentingPlaybackError(targetPage) && code != notifiedResolveError)
            {
                notifiedResolveError = code;
                OperationFailed?.Invoke(this, code);
            }
        }
        finally
        {
            if (snapshot is { } finalSnapshot) consumedPendingSwitchCancel = ConsumePendingSwitchCancel(finalSnapshot, final: true);
            if (ReferenceEquals(pendingPublication, publication)) pendingPublication = null;
            if (processingId == requestId) processingId = "";
            if (!consumedPendingSwitchCancel && !IsTransitioning && switchDonor is null &&
                current is { FastStartState: FastStartState.None } expiredOld &&
                snapshot?.Player.Current?.OccurrenceId != expiredOld.RuntimeOccurrenceId)
            {
                StopCurrentNativeOutput();
            }
            else if (!TrySettleDeferredTerminal() && !consumedPendingSwitchCancel && !IsTransitioning &&
                current is { FastStartState: FastStartState.None } stale &&
                snapshot?.Player.Current?.OccurrenceId != stale.RuntimeOccurrenceId)
            {
                bool donorStillAlive = switchDonor is not null && ReferenceEquals(current, switchDonor) &&
                    switchDonor.DeferredTerminal is null && HasOutput;
                if (!donorStillAlive)
                    StopCurrentNativeOutput();
                else if (!string.Equals(requestedAction, "undo_switch", StringComparison.Ordinal))
                    _ = RestoreLiveDonorRuntimeAsync(switchDonor!);
            }
            NotifyMedia();
        }

        bool IsActive() => ReferenceEquals(owner, sessionOwner) && presenting && closing is null &&
            ReferenceEquals(requestIdentity, playbackRequest) && IsCurrentPage(targetPage) &&
            !publication.IsCancellationRequested;
    }

    private async Task BlockAndResolveAsync(FilmPlaybackPage targetPage, string occurrenceId, bool wholeItem)
    {
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var state = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        var active = current ?? throw new FilmPlaybackException("STALE_SESSION");
        if (active.RuntimeOccurrenceId != occurrenceId) throw new FilmPlaybackException("STALE_SESSION");
        var capturedConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        SessionRequest? owner = sessionOwner;
        IReadOnlyDictionary<string, object?> requestIdentity = new Dictionary<string, object?>
        { ["occurrenceId"] = occurrenceId, ["wholeItem"] = wholeItem };
        playbackRequest = requestIdentity;
        notifiedResolveError = "";
        pendingPublication?.Cancel();
        var blocked = await client.BlockSourceAsync(
            state.SessionId, active.RuntimeOccurrenceId, wholeItem, capturedConnection.Revoked);
        business.NotifyLibraryChanged();
        var blockedSnapshot = new FilmPlaybackSnapshot(FilmJson.Member(blocked, "snapshot"));
        if (blockedSnapshot.SessionId != state.SessionId) throw new FilmPlaybackException("INVALID_RESPONSE");
        if (!ReferenceEquals(owner, sessionOwner) || !ReferenceEquals(requestIdentity, playbackRequest) ||
            !IsCurrentPage(targetPage) || !ReferenceEquals(current, active)) return;
        Apply(blockedSnapshot);
        if (!await StopNativeAsync(owner, requestIdentity)) return;
        if (!ReferenceEquals(owner, sessionOwner) || !ReferenceEquals(requestIdentity, playbackRequest) ||
            !IsCurrentPage(targetPage)) return;
        await ScheduleResolve(targetPage, new Dictionary<string, object?>
        {
            ["mode"] = "smart", ["action"] = "switch", ["failedCandidateId"] = active.CandidateId
        });
    }

    private bool IsOverlayPresentingPlaybackError(FilmPlaybackPage targetPage) =>
        HasOutput ? false : targetPage.ConnectionFailed || targetPage.ExecutionFailed ||
        targetPage.CurrentSnapshotError is "NO_MATCH" or "NO_VIDEO_SOURCES" or "UPSTREAM_FORMAT";

    private static void RequireResolution(FilmPlayResolution resolution, Guid sessionId)
    {
        if (resolution.SessionId != sessionId || resolution.Snapshot.SessionId != sessionId ||
            resolution.OccurrenceId.Length == 0 || resolution.CandidateId.Length == 0 || resolution.MediaResolved && resolution.Candidates.Count == 0)
            throw new FilmPlaybackException("INVALID_RESPONSE");
    }

    private void MediaStateChangedHandler(object? sender, EventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            OnMediaStateChanged();
            return;
        }
        if (!dispatcher.IsClosing)
            _ = dispatcher.EnqueueAsync(OnMediaStateChanged);
    }

    private void MediaProgressChangedHandler(object? sender, EventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            OnMediaProgressChanged();
            return;
        }
        if (Interlocked.Exchange(ref progressQueued, 1) != 0 || dispatcher.IsClosing) return;
        _ = dispatcher.EnqueueAsync(() =>
        {
            Interlocked.Exchange(ref progressQueued, 0);
            OnMediaProgressChanged();
        });
    }

    private void OnMediaStateChanged()
    {
        if (closed) return;
        if (HasOutput && ActiveNativeInput is { } input && ReferenceEquals(input, current))
        {
            double confirmed = media.LastConfirmedPosition;
            bool wasConfirmed = input.ProgressConfirmed;
            if (double.IsFinite(confirmed) && confirmed >= 0)
            { input.LastConfirmedPosition = confirmed; if (!MediaPaused && !media.IsBuffering) TryConfirmProgress(input, confirmed); }
            if (!wasConfirmed && input.ProgressConfirmed) QueueProgress(immediate: true);
            else if (MediaPaused != lastProgressPaused)
                QueueProgress(immediate: true);
        }
        ConsiderShortVideoPrewarm();
        NotifyMedia();
    }

    private static bool IsResumePositionSettled(double target, double position)
    {
        if (target <= 0) return true;
        double minSettled = target >= 2.0 ? Math.Max(1.0, target - Math.Min(15.0, target * 0.5)) : target * 0.5;
        return position > 0 && position >= minSettled;
    }
    private static void TryConfirmProgress(Input input, double position)
    {
        if (input.ProgressConfirmed) return;
        if (IsResumePositionSettled(input.TargetResumePosition, position)) input.ProgressConfirmed = true;
    }
    private void OnMediaProgressChanged()
    {
        if (closed) return;
        if (HasOutput && ActiveNativeInput is { } input && ReferenceEquals(input, current))
        {
            double confirmed = media.LastConfirmedPosition;
            bool wasConfirmed = input.ProgressConfirmed;
            if (double.IsFinite(confirmed) && confirmed >= 0)
            { input.LastConfirmedPosition = confirmed; if (!MediaPaused && !media.IsBuffering) TryConfirmProgress(input, confirmed); }
            if (Duration > 0) UpdateVideoWindow(input);
            QueueProgress(immediate: !wasConfirmed && input.ProgressConfirmed);
        }
        NotifyMedia(stateChanged: false);
    }

    private void MediaFailed(object? sender, FilmPlaybackFailedEventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            Track(ReportTerminalAsync(failed: true, args.ErrorCode, args.DuringUserSeek), notifyError: false);
            return;
        }
        if (!dispatcher.IsClosing)
            _ = dispatcher.EnqueueAsync(() => Track(ReportTerminalAsync(failed: true, args.ErrorCode, args.DuringUserSeek), notifyError: false));
    }

    private void MediaEnded(object? sender, EventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            Track(ReportTerminalAsync(failed: false, null, duringUserSeek: false), notifyError: false);
            return;
        }
        if (!dispatcher.IsClosing)
            _ = dispatcher.EnqueueAsync(() => Track(ReportTerminalAsync(failed: false, null, duringUserSeek: false), notifyError: false));
    }

    private static CommittedRecoverySnapshot Snapshot(Input input, bool paused) =>
        new(input.CandidateId, input.LastConfirmedPosition, paused, input.SourceInfo, input.EntityId, input.RouteKey, input.MediaCandidates, input.ProgressConfirmed);

    private async Task RecoverCommittedFailureAsync(FilmPlaybackPage targetPage, CommittedRecoverySnapshot recovery,
        bool isRuntimeRebind, string? failureCode)
    {
        if (!IsCurrentPage(targetPage) || rpc is not { } client || snapshot is not { } state || connection is not { } activeConnection)
            return;
        var owner = sessionOwner;
        var recoveryRequest = new Dictionary<string, object?> { ["action"] = "recover" };
        playbackRequest = recoveryRequest;
        pendingPublication?.Cancel();
        using var publication = new CancellationTokenSource();
        using var runtimeOperation = CancellationTokenSource.CreateLinkedTokenSource(publication.Token, activeConnection.Revoked);
        pendingPublication = publication;
        bool IsActive() => ReferenceEquals(owner, sessionOwner) && IsCurrentPage(targetPage) &&
            ReferenceEquals(playbackRequest, recoveryRequest) && !publication.IsCancellationRequested && !activeConnection.Revoked.IsCancellationRequested;
        try
        {
            if (!isRuntimeRebind && (failureCode == PlaybackError.UrlExpired || videoCache.IsUpstreamExpired(recovery.EntityId)))
            {
                if (current is { } expiring)
                    await RecoverUpstreamExpiryAsync(expiring, state.SessionId, client, activeConnection,
                        recovery.Position, recovery.Paused, expiredAlready: videoCache.IsUpstreamExpired(recovery.EntityId));
                return;
            }
            if (!isRuntimeRebind && recovery.EntityId is null && recovery.MediaCandidates.Count > 0 &&
                failureCode is not (PlaybackError.HttpUnauthorized or PlaybackError.HttpExpired or PlaybackError.ResourceRevoked or PlaybackError.ReadRevoked or "HTTP_401" or "HTTP_403" or "HTTP_410"))
            {
                var prior = nativeTransition;
                var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                nativeTransition = completion.Task;
                try
                {
                    await prior;
                    if (current is { Started: true } old && media.Identity == old.OccurrenceId) await media.StopAsync(old.OccurrenceId);
                    if (!IsActive()) return;
                    string occurrence = Guid.NewGuid().ToString("N");
                    SetPauseIntent(recovery.Paused);
                    await media.PlayAsync(occurrence, recovery.MediaCandidates, recovery.Position, publication.Token);
                    if (!media.HasOutput || media.Identity != occurrence) throw new FilmPlaybackException(PlaybackError.OpenFailed);
                    await media.RateAsync(occurrence, rate); await media.AspectAsync(occurrence, aspect);
                    if (!IsActive()) return;
                    var restarted = new Input(occurrence, recovery.CandidateId, recovery.SourceInfo)
                    { RuntimeOccurrenceId = current?.RuntimeOccurrenceId ?? occurrence, EntityId = recovery.EntityId,
                        RouteKey = recovery.RouteKey, MediaCandidates = recovery.MediaCandidates, Started = true, TargetResumePosition = recovery.Position,
                        LastConfirmedPosition = Math.Max(0, media.LastConfirmedPosition) };
                    restarted.ProgressConfirmed = recovery.ProgressConfirmed && IsResumePositionSettled(recovery.Position, restarted.LastConfirmedPosition);
                    SetCurrentInput(restarted); UpdateVideoWindow(restarted);
                    if (restarted.ProgressConfirmed) QueueProgress(immediate: true);
                    NotifyMedia();
                    return;
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception) { }
                finally { completion.TrySetResult(); }
            }
            if (!IsActive()) return;
            var refreshRequest = new Dictionary<string, object?> {
                ["action"] = isRuntimeRebind ? "play" : "retry", ["candidateId"] = recovery.CandidateId,
                ["paused"] = recovery.Paused, ["position"] = Math.Max(0, recovery.Position) };
            if (isRuntimeRebind) refreshRequest["mode"] = "smart";
            var refreshed = await client.ResolvePlayAsync(state.SessionId, refreshRequest, runtimeOperation.Token);
            if (!IsActive() || refreshed.Resolution.CandidateId != recovery.CandidateId)
                throw new FilmPlaybackException("MEDIA_URL_EXPIRED");
            var resolution = refreshed.Resolution;
            RequireResolution(resolution, state.SessionId);
            var next = new Input(resolution.OccurrenceId, resolution.CandidateId, resolution.SourceInfo)
            { TargetResumePosition = recovery.Position, RouteKey = resolution.RouteKey, RuntimeIndependent = refreshed.Direct, MediaCandidates = resolution.Candidates };
            if (CanCache(refreshed.Direct, resolution.ProbeMeta) && recovery.EntityId is { Length: > 0 } entityId &&
                resolution.RouteKey is { Length: > 0 } routeKey && resolution.Candidates.Count > 0)
            {
                var candidate = resolution.Candidates[0];
                var source = new CacheSource(candidate.Address, candidate.Headers, routeKey, candidate.DisplayAddress);
                var identity = await TryIdentifyAsync(source, activeConnection.Revoked, true, true);
                if (!IsActive() || identity?.EntityId != entityId) throw new FilmPlaybackException("MEDIA_URL_EXPIRED");
                next.EntityId = identity.EntityId; next.TotalBytes = identity.TotalBytes;
                var cached = await videoCache.OpenAsync(identity, source, publication.Token);
                next.MediaCandidates = [candidate with { Address = cached }];
            }
            var priorNative = nativeTransition;
            var completionNative = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            nativeTransition = completionNative.Task;
            try
            {
                await priorNative;
                if (!IsActive()) return;
                pending = next;
                page?.NotifySessionState();
                SetPauseIntent(recovery.Paused);
                await media.PlayAsync(next.OccurrenceId, next.MediaCandidates, recovery.Position,
                    next.RuntimeIndependent ? publication.Token : runtimeOperation.Token,
                    preserveFrameOnSwitch: !state.Player.ShortVideo);
                if (!media.HasOutput || media.Identity != next.OccurrenceId) throw new FilmPlaybackException(PlaybackError.OpenFailed);
                await media.RateAsync(next.OccurrenceId, rate); await media.AspectAsync(next.OccurrenceId, aspect);
                if (!IsActive()) return;
                SetCurrentInput(next); pending = null; next.Started = true;
                next.LastConfirmedPosition = Math.Max(0, media.LastConfirmedPosition);
                next.ProgressConfirmed = recovery.ProgressConfirmed && IsResumePositionSettled(recovery.Position, next.LastConfirmedPosition);
                UpdateVideoWindow(next); Apply(resolution.Snapshot);
                _ = Track(ReadCommentsAsync(next, state.SessionId, client, activeConnection), notifyError: false);
                var chapters = await media.ReadChaptersAsync(next.OccurrenceId);
                next.Chapters = chapters;
                if (IsActive() && ReferenceEquals(current, next))
                {
                    if (chapters.Count == 0)
                        ApplyChapterSegments(new FilmChapterSegments([]));
                    else
                    {
                        var segments = await client.RecognizeChaptersAsync(state.SessionId, next.RuntimeOccurrenceId, chapters, activeConnection.Revoked);
                        if (IsActive() && ReferenceEquals(current, next)) ApplyChapterSegments(segments);
                    }
                }
                if (next.ProgressConfirmed) QueueProgress(immediate: true); NotifyMedia();
            }
            finally
            {
                if (ReferenceEquals(pending, next)) pending = null;
                completionNative.TrySetResult();
            }
        }
        catch (OperationCanceledException) when (!IsActive()) { }
        catch (Exception) when (IsActive())
        {
            var priorFailure = nativeTransition;
            var completionFailure = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            nativeTransition = completionFailure.Task;
            try
            {
                await priorFailure;
                if (current is { Started: true } old && media.Identity == old.OccurrenceId) await media.StopAsync(old.OccurrenceId);
                SetCurrentInput(null); SetExecutionError("MEDIA_URL_EXPIRED"); NotifyMedia();
            }
            finally { completionFailure.TrySetResult(); }
        }
        finally
        {
            if (ReferenceEquals(pendingPublication, publication)) pendingPublication = null;
            TrySettleDeferredTerminal();
        }
    }

    private async Task<bool> ActivateDeferredUpstreamAsync(Input input, Transport client, Guid sessionId,
        RuntimeConnection capturedConnection, string entityId, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        await dispatcher.EnqueueAsync(() => RecoverUpstreamExpiryAsync(input, sessionId, client, capturedConnection,
            Math.Max(0, input.LastConfirmedPosition), media.IsPaused, expiredAlready: false, deferred: true));
        return ReferenceEquals(current, input) && input.EntityId == entityId && input.FastStartState == FastStartState.None;
    }

    private async Task RecoverUpstreamExpiryAsync(Input input, Guid sessionId, Transport client,
        RuntimeConnection activeConnection, double position, bool paused, bool expiredAlready, bool deferred = false)
    {
        if (!ReferenceEquals(current, input) || page is not { } activePage || !IsCurrentPage(activePage) || activeConnection.Revoked.IsCancellationRequested) return;
        string? oldEntityId = input.EntityId;
        async Task<bool> AdoptAsync(FilmPlayResolution resolution, FilmPlaybackCandidate candidate,
            CacheSource source, FilmVideoIdentity identity)
        {
            if (!ReferenceEquals(current, input) || activeConnection.Revoked.IsCancellationRequested) return false;
            if (oldEntityId is not null && identity.EntityId == oldEntityId)
            {
                await videoCache.SwapUpstream(identity, source, activeConnection.Revoked);
                input.RuntimeOccurrenceId = resolution.OccurrenceId;
                input.CandidateId = resolution.CandidateId;
                input.SourceInfo = resolution.SourceInfo;
                input.RouteKey = resolution.RouteKey;
                input.FastStartState = FastStartState.None;
                input.PendingSourceInfo = null;
                input.TotalBytes = identity.TotalBytes;
                input.DisplayAddressOverride = candidate.DisplayAddress ?? candidate.Address;
                Changed(nameof(CurrentUrl));
                await SaveEpisodeEntityAsync(resolution, input, candidate, identity, activeConnection.Revoked);
                input.TerminalReported = false;
                Apply(resolution.Snapshot);
                NotifyMedia();
                return true;
            }

            var oldRouteKey = input.RouteKey;
            bool adoptedLocalCenc = IsLocalProgressiveCenc(candidate.Address);
            var cacheAddress = await videoCache.OpenAsync(identity, source, activeConnection.Revoked);
            var candidates = resolution.Candidates.Select(item => item with { Address = cacheAddress }).ToArray();
            var next = new Input(resolution.OccurrenceId, resolution.CandidateId, resolution.SourceInfo)
            {
                RouteKey = adoptedLocalCenc ? "" : resolution.RouteKey,
                IsLocalCenc = adoptedLocalCenc,
                EntityId = identity.EntityId, TotalBytes = identity.TotalBytes,
                MediaCandidates = candidates, TargetResumePosition = position
            };
            var priorNative = nativeTransition;
            var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            nativeTransition = completion.Task;
            try
            {
                await priorNative;
                if (!ReferenceEquals(current, input) || activeConnection.Revoked.IsCancellationRequested) return false;
                if (HasOutput && current is { ProgressConfirmed: true }) next.ProgressConfirmed = true;
                pending = next;
                page?.NotifySessionState();
                SetPauseIntent(paused);
                await media.PlayAsync(next.OccurrenceId, candidates, HasOutput ? Position : position, activeConnection.Revoked,
                    preserveFrameOnSwitch: !(snapshot?.Player.ShortVideo == true));
                if (!media.HasOutput || media.Identity != next.OccurrenceId) throw new FilmPlaybackException(PlaybackError.OpenFailed);
                await media.RateAsync(next.OccurrenceId, rate);
                await media.AspectAsync(next.OccurrenceId, aspect);
                SetCurrentInput(next);
                pending = null;
                await RegisterCurrentShortVideoEntityAsync(resolution.Snapshot, next, CurrentEpisodeOrder(resolution.Snapshot),
                    0, activeConnection.Revoked, oldEntityId);
                if (oldEntityId is not null) await videoCache.DiscardEntityAsync(oldEntityId, activeConnection.Revoked);
                if (oldRouteKey is { Length: > 0 })
                    await client.CallAsync("session.command", new Dictionary<string, object?>
                    {
                        ["sessionId"] = sessionId.ToString(), ["action"] = "route.invalidate", ["routeKey"] = oldRouteKey
                    }, activeConnection.Revoked);
                await SaveEpisodeEntityAsync(resolution, next, candidate, identity, activeConnection.Revoked);
                next.Started = true;
                next.LastConfirmedPosition = Math.Max(0, media.LastConfirmedPosition);
                next.ProgressConfirmed = input.ProgressConfirmed && IsResumePositionSettled(position, next.LastConfirmedPosition);
                UpdateVideoWindow(next);
                Apply(resolution.Snapshot);
                if (next.ProgressConfirmed) QueueProgress(immediate: true);
                NotifyMedia();
                return true;
            }
            finally
            {
                if (ReferenceEquals(pending, next)) pending = null;
                completion.TrySetResult();
                TrySettleDeferredTerminal();
            }
        }

        if (!expiredAlready && oldEntityId is not null)
        {
            try
            {
                var raw = await client.CallAsync("play.resolve", new Dictionary<string, object?>
                {
                    ["sessionId"] = sessionId.ToString(), ["action"] = "refresh_upstream", ["candidateId"] = input.CandidateId
                }, activeConnection.Revoked);
                string routeKey = FilmJson.Text(raw, "routeKey");
                var candidates = PlayPayloadResolver.Read(FilmJson.Member(raw, "play"));
                var candidate = candidates.FirstOrDefault();
                if (candidate is not null)
                {
                    bool localCenc = IsLocalProgressiveCenc(candidate.Address);
                    var source = new CacheSource(candidate.Address, candidate.Headers, localCenc ? "" : (routeKey.Length > 0 ? routeKey : input.RouteKey ?? ""), candidate.DisplayAddress);
                    var identity = await TryIdentifyAsync(source, activeConnection.Revoked, associateRoute: false, allowFailover: true);
                    if (identity is not null && ReferenceEquals(current, input))
                    {
                        if (oldEntityId != identity.EntityId && snapshot is { } state)
                        {
                            if (deferred) videoCache.ExpireBinding(oldEntityId);
                            var resolution = new FilmPlayResolution(sessionId, input.RuntimeOccurrenceId, input.CandidateId,
                                state.Player.CanAutoSwitch, "smart", candidates, input.SourceInfo,
                                position, paused, state, source.RouteKey, FilmJson.Member(raw, "probeMeta"), identity.EntityId);
                            await AdoptAsync(resolution, candidate, source, identity);
                            return;
                        }
                        var displayAddress = candidate.DisplayAddress ?? candidate.Address;
                        input.RouteKey = source.RouteKey;
                        if (localCenc) input.IsLocalCenc = true;
                        if (deferred)
                        {
                            input.PendingUpstreamIdentity = identity;
                            await HandleFastStartDownloadTriggeredAsync(input, client, sessionId, activeConnection,
                                identity.EntityId, displayAddress, activeConnection.Revoked);
                        }
                        await videoCache.SwapUpstream(identity, source, activeConnection.Revoked);
                        if (!localCenc && !displayAddress.IsLoopback)
                        {
                            input.DisplayAddressOverride = displayAddress;
                            await videoCache.UpdateEpisodeDisplayUrlAsync(identity.EntityId, source.RouteKey, displayAddress.AbsoluteUri, activeConnection.Revoked);
                        }
                        Changed(nameof(CurrentUrl));
                        return;
                    }
                }
            }
            catch (OperationCanceledException) when (activeConnection.Revoked.IsCancellationRequested) { return; }
            catch (Exception) { }
        }

        if (deferred && oldEntityId is not null) videoCache.ExpireBinding(oldEntityId);
        string lockedQuality = input.SourceInfo.Quality;
        if (string.IsNullOrWhiteSpace(lockedQuality))
        {
            int height = media.VideoHeight;
            lockedQuality = height >= 2160 ? "4k" : height >= 1080 ? "1080p" : height >= 720 ? "720p" : height > 0 ? "480p" : "";
        }
        if (string.IsNullOrWhiteSpace(lockedQuality) || snapshot?.Player.CanAutoSwitch != true)
        {
            SetExecutionError("MEDIA_URL_EXPIRED");
            page?.NotifyNotice("上游视频已失效");
            OperationFailed?.Invoke(this, "MEDIA_URL_EXPIRED");
            return;
        }

        var excluded = new HashSet<string>(StringComparer.Ordinal) { input.CandidateId };
        for (;;)
        {
            try
            {
                var request = new Dictionary<string, object?>
                {
                    ["mode"] = "smart", ["action"] = "switch", ["failedCandidateId"] = input.CandidateId,
                    ["lockQuality"] = lockedQuality, ["excludeCandidateIds"] = excluded.ToArray(),
                    ["position"] = Math.Max(0, position), ["paused"] = paused,
                    ["failureCode"] = "MEDIA_URL_EXPIRED"
                };
                var switched = await client.ResolvePlayAsync(sessionId, request, activeConnection.Revoked);
                var candidate = switched.Resolution.Candidates.FirstOrDefault();
                if (candidate is null) throw new FilmPlaybackException("MEDIA_URL_EXPIRED");
                excluded.Add(switched.Resolution.CandidateId);
                bool localCenc = IsLocalProgressiveCenc(candidate.Address);
                var source = new CacheSource(candidate.Address, candidate.Headers, localCenc ? "" : (switched.Resolution.RouteKey ?? ""), candidate.DisplayAddress);
                var identity = await TryIdentifyAsync(source, activeConnection.Revoked, associateRoute: !localCenc, allowFailover: true);
                if (identity is null) continue;
                if (await AdoptAsync(switched.Resolution, candidate, source, identity)) return;
                return;
            }
            catch (OperationCanceledException) when (activeConnection.Revoked.IsCancellationRequested) { return; }
            catch (Exception) { break; }
        }
        if (ReferenceEquals(current, input))
        {
            SetExecutionError("MEDIA_URL_EXPIRED");
            page?.NotifyNotice("上游视频已失效");
            OperationFailed?.Invoke(this, "MEDIA_URL_EXPIRED");
        }
    }

    private bool TrySettleDeferredTerminal()
    {
        if (IsTransitioning || current is not { DeferredTerminal: { } deferred } terminalCurrent) return false;
        terminalCurrent.DeferredTerminal = null;
        _ = Track(ReportTerminalAsync(deferred.Failed, deferred.Code, deferred.DuringUserSeek), notifyError: false);
        return true;
    }

    private async Task ReportTerminalAsync(bool failed, string? code, bool duringUserSeek)
    {
        if (failed && FilmPlaybackError.IsCancelled(code)) return;
        var input = ActiveNativeInput ?? current;
        if (input is null || (!input.Started && !ReferenceEquals(input, pending)) || snapshot is not { } state || rpc is not { } client ||
            connection is not { Revoked.IsCancellationRequested: false } activeConnection ||
            media.Identity != input.OccurrenceId || input.TerminalReported || (!failed && !input.ProgressConfirmed && media.PositionSeconds <= 0)) return;
        if (IsTransitioning)
        {
            input.DeferredTerminal ??= (failed, code, duringUserSeek);
            NotifyMedia();
            return;
        }
        double position = duringUserSeek ? input.LastConfirmedPosition : media.PositionSeconds;
        double duration = media.DurationSeconds;
        bool paused = media.IsPaused;
        input.TerminalReported = true;
        SessionRequest? owner = sessionOwner;
        IReadOnlyDictionary<string, object?>? requestIdentity = playbackRequest;
        var targetPage = page;
        try
        {
            bool upstreamExpired = videoCache.IsUpstreamExpired(input.EntityId);
            bool truncatedExpiredEof = !failed && upstreamExpired && input.EntityId is string entityId &&
                !videoCache.IsTailCached(entityId) && duration > 0 && position + 2.0 < duration;
            if ((failed && (string.Equals(code, PlaybackError.UrlExpired, StringComparison.Ordinal) || upstreamExpired)) || truncatedExpiredEof)
            {
                await RecoverUpstreamExpiryAsync(input, state.SessionId, client, activeConnection,
                    Math.Max(0, position), paused, expiredAlready: upstreamExpired);
                return;
            }
            try
            {
                if (input.ProgressConfirmed) await FlushTerminalProgressAsync(input, state, client, activeConnection,
                    position, duration, paused, ended: !failed);
            }
            catch (OperationCanceledException) when (activeConnection.Revoked.IsCancellationRequested) { return; }
            catch (Exception) { }
            if (targetPage is null || !ReferenceEquals(owner, sessionOwner) || !ReferenceEquals(requestIdentity, playbackRequest) ||
                !IsCurrentPage(targetPage) || !ReferenceEquals(current, input)) return;
            if (failed && duringUserSeek)
            {
                string seekError = code ?? PlaybackError.ReadSeekFailed;
                SetExecutionError(seekError);
                OperationFailed?.Invoke(this, seekError);
                return;
            }
            if (failed && IsLocalPlaybackFailure(code ?? ""))
                throw new FilmPlaybackException(code ?? PlaybackError.PlaybackFailed);
            if (failed)
            {
                await RecoverCommittedFailureAsync(targetPage, Snapshot(input, paused) with { Position = Math.Max(0, position) },
                    isRuntimeRebind: false, failureCode: code);
                return;
            }
            if (!failed && state.Player.ShortVideo)
                videoCache.ClearShortVideoPausedPosition(state.SessionId, CurrentEpisodeOrder(state));
            if (state.Player.CanNext != true) return;
            await ScheduleResolve(targetPage, new Dictionary<string, object?>
            {
                ["mode"] = "smart", ["action"] = "next", ["paused"] = false
            }, immediateSwitch: true);
        }
        catch (OperationCanceledException) when (activeConnection.Revoked.IsCancellationRequested ||
            !ReferenceEquals(owner, sessionOwner) || !ReferenceEquals(requestIdentity, playbackRequest))
        {
        }
        catch (Exception error) when (ReferenceEquals(owner, sessionOwner) && ReferenceEquals(requestIdentity, playbackRequest))
        {
            string failure = Code(error);
            if (FilmPlaybackError.IsCancelled(failure)) return;
            if (ReferenceEquals(current, input))
            {
                if (media.Identity == input.OccurrenceId)
                    await media.StopAsync(input.OccurrenceId);
                SetCurrentInput(null);
            }
            SetExecutionError(failure);
            if (targetPage is null || !IsOverlayPresentingPlaybackError(targetPage)) OperationFailed?.Invoke(this, failure);
        }
        finally
        {
            NotifyMedia();
        }
    }

    private static string ProgressOccurrenceKey(Input input) =>
        input.FastStartState == FastStartState.OfflineComplete ? input.OccurrenceId : input.RuntimeOccurrenceId;

    private bool CanReportProgress(
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out Input? input,
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out FilmPlaybackSnapshot? state,
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out Transport? client,
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out RuntimeConnection? activeConnection)
    {
        if (current is { Started: true } currentInput && snapshot is { } currentState && rpc is { } currentClient &&
            connection is { Revoked.IsCancellationRequested: false } currentConnection && HasOutput &&
            (currentInput.FastStartState == FastStartState.OfflineComplete ||
                (currentInput.ProgressConfirmed && currentState.Player.Current?.OccurrenceId == currentInput.RuntimeOccurrenceId)))
        {
            input = currentInput;
            state = currentState;
            client = currentClient;
            activeConnection = currentConnection;
            return true;
        }
        input = null;
        state = null;
        client = null;
        activeConnection = null;
        return false;
    }

    private void QueueProgress(bool immediate = false)
    {
        if (closed || closing is not null) return;
        if (!CanReportProgress(out var input, out _, out _, out _)) return;
        string occKey = ProgressOccurrenceKey(input);
        bool inflight = progress is { IsCompleted: false };
        if (!inflight && occKey == lastProgressOccurrenceId && MediaPaused == lastProgressPaused &&
            Position == lastProgressPosition && Duration == lastProgressDuration)
            return;
        if (!immediate && MediaPaused == lastProgressPaused && occKey == lastProgressOccurrenceId &&
            Environment.TickCount64 - lastProgressSentTick < ProgressIntervalMs)
            return;
        progressDirty = true;
        if (!inflight) progress = Track(ProgressCoreAsync(), notifyError: false);
    }

    private async Task ProgressCoreAsync()
    {
        while (progressDirty && !closed && closing is null)
        {
            progressDirty = false;
            if (!CanReportProgress(out var input, out var state, out var client, out var activeConnection)) return;
            double position = Position;
            double duration = Duration;
            bool paused = MediaPaused;
            string occKey = ProgressOccurrenceKey(input);
            if (occKey == lastProgressOccurrenceId && paused == lastProgressPaused &&
                position == lastProgressPosition && duration == lastProgressDuration)
                continue;
            await SendProgressAsync(input, state, client, activeConnection, position, duration, paused, ended: false);
        }
    }

    private async Task SendProgressAsync(Input input, FilmPlaybackSnapshot state, Transport client,
        RuntimeConnection activeConnection, double position, double duration, bool paused, bool ended)
    {
        lastProgressSentTick = Environment.TickCount64;
        if (input.FastStartState == FastStartState.OfflineComplete && input.FastStartMeta is { } meta)
            await client.ReportFastStartFallbackAsync(state.SessionId, position, duration, paused, meta, activeConnection.Revoked, ended);
        else
            await client.ReportProgressAsync(state.SessionId, input.RuntimeOccurrenceId, position, duration, paused, activeConnection.Revoked, ended);
        lastProgressOccurrenceId = ProgressOccurrenceKey(input);
        lastProgressPaused = paused;
        lastProgressPosition = position;
        lastProgressDuration = duration;
    }

    private async Task FlushProgressAsync()
    {
        await DrainProgressAsync();
        if (!CanReportProgress(out var input, out var state, out var client, out var activeConnection)) return;
        double position = Position;
        double duration = Duration;
        bool paused = MediaPaused;
        string occKey = ProgressOccurrenceKey(input);
        if (occKey == lastProgressOccurrenceId && paused == lastProgressPaused &&
            position == lastProgressPosition && duration == lastProgressDuration)
            return;
        var flushTask = SendProgressAsync(input, state, client, activeConnection, position, duration, paused, ended: false);
        progress = flushTask;
        try { await flushTask; }
        finally
        {
            if (progressDirty && ReferenceEquals(progress, flushTask) && !closed && closing is null)
                progress = Track(ProgressCoreAsync(), notifyError: false);
        }
    }

    private async Task FlushTerminalProgressAsync(Input input, FilmPlaybackSnapshot state, Transport client,
        RuntimeConnection activeConnection, double position, double duration, bool paused, bool ended)
    {
        await DrainProgressAsync();
        var flushTask = SendProgressAsync(input, state, client, activeConnection, position, duration, paused, ended);
        progress = flushTask;
        try { await flushTask; }
        finally
        {
            if (progressDirty && ReferenceEquals(progress, flushTask) && !closed && closing is null)
                progress = Track(ProgressCoreAsync(), notifyError: false);
        }
    }

    private async Task DrainProgressAsync()
    {
        progressDirty = false;
        while (progress is { IsCompleted: false } inflight)
        {
            try { await inflight; } catch { }
        }
    }

    internal Task SkipSegmentAsync(FilmPlaybackPage targetPage, double seconds)
    {
        RequirePage(targetPage);
        return SeekAsync(Math.Max(0, seconds));
    }
    public Task ReceiveSearchPlaybackAsync(FilmCardItem item, CancellationToken token = default)
    {
        ArgumentNullException.ThrowIfNull(item);
        token.ThrowIfCancellationRequested();
        if (closed) throw new InvalidOperationException("CLOSED");
        var entry = (item.Entry ?? item.SearchContext?.Entry)?.Own()
            ?? throw new ArgumentException("Missing film business identity.", nameof(item));
        entry.Validate();
        var context = item.SearchContext;
        var page = context is null ? null : playbackPages.Values.FirstOrDefault(candidate =>
            ReferenceEquals(candidate.SearchContext, context));
        if (page is null)
        {
            page = new FilmPlaybackPage(item with { Entry = entry }, entry, this, library, dispatcher, business);
            page.SeedCachedPresentation(TryGetCachedPresentation(entry));
            playbackPages.Add(page.NavigationIdentity, page);
        }
        else
        {
            page.UpdateItem(item with { Entry = entry });
        }
        SelectPage(page);
        return Task.CompletedTask;
    }

    public void RetainNavigationLocations(IReadOnlySet<string> locations)
    {
        retainedNavigationLocations = locations;
        ReleaseUnreachablePages();
    }

    private void SelectPage(FilmPlaybackPage selected)
    {
        Playback = selected;
        ReleaseUnreachablePages();
        Changed(nameof(Playback)); Changed(nameof(HasPlayback));
        Changed(nameof(DisplayPosition)); Changed(nameof(DisplayDuration)); Changed(nameof(ProgressLabel)); Changed(nameof(ProgressConfirmed));
    }

    private void ReleaseUnreachablePages()
    {
        foreach (var entry in playbackPages.Where(entry => !ReferenceEquals(entry.Value, Playback) &&
            !retainedNavigationLocations.Contains($"{FilmCapability.PlaybackRoute}:{entry.Key}")).ToArray())
        {
            entry.Value.Release();
            playbackPages.Remove(entry.Key);
        }
    }

    public async Task<bool> SelectPlaybackAsync(FilmCardItem item, CancellationToken token)
    {
        if (item.Entry is not { } entry)
            throw new FilmPlaybackException("CAPABILITY_UNAVAILABLE");
        entry = entry.Own();
        entry.Validate();
        var selected = new FilmPlaybackPage(item with { Entry = entry }, entry, this, library, dispatcher, business);
        selected.SeedCachedPresentation(TryGetCachedPresentation(entry));
        playbackPages.Add(selected.NavigationIdentity, selected);
        SelectPage(selected);
        await OpenPageSessionAsync(selected, token);
        return ReferenceEquals(Playback, selected) && !closed;
    }

    internal async Task OpenPageSessionAsync(FilmPlaybackPage page, CancellationToken token, bool restoreOnly = false)
    {
        if (!ReferenceEquals(Playback, page) || closed) return;
        if (restoreOnly && !HasSession && IsCurrentPage(page) && snapshot is not null &&
            openRequest is { } existing && ReferenceEquals(existing.Page, page))
        {
            await ReconnectAsync(token);
            if (ReferenceEquals(Playback, page) && !closed)
                await page.LoadFavoriteAsync();
            return;
        }
        await this.OpenAsync(page, new
        {
            restoreOnly = restoreOnly,
            entry = page.Entry.Wire(),
            searchReference = page.SearchContext?.Reference
        }, token);
        if (ReferenceEquals(Playback, page) && !closed)
            await page.LoadFavoriteAsync();
    }

    internal static async Task<RuntimeConnection> ConnectPlaybackRuntimeAsync(FilmSourceService sources,
        Func<CancellationToken, Task<RuntimeConnection>> capture, bool reconnect, CancellationToken token)
    {
        if (reconnect) await sources.RefreshAsync(token);
        await sources.StartAsync(token);
        var borrowed = await capture(token);
        borrowed.Revoked.ThrowIfCancellationRequested();
        return borrowed;
    }

    private void FavoritesChanged(object? sender, EventArgs args)
    {
        if (dispatcher.IsClosing) return;
        _ = dispatcher.EnqueueAsync(new Action(() =>
        {
            if (closed) return;
            favoriteDirty = true;
            if (favoriteRefresh is { IsCompleted: false }) return;
            favoriteRefresh = RefreshFavoritesAsync();
            Track(favoriteRefresh);
        }));
    }

    private async Task RefreshFavoritesAsync()
    {
        while (favoriteDirty && !closed)
        {
            favoriteDirty = false;
            var active = Playback;
            if (active is null) continue;
            string activeTargetId = active.TargetId;
            var targets = playbackPages.Values
                .Where(candidate => ReferenceEquals(candidate, active) ||
                    string.Equals(candidate.TargetId, activeTargetId, StringComparison.Ordinal))
                .ToArray();
            foreach (var candidate in targets) await candidate.LoadFavoriteAsync();
        }
    }

    public async Task ExecuteMediaShortcutAsync(MediaShortcutAction action)
    {
        if (closed) return;
        try
        {
            switch (action)
            {
                case MediaShortcutAction.TogglePlayback:
                    await TogglePlaybackAsync();
                    break;
                case MediaShortcutAction.Previous:
                case MediaShortcutAction.Next:
                    if (this.HasSession) await StepAsync(action == MediaShortcutAction.Next);
                    break;
                case MediaShortcutAction.VolumeUp:
                case MediaShortcutAction.VolumeDown:
                    if (this.HasOutput)
                        this.Volume = Math.Clamp(this.Volume + (action == MediaShortcutAction.VolumeUp ? 5 : -5), 0, 100);
                    break;
                default:
                    break;
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (!closed && !FilmPlaybackError.IsCancelled(error))
                OperationFailed?.Invoke(this, Code(error));
        }
    }
    private void OnNativeVolumeCheck(object? sender, EventArgs args)
    {
        if (!dispatcher.HasThreadAccess)
        {
            dispatcher.Queue.TryEnqueue(() => OnNativeVolumeCheck(sender, args));
            return;
        }
        int pct = media.Volume;
        if (pct == persistedVolumePct || closed) return;
        persistedVolumePct = pct;
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        operations.Add(completion.Task);
        _ = SaveAsync();
        async Task SaveAsync()
        {
            try { await business.SavePlaybackVolumeAsync(pct / 100.0); }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Storage, "film.volume", "save.failed", error: error);
                if (!closed && !FilmPlaybackError.IsCancelled(error)) OperationFailed?.Invoke(this, Code(error));
            }
            finally { operations.Remove(completion.Task); completion.TrySetResult(); }
        }
    }
    public async Task<double> ExportPlaybackVolumeTransferAsync(CancellationToken ct = default) => await business.TryReadPlaybackVolumeAsync(ct) ?? Math.Clamp(media.Volume / 100.0, 0, 1);
    public async Task ImportPlaybackVolumeTransferAsync(double volume, CancellationToken ct = default)
    {
        double clamped = Math.Clamp(volume, 0, 1);
        int pct = Math.Clamp((int)Math.Round(clamped * 100, MidpointRounding.AwayFromZero), 0, 100);
        persistedVolumePct = pct;
        await business.SavePlaybackVolumeAsync(clamped, ct);
        media.Volume = pct;
    }

    public FilmPlaybackPage? Playback { get; private set; }
    public bool HasPlayback => Playback is not null;
    public FilmPlaybackMediaState PlaybackMedia => new(MediaIdentity, MediaTitle, HasOutput, IsPlaying, Position, Duration);
    public Task StepAsync(bool next) => Playback is { } selected ? StepAsync(selected, next) : Task.CompletedTask;
    public Task ResumePlaybackAsync() => HasOutput ? SetPausedAsync(false) : Task.CompletedTask;
    public Task PausePlaybackAsync() => HasOutput ? SetPausedAsync(true) : Task.CompletedTask;
    public Task StopPlaybackAsync() => CommandAsync("stop");
    public Task SeekPlaybackAsync(double seconds) => SeekAsync(seconds);
    internal FilmPlaybackPage RestorePage(string identity)
    {
        var selected = playbackPages.TryGetValue(identity, out var page) ? page : throw new ArgumentException("Unknown film playback location.", nameof(identity));
        SelectPage(selected);
        return selected;
    }
    internal async Task InitializeAsync(CancellationToken token)
    {
        if (await business.TryReadPlaybackVolumeAsync(token) is { } volume)
        {
            persistedVolumePct = Math.Clamp((int)Math.Round(volume * 100, MidpointRounding.AwayFromZero), 0, 100);
            media.Volume = persistedVolumePct;
        }
    }


    public bool NoOutput => !HasOutput;
    public double BufferedFraction => Duration > 0 ? Math.Clamp(BufferedUntil / Duration, 0, 1) : 0;
    public double PlaybackRate => Rate;
    public string? PlaybackAspect => Aspect;
    public string ProgressLabel => $"{FilmJson.Time(DisplayPosition)} / {FilmJson.Time(DisplayDuration)}";
    internal string? CurrentOccurrenceId => snapshot?.Player.Current?.OccurrenceId;
    internal string? CurrentCandidateId => snapshot?.Player.Current?.CandidateId;
    internal string? BlockOccurrenceId => CurrentOccurrenceId;
    private FilmChapterSegments chapterSegments = new([]);
    private MpvDiagnostics? snapshotDiagnostics;
    internal MpvDiagnostics? SnapshotDiagnostics => snapshotDiagnostics;
    private void ApplyDiagnostics(MpvDiagnostics value) => snapshotDiagnostics = value;
    internal Task SkipIntroAsync() => SkipSegmentAsync("intro");
    internal Task SkipOutroAsync() => SkipSegmentAsync("outro");
    private Task SkipSegmentAsync(string kind)
    {
        var segment = chapterSegments.Segments.FirstOrDefault(value => value.Kind == kind && Position >= value.Start && Position < value.End);
        return segment is null || page is null ? Task.CompletedTask : SkipSegmentAsync(page, segment.End);
    }
    public bool SkipIntroVisible => chapterSegments.Segments.Any(segment => segment.Kind == "intro" &&
        Position >= segment.Start && Position < segment.End);
    public bool SkipOutroVisible => chapterSegments.Segments.Any(segment => segment.Kind == "outro" &&
        Position >= segment.Start && Position < segment.End);

    internal void ApplyChapterSegments(FilmChapterSegments value)
    {
        chapterSegments = value;
        NotifyMedia(stateChanged: false);
    }

    private IReadOnlyList<FilmTrackOption> videoTracks = [];
    private IReadOnlyList<FilmTrackOption> audioTracks = [];
    private IReadOnlyList<FilmTrackOption> subtitleTracks = [];
    private IReadOnlyList<FilmChapterOption> chapterOptions = [];
    private int? selectedVideoTrackIndex;
    private int? selectedAudioTrackIndex;
    private int? selectedSubtitleTrackIndex;
    private int activeChapterIndex = -1;
    private string activeChapterTitle = "";

    public IReadOnlyList<FilmTrackOption> VideoTracks => videoTracks;
    public IReadOnlyList<FilmTrackOption> AudioTracks => audioTracks;
    public IReadOnlyList<FilmTrackOption> SubtitleTracks => subtitleTracks;
    public IReadOnlyList<FilmChapterOption> Chapters => chapterOptions;
    public bool HasMultipleVideoTracks => videoTracks.Count > 1;
    public bool HasAudioTracks => audioTracks.Count > 0;
    public bool HasSubtitleTracks => subtitleTracks.Count > 0;
    public bool HasChapters => chapterOptions.Count > 0;
    public int? SelectedVideoTrackIndex => selectedVideoTrackIndex;
    public int? SelectedAudioTrackIndex => selectedAudioTrackIndex;
    public int? SelectedSubtitleTrackIndex => selectedSubtitleTrackIndex;
    public string SelectedVideoTrackLabel => videoTracks.FirstOrDefault(t => t.IsSelected)?.Label ?? "";
    public string SelectedAudioTrackLabel => audioTracks.FirstOrDefault(t => t.IsSelected)?.Label ?? "";
    public string SelectedSubtitleTrackLabel => subtitleTracks.FirstOrDefault(t => t.IsSelected)?.Label ?? "";
    public int ActiveChapterIndex => activeChapterIndex;
    public string ActiveChapterTitle => activeChapterTitle;

    private FilmMediaTracks? projectedTracks;
    private IReadOnlyList<FilmMediaChapter>? projectedChapters;
    private void SyncTracks(FilmMediaTracks? tracks)
    {
        if (ReferenceEquals(projectedTracks, tracks)) return;
        projectedTracks = tracks;
        ApplyTrackOptions(ref videoTracks, BuildTrackOptions(tracks?.Video, tracks?.VideoIndex, false));
        ApplyTrackOptions(ref audioTracks, BuildTrackOptions(tracks?.Audio, tracks?.AudioIndex, false));
        ApplyTrackOptions(ref subtitleTracks, BuildTrackOptions(tracks?.Subtitles, tracks?.SubtitleIndex, true));
        selectedVideoTrackIndex = tracks?.VideoIndex;
        selectedAudioTrackIndex = tracks?.AudioIndex;
        selectedSubtitleTrackIndex = tracks?.SubtitleIndex;
        Changed(nameof(VideoTracks)); Changed(nameof(AudioTracks)); Changed(nameof(SubtitleTracks));
        Changed(nameof(HasMultipleVideoTracks)); Changed(nameof(HasAudioTracks)); Changed(nameof(HasSubtitleTracks));
        Changed(nameof(SelectedVideoTrackIndex)); Changed(nameof(SelectedAudioTrackIndex)); Changed(nameof(SelectedSubtitleTrackIndex));
        Changed(nameof(SelectedVideoTrackLabel)); Changed(nameof(SelectedAudioTrackLabel)); Changed(nameof(SelectedSubtitleTrackLabel));
    }
    private void SyncChapters(IReadOnlyList<FilmMediaChapter> chapters, double position)
    {
        if (!ReferenceEquals(projectedChapters, chapters))
        {
            projectedChapters = chapters;
            if (!chapterOptions.Select(ch => (ch.Index, ch.Title, ch.StartSeconds, ch.EndSeconds))
                .SequenceEqual(chapters.Select(ch => (ch.Index, ch.Title.Trim().Length > 0 ? ch.Title.Trim() : $"章节 {ch.Index + 1}", ch.StartSeconds, ch.EndSeconds))))
            {
                chapterOptions = chapters.Select((ch, index) => new FilmChapterOption(ch.Index,
                    ch.Title.Trim().Length > 0 ? ch.Title.Trim() : $"章节 {index + 1}", ch.StartSeconds, ch.EndSeconds, false)).ToArray();
                activeChapterIndex = -1;
                activeChapterTitle = "";
                Changed(nameof(Chapters)); Changed(nameof(HasChapters));
            }
        }
        int indexNow = -1;
        if (HasOutput && double.IsFinite(position))
        {
            for (int i = chapterOptions.Count - 1; i >= 0; i--)
                if (position >= chapterOptions[i].StartSeconds) { indexNow = i; break; }
        }
        if (activeChapterIndex == indexNow) return;
        for (int index = 0; index < chapterOptions.Count; index++) chapterOptions[index].SetCurrent(index == indexNow);
        activeChapterIndex = indexNow;
        activeChapterTitle = indexNow >= 0 ? chapterOptions[indexNow].Title : "";
        Changed(nameof(ActiveChapterIndex)); Changed(nameof(ActiveChapterTitle));
    }

    internal Task SelectChapterAsync(FilmChapterOption chapter)
    {
        ArgumentNullException.ThrowIfNull(chapter);
        double target = Duration > 0
            ? Math.Clamp(chapter.StartSeconds, 0, Duration)
            : Math.Max(0, chapter.StartSeconds);
        return SeekAsync(target);
    }

    private static FilmTrackOption[] BuildTrackOptions(IReadOnlyList<FilmMediaTrack>? items,
        int? selectedIndex, bool includeDisable)
    {
        if (items is null || items.Count == 0) return [];
        var list = new List<FilmTrackOption>(items.Count + (includeDisable ? 1 : 0));
        if (includeDisable)
            list.Add(new FilmTrackOption(null, "关闭", selectedIndex is null));
        for (int i = 0; i < items.Count; i++)
        {
            var track = items[i];
            list.Add(new FilmTrackOption(track.Index, FormatTrackLabel(track, i + 1),
                selectedIndex == track.Index, track.Kind));
        }
        return [.. list];
    }

    private static void ApplyTrackOptions(ref IReadOnlyList<FilmTrackOption> current, FilmTrackOption[] next)
    {
        if (current.Select(t => (t.TrackIndex, t.Label)).SequenceEqual(next.Select(t => (t.TrackIndex, t.Label))))
            for (int index = 0; index < current.Count; index++) current[index].Select(next[index].IsSelected);
        else current = next;
    }

    private static string FormatTrackLabel(FilmMediaTrack track, int ordinal)
    {
        string title = track.Title.Trim();
        string lang = FormatLanguage(track.Language.Trim());
        string codec = track.Codec.Trim().ToUpperInvariant();
        string primary = title.Length > 0 ? title
            : lang.Length > 0 ? lang
            : track.Kind switch
            {
                FilmTrackKind.Video => $"视频轨 {ordinal}",
                FilmTrackKind.Audio => $"音轨 {ordinal}",
                _ => $"字幕 {ordinal}"
            };
        var details = new List<string>(2);
        if (title.Length > 0 && lang.Length > 0 && !title.Contains(lang, StringComparison.OrdinalIgnoreCase))
            details.Add(lang);
        if (codec.Length > 0)
            details.Add(codec);
        return details.Count > 0 ? $"{primary} · {string.Join(" · ", details)}" : primary;
    }

    private static string FormatLanguage(string code) => code.ToLowerInvariant() switch
    {
        "" or "und" or "unknown" => "",
        "zh" or "zho" or "chi" => "中文",
        "zh-cn" or "zh-hans" or "chs" or "sc" => "简体中文",
        "zh-tw" or "zh-hk" or "zh-hant" or "cht" or "tc" => "繁体中文",
        "en" or "eng" => "英语",
        "ja" or "jpn" => "日语",
        "ko" or "kor" => "韩语",
        "fr" or "fra" or "fre" => "法语",
        "de" or "deu" or "ger" => "德语",
        "es" or "spa" => "西班牙语",
        "ru" or "rus" => "俄语",
        "it" or "ita" => "意大利语",
        "pt" or "por" => "葡萄牙语",
        "th" or "tha" => "泰语",
        "vi" or "vie" => "越南语",
        _ => code
    };

    internal sealed class Transport(IRuntimeClient client)
    {
        private static bool IsMultiStepOperation(string operation) =>
            operation is "play.resolve" or "play.prefetch" or "session.command" or "session.open" or "play.block" or "browse.inspect";

        internal async Task<JsonElement> CallAsync(string operation, object parameters, CancellationToken token = default)
        {
            var method = "film." + operation;
            var parametersJson = FilmJson.Encode(parameters);
            var envelope = IsMultiStepOperation(operation)
                ? await client.CallAsync(method, parametersJson, operation is "play.resolve" or "play.prefetch" ? TimeSpan.FromSeconds(75) : TimeSpan.FromSeconds(45), token).ConfigureAwait(false)
                : await client.CallAsync(method, parametersJson, token).ConfigureAwait(false);
            if (envelope.ValueKind != JsonValueKind.Object || FilmJson.Text(envelope, "contract") != "film.playback.v1")
                throw new FilmPlaybackException("INVALID_RESPONSE");
            var ok = FilmJson.Member(envelope, "ok");
            if (ok.ValueKind == JsonValueKind.False)
                throw new FilmPlaybackException(FilmJson.RequiredText(envelope, "code"));
            if (ok.ValueKind != JsonValueKind.True || !envelope.TryGetProperty("value", out var value))
                throw new FilmPlaybackException("INVALID_RESPONSE");
            return value.Clone();
        }

        internal Task<JsonElement> CommandAsync(Guid sessionId, string action, object? parameters = null,
            CancellationToken token = default)
        {
            var values = new Dictionary<string, object?> { ["sessionId"] = sessionId.ToString(), ["action"] = action };
            if (parameters is not null)
                foreach (var field in FilmJson.Encode(parameters).EnumerateObject()) values.Add(field.Name, field.Value);
            return CallAsync("session.command", values, token);
        }

        internal async IAsyncEnumerable<FilmPlaybackSnapshot> ObserveAsync(Guid sessionId, long after,
            [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken token)
        {
            await foreach (var value in client.EventsAsync("film", sessionId, after, token).ConfigureAwait(false))
            {
                var snapshot = new FilmPlaybackSnapshot(value);
                if (snapshot.SessionId != sessionId) throw new FilmPlaybackException("INVALID_RESPONSE");
                yield return snapshot;
            }
        }

        internal async Task<(FilmPlayResolution Resolution, bool Direct)> ResolvePlayAsync(Guid sessionId,
            IReadOnlyDictionary<string, object?> input, CancellationToken token = default)
        {
            var raw = await ResolveValueAsync(sessionId, input, token).ConfigureAwait(false);
            var resolution = FilmPlayResolution.Read(raw);
            return (resolution, IsDirectPlay(raw, resolution.Candidates));
        }

        internal Task<JsonElement> ReportProgressAsync(Guid sessionId, string occurrenceId,
            double position, double duration, bool paused, CancellationToken token = default, bool ended = false)
        {
            var parameters = new Dictionary<string, object?>
            {
                ["sessionId"] = sessionId.ToString(), ["occurrenceId"] = occurrenceId,
                ["position"] = position, ["duration"] = duration, ["paused"] = paused
            };
            if (ended) parameters["ended"] = true;
            return CallAsync("play.progress", parameters, token);
        }

        internal Task<JsonElement> ReportFastStartFallbackAsync(Guid sessionId, double position, double duration,
            bool paused, FastStartMeta meta, CancellationToken token = default, bool ended = false)
        {
            var parameters = new Dictionary<string, object?>
            {
                ["sessionId"] = sessionId.ToString(), ["position"] = position, ["duration"] = duration,
                ["paused"] = paused, ["fastStartFallback"] = true,
                ["fastStartMeta"] = new Dictionary<string, object?>
                {
                    ["sourceKey"] = meta.SourceKey, ["candidateId"] = meta.CandidateId,
                    ["lineLabel"] = meta.LineLabel, ["fileName"] = meta.FileName,
                    ["season"] = meta.Season, ["episode"] = meta.Episode, ["globalEpisode"] = meta.GlobalEpisode
                }
            };
            if (ended) parameters["ended"] = true;
            return CallAsync("play.progress", parameters, token);
        }

        internal Task<JsonElement> BlockSourceAsync(Guid sessionId, string occurrenceId,
            bool wholeItem, CancellationToken token = default) =>
            CallAsync("play.block", new { sessionId = sessionId.ToString(), occurrenceId, wholeItem }, token);

        internal Task<(FilmPlayResolution Resolution, bool Direct)> SwitchAsync(Guid sessionId, string failedCandidateId, bool paused,
            CancellationToken token = default, string? failureCode = null)
        {
            var parameters = new Dictionary<string, object?>
            {
                ["mode"] = "smart", ["action"] = "switch",
                ["failedCandidateId"] = failedCandidateId, ["paused"] = paused
            };
            if (!string.IsNullOrEmpty(failureCode)) parameters["failureCode"] = failureCode;
            return ResolvePlayAsync(sessionId, parameters, token);
        }

        internal Task<(FilmPlayResolution Resolution, bool Direct)> NextAsync(Guid sessionId, bool paused,
            CancellationToken token = default) => ResolvePlayAsync(sessionId,
            new Dictionary<string, object?>
            {
                ["mode"] = "smart", ["action"] = "next", ["paused"] = paused
            }, token);

        internal async Task<FilmChapterSegments> RecognizeChaptersAsync(Guid sessionId, string occurrenceId,
            IReadOnlyList<FilmMediaChapter> chapters, CancellationToken token = default)
        {
            var value = await CallAsync("play.chapters", new
            {
                sessionId = sessionId.ToString(), occurrenceId,
                chapters = chapters.Select(chapter => new
                {
                    title = chapter.Title,
                    start = chapter.StartSeconds,
                    end = chapter.EndSeconds
                }).ToArray()
            }, token).ConfigureAwait(false);
            return FilmChapterSegments.Read(value);
        }

        private async Task<JsonElement> ResolveValueAsync(Guid sessionId, IReadOnlyDictionary<string, object?> input,
            CancellationToken token)
        {
            var parameters = new Dictionary<string, object?>(input, StringComparer.Ordinal);
            parameters["sessionId"] = sessionId.ToString();
            return await CallAsync("play.resolve", parameters, token).ConfigureAwait(false);
        }

        internal async Task ReleaseAsync(Guid sessionId, bool keepMedia = false, CancellationToken token = default, string? attachmentId = null)
        {
            var result = await CallAsync("session.release", new { sessionId = sessionId.ToString(), keepMedia, attachmentId }, token).ConfigureAwait(false);
            if (!FilmJson.Bool(result, "released") && !FilmJson.Bool(result, "retained") && !(FilmJson.Bool(result, "superseded") && FilmJson.Member(result, "released").ValueKind == JsonValueKind.False))
                throw new FilmPlaybackException("INVALID_RESPONSE");
        }
    }

}


public sealed class FilmTrackOption : INotifyPropertyChanged
{
    private bool isSelected;

    internal FilmTrackOption(int? trackIndex, string label, bool isSelected, FilmTrackKind kind = FilmTrackKind.Subtitle)
    {
        Kind = kind;
        TrackIndex = trackIndex;
        Label = label;
        this.isSelected = isSelected;
    }

    public FilmTrackKind Kind { get; }
    public int? TrackIndex { get; }
    public string Label { get; }
    public string CurrentStatus => IsSelected ? "当前" : "";
    public bool IsSelected => isSelected;
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void Select(bool value)
    {
        if (isSelected == value) return;
        isSelected = value;
        PropertyChanged?.Invoke(this, new(nameof(IsSelected)));
        PropertyChanged?.Invoke(this, new(nameof(CurrentStatus)));
    }
}

public sealed class FilmChapterOption : INotifyPropertyChanged
{
    private bool isCurrent;

    internal FilmChapterOption(int index, string title, double startSeconds, double endSeconds, bool isCurrent)
    {
        Index = index;
        Title = title;
        StartSeconds = startSeconds;
        EndSeconds = endSeconds;
        StartLabel = FilmJson.Time(startSeconds);
        AccessibleName = $"{title} {StartLabel}";
        this.isCurrent = isCurrent;
    }

    public int Index { get; }
    public string Title { get; }
    public double StartSeconds { get; }
    public double EndSeconds { get; }
    public string StartLabel { get; }
    public string AccessibleName { get; }
    public string CurrentStatus => IsCurrent ? "当前" : "";
    public bool IsCurrent => isCurrent;
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void SetCurrent(bool value)
    {
        if (isCurrent == value) return;
        isCurrent = value;
        PropertyChanged?.Invoke(this, new(nameof(IsCurrent)));
        PropertyChanged?.Invoke(this, new(nameof(CurrentStatus)));
    }
}
