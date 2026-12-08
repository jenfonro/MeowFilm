using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Threading;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using MeowFilm.Capabilities.Film.Rules;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Desktop;
using MeowFilm.Media;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

public sealed partial class FilmCapability : IDesktopModule, IDesktopNavigationSource, IDesktopNavigationRetention, IDesktopGeneralSettingsSource,
    IDebugModuleAdapterSource, IRuntimeRecoveryScope, ICatalogBrowseController
{
    internal const string HomeRoute = "film-home";
    internal const string DataRoute = "film-data";
    internal const string PlaybackRoute = "film-playback";
    internal const int DataPageSize = 24;

    private readonly DoubanFilmHomeSource source;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Dictionary<FilmHomeSection, CancellationTokenSource> requests = [];
    private readonly HashSet<Task> operations = [];
    private readonly Dictionary<string, FilmPlaybackPage> playbackPages = new(StringComparer.Ordinal);
    private IReadOnlySet<string> retainedNavigationLocations = new HashSet<string>(StringComparer.Ordinal);
    private readonly FilmView view;
    private readonly FilmSettingsView settings;
    private readonly FilmDebugAdapter debugAdapter;
    private readonly FilmRuleService rules;
    private readonly FilmSourceService sources;
    private readonly FilmSearchService search;
    private readonly FilmMetadataService metadata;
    private readonly FilmPlaybackSession filmPlayback;
    private readonly FilmPlayback nativeFilmPlayback;
    private readonly FilmLibrary library;
    private readonly FilmPlaybackSettings business;
    private readonly IStorageDatabase storage;
    private readonly OwnerDispatcher dispatcher;
    private Task? favoriteRefresh;
    private bool favoriteDirty;
    private string favoriteTargetId = "";
    private Task? sourceStartup;
    private Task? preparation;
    private Task? abortion;
    private Task? restoringPresentation;
    private CancellationTokenSource? dataRequest;
    private FilmDataSection? dataRequestSection;
    private FilmSectionDefinition? dataRequestDefinition;
    private string route = HomeRoute;
    private bool stopping;
    private bool disposed;
    private int persistedVolumePct = 100;

    public FilmCapability(FilmRuleService rules, FilmSourceService sources, IRuntimeClient runtime,
        IStorageDatabase storage, FilmPlayback playback,
        Func<CancellationToken, Task<RuntimeConnection>> capture, FilmMetadataService metadata,
        PanAccounts panAccounts, OwnerDispatcher dispatcher)
    {
        ArgumentNullException.ThrowIfNull(rules);
        ArgumentNullException.ThrowIfNull(sources);
        ArgumentNullException.ThrowIfNull(runtime);
        ArgumentNullException.ThrowIfNull(storage);
        ArgumentNullException.ThrowIfNull(playback);
        ArgumentNullException.ThrowIfNull(capture);
        ArgumentNullException.ThrowIfNull(metadata);

        this.dispatcher = dispatcher;
        source = new DoubanFilmHomeSource(runtime);
        this.rules = rules;
        this.sources = sources;
        this.metadata = metadata;
        this.storage = storage;
        search = new FilmSearchService(capture, dispatcher);
        nativeFilmPlayback = playback;
        nativeFilmPlayback.StateChanged += OnNativeVolumeCheck;
        filmPlayback = new FilmPlaybackSession(playback,
            (reconnect, token) => ConnectPlaybackRuntimeAsync(sources, capture, reconnect, token), dispatcher);
        library = new FilmLibrary(storage);
        business = new FilmPlaybackSettings(runtime, storage);

        CacheSettingsView = new FilmMetadataCacheSettingsView(metadata);
        metadata.Saved += MetadataSaved;
        filmPlayback.OperationFailed += PlaybackFailed;
        filmPlayback.MediaStateChanged += PlaybackMediaChanged;
        library.Changed += FavoritesChanged;
        (runtime as IRuntimeRecovery)?.RegisterRecoveryScope(this);

        Sections = FilmSectionDefinition.Home.Select(definition => new FilmHomeSection(definition)).ToArray();
        DataSections = FilmSectionDefinition.Home.Select(definition => new FilmDataSection(definition)).ToArray();
        ActiveData = DataSections[0];
        Navigation =
        [
            new(HomeRoute, "影视", "\uE8B2") { IconData = "M5,5 L19,5 Q21,5 21,7 L21,18 Q21,20 19,20 L5,20 Q3,20 3,18 L3,7 Q3,5 5,5 M3,10 L21,10 M7,5 L10,10 M14,5 L17,10" },
            new(DataRoute, "影片数据", "\uE8B2", ShowInSidebar: false),
            new(PlaybackRoute, "播放页", "\uE8B2", ShowInSidebar: false)
        ];
        view = new(this);
        settings = new FilmSettingsView(rules, sources, panAccounts, business, () => Playback?.TargetId, metadata);
        debugAdapter = new(this);
    }

    public string Id => "film";
    public string Title => "影视";
    public string Version => "0.1.0";
    public IDebugModuleAdapter DebugAdapter => debugAdapter;
    internal FilmSettingsView DebugSettings => settings;
    internal FilmSourceService DebugSources => sources;
    internal FilmMetadataService DebugMetadata => metadata;
    internal IStorageDatabase DebugStorage => storage;
    internal FilmView DebugView => view;
    internal string DebugRoute => route;
    internal FilmPlaybackSession DebugFilmPlayback => filmPlayback;
    internal FilmPlayback DebugNativeFilmPlayback => nativeFilmPlayback;
    internal FilmLibrary FavoritesLibrary => library;
    internal event EventHandler? HistoryInvalidated;
    public ObservableCollection<NavigationItem> Navigation { get; }
    public FrameworkElement View => view;
    public FrameworkElement SettingsView => settings;
    public FrameworkElement? CacheSettingsView { get; }
    public FrameworkElement? PlayerView => null;
    public IReadOnlyList<FilmHomeSection> Sections { get; }
    public IReadOnlyList<FilmDataSection> DataSections { get; }
    public FilmDataSection ActiveData { get; private set; }
    public FilmPlaybackPage? Playback { get; private set; }
    public FilmSearchService Search => search;
    private void MetadataSaved(object? sender, EventArgs e) => search.InvalidateMetadata();
    public bool HasPlayback => Playback is not null;
    public FilmPlaybackMediaState PlaybackMedia => new(filmPlayback.MediaIdentity, filmPlayback.MediaTitle,
        filmPlayback.HasOutput, filmPlayback.IsPlaying,
        filmPlayback.Position, filmPlayback.Duration);
    public bool IsHome => route == HomeRoute;
    public bool IsData => route == DataRoute;
    public bool IsBrowse => route is HomeRoute or DataRoute;
    public bool IsPlayback => route == PlaybackRoute;
    System.Collections.IEnumerable ICatalogBrowseController.BrowseSections => Sections;
    bool ICatalogBrowseController.HasSections => true;
    bool ICatalogBrowseController.ShowHomeLoading => false;
    bool ICatalogBrowseController.ShowHomeStatus => false;
    string ICatalogBrowseController.HomeStatusText => "";
    bool ICatalogBrowseController.CanRetryHome => false;
    bool ICatalogBrowseController.CanImportHome => false;
    public CatalogDataSection BrowseActiveData => ActiveData;
    string ICatalogBrowseController.DataRefreshAutomationName => "刷新影片数据";
    string ICatalogBrowseController.DataListAutomationName => "影片列表";
    string ICatalogBrowseController.DataRetryAutomationName => "重试加载影片数据";
    string ICatalogBrowseController.DataMoreAutomationName => "加载更多影片";
    public string Heading => route switch
    {
        HomeRoute => "影视",
        DataRoute => "影片数据",
        PlaybackRoute => "播放页",
        _ => ""
    };

    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler<DesktopNavigationRequestEventArgs>? NavigationRequested;
    public event EventHandler<string>? OperationFailed;
    internal event EventHandler? RuntimeRestored;

    public async Task InitializeAsync(CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (stopping) return;
        ObjectDisposedException.ThrowIf(disposed, this);
        if (await business.TryReadPlaybackVolumeAsync(cancellationToken) is { } volume)
        {
            persistedVolumePct = Math.Clamp((int)Math.Round(volume * 100, MidpointRounding.AwayFromZero), 0, 100);
            nativeFilmPlayback.Volume = persistedVolumePct;
        }
    }

    /// <summary>Called by App composition, never by view visibility. Failures stay
    /// observable on the source service; rule settings use the same Node owner.</summary>
    public Task StartSourcesAsync()
    {
        if (stopping || disposed) return Task.CompletedTask;
        return sourceStartup ??= StartCoreAsync();

        async Task StartCoreAsync()
        {
            try { await sources.StartAsync(lifetime.Token); }
            catch (OperationCanceledException) { }
            catch (Exception) { /* Source owner publishes its fixed RuntimeError. */ }
        }
    }

    public Task SearchAsync(string query, CancellationToken cancellationToken)
    {
        Search.Start(query, cancellationToken);
        return Task.CompletedTask;
    }

    public string OperationErrorText(Exception error) =>
        error is ArgumentException ? "无法打开影片页面" : "影片内容加载失败";

    private async Task DrainOperationsAsync()
    {
        while (operations.Count > 0)
            await Task.WhenAll(operations.ToArray());
    }

    public Task PrepareShutdownAsync()
    {
        if (preparation is not null) return preparation;
        stopping = true;
        RetireRequests();
        return preparation = PrepareCoreAsync();
    }

    private async Task ClosePlayerWindowAsync()
    {
        if (dispatcher.IsClosing) return;
        try
        {
            if (dispatcher.HasThreadAccess) view.PlaybackViewControl.ClosePlayerWindow();
            else await dispatcher.EnqueueAsync(() => view.PlaybackViewControl.ClosePlayerWindow());
        }
        catch (OperationCanceledException) when (dispatcher.IsClosing) { }
        catch (InvalidOperationException error) when (error.Message == "OWNER_QUEUE_CLOSED") { }
    }

    private async Task PrepareCoreAsync()
    {
        await ClosePlayerWindowAsync();
        await Task.WhenAll(
            search.PrepareShutdownAsync(),
            metadata.PrepareShutdownAsync(),
            rules.PrepareShutdownAsync(),
            sources.PrepareShutdownAsync(),
            filmPlayback.CloseSessionAsync(),
            settings.PreparePlaybackSettingsShutdownAsync(),
            DrainOperationsAsync());
        if (sourceStartup is not null) await sourceStartup;
    }

    public Task AbortAsync()
    {
        if (abortion is { IsFaulted: false, IsCanceled: false }) return abortion;
        return abortion = AbortCoreAsync();
    }

    private async Task AbortCoreAsync()
    {
        stopping = true;
        lifetime.Cancel();
        RetireRequests();
        await ClosePlayerWindowAsync();
        await DrainOperationsAsync();
        await ReleaseSettingsAsync();
        Release();
    }

    public ValueTask DisposeAsync() => new(AbortAsync());

    private async Task ReleaseSettingsAsync()
    {
        // Settings writes retain their receipt, but cannot notify a released search.
        metadata.Saved -= MetadataSaved;
        await settings.PreparePlaybackSettingsShutdownAsync();
        await Task.WhenAll(search.DisposeAsync().AsTask(),
            metadata.DisposeAsync().AsTask(),
            rules.DisposeAsync().AsTask(),
            sources.DisposeAsync().AsTask(),
            filmPlayback.DisposeAsync().AsTask(),
            library.DisposeAsync().AsTask());
        if (sourceStartup is not null) await sourceStartup;
    }

    private void Release()
    {
        if (disposed) return;
        foreach (var page in playbackPages.Values) page.Release();
        playbackPages.Clear();
        filmPlayback.OperationFailed -= PlaybackFailed;
        filmPlayback.MediaStateChanged -= PlaybackMediaChanged;
        library.Changed -= FavoritesChanged;
        nativeFilmPlayback.StateChanged -= OnNativeVolumeCheck;
        disposed = true;
        lifetime.Dispose();
    }

    private void Changed([CallerMemberName] string? property = null) =>
        PropertyChanged?.Invoke(this, new(property));

    public FilmMetadataService Metadata => metadata;
    public FilmRuleService Rules => rules;
    public FilmSourceService Sources => sources;

    private void OnNativeVolumeCheck(object? sender, EventArgs args)
    {
        if (!dispatcher.HasThreadAccess)
        {
            dispatcher.Queue.TryEnqueue(() => OnNativeVolumeCheck(sender, args));
            return;
        }
        int pct = nativeFilmPlayback.Volume;
        if (pct == persistedVolumePct || stopping || disposed) return;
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
                if (!stopping && !disposed) OperationFailed?.Invoke(this, error.Message);
            }
            finally { operations.Remove(completion.Task); completion.TrySetResult(); }
        }
    }
    public async Task<double> ExportPlaybackVolumeTransferAsync(CancellationToken ct = default) => await business.TryReadPlaybackVolumeAsync(ct) ?? Math.Clamp(nativeFilmPlayback.Volume / 100.0, 0, 1);
    public async Task ImportPlaybackVolumeTransferAsync(double volume, CancellationToken ct = default)
    {
        double clamped = Math.Clamp(volume, 0, 1);
        int pct = Math.Clamp((int)Math.Round(clamped * 100, MidpointRounding.AwayFromZero), 0, 100);
        persistedVolumePct = pct;
        await business.SavePlaybackVolumeAsync(clamped, ct);
        nativeFilmPlayback.Volume = pct;
    }
    public async Task<JsonObject> ExportTransferJsonAsync(CancellationToken ct = default)
    {
        var (cat, videoSources) = await sources.ExportTransferJsonAsync(ct);
        return new JsonObject { ["tmdb"] = await metadata.ExportTmdbTransferJsonAsync(ct), ["douban"] = await metadata.ExportDoubanTransferJsonAsync(ct), ["preferences"] = await business.ExportPreferencesTransferJsonAsync(ct), ["rules"] = await rules.ExportTransferJsonAsync(ct), ["cat"] = cat, ["videoSources"] = videoSources };
    }
    public async Task ImportTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        if (TryGetObject(block, "tmdb", out var tmdb)) await metadata.ImportTmdbTransferJsonAsync(tmdb, ct);
        if (TryGetObject(block, "douban", out var douban)) await metadata.ImportDoubanTransferJsonAsync(douban, ct);
        if (TryGetObject(block, "preferences", out var prefs)) await business.ImportPreferencesTransferJsonAsync(prefs, ct);
        if (TryGetObject(block, "rules", out var ruleBlock)) await rules.ImportTransferJsonAsync(ruleBlock, ct);
        if (TryGetObject(block, "cat", out var cat)) await sources.ImportCatTransferJsonAsync(cat, ct);
        if (TryGetObject(block, "videoSources", out var videos)) await sources.ImportVideoSourcesTransferJsonAsync(videos, ct);
        await RefreshSettingsAfterImportAsync();
    }

    public Task RefreshSettingsAfterImportAsync() => settings.RefreshAfterExternalImportAsync();
}
