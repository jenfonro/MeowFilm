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
        Action<IRuntimeClient, IStorageDatabase, IStorageDatabase, SQLiteArtworkDiskStore, ArtworkService, AppCachePreferences, ICollection<IDesktopModule>, OwnerDispatcher> createModules,
        Func<Action<Application>, Application> createApplication,
        Func<ValueTask>? disposeResources = null,
        Func<ShellWindow, IReadOnlyList<IDesktopModule>, IAsyncDisposable?>? attachWindow = null,
        Func<IReadOnlyList<IDesktopModule>, IReadOnlyList<IDesktopPage>>? createPages = null,
        Func<Task>? stopPlayback = null,
        DebugLaunchOptions? debugOptions = null,
        Func<AppAppearance, AppClosePreferences, AppMediaControlSettings, AppCachePreferences, IStorageDatabase, AppSearchHistory, IDesktopSyncService?, IReadOnlyList<IDesktopModule>, IDesktopDataManagement>? createDataManagement = null,
        Func<IRuntimeClient, IStorageDatabase, IStorageDatabase, IReadOnlyList<IDesktopModule>, IReadOnlyList<IDesktopPage>, IDesktopSyncService>? createSyncService = null)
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
        IDebugShellHost? activeDebugHost = null;
        AppRuntimeClient? activeRuntime = null;
        IDebugStorageQueryHost? activeDataStore = null;
        IDebugStorageQueryHost? activeCacheStore = null;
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
                        () => Volatile.Read(ref activeDebugHost),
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
            if (ownedLifecycle is null || ownedLifecycle.IsReleased || ownedLifecycle.PhysicallyReleased) userData?.Dispose();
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
        Task? exitStartupTask = null;
        Task? exitApplicationTask = null;
        Task ExitApplicationAsync() => exitApplicationTask ??= ExitApplicationCoreAsync();
        async Task ExitApplicationCoreAsync()
        {
            if (debugServer is not null)
            {
                try { await debugServer.DisposeAsync(); }
                catch (Exception ex)
                {
                    cleanDrain = false;
                    DebugLog.Warn(DebugCategories.Lifecycle, "app.exit", "shutdown.debug_server_error", error: ex);
                    System.Diagnostics.Trace.TraceError("APP_EXIT_STEP_FAILED:shutdown.debug_server_error");
                }
            }
            application.Exit();
        }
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
                if (startupTask is null || startupTask.IsCompletedSuccessfully && startupTask.Result == StartupOutcome.Isolated)
                    startupTask = StartCoreAsync(startupCancellation.Token);
                var outcome = await startupTask;
                if (exitRequested) return;
                if (outcome == StartupOutcome.Isolated)
                {
                    if (quietDebug) launchWindow.Hide();
                }
                else if (outcome == StartupOutcome.RetryableFailure)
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
            if (exitStartupTask is not null) { await exitStartupTask; return; }
            exitStartupTask = ExitStartupCoreAsync();
            await exitStartupTask;
        }

        async Task ExitStartupCoreAsync()
        {
            await startupCancellation.CancelAsync();
            if (startupTask is not null) await startupTask;
            launchWindow.Hide();
            await ExitApplicationAsync();
            allowLaunchClose = true;
            launchWindow.Close();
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
            IDesktopSyncService? syncService = null;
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
                    new(() => artworkDiskStore?.DisposeAsync() ?? ValueTask.CompletedTask, Retryable: true),
                    new(() => disposeResources?.Invoke() ?? ValueTask.CompletedTask),
                    new(() => runtime?.DisposeAsync() ?? ValueTask.CompletedTask, Retryable: true),
                    new(() => cacheStore?.DisposeAsync() ?? ValueTask.CompletedTask, Retryable: true),
                    new(() => dataStore?.DisposeAsync() ?? ValueTask.CompletedTask, Retryable: true)
                ], sharedParticipants: new IAsyncDisposable?[] { mediaControls, appearance, closePreferences, dataManagement as IAsyncDisposable, syncService as IAsyncDisposable, cachePreferences, searchHistory }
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
                await Task.Run(paths.SweepTempDirectory, cancellationToken);
                var dataDb = NativeDatabase.OpenData(paths.Documents);
                var cacheDb = NativeDatabase.OpenCache(paths.Documents);
                Exception? dataFailure = null, cacheFailure = null;
                try { await dataDb.Ready; } catch (Exception error) { dataFailure = error; }
                try { await cacheDb.Ready; } catch (Exception error) { cacheFailure = error; }
                if (cancellationToken.IsCancellationRequested)
                {
                    try { await dataDb.DisposeAsync(); } catch { }
                    try { await cacheDb.DisposeAsync(); } catch { }
                    cancellationToken.ThrowIfCancellationRequested();
                }
                if (dataFailure is not null || cacheFailure is not null)
                {
                    try { await dataDb.DisposeAsync(); } catch { }
                    try { await cacheDb.DisposeAsync(); } catch { }
                    Volatile.Write(ref activeDataStore, null);
                    Volatile.Write(ref activeCacheStore, null);
                    Volatile.Write(ref activeRuntime, null);
                    var diagnosis = new StorageStartupDiagnosis(paths.Documents, ToStorageFault(dataFailure), ToStorageFault(cacheFailure));
                    DebugLog.Error(DebugCategories.Lifecycle, "storage", "storage.isolated",
                        new { dataError = diagnosis.Data.ErrorCode, cacheError = diagnosis.Cache.ErrorCode }, error: dataFailure ?? cacheFailure);
                    return await ShowMaintenanceAsync(diagnosis, cancellationToken);
                }
                dataStore = dataDb;
                cacheStore = cacheDb;
                Volatile.Write(ref activeDataStore, new DebugStorageQueryHost(dataDb));
                Volatile.Write(ref activeCacheStore, new DebugStorageQueryHost(cacheDb));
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
                var loadSettingsTask = Task.WhenAll(
                    LoadSettingsAsync(appearance.LoadAsync), LoadSettingsAsync(closePreferences.LoadAsync),
                    LoadSettingsAsync(mediaControls.LoadAsync), LoadSettingsAsync(cachePreferences.LoadAsync));
                try
                {
                    await loadSettingsTask;
                }
                catch (StorageException se)
                {
                    var structuralFault = loadSettingsTask.Exception?.InnerExceptions
                        .OfType<StorageException>()
                        .FirstOrDefault(e => e.Error is StorageError.Corrupt or StorageError.UnsupportedVersion)
                        ?? (se.Error is StorageError.Corrupt or StorageError.UnsupportedVersion ? se : null);
                    if (structuralFault is not null)
                        return await EnterStorageMaintenanceAsync(structuralFault, null);
                    throw;
                }
                searchHistory = new AppSearchHistory(dataStore);
                artworkDiskStore = new SQLiteArtworkDiskStore(cacheStore, paths.Documents, cachePreferences.LimitBytes);
                artwork = new ArtworkService(readTrusted: (reference, token) => ReadArtworkAsync(() => runtime.ReadImageAsync(reference, token)), diskStore: artworkDiskStore);
                createModules(runtime, dataStore, cacheStore, artworkDiskStore, artwork, cachePreferences, modules, dispatcher);
                ValidateModuleComposition(modules);
                var prepareTask = PrepareModulesIsolatedAsync(modules, cancellationToken);
                cachePreferences.AttachStores(artworkDiskStore, artwork);
                // The shared runtime starts with the App; starting it executes no script.
                using var runtimeStartCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                var runtimeStartTask = runtime.StartAsync(runtimeStartCts.Token);
                try
                {
                    await prepareTask;
                }
                catch (StorageException se)
                {
                    await runtimeStartCts.CancelAsync();
                    try { await runtimeStartTask; } catch { }
                    var storageErrors = prepareTask.Exception?.InnerExceptions.OfType<StorageException>().ToArray();
                    if (storageErrors is null or { Length: 0 }) storageErrors = [se];
                    Exception? moduleDataFault = null, moduleCacheFault = null;
                    foreach (var error in storageErrors)
                    {
                        if (error.Error is not (StorageError.Corrupt or StorageError.UnsupportedVersion)) continue;
                        if (error.Role == DatabaseRole.Cache) moduleCacheFault ??= error;
                        else moduleDataFault ??= error;
                    }
                    if (moduleDataFault is not null || moduleCacheFault is not null)
                        return await EnterStorageMaintenanceAsync(moduleDataFault, moduleCacheFault);
                    throw;
                }
                catch
                {
                    await runtimeStartCts.CancelAsync();
                    try { await runtimeStartTask; } catch { }
                    throw;
                }
                await runtimeStartTask;
                AppShutdown lifecycle = null!;
                Task? resetTask = null;
                bool resetRequested = false, resetReleased = false, resetCleared = false;
                bool resetStarted = false, lifecycleClosing = false;
                bool resetDrainEntered = false;
                Task ResetAsync()
                {
                    if (resetTask is null || resetTask.IsFaulted || resetTask.IsCanceled) resetTask = RunResetAsync();
                    return resetTask;
                }
                async Task RunResetAsync()
                {
                    await Task.Yield();
                    resetStarted = true;
                    try
                    {
                        if (!resetRequested)
                        {
                            try { await Task.Run(userData.RequestReset); resetRequested = true; }
                            catch (Exception error) { throw new UserDataResetFailureException("无法创建数据重置标记，请重试。", true, error); }
                        }
                        if (!resetReleased)
                        {
                            resetDrainEntered = true;
                            try { await lifecycle.CloseAsync(); resetReleased = true; }
                            catch (ShutdownFailedException error)
                            {
                                cleanDrain = false;
                                if (!error.Retryable) lastFatalError ??= error.ToString();
                                throw new UserDataResetFailureException(error.Retryable ? "部分资源未能释放，可点击重试继续清除。" : "清除未能在本进程完成，请点击退出并重新打开应用以完成清除。", error.Retryable, error);
                            }
                            catch (Exception error)
                            {
                                cleanDrain = false; lastFatalError ??= error.ToString();
                                throw new UserDataResetFailureException("清除未能在本进程完成，请点击退出并重新打开应用以完成清除。", false, error);
                            }
                        }
                        if (!resetCleared)
                        {
                            if (!lifecycle.IsReleased) throw new InvalidOperationException("SHUTDOWN_FAILED");
                            try { await Task.Run(userData.Clear); resetCleared = true; }
                            catch (Exception error) { throw new UserDataResetFailureException("未能清空数据目录，请检查文件占用后重试。", true, error); }
                        }
                        await ReopenAsync();
                    }
                    finally
                    {
                        if (!replacing) resetStarted = false;
                    }
                }
                var pages = createPages?.Invoke(modules) ?? [];
                syncService = createSyncService?.Invoke(runtime, dataStore, cacheStore, modules, pages);
                dataManagement = createDataManagement?.Invoke(appearance, closePreferences, mediaControls, cachePreferences, dataStore, searchHistory, syncService, modules);
                lifecycle = Lifecycle();
                shell = new ShellWindow(modules, pages,
                    () =>
                    {
                        if (resetDrainEntered && !lifecycle.IsReleased)
                        {
                            cleanDrain = false;
                            lastFatalError ??= lifecycle.LastFailure?.ToString();
                            if (lifecycle.RequiresColdRestart) return Task.CompletedTask;
                            return lifecycle.CloseAsync();
                        }
                        if (replacing || resetStarted || lifecycleClosing) return lifecycle.CloseAsync();
                        lifecycleClosing = true;
                        return exiting ??= CloseProcessAsync();
                    },
                    appearance, closePreferences, mediaControls: mediaControls,
                    resetUserData: ResetAsync, dataManagement: dataManagement,
                    cachePreferences: cachePreferences, artwork: artwork, searchHistory: searchHistory,
                    syncService: syncService) { Title = AppIdentity.Name };
                Volatile.Write(ref activeShell, shell);
                activeDebugHost = shell.DebugHost;
                if (DebugLog.IsEnabled)
                {
                    var globalArtwork = artwork;
                    artworkDebugRegistration = DebugCacheRegistry.Register(
                        "artwork.global",
                        async ct => (object?)await globalArtwork.GetStatsAsync(ct),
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
                        await ExitApplicationAsync();
                    }
                    catch (Exception ex)
                    {
                        DebugLog.Error(DebugCategories.Lifecycle, "app.exit", "shell.exit_error", error: ex);
                        System.Diagnostics.Trace.TraceError("APP_EXIT_FAILED");
                    }
                }
                if (quietDebug) shell.ShowBackgroundInactive();
                else shell.Activate();
                runtime.RecoveryFailed += () => shell.DispatcherQueue.TryEnqueue(() =>
                    NoticeOutlet.Post(shell.Root, "运行器启动失败，本地功能仍可使用"));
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
                shell.Root.Loaded += LoadSearchHistoryAfterPaint;
                async void LoadSearchHistoryAfterPaint(object sender, RoutedEventArgs args)
                {
                    shell.Root.Loaded -= LoadSearchHistoryAfterPaint;
                    try { await searchHistory.LoadAsync(cancellationToken); }
                    catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { }
                    catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "search.history", "load.failed", error: error); }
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
                    try
                    {
                        await RunExitStepAsync("shutdown.artwork_store_error", () => artworkDiskStore?.DisposeAsync().AsTask() ?? Task.CompletedTask);
                        await RunExitStepAsync("shutdown.sync_service_error", () => (syncService as IAsyncDisposable)?.DisposeAsync().AsTask() ?? Task.CompletedTask);
                        await RunExitStepAsync("shutdown.data_management_error", () => (dataManagement as IAsyncDisposable)?.DisposeAsync().AsTask() ?? Task.CompletedTask);
                        await RunExitStepAsync("shutdown.settings_error", async () => { if (appearance is not null) await appearance.DisposeAsync(); if (mediaControls is not null) await mediaControls.DisposeAsync(); if (closePreferences is not null) await closePreferences.DisposeAsync(); if (cachePreferences is not null) await cachePreferences.DisposeAsync(); if (searchHistory is not null) await searchHistory.DisposeAsync(); });
                        await Task.WhenAll(
                            RunExitStepAsync("shutdown.runtime_error", () => runtime.DisposeAsync().AsTask()),
                            RunExitStepAsync("shutdown.cache_store_error", () => cacheStore.DisposeAsync().AsTask()),
                            RunExitStepAsync("shutdown.data_store_error", () => dataStore.DisposeAsync().AsTask()));
                    }
                    finally { userData?.Dispose(); }
                    debugSession?.MarkExiting(Environment.ExitCode, cleanDrain, lastFatalError);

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

                async Task LoadSettingsAsync(Func<CancellationToken, Task> load)
                {
                    try { await load(cancellationToken); }
                    catch (Exception error) when (error is not OperationCanceledException and not StorageException)
                    {
                        DebugLog.Warn(DebugCategories.Storage, "settings", "load.failed", error: error);
                    }
                }

                async Task<StartupOutcome> EnterStorageMaintenanceAsync(Exception? dataFault, Exception? cacheFault)
                {
                    Volatile.Write(ref activeShell, null);
                    activeDebugHost = null;
                    Volatile.Write(ref activeDataStore, null);
                    Volatile.Write(ref activeCacheStore, null);
                    Volatile.Write(ref activeRuntime, null);
                    try
                    {
                        await Lifecycle().CloseAsync();
                    }
                    catch (Exception cleanupEx)
                    {
                        startupErrorCode = "CLEANUP_FAILED";
                        DebugLog.Error(DebugCategories.Lifecycle, "storage", "storage.isolated.cleanup_failed",
                            new { dataError = ToStorageFault(dataFault).ErrorCode, cacheError = ToStorageFault(cacheFault).ErrorCode }, error: cleanupEx);
                        return StartupOutcome.CleanupFailed;
                    }
                    var diagnosis = new StorageStartupDiagnosis(paths.Documents, ToStorageFault(dataFault), ToStorageFault(cacheFault));
                    DebugLog.Error(DebugCategories.Lifecycle, "storage", "storage.isolated",
                        new { dataError = diagnosis.Data.ErrorCode, cacheError = diagnosis.Cache.ErrorCode }, error: dataFault ?? cacheFault);
                    return await ShowMaintenanceAsync(diagnosis, cancellationToken);
                }

                async Task<StartupOutcome> ShowMaintenanceAsync(StorageStartupDiagnosis diagnosis, CancellationToken token)
                {
                    var maintenance = new StorageMaintenanceSurface(diagnosis);
                    var maintenanceWindow = new DesktopWindow { Title = "数据库维护", Content = maintenance };
                    maintenanceWindow.AttachRoot();
                    maintenanceWindow.Resize(860, 620);
                    bool replacingMaintenance = false;
                    StorageRepairService repair = new(paths.Documents);
                    async Task RestartAsync()
                    {
                        if (exitRequested) { await ExitApplicationAsync(); return; }
                        replacingMaintenance = true;
                        activeDebugHost = null;
                        maintenanceWindow.Close();
                        switched = false;
                        if (startupTask is not null) await startupTask;
                        startupCancellation.Dispose(); startupCancellation = new CancellationTokenSource(); startupTask = null;
                        if (!quietDebug) launchWindow.Activate();
                        await StartAsync();
                    }
                    maintenance.PreviewRequested += async () =>
                    {
                        if (maintenance.StageIsBusy || maintenance.Stage is not ("idle" or "error"))
                            throw DebugApiException.InvalidState("Maintenance repair preview cannot start in the current state.");
                        maintenance.SetBusy("previewing");
                        StorageRepairPreview preview;
                        try
                        {
                            preview = await Task.Run(() => repair.PreparePreviewAsync(diagnosis, token), token);
                        }
                        catch (Exception error)
                        {
                            maintenance.SetError(error, clearPreview: true);
                            throw;
                        }
                        if (preview.UnrecognizedCount == 0)
                        {
                            maintenance.SetBusy("applying");
                            try
                            {
                                await Task.Run(() => repair.CommitPreparedRepairAsync(preview.RepairId, token), token);
                                maintenance.ClearPreviewToIdle();
                                await RestartAsync();
                                return true;
                            }
                            catch (Exception error)
                            {
                                repair.CancelPreparedRepair(preview.RepairId);
                                maintenance.SetError(error, clearPreview: true);
                                throw;
                            }
                        }
                        maintenance.SetPreview(preview);
                        return false;
                    };
                    maintenance.CancelRequested += () =>
                    {
                        if (maintenance.Preview is { } preview) repair.CancelPreparedRepair(preview.RepairId);
                    };
                    maintenance.ConfirmRequested += async () =>
                    {
                        if (maintenance.Preview is not { } preview || maintenance.Stage != "preview_ready")
                            throw DebugApiException.InvalidState("The repair preview is no longer current.");
                        maintenance.SetBusy("applying");
                        try
                        {
                            await Task.Run(() => repair.CommitPreparedRepairAsync(preview.RepairId, token), token);
                            maintenance.ClearPreviewToIdle();
                            await RestartAsync();
                        }
                        catch (Exception error)
                        {
                            repair.CancelPreparedRepair(preview.RepairId);
                            maintenance.SetError(error, clearPreview: true);
                            throw;
                        }
                    };
                    maintenance.RetryRequested += async () =>
                    {
                        if (maintenance.StageIsBusy)
                            throw DebugApiException.InvalidState("Maintenance operation is currently busy.");
                        try
                        {
                            await RestartAsync();
                        }
                        catch (Exception error)
                        {
                            maintenance.SetError(error);
                            throw;
                        }
                    };
                    maintenance.ResetRequested += async () =>
                    {
                        if (maintenance.StageIsBusy)
                            throw DebugApiException.InvalidState("Maintenance operation is currently busy.");
                        if (maintenance.Preview is { } preview) repair.CancelPreparedRepair(preview.RepairId);
                        maintenance.ClearPreviewToIdle();
                        maintenance.SetBusy("resetting");
                        try
                        {
                            await Task.Run(userData.RequestReset, token);
                            await Task.Run(userData.Clear, token);
                            await RestartAsync();
                        }
                        catch (Exception error)
                        {
                            maintenance.SetError(error, clearPreview: true);
                            throw;
                        }
                    };
                    maintenance.QuitRequested += () =>
                    {
                        replacingMaintenance = true;
                        if (maintenance.Preview is { } preview) repair.CancelPreparedRepair(preview.RepairId);
                        maintenanceWindow.Close(); _ = ExitApplicationAsync();
                    };
                    maintenanceWindow.Closed += (_, _) =>
                    {
                        if (!replacingMaintenance)
                        {
                            if (maintenance.Preview is { } preview) repair.CancelPreparedRepair(preview.RepairId);
                            userData?.Dispose(); _ = ExitApplicationAsync();
                        }
                    };
                    activeDebugHost = new StorageMaintenanceDebugHost(maintenance, maintenanceWindow,
                        async (action, parameters, ct) =>
                        {
                            if (action == "dialog.action")
                            {
                                string button = DebugParams.GetString(parameters, "action") ?? "dismiss";
                                return await maintenance.DebugDialogActionAsync(button);
                            }
                            if (action == "maintenance.repair.preview")
                            {
                                bool autoCommitted = await maintenance.RequestPreviewAsync();
                                if (autoCommitted)
                                    return new { executed = true, autoCommitted = true, stage = "restarting", preview = (object?)null };
                                return new { executed = true, autoCommitted = false, stage = maintenance.Stage, preview = maintenance.BuildPreviewDebugSnapshot() };
                            }
                            if (action == "maintenance.repair.confirm")
                            {
                                if (maintenance.Preview is not { } prepared || DebugParams.GetString(parameters, "repairId") != prepared.RepairId || maintenance.Stage != "preview_ready")
                                    throw DebugApiException.InvalidState("The repair preview is no longer current.");
                                await maintenance.RequestConfirmAsync();
                                return new { executed = true, stage = "restarting" };
                            }
                            if (action == "maintenance.repair.cancel")
                            {
                                if (maintenance.StageIsBusy)
                                    throw DebugApiException.InvalidState("Maintenance operation is currently busy.");
                                maintenance.RequestCancel();
                                return new { executed = true, stage = maintenance.Stage };
                            }
                            if (action == "maintenance.retry")
                            {
                                await maintenance.RequestRetryAsync();
                                return new { executed = true, stage = "restarting" };
                            }
                            if (action == "maintenance.reset_all") throw DebugApiException.InvalidState("Reset must be confirmed through the visible dialog.");
                            if (action is "app.quit" or "window.close_request") { maintenance.RequestQuit(); return new { quitting = true }; }
                            throw DebugApiException.InvalidState("Action is unavailable in isolation mode.");
                        });
                    if (quietDebug) maintenanceWindow.ShowBackgroundInactive(); else maintenanceWindow.Activate();
                    switched = true;
                    launchWindow.Hide();
                    return StartupOutcome.Isolated;
                }

                async Task ReopenAsync()
                {
                    // Closing this retired shell must not shut down the dispatcher.
                    replacing = true;
                    Volatile.Write(ref activeShell, null);
                    activeDebugHost = null;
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
                    if (exitRequested) { await ExitApplicationAsync(); return; }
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
                activeDebugHost = null;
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
            StorageError.ReadOnly => "STORAGE_READONLY",
            _ => "STORAGE_" + se.Error.ToString().ToUpperInvariant()
        },
        UnauthorizedAccessException => "STORAGE_READONLY",
        IOException => "STORAGE_IO",
        _ => "STARTUP_FAILED"
    };

    private static StorageStartupFault ToStorageFault(Exception? error) => error is null
        ? new(null, null)
        : new(ClassifyStartupErrorCode(error), error.Message);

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

    private static Task PrepareModulesIsolatedAsync(IReadOnlyList<IDesktopModule> modules, CancellationToken cancellationToken) =>
        Task.WhenAll(modules.OfType<IDesktopStartupParticipant>().Select(async participant =>
        {
            try { await participant.PrepareStartupAsync(cancellationToken); }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
            catch (StorageException) { throw; }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Lifecycle, "app.launch", "module.prepare_failed", new { module = ((IDesktopModule)participant).Id }, error: error);
            }
        }));

    internal static void ValidateModuleComposition(IReadOnlyList<IDesktopModule> modules)
    {
        ArgumentNullException.ThrowIfNull(modules);
        if (modules.Count == 0 || modules.Any(module => module is null || string.IsNullOrWhiteSpace(module.Id)) ||
            modules.Select(module => module.Id).Distinct(StringComparer.Ordinal).Count() != modules.Count)
            throw new InvalidOperationException("APP_COMPOSITION_INVALID");
    }

}

internal enum StartupOutcome { Started, Isolated, RetryableFailure, CleanupFailed, Cancelled }
