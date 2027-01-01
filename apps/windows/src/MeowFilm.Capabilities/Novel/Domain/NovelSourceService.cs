using System.Text.Json.Nodes;
using System.Globalization;
using System.Text;
using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed class NovelSourceProjectionChange(IReadOnlySet<string> retired) : EventArgs
{
    internal IReadOnlySet<string> Retired => retired;
}

/// <summary>Native shared configuration and runtime execution; presentation owns only Web observation.</summary>
public sealed class NovelSourceService(IRuntimeClient runtime, IStorageDatabase store) : IRuntimeRecoveryScope
{
    private readonly NovelSourceConfiguration configuration = new(store);
    private readonly NovelOperationLifetime work = new();
    private readonly SemaphoreSlim changes = new(1, 1);
    private readonly object gate = new();
    private readonly Dictionary<string, (NovelSource Source, CancellationToken Token, bool AllowInteractive)> invoking = [];
    private readonly HashSet<Task> webPumps = [];
    private readonly HashSet<Task> interactions = [];
    private readonly Dictionary<string, CancellationTokenSource> webRequests = [];
    private readonly Guid webSessionId = Guid.NewGuid();
    private IReadOnlyList<NovelSource> sources = [];
    private IReadOnlyDictionary<string, NovelSource> sourcesById = new Dictionary<string, NovelSource>(StringComparer.Ordinal);
    private CancellationTokenSource? webObservation;
    private readonly HashSet<string> cancellingWebRequestIds = [];
    private readonly SemaphoreSlim webPresentation = new(1, 1);
    private bool initialized;
    public IReadOnlyList<NovelSource> Sources => sources;
    public event EventHandler? Changed;
    public event EventHandler<string>? ApplyFailed;
    public Func<JsonElement, CancellationToken, Task<object?>>? InteractAsync { get; set; }

    private async Task<JsonElement> CallAsync(string operation, object payload, CancellationToken token)
    {
        var envelope = await runtime.CallAsync("source.runtime." + operation, payload, TimeSpan.FromSeconds(65), token);
        return Unwrap(envelope);
    }

    private static JsonElement Unwrap(JsonElement envelope)
    {
        if (!envelope.GetProperty("ok").GetBoolean()) throw new BridgeException(envelope.GetProperty("code").GetString()!);
        return envelope.GetProperty("value").Clone();
    }

    public Task RefreshAsync(CancellationToken token = default) => work.Run(async ct =>
    {
        await changes.WaitAsync(ct);
        try { await configuration.LoadAsync(ct, reload: true); PublishConfiguration(); return true; }
        finally { changes.Release(); }
    }, token);
    internal Task EnsureReadyAsync(CancellationToken token = default) => initialized ? Task.CompletedTask : RefreshAsync(token);
    internal Task EnsureExecutionReadyAsync(CancellationToken token) => EnsureReadyAsync(token);
    public Task StartAsync(CancellationToken token = default) => EnsureReadyAsync(token);

    private void PublishConfiguration()
    {
        var previous = sources;
        var previousById = previous.ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        sources = configuration.Sources.Select(s => previousById.TryGetValue(s.InstallationId, out var prior) &&
            prior.Revision == s.Revision && prior.Order == s.Order && prior.EnabledSearch == s.EnabledSearch &&
            prior.Detection == s.Projection?.Detection ? prior : s.Source()).OrderBy(s => s.Order)
            .ThenBy(s => s.Name, StringComparer.CurrentCulture).ThenBy(s => s.InstallationId, StringComparer.Ordinal).ToArray();
        var activeById = sources.ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        sourcesById = activeById;
        initialized = true;
        var retired = previous.Where(p => !activeById.TryGetValue(p.InstallationId, out var active) || active.Revision != p.Revision || p.Enabled && !active.Enabled)
            .Select(p => p.InstallationId).ToHashSet(StringComparer.Ordinal);
        Changed?.Invoke(this, new NovelSourceProjectionChange(retired));
    }
    private async Task PublishChangeAsync()
    {
        PublishConfiguration();
        await NotifyConfigurationAsync();
    }

    private async Task NotifyConfigurationAsync()
    {
        var ids = configuration.ChangedIds;
        if (ids.Count == 0) return;
        try
        {
            if (runtime is not IRuntimeSettingsNotifications notifications) throw new BridgeException("CAPABILITY_UNAVAILABLE");
            await notifications.NotifySettingsChangedAsync(RuntimeSettingsChange.NovelSources(sections: ["sources"], sources: ids), CancellationToken.None);
        }
        catch { ApplyFailed?.Invoke(this, "书源配置已保存，运行器暂未生效"); throw; }
    }
    public NovelSource Require(NovelBook book) => sourcesById.TryGetValue(book.InstallationId, out var current) && current.Enabled
        ? current : throw new BridgeException("SOURCE_DISABLED");
    internal async Task<NovelSource> RequireAsync(NovelBook book, CancellationToken token)
    { await EnsureReadyAsync(token); return await ReadSourceAsync(Require(book), token); }
    private Task<NovelSource> ReadSourceAsync(NovelSource source, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (!sourcesById.TryGetValue(source.InstallationId, out var current) || current.Revision != source.Revision || !current.Enabled)
            throw new BridgeException("STALE_SOURCE");
        return Task.FromResult(current);
    }
    public bool IsCurrent(NovelSource source) => sourcesById.TryGetValue(source.InstallationId, out var current) && current.Revision == source.Revision && current.Enabled;

    public Task<JsonElement> InvokeAsync(NovelSource source, string action, object payload, CancellationToken token = default, bool allowInteractive = true) => work.Run(async ct =>
    {
        await EnsureReadyAsync(ct);
        if (!IsCurrent(source)) throw new BridgeException("STALE_SOURCE");
        ct.ThrowIfCancellationRequested();
        var result = await InvokePhysicalAsync(source, action, payload, ct, allowInteractive);
        ct.ThrowIfCancellationRequested();
        return result;
    }, token).WaitAsync(token);

    public Task<JsonElement> SearchPageAsync(NovelSource source, string query, int page, CancellationToken admissionAndWebToken) => work.Run(async ct =>
    {
        await EnsureReadyAsync(ct);
        if (!IsCurrent(source) || !source.CanSearch) throw new BridgeException("STALE_SOURCE");
        admissionAndWebToken.ThrowIfCancellationRequested();
        return await InvokePhysicalAsync(source, "search", new { keyword = query, page }, admissionAndWebToken, allowInteractive: false);
    }, CancellationToken.None);

    public Task<NovelSourceDetection> ProbeAsync(NovelSource source, CancellationToken token = default) => work.Run(async ct =>
    {
        await EnsureReadyAsync(ct);
        var current = sources.FirstOrDefault(item => item.InstallationId == source.InstallationId && item.Revision == source.Revision)
            ?? throw new BridgeException("STALE_SOURCE");
        if (current.ErrorCode == "CORRUPT_STORAGE") throw new BridgeException("CORRUPT_STORAGE");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(180));
        var value = await WithWebCallAsync(current, timeout.Token, false, async callId => Unwrap(await runtime.CallReadAsync(
            "source.runtime.library.probe", new { installationId = current.InstallationId, revision = current.Revision,
                actions = current.Actions, callId }, CancellationToken.None, TimeSpan.FromSeconds(180), timeout.Token)));
        var detection = new NovelSourceDetection(value.GetProperty("result").GetString()!, value.GetProperty("checkedAt").GetInt64(),
            Array.AsReadOnly(value.GetProperty("steps").EnumerateArray().Select(step => new NovelSourceProbeStep(
                step.GetProperty("operation").GetString()!, step.GetProperty("state").GetString()!,
                step.TryGetProperty("error", out var error) ? error.GetString() : null)).ToArray()));
        await changes.WaitAsync(ct);
        try { await configuration.RecordDetectionAsync(current, detection, ct); await PublishChangeAsync(); }
        finally { changes.Release(); }
        return detection;
    }, token);

    private Task<JsonElement> InvokePhysicalAsync(NovelSource source, string action, object payload, CancellationToken webToken, bool allowInteractive = true) =>
        WithWebCallAsync(source, webToken, allowInteractive && action != "search", async callId =>
        {
            var input = new { installationId = source.InstallationId, revision = source.Revision, action, payload, callId };
            if (action is "search" or "bookInfo" or "toc" or "content" or "explore" or "exploreKinds")
                return Unwrap(await runtime.CallReadAsync("source.runtime.library.invoke", input, CancellationToken.None,
                    TimeSpan.FromSeconds(65), webToken));
            return await CallAsync("library.invoke", input, CancellationToken.None);
        });

    private async Task<JsonElement> WithWebCallAsync(NovelSource source, CancellationToken webToken, bool allowInteractive, Func<string, Task<JsonElement>> invoke)
    {
        webToken.ThrowIfCancellationRequested();
        string callId = Guid.NewGuid().ToString("D");
        lock (gate)
        {
            invoking.Add(callId, (source, webToken, allowInteractive));
            EnsureWebObservation();
        }
        using var detached = webToken.Register(StopIdleWebObservation);
        try { return await invoke(callId); }
        finally { lock (gate) invoking.Remove(callId); StopIdleWebObservation(); }
    }

    private void EnsureWebObservation()
    {
        if (webObservation is not null) return;
        webObservation = new();
        var webPump = PumpWebAsync(webObservation);
        webPumps.Add(webPump);
        _ = ObservePumpAsync(webPump);
    }

    Task IRuntimeRecoveryScope.PrepareRuntimeRecoveryAsync(CancellationToken token)
    {
        lock (gate)
        {
            webObservation?.Cancel();
            webObservation = null;
            foreach (var request in webRequests.Values) request.Cancel();
        }
        return Task.CompletedTask;
    }

    void IRuntimeRecoveryScope.ResumeAfterRuntimeRecovery()
    {
        lock (gate)
            if (invoking.Values.Any(call => !call.Token.IsCancellationRequested)) EnsureWebObservation();
    }

    private void StopIdleWebObservation()
    {
        lock (gate)
        {
            if (invoking.Values.Any(call => !call.Token.IsCancellationRequested)) return;
            webObservation?.Cancel();
            webObservation = null;
            foreach (var request in webRequests.Values) request.Cancel();
        }
    }
    private async Task PumpWebAsync(CancellationTokenSource observation)
    {
        var token = observation.Token;
        await Task.Yield();
        int[] backoffMs = [300, 1000, 2000];
        int attempt = 0;
        try
        {
            while (!token.IsCancellationRequested)
            {
                try
                {
                    await foreach (var snapshot in runtime.EventsAsync("source", webSessionId, -1, token))
                    {
                        attempt = 0;
                        var requests = snapshot.GetProperty("requests").EnumerateArray().ToArray();
                        lock (gate)
                        {
                            if (token.IsCancellationRequested) return;
                            var ids = requests.Select(r => NovelJson.Text(r, "id")).ToHashSet();
                            foreach (var item in webRequests) if (!ids.Contains(item.Key)) item.Value.Cancel();
                            foreach (var request in requests)
                            {
                                string id = NovelJson.Text(request, "id");
                                if (webRequests.ContainsKey(id) || cancellingWebRequestIds.Contains(id)) continue;
                                if (!invoking.TryGetValue(NovelJson.Text(request, "callId"), out var caller) ||
                                    caller.Source.InstallationId != NovelJson.Text(request, "installationId")) continue;
                                bool automatic = NovelJson.Text(request, "mode").ToLowerInvariant() is "request" or "rule" or "webview" or "webviewajax" or "webviewgetsource" or "webviewgetoverrideurl";
                                if (!automatic && !caller.AllowInteractive)
                                {
                                    cancellingWebRequestIds.Add(id);
                                    var rejected = CancelWebRequestAsync(id);
                                    interactions.Add(rejected);
                                    _ = ObserveAsync(rejected);
                                    continue;
                                }
                                Task operation;
                                if (caller.Token.IsCancellationRequested)
                                {
                                    cancellingWebRequestIds.Add(id);
                                    operation = CancelWebRequestAsync(id);
                                }
                                else
                                {
                                    var cancellation = CancellationTokenSource.CreateLinkedTokenSource(token, caller.Token);
                                    webRequests.Add(id, cancellation);
                                    operation = InteractAsyncCore(request.Clone(), id, cancellation);
                                }
                                interactions.Add(operation);
                                _ = ObserveAsync(operation);
                            }
                        }
                    }
                    bool keepAlive;
                    lock (gate) keepAlive = !token.IsCancellationRequested && invoking.Values.Any(call => !call.Token.IsCancellationRequested);
                    if (!keepAlive) return;
                    int delay = backoffMs[Math.Min(attempt, backoffMs.Length - 1)];
                    attempt++;
                    await Task.Delay(delay, token);
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested)
                {
                    return;
                }
                catch (BridgeException error) when (error.Code == "DISCONNECTED" && !token.IsCancellationRequested)
                {
                    bool keepAlive;
                    lock (gate)
                    {
                        foreach (var request in webRequests.Values) request.Cancel();
                        keepAlive = !token.IsCancellationRequested && invoking.Values.Any(call => !call.Token.IsCancellationRequested);
                    }
                    DebugLog.Warn(DebugCategories.Novel, "web", "events.disconnected", new { attempt, keepAlive }, error: error);
                    if (!keepAlive) return;
                    int delay = backoffMs[Math.Min(attempt, backoffMs.Length - 1)];
                    attempt++;
                    await Task.Delay(delay, token);
                }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) { lock (gate) foreach (var request in webRequests.Values) request.Cancel(); DebugLog.Warn(DebugCategories.Novel, "web", "events.failed", error: error); }
        finally { lock (gate) { if (ReferenceEquals(webObservation, observation)) webObservation = null; } observation.Dispose(); }
    }
    private async Task ObservePumpAsync(Task operation)
    {
        try { await operation; }
        finally { lock (gate) webPumps.Remove(operation); }
    }
    private async Task ObserveAsync(Task operation)
    {
        try { await operation; }
        catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "web", "respond.failed", error: error); }
        finally { lock (gate) interactions.Remove(operation); }
    }
    private async Task InteractAsyncCore(JsonElement request, string id, CancellationTokenSource cancellation)
    {
        await Task.Yield();
        object? result = null;
        bool cancelled = false;
        bool serialized = false;
        try
        {
            serialized = !NovelWebRequest.Parse(request).Automatic;
            if (serialized) await webPresentation.WaitAsync(cancellation.Token);
            try
            {
                cancellation.Token.ThrowIfCancellationRequested();
                if (InteractAsync is { } interact) result = await interact(request, cancellation.Token);
                else cancelled = true;
            }
            finally { if (serialized) webPresentation.Release(); }
        }
        catch (OperationCanceledException) { cancelled = true; }
        catch (Exception error) { cancelled = true; DebugLog.Warn(DebugCategories.Novel, "web", "interaction.failed", error: error); }
        try { await RespondToWebAsync(id, result, cancelled || cancellation.IsCancellationRequested); }
        finally { lock (gate) webRequests.Remove(id); cancellation.Dispose(); }
    }

    private async Task CancelWebRequestAsync(string id)
    {
        await Task.Yield();
        try { await RespondToWebAsync(id, null, cancelled: true); }
        finally { lock (gate) cancellingWebRequestIds.Remove(id); }
    }

    private async Task RespondToWebAsync(string id, object? result, bool cancelled)
    {
        try { await CallAsync("web.respond", cancelled ? (object)new { id, cancelled = true } : new { id, result }, CancellationToken.None); }
        catch (BridgeException error) when (error.Code is "STALE_SESSION" or "STALE_SOURCE" or "CLOSED" or "CANCELLED") { }
    }
    public Task<JsonElement> ImportAsync(string? text = null, string? url = null, string? fileName = null,
        CancellationToken token = default) => work.Run(async ct =>
    {
        var input = await ImportTextAsync(text, url, ct);
        await changes.WaitAsync(ct);
        try
        {
            await configuration.LoadAsync(ct);
            var value = await configuration.ImportAsync(input, fileName, url, ct);
            await PublishChangeAsync(); return value;
        }
        finally { changes.Release(); }
    }, token);
    public Task<JsonElement> PreviewImportAsync(string? text = null, string? url = null, string? fileName = null,
        CancellationToken token = default) => work.Run(async ct =>
    {
        await configuration.LoadAsync(ct);
        return configuration.Preview(await ImportTextAsync(text, url, ct), fileName, url);
    }, token);
    private static Task<string> ImportTextAsync(string? text, string? url, CancellationToken token)
    {
        if ((text is null) == (url is null)) throw new BridgeException("INVALID_REQUEST");
        if (text is not null) return Task.FromResult(string.IsNullOrWhiteSpace(text) ? throw new BridgeException("INVALID_REQUEST") : text);
        return FetchTextUrlAsync(url!, token);
    }
    private static readonly HttpClient TextHttpClient = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = true, MaxAutomaticRedirections = 10,
        UseCookies = false, AutomaticDecompression = System.Net.DecompressionMethods.None,
        PooledConnectionLifetime = TimeSpan.FromMinutes(2)
    });

    internal static async Task<string> FetchTextUrlAsync(string url, CancellationToken token)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https"))
            throw new BridgeException("INVALID_REQUEST");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(65));
        try
        {
            using var response = await TextHttpClient.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, deadline.Token);
            if (!response.IsSuccessStatusCode) throw new BridgeException("UPSTREAM_HTTP");
            byte[] bytes = await response.Content.ReadAsByteArrayAsync(deadline.Token);
            try { return new System.Text.UTF8Encoding(false, true).GetString(bytes).TrimStart('\uFEFF'); }
            catch (System.Text.DecoderFallbackException) { throw new BridgeException("SOURCE_ENCODING"); }
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { throw new BridgeException("TIMEOUT"); }
    }
    public Task<JsonElement> GetAsync(NovelSource source, CancellationToken token = default) => work.Run(async ct =>
    {
        await configuration.LoadAsync(ct); var item = await configuration.ReadDefinitionAsync(source, ct);
        return NovelJson.Value(new { source = sources.FirstOrDefault(value => value.InstallationId == item.InstallationId && value.Revision == item.Revision) ?? item.Source(), definition = EditableDefinition(item).ToJsonString() });
    }, token);
    private static JsonObject EditableDefinition(NovelSourceDefinition source)
    {
        var definition = JsonNode.Parse(source.Definition!)!.AsObject();
        definition["enabled"] = source.Enabled;
        definition["enabledExplore"] = source.EnabledExplore;
        definition["enabledSearch"] = source.EnabledSearch;
        return definition;
    }

    public Task<JsonElement> SaveAsync(NovelSource source, string definition, CancellationToken token = default) =>
        EditAsync(async ct =>
        {
            var saved = await configuration.SaveAsync(source, source.Protocol, definition, ct);
            return NovelJson.Value(new { source = saved.Source() });
        }, token);
    public Task<JsonElement> SaveDraftAsync(string protocol, string definition, CancellationToken token = default) =>
        EditAsync(async ct =>
        {
            var saved = await configuration.SaveAsync(null, protocol, definition, ct);
            return NovelJson.Value(new { source = saved.Source() });
        }, token);
    public Task<JsonElement> UpdateAsync(NovelSource source, object patch, CancellationToken token = default) =>
        EditAsync(async ct => { await configuration.UpdateAsync(source, NovelJson.Value(patch), ct);
            return NovelJson.Value(new { source = configuration.Sources.Single(s => s.InstallationId == source.InstallationId).Source() }); }, token);
    public Task<JsonElement> RemoveAsync(NovelSource source, CancellationToken token = default) =>
        EditAsync(async ct => { await configuration.RemoveAsync(source, ct); return NovelJson.Value(new { removed = true }); }, token);
    public Task<JsonElement> UpdateBatchAsync(IReadOnlyList<(NovelSource Source, object Patch)> updates, CancellationToken token = default) =>
        EditAsync(async ct => { await configuration.UpdateBatchAsync(updates.Select(update => (update.Source, NovelJson.Value(update.Patch))).ToArray(), ct); return NovelJson.Value(new { updated = true }); }, token);
    public Task<JsonElement> RemoveBatchAsync(IReadOnlyList<NovelSource> targets, CancellationToken token = default) =>
        EditAsync(async ct => { await configuration.RemoveBatchAsync(targets, ct); return NovelJson.Value(new { removed = true }); }, token);
    public Task<JsonElement> ExportAsync(string[] ids, CancellationToken token = default) => work.Run(async ct =>
    {
        await configuration.LoadAsync(ct);
        var byId = configuration.Sources.ToDictionary(s => s.InstallationId, StringComparer.Ordinal);
        var targets = new List<NovelSourceDefinition>(ids.Length);
        foreach (string id in ids)
        {
            if (!byId.TryGetValue(id, out var metadata)) throw new BridgeException("SOURCE_NOT_FOUND");
            targets.Add(metadata);
        }
        var definitions = await configuration.ReadDefinitionsAsync(targets, ct);
        using var stream = new MemoryStream(); using (var writer = new Utf8JsonWriter(stream)) { writer.WriteStartArray(); foreach (var definition in definitions) EditableDefinition(definition).WriteTo(writer); writer.WriteEndArray(); }
        string text = Encoding.UTF8.GetString(stream.ToArray());
        return NovelJson.Value(new { text });
    }, token);
    private Task<JsonElement> EditAsync(Func<CancellationToken, Task<JsonElement>> update, CancellationToken token) => work.Run(async ct =>
    {
        await changes.WaitAsync(ct);
        try
        {
            await configuration.LoadAsync(ct);
            var value = await update(ct);
            await PublishChangeAsync();
            return value;
        }
        finally { changes.Release(); }
    }, token);

    public async Task<string> ImageAsync(NovelSource source, string url, string bookUrl, string kind, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var value = await CallAsync("library.image", new { installationId = source.InstallationId, revision = source.Revision,
            url, bookUrl, kind }, CancellationToken.None);
        return NovelJson.Text(value, "reference");
    }
    public Task<byte[]> ReadImageAsync(string reference, CancellationToken token) => runtime is IRuntimeImageClient images
        ? images.ReadImageAsync(reference, token) : throw new BridgeException("CAPABILITY_UNAVAILABLE");
    internal static bool IsTransportEndedReleaseError(Exception error) => error switch
    {
        OperationCanceledException => true,
        ObjectDisposedException => true,
        InvalidOperationException { Message: "SHUTTING_DOWN" } => true,
        BridgeException { Code: "CLOSED" or "CANCELLED" or "DISCONNECTED" or "STALE_SESSION" } => true,
        _ => false
    };

    public async Task ReleaseImageAsync(string reference) => await CallAsync("library.releaseImage", new { reference }, CancellationToken.None);
    internal Task VisualAsync(Func<CancellationToken, Task> action, CancellationToken token = default) => work.Run(async ct =>
    { await action(ct); return true; }, token);
    internal Task VisualAsync(NovelBook book, Func<CancellationToken, Task> action, CancellationToken token) => VisualAsync(action, token);

    public static string BuildCoverAddress(string installationId, long revision, string coverUrl, string? bookUrl = null) =>
        revision <= 0 || string.IsNullOrWhiteSpace(installationId) || string.IsNullOrWhiteSpace(coverUrl) ? "" :
        "/novel-cover/v1?installationId=" + Uri.EscapeDataString(installationId) +
        "&revision=" + revision.ToString(CultureInfo.InvariantCulture) + "&coverUrl=" + Uri.EscapeDataString(coverUrl) +
        (bookUrl is null ? "" : "&bookUrl=" + Uri.EscapeDataString(bookUrl));
    public Task<byte[]?> LoadCoverBytesAsync(Uri uri, CancellationToken cancellationToken = default) =>
        LoadCoverBytesAsync(uri.IsAbsoluteUri ? uri.PathAndQuery : uri.OriginalString, cancellationToken);
    public Task<byte[]?> LoadCoverBytesAsync(string address, CancellationToken cancellationToken = default) => work.Run<byte[]?>(async _ =>
    {
        var parsed = Uri.TryCreate(address, UriKind.Absolute, out var parsedUri) ? parsedUri : null;
        var queryText = parsed?.Query.TrimStart('?') ?? address[(address.IndexOf('?') + 1)..];
        var query = queryText.Split('&', StringSplitOptions.RemoveEmptyEntries).Select(part => part.Split('=', 2))
            .Where(part => part.Length == 2).ToDictionary(part => Uri.UnescapeDataString(part[0]), part => Uri.UnescapeDataString(part[1]), StringComparer.Ordinal);
        await EnsureReadyAsync(cancellationToken);
        var source = sources.FirstOrDefault(s => s.InstallationId == query["installationId"])
            ?? throw new BridgeException("SOURCE_DISABLED");
        if (!long.TryParse(query["revision"], NumberStyles.None, CultureInfo.InvariantCulture, out long expectedRevision) ||
            source.Revision != expectedRevision)
            throw new BridgeException("STALE_SOURCE");
        if (!source.Enabled) throw new BridgeException("SOURCE_DISABLED");
        string? reference = null;
        bool readSucceeded = false;
        try
        {
            var image = await CallAsync("library.image", new { installationId = source.InstallationId, revision = source.Revision,
                url = query["coverUrl"], bookUrl = query.GetValueOrDefault("bookUrl", ""), kind = "cover" }, CancellationToken.None);
            reference = NovelJson.Text(image, "reference");
            byte[] bytes = await ReadImageAsync(reference, cancellationToken);
            readSucceeded = true;
            return bytes;
        }
        finally
        {
            if (reference is not null)
            {
                try { await ReleaseImageAsync(reference); }
                catch (Exception releaseError)
                {
                    if (!readSucceeded)
                    {
                        DebugLog.Warn(DebugCategories.Novel, "cover", "release.after_read_error", new { reference }, error: releaseError);
                    }
                    else if (IsTransportEndedReleaseError(releaseError))
                    {
                        DebugLog.Warn(DebugCategories.Novel, "cover", "release.transport_ended", new { reference }, error: releaseError);
                    }
                    else
                    {
                        DebugLog.Warn(DebugCategories.Novel, "cover", "release.failed", new { reference }, error: releaseError);
                        throw;
                    }
                }
            }
        }
    }, cancellationToken);
    public async Task PrepareShutdownAsync()
    {
        lock (gate) { webObservation?.Cancel(); foreach (var request in webRequests.Values) request.Cancel(); }
        await work.PauseAsync();
        Task[] pending; lock (gate) pending = interactions.Concat(webPumps).ToArray();
        await Task.WhenAll(pending);
    }
    private Task<IReadOnlyList<NovelSourceDefinition>> ExportAllDefinitionsAsync(CancellationToken token = default) =>
        work.Run(ct => configuration.ExportAllAsync(ct), token);
    private Task<JsonElement> ExportCookiesAsync(CancellationToken token = default) => work.Run(async ct =>
        (await CallAsync("library.exportCookies", new { }, ct)).GetProperty("items").Clone(), token);
    public async Task<JsonArray> ExportSourcesTransferJsonAsync(CancellationToken token = default)
    {
        var items = await ExportAllDefinitionsAsync(token);
        var itemsArr = new JsonArray();
        foreach (var s in items)
        {
            JsonNode? defNode = JsonNode.Parse(s.Definition!);
            itemsArr.Add(new JsonObject
            {
                ["installationId"] = s.InstallationId,
                ["name"] = s.Name,
                ["sourceUrl"] = s.SourceUrl,
                ["group"] = s.Group,
                ["order"] = s.Order,
                ["enabled"] = s.Enabled,
                ["enabledExplore"] = s.EnabledExplore,
                ["enabledSearch"] = s.EnabledSearch,
                ["protocol"] = s.Protocol,
                ["definition"] = defNode
            });
        }

        return itemsArr;
    }
    public Task<SettingsTransferGroupResult> ImportSourcesTransferJsonAsync(JsonElement items, CancellationToken token = default) =>
        work.Run(async ct =>
        {
            await changes.WaitAsync(ct);
            try
            {
                var result = await configuration.ReplaceAllAsync(items, ct);
                if (!result.Touched) return result;
                PublishConfiguration();
                try { await NotifyConfigurationAsync(); }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.Novel, "settings", "sources.apply_failed", error: error);
                    result.Warnings.Add("NOVEL_SOURCES_RUNTIME_NOT_APPLIED");
                }
                return result;
            }
            finally { changes.Release(); }
        }, token);

    /// <summary>Exports all novel sources in the frozen sync schema (Section 3 #4: protocolName + JSON string definition).</summary>
    public async Task<JsonArray> ExportSyncItemsAsync(CancellationToken token = default)
    {
        var items = await ExportAllDefinitionsAsync(token).ConfigureAwait(false);
        var arr = new JsonArray();
        foreach (var s in items)
        {
            arr.Add(new JsonObject
            {
                ["installationId"] = s.InstallationId,
                ["revision"] = s.Revision,
                ["name"] = s.Name,
                ["sourceUrl"] = s.SourceUrl,
                ["group"] = s.Group,
                ["order"] = s.Order,
                ["enabled"] = s.Enabled,
                ["enabledExplore"] = s.EnabledExplore,
                ["enabledSearch"] = s.EnabledSearch,
                ["protocolName"] = s.Protocol,
                ["definition"] = s.Definition ?? "{}"
            });
        }
        return arr;
    }

    /// <summary>Incrementally upserts or deletes a single novel source from cloud sync without replacing siblings (R3-05).</summary>
    public Task ApplyRemoteSourceAsync(string installationId, JsonElement? payload, bool deleted, long afterSeq = 0, bool forceOverwrite = false, CancellationToken token = default) =>
        work.Run(async ct =>
        {
            await changes.WaitAsync(ct);
            try
            {
                if (!await configuration.ApplyRemoteSingleAsync(installationId, payload, deleted, afterSeq, forceOverwrite, ct))
                    return true;
                PublishConfiguration();
                try { await NotifyConfigurationAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "settings", "sources.sync_apply_failed", error: error); }
                return true;
            }
            finally { changes.Release(); }
        }, token);

    /// <summary>Replaces all novel sources from shared config or fullReplace frozen items[] array.</summary>
    public Task ReplaceAllFromSyncAsync(JsonElement items, bool respectDirty = false, CancellationToken token = default) =>
        work.Run(async ct =>
        {
            await changes.WaitAsync(ct);
            try
            {
                if (!await configuration.ReplaceAllFromSyncAsync(items, respectDirty, ct))
                    return true;
                PublishConfiguration();
                try { await NotifyConfigurationAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "settings", "sources.sync_apply_failed", error: error); }
                return true;
            }
            finally { changes.Release(); }
        }, token);

    /// <summary>Prunes non-dirty novel sources missing from a fullReplace remote snapshot.</summary>
    public Task PruneMissingRemoteSourcesAsync(IReadOnlySet<string> keepIds, bool respectDirty = true, CancellationToken token = default) =>
        work.Run(async ct =>
        {
            await changes.WaitAsync(ct);
            try
            {
                if (!await configuration.PruneMissingRemoteAsync(keepIds, respectDirty, ct))
                    return true;
                PublishConfiguration();
                try { await NotifyConfigurationAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "settings", "sources.sync_apply_failed", error: error); }
                return true;
            }
            finally { changes.Release(); }
        }, token);

    public async Task<JsonArray> ExportCookiesTransferJsonAsync(CancellationToken token = default) =>
        (JsonArray)JsonNode.Parse((await ExportCookiesAsync(token)).GetRawText())!;

    public Task<SettingsTransferGroupResult> ImportCookiesTransferJsonAsync(JsonElement items, CancellationToken token = default) =>
        work.Run(async ct =>
        {
            var value = await CallAsync("library.replaceCookies", new { items }, ct);
            var result = new SettingsTransferGroupResult("novel", "cookies")
            {
                Applied = value.GetProperty("applied").GetInt32(),
                Removed = value.GetProperty("cleared").GetInt32(),
                Unchanged = value.GetProperty("unchanged").GetInt32(),
                Unadopted = value.GetProperty("skipped").GetInt32(),
                ExplicitlyCleared = value.GetProperty("mode").GetString() == "cleared"
            };
            if (result.Unadopted != 0) result.UnadoptedReasons.Add("INVALID_SOURCE_COOKIE");
            return result;
        }, token);
}
