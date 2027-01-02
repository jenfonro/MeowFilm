using Microsoft.UI.Dispatching;
using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Threading;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using MeowFilm.Capabilities.Film.Rules;
using MeowFilm.Capabilities.Film.PlaybackCache;
using MeowFilm.Core.Debug;
using MeowFilm.Core;
using MeowFilm.Core.Runtime;
using MeowFilm.Desktop;
using MeowFilm.Media;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

public sealed class FilmCapability : IDesktopModule, IDesktopNavigationSource, IDesktopNavigationRetention, IDesktopGeneralSettingsSource,
    IDesktopSidebarSource, IDesktopStartupParticipant,
    IDebugModuleAdapterSource, IRuntimeRecoveryScope
{
    internal const string HomeRoute = "film-home";
    internal const string DataRoute = "film-data";
    internal const string PlaybackRoute = "film-playback";

    private readonly CancellationTokenSource lifetime = new();
    private readonly HashSet<Task> operations = [];
    private readonly FilmView view;
    private readonly FilmSettingsView settings;
    private readonly FilmDebugAdapter debugAdapter;
    private readonly FilmRuleService rules;
    private readonly FilmPersonalDataTransfer personalDataTransfer;
    private readonly FilmSourceService sources;
    private readonly FilmSearchService search;
    private readonly FilmMetadataService metadata;
    private readonly FilmPlaybackSession filmPlayback;
    private readonly FilmLibrary library;
    private readonly FilmPlaybackSettings business;
    private readonly PanAccounts panAccounts;
    private readonly IStorageDatabase storage;
    private readonly FilmVideoDiskCache videoCache;
    private readonly OwnerDispatcher dispatcher;
    private Task? sourceStartup;
    private Task? preparation;
    private Task? abortion;
    private Task? playbackShutdown;
    private Task? restoringPresentation;
    private string route = HomeRoute;
    private Action<DesktopWindow>? registerTrustedWindow;
    private bool stopping;
    private bool disposed;

    public FilmCapability(FilmRuleService rules, FilmSourceService sources, IRuntimeClient runtime,
        IStorageDatabase storage, FilmPlayback playback,
        Func<CancellationToken, Task<RuntimeConnection>> capture, FilmMetadataService metadata,
        PanAccounts panAccounts, OwnerDispatcher dispatcher, string videoCacheRoot,
        IStorageDatabase cacheStorage, int filmVideoCacheLimitMb)
    {
        ArgumentNullException.ThrowIfNull(rules);
        ArgumentNullException.ThrowIfNull(sources);
        ArgumentNullException.ThrowIfNull(runtime);
        ArgumentNullException.ThrowIfNull(storage);
        ArgumentNullException.ThrowIfNull(playback);
        ArgumentNullException.ThrowIfNull(capture);
        ArgumentNullException.ThrowIfNull(metadata);
        ArgumentNullException.ThrowIfNull(videoCacheRoot);
        ArgumentNullException.ThrowIfNull(cacheStorage);

        this.dispatcher = dispatcher;
        personalDataTransfer = new FilmPersonalDataTransfer(storage, runtime);
        this.rules = rules;
        this.sources = sources;
        this.metadata = metadata;
        this.panAccounts = panAccounts;
        this.storage = storage;
        videoCache = new FilmVideoDiskCache(videoCacheRoot, new FilmVideoCacheStore(cacheStorage), filmVideoCacheLimitMb * 1024L * 1024L);
        search = new FilmSearchService(capture, dispatcher);
        library = new FilmLibrary(storage, runtime);
        business = new FilmPlaybackSettings(runtime, storage);
        filmPlayback = new FilmPlaybackSession(playback, sources, capture, dispatcher, library, business, videoCache);
        filmPlayback.VerifyPan = panAccounts.VerifyOnUse;
        Catalog = new FilmCatalogController(sources, runtime, OpenPlaybackAsync, () => RequestNavigationAsync(DataRoute));
        Catalog.OperationFailed += CatalogFailed;
        Catalog.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName is nameof(FilmCatalogController.SelectedSourceKey) or null or "") Changed(nameof(Heading));
        };
        sources.Changed += (_, _) =>
        {
            if (dispatcher.HasThreadAccess) Changed(nameof(Heading));
            else _ = dispatcher.EnqueueAsync(() => { if (!stopping && !disposed) Changed(nameof(Heading)); });
        };
        CacheSettingsView = new FilmMetadataCacheSettingsView(metadata);
        metadata.Saved += MetadataSaved;
        filmPlayback.OperationFailed += PlaybackFailed;
        (runtime as IRuntimeRecovery)?.RegisterRecoveryScope(this);

        Navigation =
        [
            new(HomeRoute, "影视", "\uE8B2") { IconData = "M5,5 L19,5 Q21,5 21,7 L21,18 Q21,20 19,20 L5,20 Q3,20 3,18 L3,7 Q3,5 5,5 M3,10 L21,10 M7,5 L10,10 M14,5 L17,10" },
            new(DataRoute, "影片数据", "\uE8B2", ShowInSidebar: false),
            new(PlaybackRoute, "播放页", "\uE8B2", ShowInSidebar: false)
        ];
        view = new(this);
        settings = new FilmSettingsView(rules, sources, panAccounts, business, () => filmPlayback.Playback?.TargetId, metadata);
        debugAdapter = new(this);
    }

    public string Id => "film";
    public string Title => "影视";
    public string Version => "0.1.0";
    internal FilmPlaybackSettings PlaybackSettings => business;
    public IDebugModuleAdapter DebugAdapter => debugAdapter;
    internal FilmSettingsView DebugSettings => settings;
    internal IStorageDatabase DebugStorage => storage;
    internal FilmView DebugView => view;
    internal string DebugRoute => route;
    public ObservableCollection<NavigationItem> Navigation { get; }
    public FrameworkElement View => view;
    public FrameworkElement SidebarView => view.SidebarView;
    public FrameworkElement SettingsView => settings;
    public FrameworkElement? CacheSettingsView { get; }
    public FrameworkElement? PlayerView => null;
    public FilmPlaybackSession PlaybackSession => filmPlayback;
    public Task UpdateVideoCacheLimitAsync(int megabytes) => videoCache.UpdateLimitAsync(megabytes * 1024L * 1024L);
    public Task ClearVideoCacheAsync(CancellationToken token = default) => videoCache.ClearAsync(token);
    public Action<DesktopWindow>? RegisterTrustedWindow
    {
        get => registerTrustedWindow;
        set { registerTrustedWindow = value; view.PlaybackViewControl.SetTrustedWindowRegistrar(value); }
    }
    public Func<Task>? OnEnterPlaybackAsync { get; set; }
    internal Task<FilmCatConfigLauncher.OpenResult> OpenCatConfigAsync(string installationId) =>
        FilmCatConfigLauncher.OpenAsync(sources, installationId);

    public FilmCatalogController Catalog { get; }
    public FilmLibrary Library => library;
    public FilmSearchService Search => search;
    private void MetadataSaved(object? sender, EventArgs e) => search.InvalidateMetadata();
    public bool IsHome => route == HomeRoute;
    public bool IsData => route == DataRoute;
    public bool IsBrowse => route is HomeRoute or DataRoute;
    public bool IsPlayback => route == PlaybackRoute;
    public string Heading => route switch
    {
        HomeRoute => sources.Videos.FirstOrDefault(video => video.Key == Catalog.SelectedSourceKey)?.Name ?? "影视",
        DataRoute => "影片数据",
        PlaybackRoute => "播放页",
        _ => ""
    };

    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler<DesktopNavigationRequestEventArgs>? NavigationRequested;
    public event EventHandler? SettingsRequested;
    internal void RequestSettings() => SettingsRequested?.Invoke(this, EventArgs.Empty);
    internal void RequestHome() => _ = RequestNavigationAsync(HomeRoute);
    public string Route => route;

    public Task<JsonObject> ExportPersonalDataTransferJsonAsync(CancellationToken ct = default) => personalDataTransfer.ExportAsync(ct);

    public Task<SettingsTransferReceipt> ImportPersonalDataTransferJsonAsync(JsonElement block, CancellationToken ct = default) => personalDataTransfer.ImportAsync(block, ct);

    public Task RefreshPersonalDataAfterImportAsync(CancellationToken ct = default)
    {
        library.NotifyFavoritesReloaded();
        library.InvalidateHistory();
        return Task.CompletedTask;
    }

    public async Task PrepareStartupAsync(CancellationToken cancellationToken = default)
    {
        await Task.WhenAll(rules.InitializeAsync(cancellationToken), metadata.PreloadAsync(cancellationToken), sources.InitializeAsync(cancellationToken), business.Player.LoadAsync(cancellationToken), business.PreloadPreferencesAsync(cancellationToken), panAccounts.PreloadLocalAsync(cancellationToken));
        await sources.PreloadPanInterceptionAsync(cancellationToken);
        settings.HydratePreloaded();
        Catalog.RefreshSources();
        view.SidebarView.Present();
    }
    public event EventHandler<string>? OperationFailed;
    internal event EventHandler? RuntimeRestored;

    public Task InitializeAsync(CancellationToken cancellationToken) => filmPlayback.InitializeAsync(cancellationToken);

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

    public string OperationErrorText(Exception error) => error switch
    {
        ArgumentException => "无法打开影片页面",
        StorageException { Error: StorageError.Unavailable } => "影片数据库不可用",
        _ => "影片内容加载失败"
    };

    private async Task DrainOperationsAsync()
    {
        while (operations.Count > 0)
            await Task.WhenAll(operations.ToArray());
    }

    public Task PrepareShutdownAsync()
    {
        if (preparation is not null) return preparation;
        stopping = true;
        Catalog.Suspend();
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
            ShutdownPlaybackAsync(),
            settings.PreparePlaybackSettingsShutdownAsync(),
            DrainOperationsAsync(), Catalog.DrainAsync());
        if (sourceStartup is not null) await sourceStartup;
    }

    private Task ShutdownPlaybackAsync() => playbackShutdown ??= ShutdownPlaybackCoreAsync();

    private async Task ShutdownPlaybackCoreAsync()
    {
        try { await filmPlayback.DisposeAsync(); }
        finally { await videoCache.DisposeAsync(); }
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
        Catalog.Suspend();
        try
        {
            await ClosePlayerWindowAsync();
            await Task.WhenAll(DrainOperationsAsync(), Catalog.DrainAsync());
            await ReleaseSettingsAsync();
        }
        finally { await ShutdownPlaybackAsync(); }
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
            ShutdownPlaybackAsync(),
            library.DisposeAsync().AsTask());
        if (sourceStartup is not null) await sourceStartup;
    }

    private void Release()
    {
        if (disposed) return;
        filmPlayback.OperationFailed -= PlaybackFailed;
        Catalog.OperationFailed -= CatalogFailed;
        disposed = true;
        lifetime.Dispose();
    }

    private void Changed([CallerMemberName] string? property = null) =>
        PropertyChanged?.Invoke(this, new(property));

    public FilmMetadataService Metadata => metadata;
    public FilmRuleService Rules => rules;
    public FilmSourceService Sources => sources;


    public static bool IsSupportedDefaultRate(double rate) => FilmDanmakuSettingsStore.Rates.Contains(rate);
    public double DefaultRate => business.Player.DefaultRate;
    public Task SaveDefaultRateAsync(double rate) => business.Player.SaveDefaultAsync(rate);
    public Task<double> ExportPlaybackVolumeTransferAsync(CancellationToken ct = default) => filmPlayback.ExportPlaybackVolumeTransferAsync(ct);
    public Task ImportPlaybackVolumeTransferAsync(double volume, CancellationToken ct = default) => filmPlayback.ImportPlaybackVolumeTransferAsync(volume, ct);
    public async Task<JsonObject> ExportTransferJsonAsync(CancellationToken ct = default)
    {
        var (cat, videoSources) = await sources.ExportTransferJsonAsync(ct);
        return new JsonObject { ["tmdb"] = await metadata.ExportTmdbTransferJsonAsync(ct), ["douban"] = await metadata.ExportDoubanTransferJsonAsync(ct), ["danmaku"] = JsonSerializer.SerializeToNode(business.Player.Current, FilmJson.Options), ["preferences"] = await business.ExportPreferencesTransferJsonAsync(ct), ["rules"] = await rules.ExportTransferJsonAsync(ct), ["cat"] = cat, ["videoSources"] = videoSources };
    }
    public async Task<SettingsTransferReceipt> ImportTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        var receipt = new SettingsTransferReceipt();
        if (TryGetObject(block, "tmdb", out var tmdb)) receipt.Add(await metadata.ImportTmdbTransferJsonAsync(tmdb, ct));
        if (TryGetObject(block, "douban", out var douban)) receipt.Add(await metadata.ImportDoubanTransferJsonAsync(douban, ct));
        if (TryGetObject(block, "danmaku", out var danmaku)) receipt.Add(await business.Player.ImportAsync(danmaku));
        if (TryGetObject(block, "preferences", out var prefs)) receipt.Add(await business.ImportPreferencesTransferJsonAsync(prefs, ct));
        if (TryGetObject(block, "rules", out var ruleBlock)) receipt.Groups.AddRange((await rules.ImportTransferJsonAsync(ruleBlock, ct)).Groups);
        if (TryGetObject(block, "cat", out var cat)) receipt.Groups.AddRange((await sources.ImportCatTransferJsonAsync(cat, ct)).Groups);
        if (TryGetObject(block, "videoSources", out var videos)) receipt.Groups.AddRange((await sources.ImportVideoSourcesTransferJsonAsync(videos, ct)).Groups);
        foreach (string key in new[] { "tmdb", "douban", "danmaku", "preferences", "rules", "cat", "videoSources" })
            if (block.TryGetProperty(key, out var raw) && raw.ValueKind is not (JsonValueKind.Object or JsonValueKind.Null))
                receipt.Add(new SettingsTransferGroupResult("film", key).AddUnadopted("invalid_section"));
        if (receipt.Groups.Any(group => group.Touched)) await RefreshSettingsAfterImportAsync();
        return receipt;
    }

    public Task RefreshSettingsAfterImportAsync()
    {
        return settings.RefreshAfterExternalImportAsync();
    }

    public void SetServerStandardUser(bool isStandardUser)
    {
        if (dispatcher.IsClosing || disposed) return;
        if (dispatcher.HasThreadAccess) settings.SetServerStandardUser(isStandardUser);
        else _ = dispatcher.EnqueueAsync(() => { if (!disposed) settings.SetServerStandardUser(isStandardUser); });
    }

    public async Task ReconcileCatSourcesAfterSyncAsync(CancellationToken token = default)
    {
        await sources.SynchronizeStateAsync(token).ConfigureAwait(false);
        await RefreshSettingsAfterImportAsync().ConfigureAwait(false);
    }
    public Task NavigateAsync(string route, CancellationToken cancellationToken) =>
        NavigateCoreAsync(route, cancellationToken, restoreOnly: false);

    private async Task NavigateCoreAsync(string route, CancellationToken cancellationToken, bool restoreOnly)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (stopping) return;
        ObjectDisposedException.ThrowIf(disposed, this);
        if (route is not (HomeRoute or DataRoute or PlaybackRoute))
            throw new ArgumentException("Unknown film route.", nameof(route));

        this.route = route;
        Changed("");
        if (route == PlaybackRoute)
        {
            if (OnEnterPlaybackAsync is { } onEnter) await onEnter();
            cancellationToken.ThrowIfCancellationRequested();
            if (filmPlayback.Playback is not null && (!filmPlayback.HasSession || !filmPlayback.IsCurrentPage(filmPlayback.Playback)))
                try { await filmPlayback.OpenPageSessionAsync(filmPlayback.Playback, cancellationToken, restoreOnly); }
                catch when (filmPlayback.Playback.ConnectionFailed) { }
            else await filmPlayback.ResumePresentationAsync();
            Catalog.Suspend();
            return;
        }
        await filmPlayback.LeaveAsync(retainedOwner: filmPlayback.CanRetainMedia);
        library.InvalidateHistory();
        if (this.route != route || stopping || disposed) return;
        await Catalog.NavigateAsync(route == HomeRoute);
    }

    public string CaptureNavigationLocation() =>
        IsPlayback && filmPlayback.Playback is { } page
            ? $"{PlaybackRoute}:{page.NavigationIdentity}"
            : route;

    public async Task RestoreNavigationAsync(string location, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (stopping) return;
        ObjectDisposedException.ThrowIf(disposed, this);
        if (location.StartsWith(PlaybackRoute + ":", StringComparison.Ordinal))
        {
            string identity = location[(PlaybackRoute.Length + 1)..];
            filmPlayback.RestorePage(identity);
            await NavigateCoreAsync(PlaybackRoute, token, restoreOnly: false);
            return;
        }
        await NavigateAsync(location, token);
    }

    internal void SuspendPresentation(bool hiddenToTray = false)
    {
        if (hiddenToTray && filmPlayback.HasOutput) return;
        ObservePresentationLeave(filmPlayback.LeaveAsync(filmPlayback.CanRetainMedia));
    }

    public async Task LeaveNavigationAsync()
    {
        await filmPlayback.LeaveAsync(filmPlayback.CanRetainMedia);
        Catalog.SetInactive();
        library.InvalidateHistory();
    }

    internal void ResumePresentation()
    {
        if (stopping || disposed || dispatcher.IsClosing || !DesktopVisual.IsVisible(view) || !IsPlayback || filmPlayback.Playback is null) return;
        if (filmPlayback.IsOpeningPage(filmPlayback.Playback)) return;
        if (restoringPresentation is { IsCompleted: false }) return;
        restoringPresentation = RestoreAsync();
        ObservePresentationLeave(restoringPresentation, "播放资料恢复失败");

        async Task RestoreAsync()
        {
            if (stopping || disposed || !DesktopVisual.IsVisible(view) || !IsPlayback || filmPlayback.Playback is null) return;
            if (filmPlayback.IsOpeningPage(filmPlayback.Playback)) return;
            if (filmPlayback.HasSession && filmPlayback.IsCurrentPage(filmPlayback.Playback))
                await filmPlayback.ResumePresentationAsync();
            else await filmPlayback.OpenPageSessionAsync(filmPlayback.Playback, lifetime.Token, restoreOnly: true);
        }
    }

    public Task PrepareRuntimeRecoveryAsync(CancellationToken cancellationToken) =>
        dispatcher.EnqueueAsync(async () =>
        {
            if (stopping || disposed) return;
            await Task.WhenAll(search.SuspendRuntimeAsync(), filmPlayback.PrepareRuntimeRecoveryAsync());
        }, DispatcherQueuePriority.Normal, cancellationToken);

    public void ResumeAfterRuntimeRecovery()
    {
        if (dispatcher.IsClosing) return;
        _ = dispatcher.EnqueueAsync(new Action(() =>
        {
            if (stopping || disposed) return;
            search.ResumeRuntime();
            ObservePresentationLeave(RestoreVisibleAsync(), "影片资料恢复失败");
        }));
    }

    private async Task RestoreVisibleAsync()
    {
        await sources.StartAsync(lifetime.Token);
        if (stopping || disposed) return;
        RuntimeRestored?.Invoke(this, EventArgs.Empty);
        if (!DesktopVisual.IsVisible(view)) return;
        if (IsPlayback) ResumePresentation();
        else if (IsBrowse) await Catalog.NavigateAsync(IsHome);
    }

    internal async Task OpenPlaybackAsync(FilmCardItem item)
    {
        ArgumentNullException.ThrowIfNull(item);
        if (stopping || disposed || (!IsHome && !IsData)) return;
        if (!await filmPlayback.SelectPlaybackAsync(item, lifetime.Token)) return;
        await RequestNavigationAsync(PlaybackRoute);
    }

    internal async Task OpenRecommendationAsync(FilmCardItem item)
    {
        ArgumentNullException.ThrowIfNull(item);
        if (stopping || disposed || !IsPlayback || filmPlayback.Playback is null) return;
        if (!await filmPlayback.SelectPlaybackAsync(item, lifetime.Token)) return;
        await RequestNavigationAsync(PlaybackRoute);
    }

    public async Task OpenPlaybackAsync(FilmCardItem item, FilmEntry entry, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (stopping || disposed) return;
        if (!await filmPlayback.SelectPlaybackAsync(item with { Entry = entry }, token)) return;
        if (NavigationRequested is { } requested) requested(this, new(PlaybackRoute));
        else await NavigateAsync(PlaybackRoute, token);
    }

    private void ObservePresentationLeave(Task operation, string failure = "停止播放失败")
    {
        var settled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        operations.Add(settled.Task);
        _ = SettleAsync();
        async Task SettleAsync()
        {
            try { await operation; }
            catch (OperationCanceledException) { }
            catch (Exception)
            {
                if (!stopping && !disposed) OperationFailed?.Invoke(this, failure);
            }
            finally
            {
                operations.Remove(settled.Task);
                settled.TrySetResult();
            }
        }
    }


    void IDesktopNavigationRetention.RetainNavigationLocations(IReadOnlySet<string> locations) => filmPlayback.RetainNavigationLocations(locations);
    private Task RequestNavigationAsync(string target)
    {
        if (NavigationRequested is { } requested) { requested(this, new(target)); return Task.CompletedTask; }
        return NavigateAsync(target, lifetime.Token);
    }
    private void CatalogFailed(object? sender, string message)
    {
        if (!string.IsNullOrWhiteSpace(message)) OperationFailed?.Invoke(this, message);
    }
    private void PlaybackFailed(object? sender, string error)
    {
        if (FilmPlaybackError.IsCancelled(error)) return;
        OperationFailed?.Invoke(this, FilmPlaybackError.Message(error, "播放操作失败"));
    }
}
