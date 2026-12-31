using MeowFilm.Core.Runtime;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Feedback;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Capabilities.Scripting;
using MeowFilm.Capabilities.Search;
using MeowFilm.Capabilities.Sync;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

/// <summary>Stable domain services borrow the application databases and runtime.</summary>
public sealed class MusicNativeApplication : IAsyncDisposable
{
    private readonly IStorageDatabase dataDatabase, cacheDatabase;
    private Task? preparation, release;
    public MusicSongService Songs { get; }
    public MusicCollectionService Collections { get; }
    public MusicQueueService Queue { get; }
    public MusicHistoryService History { get; }
    public MusicPreferencesService Preferences { get; }
    public MusicExclusionService Exclusions { get; }
    public MusicLocalLyricsService LocalLyrics { get; }
    public MusicAccountOwner Accounts { get; }
    public MusicScriptOwner Scripts { get; }
    public MusicFeedbackService Feedback { get; }
    public MusicLibrarySyncService LibrarySync { get; }
    internal MusicPlatformClient Platform { get; }
    internal MusicPlatformCatalog PlatformCatalog { get; }
    internal MusicNativeCatalogOwner Catalog { get; }
    internal MusicVipPageOwner VipPage { get; }
    internal MusicSearchCoordinator Search { get; }
    internal NativeMusicSearchDiscovery Discovery { get; }
    internal MusicSongMatcher SongMatcher { get; }
    internal MusicSourceCache SourceCache { get; }
    internal MusicLyricsCache LyricsCache { get; }
    internal MusicLyricApplication Lyrics { get; }
    internal event Action<string>? AccountSessionChanged;
    public MusicNativeApplication(IStorageDatabase dataStore, IStorageDatabase cacheStore, IRuntimeClient runtime)
    {
        dataDatabase = dataStore; cacheDatabase = cacheStore;
        Songs = new(dataStore); History = new(dataStore, Songs); Queue = new(dataStore, Songs, History);
        History.BindQueue(Queue.ReadQueueAsync); Collections = new(dataStore, Songs);
        Preferences = new(dataStore); Exclusions = new(dataStore, Songs); LocalLyrics = new(dataStore, Songs, Queue);
        Platform = new(runtime);
        (runtime as IRuntimeRecovery)?.RegisterRecoveryScope(Platform);
        Accounts = new(dataStore, cacheStore, new MusicAccountProtocol(Platform), Platform.RevokePlatformAsync);
        Platform.BindSessions(Accounts, Accounts.OnPlatformRequest);
        PlatformCatalog = new(Platform, Accounts);
        SourceCache = new(cacheStore); LyricsCache = new(cacheStore);
        Scripts = new(runtime, dataStore);
        SongMatcher = new(Songs, new(cacheStore), PlatformCatalog);
        Catalog = new(PlatformCatalog, Songs, Collections);
        VipPage = new(Accounts, Platform);
        Search = new(PlatformCatalog, Songs, Accounts, cacheStore);
        Discovery = new(Accounts, Platform, Songs);
        Lyrics = new(Preferences, LocalLyrics, LyricsCache, Platform, Scripts, Songs);
        LibrarySync = new(Collections, Songs, Exclusions, Accounts, Platform);
        Feedback = new(Preferences, Accounts, Platform, dataStore);
        Accounts.SessionChanged += AccountChanged;
        Accounts.SessionTransitioned += LibrarySync.EnqueueAccountTransition;
    }
    private void AccountChanged(string platform)
    {
        Feedback.AccountChanged(platform); LibrarySync.Invalidate(platform);
        Search.Invalidate(platform); Discovery.Invalidate(platform);
        AccountSessionChanged?.Invoke(platform);
    }
    public async Task InitializeAsync(CancellationToken token = default)
    {
        try { await Feedback.InitializeAsync(token); }
        catch (Exception error) { System.Diagnostics.Trace.TraceError("Music feedback outbox initialization failed: {0}", error); }
        await NativeSearchCache.Music.OpenAsync(cacheDatabase, token);
        await SongMatcher.InitializeAsync(token);
        await LibrarySync.StartAsync(token);
    }
    internal void ClearMemoryCaches() => Search.ClearMemoryCache();
    internal async Task ClearCachesAsync(CancellationToken token = default)
    {
        ClearMemoryCaches();
        await cacheDatabase.WriteAsync(db => db.Execute("DELETE FROM cached_music_search_queries"), token);
        await SourceCache.ClearAsync(null, token);
        await SongMatcher.ClearAsync(token);
        await Platform.ClearAsync(null, token);
    }
    internal async Task<object> GetCacheStatsAsync(CancellationToken token = default) => new
    {
        sourceCache = await SourceCache.GetStatsAsync(token), songMatches = await SongMatcher.GetStatsAsync(token),
        lyricFlights = Lyrics.GetCacheStats(), searchResultsCache = Search.GetCacheStats()
    };
    public Task PrepareShutdownAsync(CancellationToken token = default) =>
        (preparation ??= PrepareCoreAsync()).WaitAsync(token);
    private Task PrepareCoreAsync() => MusicErrors.ReleaseAllAsync(
        () => Task.WhenAll(LibrarySync.PrepareShutdownAsync(), Feedback.PrepareShutdownAsync(),
            Search.PrepareShutdownAsync(), Scripts.PrepareShutdownAsync(), VipPage.PrepareShutdownAsync()),
        SongMatcher.DrainAsync, Lyrics.DrainAsync, Platform.DrainAsync,
        () => Queue.FlushDurableStateAsync(), () => History.FlushDurableStateAsync(),
        () => Task.WhenAll(dataDatabase.DrainAsync(), cacheDatabase.DrainAsync()));
    public Task AbortAsync(CancellationToken token = default) => (release ??= ReleaseAsync()).WaitAsync(token);
    public ValueTask DisposeAsync() => new(AbortAsync());
    private Task ReleaseAsync()
    {
        Accounts.SessionChanged -= AccountChanged;
        Accounts.SessionTransitioned -= LibrarySync.EnqueueAccountTransition;
        return MusicErrors.ReleaseAllAsync(() => PrepareShutdownAsync(),
            () => Scripts.DisposeAsync().AsTask(), () => Lyrics.DisposeAsync().AsTask(),
            () => Catalog.DisposeAsync().AsTask(), () => Search.DisposeAsync().AsTask(),
            () => Discovery.DisposeAsync().AsTask(), () => Feedback.DisposeAsync().AsTask(),
            () => LibrarySync.DisposeAsync().AsTask(), () => VipPage.DisposeAsync().AsTask(),
            () => Accounts.DisposeAsync().AsTask(), () => LyricsCache.DisposeAsync().AsTask(),
            () => { SongMatcher.Dispose(); PlatformCatalog.Dispose(); return Task.CompletedTask; },
            () => Platform.DisposeAsync().AsTask());
    }
}
