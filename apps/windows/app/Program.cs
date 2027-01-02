using MeowFilm.AppHost;
using MeowFilm.App;
using MeowFilm.Audio;
using MeowFilm.Capabilities;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Film.Rules;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;
using MeowFilm.Core.Runtime;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using MeowFilm.Media;
using MeowFilm.SystemMedia;
using System.IO;
using System.Runtime.InteropServices;

internal static class Program
{
    [STAThread]
    private static void Main(string[] args)
    {
        var (debugOptions, debugError) = DebugLaunchOptions.Parse(args);
        if (debugError is not null)
        {
            Console.Error.WriteLine(debugError);
            Environment.ExitCode = 2;
            return;
        }
        var effectivePaths = AppDataPaths.Resolve(debugOptions);
        if (!AppInstallationLifetime.TryEnter(effectivePaths.Documents))
        {
            MessageBox(0, $"正在安装或卸载 {AppIdentity.Name}，请完成后重试。", AppIdentity.Name, 0x40);
            return;
        }
        NativeAudioPlayback? musicPlayback = null;
        MusicCapability? musicCapability = null;
        FilmPlayback? filmPlayback = null;
        FilmCapability? filmCapability = null;
        PanAccounts? panAccounts = null;
        MeowFilm.Threading.OwnerDispatcher? ownerDispatcher = null;
        AppPlaybackCoordinator? playbackCoordinator = null;
        FilmRuleService? pendingRules = null;
        FilmSourceService? pendingSources = null;
        FilmMetadataService? pendingMetadata = null;
        SearchResultsPage? searchPage = null;
        HistoryPage? historyPage = null;
        AppMediaWindowAttachment? pendingMediaAttachment = null;
        AppLauncher.Run(new(AppIdentity.RuntimeId, RuntimeHttpProtocol.Modules.Select(item => new RuntimeModule(item.Key, item.Value.Version)).ToArray()),
            (runtime, dataStorage, cacheStorage, artworkDiskStore, artwork, cachePreferences, capabilities, dispatcher) =>
            {
                ownerDispatcher = dispatcher;
                panAccounts = new PanAccounts(runtime, dataStorage, dispatcher);
                playbackCoordinator = new(
                    stopMusic: () => musicCapability?.Playback.StopAsync() ?? musicPlayback?.StopAsync() ?? Task.CompletedTask,
                    stopFilm: () => filmCapability?.PlaybackSession.PreemptAsync() ?? filmPlayback?.StopAsync() ?? Task.CompletedTask,
                    hasOutput: owner => owner == "film"
                        ? filmPlayback?.HasOutput == true
                        : musicPlayback is { HasMedia: true } or { IsPlaying: true });
                musicPlayback = new NativeAudioPlayback(acquireOutput: playbackCoordinator.AcquireMusicAsync);
                filmPlayback = new FilmPlayback(acquireOutput: playbackCoordinator.AcquireFilmAsync);
                filmPlayback.UpdateBufferPolicy(cachePreferences!.FilmVideoCacheLimitMb > 0, cachePreferences.FilmVideoMemoryBufferMb);
                cachePreferences.AttachFilmVideoBufferPolicy(filmPlayback.UpdateBufferPolicy);
                musicPlayback.StateChanged += (_, _) =>
                {
                    if (musicPlayback is { HasMedia: false, IsPlaying: false })
                        playbackCoordinator?.ReleaseOwner("music");
                };
                filmPlayback.StateChanged += (_, _) =>
                {
                    if (filmPlayback is { HasOutput: false })
                        playbackCoordinator?.ReleaseOwner("film");
                };
                var cacheRoot = effectivePaths.Caches;
                musicCapability = new MusicCapability(runtime, dataStorage, cacheStorage, musicPlayback, artwork,
                    Path.Combine(cacheRoot, "music-audio"), dispatcher);
                capabilities.Add(musicCapability);
                pendingRules = new FilmRuleService(runtime, dataStorage);
                pendingSources = new FilmSourceService(runtime, dataStorage);
                pendingMetadata = new FilmMetadataService(runtime, dataStorage, dispatcher);
                var capture = runtime as IRuntimeConnectionSource ?? throw new InvalidOperationException("RUNTIME_CAPTURE_UNAVAILABLE");
                filmCapability = new FilmCapability(pendingRules, pendingSources, runtime, dataStorage, filmPlayback,
                    capture.CaptureConnectionAsync, pendingMetadata, panAccounts, dispatcher,
                    Path.Combine(effectivePaths.Caches, "film-video"), cacheStorage, cachePreferences!.FilmVideoCacheLimitMb);
                filmCapability.OnEnterPlaybackAsync = musicCapability.Playback.PauseIfActiveAsync;
                cachePreferences!.AttachFilmVideoCache(filmCapability.UpdateVideoCacheLimitAsync, filmCapability.ClearVideoCacheAsync);
                capabilities.Add(filmCapability);
                // The completed module owns these services. On a constructor
                // failure the App resource callback still owns the partial pair.
                pendingRules = null;
                pendingSources = null;
                pendingMetadata = null;
                var novelCapability = new NovelCapability(runtime, dataStorage, cacheStorage, effectivePaths.Temp);
                artwork.RegisterTrustedPrefix("/novel-cover/", (address, token) =>
                    AppLauncher.ReadArtworkAsync(async () => await novelCapability.Sources.LoadCoverBytesAsync(address, token).ConfigureAwait(false)
                        ?? throw new ArtworkException("ARTWORK_EMPTY")));
                capabilities.Add(novelCapability);
            },
            launch => new NativeApplication(launch),
            async () =>
            {
                if (pendingMediaAttachment is not null)
                {
                    await pendingMediaAttachment.DisposeAsync();
                    pendingMediaAttachment = null;
                }
                try
                {
                    searchPage?.Dispose(); searchPage = null;
                    historyPage?.Dispose(); historyPage = null;
                    await Task.WhenAll(pendingRules?.DisposeAsync().AsTask() ?? Task.CompletedTask,
                        pendingSources?.DisposeAsync().AsTask() ?? Task.CompletedTask,
                        pendingMetadata?.DisposeAsync().AsTask() ?? Task.CompletedTask);
                    pendingRules = null; pendingSources = null; pendingMetadata = null;
                    if (panAccounts is not null) { await panAccounts.DisposeAsync(); panAccounts = null; }
                }
                finally
                {
                    try
                    {
                        if (musicPlayback is not null) { await musicPlayback.DisposeAsync(); musicPlayback = null; }
                    }
                    finally
                    {
                        if (filmPlayback is not null) { await filmPlayback.DisposeAsync(); filmPlayback = null; }
                    }
                }
            },
            (window, capabilities) =>
            {
                var music = capabilities.OfType<MusicCapability>().Single();
                var film = capabilities.OfType<FilmCapability>().Single();
                var novel = capabilities.OfType<NovelCapability>().Single();
                var page = searchPage ?? throw new InvalidOperationException("Search page is missing.");
                var history = historyPage ?? throw new InvalidOperationException("History page is missing.");
                var shell = window;
                if (window.SearchHistory is { } searchHistory) music.Discovery.AttachSearchHistory(searchHistory);
                music.OpenSearch = async (query, tab) =>
                {
                    await shell.OpenSearchAsync(query, "music");
                    if (tab != "overview") await page.OpenTabAsync(tab);
                };
                shell.ActivePlaybackOwnerProvider = () => playbackCoordinator?.ActiveOwner;
                page.NavigationToken = () => shell.GetPageNavigationToken(page, film.Id, "film-playback");
                page.NavigateToPlaybackAsync = async (item, token) =>
                {
                    token.ThrowIfCancellationRequested();
                    await film.PlaybackSession.ReceiveSearchPlaybackAsync(item, token);
                    // The page lease is admission only; leaving retires that lease itself.
                    await shell.NavigateFromPageAsync(page, film.Id, "film-playback");
                };
                page.NovelNavigationToken = () => shell.GetPageNavigationToken(page, novel.Id, NovelCapability.ReaderRoute);
                page.NavigateToNovelAsync = async (item, token) =>
                {
                    token.ThrowIfCancellationRequested();
                    await novel.ReceiveBookAsync(item, token);
                    await shell.NavigateFromPageAsync(page, novel.Id, NovelCapability.ReaderRoute);
                };
                history.FilmNavigationToken = () => shell.GetPageNavigationToken(history, film.Id, "film-playback");
                history.NavigateToPlaybackAsync = async (item, token) =>
                {
                    token.ThrowIfCancellationRequested();
                    await film.PlaybackSession.ReceiveSearchPlaybackAsync(item, token);
                    await shell.NavigateFromPageAsync(history, film.Id, "film-playback");
                };
                history.NovelNavigationToken = () => shell.GetPageNavigationToken(history, novel.Id, NovelCapability.ReaderRoute);
                history.NavigateToNovelAsync = async (entry, token) =>
                {
                    token.ThrowIfCancellationRequested();
                    await novel.ReceiveLibraryEntryAsync(entry, token);
                    await shell.NavigateFromPageAsync(history, novel.Id, NovelCapability.ReaderRoute);
                };
                // Platform callbacks are composed before this attachment. Host
                // restoration is App-owned and independent of the selected page.
                _ = ObserveSourcesAsync(film.StartSourcesAsync());
                _ = ObserveSourcesAsync(novel.StartSourcesAsync());
                var settings = shell.MediaControls ?? throw new InvalidOperationException("MEDIA_CONTROLS_MISSING");
                var attachment = pendingMediaAttachment = new AppMediaWindowAttachment(window, settings);
                music.Lyrics.AttachDesktopLyricsOwner(window, shell.RestoreFromTray);
                var systemMedia = new AppSystemMediaAttachment(window, musicPlayback!, music.Playback, filmPlayback!, film,
                    playbackCoordinator!,
                    [new("music", _ => music.Playback.StepAsync(true), _ => music.Playback.StepAsync(false),
                        Play: _ => music.Playback.ResumePlaybackAsync()),
                     new("film", _ => film.PlaybackSession.StepAsync(true), _ => film.PlaybackSession.StepAsync(false), Kind: SystemPlaybackKind.Video,
                        Play: _ => film.PlaybackSession.ResumePlaybackAsync())],
                    enabled: settings.IsAvailable && settings.Preferences.SystemMediaEnabled,
                    stopMusic: music.Playback.StopAsync,
                    dispatcher: window.Dispatcher);
                attachment.OwnSystemMedia(systemMedia, systemMedia.SetEnabled);
                attachment.OwnShortcuts(new MediaShortcutWindowAttachment(window, settings, action =>
                    playbackCoordinator!.ActiveOwner == "film" && action is MediaShortcutAction.TogglePlayback or
                        MediaShortcutAction.Previous or MediaShortcutAction.Next or
                        MediaShortcutAction.VolumeUp or MediaShortcutAction.VolumeDown
                        ? film.PlaybackSession.ExecuteMediaShortcutAsync(action)
                        : music.ExecuteMediaShortcutAsync(action)));
                film.RegisterTrustedWindow = attachment.RegisterTrustedWindow;
                music.Lyrics.RegisterTrustedWindow = attachment.RegisterTrustedWindow;
                novel.RegisterTrustedWindow = attachment.RegisterTrustedWindow;
                pendingMediaAttachment = null;
                AppInstallationLifetime.SetWakeHandler(() =>
                {
                    if (window.Dispatcher.HasThreadAccess) { shell.RestoreFromTray(); shell.Activate(); }
                    else _ = window.Dispatcher.EnqueueAsync(() => { shell.RestoreFromTray(); shell.Activate(); });
                });
                return attachment;
            },
            capabilities =>
            [
                searchPage = new SearchResultsPage(ownerDispatcher!, capabilities.OfType<MusicCapability>().Single(),
                    capabilities.OfType<FilmCapability>().Single(), capabilities.OfType<NovelCapability>().Single()),
                historyPage = new HistoryPage(capabilities.OfType<FilmCapability>().Single(),
                    capabilities.OfType<NovelCapability>().Single())
            ],
            stopPlayback: () =>
            {
                musicPlayback?.StopImmediateForProcessExit();
                return Task.WhenAll(
                    musicPlayback?.DisposeAsync().AsTask() ?? Task.CompletedTask,
                    filmPlayback?.StopForProcessExitAsync() ?? Task.CompletedTask);
            },
            debugOptions: debugOptions.Enabled ? debugOptions : null,
            createDataManagement: (appearance, closePreferences, mediaControls, cachePreferences, dataStorage, searchHistory, syncService, capabilities) =>
            {
                var music = capabilities.OfType<MusicCapability>().Single();
                var film = capabilities.OfType<FilmCapability>().Single();
                var novel = capabilities.OfType<NovelCapability>().Single();
                return new AppSettingsTransfer(
                    appearance,
                    closePreferences,
                    mediaControls,
                    cachePreferences,
                    music,
                    film,
                    panAccounts!,
                    novel,
                    dataStorage,
                    searchHistory,
                    syncService as SyncCoordinator);
            },
            createSyncService: (runtime, dataStorage, _, capabilities, _) =>
            {
                var music = capabilities.OfType<MusicCapability>().Single();
                var film = capabilities.OfType<FilmCapability>().Single();
                var novel = capabilities.OfType<NovelCapability>().Single();
                return new SyncCoordinator(runtime, dataStorage, music, film, panAccounts!, novel);
            });
    }

    private static async Task ObserveSourcesAsync(Task task)
    {
        try { await task; }
        catch (Exception error) { DebugLog.Warn(DebugCategories.Lifecycle, "sources", "startup.failed", error: error); }
    }
    [DllImport("user32.dll", EntryPoint = "MessageBoxW", CharSet = CharSet.Unicode)]
    private static extern int MessageBox(nint window, string text, string caption, uint flags);
}
