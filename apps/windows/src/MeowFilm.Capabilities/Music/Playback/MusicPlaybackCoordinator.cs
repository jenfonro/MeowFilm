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
public sealed class MusicPlaybackCoordinator : MusicStateObject, IAsyncDisposable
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
    private readonly List<MusicSourceSession> retired = [];
    private readonly ConcurrentDictionary<Task<MusicSourceSession>, byte> resolutions = new();
    private readonly Task sampling;
    private SongRow? current;
    private MusicSourceSession? source;
    private MusicSourceSession? sourceBrowser;
    private Task<MusicSourceSession>? resolvingSource;
    private MusicAppearanceRecord? appearanceSettings;
    private Brush? coverPalette;
    private ResolvedMusic? media;
    private MusicQueueStateRecord? state;
    private bool closed, favorite, loadingSources, sourceChoicesOpen;
    private bool mediaFromCache;
    private PlaybackCache.MusicAudioFileCache.PreparedFile? observedPrepared;
    private int cacheProgressQueued;
    private bool visible;
    private bool auxiliaryVisible;
    private double? chorusStart;
    private int mode = 1;
    private string? recordedEntry;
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
    public Func<string, Task<bool>>? AdvanceRecommendation { get; set; }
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
    public string CurrentSourceDescription => media is null ? CurrentSource : MusicSourceRow.PlatformName(media.Candidate.Platform) + " · " + CurrentSource;
    public string CurrentQualityLabel => media is null ? "" : media.Receipt.QualityVerified == true ? MusicQualityLabels.Name(MusicQualityPolicy.Category(media.Receipt.ActualQuality!)) : "音质未知";
    public string CurrentSourceQuality => CurrentQualityLabel;
    public string CurrentSourceSymbol => media?.Receipt.QualityVerified == true ? MusicQualityPolicy.Category(media.Receipt.ActualQuality!) switch
    { "standard" => "SD", "high" => "HQ", "lossless" => "SQ", "hires" => "HR", "master" => "M", "spatial" => "3D", _ => "" } : "";
    public bool HasQualityButton => current?.IsOnline == true && media is not null;
    public bool HasCurrent => current is not null;
    public bool OwnsCurrent => current?.EntryId is { } id && audio.Identity == id;
    public bool IsPlaying => OwnsCurrent && audio.IsPlaying;
    public bool IsClockAdvancing => OwnsCurrent && audio.IsClockAdvancing;
    public bool IsBuffering => OwnsCurrent && audio.IsBuffering;
    public bool CanPlay => !closed && HasCurrent;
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
    public bool HasEmptySources => SourceChoices.Count == 0 && !loadingSources;
    public bool IsLoadingSources => loadingSources;
    public bool CanSwitchSource => source is { IsActive: true } && !closed;
    public bool CanExcludeCurrentRecording => CanSwitchSource && media is not null;
    public bool CanLoadMoreSources => CanSwitchSource && !loadingSources;
    public MusicSourceChoice AutomaticSourceChoice => new("auto", "自动选择", "", "", "", false, true);

    public async Task InitializeAsync()
    {
        appearanceSettings = await preferences.GetAppearanceAsync();
        if (appearanceSettings?.ColorMode == "fixed") { appearance.AcceptPalette(MusicAppearancePalette.Brush(appearanceSettings.ColorPalette)); Publish(); }
        Volume = checked((int)(await preferences.GetDeviceSettingsAsync()).Volume);
        mode = await queue.GetPlaybackModeAsync();
        await ApplyQueueAsync(await queue.ReadQueueAsync());
    }
    public void SetVisible(bool value) { visible = value; if (value) Publish(); }
    internal void SetDesktopLyricsVisible(bool value) { auxiliaryVisible = value; if (value) Publish(); }
    public async Task PlayQueueAsync(MusicQueueStateRecord next)
    {
        try { await PlayQueueCoreAsync(next); }
        catch (OperationCanceledException) when (IsPlayQueueReplaced(next)) { }
        catch (Exception error) when (MusicErrors.ErrorCode(error) == "CANCELLED" && IsPlayQueueReplaced(next)) { }
    }
    private async Task PlayQueueCoreAsync(MusicQueueStateRecord next)
    {
        if (closed || state is { } prior && next.Revision < prior.Revision) return;
        state = next;
        preload.Retire();
        await RetireSourceAsync();
        await audio.StopAsync();
        if (state?.CurrentId != next.CurrentId || closed) return;
        await ApplyQueueAsync(next);
        if (state?.CurrentId != next.CurrentId || closed) return;
        var selected = current;
        if (selected is null) { Finished?.Invoke("ui"); return; }
        recordedEntry = null; Finished?.Invoke("ui");
        var entry = next.Entries.Single(item => item.EntryId == selected.EntryId);
        Selected?.Invoke(entry, selected.Record);
        if (!selected.IsOnline)
        {
            var uri = await localFiles.ResolveAsync(selected.Record.LocalFileId!);
            if (ReferenceEquals(current, selected)) await audio.OpenAsync(selected.EntryId!, uri, selected.Title);
            return;
        }
        var resolving = resolver.CreateAsync(selected.Record); resolvingSource = resolving; resolutions.TryAdd(resolving, 0);
        var session = await resolving;
        if (!ReferenceEquals(resolvingSource, resolving) || !ReferenceEquals(current, selected)) { await session.DisposeAsync(); return; }
        source = session; session.Failed += Report;
        while (true)
        {
            var resolved = await session.ResolveAsync();
            if (!ReferenceEquals(source, session) || !session.IsActive || !ReferenceEquals(current, selected)) return;
            try
            {
                await OpenAsync(session, resolved, selected);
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
                if (!ReferenceEquals(source, session) || !session.IsActive || !ReferenceEquals(current, selected)) return;
            }
        }
    }
    private bool IsPlayQueueReplaced(MusicQueueStateRecord next) => closed || state?.CurrentId != next.CurrentId ||
        current is null || current.EntryId != next.CurrentId || (source is { } session && (!ReferenceEquals(source, session) || !session.IsActive));
    internal async Task AdoptActiveQueueAsync(MusicQueueStateRecord next)
    {
        if (OwnsCurrent && current?.EntryId == next.CurrentId) { state = next; Publish(); return; }
        await PlayQueueAsync(next);
    }
    private async Task ApplyQueueAsync(MusicQueueStateRecord next)
    {
        state = next;
        var entry = next.Entries.FirstOrDefault(item => item.EntryId == next.CurrentId);
        var record = entry is null ? null : await songs.ReadSongAsync(entry.SongId);
        if (state?.CurrentId != next.CurrentId) return;
        if (record is not null && current?.EntryId == entry!.EntryId && current.Record.ContentEquals(record)) { Publish(); return; }
        media = null; mediaFromCache = false; ObservePreparedFile(null);
        current = record is null ? null : SongRow.FromRecord(record, entry!.EntryId);
        chorusStart = null; favorite = false;
        CurrentChanged?.Invoke(); Publish();
        if (current is { } selected)
        {
            Track(appearance.LoadAsync(selected.Cover));
            var membership = await collections.GetCollectionMembershipAsync("favorites", selected.Record);
            if (ReferenceEquals(selected, current)) { favorite = membership.Present; Publish(); }
        }
    }
    private async Task OpenAsync(MusicSourceSession session, ResolvedMusic resolved, SongRow selected)
    {
        var opened = await OpenCachedAsync(session, resolved, CancellationToken.None);
        resolved = opened.Media;
        var cached = opened.Lease;
        if (!ReferenceEquals(source, session) || !session.IsActive) { if (cached is not null) await cached.DisposeAsync(); return; }
        resolved.Authority?.Invoke();
        media = resolved;
        mediaFromCache = cached is not null;
        ObservePreparedFile(null);
        if (cached is not null) await audio.OpenReadAsync(selected.EntryId!, cached, selected.Title);
        else if (System.IO.Path.GetExtension(resolved.Uri!.AbsolutePath).ToLowerInvariant() is ".m3u" or ".m3u8")
            await audio.OpenAsync(selected.EntryId!, resolved.Uri!, selected.Title, resolved.Headers);
        else
        {
            var prepared = files.Prepare(resolved.EffectiveFileScope, selected.Id, resolved.EffectiveFileSignature,
                new(true, resolved.Uri!.AbsoluteUri, resolved.Headers, resolved.ExpiresAt, resolved.Receipt),
                () => ReferenceEquals(source, session) && session.IsActive, CancellationToken.None, speculative: false);
            session.Own(prepared);
            ObservePreparedFile(prepared);
            var lease = await prepared.OpenAsync(CancellationToken.None);
            if (!ReferenceEquals(source, session) || !session.IsActive) { if (lease is not null) await lease.DisposeAsync(); return; }
            if (lease is not null) await audio.OpenReadAsync(selected.EntryId!, lease, selected.Title);
            else await audio.OpenAsync(selected.EntryId!, resolved.Uri!, selected.Title, resolved.Headers);
        }
        if (!ReferenceEquals(source, session) || !session.IsActive || !ReferenceEquals(current, selected)) return;
        media = resolved;
        Publish();
        Track(ReadChorusAsync(session, resolved));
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
                resolved = await session.ResolveAsync().WaitAsync(token);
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
    public async Task StopAsync()
    {
        preload.Retire();
        await RetireSourceAsync();
        await audio.StopAsync();
        Finished?.Invoke("ui");
        Publish();
    }
    internal async Task RestoreQueueAsync(MusicQueueStateRecord restored)
    {
        await StopAsync();
        await ApplyQueueAsync(restored);
    }
    public Task TogglePlaybackAsync() => OwnsCurrent && audio.HasMedia
        ? audio.PauseRequested ? audio.ResumeAsync() : audio.PauseAsync()
        : state is null ? Task.CompletedTask : PlayQueueAsync(state);
    public Task ResumePlaybackAsync() => audio.ResumeAsync();
    public Task SeekAsync(double seconds) => audio.SeekAsync(seconds);
    public Task ChangePlaybackRateAsync(double rate) => current?.EntryId is { } id ? audio.SetRateAsync(id, rate) : Task.CompletedTask;
    public async Task StepAsync(bool next, string reason = "manual")
    {
        var snapshot = await queue.ReadQueueAsync();
        if (snapshot.Entries.Length == 0) return;
        int index = Array.FindIndex(snapshot.Entries, item => item.EntryId == snapshot.CurrentId);
        string target;
        if (next && snapshot.Priority.Length > 0) target = snapshot.Priority[0];
        else if (mode == 3 && reason == "ended" && snapshot.CurrentId is { } same) target = same;
        else if (next && snapshot.CurrentId is { } selected && AdvanceRecommendation is { } advance && await advance(selected)) return;
        else target = snapshot.Entries[mode == 2 ? Random.Shared.Next(snapshot.Entries.Length) :
            (index + (next ? 1 : -1) + snapshot.Entries.Length) % snapshot.Entries.Length].EntryId;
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
            media is not null && MusicQualityPolicy.Category(media.Candidate.Quality) == category)).ToArray();
    public IReadOnlyList<MusicQualityChoice> SpatialChoices() => source is null ? [] : source.Policy.Settings.SpatialEnabled
        .Select(level => new MusicQualityChoice(level, MusicQualityLabels.Name(level), media?.Candidate.Quality == level)).ToArray();
    public async Task SwitchQualityAsync(string quality)
    {
        if (current is not { } selected) return;
        await RetireSourceAsync();
        var resolving = resolver.CreateAsync(selected.Record, quality); resolvingSource = resolving; resolutions.TryAdd(resolving, 0);
        var session = await resolving;
        if (!ReferenceEquals(resolvingSource, resolving) || !ReferenceEquals(current, selected)) { await session.DisposeAsync(); return; }
        source = session; session.Failed += Report;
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
                var resolved = candidate ?? await session.ResolveAsync().WaitAsync(token);
                attempted = resolved;
                bool Current() => handoffCurrent() && ReferenceEquals(source, session) && session.IsActive && !closed;
                if (!Current()) return;
                resolved.Authority?.Invoke();
                ObservePreparedFile(null); session.PreparedFile?.Dispose();
                var opened = await OpenCachedAsync(session, resolved, token);
                resolved = opened.Media;
                var cached = opened.Lease;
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
                session.PreparedFile?.Played.TrySetResult(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                await resolver.ConfirmAsync(resolved, session.Song);
                Publish(); Track(ReadChorusAsync(session, resolved));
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
    public void OpenSourceChoices() { sourceChoicesOpen = true; UpdateChoices(); }
    public void CloseSourceChoices() { sourceChoicesOpen = false; SourceChoices.Clear(); Publish(); }
    private void UpdateChoices()
    {
        if (!sourceChoicesOpen || source is null) return;
        var choices = source.Resolved.Values.Concat(sourceBrowser?.Resolved.Values ?? Enumerable.Empty<ResolvedMusic>())
            .DistinctBy(item => item.Candidate.Key).Select(item => new MusicSourceChoice(item.Candidate.Key, item.Candidate.ProviderName,
            MusicSourceRow.PlatformName(item.Candidate.Platform), MusicQualityLabels.Name(MusicQualityPolicy.Category(item.Candidate.Quality)),
            item == media ? "当前" : "可用", item == media, true, QualitySymbol: MusicQualityPolicy.Category(item.Candidate.Quality) switch { "standard" => "SD", "high" => "HQ", "lossless" => "SQ", "hires" => "HR", "master" => "M", "spatial" => "3D", _ => "" }, Recording: item.Candidate.SourceKey, Level: item.Candidate.Quality)).ToArray();
        for (int index = SourceChoices.Count - 1; index >= 0; index--) if (!choices.Any(item => item.Key == SourceChoices[index].Key)) SourceChoices.RemoveAt(index);
        for (int index = 0; index < choices.Length; index++)
            if (index >= SourceChoices.Count) SourceChoices.Add(choices[index]); else if (SourceChoices[index] != choices[index]) SourceChoices[index] = choices[index];
        Publish();
    }
    public async Task LoadMoreSourcesAsync()
    {
        if (source is not { } active || loadingSources) return;
        loadingSources = true; Publish();
        try
        {
            if (sourceBrowser is null)
            {
                var resolving = resolver.CreateAsync(active.Song, explore: true); resolutions.TryAdd(resolving, 0);
                var browser = await resolving;
                if (!ReferenceEquals(source, active) || !sourceChoicesOpen) { await browser.DisposeAsync(); return; }
                sourceBrowser = browser; browser.Failed += Report;
            }
            var browserSession = sourceBrowser!;
            await browserSession.ResolveAsync(collect: true);
            if (ReferenceEquals(source, active)) UpdateChoices();
        }
        finally { loadingSources = false; Publish(); }
    }
    public async Task SelectSourceChoiceAsync(MusicSourceChoice choice)
    {
        if (current is not { } selected || source is not { } previous) return;
        ObservePreparedFile(null); previous.PreparedFile?.Dispose();
        var resolved = choice.Key == "auto" ? null : previous.Resolved.TryGetValue(choice.Key, out var known) ? known :
            sourceBrowser?.Resolved.TryGetValue(choice.Key, out var browsed) == true ? browsed : null;
        if (choice.Key != "auto" && resolved is null) return;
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
    /// <summary>Source mutation boundary: retire media immediately, then drain admitted resolver work.</summary>
    public async Task RevokeSourceAsync(string provider)
    {
        preload.Retire();
        await preload.DrainAsync();
        var active = source;
        if (active is null)
        {
            resolvingSource = null;
            foreach (var pending in resolutions.Keys)
                if (await pending is { } resolved) { await resolved.DisposeAsync(); await resolved.DrainAsync(); }
            return;
        }
        bool affected = media is null || media.Candidate.Provider == provider;
        if (affected) { await RetireSourceAsync(); await audio.StopAsync(); Publish(); }
        if (affected) await active.DrainAsync(); else await active.DrainProbesAsync();
    }
    /// <summary>Account reset boundary for the currently selected platform.</summary>
    public async Task InvalidatePlatformAsync(string provider)
    {
        preload.Retire(); await preload.DrainAsync();
        if (current?.Record.Sources.Any(item => item.Platform == provider) != true) return;
        var active = source;
        await RetireSourceAsync(); await audio.StopAsync();
        if (active is not null) await active.DrainAsync();
        Publish();
    }
    private async Task SampleAsync()
    {
        using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(50));
        int feedbackTicks = 0;
        string? lastEntry = null;
        double lastPosition = double.NaN;
        try
        {
            while (await timer.WaitForNextTickAsync(lifetime.Token))
            {
                if (current?.EntryId is not { } entry || !OwnsCurrent)
                { lastEntry = null; lastPosition = double.NaN; feedbackTicks = 0; continue; }
                double position = audio.PositionSeconds;
                if (++feedbackTicks == 4)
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
    private void AudioEnded(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(async () => { Finished?.Invoke("end"); await StepAsync(true, "ended"); }));
    private void AudioFailed(object? sender, EventArgs args) => Track(dispatcher.EnqueueAsync(async () =>
    {
        if (source is not { } session || media is not { } failed)
        { Report(new MusicOperationException(audio.LastErrorCode ?? "PLAYBACK_UNAVAILABLE")); return; }
        session.Reject(failed); ObservePreparedFile(null); session.PreparedFile?.Dispose();
        await RecoverAsync(session, automatic: true);
    }));
    private void PublishClock() => Clock.Update(PositionSeconds, DurationSeconds, CurrentCacheFraction);
    private void Publish() { if (closed) return; PublishClock(); RaisePropertyChanged(""); }
    private void Report(Exception error) => Failed?.Invoke(error);
    private bool IsReplacedCancellation() => closed || state?.CurrentId != current?.EntryId;
    private void Track(Task task)
    {
        work.TryAdd(task, 0); _ = Observe();
        async Task Observe() { try { await task; } catch (OperationCanceledException) when (closed || IsReplacedCancellation()) { } catch (OperationCanceledException error) { Report(error); } catch (Exception error) { if (MusicErrors.ErrorCode(error) == "CANCELLED" && IsReplacedCancellation()) { } else Report(error); } finally { work.TryRemove(task, out _); } }
    }
    private async Task RetireSourceAsync()
    {
        recovery.Dispose(); resolvingSource = null;
        SourceChoices.Clear(); sourceChoicesOpen = false; loadingSources = false;
        if (sourceBrowser is { } browser)
        { sourceBrowser = null; browser.Failed -= Report; retired.Add(browser); await browser.DisposeAsync(); }
        mediaFromCache = false; ObservePreparedFile(null);
        if (source is not { } previous) return;
        source = null; media = null; previous.Failed -= Report; retired.Add(previous); await previous.DisposeAsync();
    }
    public async ValueTask DisposeAsync()
    {
        closed = true; await lifetime.CancelAsync(); await sampling;
        preferences.AppearanceChanged -= AppearanceChanged;
        collections.LocalCollectionsChanged -= CollectionsChanged;
        songs.SongMetadataChanged -= MetadataChanged;
        audio.StateChanged -= AudioChanged; audio.Started -= AudioStarted; audio.Ended -= AudioEnded; audio.Failed -= AudioFailed;
        await RetireSourceAsync(); await audio.StopAsync(); await preload.DisposeAsync();
        await Task.WhenAll(work.Keys.ToArray());
        foreach (var pending in resolutions.Keys)
        {
            if (!pending.IsCompletedSuccessfully) await ((Task)pending).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            if (pending.IsCompletedSuccessfully) { await pending.Result.DisposeAsync(); await pending.Result.DrainAsync(); }
        }
        await Task.WhenAll(retired.Select(item => item.DrainAsync()));
        appearance.Dispose(); lifetime.Dispose();
    }
}
