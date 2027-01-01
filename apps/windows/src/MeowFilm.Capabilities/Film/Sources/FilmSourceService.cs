using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.RegularExpressions;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;
using MeowFilm.Core.Debug;
using MeowFilm.Core;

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
    internal bool IsLoaded => initialized;
    internal IReadOnlyDictionary<string, bool>? CachedPanInterception { get; private set; }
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
        RunAsync(async token => CachedPanInterception = await settings.ReadPanInterceptionAsync(token).ConfigureAwait(false), cancellationToken);

    internal async Task PreloadPanInterceptionAsync(CancellationToken ct) =>
        CachedPanInterception = await settings.ReadPanInterceptionAsync(ct).ConfigureAwait(false);

    private IReadOnlyList<FilmVideoSource> EnsureBuiltinDouban(IEnumerable<FilmVideoSource> videos)
    {
        var list = videos.ToList();
        int index = list.FindIndex(video => video.IsBuiltin);
        if (index < 0)
        {
            var current = snapshot.Videos.FirstOrDefault(video => video.IsBuiltin);
            if (current is null)
                current = new(FilmSourceKey.BuiltinDouban, "豆瓣首页", "builtin:douban", ["home", "category"],
                    new ReadOnlyDictionary<string, string>(new Dictionary<string, string>()),
                    new FilmVideoOptions(Enabled: true, HomeVisible: true, SearchEnabled: false, AggregateImages: false), 0);
            list.Insert(Math.Clamp(current.Order, 0, list.Count), current);
            return list.Select((video, order) => video with { Order = order }).ToArray();
        }
        var source = list[index];
        list[index] = source with { Name = "豆瓣首页", Api = "builtin:douban", Actions = ["home", "category"],
            Options = source.Options with { SearchEnabled = false, AggregateImages = false }, Detection = null };
        return list;
    }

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
        CachedPanInterception = saved;
        if (change is not null) await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        return saved;
    }, cancellationToken);

    public async Task<IReadOnlyList<FilmVideoSource>> SetVideosEnabledAsync(string? installationId, IReadOnlySet<string>? onlySiteKeys,
        IReadOnlySet<string>? enableSiteKeys, IReadOnlySet<string>? disableSiteKeys, CancellationToken cancellationToken = default)
    {
        IReadOnlyList<FilmVideoSource> result = [];
        await MutateSourcesAsync(() =>
        {
            var scoped = Videos.Where(video => installationId is null || video.Key.InstallationId == installationId).ToArray();
            if (scoped.Length == 0) throw new FilmSourceException("NOT_FOUND", "No film video sources found for installation.");
            var keys = scoped.Select(video => video.Key.SiteKey).ToHashSet(StringComparer.Ordinal);
            foreach (var requested in new[] { onlySiteKeys, enableSiteKeys, disableSiteKeys }.OfType<IReadOnlySet<string>>())
                foreach (string key in requested)
                    if (!keys.Contains(key)) throw new FilmSourceException("NOT_FOUND", $"Unknown siteKey: {key}");
            var videos = Videos.Select(video =>
            {
                if (installationId is not null && video.Key.InstallationId != installationId) return video;
                bool enabled = onlySiteKeys?.Contains(video.Key.SiteKey) ?? video.Options.Enabled;
                if (enableSiteKeys?.Contains(video.Key.SiteKey) == true) enabled = true;
                if (disableSiteKeys?.Contains(video.Key.SiteKey) == true) enabled = false;
                return video.WithOptions(video.Options with { Enabled = enabled });
            }).ToArray();
            result = videos.Where(video => installationId is null || video.Key.InstallationId == installationId).ToArray();
            return new(videos, document.Deleted, "upsert", Videos.Where((video, index) => video.Options != videos[index].Options).Select(video => video.Key).ToArray());
        }, cancellationToken).ConfigureAwait(false);
        return result;
    }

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
                await CommitAsync(Cats, Videos.Where(v => v.Key.InstallationId != installationId),
                    document.Deleted.Where(k => k.InstallationId != installationId), ct).ConfigureAwait(false);
                change = RuntimeSettingsChange.CatSources(sections: ["scripts"], scripts: [installationId]);
            }, token).ConfigureAwait(false);
            await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        }, cancellationToken);

    private sealed record SourceMutation(IEnumerable<FilmVideoSource> Videos, IEnumerable<FilmSourceKey> Deleted,
        string? Action = null, IReadOnlyList<FilmSourceKey>? Keys = null);

    private Task MutateSourcesAsync(Func<SourceMutation?> mutate, CancellationToken cancellationToken) =>
        RunAsync(token => InStateAndNotifyAsync(async ct =>
        {
            await LoadAsync(ct).ConfigureAwait(false);
            var next = mutate();
            return next is null ? null : await CommitAsync(Cats, next.Videos, next.Deleted, ct, next.Action, next.Keys).ConfigureAwait(false);
        }, token), cancellationToken);

    public Task DeleteVideoAsync(FilmSourceKey key, CancellationToken cancellationToken = default) =>
        MutateSourcesAsync(() =>
        {
            if (key.IsBuiltin) throw new FilmSourceException("INVALID_ARGUMENT");
            FindVideo(key); InvalidateProbe(key);
            return new(Sorted(Videos.Where(video => video.Key != key)), document.Deleted.Append(key).Distinct(), "remove", [key]);
        }, cancellationToken);

    public Task SaveVideoOptionsAsync(FilmSourceKey key, FilmVideoOptions options, int? order = null,
        CancellationToken cancellationToken = default) => MutateSourcesAsync(() =>
    {
        ArgumentNullException.ThrowIfNull(options);
        var current = FindVideo(key);
        var saved = current.WithOptions(options) with { Order = order ?? current.Order };
        var videos = Videos.Select(video => video.Key == key ? saved :
            saved.Options.AggregateImages && video.Options.AggregateImages
                ? video with { Options = video.Options with { AggregateImages = false } } : video)
            .OrderBy(video => video.Order).ThenBy(video => order is not null && video.Key == key ? 0 : 1).ToArray();
        return new(videos, document.Deleted, "upsert", ChangedVideoKeys(Videos, videos));
    }, cancellationToken);

    public Task ReorderVideosAsync(IReadOnlyList<FilmSourceKey> order, CancellationToken cancellationToken = default)
    {
        var keys = order.ToArray();
        return MutateSourcesAsync(() =>
        {
            var byKey = Videos.ToDictionary(video => video.Key);
            if (keys.Length != byKey.Count || keys.Distinct().Count() != keys.Length || keys.Any(key => !byKey.ContainsKey(key)))
                throw new FilmSourceException("STORAGE_CONFLICT");
            if (keys.SequenceEqual(Videos.Select(video => video.Key))) return null;
            var videos = keys.Select((key, index) => byKey[key] with { Order = index }).ToArray();
            return new(videos, document.Deleted, "reorder", ChangedVideoKeys(Videos, videos));
        }, cancellationToken);
    }

    public Task ReorderHomeVideosAsync(IReadOnlyList<FilmSourceKey> homeOrder, CancellationToken ct = default)
    {
        var keys = homeOrder.ToArray();
        return MutateSourcesAsync(() =>
        {
            var active = Videos.Where(video => video.Options.Enabled && video.Options.HomeVisible).OrderBy(video => video.Order).ToArray();
            if (keys.Length != active.Length || keys.Distinct().Count() != keys.Length ||
                !keys.ToHashSet().SetEquals(active.Select(video => video.Key)))
                throw new FilmSourceException("STORAGE_CONFLICT");
            var reordered = keys.Select(key => Videos.Single(video => video.Key == key)).ToArray();
            var slots = Videos.Select((video, index) => (video, index))
                .Where(item => item.video.Options.Enabled && item.video.Options.HomeVisible).Select(item => item.index).ToArray();
            var next = Videos.ToArray();
            for (int i = 0; i < slots.Length; i++) next[slots[i]] = reordered[i];
            var normalized = next.Select((video, index) => video with { Order = index }).ToArray();
            if (Videos.SequenceEqual(normalized)) return null;
            return new(normalized, document.Deleted, "reorder", ChangedVideoKeys(Videos, normalized));
        }, ct);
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
                if (key.IsBuiltin) throw new FilmSourceException("INVALID_ARGUMENT");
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
                        ? item.WithDetection(result) : item), document.Deleted, ct).ConfigureAwait(false);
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

    private static void RecordTransferDiff<TKey, TItem>(SettingsTransferGroupResult group,
        IEnumerable<TItem> before, IEnumerable<TItem> after, Func<TItem, TKey> keyOf,
        Func<TItem, TItem, bool> equal, bool explicitlyCleared = false, bool ordered = false) where TKey : notnull
    {
        var previous = before.ToArray();
        var saved = after.ToArray();
        var plan = SettingsTransferListPlanner.Plan(saved.Length == 0, saved, 0, previous.ToDictionary(keyOf), keyOf, equal);
        group.Applied += plan.Applied;
        group.Removed += plan.Removed;
        group.Unchanged += plan.Unchanged;
        group.ExplicitlyCleared |= explicitlyCleared && plan.ExplicitlyCleared;
        if (ordered && plan.Unchanged > 1)
        {
            // Compare relative order without counting shifts caused by insertions or removals.
            var unchanged = plan.UnchangedItems.Select(keyOf).ToHashSet();
            int reordered = previous.Select(keyOf).Where(unchanged.Contains).Zip(plan.UnchangedItems.Select(keyOf))
                .Count(pair => !EqualityComparer<TKey>.Default.Equals(pair.First, pair.Second));
            group.Applied += reordered;
            group.Unchanged -= reordered;
        }
    }

    private static IEnumerable<(string Provider, int Occurrence, IReadOnlyList<string> Aliases)> MappingEntries(
        IReadOnlyList<CatProviderMapping> mappings)
    {
        var occurrences = new Dictionary<string, int>(StringComparer.Ordinal);
        foreach (var mapping in mappings)
        {
            int occurrence = occurrences.GetValueOrDefault(mapping.Provider);
            occurrences[mapping.Provider] = occurrence + 1;
            yield return (mapping.Provider, occurrence, mapping.Aliases);
        }
    }

    private Task ReplaceCatSettingsAsync(
        SettingsTransferGroupResult group,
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
                CatSettingsState before = null!;
                var saved = await CatSourceSettingsStore.UpdateAsync(database, current =>
                {
                    before = current;
                    int nextPort = port is >= 0 and <= 65535 ? port.Value : current.Port;

                    IReadOnlyList<(string Provider, bool Enabled)> nextProviders = current.Providers;
                    if (providers is not null)
                    {
                        var list = new List<(string Provider, bool Enabled)>();
                        foreach (var descriptor in PanSettingsStore.Providers)
                        {
                            bool enabled = providers.TryGetValue(descriptor.Provider, out bool flag)
                                ? flag : current.Providers.FirstOrDefault(item => item.Provider == descriptor.Provider).Enabled;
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
                        var seenIds = new HashSet<string>(current.Scripts.Where(x => x.SourceType == "local").Select(x => x.InstallationId), StringComparer.Ordinal);
                        var normalizedScripts = current.Scripts.Where(x => x.SourceType == "local").ToList();
                        foreach (var item in scripts)
                        {
                            string name = (item.Name ?? "").Trim();
                            string url = (item.SourceUrl ?? "").Trim();
                            if (name.Length == 0 || name.Any(char.IsControl)) throw new FilmSourceException("INVALID_ARGUMENT");
                            if (url.Length == 0 || url.Any(char.IsControl) ||
                                !Uri.TryCreate(url, UriKind.Absolute, out var uri) ||
                                uri.Scheme is not ("http" or "https")) throw new FilmSourceException("INVALID_ARGUMENT");
                            if (string.IsNullOrWhiteSpace(item.InstallationId) ||
                                !Regex.IsMatch(item.InstallationId, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z") || !seenIds.Add(item.InstallationId))
                                throw new FilmSourceException("INVALID_ARGUMENT");
                            string id = item.InstallationId;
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

                if (before.Port != saved.Port) group.Applied++;
                if (providers is not null)
                    RecordTransferDiff(group, before.Providers, saved.Providers, item => item.Provider,
                        (a, b) => a.Enabled == b.Enabled);
                if (mappings is not null)
                    RecordTransferDiff(group, MappingEntries(before.Mappings), MappingEntries(saved.Mappings),
                        item => (item.Provider, item.Occurrence), (a, b) => a.Aliases.SequenceEqual(b.Aliases),
                        mappings.Count == 0, ordered: true);
                if (scripts is not null)
                    RecordTransferDiff(group, before.Scripts.Where(item => item.SourceType == "network"),
                        saved.Scripts.Where(item => item.SourceType == "network"), item => item.InstallationId,
                        (a, b) => a == b, scripts.Count == 0, ordered: true);

                foreach (var key in probes.Keys.ToArray()) InvalidateProbe(key);
                ApplyConfiguration(saved.Scripts);
            }, token).ConfigureAwait(false);
            if (change is not null) await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        }, cancellationToken);

    private Task ReplaceVideoSourcesAsync(
        SettingsTransferGroupResult group,
        IReadOnlyList<FilmVideoSource>? importedVideos,
        IReadOnlyList<FilmSourceKey>? importedDeleted,
        CancellationToken cancellationToken = default) =>
        RunAsync(token => InStateAndNotifyAsync(async ct =>
        {
            await LoadAsync(ct).ConfigureAwait(false);
            var configured = await settings.ReadAsync(ct).ConfigureAwait(false);
            var networkIds = configured.Where(c => c.SourceType == "network").Select(c => c.InstallationId).ToHashSet(StringComparer.Ordinal);
            var localDeleted = document.Deleted.Where(key => !networkIds.Contains(key.InstallationId)).ToHashSet();
            var validIds = networkIds;

            var deletedSet = importedDeleted is not null
                ? importedDeleted
                    .Where(k => validIds.Contains(k.InstallationId) && !string.IsNullOrWhiteSpace(k.SiteKey) && !k.SiteKey.Any(char.IsControl))
                    .ToHashSet()
                : document.Deleted.Where(k => validIds.Contains(k.InstallationId)).ToHashSet();

            IEnumerable<FilmCatSource> nextCats = Cats;
            IEnumerable<FilmVideoSource> nextVideos = Videos.Where(v => v.IsBuiltin ||
                !networkIds.Contains(v.Key.InstallationId) || !deletedSet.Contains(v.Key));
            if (importedVideos is not null)
            {
                var seenKeys = new HashSet<FilmSourceKey>();
                var normalized = new List<FilmVideoSource>();
                bool hasAggregate = Videos.Any(v => !networkIds.Contains(v.Key.InstallationId) && v.AllowsAggregateImages && v.Options.AggregateImages);
                int index = 0;
                foreach (var v in importedVideos)
                {
                    if (!validIds.Contains(v.Key.InstallationId) || deletedSet.Contains(v.Key) ||
                        string.IsNullOrWhiteSpace(v.Key.SiteKey) || v.Key.SiteKey.Any(char.IsControl) ||
                        string.IsNullOrWhiteSpace(v.Name) || v.Api is null || !seenKeys.Add(v.Key))
                        continue;
                    bool agg = v.AllowsAggregateImages && v.Options.AggregateImages && !hasAggregate;
                    if (agg) hasAggregate = true;
                    var opts = v.WithOptions(v.Options with { AggregateImages = agg }).Options;
                    var actions = v.Actions.Where(a => !string.IsNullOrWhiteSpace(a)).Distinct(StringComparer.Ordinal).ToArray();
                    var methods = new ReadOnlyDictionary<string, string>(
                        v.Methods.Where(kv => !string.IsNullOrWhiteSpace(kv.Key) && kv.Value is not null)
                            .ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.Ordinal));
                    normalized.Add(FreezeVideo(new FilmVideoSource(
                        v.Key, v.Name, v.Api, actions, methods, opts, v.Order >= 0 ? v.Order : index, v.Detection)));
                    index++;
                }
                var preserved = Videos.Where(v => v.IsBuiltin || !networkIds.Contains(v.Key.InstallationId));
                nextVideos = Sorted(preserved.Concat(normalized));
            }

            var before = document;
            var change = await CommitAsync(nextCats, nextVideos, localDeleted.Concat(deletedSet).ToHashSet(), ct).ConfigureAwait(false);
            bool NetworkKey(FilmSourceKey key) => !key.IsBuiltin && networkIds.Contains(key.InstallationId);
            bool NetworkVideo(FilmVideoSource video) => NetworkKey(video.Key);
            RecordTransferDiff(group, before.Videos.Where(NetworkVideo), document.Videos.Where(NetworkVideo),
                video => video.Key, (a, b) => FilmSourceStore.StateEquals(new([a], []), new([b], [])),
                importedVideos is { Count: 0 }, ordered: true);
            RecordTransferDiff(group, before.Deleted.Where(NetworkKey), document.Deleted.Where(NetworkKey),
                key => key, (a, b) => a == b, importedDeleted is { Count: 0 });
            return change;
        }, token), cancellationToken);
    public async Task<SettingsTransferReceipt> ImportCatTransferJsonAsync(JsonElement catEl, CancellationToken ct = default)
    {
        var existingCatSettings = await CatSourceSettingsStore.ReadOrEmptyAsync(database, ct).ConfigureAwait(false);
        var group = new SettingsTransferGroupResult("film", "cat");
        foreach (var (key, kind) in new[] { ("providers", JsonValueKind.Object), ("mappings", JsonValueKind.Array), ("scripts", JsonValueKind.Array) })
            if (catEl.TryGetProperty(key, out var raw) && raw.ValueKind is not (JsonValueKind.Null) && raw.ValueKind != kind) group.AddUnadopted("invalid_" + key);
        int? port = TryGetInt32(catEl, "port", out int p) && p is >= 0 and <= 65535 ? p : null;
        if (catEl.TryGetProperty("port", out _) && port is null) group.AddUnadopted("invalid_port");
        Dictionary<string, bool>? providers = null;
        if (TryGetObject(catEl, "providers", out var provEl))
        {
            providers = new Dictionary<string, bool>(StringComparer.Ordinal);
            foreach (var prop in provEl.EnumerateObject())
                if (PanSettingsStore.FindProvider(prop.Name) is not null && prop.Value.ValueKind is JsonValueKind.True or JsonValueKind.False)
                    providers[prop.Name] = prop.Value.GetBoolean();
                else group.AddUnadopted("invalid_provider");
        }
        List<CatProviderMapping>? mappings = null;
        int mappingInvalid = 0;
        if (TryGetArray(catEl, "mappings", out var mapEl))
        {
            mappings = [];
            foreach (var item in mapEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object || !TryGetString(item, "provider", out var mProv) || PanSettingsStore.FindProvider(mProv) is null) { mappingInvalid++; group.AddUnadopted("invalid_mapping"); continue; }
                string[] aliases = TryGetStringArray(item, "aliases", out var al) ? al : [];
                mappings.Add(new CatProviderMapping(mProv, aliases));
            }
            if (mapEl.GetArrayLength() > 0 && mappingInvalid > 0)
            {
                if (mappings.Count == 0) mappings = null;
                else
                {
                    var incoming = existingCatSettings.Mappings.ToDictionary(value => value.Provider, StringComparer.Ordinal);
                    foreach (var item in mappings) incoming[item.Provider] = item;
                    mappings = incoming.Values.ToList();
                }
            }
        }
        List<CatSourceConfiguration>? scripts = null;
        int scriptInvalid = 0;
        if (TryGetArray(catEl, "scripts", out var scrEl))
        {
            scripts = [];
            foreach (var item in scrEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) { scriptInvalid++; group.AddUnadopted("invalid_script"); continue; }
                string url = TryGetString(item, "sourceUrl", out var u) ? u : "";
                if (string.IsNullOrWhiteSpace(url) || !Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") || !string.IsNullOrEmpty(uri.UserInfo)) { scriptInvalid++; group.AddUnadopted("invalid_script"); continue; }
                string name = TryGetString(item, "name", out var n) && !string.IsNullOrWhiteSpace(n) ? n : url;
                string id = TryGetString(item, "installationId", out var inst) && !string.IsNullOrWhiteSpace(inst) ? inst : Guid.NewGuid().ToString("D");
                var existing = existingCatSettings.Scripts.FirstOrDefault(value => value.SourceType == "network" && value.InstallationId == id) ?? existingCatSettings.Scripts.FirstOrDefault(value => value.SourceType == "network" && value.SourceUrl == url);
                if (existing is not null) id = existing.InstallationId;
                else if (existingCatSettings.Scripts.Any(value => value.InstallationId == id) || scripts.Any(value => value.InstallationId == id))
                    do { id = Guid.NewGuid().ToString("D"); } while (existingCatSettings.Scripts.Any(value => value.InstallationId == id) || scripts.Any(value => value.InstallationId == id));
                bool enabled = TryGetBool(item, "enabled", out bool en) ? en : existing?.Enabled ?? true;
                long rev = TryGetInt64(item, "inputRevision", out long r) && r >= 1 ? r : 1;
                if (scripts.Any(value => value.InstallationId == id)) { scriptInvalid++; group.AddUnadopted("duplicate_installation_id"); continue; }
                scripts.Add(new CatSourceConfiguration(id, name, "network", url, null, null, enabled, rev));
            }
            if (scrEl.GetArrayLength() > 0 && scriptInvalid > 0)
            {
                if (scripts.Count == 0) scripts = null;
                else
                {
                    var incoming = scripts.ToDictionary(value => value.InstallationId, StringComparer.Ordinal);
                    foreach (var old in existingCatSettings.Scripts.Where(value => value.SourceType == "network")) incoming.TryAdd(old.InstallationId, old);
                    scripts = incoming.Values.ToList();
                }
            }
        }
        await ReplaceCatSettingsAsync(group, port, providers, mappings, scripts, ct);
        if (!group.Touched && group.Unadopted == 0 && group.Unchanged == 0) group.Unchanged++;
        return new SettingsTransferReceipt([group]);
    }

    /// <summary>
    /// Incrementally upserts or deletes a single network cat script by installationId without touching sibling scripts (R3-05).
    /// </summary>
    public Task ApplyRemoteCatScriptAsync(string installationId, JsonElement? payload, bool deleted, long afterSeq = 0, bool forceOverwrite = false, CancellationToken ct = default) =>
        RunAsync(async token =>
        {
            RuntimeSettingsChange? change = null;
            await InStateAsync(async innerToken =>
            {
                await LoadAsync(innerToken).ConfigureAwait(false);
                var saved = await CatSourceSettingsStore.UpdateWithSessionAsync(database, (db, current) =>
                {
                    if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "film_cat_sources", installationId, afterSeq))
                        return current;

                    var list = current.Scripts.ToList();
                    int idx = list.FindIndex(s => s.InstallationId == installationId);

                    if (deleted || payload is not { ValueKind: JsonValueKind.Object } obj)
                    {
                        if (idx < 0 || list[idx].SourceType != "network") return current;
                        list.RemoveAt(idx);
                        var removedNext = current with { Scripts = list };
                        change = CatSettingsChange(current, removedNext);
                        return removedNext;
                    }

                    string url = TryGetString(obj, "sourceUrl", out var u) ? u.Trim() : "";
                    if (string.IsNullOrWhiteSpace(url) || !Uri.TryCreate(url, UriKind.Absolute, out var uri) ||
                        uri.Scheme is not ("http" or "https") || !string.IsNullOrEmpty(uri.UserInfo) || url.Any(char.IsControl))
                        return current;
                    string name = TryGetString(obj, "name", out var n) && !string.IsNullOrWhiteSpace(n) ? n.Trim() : url;
                    bool enabled = TryGetBool(obj, "enabled", out bool en) ? en : (idx >= 0 ? list[idx].Enabled : true);
                    long rev = TryGetInt64(obj, "inputRevision", out long r) && r >= 1 ? r : (idx >= 0 ? list[idx].InputRevision : 1);
                    if (idx >= 0 && list[idx].SourceType != "network") return current;

                    var nextItem = new CatSourceConfiguration(installationId, name, "network", url, null, null, enabled, rev);
                    if (idx >= 0)
                    {
                        if (list[idx] == nextItem) return current;
                        list[idx] = nextItem;
                    }
                    else
                    {
                        list.Add(nextItem);
                    }
                    var updatedNext = current with { Scripts = list };
                    change = CatSettingsChange(current, updatedNext);
                    return updatedNext;
                }, innerToken).ConfigureAwait(false);

                if (change is not null)
                {
                    foreach (var key in probes.Keys.ToArray()) InvalidateProbe(key);
                    ApplyConfiguration(saved.Scripts);
                }
            }, token).ConfigureAwait(false);
            if (change is not null) await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        }, ct);

    /// <summary>Prunes non-dirty network cat scripts missing from a fullReplace remote snapshot.</summary>
    public Task PruneMissingRemoteCatScriptsAsync(IReadOnlySet<string> keepIds, bool respectDirty = true, CancellationToken ct = default) =>
        RunAsync(async token =>
        {
            RuntimeSettingsChange? change = null;
            await InStateAsync(async innerToken =>
            {
                await LoadAsync(innerToken).ConfigureAwait(false);
                var saved = await CatSourceSettingsStore.UpdateWithSessionAsync(database, (db, current) =>
                {
                    var dirty = respectDirty
                        ? db.Query("SELECT DISTINCT entity_key FROM sync_outbox_events WHERE domain='film_cat_sources'", r => r.GetString(0)).ToHashSet(StringComparer.Ordinal)
                        : new HashSet<string>(StringComparer.Ordinal);
                    var nextScripts = current.Scripts.Where(s =>
                        s.SourceType != "network" || keepIds.Contains(s.InstallationId) || dirty.Contains(s.InstallationId)).ToList();
                    if (nextScripts.Count == current.Scripts.Count) return current;
                    var next = current with { Scripts = nextScripts };
                    change = CatSettingsChange(current, next);
                    return next;
                }, innerToken).ConfigureAwait(false);

                if (change is not null)
                {
                    foreach (var key in probes.Keys.ToArray()) InvalidateProbe(key);
                    ApplyConfiguration(saved.Scripts);
                }
            }, token).ConfigureAwait(false);
            if (change is not null) await NotifyAndConvergeCatConfigurationAsync(change, token).ConfigureAwait(false);
        }, ct);
    public async Task<SettingsTransferReceipt> ImportVideoSourcesTransferJsonAsync(JsonElement vsEl, CancellationToken ct = default)
    {
        var configuredSources = await settings.ReadAsync(ct).ConfigureAwait(false);
        var networkIds = configuredSources.Where(value => value.SourceType == "network").Select(value => value.InstallationId).ToHashSet(StringComparer.Ordinal);
        var group = new SettingsTransferGroupResult("film", "videoSources");
        foreach (string key in new[] { "videos", "deleted" })
            if (vsEl.TryGetProperty(key, out var raw) && raw.ValueKind is not (JsonValueKind.Array or JsonValueKind.Null)) group.AddUnadopted("invalid_" + key);
        List<FilmVideoSource>? videos = null;
        if (TryGetArray(vsEl, "videos", out var videosEl))
        {
            videos = [];
            int idx = 0; int videoInvalid = 0;
            foreach (var item in videosEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object ||
                    !TryGetString(item, "installationId", out var id) ||
                    !TryGetString(item, "siteKey", out var siteKey) ||
                    !TryGetString(item, "name", out var name) ||
                    !TryGetString(item, "api", out var api)) { videoInvalid++; group.AddUnadopted("invalid_video"); continue; }
                var existing = Videos.FirstOrDefault(value => value.Key == new FilmSourceKey(id, siteKey));
                int order = TryGetInt32(item, "order", out int ord) && ord >= 0 ? ord : existing?.Order ?? idx;
                bool en = TryGetBool(item, "enabled", out bool bEn) ? bEn : existing?.Options.Enabled ?? true;
                bool home = TryGetBool(item, "homeVisible", out bool bHome) ? bHome : existing?.Options.HomeVisible ?? true;
                bool search = TryGetBool(item, "searchEnabled", out bool bSearch) ? bSearch : existing?.Options.SearchEnabled ?? true;
                bool agg = TryGetBool(item, "aggregateImages", out bool bAgg) ? bAgg : existing?.Options.AggregateImages ?? false;
                string[] actions = TryGetStringArray(item, "actions", out var vAct) ? vAct : existing?.Actions.ToArray() ?? [];
                var methods = TryGetObject(item, "methods", out _) ? ReadStringDict(item, "methods") : existing?.Methods.ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal) ?? new Dictionary<string, string>(StringComparer.Ordinal);
                FilmSourceDetection? det = existing?.Detection;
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
                var imported = new FilmVideoSource(new FilmSourceKey(id, siteKey), name, api, actions, methods,
                    new FilmVideoOptions(en, home, search, agg), order, det);
                videos.Add(imported.WithOptions(imported.Options));
                idx++;
            }
            if (videosEl.GetArrayLength() > 0 && videoInvalid > 0)
            {
                if (videos.Count == 0) videos = null;
                else
                {
                    var incoming = videos.ToDictionary(value => value.Key);
                    foreach (var old in Videos.Where(value => networkIds.Contains(value.Key.InstallationId))) incoming.TryAdd(old.Key, old);
                    videos = incoming.Values.ToList();
                }
            }
        }

        List<FilmSourceKey>? deleted = null;
        if (TryGetArray(vsEl, "deleted", out var delEl))
        {
            deleted = []; int deletedInvalid = 0;
            foreach (var item in delEl.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object &&
                    TryGetString(item, "installationId", out var id) &&
                    TryGetString(item, "siteKey", out var siteKey))
                    deleted.Add(new FilmSourceKey(id, siteKey));
                else { deletedInvalid++; group.AddUnadopted("invalid_deleted_item"); }
            }
            if (delEl.GetArrayLength() > 0 && deletedInvalid > 0)
            {
                if (deleted.Count == 0) deleted = null;
                else deleted = document.Deleted.Where(key => networkIds.Contains(key.InstallationId)).Concat(deleted).Distinct().ToList();
            }
        }

        await ReplaceVideoSourcesAsync(group, videos, deleted, ct);
        if (!group.Touched && group.Unadopted == 0 && group.Unchanged == 0) group.Unchanged++;
        return new SettingsTransferReceipt([group]);
    }

    private Task<FilmCatSource> SaveCatConfigurationAsync(string id,
        Func<CancellationToken, Task<IReadOnlyList<CatSourceConfiguration>>> change,
        CancellationToken token, bool restoreDeleted = false) => RunAsync(async ct =>
    {
        FilmCatSource result = null!;
        RuntimeSettingsChange? settingsChange = null;
        await InStateAsync(async admission =>
        {
            await LoadAsync(admission).ConfigureAwait(false);
            var before = await settings.ReadAsync(admission).ConfigureAwait(false);
            var configured = await change(admission).ConfigureAwait(false);
            // No runtime acknowledgement or cache write can revoke this native commit.
            ApplyConfiguration(configured);
            if (restoreDeleted)
                await CommitAsync(Cats, Videos, document.Deleted.Where(key => key.InstallationId != id), admission).ConfigureAwait(false);
            result = FindCat(id);
            if (before.FirstOrDefault(script => script.InstallationId == id) !=
                configured.FirstOrDefault(script => script.InstallationId == id))
                settingsChange = RuntimeSettingsChange.CatSources(sections: ["scripts"], scripts: [id]);
        }, ct).ConfigureAwait(false);
        if (settingsChange is not null) await NotifyAndConvergeCatConfigurationAsync(settingsChange, ct).ConfigureAwait(false);
        return Cats.FirstOrDefault(cat => cat.InstallationId == id) ?? result;
    }, token);

    private bool RuntimeActive => recovery?.State is RuntimeConnectionState.Starting or RuntimeConnectionState.Ready ||
        Runtime is IRuntimeSession { IsConnected: true };

    private FilmCatSource[] ConfiguredCats(IReadOnlyList<CatSourceConfiguration> configured, IEnumerable<FilmCatSource> received)
    {
        var incoming = received.ToDictionary(cat => cat.InstallationId, StringComparer.Ordinal);
        return configured.Select(input =>
        {
            incoming.TryGetValue(input.InstallationId, out var observed);
            var cached = observed ?? Cats.FirstOrDefault(cat => cat.InstallationId == input.InstallationId);
            bool current = observed is not null && observed.InputRevision == input.InputRevision &&
                observed.Enabled == input.Enabled && observed.SourceType == input.SourceType && observed.SourceUrl == input.SourceUrl;
            var value = cached ?? new FilmCatSource(input.InstallationId, input.Name, input.SourceType, input.SourceUrl,
                input.Enabled, null, null, "idle", null, 0, "stopped", null, null, []);
            return value with
            {
                Name = input.Name, SourceType = input.SourceType, SourceUrl = input.SourceUrl,
                LocalPath = input.LocalPath, Enabled = input.Enabled, InputRevision = input.InputRevision,
                Generation = current ? value.Generation : 0,
                State = current ? value.State : !input.Enabled ? "disabled" : RuntimeActive ? "starting" : "stopped",
                Error = current ? value.Error : null,
                UpdateState = current || cached?.InputRevision == input.InputRevision ? value.UpdateState : "idle",
                UpdateError = current || cached?.InputRevision == input.InputRevision ? value.UpdateError : null,
                ManagementUrl = current && value.State == "ready" ? value.ManagementUrl : null
            };
        }).ToArray();
    }

    private void ApplyConfiguration(IReadOnlyList<CatSourceConfiguration> configured)
    {
        var cats = ConfiguredCats(configured, Cats);
        var ids = cats.Select(cat => cat.InstallationId).ToHashSet(StringComparer.Ordinal);
        foreach (var previous in Cats)
            if (cats.FirstOrDefault(cat => cat.InstallationId == previous.InstallationId) is not { } next ||
                next.InputRevision != previous.InputRevision || next.Enabled != previous.Enabled)
                InvalidateCat(previous.InstallationId);
        Volatile.Write(ref snapshot, new Snapshot(Freeze(cats), Freeze(EnsureBuiltinDouban(Videos.Where(video => video.IsBuiltin || ids.Contains(video.Key.InstallationId))))));
    }

    private async Task NotifyAndConvergeCatConfigurationAsync(RuntimeSettingsChange change, CancellationToken token)
    {
        if (!RuntimeActive || Runtime is not IRuntimeConnectionSource source || notifications is null) return;
        try
        {
            var connection = await source.CaptureConnectionAsync(token).ConfigureAwait(false);
            using var activeConnection = CancellationTokenSource.CreateLinkedTokenSource(token, connection.Revoked);
            await notifications.NotifySettingsChangedAsync(change, activeConnection.Token).ConfigureAwait(false);
            await InManagementAsync(async () =>
            {
                await transport.CallAsync("refresh", new { }, activeConnection.Token).ConfigureAwait(false);
                await SynchronizeAsync(activeConnection.Token).ConfigureAwait(false);
            }, activeConnection.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            await ReportRuntimeErrorAsync(error).ConfigureAwait(false);
            DebugLog.Warn(DebugCategories.FilmCatalog, "sources", "cat_sources.notify.failed", error: error);
        }
    }

    private static RuntimeSettingsChange? CatSettingsChange(CatSettingsState before, CatSettingsState after)
    {
        var sections = new List<string>();
        if (before.Port != after.Port) sections.Add("port");
        var oldProviders = before.Providers.ToDictionary(item => item.Provider, item => item.Enabled);
        var newProviders = after.Providers.ToDictionary(item => item.Provider, item => item.Enabled);
        var providers = oldProviders.Keys.Union(newProviders.Keys).Where(provider =>
            oldProviders.GetValueOrDefault(provider, true) != newProviders.GetValueOrDefault(provider, true)).ToArray();
        if (providers.Length > 0) sections.Add("providers");
        if (before.Mappings.Count != after.Mappings.Count || before.Mappings.Where((mapping, index) =>
            mapping.Provider != after.Mappings[index].Provider || !mapping.Aliases.SequenceEqual(after.Mappings[index].Aliases)).Any())
            sections.Add("mappings");
        var oldScripts = before.Scripts.ToDictionary(script => script.InstallationId);
        var newScripts = after.Scripts.ToDictionary(script => script.InstallationId);
        var scripts = oldScripts.Keys.Union(newScripts.Keys).Where(id =>
            oldScripts.GetValueOrDefault(id) != newScripts.GetValueOrDefault(id)).ToArray();
        if (scripts.Length > 0 || !before.Scripts.Select(script => script.InstallationId)
            .SequenceEqual(after.Scripts.Select(script => script.InstallationId))) sections.Add("scripts");
        return sections.Count == 0 ? null : RuntimeSettingsChange.CatSources(sections,
            scripts.Length == 0 ? null : scripts, providers.Length == 0 ? null : providers);
    }

    private async Task<bool> ReconcileManagementFailureOnceAsync(string id)
    {
        // RPC failure or a failed local save can follow a committed Node change.
        // Retire the cached generation before observing the actual state once under managementGate.
        await InStateAsync(_ =>
        {
            InvalidateCat(id);
            Volatile.Write(ref snapshot, new Snapshot(Freeze(Cats.Select(cat => cat.InstallationId == id
                ? cat with { Generation = 0, State = "starting", ManagementUrl = null } : cat)), Videos));
            return Task.CompletedTask;
        }, CancellationToken.None).ConfigureAwait(false);
        using var owner = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, pending.Token);
        try
        {
            // Never use a cancelled page token or replay the management call.
            // Failed management, including its local save, cannot restore tombstones.
            await SynchronizeAsync(owner.Token).ConfigureAwait(false);
            return Cats.Any(cat => cat.InstallationId == id && cat.State is "starting" or "stopping");
        }
        catch (Exception error)
        {
            // Preserve the original management error, but never retain a ready retired
            // generation when reconciliation fails or shutdown interrupts it.
            await ReportRuntimeErrorAsync(error).ConfigureAwait(false);
            return false;
        }
    }

    private async Task SynchronizeAsync(CancellationToken token)
    {
        await InitializeCoreAsync(token).ConfigureAwait(false);
        FilmCatSource[] incoming;
        try
        {
            var root = await transport.CallAsync("status", new { }, token).ConfigureAwait(false);
            CatScriptTransport.Require(root.ValueKind == JsonValueKind.Object &&
                root.TryGetProperty("instances", out var values) && values.ValueKind == JsonValueKind.Array);
            incoming = root.GetProperty("instances").EnumerateArray().Select(ParseCat).ToArray();
            CatScriptTransport.Require(incoming.Select(cat => cat.InstallationId).Distinct(StringComparer.Ordinal).Count() == incoming.Length);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            await ReportRuntimeErrorAsync(error).ConfigureAwait(false);
            throw;
        }
        await InStateAndNotifyAsync(async ct =>
        {
            var configured = await settings.ReadAsync(ct).ConfigureAwait(false);
            incoming = ConfiguredCats(configured, incoming);
            var ids = incoming.Select(cat => cat.InstallationId).ToHashSet(StringComparer.Ordinal);
            var deleted = document.Deleted.Where(key => ids.Contains(key.InstallationId)).ToHashSet();
            var videos = Videos.Where(video => video.IsBuiltin || ids.Contains(video.Key.InstallationId)).ToList();
            var cats = new List<FilmCatSource>();
            foreach (var previous in Cats)
                if (!ids.Contains(previous.InstallationId)) InvalidateCat(previous.InstallationId);
            foreach (var received in incoming)
            {
                var previous = Cats.FirstOrDefault(item => item.InstallationId == received.InstallationId);
                bool authoritativeSites = received.CanDetect;
                var cat = authoritativeSites || previous is null ? received : received with { Sites = previous.Sites };
                if (previous is not null && (previous.Generation != cat.Generation || previous.State != cat.State ||
                    previous.Enabled != cat.Enabled || previous.SourceHash != cat.SourceHash))
                    InvalidateCat(cat.InstallationId);
                cats.Add(cat);
                if (!authoritativeSites) continue;
                var siteKeys = cat.Sites.Select(site => site.Key).ToHashSet(StringComparer.Ordinal);
                foreach (var removed in videos.Where(video => video.Key.InstallationId == cat.InstallationId &&
                    !siteKeys.Contains(video.Key.SiteKey))) InvalidateProbe(removed.Key);
                videos.RemoveAll(video => video.Key.InstallationId == cat.InstallationId && !siteKeys.Contains(video.Key.SiteKey));
                foreach (var site in cat.Sites)
                {
                    var key = new FilmSourceKey(cat.InstallationId, site.Key);
                    if (deleted.Contains(key)) continue;
                    int index = videos.FindIndex(video => video.Key == key);
                    if (index < 0)
                    {
                        int order = videos.Count == 0 ? 0 : (int)Math.Min((long)videos.Max(video => video.Order) + 1, int.MaxValue);
                        videos.Add(new(key, site.Name, site.Api, site.Actions, site.Methods, site.IsConfigSite
                            ? new FilmVideoOptions(HomeVisible: false, SearchEnabled: false)
                            : new FilmVideoOptions(), order));
                    }
                    else
                    {
                        var old = videos[index];
                        if (old.Api != site.Api || !old.Actions.SequenceEqual(site.Actions) ||
                            !old.Methods.OrderBy(pair => pair.Key).SequenceEqual(site.Methods.OrderBy(pair => pair.Key)))
                            InvalidateProbe(key);
                        var updated = old with { Name = site.Name, Api = site.Api, Actions = site.Actions, Methods = site.Methods };
                        videos[index] = updated.WithOptions(updated.Options);
                    }
                }
            }
            var change = await CommitAsync(cats, Sorted(videos), deleted, ct, "sync").ConfigureAwait(false);
            Volatile.Write(ref runtimeError, null);
            return change;
        }, token).ConfigureAwait(false);
    }

    private Task ReportRuntimeErrorAsync(Exception error) => InStateAsync(_ =>
    {
        string code = error is FilmSourceException source ? source.Code : "RUNTIME_UNAVAILABLE";
        foreach (var key in probes.Keys.ToArray()) InvalidateProbe(key);
        Volatile.Write(ref runtimeError, code);
        Volatile.Write(ref snapshot, new Snapshot(Freeze(Cats.Select(cat => cat with
            { Generation = 0, State = cat.Enabled ? "failed" : "disabled", Error = code, ManagementUrl = null })), Videos));
        return Task.CompletedTask;
    }, CancellationToken.None);

    private async Task EndCatChangeAsync(string id)
    {
        await stateGate.WaitAsync().ConfigureAwait(false);
        try { changingCats.Remove(id); }
        finally { stateGate.Release(); }
    }

    private Task InitializeCoreAsync(CancellationToken token) => InStateAsync(LoadAsync, token);

    private async Task LoadAsync(CancellationToken token)
    {
        if (initialized) return;
        try
        {
            var (loaded, rev) = await FilmSourceStore.ReadAsync(database, token).ConfigureAwait(false);
            var deletedSet = loaded.Deleted.Where(key => !key.IsBuiltin).ToHashSet();
            var configured = await settings.ReadAsync(token).ConfigureAwait(false);
            var cats = ConfiguredCats(configured, []).Select(cat => cat with
            {
                Sites = Freeze(loaded.Videos.Where(video => video.Key.InstallationId == cat.InstallationId)
                    .Select(video => new FilmSourceSite(video.Key.SiteKey, video.Name, video.Api, video.Actions, video.Methods)))
            }).ToArray();
            var ids = cats.Select(cat => cat.InstallationId).ToHashSet(StringComparer.Ordinal);
            var videos = EnsureBuiltinDouban(loaded.Videos
                .Where(video => (video.IsBuiltin || ids.Contains(video.Key.InstallationId)) && !deletedSet.Contains(video.Key))
                .OrderBy(video => video.Order)
                .Select(FreezeVideo));
            token.ThrowIfCancellationRequested();
            foreach (var key in probes.Keys.ToArray()) InvalidateProbe(key);
            document = loaded;
            storageRevision = rev;
            snapshot = new(Freeze(cats), Freeze(videos));
            initialized = true;
        }
        catch (StorageException error) when (error.Error == StorageError.Corrupt)
        { throw new FilmSourceException("INVALID_DOCUMENT"); }
    }

    private async Task InStateAndNotifyAsync(Func<CancellationToken, Task<RuntimeSettingsChange?>> action,
        CancellationToken token)
    {
        RuntimeSettingsChange? change = null;
        await InStateAsync(async ct => { change = await action(ct).ConfigureAwait(false); }, token).ConfigureAwait(false);
        if (change is null || notifications is null) return;
        try
        {
            await notifications.NotifySettingsChangedAsync(change, CancellationToken.None).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmCatalog, "sources", "video_sources.notify.failed", error: error);
        }
    }

    private async Task<RuntimeSettingsChange?> CommitAsync(IEnumerable<FilmCatSource> cats, IEnumerable<FilmVideoSource> videos,
        IEnumerable<FilmSourceKey> deleted, CancellationToken token, string? videoAction = null,
        IReadOnlyList<FilmSourceKey>? videoKeys = null)
    {
        var next = new Snapshot(Freeze(cats), Freeze(videos));
        var preservedVideos = EnsureBuiltinDouban(next.Videos);
        var preservedDeleted = deleted.Where(key => !key.IsBuiltin).OrderBy(key => key.InstallationId, StringComparer.Ordinal)
            .ThenBy(key => key.SiteKey, StringComparer.Ordinal).ToArray();
        next = new Snapshot(next.Cats, Freeze(preservedVideos));
        var candidate = new StoredFilmSourceState(next.Videos, preservedDeleted);
        var beforeVideos = document.Videos;
        var after = storageRevision;
        token.ThrowIfCancellationRequested();
        if (!FilmSourceStore.StateEquals(candidate, document))
        {
            try
            {
                after = await FilmSourceStore.SaveAsync(database, document, candidate, storageRevision, CancellationToken.None).ConfigureAwait(false);
            }
            catch
            {
                initialized = false;
                throw;
            }
        }
        bool videoConfigChanged = !VideoSettingsEqual(beforeVideos, candidate.Videos);
        document = candidate;
        storageRevision = after;
        initialized = true;
        Volatile.Write(ref snapshot, next);
        if (videoConfigChanged && notifications is not null)
        {
            var keys = videoKeys ?? ChangedVideoKeys(beforeVideos, candidate.Videos);
            var action = videoAction ?? VideoChangeAction(beforeVideos, candidate.Videos, keys);
            return RuntimeSettingsChange.FilmVideoSources(action,
                keys.Select(k => new RuntimeVideoSourceKey(k.InstallationId, k.SiteKey)).ToArray());
        }
        return null;
    }

    private static bool VideoSettingsEqual(IReadOnlyList<FilmVideoSource> a, IReadOnlyList<FilmVideoSource> b)
    {
        if (a.Count != b.Count) return false;
        for (int i = 0; i < a.Count; i++)
        {
            if (!VideoSettingsEqual(a[i], b[i]))
                return false;
        }
        return true;
    }

    private static bool VideoSettingsEqual(FilmVideoSource a, FilmVideoSource b) =>
        a.Key == b.Key && a.Name == b.Name && a.Api == b.Api && a.Order == b.Order && a.Options == b.Options &&
        a.Actions.SequenceEqual(b.Actions) &&
        a.Methods.Count == b.Methods.Count && a.Methods.All(pair => b.Methods.TryGetValue(pair.Key, out var value) && pair.Value == value);

    private static IReadOnlyList<FilmSourceKey> ChangedVideoKeys(IReadOnlyList<FilmVideoSource> before, IReadOnlyList<FilmVideoSource> after)
    {
        var old = before.ToDictionary(video => video.Key);
        var next = after.ToDictionary(video => video.Key);
        var oldPositions = before.Select((video, index) => (video.Key, index)).ToDictionary(item => item.Key, item => item.index);
        var nextPositions = after.Select((video, index) => (video.Key, index)).ToDictionary(item => item.Key, item => item.index);
        return old.Keys.Union(next.Keys).Where(key => !old.TryGetValue(key, out var a) ||
            !next.TryGetValue(key, out var b) || !VideoSettingsEqual(a, b) || oldPositions[key] != nextPositions[key]).ToArray();
    }

    private static string VideoChangeAction(IReadOnlyList<FilmVideoSource> before,
        IReadOnlyList<FilmVideoSource> after, IReadOnlyList<FilmSourceKey> changedKeys)
    {
        var next = after.ToDictionary(video => video.Key);
        bool removed = changedKeys.Any(key => !next.ContainsKey(key));
        if (removed) return changedKeys.All(key => !next.ContainsKey(key)) ? "remove" : "sync";
        var old = before.ToDictionary(video => video.Key);
        return changedKeys.All(key => old.TryGetValue(key, out var previous) &&
            VideoSettingsEqual(previous with { Order = next[key].Order }, next[key])) ? "reorder" : "upsert";
    }

    private static IReadOnlyList<T> Freeze<T>(IEnumerable<T> values) => Array.AsReadOnly(values.ToArray());
    private static IReadOnlyDictionary<string, string> FreezeMethods(IEnumerable<KeyValuePair<string, string>> values) =>
        new ReadOnlyDictionary<string, string>(values.ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal));
    private static FilmVideoSource FreezeVideo(FilmVideoSource video) => video with
    {
        Actions = Freeze(video.Actions), Methods = FreezeMethods(video.Methods),
        Detection = video.Detection is { } result ? result with { Steps = Freeze(result.Steps) } : null
    };
    private static IEnumerable<FilmVideoSource> Sorted(IEnumerable<FilmVideoSource> values) =>
        values.OrderBy(video => video.Order);

    private static FilmCatSource ParseCat(JsonElement value)
    {
        string Text(string property) => CatScriptTransport.Text(value, property);
        string? Optional(string property) => CatScriptTransport.OptionalText(value, property);
        long? Timestamp(string property) => FilmJson.Member(value, property) is { ValueKind: JsonValueKind.Number } item &&
            item.TryGetInt64(out long timestamp) && timestamp is >= 0 and <= 253402300799999 ? timestamp : null;
        CatScriptTransport.Require(value.ValueKind == JsonValueKind.Object &&
            value.TryGetProperty("enabled", out var enabled) && enabled.ValueKind is JsonValueKind.True or JsonValueKind.False &&
            value.TryGetProperty("sites", out var sites) && sites.ValueKind == JsonValueKind.Array);
        string id = Text("installationId"), name = Text("name"), type = Text("sourceType");
        string update = Optional("updateState") ?? "";
        CatScriptTransport.Require(id.Length > 0 && name.Length > 0 && type is "local" or "network");
        var described = value.GetProperty("sites").EnumerateArray().Select(site =>
        {
            CatScriptTransport.Require(site.ValueKind == JsonValueKind.Object &&
                site.TryGetProperty("actions", out var actions) && actions.ValueKind == JsonValueKind.Array &&
                site.TryGetProperty("methods", out var methods) && methods.ValueKind == JsonValueKind.Object);
            string key = CatScriptTransport.Text(site, "key");
            CatScriptTransport.Require(key.Length > 0);
            return new FilmSourceSite(key, CatScriptTransport.Text(site, "name"), CatScriptTransport.Text(site, "api"),
                Freeze(site.GetProperty("actions").EnumerateArray().Select(action =>
                {
                    CatScriptTransport.Require(action.ValueKind == JsonValueKind.String);
                    return action.GetString()!;
                })), FreezeMethods(site.GetProperty("methods").EnumerateObject().Select(method =>
                {
                    CatScriptTransport.Require(method.Value.ValueKind == JsonValueKind.String);
                    return new KeyValuePair<string, string>(method.Name, method.Value.GetString()!);
                })));
        }).ToArray();
        CatScriptTransport.Require(described.Select(site => site.Key).Distinct(StringComparer.Ordinal).Count() == described.Length);
        return new FilmCatSource(id, name, type, Optional("sourceUrl"), value.GetProperty("enabled").GetBoolean(),
            Timestamp("importedAt"), Timestamp("updatedAt"), update, Optional("updateError"),
            CatScriptTransport.Integer(value, "generation"), Text("state"), Optional("sourceHash"), Optional("error"), Freeze(described))
            { ManagementUrl = Optional("managementUrl"), InputRevision = FilmJson.Member(value, "inputRevision") is { ValueKind: JsonValueKind.Number } revision &&
                revision.TryGetInt64(out long number) && number is > 0 and <= BridgeCodec.MaximumSafeInteger ? number : 0 };
    }
}
