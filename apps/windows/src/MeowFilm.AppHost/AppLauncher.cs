using System.IO;
using Microsoft.UI.Xaml;
using Microsoft.UI.Windowing;
using Windows.Graphics;
using MeowFilm.Core.Runtime;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using MeowFilm.Platform.Debug;
using MeowFilm.Platform.Runtime;
using MeowFilm.Platform.Storage;
using MeowFilm.Threading;

namespace MeowFilm.AppHost;

public sealed record AppDefinition(string Id, IReadOnlyList<RuntimeModule> RuntimeModules);

public static class AppLauncher
{
    /// <summary>
    /// Incremental registration owns each completed constructor even when a
    /// later capability constructor fails. It is not a global service locator.
    /// </summary>
    public static void Run(AppDefinition definition,
        Action<IRuntimeClient, IStorageDatabase, IStorageDatabase, SQLiteArtworkDiskStore, ArtworkService, ICollection<IDesktopModule>, OwnerDispatcher> createModules,
        Func<Action<Application>, Application> createApplication,
        Func<ValueTask>? disposeResources = null,
        Func<ShellWindow, IReadOnlyList<IDesktopModule>, IAsyncDisposable?>? attachWindow = null,
        Func<IReadOnlyList<IDesktopModule>, IReadOnlyList<IDesktopPage>>? createPages = null,
        Func<Task>? stopPlayback = null,
        DebugLaunchOptions? debugOptions = null,
        Func<AppAppearance, AppClosePreferences, AppMediaControlSettings, AppCachePreferences, IReadOnlyList<IDesktopModule>, IDesktopDataManagement>? createDataManagement = null)
    {
        var paths = AppDataPaths.Resolve(debugOptions);
        CancellationTokenSource startupCancellation = new();
        Task<StartupOutcome>? startupTask = null;
        UserDataDirectory? userData = null;
        AppShutdown? ownedLifecycle = null;
        DebugSession? debugSession = null;
        DebugDiagnostics? debugDiagnostics = null;
        DebugControlHttpServer? debugServer = null;
        ShellWindow? activeShell = null;
        AppRuntimeClient? activeRuntime = null;
        NativeDatabase? activeDataStore = null;
        NativeDatabase? activeCacheStore = null;
        bool cleanDrain = true;
        string? lastFatalError = null;
        WinRT.ComWrappersSupport.InitializeComWrappers();
        try
        {
            if (debugOptions is { Enabled: true })
            {
                try
                {
                    var debugRoot = debugOptions.DebugDir ?? AppDataPaths.DefaultDebugRoot(AppIdentity.StorageId);
                    if (DebugLaunchOptions.PathsOverlap(paths.Documents, debugRoot))
                        throw new InvalidOperationException("Debug directory must not overlap data root.");
                    debugSession = new DebugSession(debugOptions, debugRoot, paths.Documents);
                    DebugLog.Current = debugSession;
                    debugDiagnostics = new DebugDiagnostics(debugSession);
                    debugServer = new DebugControlHttpServer(
                        debugSession,
                        debugDiagnostics,
                        () => Volatile.Read(ref activeShell)?.DebugHost,
                        () => Volatile.Read(ref activeRuntime),
                        dbName => string.Equals(dbName, "cache", StringComparison.Ordinal)
                            ? Volatile.Read(ref activeCacheStore)
                            : Volatile.Read(ref activeDataStore));
                    DebugLog.Info(DebugCategories.Lifecycle, "app.launch", "debug.started", new
                    {
                        sessionId = debugSession.SessionId,
                        sessionDir = debugSession.SessionDir,
                        controlUrl = debugServer.ControlUrl,
                        dataRoot = paths.Documents,
                        options = debugSession.GetCurrentConfigSnapshot()
                    });
                }
                catch (Exception ex)
                {
                    cleanDrain = false;
                    lastFatalError = ex.ToString();
                    Console.Error.WriteLine($"Failed to initialize debug mode: {ex.Message}");
                    Environment.ExitCode = 2;
                    return;
                }
            }
            Application.Start(args =>
            {
                SynchronizationContext.SetSynchronizationContext(
                    new Microsoft.UI.Dispatching.DispatcherQueueSynchronizationContext(
                        Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread()));
                // The executable's compiled XAML root owns metadata for all
                // referenced view libraries; the launcher owns startup.
                var app = createApplication(Launch);
                if (debugDiagnostics is not null)
                {
                    app.UnhandledException += (_, e) =>
                    {
                        lastFatalError = !string.IsNullOrWhiteSpace(e.Message) ? $"{e.Message}\n{e.Exception}" : (e.Exception?.ToString() ?? e.Message);
                        var recordedException = e.Exception is not null && string.IsNullOrWhiteSpace(e.Exception.Message) && !string.IsNullOrWhiteSpace(e.Message)
                            ? new InvalidOperationException(e.Message, e.Exception)
                            : e.Exception ?? new InvalidOperationException(e.Message ?? "WinUI.Application.UnhandledException");
                        debugDiagnostics.RecordException("unhandled", recordedException, "WinUI.Application.UnhandledException");
                    };
                }
            });
        }
        catch (Exception ex)
        {
            cleanDrain = false;
            lastFatalError = ex.ToString();
            debugDiagnostics?.RecordException("unhandled", ex, "AppLauncher.Run");
            throw;
        }
        finally
        {
            startupCancellation.Dispose();
            if (ownedLifecycle is null || ownedLifecycle.IsReleased) userData?.Dispose();
            if (debugServer is not null)
            {
                try { debugServer.DisposeAsync().AsTask().GetAwaiter().GetResult(); } catch { }
            }
            if (debugSession is not null)
            {
                DebugLog.Info(DebugCategories.Lifecycle, "app.exit", "debug.stopped",
                    new { exitCode = Environment.ExitCode, cleanDrain, lastError = lastFatalError });
                debugSession.MarkExiting(Environment.ExitCode, cleanDrain, lastFatalError);
                DebugLog.Current = null;
                debugDiagnostics?.Dispose();
                debugSession.Dispose();
            }
        }

        void Launch(Application application)
        {
        bool quietDebug = debugOptions is { Enabled: true };
        DesktopTypography.Install(application);
        var launchWindow = new DesktopWindow { Title = AppIdentity.Name };
        var dispatcher = launchWindow.Dispatcher;
        launchWindow.Resize(420, 220);
        if (launchWindow.AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.IsResizable = false;
            presenter.IsMaximizable = false;
        }
        var display = DisplayArea.GetFromWindowId(launchWindow.AppWindow.Id, DisplayAreaFallback.Primary);
        var area = display.WorkArea;
        var size = launchWindow.AppWindow.Size;
        launchWindow.AppWindow.Move(new PointInt32(area.X + (area.Width - size.Width) / 2,
            area.Y + (area.Height - size.Height) / 2));
        var surface = new StartupSurface();
        launchWindow.Content = surface;
        var switched = false;
        var exitRequested = false;
        var allowLaunchClose = false;
        launchWindow.Closing += (_, args) =>
        {
            if (switched || allowLaunchClose) return;
            args.Cancel = true;
            exitRequested = true;
            _ = dispatcher.EnqueueAsync(ExitStartupAsync);
        };
        string? startupErrorCode = null;
        surface.ActionRequested += (_, _) => _ = dispatcher.EnqueueAsync(async () => { if (exitRequested) await ExitStartupAsync(); else await StartAsync(); });
        if (!quietDebug) launchWindow.Activate();
        _ = dispatcher.EnqueueAsync(StartAsync);

        async Task StartAsync()
        {
            try
            {
                startupErrorCode = null;
                surface.ShowStarting();
                if (startupTask is null || startupTask.IsCompletedSuccessfully && startupTask.Result == StartupOutcome.RetryableFailure)
                    startupTask = StartCoreAsync(startupCancellation.Token);
                var outcome = await startupTask;
                if (exitRequested) return;
                if (outcome == StartupOutcome.RetryableFailure)
                {
                    surface.ShowRetryableFailure(startupErrorCode);
                    if (quietDebug) launchWindow.ShowBackgroundInactive();
                }
                else if (outcome == StartupOutcome.CleanupFailed)
                {
                    exitRequested = true;
                    surface.ShowFatalFailure(startupErrorCode ?? "CLEANUP_FAILED");
                    if (quietDebug) launchWindow.ShowBackgroundInactive();
                }
            }
            catch (Exception ex)
            {
                DebugLog.Error(DebugCategories.Lifecycle, "app.launch", "startup.ui_error", error: ex);
                System.Diagnostics.Trace.TraceError("APP_LAUNCH_UI_FAILED");
            }
        }

        async Task ExitStartupAsync()
        {
            await startupCancellation.CancelAsync();
            if (startupTask is not null) await startupTask;
            allowLaunchClose = true;
            launchWindow.Close();
            application.Exit();
        }

        async Task<StartupOutcome> StartCoreAsync(CancellationToken cancellationToken)
        {
            IStorageDatabase? dataStore = null;
            IStorageDatabase? cacheStore = null;
            AppRuntimeClient? runtime = null;
            SQLiteArtworkDiskStore? artworkDiskStore = null;
            ArtworkService? artwork = null;
            IDisposable? artworkDebugRegistration = null;
            AppAppearance? appearance = null;
            AppMediaControlSettings? mediaControls = null;
            AppClosePreferences? closePreferences = null;
            AppCachePreferences? cachePreferences = null;
            AppSearchHistory? searchHistory = null;
            IDesktopDataManagement? dataManagement = null;
            var modules = new List<IDesktopModule>();
            IAsyncDisposable? windowAttachment = null;
            ShellWindow? shell = null;
            AppShutdown? shutdown = null;
            var shellClosed = false;
            var replacing = false;
            Task? exiting = null;
            AppShutdown Lifecycle()
            {
                // Cleanup must not be prevented by malformed assembly output.
                // Each successfully constructed object is retired exactly once.
                return ownedLifecycle = shutdown ??= new AppShutdown(
                    Enumerable.Distinct<IAsyncDisposable>(
                        modules.Cast<IAsyncDisposable>(), ReferenceEqualityComparer.Instance),
                [
                    new(() => windowAttachment?.DisposeAsync() ?? ValueTask.CompletedTask),
                    new(() =>
                    {
                        artworkDebugRegistration?.Dispose();
                        artworkDebugRegistration = null;
                        return artwork?.DisposeAsync() ?? ValueTask.CompletedTask;
                    }),
                    new(() => artworkDiskStore?.DisposeAsync() ?? ValueTask.CompletedTask),
                    new(() => disposeResources?.Invoke() ?? ValueTask.CompletedTask),
                    new(() => runtime?.DisposeAsync() ?? ValueTask.CompletedTask),
                    new(() => cacheStore?.DisposeAsync() ?? ValueTask.CompletedTask),
                    new(() => dataStore?.DisposeAsync() ?? ValueTask.CompletedTask)
                ], sharedParticipants: new IAsyncDisposable?[] { dataManagement as IAsyncDisposable, mediaControls, appearance, closePreferences, cachePreferences, searchHistory }
                    .OfType<IAsyncDisposable>());
            }
            try
            {
                userData ??= new UserDataDirectory(paths.Documents);
                // A durable reset request is completed before any store, runtime
                // or cache owner can read the partially-cleared current root.
                try { await Task.Run(userData.Open, cancellationToken); }
                catch (Exception resetEx) when (resetEx is not OperationCanceledException)
                {
                    startupErrorCode = "RESET_FAILED";
                    throw;
                }
                cancellationToken.ThrowIfCancellationRequested();
                Directory.CreateDirectory(paths.Documents);
                paths.SweepTempDirectory();
                var dataDb = NativeDatabase.OpenData(paths.Documents);
                dataStore = dataDb;
                Volatile.Write(ref activeDataStore, dataDb);
                var cacheDb = NativeDatabase.OpenCache(paths.Documents);
                cacheStore = cacheDb;
                Volatile.Write(ref activeCacheStore, cacheDb);
                await Task.WhenAll(dataStore.Ready, cacheStore.Ready);
                DebugLog.Info(DebugCategories.Lifecycle, "storage", "database.ready",
                    new
                    {
                        dataDatabasePath = dataDb.DatabasePath,
                        cacheDatabasePath = cacheDb.DatabasePath,
                        sqliteVersion = dataDb.SQLiteVersion
                    });
                cancellationToken.ThrowIfCancellationRequested();
                runtime = new AppRuntimeClient(async token =>
                {
                    var root = Path.Combine(AppContext.BaseDirectory, "runtime");
                    var bundle = await Task.Run(() => RuntimeBundle.Verify(root, definition.Id), token).ConfigureAwait(false);
                    token.ThrowIfCancellationRequested();
                    return await NodeRuntime.StartAsync(Path.Combine(root, "node.exe"), bundle,
                        definition.RuntimeModules, paths.ScriptRuntime, token, ownerRevoked: token).ConfigureAwait(false);
                }, onRuntimeEndpointChanged: (url, childPid) => debugSession?.UpdateRuntimeEndpoint(url, childPid));
                Volatile.Write(ref activeRuntime, runtime);
                cancellationToken.ThrowIfCancellationRequested();
                appearance = new AppAppearance(dataStore);
                closePreferences = new AppClosePreferences(dataStore);
                mediaControls = new AppMediaControlSettings(dataStore);
                cachePreferences = new AppCachePreferences(dataStore);
                await appearance.LoadAsync();
                await closePreferences.LoadAsync();
                await mediaControls.LoadAsync();
                await cachePreferences.LoadAsync();
                searchHistory = new AppSearchHistory(dataStore);
                await searchHistory.LoadAsync(cancellationToken);
                artworkDiskStore = new SQLiteArtworkDiskStore(cacheStore, paths.Documents, cachePreferences.LimitBytes);
                artwork = new ArtworkService(readTrusted: (reference, token) => ReadArtworkAsync(() => runtime.ReadImageAsync(reference, token)), diskStore: artworkDiskStore);
                createModules(runtime, dataStore, cacheStore, artworkDiskStore, artwork, modules, dispatcher);
                ValidateModuleComposition(modules);
                await PrepareModulesAsync(modules, cancellationToken);
                dataManagement = createDataManagement?.Invoke(appearance, closePreferences, mediaControls, cachePreferences, modules);
                cachePreferences.AttachStores(artworkDiskStore, artwork);
                // The shared runtime starts with the App; starting it executes no script.
                await runtime.StartAsync(cancellationToken);
                var lifecycle = Lifecycle();
                Task? resetTask = null;
                bool resetRequested = false, resetReleased = false, resetCleared = false;
                Task ResetAsync()
                {
                    if (resetTask is null || resetTask.IsFaulted || resetTask.IsCanceled) resetTask = RunResetAsync();
                    return resetTask;
                }
                async Task RunResetAsync()
                {
                    await Task.Yield();
                    if (!resetRequested) { userData.RequestReset(); resetRequested = true; }
                    if (!resetReleased) { await lifecycle.CloseAsync(); resetReleased = true; }
                    if (!resetCleared) { await Task.Run(userData.Clear); resetCleared = true; }
                    await ReopenAsync();
                }
                shell = new ShellWindow(modules, createPages?.Invoke(modules) ?? [],
                    () => replacing ? lifecycle.CloseAsync() : exiting ??= CloseProcessAsync(),
                    appearance, closePreferences, mediaControls: mediaControls,
                    resetUserData: ResetAsync, dataManagement: dataManagement,
                    cachePreferences: cachePreferences, artwork: artwork, searchHistory: searchHistory) { Title = AppIdentity.Name };
                Volatile.Write(ref activeShell, shell);
                if (DebugLog.IsEnabled)
                {
                    var globalArtwork = artwork;
                    artworkDebugRegistration = DebugCacheRegistry.Register(
                        "artwork.global",
                        _ => Task.FromResult<object?>(globalArtwork.GetStats()),
                        clearMemory: () => globalArtwork.ClearMemory());
                }
                windowAttachment = attachWindow?.Invoke(shell, modules);
                cancellationToken.ThrowIfCancellationRequested();
                shell.Closed += (_, _) =>
                {
                    shellClosed = true;
                    if (!switched || replacing) return;
                    _ = ExitAfterShellClosedAsync(shell);
                };
                async Task ExitAfterShellClosedAsync(ShellWindow closedShell)
                {
                    try
                    {
                        await closedShell.ShutdownCompletion;
                        application.Exit();
                    }
                    catch (Exception ex)
                    {
                        DebugLog.Error(DebugCategories.Lifecycle, "app.exit", "shell.exit_error", error: ex);
                        System.Diagnostics.Trace.TraceError("APP_EXIT_FAILED");
                    }
                }
                if (quietDebug) shell.ShowBackgroundInactive();
                else shell.Activate();
                if (runtime.State == RuntimeConnectionState.Failed)
                {
                    void ShowRuntimeFailure(object sender, RoutedEventArgs args)
                    {
                        shell.Root.Loaded -= ShowRuntimeFailure;
                        NoticeOutlet.Post(shell.Root, "运行器启动失败，本地功能仍可使用");
                    }
                    if (shell.Root.IsLoaded) NoticeOutlet.Post(shell.Root, "运行器启动失败，本地功能仍可使用");
                    else shell.Root.Loaded += ShowRuntimeFailure;
                }
                switched = true;
                DebugLog.Info(DebugCategories.Lifecycle, "shell", "shell.activated",
                    new { modules = modules.Select(m => m.Id).ToArray(), quietBackground = quietDebug });
                // Keep the startup/retry surface for an in-process data reset.
                launchWindow.Hide();
                return StartupOutcome.Started;

                async Task CloseProcessAsync()
                {
                    if (!shellClosed) shell?.Hide();
                    if (windowAttachment is { } attachment)
                    {
                        windowAttachment = null;
                        try { await attachment.DisposeAsync(); }
                        catch (Exception ex)
                        {
                            cleanDrain = false;
                            DebugLog.Warn(DebugCategories.Lifecycle, "app.exit", "shutdown.window_attachment_error", error: ex);
                        }
                    }

                    await RunExitStepAsync("shutdown.stop_playback_error", () => stopPlayback?.Invoke() ?? Task.CompletedTask);
                    await Task.WhenAll(modules.Select(module => RunExitStepAsync(
                        $"shutdown.module_{module.Id}_error", module.PrepareShutdownAsync)));
                    await RunExitStepAsync("shutdown.search_history_error", () => searchHistory?.DisposeAsync().AsTask() ?? Task.CompletedTask);
                    await Task.WhenAll(
                        RunExitStepAsync("shutdown.runtime_error", () => runtime.DisposeAsync().AsTask()),
                        RunExitStepAsync("shutdown.cache_store_error", () => cacheStore.DisposeAsync().AsTask()),
                        RunExitStepAsync("shutdown.data_store_error", () => dataStore.DisposeAsync().AsTask()));

                    async Task RunExitStepAsync(string eventName, Func<Task> step)
                    {
                        try { await step(); }
                        catch (Exception ex)
                        {
                            cleanDrain = false;
                            DebugLog.Warn(DebugCategories.Lifecycle, "app.exit", eventName, error: ex);
                            System.Diagnostics.Trace.TraceError($"APP_EXIT_STEP_FAILED:{eventName}");
                        }
                    }
                }

                async Task ReopenAsync()
                {
                    // Closing this retired shell must not shut down the dispatcher.
                    replacing = true;
                    Volatile.Write(ref activeShell, null);
                    Volatile.Write(ref activeRuntime, null);
                    Volatile.Write(ref activeDataStore, null);
                    Volatile.Write(ref activeCacheStore, null);
                    DebugLog.Info(DebugCategories.Lifecycle, "reset", "app.reopen.start");
                    try
                    {
                        await shell!.CloseAfterReleaseAsync();
                        if (!shellClosed) throw new InvalidOperationException("SHUTDOWN_FAILED");
                    }
                    finally { if (!shellClosed) replacing = false; }
                    if (exitRequested) return;
                    switched = false;
                    if (!quietDebug) launchWindow.Activate();
                    await startupCancellation.CancelAsync();
                    if (startupTask is not null) await startupTask;
                    startupCancellation.Dispose(); startupCancellation = new(); startupTask = null;
                    ownedLifecycle = null;
                    await StartAsync();
                }
            }
            catch (Exception ex)
            {
                startupErrorCode ??= ClassifyStartupErrorCode(ex);
                Volatile.Write(ref activeShell, null);
                Volatile.Write(ref activeRuntime, null);
                Volatile.Write(ref activeDataStore, null);
                Volatile.Write(ref activeCacheStore, null);
                DebugLog.Error(DebugCategories.Lifecycle, "app.launch", "startup.failed",
                    new { cancelled = cancellationToken.IsCancellationRequested, errorCode = startupErrorCode }, error: ex);
                try
                {
                    await Lifecycle().CloseAsync();
                    if (shell is not null)
                    {
                        replacing = true;
                        await shell.CloseAfterReleaseAsync();
                    }
                }
                catch { return StartupOutcome.CleanupFailed; }
                return cancellationToken.IsCancellationRequested ? StartupOutcome.Cancelled : StartupOutcome.RetryableFailure;
            }
        }
    }

    }

    public static async Task<T> ReadArtworkAsync<T>(Func<Task<T>> read)
    {
        try { return await read().ConfigureAwait(false); }
        catch (BridgeException error)
        {
            throw new ArtworkException(error.Code switch
            {
                "INVALID_REQUEST" => "ARTWORK_ADDRESS", "RESOURCE_LIMIT" => "ARTWORK_LIMIT",
                "INVALID_RESPONSE" or "UPSTREAM_FORMAT" => "ARTWORK_FORMAT", "CLOSED" => "ARTWORK_CLOSED",
                "TIMEOUT" => "ARTWORK_TIMEOUT", "PERMISSION_DENIED" => "ARTWORK_DENIED", _ => "ARTWORK_NETWORK"
            });
        }
    }

    private static string ClassifyStartupErrorCode(Exception ex) => ex switch
    {
        StorageException se => se.Error switch
        {
            StorageError.Corrupt => "STORAGE_CORRUPT",
            StorageError.UnsupportedVersion => "STORAGE_SCHEMA_MISMATCH",
            StorageError.Busy => "STORAGE_BUSY",
            StorageError.Full => "STORAGE_FULL",
            StorageError.ReadOnly => "STORAGE_READ_ONLY",
            _ => "STORAGE_" + se.Error.ToString().ToUpperInvariant()
        },
        _ => "STARTUP_FAILED"
    };

    internal static async Task PrepareModulesAsync(IReadOnlyList<IDesktopModule> modules,
        CancellationToken cancellationToken = default)
    {
        foreach (var participant in modules.OfType<IDesktopStartupParticipant>())
        {
            cancellationToken.ThrowIfCancellationRequested();
            await participant.PrepareStartupAsync(cancellationToken);
        }
        cancellationToken.ThrowIfCancellationRequested();
    }

    internal static void ValidateModuleComposition(IReadOnlyList<IDesktopModule> modules)
    {
        ArgumentNullException.ThrowIfNull(modules);
        if (modules.Count == 0 || modules.Any(module => module is null || string.IsNullOrWhiteSpace(module.Id)) ||
            modules.Select(module => module.Id).Distinct(StringComparer.Ordinal).Count() != modules.Count)
            throw new InvalidOperationException("APP_COMPOSITION_INVALID");
    }

}

internal enum StartupOutcome { Started, RetryableFailure, CleanupFailed, Cancelled }
