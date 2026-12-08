using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.RegularExpressions;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

public sealed partial class FilmSourceService : IAsyncDisposable
{
    public const string StorageOwner = "film.video-sources";
    private readonly IStorageDatabase database;
    private readonly CatScriptTransport transport;
    private readonly CatSourceSettings settings;
    private readonly IRuntimeRecovery? recovery;
    private readonly IRuntimeSettingsNotifications? notifications;
    private readonly SemaphoreSlim stateGate = new(1, 1), managementGate = new(1, 1);
    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource pending = new();
    private readonly object lifecycle = new();
    private readonly TaskCompletionSource drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Dictionary<FilmSourceKey, CancellationTokenSource> probes = [];
    private readonly HashSet<string> changingCats = new(StringComparer.Ordinal);
    private StorageRevision storageRevision = StorageRevision.Empty;
    private StoredFilmSourceState document = new([], []);
    private Snapshot snapshot = new([], []);
    private bool initialized, closed, preparing;
    private string? runtimeError;
    private int active;
    private Task? preparation, closing;
    private TaskCompletionSource? preparationDrained;

    public FilmSourceService(IRuntimeClient runtime, IStorageDatabase database)
    {
        ArgumentNullException.ThrowIfNull(runtime);
        ArgumentNullException.ThrowIfNull(database);
        Runtime = runtime;
        transport = new(runtime);
        settings = new(database);
        recovery = runtime as IRuntimeRecovery;
        notifications = runtime as IRuntimeSettingsNotifications;
        this.database = database;
    }

    internal IRuntimeClient Runtime { get; }
    public IReadOnlyList<FilmCatSource> Cats => Volatile.Read(ref snapshot).Cats;
    public IReadOnlyList<FilmVideoSource> Videos => Volatile.Read(ref snapshot).Videos;
    internal (IReadOnlyList<FilmCatSource> Cats, IReadOnlyList<FilmVideoSource> Videos) ReadSnapshot()
    {
        var current = Volatile.Read(ref snapshot);
        return (current.Cats, current.Videos);
    }
    public string? RuntimeError => Volatile.Read(ref runtimeError);
    public event EventHandler? Changed;

    public Task InitializeAsync(CancellationToken cancellationToken = default) =>
        RunAsync(token => InStateAsync(LoadAsync, token), cancellationToken);

    public Task<IReadOnlyDictionary<string, bool>> ReadPanInterceptionAsync(CancellationToken cancellationToken = default) =>
        RunAsync(token => settings.ReadPanInterceptionAsync(token), cancellationToken);

    public Task<IReadOnlyDictionary<string, bool>> SavePanInterceptionAsync(string provider, bool enabled,
        CancellationToken cancellationToken = default) => RunAsync(async token =>
    {
        IReadOnlyDictionary<string, bool> saved = null!;
        RuntimeSettingsChange? change = null;
        await InStateAsync(async ct =>
        {
            var previous = await settings.ReadPanInterceptionAsync(ct).ConfigureAwait(false);
            saved = await settings.SavePanInterceptionAsync(provider, enabled, ct).ConfigureAwait(false);
            if (previous[provider] != saved[provider])
                change = RuntimeSettingsChange.CatSources(sections: ["providers"], providers: [provider]);
            foreach (var key in probes.Keys.ToArray()) InvalidateProbe(key);
        }, token).ConfigureAwait(false);
        if (change is not null) await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        return saved;
    }, cancellationToken);

    public Task<IReadOnlyList<FilmVideoSource>> SetVideosEnabledAsync(string? installationId, IReadOnlySet<string>? onlySiteKeys,
        IReadOnlySet<string>? enableSiteKeys, IReadOnlySet<string>? disableSiteKeys, CancellationToken cancellationToken = default) => RunAsync(async token => {
            IReadOnlyList<FilmVideoSource> result = [];
            await InStateAndNotifyAsync(async ct => {
            await LoadAsync(ct).ConfigureAwait(false);
            var cats = Cats;
            var videosSnapshot = Videos;
            var deleted = document.Deleted;
            var videos = videosSnapshot.ToArray();
            var state = (Cats: cats, Videos: videosSnapshot, Deleted: deleted);
            var scopedVideos = installationId is null ? videos : videos.Where(v => v.Key.InstallationId == installationId).ToArray();
            if (scopedVideos.Length == 0) throw new FilmSourceException("NOT_FOUND", "No film video sources found for installation.");
            var scopedKeys = scopedVideos.Select(v => v.Key.SiteKey).ToHashSet(StringComparer.Ordinal);
            foreach (var keys in new[] { onlySiteKeys, enableSiteKeys, disableSiteKeys }.Where(x => x is not null))
                foreach (var key in keys!) if (!scopedKeys.Contains(key)) throw new FilmSourceException("NOT_FOUND", $"Unknown siteKey: {key}");
            var updated = videos.Select(v => {
                if (installationId is not null && v.Key.InstallationId != installationId) return v;
                bool nextEnabled = onlySiteKeys?.Contains(v.Key.SiteKey) ?? v.Options.Enabled;
                if (enableSiteKeys?.Contains(v.Key.SiteKey) == true) nextEnabled = true;
                if (disableSiteKeys?.Contains(v.Key.SiteKey) == true) nextEnabled = false;
                return FreezeVideo(v with { Options = v.Options with { Enabled = nextEnabled, SearchEnabled = nextEnabled } });
            }).ToArray();
            var change = await CommitAsync(state.Cats, updated, state.Deleted, ct, "upsert",
                videos.Where((v, index) => v.Options != updated[index].Options).Select(v => v.Key).ToArray()).ConfigureAwait(false);
            result = updated.Where(v => installationId is null || v.Key.InstallationId == installationId).ToArray();
            return change;
        }, token).ConfigureAwait(false);
        return result;
        }, cancellationToken);

    public Task RefreshAsync(CancellationToken cancellationToken = default) =>
        RunAsync(async token =>
        {
            await InManagementAsync(async () =>
            {
                await InitializeCoreAsync(token).ConfigureAwait(false);
                if (recovery?.CanRetry == true)
                {
                    await ReportRuntimeErrorAsync(new FilmSourceException("RECOVERING")).ConfigureAwait(false);
                    try { await recovery.RetryAsync(token).ConfigureAwait(false); }
                    catch (Exception error) when (error is not OperationCanceledException)
                    {
                        await ReportRuntimeErrorAsync(error).ConfigureAwait(false);
                        throw;
                    }
                }
                await transport.CallAsync("refresh", new { }, token).ConfigureAwait(false);
                await SynchronizeAsync(token).ConfigureAwait(false);
            }, token).ConfigureAwait(false);

        }, cancellationToken);

    public Task StartAsync(CancellationToken cancellationToken = default) => RunAsync(async token =>
    {
        try
        {
            await InitializeCoreAsync(token).ConfigureAwait(false);
            await InManagementAsync(async () =>
            {
                await transport.CallAsync("start", new { }, token).ConfigureAwait(false);
                await transport.CallAsync("refresh", new { }, token).ConfigureAwait(false);
                await SynchronizeAsync(token).ConfigureAwait(false);
            }, token).ConfigureAwait(false);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            await ReportRuntimeErrorAsync(error).ConfigureAwait(false);
            throw;
        }
    }, cancellationToken);

    public async Task<FilmCatSource> ImportLocalAsync(string name, string filePath,
        CancellationToken cancellationToken = default)
    {
        CatSourceSettings.ValidateSource(name, "local", null);
        var input = await CatSourceSettings.SelectLocalAsync(filePath, cancellationToken).ConfigureAwait(false);
        var configured = await settings.ReadAsync(cancellationToken).ConfigureAwait(false);
        string id = configured.FirstOrDefault(row => row.SourceType == "local" && row.LocalHash == input.Hash)?.InstallationId
            ?? Guid.NewGuid().ToString("N");
        return await SaveCatConfigurationAsync(id, token => settings.ImportAsync(
            new(id, name.Trim(), "local", null, input.Path, input.Hash, true, 1), token),
            cancellationToken, restoreDeleted: true).ConfigureAwait(false);
    }

    public async Task<FilmCatSource> ImportNetworkAsync(string name, string sourceUrl,
        CancellationToken cancellationToken = default)
    {
        CatSourceSettings.ValidateSource(name, "network", sourceUrl);
        string url = CatSourceSettings.NormalizeSourceUrl(sourceUrl);
        var configured = await settings.ReadAsync(cancellationToken).ConfigureAwait(false);
        string id = configured.FirstOrDefault(row => row.SourceType == "network" &&
            CatSourceSettings.NormalizeSourceUrl(row.SourceUrl!) == url)?.InstallationId ?? Guid.NewGuid().ToString("N");
        return await SaveCatConfigurationAsync(id, token => settings.ImportAsync(
            new(id, name.Trim(), "network", url, null, null, true, 1), token), cancellationToken,
            restoreDeleted: true).ConfigureAwait(false);
    }

    public async Task<FilmCatSource> EditCatAsync(string installationId, string name, string sourceType,
        string? sourceUrl, string? localPath, CancellationToken cancellationToken = default)
    {
        CatSourceSettings.ValidateSource(name, sourceType, sourceType == "network" ? sourceUrl : null);
        (string Path, string Hash)? input = sourceType != "local" || localPath is null ? null :
            await CatSourceSettings.SelectLocalAsync(localPath, cancellationToken).ConfigureAwait(false);
        return await SaveCatConfigurationAsync(installationId,
            token => settings.EditAsync(installationId, name.Trim(), sourceType, sourceUrl, input, token),
            cancellationToken).ConfigureAwait(false);
    }

    public async Task<FilmCatSource> UpdateCatAsync(string installationId, string? filePath = null,
        CancellationToken cancellationToken = default)
    {
        var cat = await RunAsync(async token =>
        {
            FilmCatSource found = null!;
            await InStateAsync(async ct =>
            {
                await LoadAsync(ct).ConfigureAwait(false);
                found = FindCat(installationId);
            }, token).ConfigureAwait(false);
            return found;
        }, cancellationToken).ConfigureAwait(false);
        if (cat.SourceType == "local")
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(filePath);
            return await EditCatAsync(installationId, cat.Name, "local", null, filePath, cancellationToken).ConfigureAwait(false);
        }
        if (filePath is not null) throw new ArgumentException("Network updates use the saved URL.", nameof(filePath));
        return await ManageAsync(installationId, token => transport.CallAsync("update", new { installationId }, token),
            cancellationToken).ConfigureAwait(false);
    }

    public Task<FilmCatSource> RestartCatAsync(string installationId, CancellationToken cancellationToken = default) =>
        ManageAsync(installationId, token => transport.CallAsync("restart", new { installationId }, token),
            cancellationToken, requireEnabled: true);

    public Task<FilmCatSource> EnableCatAsync(string installationId, bool enabled,
        CancellationToken cancellationToken = default) => SaveCatConfigurationAsync(installationId,
        token => settings.EnableAsync(installationId, enabled, token), cancellationToken);

    public Task DeleteCatAsync(string installationId, CancellationToken cancellationToken = default) =>
        RunAsync(async token =>
        {
            RuntimeSettingsChange change = null!;
            await InStateAsync(async ct =>
            {
                await LoadAsync(ct).ConfigureAwait(false);
                var configured = await settings.RemoveAsync(installationId, ct)
                    .ConfigureAwait(false);
                ApplyConfiguration(configured);
                change = RuntimeSettingsChange.CatSources(sections: ["scripts"], scripts: [installationId]);
            }, token).ConfigureAwait(false);
            await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        }, cancellationToken);

    public Task DeleteVideoAsync(FilmSourceKey key, CancellationToken cancellationToken = default) =>
        RunAsync(token => InStateAndNotifyAsync(async ct =>
        {
            await LoadAsync(ct).ConfigureAwait(false);
            FindVideo(key);
            InvalidateProbe(key);
            var deleted = document.Deleted.ToHashSet();
            deleted.Add(key);
            return await CommitAsync(Cats, Sorted(Videos.Where(video => video.Key != key)), deleted, ct,
                "remove", [key]).ConfigureAwait(false);
        }, token), cancellationToken);

    public Task SaveVideoOptionsAsync(FilmSourceKey key, FilmVideoOptions options, int? order = null,
        CancellationToken cancellationToken = default) => RunAsync(token => InStateAndNotifyAsync(async ct =>
    {
        ArgumentNullException.ThrowIfNull(options);
        await LoadAsync(ct).ConfigureAwait(false);
        FindVideo(key);
        var videos = Videos.Select(video => video.Key == key ? video with { Options = options, Order = order ?? video.Order } :
            options.AggregateImages && video.Options.AggregateImages
                ? video with { Options = video.Options with { AggregateImages = false } } : video)
            .OrderBy(video => video.Order).ThenBy(video => order is not null && video.Key == key ? 0 : 1).ToArray();
        return await CommitAsync(Cats, videos, document.Deleted, ct, "upsert",
            ChangedVideoKeys(Videos, videos)).ConfigureAwait(false);
    }, token), cancellationToken);

    public Task ReorderVideosAsync(IReadOnlyList<FilmSourceKey> order, CancellationToken cancellationToken = default)
    {
        var keys = order.ToArray();
        return RunAsync(token => InStateAndNotifyAsync(async ct =>
        {
            await LoadAsync(ct).ConfigureAwait(false);
            var byKey = Videos.ToDictionary(video => video.Key);
            if (keys.Length != byKey.Count || keys.Distinct().Count() != keys.Length ||
                keys.Any(key => !byKey.ContainsKey(key))) throw new FilmSourceException("STORAGE_CONFLICT");
            if (keys.SequenceEqual(Videos.Select(video => video.Key))) return null;
            var reordered = keys.Select((key, index) => byKey[key] with { Order = index }).ToArray();
            return await CommitAsync(Cats, reordered, document.Deleted, ct, "reorder",
                ChangedVideoKeys(Videos, reordered)).ConfigureAwait(false);
        }, token), cancellationToken);
    }

    public Task<FilmSourceDetection> DetectAsync(FilmSourceKey key, CancellationToken cancellationToken = default) =>
        RunAsync(async token =>
        {
            FilmCatSource cat = null!;
            FilmVideoSource video = null!;
            using var probe = CancellationTokenSource.CreateLinkedTokenSource(token);
            await InStateAsync(async ct =>
            {
                await LoadAsync(ct).ConfigureAwait(false);
                video = FindVideo(key);
                cat = FindCat(key.InstallationId);
                if (!cat.Enabled) throw new FilmSourceException("DISABLED");
                if (changingCats.Contains(cat.InstallationId)) throw new FilmSourceException("BUSY");
                if (!cat.CanDetect) throw new FilmSourceException("NOT_READY");
                InvalidateProbe(key);
                probes[key] = probe;
            }, token).ConfigureAwait(false);
            try
            {
                var result = await new FilmSourceProbe(transport, cat, video)
                    .RunAsync(probe.Token).ConfigureAwait(false);
                await InStateAndNotifyAsync(async ct =>
                {
                    probe.Token.ThrowIfCancellationRequested();
                    var current = FindCat(key.InstallationId);
                    if (!probes.TryGetValue(key, out var running) || running != probe ||
                        !current.CanDetect || current.Generation != cat.Generation ||
                        !Videos.Any(item => item.Key == key)) throw new OperationCanceledException(probe.Token);
                    return await CommitAsync(Cats, Videos.Select(item => item.Key == key
                        ? item with { Detection = result } : item), document.Deleted, ct).ConfigureAwait(false);
                }, probe.Token).ConfigureAwait(false);
                return result;
            }
            finally
            {
                await stateGate.WaitAsync().ConfigureAwait(false);
                try { if (probes.TryGetValue(key, out var current) && current == probe) probes.Remove(key); }
                finally { stateGate.Release(); }
            }
        }, cancellationToken);

    private Task<FilmCatSource> ManageAsync(string id, Func<CancellationToken, Task<JsonElement>> operation,
        CancellationToken cancellationToken, bool requireEnabled = false)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(id);
        return RunAsync(async token =>
        {
            FilmCatSource? result = null;
            await InManagementAsync(async () =>
                {
                    await InitializeCoreAsync(token).ConfigureAwait(false);
                    await InStateAsync(_ =>
                    {
                        var cat = FindCat(id);
                        if (requireEnabled && !cat.Enabled) throw new FilmSourceException("DISABLED");
                        InvalidateCat(id);
                        changingCats.Add(id);
                        return Task.CompletedTask;
                    }, token).ConfigureAwait(false);
                    try
                    {
                        try { await operation(token).ConfigureAwait(false); }
                        catch (FilmSourceException)
                        {
                            // Failed management may have persisted updateState/updateError in Node.
                            await ReconcileManagementFailureOnceAsync(id).ConfigureAwait(false);
                            throw;
                        }
                        await SynchronizeAsync(token).ConfigureAwait(false);
                        result = FindCat(id);
                    }
                    catch (Exception error) when (error is OperationCanceledException or BridgeException or StorageException)
                    {
                        await ReconcileManagementFailureOnceAsync(id).ConfigureAwait(false);
                        throw;
                    }
                    finally { await EndCatChangeAsync(id).ConfigureAwait(false); }
                }, token).ConfigureAwait(false);
            return result!;
        }, cancellationToken);
    }

    private FilmCatSource FindCat(string id) => Cats.FirstOrDefault(cat => cat.InstallationId == id)
        ?? throw new FilmSourceException("NOT_FOUND");
    private FilmVideoSource FindVideo(FilmSourceKey key) => Videos.FirstOrDefault(video => video.Key == key)
        ?? throw new FilmSourceException("NOT_FOUND");
    private void InvalidateCat(string id)
    {
        foreach (var key in probes.Keys.Where(key => key.InstallationId == id).ToArray()) InvalidateProbe(key);
    }
    private void InvalidateProbe(FilmSourceKey key)
    {
        if (probes.Remove(key, out var probe)) probe.Cancel();
    }

    private async Task InStateAsync(Func<CancellationToken, Task> action, CancellationToken token)
    {
        await stateGate.WaitAsync(token).ConfigureAwait(false);
        var before = snapshot;
        try { token.ThrowIfCancellationRequested(); await action(token).ConfigureAwait(false); }
        finally
        {
            stateGate.Release();
            if (!ReferenceEquals(before, snapshot)) Changed?.Invoke(this, EventArgs.Empty);
        }
    }

    private async Task InManagementAsync(Func<Task> action, CancellationToken token)
    {
        await managementGate.WaitAsync(token).ConfigureAwait(false);
        try { await action().ConfigureAwait(false); }
        finally { managementGate.Release(); }
    }

    private Task RunAsync(Func<CancellationToken, Task> action, CancellationToken token) =>
        RunAsync(async ct => { await action(ct).ConfigureAwait(false); return true; }, token);

    private Task<T> RunAsync<T>(Func<CancellationToken, Task<T>> action, CancellationToken token)
    {
        lock (lifecycle)
        {
            ObjectDisposedException.ThrowIf(closed, this);
            if (preparing) throw new FilmSourceException("SHUTTING_DOWN");
            active++;
            return ExecuteRunAsync(action, token);
        }
    }

    private async Task<T> ExecuteRunAsync<T>(Func<CancellationToken, Task<T>> action, CancellationToken token)
    {
        try
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token, pending.Token);
            linked.Token.ThrowIfCancellationRequested();
            return await action(linked.Token).ConfigureAwait(false);
        }
        finally
        {
            lock (lifecycle)
            {
                if (--active == 0)
                {
                    if (closed) drained.TrySetResult();
                    preparationDrained?.TrySetResult();
                    preparationDrained = null;
                }
            }
        }
    }

    public Task PrepareShutdownAsync(CancellationToken cancellationToken = default)
    {
        Task prepare;
        lock (lifecycle)
        {
            ObjectDisposedException.ThrowIf(closed, this);
            prepare = PrepareLocked();
        }
        return cancellationToken.CanBeCanceled ? prepare.WaitAsync(cancellationToken) : prepare;
    }

    private Task PrepareLocked()
    {
        if (preparation is not null) return preparation;
        preparing = true;
        Task drain = Task.CompletedTask;
        if (active > 0)
        {
            preparationDrained ??= new(TaskCreationOptions.RunContinuationsAsynchronously);
            drain = preparationDrained.Task;
        }
        return preparation = DrainPreparationAsync(pending.CancelAsync(), drain);

        static async Task DrainPreparationAsync(Task cancellation, Task work)
        {
            try { await cancellation.ConfigureAwait(false); }
            catch (AggregateException) { /* Callback errors must not skip physical drain. */ }
            await work.ConfigureAwait(false);
        }
    }

    public ValueTask DisposeAsync()
    {
        Task? prepare;
        lock (lifecycle)
        {
            if (closing is not null) return new(closing);
            closed = true;
            prepare = preparation;
            if (active == 0) drained.TrySetResult();
            closing = CloseAsync(prepare);
            return new(closing);
        }
        async Task CloseAsync(Task? pendingPreparation)
        {
            await lifetime.CancelAsync().ConfigureAwait(false);
            if (pendingPreparation is not null) await pendingPreparation.ConfigureAwait(false);
            await drained.Task.ConfigureAwait(false);
            lifetime.Dispose();
            pending.Dispose();
            managementGate.Dispose();
            stateGate.Dispose();
            Changed = null;
        }
    }

    private sealed record Snapshot(IReadOnlyList<FilmCatSource> Cats, IReadOnlyList<FilmVideoSource> Videos);

    public Task<(JsonObject Cat, JsonObject VideoSources)> ExportTransferJsonAsync(CancellationToken cancellationToken = default) =>
        RunAsync(async token =>
        {
            JsonObject cat = null!, videoSources = null!;
            await InStateAsync(async ct =>
            {
                await LoadAsync(ct).ConfigureAwait(false);
                var state = await CatSourceSettingsStore.ReadOrEmptyAsync(database, ct).ConfigureAwait(false);
                var providers = await settings.ReadPanInterceptionAsync(ct).ConfigureAwait(false);
                var scripts = state.Scripts.Where(s => s.SourceType == "network" && !string.IsNullOrWhiteSpace(s.SourceUrl)).ToArray();
                var ids = scripts.Select(s => s.InstallationId).ToHashSet(StringComparer.Ordinal);
                var providersJson = new JsonObject(); foreach (var (key, enabled) in providers) providersJson[key] = enabled;
                var mappingsJson = new JsonArray(); foreach (var m in state.Mappings) mappingsJson.Add(new JsonObject { ["provider"] = m.Provider, ["aliases"] = ToJsonArray(m.Aliases) });
                var scriptsJson = new JsonArray(); foreach (var script in scripts) scriptsJson.Add(new JsonObject { ["installationId"] = script.InstallationId, ["name"] = script.Name, ["sourceUrl"] = script.SourceUrl, ["enabled"] = script.Enabled, ["inputRevision"] = script.InputRevision });
                cat = new JsonObject { ["port"] = state.Port, ["providers"] = providersJson, ["mappings"] = mappingsJson, ["scripts"] = scriptsJson };
                var videos = new JsonArray();
                foreach (var v in document.Videos.Where(v => ids.Contains(v.Key.InstallationId)).OrderBy(v => v.Order))
                {
                    var methods = new JsonObject(); foreach (var (key, value) in v.Methods) methods[key] = value;
                    JsonObject? detection = null;
                    if (v.Detection is { } det)
                    {
                        var steps = new JsonArray(); foreach (var st in det.Steps) steps.Add(new JsonObject { ["operation"] = st.Operation, ["state"] = st.State, ["error"] = st.Error });
                        detection = new JsonObject { ["result"] = det.Result, ["checkedAt"] = det.CheckedAt, ["playbackResolved"] = det.PlaybackResolved, ["steps"] = steps };
                    }
                    videos.Add(new JsonObject { ["installationId"] = v.Key.InstallationId, ["siteKey"] = v.Key.SiteKey, ["name"] = v.Name, ["api"] = v.Api, ["order"] = v.Order, ["enabled"] = v.Options.Enabled, ["homeVisible"] = v.Options.HomeVisible, ["searchEnabled"] = v.Options.SearchEnabled, ["aggregateImages"] = v.Options.AggregateImages, ["actions"] = ToJsonArray(v.Actions), ["methods"] = methods, ["detection"] = detection });
                }
                var deleted = new JsonArray(); foreach (var d in document.Deleted.Where(d => ids.Contains(d.InstallationId))) deleted.Add(new JsonObject { ["installationId"] = d.InstallationId, ["siteKey"] = d.SiteKey });
                videoSources = new JsonObject { ["videos"] = videos, ["deleted"] = deleted };
            }, token).ConfigureAwait(false);
            return (cat, videoSources);
        }, cancellationToken);

    private Task ReplaceCatSettingsAsync(
        int? port,
        IReadOnlyDictionary<string, bool>? providers,
        IReadOnlyList<CatProviderMapping>? mappings,
        IReadOnlyList<CatSourceConfiguration>? scripts,
        CancellationToken cancellationToken = default) =>
        RunAsync(async token =>
        {
            RuntimeSettingsChange? change = null;
            await InStateAsync(async ct =>
            {
                await LoadAsync(ct).ConfigureAwait(false);
                var saved = await CatSourceSettingsStore.UpdateAsync(database, current =>
                {
                    int nextPort = port is >= 0 and <= 65535 ? port.Value : current.Port;

                    IReadOnlyList<(string Provider, bool Enabled)> nextProviders = current.Providers;
                    if (providers is not null)
                    {
                        var list = new List<(string Provider, bool Enabled)>();
                        foreach (var descriptor in PanSettingsStore.Providers)
                        {
                            bool enabled = !providers.TryGetValue(descriptor.Provider, out bool flag) || flag;
                            list.Add((descriptor.Provider, enabled));
                        }
                        nextProviders = list;
                    }

                    IReadOnlyList<CatProviderMapping> nextMappings = current.Mappings;
                    if (mappings is not null)
                    {
                        var validMappings = new List<CatProviderMapping>();
                        foreach (var m in mappings)
                        {
                            if (PanSettingsStore.FindProvider(m.Provider) is null) continue;
                            var aliases = m.Aliases
                                .Where(a => !string.IsNullOrWhiteSpace(a) && !a.Any(char.IsControl))
                                .Select(a => a.Trim())
                                .Distinct(StringComparer.Ordinal)
                                .ToArray();
                            validMappings.Add(new CatProviderMapping(m.Provider, aliases));
                        }
                        nextMappings = validMappings;
                    }

                    IReadOnlyList<CatSourceConfiguration> nextScripts = current.Scripts;
                    if (scripts is not null)
                    {
                        var seenIds = new HashSet<string>(StringComparer.Ordinal);
                        var normalizedScripts = new List<CatSourceConfiguration>();
                        foreach (var item in scripts)
                        {
                            string name = (item.Name ?? "").Trim();
                            string url = (item.SourceUrl ?? "").Trim();
                            if (name.Length == 0 || name.Any(char.IsControl)) continue;
                            if (url.Length == 0 || url.Any(char.IsControl) ||
                                !Uri.TryCreate(url, UriKind.Absolute, out var uri) ||
                                uri.Scheme is not ("http" or "https"))
                                continue;
                            string id = !string.IsNullOrWhiteSpace(item.InstallationId) &&
                                        Regex.IsMatch(item.InstallationId, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z") &&
                                        !seenIds.Contains(item.InstallationId)
                                ? item.InstallationId
                                : Guid.NewGuid().ToString("N");
                            seenIds.Add(id);
                            long rev = item.InputRevision is >= 1 and <= BridgeCodec.MaximumSafeInteger ? item.InputRevision : 1;
                            normalizedScripts.Add(new CatSourceConfiguration(id, name, "network", url, null, null, item.Enabled, rev));
                        }
                        nextScripts = normalizedScripts;
                    }

                    var next = new CatSettingsState(nextPort, nextProviders, nextMappings, nextScripts);
                    change = CatSettingsChange(current, next);
                    return next;
                }, ct).ConfigureAwait(false);

                foreach (var key in probes.Keys.ToArray()) InvalidateProbe(key);
                ApplyConfiguration(saved.Scripts);
            }, token).ConfigureAwait(false);
            if (change is not null) await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        }, cancellationToken);

    private Task ReplaceVideoSourcesAsync(
        IReadOnlyList<FilmVideoSource>? importedVideos,
        IReadOnlyList<FilmSourceKey>? importedDeleted,
        CancellationToken cancellationToken = default) =>
        RunAsync(token => InStateAndNotifyAsync(async ct =>
        {
            await LoadAsync(ct).ConfigureAwait(false);
            var configured = await settings.ReadAsync(ct).ConfigureAwait(false);
            var validIds = configured.Select(c => c.InstallationId).ToHashSet(StringComparer.Ordinal);

            var deletedSet = importedDeleted is not null
                ? importedDeleted
                    .Where(k => validIds.Contains(k.InstallationId) && !string.IsNullOrWhiteSpace(k.SiteKey) && !k.SiteKey.Any(char.IsControl))
                    .ToHashSet()
                : document.Deleted.Where(k => validIds.Contains(k.InstallationId)).ToHashSet();

            IEnumerable<FilmCatSource> nextCats = Cats;
            IEnumerable<FilmVideoSource> nextVideos = Videos.Where(v => validIds.Contains(v.Key.InstallationId) && !deletedSet.Contains(v.Key));
            if (importedVideos is not null)
            {
                var seenKeys = new HashSet<FilmSourceKey>();
                var normalized = new List<FilmVideoSource>();
                bool hasAggregate = false;
                int index = 0;
                foreach (var v in importedVideos)
                {
                    if (!validIds.Contains(v.Key.InstallationId) || deletedSet.Contains(v.Key) ||
                        string.IsNullOrWhiteSpace(v.Key.SiteKey) || v.Key.SiteKey.Any(char.IsControl) ||
                        string.IsNullOrWhiteSpace(v.Name) || v.Api is null || !seenKeys.Add(v.Key))
                        continue;
                    bool agg = v.Options.AggregateImages && !hasAggregate;
                    if (agg) hasAggregate = true;
                    var opts = v.Options with { AggregateImages = agg };
                    var actions = v.Actions.Where(a => !string.IsNullOrWhiteSpace(a)).Distinct(StringComparer.Ordinal).ToArray();
                    var methods = new ReadOnlyDictionary<string, string>(
                        v.Methods.Where(kv => !string.IsNullOrWhiteSpace(kv.Key) && kv.Value is not null)
                            .ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.Ordinal));
                    normalized.Add(FreezeVideo(new FilmVideoSource(
                        v.Key, v.Name, v.Api, actions, methods, opts, v.Order >= 0 ? v.Order : index, v.Detection)));
                    index++;
                }
                nextVideos = Sorted(normalized);
            }

            return await CommitAsync(nextCats, nextVideos, deletedSet, ct).ConfigureAwait(false);
        }, token), cancellationToken);
    public async Task ImportCatTransferJsonAsync(JsonElement catEl, CancellationToken ct = default)
    {
        int? port = TryGetInt32(catEl, "port", out int p) && p is >= 0 and <= 65535 ? p : null;
        Dictionary<string, bool>? providers = null;
        if (TryGetObject(catEl, "providers", out var provEl))
        {
            providers = new Dictionary<string, bool>(StringComparer.Ordinal);
            foreach (var prop in provEl.EnumerateObject())
                if (prop.Value.ValueKind is JsonValueKind.True or JsonValueKind.False)
                    providers[prop.Name] = prop.Value.GetBoolean();
        }
        List<CatProviderMapping>? mappings = null;
        if (TryGetArray(catEl, "mappings", out var mapEl))
        {
            mappings = [];
            foreach (var item in mapEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object || !TryGetString(item, "provider", out var mProv)) continue;
                string[] aliases = TryGetStringArray(item, "aliases", out var al) ? al : [];
                mappings.Add(new CatProviderMapping(mProv, aliases));
            }
        }
        List<CatSourceConfiguration>? scripts = null;
        if (TryGetArray(catEl, "scripts", out var scrEl))
        {
            scripts = [];
            foreach (var item in scrEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                string url = TryGetString(item, "sourceUrl", out var u) ? u : "";
                if (string.IsNullOrWhiteSpace(url)) continue;
                string name = TryGetString(item, "name", out var n) && !string.IsNullOrWhiteSpace(n) ? n : url;
                string id = TryGetString(item, "installationId", out var inst) ? inst : "";
                bool enabled = !TryGetBool(item, "enabled", out bool en) || en;
                long rev = TryGetInt64(item, "inputRevision", out long r) && r >= 1 ? r : 1;
                scripts.Add(new CatSourceConfiguration(id, name, "network", url, null, null, enabled, rev));
            }
        }
        await ReplaceCatSettingsAsync(port, providers, mappings, scripts, ct);
    }
    public async Task ImportVideoSourcesTransferJsonAsync(JsonElement vsEl, CancellationToken ct = default)
    {
        List<FilmVideoSource>? videos = null;
        if (TryGetArray(vsEl, "videos", out var videosEl))
        {
            videos = [];
            int idx = 0;
            foreach (var item in videosEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object ||
                    !TryGetString(item, "installationId", out var id) ||
                    !TryGetString(item, "siteKey", out var siteKey) ||
                    !TryGetString(item, "name", out var name) ||
                    !TryGetString(item, "api", out var api)) continue;
                int order = TryGetInt32(item, "order", out int ord) && ord >= 0 ? ord : idx;
                bool en = !TryGetBool(item, "enabled", out bool bEn) || bEn;
                bool home = !TryGetBool(item, "homeVisible", out bool bHome) || bHome;
                bool search = !TryGetBool(item, "searchEnabled", out bool bSearch) || bSearch;
                bool agg = TryGetBool(item, "aggregateImages", out bool bAgg) && bAgg;
                string[] actions = TryGetStringArray(item, "actions", out var vAct) ? vAct : [];
                var methods = ReadStringDict(item, "methods");
                FilmSourceDetection? det = null;
                if (TryGetObject(item, "detection", out var detEl) &&
                    TryGetString(detEl, "result", out var dRes) &&
                    TryGetInt64(detEl, "checkedAt", out long dChk) &&
                    TryGetBool(detEl, "playbackResolved", out bool dPlay))
                {
                    var steps = new List<FilmSourceProbeStep>();
                    if (TryGetArray(detEl, "steps", out var stepsEl))
                    {
                        foreach (var stEl in stepsEl.EnumerateArray())
                        {
                            if (stEl.ValueKind == JsonValueKind.Object &&
                                TryGetString(stEl, "operation", out var op) &&
                                TryGetString(stEl, "state", out var stState))
                            {
                                TryGetString(stEl, "error", out var stErr);
                                steps.Add(new FilmSourceProbeStep(op, stState, stErr));
                            }
                        }
                    }
                    det = new FilmSourceDetection(dRes, dChk, dPlay, steps);
                }
                videos.Add(new FilmVideoSource(new FilmSourceKey(id, siteKey), name, api, actions, methods,
                    new FilmVideoOptions(en, home, search, agg), order, det));
                idx++;
            }
        }

        List<FilmSourceKey>? deleted = null;
        if (TryGetArray(vsEl, "deleted", out var delEl))
        {
            deleted = [];
            foreach (var item in delEl.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object &&
                    TryGetString(item, "installationId", out var id) &&
                    TryGetString(item, "siteKey", out var siteKey))
                    deleted.Add(new FilmSourceKey(id, siteKey));
            }
        }

        await ReplaceVideoSourcesAsync(videos, deleted, ct);
    }
}
