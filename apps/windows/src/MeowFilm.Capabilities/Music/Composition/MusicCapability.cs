using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core;
using MeowFilm.Capabilities.Accounts;
using Microsoft.UI.Xaml;
using MeowFilm.Audio;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Feedback;
using MeowFilm.Capabilities.Recommendations;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using MeowFilm.Platform.Files;
using MeowFilm.Platform.Storage;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Explicit composition of domain services, playback owners and retained page controllers.</summary>
public sealed partial class MusicCapability : MusicStateObject, IDesktopModule, IDesktopStartupParticipant,
    IDesktopNavigationSource, IDesktopGeneralSettingsSource, IDesktopGlobalSurfaceSource, IMusicHandoffEligibleSurface, IDebugModuleAdapterSource,
    IMusicContentActions, IMusicVipActions
{
    private readonly OwnerDispatcher dispatcher;
    private readonly GrantedMediaFiles localFiles;
    private readonly PlaybackCache.MusicAudioFileCache audioFiles;
    private readonly PlaybackCache.MusicChorusCache chorus;
    private readonly MusicHomeSnapshotStore homeSnapshots;
    private readonly MusicPersonalDataTransfer personalDataTransfer;
    private readonly MusicRecommendationCoordinator recommendations;
    private readonly MusicPlayIntent play;
    private readonly MusicOfficialAudioClient officialAudio;
    private readonly DesktopLyricsController desktopLyrics;
    private readonly MusicCatalogOptionalReadService optionalReads;
    private readonly MusicDebugAdapter debugAdapter;
    private readonly IDisposable? cacheRegistration;
    private readonly HashSet<Task> changes = [];
    private Task? preparation, disposal;
    private bool stopping;
    public MusicCapability(IRuntimeClient runtime, IStorageDatabase dataStore, IStorageDatabase cacheStore,
        NativeAudioPlayback audio, ArtworkService artwork, string playbackCacheRoot, OwnerDispatcher dispatcher)
    {
        this.dispatcher = dispatcher;
        Application = new(dataStore, cacheStore, runtime);
        personalDataTransfer = new(dataStore, Application.Songs);
        ArtworkLoader = artwork; PlaybackDevice = audio;
        localFiles = new(dataStore, [".mp3", ".flac", ".m4a", ".aac", ".ogg", ".opus", ".wav", ".wma"]);
        audioFiles = new(playbackCacheRoot, cacheStore); chorus = new(cacheStore); homeSnapshots = new(cacheStore);
        var official = officialAudio = new MusicOfficialAudioClient(Application.Accounts, Application.Platform, Application.SourceCache);
        var resolver = new MusicSourceResolver(Preferences, Exclusions, Application.Scripts, official,
            Application.SongMatcher, Application.Songs, Application.SourceCache, audioFiles);
        Playback = new(audio, Application.Songs, Application.Queue, Application.History, Application.Collections,
            Preferences, Exclusions, resolver, audioFiles, localFiles, artwork, dispatcher, new(Application.PlatformCatalog, chorus), Application.Catalog);
        play = new(Application.Queue, Playback);
        recommendations = new(Application.PlatformCatalog, Application.Queue, Application.Songs, play, Application.Accounts, dataStore,
            () => Playback.ChangeModeAsync(1));
        CatalogPlayback = new(Playback, recommendations, dispatcher);
        Queue = new(Application.Queue, Application.Songs, Application.Collections, play, Playback, recommendations, dispatcher);
        Lyrics = new(Playback, Application.Lyrics, Application.LocalLyrics, Preferences, dispatcher);
        desktopLyrics = new(Preferences, Playback, Lyrics, dispatcher);
        Presentation = new(this);
        Settings = new(Preferences, Exclusions, Application.Queue, Application.Songs, Application.Scripts,
            Playback.RevokeSourceAsync, () => ClearAllMusicCachesAsync(), official.CheckAsync, dispatcher, runtime as IRuntimeRecovery,
            Application.PlatformCatalog, Application.Accounts, Application.Collections, Application.History);
        Accounts = new(Application.Accounts, Preferences, Application.LibrarySync,
            dispatcher.Queue, () => Presentation.Settings);
        Library = new(Application.Collections, Application.Songs, Application.History, Preferences, this, dispatcher);
        Home = new(Preferences, Application.Songs, homeSnapshots, Application.Catalog, Application.Accounts, this, dispatcher);
        Explore = new(Preferences, Application.Catalog, Application.Accounts, this, this, dispatcher);
        Detail = new(Application.Catalog, Application.Collections, Application.Accounts, this, dispatcher);
        Discovery = new(Application.Discovery, Application.Accounts, this, dispatcher);
        Search = new(Application.Search, Preferences, Application.Accounts, Application.Catalog, Playback, this, dispatcher);
        optionalReads = new(Application.Catalog, Application.Accounts, this);
        Playback.OpenDetail = OpenPlayerDetailAsync; Playback.OpenQueue = OpenPlayQueueAsync;
        Playback.MediaShortcut = ExecuteMediaShortcutAsync; Playback.TryConsumeTailRecommendation = recommendations.TryConsumeTailAsync; Playback.AdvanceRestrictedRecommendation = recommendations.AdvanceRestrictedAsync;
        Playback.IsRecommendationContinueActive = recommendations.IsRecommendationContinueActive;
        Playback.RetireRecommendationContinue = recommendations.RetireContinueAsync;
        Playback.Selected += (entry, song) => Application.Feedback.Select(new(entry.EntryId, song, entry.Context)
        { Recommendation = recommendations.GetFeedback(entry.EntryId) is { } feedback ? new(feedback, () => recommendations.GetFeedback(entry.EntryId) == feedback) : null });
        Playback.Sampled += (entry, pos, duration, playing, rate, mode) =>
        {
            Application.Feedback.Observe(entry, pos, duration, playing, rate, mode);
            recommendations.ObservePlayback(new(entry, playing, pos > 0, duration > 0));
        };
        Playback.Started += Application.Feedback.Started; Playback.Finished += Application.Feedback.Finish;
        Playback.Failed += Report; recommendations.Failed += Report; Queue.Failed += Report; Lyrics.Failed += Report;
        desktopLyrics.Failed += Report;
        Lyrics.Notice += Notify; Accounts.Notice += Notify;
        Lyrics.ImportOwner = () => Presentation.Player;
        Application.AccountSessionChanged += AccountChanged;
        Application.Scripts.SourcesChanged += ScriptChanged;
        Application.Collections.LocalCollectionsChanged += PersistMatches;
        Application.LocalLyrics.LocalLyricsChanged += PersistMatches;
        Library.NavigationChanged += RebuildNavigation;
        RebuildNavigation(); debugAdapter = new(this);
        if (DebugLog.IsEnabled) cacheRegistration = DebugCacheRegistry.Register("music", GetCacheStatsAsync, Application.ClearMemoryCaches);
    }
    public MusicNativeApplication Application { get; }
    public MusicPreferencesService Preferences => Application.Preferences;
    public MusicExclusionService Exclusions => Application.Exclusions;
    public MusicSettingsPageController Settings { get; }
    public MusicAccountsController Accounts { get; }
    public MusicPlaybackCoordinator Playback { get; }
    internal MusicCatalogPlaybackState CatalogPlayback { get; }
    public MusicQueueProjection Queue { get; }
    public MusicLyricCoordinator Lyrics { get; }
    public MusicLibraryController Library { get; }
    public MusicHomeController Home { get; }
    public MusicExploreController Explore { get; }
    public MusicPlaylistDetailController Detail { get; }
    public MusicDiscoveryController Discovery { get; }
    public MusicSearchController Search { get; }
    internal MusicPresentation Presentation { get; }
    internal Action<FrameworkElement> AnimateQueueAdd => Presentation.QueueFly.AnimateFrom;
    internal ArtworkService ArtworkLoader { get; }
    internal NativeAudioPlayback PlaybackDevice { get; }
    internal DesktopLyricsController DesktopLyrics => desktopLyrics;
    internal string? LastPlaybackError { get; private set; }
    internal MusicCatalogOptionalReadService OptionalReads => optionalReads;
    internal MusicDebugAdapter DebugAdapterInstance => debugAdapter;
    public IDebugModuleAdapter DebugAdapter => debugAdapter;
    internal bool CanEdit => !stopping;
    internal ObservableCollection<SongRow> ActiveSongs => CurrentRoute.StartsWith("catalog-", StringComparison.Ordinal) ? Detail.CatalogSongsSource : Library.LibrarySongsSource;
    public string Id => "music";
    public string Title => "音乐";
    public string Version => "0.4.0";
    public ObservableCollection<NavigationItem> Navigation { get; } = [];
    public FrameworkElement View => Presentation.Page;
    public FrameworkElement SettingsView => Presentation.Settings;
    public FrameworkElement AppearanceSettingsView => Presentation.Appearance;
    public FrameworkElement CacheSettingsView => Presentation.CacheSettings;
    public FrameworkElement PlayerView => Presentation.Player;
    public event EventHandler<DesktopNavigationRequestEventArgs>? NavigationRequested;
    public event EventHandler<DesktopGlobalSurfaceRequestEventArgs>? GlobalSurfaceRequested;
    private void Notify(string message) => NoticeOutlet.Post(Presentation.ResolveModalAnchor(MusicModalAnchor.Active), message, this);
    private void Report(Exception error) => _ = dispatcher.EnqueueAsync(() => { if (error is OperationCanceledException) return; var code = MusicErrors.ErrorCode(error); if (code is "SYNC_BUSY" or "SYNC_SUPERSEDED" or "CANCELLED") return; LastPlaybackError = code; Notify(MusicErrors.ErrorText(error)); });
    private void TrackChange(Func<Task> action)
    {
        if (stopping) return;
        var task = action(); changes.Add(task);
        _ = Observe();
        async Task Observe() { try { await task; } catch (OperationCanceledException) { } catch (Exception error) { Report(error); } finally { changes.Remove(task); } }
    }
    private void AccountChanged(string platform) => _ = dispatcher.EnqueueAsync(() => TrackChange(async () =>
    {
        Application.PlatformCatalog.Invalidate(platform);
        recommendations.Invalidate(platform);
        await Playback.InvalidatePlatformAsync(platform);
        await Application.SongMatcher.InvalidateAsync(platform);
        await Application.Lyrics.InvalidateAsync(platform);
        await Application.SourceCache.ClearAsync(platform, default);
        await audioFiles.ClearOfficialAsync(platform, default); await chorus.ClearAsync(platform, default);
        await homeSnapshots.ClearAsync(default); await Lyrics.RefreshLyricsAsync();
    }));
    private void ScriptChanged() => _ = dispatcher.EnqueueAsync(() => TrackChange(async () =>
    {
        await Playback.InvalidateScriptsAsync();
        await Application.Lyrics.InvalidateScriptsAsync();
        await Lyrics.RefreshLyricsAsync();
    }));
    private void PersistMatches() => _ = dispatcher.EnqueueAsync(() => TrackChange(async () =>
    { await Application.Queue.FlushDurableStateAsync(); await Application.History.FlushDurableStateAsync(); await Application.SongMatcher.PersistAsync(default); }));
    internal async Task ClearAllMusicCachesAsync(CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        await Application.Lyrics.ClearAllAsync(); await audioFiles.ClearAsync(token);
        await chorus.ClearAsync(null, token); await homeSnapshots.ClearAsync(token);
        await Application.ClearCachesAsync(token);
    }
    internal async Task<object?> GetCacheStatsAsync(CancellationToken token = default) => new
    {
        lyrics = await Application.LyricsCache.GetStatsAsync(token), audioFiles = await audioFiles.GetStatsAsync(token),
        chorus = await chorus.GetStatsAsync(token), homeSnapshot = await homeSnapshots.GetStatsAsync(token),
        application = await Application.GetCacheStatsAsync(token)
    };
    public async Task RunAsync(Func<Task> action) { try { await action(); } catch (OperationCanceledException) { } catch (Exception error) { Report(error); } }
    public string OperationErrorText(Exception error) => MusicErrors.ErrorText(error);
    public async Task PrepareStartupAsync(CancellationToken token = default)
    {
        await Settings.PreloadLocalAsync(token);
        await Accounts.PreloadLocalAsync(token);
    }
    public FrameworkElement GetGlobalSurface(DesktopGlobalSurface surface)
    {
        if (surface == DesktopGlobalSurface.PlayerDetail) { Presentation.PrepareDetail(); return Presentation.Detail; }
        if (surface == DesktopGlobalSurface.PlayQueue) return Presentation.Queue;
        throw new ArgumentOutOfRangeException(nameof(surface));
    }
    public async Task ActivateGlobalSurfaceAsync(DesktopGlobalSurface surface, CancellationToken token)
    {
        if (surface == DesktopGlobalSurface.PlayerDetail) { Lyrics.SetPlayerDetailOpen(true); await Presentation.Detail.ActivateAsync(token); }
        else await Queue.OpenQueueSurfaceAsync();
    }
    public void DeactivateGlobalSurface(DesktopGlobalSurface surface)
    { if (surface == DesktopGlobalSurface.PlayerDetail) { Lyrics.SetPlayerDetailOpen(false); Presentation.DeactivateDetail(); } else Queue.CloseQueueSurface(); }
    public Task OpenPlayerDetailAsync() { if (!stopping) GlobalSurfaceRequested?.Invoke(this, new(DesktopGlobalSurface.PlayerDetail)); return Task.CompletedTask; }
    public Task OpenPlayQueueAsync() { if (!stopping) GlobalSurfaceRequested?.Invoke(this, new(DesktopGlobalSurface.PlayQueue)); return Task.CompletedTask; }
    public async Task ExecuteMediaShortcutAsync(MediaShortcutAction action)
    {
        switch (action)
        {
            case MediaShortcutAction.TogglePlayback: await Playback.TogglePlaybackAsync(); break;
            case MediaShortcutAction.Previous: await Playback.StepAsync(false); break;
            case MediaShortcutAction.Next: await Playback.StepAsync(true); break;
            case MediaShortcutAction.VolumeUp: await Playback.StepVolumeAsync(5); break;
            case MediaShortcutAction.VolumeDown: await Playback.StepVolumeAsync(-5); break;
            case MediaShortcutAction.ToggleFavorite: await Playback.ToggleCurrentFavoriteAsync(); break;
            case MediaShortcutAction.ToggleDesktopLyrics: await Lyrics.ToggleDesktopLyricsAsync(); break;
            case MediaShortcutAction.ToggleTranslation: Lyrics.ToggleLyricTranslation(); break;
            default: throw new ArgumentOutOfRangeException(nameof(action));
        }
    }
    public async Task<(JsonObject Appearance, string CatalogSource, double PlaybackVolume, JsonObject DesktopLyrics, JsonObject Music)> ExportTransferAsync(CancellationToken ct = default)
    {
        var snapshot = await Preferences.ExportAsync(ct);
        var music = new JsonObject
        {
            ["online"] = Preferences.ExportOnlineTransferJson(snapshot.OnlineSettings),
            ["playback"] = Preferences.ExportPlaybackPolicyTransferJson(snapshot, Playback.Mode, await Preferences.GetTracksAsync(ct)),
            ["search"] = Preferences.ExportSearchTransferJson(snapshot.SearchPolicy),
            ["feedback"] = Preferences.ExportFeedbackTransferJson(snapshot.FeedbackSettings)
        };
        music["accounts"] = MusicAccountTransfer.Encode(await Application.Accounts.ExportEntriesAsync(ct));
        music["sourceExclusions"] = await Exclusions.ExportTransferJsonAsync(ct);
        music["sync"] = await Application.LibrarySync.ExportTransferJsonAsync(ct);
        music["scripts"] = await Application.Scripts.ExportNetworkTransferJsonAsync(ct);
        return (Preferences.ExportAppearanceTransferJson(snapshot.Appearance), snapshot.CatalogSource.Platform,
            Preferences.ExportPlaybackVolumeTransfer(snapshot.DeviceSettings), Preferences.ExportDesktopLyricsTransferJson(snapshot.DesktopLyrics), music);
    }
    public Task<JsonObject> ExportPersonalDataTransferJsonAsync(CancellationToken ct = default) =>
        personalDataTransfer.ExportAsync(ct);
    public Task<SettingsTransferReceipt> ImportPersonalDataTransferJsonAsync(JsonElement block, CancellationToken ct = default) =>
        personalDataTransfer.ImportAsync(block, ct);
    public async Task RefreshPersonalDataAfterImportAsync(CancellationToken ct = default)
    {
        await Application.Queue.ReloadFromDatabaseAsync(ct);
        var queue = await Application.Queue.ReadQueueAsync(ct);
        await Playback.RefreshQueueAsync(queue);
        await Application.History.ReloadFromDatabaseAsync(ct);
        Application.Collections.NotifyCollectionsChanged();
    }
    public Task<SettingsTransferGroupResult> ImportGeneralTransferJsonAsync(JsonElement generalBlock, CancellationToken ct = default) =>
        Preferences.ImportGeneralTransferJsonAsync(generalBlock, ct);
    public Task<SettingsTransferGroupResult> ImportDesktopLyricsTransferJsonAsync(JsonElement block, CancellationToken ct = default) =>
        Preferences.ImportDesktopLyricsTransferJsonAsync(block, ct);
    public async Task<SettingsTransferReceipt> ImportTransferJsonAsync(JsonElement musicBlock, CancellationToken ct = default)
    {
        var receipt = new SettingsTransferReceipt();
        if (SettingsTransferJson.TryGetArray(musicBlock, "accounts", out var accounts))
            receipt.Add(await Application.Accounts.ImportOfflineEntriesAsync(accounts, ct));
        receipt.Add(await Preferences.ImportMusicPreferencesTransferJsonAsync(musicBlock, ct));
        if (SettingsTransferJson.TryGetArray(musicBlock, "sourceExclusions", out var exclusions)) receipt.Add(await Exclusions.ImportTransferJsonAsync(exclusions, ct));
        if (SettingsTransferJson.TryGetObject(musicBlock, "playback", out var playback))
        {
            var group = new SettingsTransferGroupResult("music", "playback");
            if (SettingsTransferJson.TryGetInt32(playback, "mode", out int mode) && mode is >= 1 and <= 3) { if (Playback.Mode != mode) { await Playback.ChangeModeAsync(mode); group.Applied++; } else group.Unchanged++; }
            var tracks = await Preferences.GetTracksAsync(ct);
            var next = new LyricTracks(
                SettingsTransferJson.TryGetBool(playback, "showMainLyric", out bool main) ? main : tracks.Main,
                SettingsTransferJson.TryGetBool(playback, "showTranslation", out bool translation) ? translation : tracks.Translation,
                SettingsTransferJson.TryGetBool(playback, "showRomanization", out bool romanization) ? romanization : tracks.Romanization);
            if (next != tracks) { await Preferences.SaveTracksAsync(next, ct); group.Applied++; }
            else group.Unchanged++;
            receipt.Add(group);
        }
        if (SettingsTransferJson.TryGetObject(musicBlock, "sync", out var sync)) receipt.Add(await Application.LibrarySync.ImportTransferJsonAsync(sync, ct));
        if (SettingsTransferJson.TryGetArray(musicBlock, "scripts", out var scripts)) receipt.Add(await Application.Scripts.ImportNetworkTransferJsonAsync(scripts, ct));
        foreach (string key in new[] { "accounts", "sourceExclusions", "scripts" })
            if (musicBlock.TryGetProperty(key, out var raw) && raw.ValueKind is not (JsonValueKind.Array or JsonValueKind.Null))
                receipt.Add(new SettingsTransferGroupResult("music", key).AddUnadopted("invalid_section"));
        if (musicBlock.TryGetProperty("sync", out var syncRaw) && syncRaw.ValueKind is not (JsonValueKind.Object or JsonValueKind.Null))
            receipt.Add(new SettingsTransferGroupResult("music", "sync").AddUnadopted("invalid_section"));
        return receipt;
    }
    public void AttachSharedVipProvider(IMusicSharedVipLeaseProvider? provider) =>
        officialAudio.AttachSharedVipProvider(provider);

    public Task WaitSharedRevocationSettledAsync(CancellationToken token = default) =>
        officialAudio.WaitSharedRevocationSettledAsync(token);

    public async Task AdoptRemoteQueueAsync(IReadOnlyList<MusicSongRecord> songs, int currentIndex, bool autoPlay, CancellationToken token = default)
    {
        if (stopping) return;
        if (!dispatcher.HasThreadAccess)
        {
            if (dispatcher.IsClosing) return;
            await dispatcher.EnqueueAsync(() => AdoptRemoteQueueAsync(songs, currentIndex, autoPlay, token), cancellationToken: token).ConfigureAwait(false);
            return;
        }
        if (songs.Count == 0)
        {
            await Application.Queue.ClearQueueAsync(token);
            return;
        }
        int safeIndex = Math.Clamp(currentIndex, 0, songs.Count - 1);
        if (autoPlay)
        {
            await play.PlayAsync(songs, safeIndex);
        }
        else
        {
            var saved = await Application.Queue.ReplaceQueueAsync(songs, safeIndex, cancellationToken: token);
            await Playback.RefreshQueueAsync(saved);
        }
    }

    public async Task RefreshSourcesAfterSyncAsync(CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (stopping) return;
        if (!dispatcher.HasThreadAccess)
        {
            if (dispatcher.IsClosing) return;
            await dispatcher.EnqueueAsync(() => RefreshSourcesAfterSyncAsync(token), cancellationToken: token).ConfigureAwait(false);
            return;
        }
        await Settings.Sources.RefreshAsync();
    }

    public async Task RefreshSettingsAfterImportAsync(CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (stopping) return;
        if (!dispatcher.HasThreadAccess)
        {
            if (dispatcher.IsClosing) return;
            await dispatcher.EnqueueAsync(() => RefreshSettingsAfterImportAsync(token), cancellationToken: token).ConfigureAwait(false);
            return;
        }
        await Settings.ReadPreferencesAsync();
        await Settings.Sources.RefreshAsync();
        await Settings.ReloadExclusionsAsync();
        await Accounts.RefreshAfterImportAsync();
        await Playback.RefreshPreferencesAfterImportAsync();
    }
    public Task PrepareShutdownAsync() => preparation ??= PrepareCoreAsync();
    private async Task PrepareCoreAsync()
    {
        stopping = true; DeactivateContent();
        Presentation.Dispose();
        CatalogPlayback.Dispose();
        Settings.Dispose();
        Application.AccountSessionChanged -= AccountChanged; Application.Scripts.SourcesChanged -= ScriptChanged;
        Application.Collections.LocalCollectionsChanged -= PersistMatches;
        Application.LocalLyrics.LocalLyricsChanged -= PersistMatches;
        await MusicErrors.ReleaseAllAsync(Presentation.DeactivateSettingsAsync,
            () => Task.WhenAll(changes.ToArray()),
            () => desktopLyrics.DisposeAsync().AsTask(), () => Lyrics.DisposeAsync().AsTask(),
            () => recommendations.PrepareShutdownAsync(), () => Playback.DisposeAsync().AsTask(),
            () => audioFiles.DisposeAsync().AsTask(),
            () => MusicErrors.ReleaseAllAsync(ContentControllers.Append(Search).Select<MusicContentController, Func<Task>>(
                controller => () => controller.DisposeAsync().AsTask()).ToArray()),
            () => optionalReads.DisposeAsync().AsTask(), () => Accounts.DisposeAsync().AsTask(),
            () => Application.PrepareShutdownAsync());
    }
    public Task AbortAsync() => disposal ??= DisposeCoreAsync();
    public ValueTask DisposeAsync() => new(AbortAsync());
    private Task DisposeCoreAsync() => MusicErrors.ReleaseAllAsync(PrepareShutdownAsync,
        () => { Presentation.Dispose(); cacheRegistration?.Dispose(); Queue.Dispose(); return Task.CompletedTask; },
        () => recommendations.DisposeAsync().AsTask(), () => audioFiles.DisposeAsync().AsTask(),
        () => homeSnapshots.DisposeAsync().AsTask(), () => Application.DisposeAsync().AsTask());
}
