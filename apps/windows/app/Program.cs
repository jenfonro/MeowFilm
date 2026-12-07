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
        if (!AppInstallationLifetime.TryEnter())
        {
            MessageBox(0, $"正在安装或卸载 {AppIdentity.Name}，请完成后重试。", AppIdentity.Name, 0x40);
            return;
        }
        var effectivePaths = AppDataPaths.Resolve(debugOptions);
        NativeAudioPlayback? musicPlayback = null;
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
        AppLauncher.Run(new(AppIdentity.RuntimeId, AppIdentity.ScriptModules),
            (runtime, dataStorage, cacheStorage, artworkDiskStore, artwork, capabilities, dispatcher) =>
            {
                ownerDispatcher = dispatcher;
                panAccounts = new PanAccounts(runtime, dataStorage, dispatcher);
                playbackCoordinator = new(
                    stopMusic: () => musicPlayback?.StopAsync() ?? Task.CompletedTask,
                    stopFilm: () => filmCapability?.PreemptPlaybackAsync() ?? filmPlayback?.StopAsync() ?? Task.CompletedTask,
                    hasOutput: owner => owner == "film"
                        ? filmPlayback?.HasOutput == true
                        : musicPlayback is { HasMedia: true } or { IsPlaying: true });
                musicPlayback = new NativeAudioPlayback(acquireOutput: playbackCoordinator.AcquireMusicAsync);
                filmPlayback = new FilmPlayback(acquireOutput: playbackCoordinator.AcquireFilmAsync);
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
                capabilities.Add(new MusicCapability(runtime, dataStorage, cacheStorage, musicPlayback, artwork,
                    Path.Combine(cacheRoot, "music-audio"), dispatcher));
                pendingRules = new FilmRuleService(runtime, dataStorage);
                pendingSources = new FilmSourceService(runtime, dataStorage);
                pendingMetadata = new FilmMetadataService(runtime, dataStorage, dispatcher);
                var capture = runtime as IRuntimeConnectionSource ?? throw new InvalidOperationException("RUNTIME_CAPTURE_UNAVAILABLE");
                filmCapability = new FilmCapability(pendingRules, pendingSources, runtime, dataStorage, filmPlayback,
                    capture.CaptureConnectionAsync, pendingMetadata, panAccounts, dispatcher);
                capabilities.Add(filmCapability);
                // The completed module owns these services. On a constructor
                // failure the App resource callback still owns the partial pair.
                pendingRules = null;
                pendingSources = null;
                pendingMetadata = null;
                var novelCapability = new NovelCapability(runtime, dataStorage, effectivePaths.Temp);
                artwork.RegisterTrustedPrefix("/novel-cover/", async (address, token) =>
                {
                    try
                    {
                        return await novelCapability.Sources.LoadCoverBytesAsync(address, token).ConfigureAwait(false)
                            ?? throw new ArtworkException("ARTWORK_EMPTY");
                    }
                    catch (BridgeException error)
                    {
                        throw new ArtworkException(error.Code switch
                        {
                            "INVALID_REQUEST" => "ARTWORK_ADDRESS",
                            "RESOURCE_LIMIT" => "ARTWORK_LIMIT",
                            "INVALID_RESPONSE" or "UPSTREAM_FORMAT" => "ARTWORK_FORMAT",
                            "CLOSED" => "ARTWORK_CLOSED",
                            "TIMEOUT" => "ARTWORK_TIMEOUT",
                            "PERMISSION_DENIED" => "ARTWORK_DENIED",
                            _ => "ARTWORK_NETWORK"
                        });
                    }
                });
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
                    await film.ReceiveSearchPlaybackAsync(item, token);
                    // The page lease is admission only; leaving retires that lease itself.
                    await shell.NavigateFromPageAsync(page, film.Id, "film-playback");
                };
                page.NovelNavigationToken = () => shell.GetPageNavigationToken(page, novel.Id, NovelCapability.BookRoute);
                page.NavigateToNovelAsync = async (item, token) =>
                {
                    token.ThrowIfCancellationRequested();
                    await novel.ReceiveBookAsync(item, token);
                    await shell.NavigateFromPageAsync(page, novel.Id, NovelCapability.BookRoute);
                };
                history.FilmNavigationToken = () => shell.GetPageNavigationToken(history, film.Id, "film-playback");
                history.NavigateToPlaybackAsync = async (item, token) =>
                {
                    token.ThrowIfCancellationRequested();
                    await film.ReceiveSearchPlaybackAsync(item, token);
                    await shell.NavigateFromPageAsync(history, film.Id, "film-playback");
                };
                history.NovelNavigationToken = () => shell.GetPageNavigationToken(history, novel.Id, NovelCapability.BookRoute);
                history.NavigateToNovelAsync = async (entry, token) =>
                {
                    token.ThrowIfCancellationRequested();
                    novel.ReceiveLibraryEntry(entry);
                    await shell.NavigateFromPageAsync(history, novel.Id, NovelCapability.BookRoute);
                };
                // Platform callbacks are composed before this attachment. Host
                // restoration is App-owned and independent of the selected page.
                _ = film.StartSourcesAsync();
                _ = novel.StartSourcesAsync();
                var settings = shell.MediaControls ?? throw new InvalidOperationException("MEDIA_CONTROLS_MISSING");
                var attachment = pendingMediaAttachment = new AppMediaWindowAttachment(window, settings);
                music.Lyrics.AttachDesktopLyricsOwner(window, shell.RestoreFromTray);
                var systemMedia = new AppSystemMediaAttachment(window, musicPlayback!, filmPlayback!, film,
                    playbackCoordinator!,
                    [new("music", _ => music.Playback.StepAsync(true), _ => music.Playback.StepAsync(false),
                        Play: _ => music.Playback.ResumePlaybackAsync()),
                     new("film", _ => film.StepAsync(true), _ => film.StepAsync(false), Kind: SystemPlaybackKind.Video,
                        Play: _ => film.ResumePlaybackAsync())],
                    enabled: settings.IsAvailable && settings.Preferences.SystemMediaEnabled,
                    dispatcher: window.Dispatcher);
                attachment.OwnSystemMedia(systemMedia, systemMedia.SetEnabled);
                attachment.OwnShortcuts(new MediaShortcutWindowAttachment(window, settings, action =>
                    playbackCoordinator!.ActiveOwner == "film" && action is MediaShortcutAction.TogglePlayback or
                        MediaShortcutAction.Previous or MediaShortcutAction.Next or
                        MediaShortcutAction.VolumeUp or MediaShortcutAction.VolumeDown
                        ? film.ExecuteMediaShortcutAsync(action)
                        : music.ExecuteMediaShortcutAsync(action)));
                pendingMediaAttachment = null;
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
                return filmPlayback?.StopForProcessExitAsync() ?? Task.CompletedTask;
            },
            debugOptions: debugOptions.Enabled ? debugOptions : null,
            createDataManagement: (database, appearance, closePreferences, mediaControls, cachePreferences, capabilities) =>
            {
                var music = capabilities.OfType<MusicCapability>().Single();
                var film = capabilities.OfType<FilmCapability>().Single();
                var novel = capabilities.OfType<NovelCapability>().Single();
                return new AppSettingsTransfer(
                    database,
                    appearance,
                    closePreferences,
                    mediaControls,
                    cachePreferences,
                    music,
                    film,
                    panAccounts!,
                    novel);
            });
    }
    [DllImport("user32.dll", EntryPoint = "MessageBoxW", CharSet = CharSet.Unicode)]
    private static extern int MessageBox(nint window, string text, string caption, uint flags);
}
