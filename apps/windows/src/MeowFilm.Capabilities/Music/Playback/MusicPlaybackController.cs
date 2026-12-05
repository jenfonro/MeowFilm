using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Capabilities.Library;
using MeowFilm.Audio;
using MeowFilm.Core.Media;

namespace MeowFilm.Capabilities;

/// <summary>
/// Layer-2 playback owner managing transport commands, queue playback state, clock, artwork,
/// current favorite, source resolution, recovery, caching, quality switching, chorus, feedback, and playback rate.
/// </summary>
public sealed partial class MusicPlaybackController : MusicController
{
    internal sealed record QueueSnapshot(SongRow? Current, int Mode, bool Saved, MusicPlayContextRecord? FeedbackContext = null, MusicQueueSourceRecord? Source = null);

    private readonly MusicSettingsController settings;
    private readonly MusicPlaybackPresentation playbackPresentation;

    private SongRow? current;
    private MusicQueueSourceRecord? queueSource;
    private long playbackEvent;
    private int mode = 1;
    private long queueEpoch, queueRead, playbackEpoch, endedEpoch = -1;
    private bool recorded, queueSaved = true, playbackSubscribed;
    private string? openedEntry;
    private bool favoriteSubmitting, addToPlaylistSubmitting;
    private bool currentFavorite;
    private long favoriteRead;
    private string currentArtwork = "";
    private string? artworkSongId;

    internal MusicPlaybackController(
        MusicRuntimeContext ctx,
        MusicSettingsController settings) : base(ctx)
    {
        this.settings = settings;
        Clock = new MusicPlaybackClock();
        playbackPresentation = new(this, property => Changed(property));
    }

    internal void NotifyLyricsPosition() => ctx.RefreshLyricsPosition();
    internal void NotifyLyricsPreviewAvailability() => ctx.RefreshLyricsPreviewAvailability();
    internal void NotifyPlaybackModeAvailability() => ctx.NotifyQueueModeAvailability();

    public MusicPlaybackClock Clock { get; }

    internal SongRow? CurrentSong => current;
    internal MusicQueueSourceRecord? QueueSource => queueSource;
    internal long QueueEpoch => queueEpoch;
    internal long PlaybackEpoch => playbackEpoch;
    internal long PlaybackEvent => playbackEvent;
    internal bool QueueSaved => queueSaved;
    internal string? OpenedEntry => openedEntry;
    internal bool Recorded => recorded;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? positionTimer;
    internal bool OwnsCurrent => current is not null && playback.Identity == current.EntryId;

    public string CurrentSongId => current?.Id ?? "";
    public string CurrentTitle => current?.Title ?? "未在播放";
    public string CurrentArtist => current?.Artist ?? "";
    public string CurrentAlbum => current?.Album ?? "";
    public string CurrentArtwork => !stopping ? current?.Cover ?? "" : "";
    public string CurrentArtworkIdentity => current?.Id ?? "";
    public string CurrentTrackIdentity => current is null ? "" : (current.EntryId ?? "") + "\0" + current.Id;
    public string CurrentSource => musicRecovery?.Media?.Target is { Official: true } official
        ? official.Platform switch { "wy" => "网易云音乐", "tx" => "QQ 音乐", "kg" => "酷狗音乐", _ => "" }
        : playbackInstallation is not null ? settings.Sources.FirstOrDefault(s => s.InstallationId == playbackInstallation)?.Label ??
            (musicRecovery?.Media?.Target?.ProviderName is { Length: > 0 } name ? name : "JS 音源")
        : current is { IsOnline: false } ? "本地音乐" : "";
    public bool IsPlaying => OwnsCurrent && playback.IsPlaying;
    public bool HasCurrent => current is not null;
    public bool CanStep => !stopping && HasCurrent && queueSaved;
    public bool CanPlay => !stopping && HasCurrent && queueSaved;
    public bool CanTogglePlayback => !stopping && HasCurrent && queueSaved;
    public bool CanFavoriteCurrent => !stopping && HasCurrent && !favoriteSubmitting;
    public bool CanAddCurrentToPlaylist => !stopping && HasCurrent && !addToPlaylistSubmitting;
    public string PlaybackPresentationKey => (current?.EntryId ?? "") + ":" + playbackEpoch;
    public bool CanSeek => CanPlay && OwnsCurrent && playback.HasMedia && playback.CanSeek;
    public bool IsBuffering => OwnsCurrent && playback.IsBuffering;
    public double BufferedSeconds => OwnsCurrent ? playback.BufferedSeconds : 0;
    public string? LastPlaybackError => OwnsCurrent ? playback.LastErrorCode : null;
    public double PositionSeconds => OwnsCurrent ? playback.PositionSeconds : 0;
    public double DurationSeconds => OwnsCurrent ? Math.Max(1, playback.DurationSeconds) : 1;
    public int Volume
    {
        get => playback.Volume;
        set
        {
            int clamped = Math.Clamp(value, 0, 100);
            if (clamped == playback.Volume) return;
            if (!stopping) { settings.NoteVolumeEdited(); playback.Volume = clamped; }
            Changed();
        }
    }
    public int Mode => mode;
    public string ModeText => mode switch { 1 => "列表循环", 2 => "随机播放", _ => "单曲循环" };
    public Brush PlayerBackground => ctx.PlayerBackground;
    public Brush PlayerProgressBrush => ctx.PlayerProgress;
    public bool IsCurrentFavorite => currentFavorite;
    public string CurrentFavoriteLabel => currentFavorite ? "取消收藏当前歌曲" : "收藏当前歌曲";
    public double PlaybackCacheFraction => OwnsCurrent && musicRecovery is { } state
        ? state.Cached ? 1 : state.Media?.Bytes?.BufferedFraction ?? 0 : 0;

    internal void SyncPlaybackClockPosition() => Clock.UpdatePosition(PositionSeconds);
    internal void SyncPlaybackClockCache() => Clock.UpdateCacheFraction(PlaybackCacheFraction);
    internal void SyncPlaybackClock() =>
        Clock.Update(PositionSeconds, OwnsCurrent ? playback.DurationSeconds : 0, PlaybackCacheFraction);

    internal void RefreshPlayerBackground()
    {
        Changed(nameof(PlayerBackground));
        Changed(nameof(PlayerProgressBrush));
    }

    public void RefreshPlayerAppearance(Brush sampled, bool animate = true) =>
        ctx.RefreshAppearance(sampled, animate);

    internal void NotifyVolumeChanged() => Changed(nameof(Volume));
    internal void AdvanceQueueEpoch() => queueEpoch++;
    internal void AdvanceQueueEpochAndRead() { queueEpoch++; queueRead++; }
    internal void MarkQueueUnsaved() { queueSaved = false; ctx.RefreshBindings(); }
    internal void RefreshPresentationAvailability() => playbackPresentation.RefreshAvailability();
    internal void RefreshPresentation() => playbackPresentation.Refresh();
    internal void AdvancePlaybackEpochForShutdown() { playbackEpoch++; Changed(nameof(PlaybackPresentationKey)); }

    internal void OnQualityPolicyAccepted(string signature, bool signatureChanged)
    {
        if (signatureChanged)
            QualityPolicyChanged(signature);
        else if (PreparedAudioReceiptSignature is { } preparedSig && preparedSig != signature)
            CancelMusicPreload();
    }

    internal async Task RefreshCurrentSongSnapshotAsync(CancellationToken token)
    {
        if (stopping || disposed || current is not { } song) return;
        var snapshot = await application.Library.SongSnapshotsAsync([song.Id], token);
        token.ThrowIfCancellationRequested();
        if (stopping || disposed || current is not { } currentSong || currentSong.Id != song.Id) return;
        currentSong.ApplyRepository(snapshot.Songs.GetValueOrDefault(song.Id), snapshot.Publication);
    }

    internal override void RefreshAvailability()
    {
        base.RefreshAvailability();
        playbackPresentation.RefreshAvailability();
        Changed(nameof(CanSwitchSource));
        Changed(nameof(CanLoadMoreSources));
    }

    internal void PlaybackSourceBindings()
    {
        SyncChorus();
        playbackPresentation.Refresh();
    }

    internal void RefreshCurrentArtwork()
    {
        bool changedSong = artworkSongId != current?.Id;
        artworkSongId = current?.Id;
        if (changedSong) Changed(nameof(CurrentArtworkIdentity));
        string next = CurrentArtwork;
        if (currentArtwork == next) return;
        currentArtwork = next;
        Changed(nameof(CurrentArtwork));
    }

    private void AcceptOfficialSong(SongRow song, MusicOnlineTarget? target)
    {
        if (target?.RecordingSong is null) return;
        if (current?.EntryId == song.EntryId && current?.Id == song.Id) RefreshCurrentArtwork();
    }

    internal void SubscribePlayback()
    {
        if (playbackSubscribed) return;
        if (current is not null) current.PropertyChanged += CurrentSongChanged;
        application.ChorusInvalidated += OnChorusAccountChanged;
        application.Accounts.SessionChanged += OnOfficialAccountChanged;
        application.Library.QualityPolicyChanged += OnLibraryQualityPolicyChanged;
        application.Library.OfficialSourcesChanged += OnOfficialSourcesChanged;
        application.Scripts.SourcesChanged += OnScriptSourcesChanged;
        application.Library.SourceExclusionsChanged += OnLibrarySourceExclusionsChanged;
        application.Library.MetadataPolicyChanged += OnMetadataPolicyChanged;
        application.Library.LocalCollectionsChanged += OnLocalCollectionsChanged;
        positionTimer ??= ctx.Dispatcher.CreateTimer(TimeSpan.FromMilliseconds(200), OnPositionTimerTick);
        positionTimer.Stop();
        playback.StateChanged += PlaybackChanged;
        playback.Started += PlaybackStarted; playback.Ended += PlaybackEnded; playback.Failed += PlaybackFailed;
        playbackSubscribed = true;
    }

    internal void UnsubscribePlayback()
    {
        if (!playbackSubscribed) return;
        positionTimer?.Stop();
        if (current is not null) current.PropertyChanged -= CurrentSongChanged;
        application.ChorusInvalidated -= OnChorusAccountChanged;
        application.Accounts.SessionChanged -= OnOfficialAccountChanged;
        application.Library.QualityPolicyChanged -= OnLibraryQualityPolicyChanged;
        application.Library.OfficialSourcesChanged -= OnOfficialSourcesChanged;
        application.Scripts.SourcesChanged -= OnScriptSourcesChanged;
        application.Library.SourceExclusionsChanged -= OnLibrarySourceExclusionsChanged;
        application.Library.MetadataPolicyChanged -= OnMetadataPolicyChanged;
        application.Library.LocalCollectionsChanged -= OnLocalCollectionsChanged;
        ClearChorus();
        playback.StateChanged -= PlaybackChanged;
        playback.Started -= PlaybackStarted; playback.Ended -= PlaybackEnded; playback.Failed -= PlaybackFailed;
        playbackSubscribed = false;
    }

    private void OnLibraryQualityPolicyChanged(MusicQualitySettingsResult result)
    {
        if (ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(() =>
        {
            if (stopping || disposed) return;
            string? previous = settings.SavedQualitySignature;
            settings.AcceptQuality(result);
            OnQualityPolicyAccepted(result.Signature, previous != result.Signature);
        });
    }

    private void OnOfficialSourcesChanged(MusicOfficialSourcesRecord _)
    {
        IncrementSelectionSourcesRevision();
        CancelMusicPreload();
    }

    private void OnScriptSourcesChanged()
    {
        IncrementSelectionSourcesRevision();
        CancelMusicPreload();
    }

    private void OnLibrarySourceExclusionsChanged()
    {
        IncrementExclusionsRevision();
        if (ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(async () =>
        {
            if (stopping || disposed || musicRecovery is not { Session: { } session }) return;
            try
            {
                await session.LoadExclusionsAsync(lifetime.Token);
                UpdateSourceChoicesIfOpen();
            }
            catch { }
        });
    }

    private void OnMetadataPolicyChanged(MusicMetadataPolicyRecord metadataPolicy)
    {
        if (ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(() =>
        {
            if (!stopping && !disposed) _ = RefreshCurrentSongSnapshotAsync(lifetime.Token);
        });
    }

    private void OnLocalCollectionsChanged()
    {
        if (ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(() =>
        {
            if (!stopping && !disposed) _ = RefreshCurrentFavoriteAsync();
        });
    }

    internal Task RefreshCurrentFavoriteAsync()
    {
        var song = current;
        var generation = ++favoriteRead;
        if (song is null) { PublishFavorite(false); return Task.CompletedTask; }
        var task = Read();
        loadDrains.Add(task);
        _ = Observe();
        return task;
        async Task Observe() { try { await task; } finally { loadDrains.Remove(task); } }
        async Task Read()
        {
            try
            {
                var result = await application.Library.GetCollectionMembershipAsync("favorites", song.Record, lifetime.Token);
                if (!stopping && generation == favoriteRead && ReferenceEquals(song, current))
                    PublishFavorite(result.Present);
            }
            catch
            {
                if (!stopping && generation == favoriteRead && ReferenceEquals(song, current)) PublishFavorite(false);
            }
        }
    }

    private void PublishFavorite(bool value)
    {
        currentFavorite = value;
        Changed(nameof(IsCurrentFavorite)); Changed(nameof(CurrentFavoriteLabel));
    }

    public Task ToggleCurrentFavoriteAsync()
    {
        var song = current; var origin = ctx.LoadGeneration;
        if (song is null || !CanFavoriteCurrent) return Task.CompletedTask;
        favoriteSubmitting = true;
        Changed(nameof(CanFavoriteCurrent));
        return RunAsync(async () =>
        {
            try
            {
                var membership = await application.Library.GetCollectionMembershipAsync("favorites", song.Record, lifetime.Token);
                if (membership.Present)
                    await application.Library.RemoveSongFromCollectionAsync("favorites", membership.Revision,
                        membership.SongId!, lifetime.Token);
                else
                    await application.Library.AddSongsToCollectionAsync("favorites", membership.Revision, [song.Record], lifetime.Token);
                await ctx.RefreshLibraryAfterMutationAsync(origin);
                await RefreshCurrentFavoriteAsync();
            }
            finally
            {
                favoriteSubmitting = false;
                if (!disposed) Changed(nameof(CanFavoriteCurrent));
            }
        });
    }

    public Task AddCurrentToPlaylistAsync(string id)
    {
        var song = current; var origin = ctx.LoadGeneration;
        if (song is null || !CanAddCurrentToPlaylist || string.IsNullOrEmpty(id) || id == "favorites") return Task.CompletedTask;
        addToPlaylistSubmitting = true;
        Changed(nameof(CanAddCurrentToPlaylist));
        return RunAsync(async () =>
        {
            try
            {
                var detail = await application.Library.GetCollectionDetailAsync(id, 0, 1, lifetime.Token);
                await application.Library.AddSongsToCollectionAsync(id,
                    detail.Collection.Revision, [song.Record], lifetime.Token);
                await ctx.RefreshLibraryAfterMutationAsync(origin);
            }
            finally
            {
                addToPlaylistSubmitting = false;
                if (!disposed) Changed(nameof(CanAddCurrentToPlaylist));
            }
        });
    }

    public Task OpenPlayerDetailAsync() => ctx.OpenPlayerDetailAsync();
    public Task OpenPlayQueueAsync() => ctx.OpenPlayQueueAsync();
    public Task ExecuteMediaShortcutAsync(MeowFilm.Desktop.MediaShortcutAction action) => ctx.ExecuteMediaShortcutAsync(action);

    public Task TogglePlaybackAsync()
    {
        ctx.InvalidateCatalogAction();
        if (!stopping && current is not null && playback.Identity == current.EntryId &&
            (playback.HasMedia || musicRecovery?.Recovering == true))
        {
            if (!playback.PauseRequested) ctx.ObserveExplicitRecommendationPause();
            var command = playback.PauseRequested ? ResumePlaybackAsync() : playback.PauseAsync();
            return RunPlaybackActionAsync(_ => command, supersede: false);
        }
        if (CurrentPlaybackExcluded) return ResumePlaybackAsync();
        CancelOnline();
        return RunPlaybackActionAsync(async generation =>
        {
            if (current is null || !queueSaved) return;
            if (playback.Identity == current.EntryId && playback.HasMedia)
            {
                if (playback.IsPlaying) await playback.PauseAsync(); else await ResumePlaybackAsync();
            }
            else await StartCurrent(lifetime.Token, admission: () => generation == ctx.PlaybackActionGeneration);
        }, supersede: true);
    }

    public Task ResumePlaybackAsync()
    {
        if (stopping || !OwnsCurrent) return Task.CompletedTask;
        if (CurrentPlaybackExcluded)
            return Notify("当前音源已排除，请切换音源或在错源管理中恢复");
        return playback.ResumeAsync();
    }

    public Task StepAsync(bool next, string reason = "manual")
    {
        ctx.InvalidateCatalogAction();
        TrackMusicRecovery(RetireMusicRecovery());
        CancelOnline();
        return RunPlaybackActionAsync(generation => StepCore(next, reason, () => generation == ctx.PlaybackActionGeneration), supersede: true);
    }

    public Task StepFromPresentationAsync(bool next, string presentationKey)
    {
        if (stopping || string.IsNullOrEmpty(presentationKey) || presentationKey != PlaybackPresentationKey)
            return Task.CompletedTask;
        ctx.InvalidateCatalogAction();
        TrackMusicRecovery(RetireMusicRecovery());
        CancelOnline();
        return RunPlaybackActionAsync(async generation =>
        {
            if (presentationKey != PlaybackPresentationKey || current is null || !queueSaved) return;
            await StepCore(next, "manual", () => generation == ctx.PlaybackActionGeneration);
        }, supersede: true);
    }

    private async Task StepCore(bool next, string reason, Func<bool>? admission = null)
    {
        if (admission is not null && !admission()) return;
        if (next && await ctx.TryAdvanceRecommendationAsync(reason == "ended", lifetime.Token))
            return;
        var reply = await QueueCallAsync(ct => application.Library.StepQueueAsync(next ? 1 : -1, reason: next ? reason : "manual", cancellationToken: ct));
        if (reply.TargetId is null)
        {
            if (reason == "ended") await StopOwnedPlayback();
            return;
        }
        await ReadQueue(lifetime.Token);
        if (admission is not null && !admission()) return;
        await StartCurrent(lifetime.Token, reason == "ended", admission: admission);
    }

    public Task ChangeModeAsync(int value)
    {
        ctx.InvalidateCatalogAction();
        return RunPlaybackActionAsync(async _ =>
        {
            if (value is < 1 or > 3) throw new MusicOperationException("INVALID_REQUEST");
            var reply = await QueueCallAsync(ct => application.Library.SetPlaybackModeAsync(value, ct));
            if (mode != reply.Mode)
            {
                mode = reply.Mode;
                Changed(nameof(Mode)); Changed(nameof(ModeText));
            }
        }, supersede: false);
    }

    public Task SeekAsync(double seconds)
    {
        var epoch = playbackEpoch;
        return RunPlaybackActionAsync(_ => SeekWithFeedbackGuardAsync(seconds, epoch), supersede: false);
    }

    internal async Task SeekWithFeedbackGuardAsync(double seconds, long epoch)
    {
        if (epoch != playbackEpoch || !OwnsCurrent || !playback.HasMedia) return;
        SuspendFeedback();
        try { await playback.SeekAsync(seconds); }
        finally { ResumeFeedback(epoch); }
    }

    internal async Task<T> QueueCallAsync<T>(Func<CancellationToken, Task<T>> action, bool clearsSearchRecommendation = false)
        where T : IMusicQueuePosition
    {
        queueEpoch++;
        if (clearsSearchRecommendation) ctx.ClearSearchRecommendationStart();
        try
        {
            var result = await action(lifetime.Token);
            ObservePreloadQueueMutation(result);
            return result;
        }
        catch (Exception error)
        {
            if (ErrorCode(error) != "INVALID_REQUEST")
            {
                queueSaved = false; ctx.RefreshBindings();
            }
            throw;
        }
    }

    internal async Task ReadQueue(CancellationToken cancellationToken)
    {
        if (stopping) return;
        var epoch = queueEpoch; var serial = ++queueRead;
        var result = await application.Library.GetQueueAsync(0, 1, cancellationToken);
        ObserveQueueSnapshot(result);
        var state = ParseQueue(result);
        if (stopping || epoch != queueEpoch || serial != queueRead) return;
        ApplyQueue(state);
    }

    internal static QueueSnapshot ParseQueue(MusicQueuePageResult reply)
    {
        SongRow? current = reply.Current is null ? null
            : SongRow.FromRecord(reply.Current.Song, reply.Current.EntryId);
        var feedbackContext = reply.Current is { Context.IsEmpty: false } entry ? entry.Context : null;
        return new(current, reply.Mode, reply.PersistenceState == "saved", feedbackContext, reply.Source);
    }

    internal void ApplyQueue(QueueSnapshot state)
    {
        if (current is not null && state.Current is not null && current.EntryId == state.Current.EntryId &&
            current.Record.ContentEquals(state.Current.Record))
            state = state with { Current = current };
        var before = (CurrentSongId, CurrentTitle, CurrentArtist, CurrentAlbum, HasCurrent,
            CurrentTrackIdentity, PlaybackPresentationKey, Mode, Saved: queueSaved);
        var changedCurrent = !ReferenceEquals(current, state.Current);
        if (changedCurrent && current is not null) current.PropertyChanged -= CurrentSongChanged;
        current = state.Current; queueSource = state.Source; mode = state.Mode; queueSaved = state.Saved;
        if (changedCurrent && current is not null && playbackSubscribed) current.PropertyChanged += CurrentSongChanged;
        if (before.CurrentSongId != CurrentSongId) Changed(nameof(CurrentSongId));
        if (before.CurrentTitle != CurrentTitle) Changed(nameof(CurrentTitle));
        if (before.CurrentArtist != CurrentArtist) Changed(nameof(CurrentArtist));
        if (before.CurrentAlbum != CurrentAlbum) Changed(nameof(CurrentAlbum));
        if (before.HasCurrent != HasCurrent) Changed(nameof(HasCurrent));
        if (before.CurrentTrackIdentity != CurrentTrackIdentity) Changed(nameof(CurrentTrackIdentity));
        if (before.PlaybackPresentationKey != PlaybackPresentationKey) Changed(nameof(PlaybackPresentationKey));
        if (before.Mode != Mode) { Changed(nameof(Mode)); Changed(nameof(ModeText)); }
        RefreshCurrentArtwork();
        if (changedCurrent || before.Saved != queueSaved) playbackPresentation.Refresh();
        currentFeedbackContext = state.FeedbackContext;
        UpdateFeedbackSelection();
        UpdateSourceChoicesIfOpen();
        ctx.UpdateLyricSources();
        ctx.RefreshBindings();
        if (changedCurrent) { PublishFavorite(false); _ = RefreshCurrentFavoriteAsync(); }
    }

    private void CurrentSongChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (stopping || !ReferenceEquals(sender, current)) return;
        switch (args.PropertyName)
        {
            case nameof(SongRow.Title): Changed(nameof(CurrentTitle)); break;
            case nameof(SongRow.Artist): Changed(nameof(CurrentArtist)); break;
            case nameof(SongRow.Album): Changed(nameof(CurrentAlbum)); break;
            case nameof(SongRow.Cover): RefreshCurrentArtwork(); break;
            case nameof(SongRow.IsOnline): playbackPresentation.Refresh(); break;
        }
    }

    internal async Task<bool> StopOwnedPlayback(Func<bool>? admission = null)
    {
        if (admission is not null && !admission()) return false;
        var epoch = playbackEpoch; var entry = openedEntry;
        var outputIdentity = playback.Identity;
        await RetireMusicRecovery();
        if (epoch != playbackEpoch || openedEntry != entry || admission is not null && !admission() ||
            playback.Identity != outputIdentity && playback.Identity != entry)
            return false;
        positionTimer?.Stop();
        FinishFeedback("ui");
        ClearChorus();
        CancelOnline();
        playbackEpoch++; openedEntry = null; recorded = false;
        ctx.ClearSearchRecommendationStart();
        Changed(nameof(PlaybackPresentationKey));
        bool hadInstallation = playbackInstallation is not null;
        playbackInstallation = null;
        ctx.ClearLyricsForPlaybackStop();
        if (hadInstallation) PlaybackSourceBindings();
        if (playback.Identity is not null) await playback.StopAsync();
        return true;
    }

    internal async Task StartCurrent(CancellationToken cancellationToken, bool automatic = false,
        Func<bool>? admission = null, Action<long>? ownsEpoch = null,
        Recommendations.MusicRecommendationFeedback? recommendation = null)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (admission is not null && !admission()) throw new OperationCanceledException();
        if (stopping) throw new MusicOperationException("SHUTTING_DOWN");
        if (current is not { EntryId: not null } selected) throw new MusicOperationException("NO_PLAYBACK_TARGET");
        if (!queueSaved) throw new MusicOperationException("STORAGE_CONFLICT");
        bool Admitted() => !stopping && !disposed && selected == current && (admission is null || admission());
        if (!await StopOwnedPlayback(Admitted) || !Admitted()) throw new OperationCanceledException();
        SelectFeedback(selected, automatic, recommendation);
        var epoch = playbackEpoch;
        ownsEpoch?.Invoke(epoch);
        if (selected.IsOnline)
        {
            await OpenOnlineCurrentAsync(selected, epoch, cancellationToken, admission);
            await RestorePlaybackRateAsync(selected, epoch, cancellationToken);
            if (epoch == playbackEpoch) ctx.RestoreLyricsIfNeeded();
            return;
        }
        using var request = BeginLocalOnlineRequest(cancellationToken);
        try
        {
            var media = new ResolvedMusic(await files.ResolveAsync(selected.Record.LocalFileId ?? "", request.Token), new Dictionary<string, string>());
            request.Token.ThrowIfCancellationRequested();
            if (stopping || epoch != playbackEpoch || selected != current || admission is not null && !admission())
                throw new OperationCanceledException();
            openedEntry = selected.EntryId; recorded = false;
            await playback.OpenAsync(selected.EntryId, media.Uri!, selected.Title, media.Headers, request.Token);
            await RestorePlaybackRateAsync(selected, epoch, request.Token);
            if (epoch == playbackEpoch) ctx.RestoreLyricsIfNeeded();
        }
        finally { EndLocalOnlineRequest(request); }
    }

    private void OnPositionTimerTick()
    {
        if (stopping || disposed || !OwnsCurrent || !playback.IsPlaying)
        {
            positionTimer?.Stop();
            return;
        }
        SampleFeedback();
        ObserveMusicPreload();
        playbackPresentation.RefreshPosition();
    }

    private void PlaybackChanged(object? sender, EventArgs args)
    {
        if (stopping || disposed || ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(() =>
        {
            if (stopping || disposed) return;
            if (OwnsCurrent && playback.IsPlaying) positionTimer?.Start();
            else positionTimer?.Stop();
            CheckMediaDuration();
            SampleFeedback();
            if (!OwnsCurrent || !playback.HasMedia) ClearRateReceipt();
            if ((!OwnsCurrent || !playback.HasMedia) && musicRecovery is not { Opening: true })
                ctx.ClearSearchRecommendationStart();
            ObserveMusicPreload();
            SyncChorus();
            playbackPresentation.Refresh();
        });
    }

    private void PlaybackStarted(object? sender, EventArgs args)
    {
        if (stopping || disposed || ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(() =>
        {
            if (stopping || disposed || playback.Identity != openedEntry || openedEntry is null) return;
            var state = musicRecovery;
            if (state is not null)
            {
                if (!CurrentRecovery(state)) return;
                if (state.Pending is { } pending)
                {
                    if (CurrentPendingMedia(state, pending)) pending.SourceStarted = true;
                    return;
                }
            }
            AcceptPlaybackStarted(state);
        });
    }

    private void AcceptPlaybackStarted(MusicRecovery? state)
    {
        if (state is not null && !CurrentRecovery(state)) return;
        CheckMediaDuration();
        if (state?.PendingFailure == "RECORDING_MISMATCH") return;
        ctx.CommitCatalogPlayback();
        if (recorded)
        {
            if (state is { ConfirmSourceOnStart: true })
            {
                state.ConfirmSourceOnStart = false;
                ConfirmOfficialPlayback();
                ConfirmFileCache(state);
                StartFeedback(); SampleFeedback();
            }
            return;
        }
        if (state is not null)
            state.ConfirmSourceOnStart = false;
        var entry = openedEntry; var epoch = playbackEpoch; var stamp = ctx.StatusEpoch;
        recorded = true; playbackEvent++;
        ConfirmOfficialPlayback();
        ConfirmFileCache(state);
        StartFeedback(observedStart: true);
        ctx.OnPlaybackStartedRecorded();
        var task = Record();
        AddEventWrite(task); _ = Observe();
        async Task Record()
        {
            try { await application.Library.RecordPlayedHistoryAsync(entry!, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), lifetime.Token); }
            catch (OperationCanceledException) { }
            catch
            {
                if (!stopping && epoch == playbackEpoch && stamp == ctx.StatusEpoch)
                    ctx.SetStatus("播放记录保存失败");
            }
        }
        async Task Observe() { try { await task; } finally { RemoveEventWrite(task); } }
    }

    private void PlaybackEnded(object? sender, EventArgs args)
    {
        if (stopping || disposed || ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(() =>
        {
            if (stopping || disposed || openedEntry is null || playback.Identity != openedEntry || endedEpoch == playbackEpoch) return;
            positionTimer?.Stop();
            TrackMusicRecovery(RetireMusicRecovery());
            FinishFeedback("end");
            var epoch = endedEpoch = playbackEpoch; var entry = openedEntry;
            _ = RunPlaybackActionAsync(async _ =>
            {
                if (!stopping && epoch == playbackEpoch && current?.EntryId == entry && playback.Identity == entry)
                    await StepCore(true, "ended");
            }, supersede: false);
        });
    }

    private void PlaybackFailed(object? sender, EventArgs args)
    {
        if (stopping || disposed || ctx.Dispatcher.IsClosing) return;
        _ = ctx.Dispatcher.EnqueueAsync(() =>
        {
            if (stopping || disposed) return;
            positionTimer?.Stop();
            if (playback.Identity == openedEntry && !recorded)
                ctx.ClearSearchRecommendationStart();
            if (TryRecover()) return;
            if (musicRecovery is { Opening: false })
                TrackMusicRecovery(RetireMusicRecovery());
            if (!stopping && playback.Identity == openedEntry)
            {
                FinishFeedback("error");
                ctx.SetStatus(playback.LastErrorCode == PlaybackError.AudioDeviceUnavailable
                    ? ErrorText(new MusicOperationException(PlaybackError.AudioDeviceUnavailable))
                    : "播放失败");
            }
        });
    }

    internal void RefreshSongsFromRepository(IReadOnlySet<string> ids, Func<string, MusicSongRecord?> read, long publication)
    {
        if (current is { } song && ids.Contains(song.Id))
            song.ApplyRepository(read(song.Id), publication);
    }
}
