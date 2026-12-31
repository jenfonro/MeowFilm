using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Capabilities.Library;
using MeowFilm.Core.Runtime;
using MeowFilm.Core;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Scripting;

public sealed record MusicScriptSiteCapability(string[] Actions, string[] Qualities)
{
    public bool SupportsAction(string action) => Actions.Contains(action, StringComparer.Ordinal);
    public bool SupportsQuality(string quality) => Qualities.Contains(quality, StringComparer.Ordinal);
    public bool ContentEquals(MusicScriptSiteCapability other) =>
        Actions.SequenceEqual(other.Actions, StringComparer.Ordinal) &&
        Qualities.SequenceEqual(other.Qualities, StringComparer.Ordinal);
}

public sealed record MusicScriptOrigin(string Kind, string? Host, string? Url);

public sealed record MusicScriptCheckSiteResult(string State, string? Quality, string? Sample, string? Code);

public sealed record MusicScriptCheckInfo(
    long CheckedAt,
    string? Failure,
    string Summary,
    IReadOnlyDictionary<string, MusicScriptCheckSiteResult> Sites);

public sealed record MusicScriptSourceItem(
    string InstallationId,
    string Name,
    string Version,
    bool Enabled,
    string State,
    MusicScriptOrigin Origin,
    bool RollbackAvailable,
    string ExecutionHash,
    IReadOnlyDictionary<string, MusicScriptSiteCapability>? Sites,
    IReadOnlyDictionary<string, MusicScriptSiteCapability>? Capabilities,
    MusicScriptCheckInfo? Check,
    string? ErrorCode = null,
    string? LastFailure = null,
    string? ContentHash = null);

public sealed record MusicScriptSourceSnapshot(long Revision, MusicScriptSourceItem[] Items);

public sealed record MusicScriptSourceDetail(MusicScriptSourceItem Item);

public sealed record MusicScriptCheckResult(MusicScriptSourceItem Item);

public sealed record MusicResolvedScriptAudio(
    Uri Uri,
    IReadOnlyDictionary<string, string> Headers,
    string SongId,
    string SourceKey,
    string InstallationId,
    string Platform,
    long Generation,
    string? ContentHash,
    string Quality,
    string RequestedQuality,
    long? ExpiresAt,
    double? Duration,
    bool PlaybackVerified,
    bool QualityVerified,
    string QualityPolicySignature,
    string QualityCacheSignature);

/// <summary>
/// Native adapter of the shared music source module. Installation facts, source
/// files, checks and guest storage are owned and persisted by the module; native
/// code forwards exact recording requests and returns raw lyric responses.
/// </summary>
public sealed class MusicScriptOwner : IAsyncDisposable
{
    private long sourceRevision = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    private readonly IRuntimeClient runtime;
    private readonly IStorageDatabase? dataDatabase;
    private readonly CancellationTokenSource lifetime = new();
    private readonly object activityGate = new();
    private bool closed, preparing;
    private int pending;
    private TaskCompletionSource drained = Complete();
    private Task? preparation, disposal;

    public MusicScriptOwner(IRuntimeClient runtime, IStorageDatabase? dataDatabase = null)
    {
        this.runtime = runtime;
        this.dataDatabase = dataDatabase;
    }

    public event Action? SourcesChanged;

    private void NotifySourcesChanged() => SourcesChanged?.Invoke();

    private static void NotifyNetworkOutboxCommitted(string installationId)
    {
        if (SyncOutboxHelper.IsApplyingRemote || string.IsNullOrWhiteSpace(installationId))
            return;
        SyncOutboxHelper.NotifyCommitted("music_sources", installationId);
    }

    private static TaskCompletionSource Complete() { var result = new TaskCompletionSource(); result.SetResult(); return result; }

    private string Code(Exception error) => error switch
    {
        MusicLibraryException e => e.Code,
        // A closed transport while this owner is open: the script service, not the request, is unavailable.
        BridgeException { Code: "CLOSED" } when !closed => "SCRIPT_RUNTIME_UNAVAILABLE",
        BridgeException when !closed && runtime is IRuntimeRecovery
            { State: RuntimeConnectionState.Failed or RuntimeConnectionState.Recovering } => "SCRIPT_RUNTIME_UNAVAILABLE",
        BridgeException e => e.Code,
        StorageException e => e.Error == StorageError.Unavailable ? "STORAGE_UNAVAILABLE" : "STORAGE",
        OperationCanceledException => "CANCELLED",
        JsonException or FormatException => "INVALID_REQUEST",
        _ => "SCRIPT_EXCEPTION"
    };

    private CancellationTokenSource Admit(CancellationToken token)
    {
        lock (activityGate)
        {
            MusicRules.Require(!closed && !preparing, "CLOSED");
            if (pending++ == 0) drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
            return CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
        }
    }

    private void Finish(CancellationTokenSource operation)
    {
        lock (activityGate)
        {
            if (--pending == 0) drained.TrySetResult();
        }
        operation.Dispose();
    }

    private async Task<T> RunAdmittedAsync<T>(Func<CancellationToken, Task<T>> action, CancellationToken cancellationToken)
    {
        CancellationTokenSource? operation = null;
        try
        {
            operation = Admit(cancellationToken);
            var token = operation.Token;
            token.ThrowIfCancellationRequested();
            return await action(token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
        catch (MusicLibraryException) { throw; }
        catch (Exception error) { throw new MusicLibraryException(Code(error)); }
        finally { if (operation is not null) Finish(operation); }
    }

    public Task<MusicScriptSourceSnapshot> ListSourcesAsync(CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token => ReadSnapshot(await ScriptAsync("sources.list", new { }, token).ConfigureAwait(false)), cancellationToken);

    public Task<MusicScriptSourceDetail> GetSourceDetailAsync(string installationId, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(installationId, 128));
            return ReadDetail(await ScriptAsync("sources.detail", new { installationId }, token).ConfigureAwait(false));
        }, cancellationToken);

    public Task<MusicScriptSourceDetail> DownloadAsync(string url, CancellationToken cancellationToken = default, string? installationId = null, bool? enabled = null) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(url, null));
            var parameters = new Dictionary<string, object?> { ["url"] = url };
            if (installationId is not null) parameters["installationId"] = installationId;
            if (enabled is not null) parameters["enabled"] = enabled.Value;
            if (SyncOutboxHelper.IsApplyingRemote) parameters["suppressOutbox"] = true;
            var detail = ReadDetail(await ScriptAsync("sources.download", parameters, token).ConfigureAwait(false));
            if (detail.Item.Origin.Kind == "network")
                NotifyNetworkOutboxCommitted(detail.Item.InstallationId);
            NotifySourcesChanged();
            return detail;
        }, cancellationToken);

    public Task<MusicScriptSourceDetail> EditAsync(string installationId, string? name = null, string? url = null,
        bool includeUrl = false, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(installationId, 128));
            var payload = new Dictionary<string, object?> { ["installationId"] = installationId };
            if (name is not null) payload["name"] = name;
            if (includeUrl) payload["url"] = url;
            if (SyncOutboxHelper.IsApplyingRemote) payload["suppressOutbox"] = true;
            var detail = ReadDetail(await ScriptAsync("sources.edit", payload, token).ConfigureAwait(false));
            if (detail.Item.Origin.Kind == "network")
                NotifyNetworkOutboxCommitted(detail.Item.InstallationId);
            NotifySourcesChanged();
            return detail;
        }, cancellationToken);

    public Task<MusicScriptSourceDetail> UpdateAsync(string installationId, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(installationId, 128));
            var payload = new Dictionary<string, object?> { ["installationId"] = installationId };
            if (SyncOutboxHelper.IsApplyingRemote) payload["suppressOutbox"] = true;
            var detail = ReadDetail(await ScriptAsync("sources.update", payload, token).ConfigureAwait(false));
            if (detail.Item.Origin.Kind == "network")
                NotifyNetworkOutboxCommitted(detail.Item.InstallationId);
            NotifySourcesChanged();
            return detail;
        }, cancellationToken);

    public Task<MusicScriptSourceDetail> RollbackAsync(string installationId, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(installationId, 128));
            var payload = new Dictionary<string, object?> { ["installationId"] = installationId };
            if (SyncOutboxHelper.IsApplyingRemote) payload["suppressOutbox"] = true;
            var detail = ReadDetail(await ScriptAsync("sources.rollback", payload, token).ConfigureAwait(false));
            if (detail.Item.Origin.Kind == "network")
                NotifyNetworkOutboxCommitted(detail.Item.InstallationId);
            NotifySourcesChanged();
            return detail;
        }, cancellationToken);

    public Task<MusicScriptSourceDetail> SetEnabledAsync(string installationId, bool enabled, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(installationId, 128));
            var payload = new Dictionary<string, object?> { ["installationId"] = installationId };
            if (SyncOutboxHelper.IsApplyingRemote) payload["suppressOutbox"] = true;
            var detail = ReadDetail(await ScriptAsync(enabled ? "sources.enable" : "sources.disable", payload, token).ConfigureAwait(false));
            if (detail.Item.Origin.Kind == "network")
                NotifyNetworkOutboxCommitted(detail.Item.InstallationId);
            NotifySourcesChanged();
            return detail;
        }, cancellationToken);

    public Task<bool> RemoveAsync(string installationId, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(installationId, 128));
            var payload = new Dictionary<string, object?> { ["installationId"] = installationId };
            if (SyncOutboxHelper.IsApplyingRemote) payload["suppressOutbox"] = true;
            var result = await ScriptAsync("sources.remove", payload, token).ConfigureAwait(false);
            bool removed = result.GetProperty("removed").GetBoolean();
            if (removed)
            {
                NotifyNetworkOutboxCommitted(installationId);
                NotifySourcesChanged();
            }
            return removed;
        }, cancellationToken);

    public Task<MusicScriptCheckResult> CheckSourceAsync(string installationId, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            MusicRules.Require(MusicRules.IsValidId(installationId, 128));
            var result = await ScriptAsync("sources.check", new { installationId }, token).ConfigureAwait(false);
            MusicRules.Require(result.TryGetProperty("item", out var item) && item.ValueKind == JsonValueKind.Object, "INVALID_RESPONSE");
            return new MusicScriptCheckResult(ReadItem(item));
        }, cancellationToken);

    /// <summary>Imports one caller-owned selected-file snapshot, or updates the specified
    /// installation. Borrows source until the task settles, including cancellation.
    /// The runtime owns the complete candidate and installation facts.</summary>
    public Task<MusicScriptSourceDetail> AddAsync(ReadOnlyMemory<byte> source, string basename,
        string? installationId = null, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async token =>
        {
            string id = installationId ?? Guid.NewGuid().ToString("D");
            long sourceRevision = Interlocked.Increment(ref this.sourceRevision);
            ScriptValue(await runtime.UploadSourceAsync("music", id, sourceRevision, source, basename, token).ConfigureAwait(false));
            var detail = ReadDetail(await ScriptAsync(installationId is null ? "sources.add" : "sources.update",
                new { installationId = id, sourceRevision }, token).ConfigureAwait(false));
            NotifySourcesChanged();
            return detail;
        }, cancellationToken);

    /// <summary>One musicUrl request for one exact quality. Ordering, fallback and
    /// caching belong to the playback selection session, not to this adapter.</summary>
    public Task<MusicResolvedScriptAudio> ResolveOnlineAsync(
        string installationId,
        string platform,
        MusicSongRecord songRecord,
        string quality,
        string? sourceKey = null,
        string? qualityPolicySignature = null,
        string? qualityCacheSignature = null,
        CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(async external =>
        {
            string id = MusicRules.RequireId(installationId, 128);
            MusicRules.Require(NativeMusicSong.Platforms.Contains(platform));
            MusicRules.Require(MusicQualityPolicy.LxTypes.Contains(quality), "QUALITY_UNAVAILABLE");
            var song = songRecord;
            var token = external;
            var selected = SelectRecording(song, platform, sourceKey);
            MusicRules.Require(NativeMusicSong.HasRecordingQuality(selected.Source!, quality), "RECORDING_QUALITY_UNAVAILABLE");
            var result = await ScriptAsync("resolve", new
            {
                installationId = id, platform, quality,
                musicInfo = MusicNodeSongCodec.MusicInfoToElement(selected.Source!, clampNonNegativeDuration: true)
            }, token, readOnly: true).ConfigureAwait(false);
            MusicRules.Require(ReadString(result, "installationId") == id &&
                ReadString(result, "platform") == platform &&
                ReadString(result, "quality") == quality, "TARGET_CHANGED");
            long generation = ReadInt64(result, "generation", 1);
            string signature = MusicNodeSongCodec.HashJsonObject(w =>
            {
                w.WriteString("contract", "music.quality.cache.v1");
                w.WriteString("policy", qualityPolicySignature ?? "");
                w.WriteString("installation", id);
                w.WriteString("platform", platform);
                w.WritePropertyName("content");
                if (result.TryGetProperty("contentHash", out var ch)) ch.WriteTo(w); else w.WriteNullValue();
                w.WriteString("sourceKey", selected.Key);
                w.WritePropertyName("recording");
                MusicNodeSongCodec.WriteMusicInfo(w, selected.Source!);
                w.WriteString("songId", song.SongId);
                if (song.Duration is { } dur) w.WriteNumber("duration", dur); else w.WriteNull("duration");
                w.WriteString("quality", quality);
            });
            if (qualityCacheSignature is not null)
                MusicRules.Require(MusicRules.RequireId(qualityCacheSignature, 64) == signature, "QUALITY_CACHE_CHANGED");
            string rawUrl = ReadString(result, "url");
            Uri? uri = null;
            MusicRules.Require(
                rawUrl.Length > 0 &&
                Uri.TryCreate(rawUrl, UriKind.Absolute, out uri) &&
                uri.Scheme is "http" or "https" && uri.UserInfo.Length == 0,
                "INVALID_MEDIA_CANDIDATE");
            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (result.TryGetProperty("headers", out var hdr) && hdr.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in hdr.EnumerateObject())
                {
                    MusicRules.Require(prop.Value.ValueKind == JsonValueKind.String, "INVALID_MEDIA_CANDIDATE");
                    headers[prop.Name] = prop.Value.GetString()!;
                }
            }
            long? expiresAt = null;
            if (result.TryGetProperty("expiresAt", out var exp) && exp.ValueKind != JsonValueKind.Null)
            {
                long expVal = 0;
                MusicRules.Require(exp.ValueKind == JsonValueKind.Number && exp.TryGetInt64(out expVal), "INVALID_MEDIA_CANDIDATE");
                MusicRules.Require(expVal > DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), "EXPIRED_MEDIA_CANDIDATE");
                expiresAt = expVal;
            }
            double? duration = null;
            if (result.TryGetProperty("duration", out var d) && d.ValueKind != JsonValueKind.Null)
            {
                double durVal = 0;
                MusicRules.Require(d.ValueKind == JsonValueKind.Number && d.TryGetDouble(out durVal) &&
                    double.IsFinite(durVal) && durVal >= 0, "INVALID_MEDIA_CANDIDATE");
                duration = durVal;
            }
            string? contentHash = result.TryGetProperty("contentHash", out var hash) && hash.ValueKind == JsonValueKind.String
                ? hash.GetString() : null;
            return new MusicResolvedScriptAudio(
                Uri: uri!,
                Headers: headers,
                SongId: song.SongId,
                SourceKey: selected.Key,
                InstallationId: id,
                Platform: platform,
                Generation: generation,
                ContentHash: contentHash,
                Quality: quality,
                RequestedQuality: quality,
                ExpiresAt: expiresAt,
                Duration: duration,
                PlaybackVerified: false,
                QualityVerified: false,
                QualityPolicySignature: qualityPolicySignature ?? "",
                QualityCacheSignature: signature);
        }, cancellationToken);

    public Task<JsonElement> InvokeLyricsAsync(string installationId, string platform, MusicSongRecord song,
        string? sourceKey = null, CancellationToken cancellationToken = default) =>
        RunAdmittedAsync(token =>
        {
            var selected = SelectRecording(song, platform, sourceKey);
            var info = selected.Source is null ? MusicNodeSongCodec.BuildObject(_ => { })
                : MusicNodeSongCodec.MusicInfoToElement(selected.Source, clampNonNegativeDuration: true);
            return ScriptValueAsync("invoke", new { installationId, siteId = platform, operation = "lyric",
                payload = new { musicInfo = info } }, token, readOnly: true);
        }, cancellationToken);

    private static MusicScriptSourceSnapshot ReadSnapshot(JsonElement value)
    {
        long revision = ReadInt64(value, "revision", 0);
        MusicRules.Require(value.TryGetProperty("items", out var itemsEl) && itemsEl.ValueKind == JsonValueKind.Array, "INVALID_RESPONSE");
        var items = new List<MusicScriptSourceItem>();
        foreach (var entry in itemsEl.EnumerateArray())
            items.Add(ReadItem(entry));
        return new MusicScriptSourceSnapshot(revision, items.ToArray());
    }

    private static MusicScriptSourceDetail ReadDetail(JsonElement value)
    {
        MusicRules.Require(value.TryGetProperty("item", out var itemEl) && itemEl.ValueKind == JsonValueKind.Object, "INVALID_RESPONSE");
        return new MusicScriptSourceDetail(ReadItem(itemEl));
    }

    private static MusicScriptSourceItem ReadItem(JsonElement value)
    {
        MusicRules.Require(value.ValueKind == JsonValueKind.Object, "INVALID_RESPONSE");
        string id = ReadString(value, "installationId");
        MusicRules.Require(id.Length >= 8 && id.Length <= 128, "INVALID_RESPONSE");
        MusicRules.Require(value.TryGetProperty("origin", out var originEl) && originEl.ValueKind == JsonValueKind.Object, "INVALID_RESPONSE");
        string originKind = ReadString(originEl, "kind");
        var origin = new MusicScriptOrigin(
            Kind: originKind,
            Host: ReadOptionalString(originEl, "host"),
            Url: ReadOptionalString(originEl, "url"));
        var sites = value.TryGetProperty("sites", out var sitesEl) ? ReadCapabilities(sitesEl) : null;
        var capabilities = value.TryGetProperty("capabilities", out var capEl) ? ReadCapabilities(capEl) : null;
        var check = value.TryGetProperty("check", out var checkEl) ? ReadCheck(checkEl) : null;
        return new MusicScriptSourceItem(
            InstallationId: id,
            Name: ReadString(value, "name"),
            Version: ReadString(value, "version"),
            Enabled: value.TryGetProperty("enabled", out var en) && en.ValueKind == JsonValueKind.True,
            State: ReadString(value, "state"),
            Origin: origin,
            RollbackAvailable: value.TryGetProperty("rollbackAvailable", out var rb) && rb.ValueKind == JsonValueKind.True,
            ExecutionHash: ReadString(value, "executionHash"),
            Sites: sites,
            Capabilities: capabilities,
            Check: check,
            ErrorCode: ReadOptionalString(value, "errorCode"),
            LastFailure: ReadOptionalString(value, "lastFailure"),
            ContentHash: ReadOptionalString(value, "contentHash"));
    }

    private static IReadOnlyDictionary<string, MusicScriptSiteCapability>? ReadCapabilities(JsonElement element)
    {
        if (element.ValueKind != JsonValueKind.Object) return null;
        var map = new Dictionary<string, MusicScriptSiteCapability>(StringComparer.Ordinal);
        foreach (var prop in element.EnumerateObject())
        {
            if (prop.Value.ValueKind != JsonValueKind.Object) continue;
            var actions = ReadStringArray(prop.Value, "actions");
            var qualities = ReadStringArray(prop.Value, "qualitys");
            map[prop.Name] = new MusicScriptSiteCapability(actions, qualities);
        }
        return map;
    }

    private static MusicScriptCheckInfo? ReadCheck(JsonElement element)
    {
        if (element.ValueKind != JsonValueKind.Object) return null;
        long checkedAt = element.TryGetProperty("checkedAt", out var at) && at.ValueKind == JsonValueKind.Number && at.TryGetInt64(out var ts) ? ts : 0;
        var sites = new Dictionary<string, MusicScriptCheckSiteResult>(StringComparer.Ordinal);
        if (element.TryGetProperty("sites", out var sitesEl) && sitesEl.ValueKind == JsonValueKind.Object)
        {
            foreach (var prop in sitesEl.EnumerateObject())
            {
                if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                sites[prop.Name] = new MusicScriptCheckSiteResult(
                    State: ReadString(prop.Value, "state"),
                    Quality: ReadOptionalString(prop.Value, "quality"),
                    Sample: ReadOptionalString(prop.Value, "sample"),
                    Code: ReadOptionalString(prop.Value, "code"));
            }
        }
        return new MusicScriptCheckInfo(
            CheckedAt: checkedAt,
            Failure: ReadOptionalString(element, "failure"),
            Summary: ReadString(element, "summary"),
            Sites: sites);
    }

    private static string[] ReadStringArray(JsonElement obj, string prop)
    {
        if (!obj.TryGetProperty(prop, out var el) || el.ValueKind != JsonValueKind.Array) return [];
        var list = new List<string>();
        foreach (var item in el.EnumerateArray())
            if (item.ValueKind == JsonValueKind.String && item.GetString() is { } s)
                list.Add(s);
        return list.ToArray();
    }

    private static string ReadString(JsonElement obj, string prop)
    {
        MusicRules.Require(obj.TryGetProperty(prop, out var el) && el.ValueKind == JsonValueKind.String, "INVALID_RESPONSE");
        return el.GetString()!;
    }

    private static string? ReadOptionalString(JsonElement obj, string prop) =>
        obj.TryGetProperty(prop, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString() : null;

    private static long ReadInt64(JsonElement obj, string prop, long min)
    {
        long val = 0;
        MusicRules.Require(obj.TryGetProperty(prop, out var el) && el.ValueKind == JsonValueKind.Number &&
            el.TryGetInt64(out val) && val >= min, "INVALID_RESPONSE");
        return val;
    }

    private static (string Key, MusicSongSourceRecord? Source) SelectRecording(MusicSongRecord song, string platform, string? selectedKey)
    {
        if (platform == "local")
        {
            MusicRules.Require(!NativeMusicSong.IsOnline(song), "TARGET_CHANGED");
            return (MusicRules.RequireId(song.SongId), null);
        }
        var records = song.Sources
            .Where(s => s.Platform == platform && (selectedKey is null || s.SourceKey == selectedKey)).ToArray();
        MusicRules.Require(records.Length == 1, records.Length > 0 ? "TARGET_REQUIRED" : "RECORDING_UNAVAILABLE");
        return (records[0].SourceKey, records[0]);
    }

    private async Task<JsonElement> ScriptAsync(string operation, object parameters, CancellationToken token, bool readOnly = false)
    {
        var value = await ScriptValueAsync(operation, parameters, token, readOnly).ConfigureAwait(false);
        MusicRules.Require(value.ValueKind == JsonValueKind.Object);
        return value;
    }

    private async Task<JsonElement> ScriptValueAsync(string operation, object parameters, CancellationToken token, bool readOnly)
    {
        var method = "music.script." + operation;
        var reply = readOnly ? await runtime.CallReadAsync(method, parameters, token).ConfigureAwait(false)
            : await runtime.CallAsync(method, parameters, token).ConfigureAwait(false);
        return ScriptValue(reply).Clone();
    }

    private static JsonElement ScriptValue(JsonElement reply)
    {
        if (!reply.GetProperty("ok").GetBoolean())
            throw new MusicLibraryException(reply.GetProperty("code").GetString()!);
        return reply.GetProperty("value");
    }

    public Task PrepareShutdownAsync(CancellationToken cancellationToken = default)
    {
        bool cancel = false;
        Task task;
        lock (activityGate)
        {
            if (preparation is null)
            {
                preparing = true;
                cancel = true;
                preparation = drained.Task;
            }
            task = preparation;
        }
        if (cancel) CancelLifetime();
        return task.WaitAsync(cancellationToken);
    }

    public ValueTask DisposeAsync()
    {
        lock (activityGate) return new(disposal ??= DisposeCoreAsync());
    }

    private async Task DisposeCoreAsync()
    {
        await Task.Yield();
        lock (activityGate) closed = true;
        CancelLifetime();
        try { await PrepareShutdownAsync().ConfigureAwait(false); }
        finally { lifetime.Dispose(); }
        // The App owns the runtime; its shutdown closes the shared module and every instance.
    }
    private void CancelLifetime()
    {
        try { lifetime.Cancel(); }
        catch (AggregateException) { }
        catch (ObjectDisposedException) { }
    }
    public async Task<JsonArray> ExportNetworkTransferJsonAsync(CancellationToken ct = default)
    {
        var arr = new JsonArray();
        var list = await ListSourcesAsync(ct);
        foreach (var item in list.Items)
        {
            if (item.Origin.Kind != "network") continue;
            string? url = item.Origin.Url;
            if (string.IsNullOrWhiteSpace(url)) continue;
            arr.Add(new JsonObject
            {
                ["installationId"] = item.InstallationId,
                ["name"] = item.Name,
                ["sourceUrl"] = url,
                ["enabled"] = item.Enabled
            });
        }

        return arr;
    }
    public async Task<SettingsTransferGroupResult> ImportNetworkTransferJsonAsync(JsonElement scriptsEl, CancellationToken ct = default)
    {
        var result = new SettingsTransferGroupResult("music", "scripts");
        if (scriptsEl.ValueKind != JsonValueKind.Array) return result.AddUnadopted("invalid_scripts");
        var entries = new List<(JsonElement Item, string Url, string? Id, string? Name, bool? Enabled)>();
        foreach (var item in scriptsEl.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object || !TryGetString(item, "sourceUrl", out var raw) || !Uri.TryCreate(raw.Trim(), UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") || !string.IsNullOrEmpty(uri.UserInfo) || raw.Any(char.IsControl)) { result.AddUnadopted("invalid_script"); continue; }
            string? normalizedId = null;
            if (item.TryGetProperty("installationId", out var idValue))
            {
                if (idValue.ValueKind != JsonValueKind.String || !Guid.TryParse(idValue.GetString(), out var parsedId)) { result.AddUnadopted("invalid_installation_id"); continue; }
                normalizedId = parsedId.ToString("D");
            }
            bool? enabled = null;
            if (item.TryGetProperty("enabled", out var enabledValue))
            { if (enabledValue.ValueKind is JsonValueKind.True or JsonValueKind.False) enabled = enabledValue.GetBoolean(); else { result.AddUnadopted("invalid_enabled"); continue; } }
            entries.Add((Item: item, Url: raw.Trim(), Id: normalizedId,
                Name: TryGetString(item, "name", out var n) && !string.IsNullOrWhiteSpace(n) ? n.Trim() : null,
                Enabled: enabled));
        }
        if (entries.Count == 0 && scriptsEl.GetArrayLength() > 0) return result;
        var current = await ListSourcesAsync(ct); var locals = current.Items.Where(i => i.Origin.Kind == "network").ToList();
        var claimed = new HashSet<string>(StringComparer.OrdinalIgnoreCase); var addedIds = new List<string>(); var retained = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        static string Norm(string raw) { var builder = new UriBuilder(new Uri(raw)) { Fragment = "" }; builder.Scheme = builder.Scheme.ToLowerInvariant(); builder.Host = builder.Host.ToLowerInvariant(); if (builder.Scheme == "http" && builder.Port == 80 || builder.Scheme == "https" && builder.Port == 443) builder.Port = -1; return builder.Uri.AbsoluteUri; }
        var exact = entries.Select(e => locals.FirstOrDefault(i =>
            i.InstallationId.Equals(e.Id, StringComparison.OrdinalIgnoreCase) && claimed.Add(i.InstallationId))).ToArray();
        try
        {
            for (int index = 0; index < entries.Count; index++)
            {
                ct.ThrowIfCancellationRequested();
                var e = entries[index];
                var existing = exact[index];
                existing ??= locals.FirstOrDefault(i => !claimed.Contains(i.InstallationId) && i.Origin.Url is not null && Norm(i.Origin.Url) == Norm(e.Url));
                MusicScriptSourceDetail detail;
                if (existing is not null)
                {
                    claimed.Add(existing.InstallationId); retained.Add(existing.InstallationId);
                    bool sameUrl = existing.Origin.Url is not null && Norm(existing.Origin.Url) == Norm(e.Url);
                    bool targetEnabled = e.Enabled ?? existing.Enabled;
                    bool changed = !sameUrl || targetEnabled != existing.Enabled || e.Name is not null && e.Name != existing.Name;
                    if (sameUrl) detail = new(existing);
                    else detail = await DownloadAsync(e.Url, ct, existing.InstallationId, targetEnabled);
                    if (e.Name is not null && e.Name != detail.Item.Name) detail = await EditAsync(detail.Item.InstallationId, e.Name, cancellationToken: ct);
                    if (sameUrl && e.Enabled is not null && targetEnabled != existing.Enabled) await SetEnabledAsync(detail.Item.InstallationId, targetEnabled, cancellationToken: ct);
                    if (changed) result.Applied++; else result.Unchanged++;
                }
                else
                {
                    detail = await DownloadAsync(e.Url, ct, e.Id is not null && !current.Items.Any(i => i.InstallationId.Equals(e.Id, StringComparison.OrdinalIgnoreCase)) ? e.Id : null, e.Enabled ?? false);
                    if (e.Name is not null && e.Name != detail.Item.Name) detail = await EditAsync(detail.Item.InstallationId, e.Name, cancellationToken: ct);
                    addedIds.Add(detail.Item.InstallationId);
                    result.Applied++;
                }
            }
            if (result.Unadopted == 0)
            {
                foreach (var old in locals)
                    if (!retained.Contains(old.InstallationId)) { await RemoveAsync(old.InstallationId, ct); result.Removed++; }
            }
            if (scriptsEl.GetArrayLength() == 0) result.ExplicitlyCleared = true;
        }
        catch { foreach (var id in addedIds) { try { await RemoveAsync(id, CancellationToken.None); } catch { } } throw; }
        return result;
    }

    /// <summary>Encodes a network music source in the frozen cross-platform sync schema (Section 3 #3 + #14).</summary>
    public static JsonObject EncodeSyncItem(MusicScriptSourceItem item) => new()
    {
        ["installationId"] = item.InstallationId,
        ["name"] = item.Name,
        ["enabled"] = item.Enabled,
        ["originKind"] = item.Origin.Kind,
        ["originUrl"] = item.Origin.Url ?? "",
        ["currentHash"] = item.ContentHash ?? "",
        ["currentVersion"] = item.Version
    };

    /// <summary>Exports all network music sources in the frozen sync schema.</summary>
    public async Task<JsonArray> ExportSyncItemsAsync(CancellationToken ct = default)
    {
        var arr = new JsonArray();
        var list = await ListSourcesAsync(ct).ConfigureAwait(false);
        foreach (var item in list.Items)
        {
            if (item.Origin.Kind != "network" || string.IsNullOrWhiteSpace(item.Origin.Url)) continue;
            arr.Add(EncodeSyncItem(item));
        }
        return arr;
    }

    /// <summary>
    /// Incrementally upserts or deletes a single network music source by installationId without touching siblings (R3-05 + #14 + #15).
    /// </summary>
    public async Task ApplyRemoteSyncItemAsync(string installationId, JsonElement? payload, bool deleted, long afterSeq = 0, bool forceOverwrite = false, CancellationToken ct = default)
    {
        if (!forceOverwrite && dataDatabase is not null &&
            await SyncOutboxHelper.HasNewerOutboxAsync(dataDatabase, "music_sources", installationId, afterSeq, ct).ConfigureAwait(false))
            return;

        var current = await ListSourcesAsync(ct).ConfigureAwait(false);
        var existing = current.Items.FirstOrDefault(i => i.InstallationId.Equals(installationId, StringComparison.OrdinalIgnoreCase));

        if (deleted || payload is not { ValueKind: JsonValueKind.Object } obj)
        {
            if (existing is { Origin.Kind: "network" })
                await RemoveAsync(existing.InstallationId, ct).ConfigureAwait(false);
            return;
        }

        string url = TryGetString(obj, "originUrl", out var rawUrl) ? rawUrl.Trim() : "";
        if (string.IsNullOrWhiteSpace(url) || !Uri.TryCreate(url, UriKind.Absolute, out var uri) ||
            uri.Scheme is not ("http" or "https") || !string.IsNullOrEmpty(uri.UserInfo) || url.Any(char.IsControl))
            return;
        string? name = TryGetString(obj, "name", out var rawName) && !string.IsNullOrWhiteSpace(rawName) ? rawName.Trim() : null;
        bool enabled = TryGetBool(obj, "enabled", out bool en) ? en : (existing?.Enabled ?? true);
        string? remoteHash = TryGetString(obj, "currentHash", out var rawHash) && !string.IsNullOrWhiteSpace(rawHash) ? rawHash.Trim() : null;

        if (existing is not null)
        {
            if (existing.Origin.Kind != "network") return;
            bool sameUrl = string.Equals(existing.Origin.Url?.Trim(), url, StringComparison.Ordinal);
            // #14: even with identical originUrl, if remote currentHash is non-empty and differs from local ContentHash, re-download!
            bool needsDownload = !sameUrl || (remoteHash is not null && !string.Equals(existing.ContentHash, remoteHash, StringComparison.OrdinalIgnoreCase));
            MusicScriptSourceDetail detail = needsDownload
                ? await DownloadAsync(url, ct, existing.InstallationId, enabled).ConfigureAwait(false)
                : new(existing);
            if (name is not null && name != detail.Item.Name)
                detail = await EditAsync(detail.Item.InstallationId, name, cancellationToken: ct).ConfigureAwait(false);
            if (!needsDownload && enabled != existing.Enabled)
                await SetEnabledAsync(detail.Item.InstallationId, enabled, cancellationToken: ct).ConfigureAwait(false);
        }
        else
        {
            var detail = await DownloadAsync(url, ct, installationId, enabled).ConfigureAwait(false);
            if (name is not null && name != detail.Item.Name)
                await EditAsync(detail.Item.InstallationId, name, cancellationToken: ct).ConfigureAwait(false);
        }
    }

    /// <summary>Replaces all network music sources from a shared config or fullReplace items array (Section 3 #3).</summary>
    public async Task ReplaceRemoteSyncItemsAsync(JsonElement itemsEl, bool respectDirty = false, CancellationToken ct = default)
    {
        if (itemsEl.ValueKind != JsonValueKind.Array) return;
        var keepIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var item in itemsEl.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object) continue;
            if (!TryGetString(item, "installationId", out var id) || string.IsNullOrWhiteSpace(id)) continue;
            keepIds.Add(id);
            await ApplyRemoteSyncItemAsync(id, item, deleted: false, afterSeq: 0, forceOverwrite: !respectDirty, ct).ConfigureAwait(false);
        }
        await PruneMissingRemoteNetworkScriptsAsync(keepIds, respectDirty, ct).ConfigureAwait(false);
    }

    /// <summary>Prunes network music sources missing from a remote snapshot (respecting dirty outbox keys if requested).</summary>
    public async Task PruneMissingRemoteNetworkScriptsAsync(IReadOnlySet<string> keepIds, bool respectDirty = true, CancellationToken ct = default)
    {
        HashSet<string> dirty = [];
        if (respectDirty && dataDatabase is not null)
        {
            dirty = await dataDatabase.ReadAsync(db =>
                db.Query("SELECT DISTINCT entity_key FROM sync_outbox_events WHERE domain='music_sources'", r => r.GetString(0))
                    .ToHashSet(StringComparer.OrdinalIgnoreCase), ct).ConfigureAwait(false);
        }
        var current = await ListSourcesAsync(ct).ConfigureAwait(false);
        foreach (var item in current.Items)
        {
            if (item.Origin.Kind != "network") continue;
            if (keepIds.Contains(item.InstallationId) || dirty.Contains(item.InstallationId)) continue;
            await RemoveAsync(item.InstallationId, ct).ConfigureAwait(false);
        }
    }
}
