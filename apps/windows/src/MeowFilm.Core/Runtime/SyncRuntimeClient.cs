using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace MeowFilm.Core.Runtime;

/// <summary>Strongly-typed C# DTOs and thin RPC client for the 25 /v1/sync/* methods (sync.runtime.v1).</summary>
public sealed class SyncRuntimeClient(IRuntimeClient runtime)
{
    public const string Contract = "sync.runtime.v1";

    private static readonly JsonSerializerOptions RequestJsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never
    };

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private async Task<JsonElement> CallAsync(string operation, object? payload = null, CancellationToken cancellationToken = default, TimeSpan? timeout = null)
    {
        JsonElement wirePayload = payload is JsonElement existing
            ? existing
            : JsonSerializer.SerializeToElement(payload ?? new { }, RequestJsonOptions);
        var envelope = timeout is { } deadline
            ? await runtime.CallAsync("sync." + operation, wirePayload, deadline, cancellationToken).ConfigureAwait(false)
            : await runtime.CallAsync("sync." + operation, wirePayload, cancellationToken).ConfigureAwait(false);
        return RuntimeHttpProtocol.UnwrapModuleResult(envelope, Contract).Clone();
    }

    private static T Decode<T>(JsonElement element)
    {
        var value = element.Deserialize<T>(JsonOptions);
        return value is not null ? value : throw new BridgeException("INVALID_RESPONSE");
    }

    public async Task<SyncProfileSnapshot> GetProfileAsync(CancellationToken token = default)
    {
        var value = await CallAsync("profile.get", new { }, token).ConfigureAwait(false);
        return Decode<SyncProfileSnapshot>(value.GetProperty("profile"));
    }

    public async Task<SyncProfileSaveResult> SaveProfileAsync(SyncProfileSaveRequest request, CancellationToken token = default)
    {
        var value = await CallAsync("profile.save", request, token, TimeSpan.FromSeconds(45)).ConfigureAwait(false);
        return Decode<SyncProfileSaveResult>(value);
    }

    public async Task<SyncServerSetupResult> SetupServerAsync(string mode, string? username = null, string? password = null, CancellationToken token = default)
    {
        var value = await CallAsync("server.setup", new { mode, username, password }, token, TimeSpan.FromSeconds(45)).ConfigureAwait(false);
        return Decode<SyncServerSetupResult>(value);
    }

    public async Task<SyncResolveInitialResult> ResolveInitialAsync(
        string strategy,
        IReadOnlyList<SyncPushEventInput>? localRecords = null,
        SyncQueuePutRequest? localQueue = null,
        CancellationToken token = default)
    {
        object payload = strategy == "use_local"
            ? new { strategy, localRecords = localRecords ?? [], localQueue }
            : new { strategy };
        var value = await CallAsync("connect.resolveInitial", payload, token, TimeSpan.FromSeconds(90)).ConfigureAwait(false);
        return Decode<SyncResolveInitialResult>(value);
    }

    public async Task<SyncProfileSnapshot> CancelPendingConnectAsync(CancellationToken token = default)
    {
        var value = await CallAsync("connect.cancelPending", new { }, token).ConfigureAwait(false);
        return Decode<SyncProfileSnapshot>(value.GetProperty("profile"));
    }

    public async Task<bool> ChangePasswordAsync(string oldPassword, string newPassword, CancellationToken token = default)
    {
        var value = await CallAsync("password.change", new { oldPassword, newPassword }, token, TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        return value.TryGetProperty("updated", out var prop) && prop.GetBoolean();
    }

    public async Task<IReadOnlyList<SyncServerUser>> ListUsersAsync(CancellationToken token = default)
    {
        var value = await CallAsync("users.list", new { }, token, TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        return Decode<SyncUserListResponse>(value).Users;
    }

    public async Task<SyncServerUser> CreateUserAsync(string username, string password, string role = "user", CancellationToken token = default)
    {
        var value = await CallAsync("users.create", new { username, password, role }, token, TimeSpan.FromSeconds(45)).ConfigureAwait(false);
        return Decode<SyncServerUser>(value.GetProperty("user"));
    }

    public async Task<SyncServerUser> UpdateUserAsync(string username, string? password = null, string? role = null, CancellationToken token = default)
    {
        // #21: omit null optional fields so Node's !== undefined validation never rejects password: null / role: null.
        var payload = new JsonObject { ["username"] = username };
        if (password is not null) payload["password"] = password;
        if (role is not null) payload["role"] = role;
        var value = await CallAsync("users.update", JsonSerializer.SerializeToElement(payload), token, TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        return Decode<SyncServerUser>(value.GetProperty("user"));
    }

    public async Task<bool> DeleteUserAsync(string username, CancellationToken token = default)
    {
        var value = await CallAsync("users.delete", new { username }, token, TimeSpan.FromSeconds(45)).ConfigureAwait(false);
        return value.TryGetProperty("deleted", out var prop) && prop.GetBoolean();
    }

    public async Task<SyncPackageExportResult> ExportPackageAsync(string username, string? password, SyncPackagePresets presets, CancellationToken token = default)
    {
        var value = await CallAsync("package.export", new { username, password = password ?? "", presets }, token).ConfigureAwait(false);
        return Decode<SyncPackageExportResult>(value);
    }

    public async Task<SyncPackageImportResult> ImportPackageAsync(string text, bool applyDraft = true, CancellationToken token = default)
    {
        var value = await CallAsync("package.import", new { text, applyDraft }, token).ConfigureAwait(false);
        return Decode<SyncPackageImportResult>(value);
    }

    public async Task<SyncSubdirMigrateResult> MigrateSubdirAsync(string newBasePath, CancellationToken token = default)
    {
        var value = await CallAsync("subdir.migrate", new { newBasePath }, token, TimeSpan.FromMinutes(10)).ConfigureAwait(false);
        return Decode<SyncSubdirMigrateResult>(value);
    }

    public async Task<SyncPushPrepareResult> PreparePushAsync(CancellationToken token = default)
    {
        var value = await CallAsync("push.prepare", new { }, token).ConfigureAwait(false);
        return Decode<SyncPushPrepareResult>(value);
    }

    public async Task<SyncPushExecuteResult> ExecutePushAsync(IReadOnlyList<SyncPushEventInput> events, bool includeNodeOutbox = true, CancellationToken token = default)
    {
        var value = await CallAsync("push.execute", new { events, includeNodeOutbox }, token, TimeSpan.FromSeconds(60)).ConfigureAwait(false);
        return Decode<SyncPushExecuteResult>(value);
    }

    public async Task<SyncTriggerResult> TriggerAsync(bool includeShared = true, bool includeCookies = true, CancellationToken token = default)
    {
        var value = await CallAsync("trigger", new { includeShared, includeCookies }, token, TimeSpan.FromSeconds(60)).ConfigureAwait(false);
        return Decode<SyncTriggerResult>(value);
    }

    public async Task<bool> AckPullAsync(SyncPullAckRequest request, CancellationToken token = default)
    {
        var value = await CallAsync("pull.ack", request, token).ConfigureAwait(false);
        return value.TryGetProperty("acked", out var prop) && prop.GetBoolean();
    }

    public async Task<SyncSharedConfigReadResult> GetSharedConfigAsync(string key, CancellationToken token = default)
    {
        var value = await CallAsync("shared.config.get", new { key }, token, TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        return Decode<SyncSharedConfigReadResult>(value);
    }

    public async Task<SyncSharedConfigPublishResult> PublishSharedConfigAsync(string key, JsonElement data, string? expectedSha256 = null, CancellationToken token = default)
    {
        var value = await CallAsync("shared.config.publish", new { key, expectedSha256, data }, token, TimeSpan.FromSeconds(45)).ConfigureAwait(false);
        return Decode<SyncSharedConfigPublishResult>(value);
    }

    public async Task<SyncSharedMusicCookiesResult> GetSharedMusicCookiesAsync(CancellationToken token = default)
    {
        var value = await CallAsync("shared.musicCookies.get", new { }, token, TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        return Decode<SyncSharedMusicCookiesResult>(value);
    }

    public async Task<SyncPublishMusicCookiesResult> PublishSharedMusicCookiesAsync(
        IReadOnlyList<SyncSharedMusicCookiePublishEntry> accounts,
        long? updatedAtMs = null,
        CancellationToken token = default)
    {
        var value = await CallAsync("shared.musicCookies.publish", new
        {
            updatedAtMs = updatedAtMs ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            accounts
        }, token, TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        return Decode<SyncPublishMusicCookiesResult>(value);
    }

    public async Task<SyncQueuesGetResult> GetQueuesAsync(bool summaryOnly = false, CancellationToken token = default)
    {
        var value = await CallAsync("queues.get", new { summaryOnly }, token, TimeSpan.FromSeconds(20)).ConfigureAwait(false);
        return Decode<SyncQueuesGetResult>(value);
    }

    public async Task<SyncQueuePutResult> PutQueueAsync(SyncQueuePutRequest request, CancellationToken token = default)
    {
        var value = await CallAsync("queues.put", request, token, TimeSpan.FromSeconds(20)).ConfigureAwait(false);
        return Decode<SyncQueuePutResult>(value);
    }

    public async Task<SyncForegroundResult> NotifyAppForegroundAsync(bool foreground, CancellationToken token = default)
    {
        var value = await CallAsync("app.foreground", new { foreground }, token).ConfigureAwait(false);
        return Decode<SyncForegroundResult>(value);
    }

    public async Task<SyncProfileSnapshot> DisconnectAsync(CancellationToken token = default)
    {
        var value = await CallAsync("disconnect", new { }, token, TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        return Decode<SyncProfileSnapshot>(value.GetProperty("profile"));
    }
}

public sealed record SyncPendingRemoteInfo(bool HasData, bool HasRecords, bool HasNonEmptyQueue);

public sealed record SyncProfileSnapshot(
    bool Enabled,
    string ProviderKind,
    string[]? ProviderOrder,
    string Mode,
    string Endpoint,
    string BasePath,
    string Username,
    bool HasPassword,
    string ServerUsername,
    bool HasServerPassword,
    string ServerRole,
    bool CredentialsHidden,
    string MusicSyncMode,
    bool NovelFollowServer,
    string DeviceId,
    long LastServerSeq,
    bool MigrationPaused,
    string MigrationStatusText,
    long LastSyncedAtMs,
    long UpdatedAtMs,
    string EffectiveUsername,
    bool IsServerStandardUser,
    bool IsServerAdmin,
    bool PendingInitialConnection,
    SyncPendingRemoteInfo? PendingRemoteInfo,
    long ClockSkewMs);

public sealed record SyncProfileSaveRequest
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? ProviderKind { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Mode { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Endpoint { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? BasePath { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Username { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Password { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? ServerUsername { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? ServerPassword { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public bool? CredentialsHidden { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? MusicSyncMode { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public bool? NovelFollowServer { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public bool? Reconnect { get; init; }
}

public sealed record SyncProfileSaveResult(
    bool Saved,
    bool Enabled,
    bool NeedsServerSetup,
    bool? CanInitializeServer,
    bool NeedsInitialResolution,
    bool MigrationPaused,
    SyncPendingRemoteInfo? RemoteInfo,
    SyncProfileSnapshot Profile,
    bool NeedsInitialUpload = false);

public sealed record SyncServerSetupResult(
    bool Initialized,
    SyncProfileSnapshot Profile,
    bool NeedsInitialUpload = false);

public sealed record SyncServerUser(
    string? UserId,
    string Username,
    string Role,
    long CreatedAtMs,
    long UpdatedAtMs);

public sealed record SyncUserListResponse(SyncServerUser[] Users);

public sealed record SyncPackagePresets(string MusicSyncMode, bool NovelFollowServer);

public sealed record SyncPackageExportResult(
    bool Encrypted,
    string Extension,
    string Text);

public sealed record SyncImportedPackageInfo(
    string ProviderKind,
    string Mode,
    string Endpoint,
    string BasePath,
    string Username,
    string ServerUsername,
    bool CredentialsHidden,
    bool NeedsPasswordInput,
    SyncPackagePresets Presets);

public sealed record SyncPackageImportResult(
    SyncImportedPackageInfo Imported,
    bool DraftApplied);

public sealed record SyncSubdirMigrateResult(
    string? FromRoot,
    string? ToRoot,
    int? SwitchedUserCount,
    SyncProfileSnapshot Profile);

public sealed record SyncOutboxCandidate(
    string Domain,
    string EntityKey,
    string Op,
    long Seq,
    long AvailableAtMs,
    long UpdatedAtMs);

public sealed record SyncPushPrepareResult(
    SyncOutboxCandidate[] Candidates,
    string[] NodeDomains);

public sealed record SyncPushEventInput(
    string Domain,
    string EntityKey,
    string Op,
    JsonElement? Payload,
    long ClientUpdatedAtMs,
    long? ClientSeq = null,
    long? MaxSeqIncluded = null);

public sealed record SyncRejectedSnapshot(
    string Domain,
    string EntityKey,
    long ServerSeq,
    bool Deleted,
    JsonElement? Payload,
    long ClientUpdatedAtMs,
    string DeviceId,
    long MaxSeqIncluded);

public sealed record SyncPushExecuteResult(
    int PushedCount,
    int AckedCount,
    SyncRejectedSnapshot[]? RejectedNative,
    long LatestSeq,
    long ServerTimeMs,
    bool MigrationPaused,
    string? SkippedReason,
    string? PartialError = null);

public sealed record SyncRemoteRecord(
    string Domain,
    string EntityKey,
    bool Deleted,
    JsonElement? Payload,
    long ClientUpdatedAtMs,
    string DeviceId,
    long ServerSeq);

public sealed record SyncRemoteEvent(
    long ServerSeq,
    string Domain,
    string EntityKey,
    string Op,
    JsonElement? Payload,
    long ClientUpdatedAtMs,
    string DeviceId);

public sealed record SyncPendingNativeApply(
    string Mode,
    bool FullReplace,
    SyncRemoteRecord[]? Records,
    SyncRemoteEvent[]? Events,
    long? SnapshotBaseSeq,
    long? NextSeq,
    Dictionary<string, long>? NextPeerCursors,
    long? NextReplaceEpoch,
    bool ResetPeerCursors = false);

public sealed record SyncPendingSharedApply(
    string Key,
    string Sha256,
    long UpdatedAtMs,
    string UpdatedBy,
    JsonElement Data);

public sealed record SyncSharedMusicCookieEntry(
    string OwnerUsername,
    string Platform,
    string AccountId,
    string Label,
    string Cookie,
    long VipExpiresAtMs,
    long UpdatedAtMs);

public sealed record SyncSharedMusicCookiesResult(
    string Etag,
    long ServerTimeMs,
    SyncSharedMusicCookieEntry[]? Cookies,
    bool NotModified);

public sealed record SyncSharedMusicCookiePublishEntry(
    string Platform,
    string AccountId,
    string Label,
    string Cookie,
    long VipExpiresAtMs,
    long UpdatedAtMs);

public sealed record SyncPublishMusicCookiesResult(
    int AppliedCount,
    bool Unchanged,
    bool Stale,
    bool MigrationPaused,
    string? MusicCookiesEtag);

public sealed record SyncTriggerResult(
    bool Enabled,
    bool PendingInitialConnection,
    bool MigrationPaused,
    string MigrationStatusText,
    SyncPendingNativeApply? PendingNativeApply,
    SyncPendingSharedApply[]? PendingSharedApply,
    Dictionary<string, string>? SharedCursors,
    SyncSharedMusicCookiesResult? SharedMusicCookies,
    SyncOutboxCandidate[]? PendingOutboxCandidates,
    long ServerTimeMs,
    long ClockSkewMs);

public sealed record SyncResolveInitialResult(
    bool Resolved,
    string Strategy,
    SyncPendingNativeApply? PendingNativeApply,
    SyncPendingSharedApply[]? PendingSharedApply,
    Dictionary<string, string>? SharedCursors,
    SyncQueueEntryDto? RemoteOwnQueue,
    SyncSharedMusicCookiesResult? SharedMusicCookies,
    long? LatestSeq,
    long? ReplaceEpoch,
    SyncProfileSnapshot Profile);

public sealed record SyncPullAckRequest(
    long? NextSeq,
    Dictionary<string, long>? NextPeerCursors,
    long? NextReplaceEpoch,
    Dictionary<string, string>? SharedCursors,
    bool ResetPeerCursors = false,
    bool FinalizeInitial = false);

public sealed record SyncSharedConfigItem(
    string Key,
    string Sha256,
    long UpdatedAtMs,
    string UpdatedBy,
    JsonElement Data);

public sealed record SyncSharedConfigReadResult(
    bool NotModified,
    SyncSharedConfigItem? Config);

public sealed record SyncSharedConfigPublishResult(
    string Key,
    string Sha256,
    long UpdatedAtMs,
    string UpdatedBy,
    bool Unchanged);

public sealed record SyncQueueEntryDto(
    string Platform,
    string DeviceId,
    bool IsPlaying,
    string CurrentEntryId,
    string CurrentTrackTitle,
    string CurrentTrackArtist,
    int TrackCount,
    string? Sha256,
    long UpdatedAtMs,
    JsonElement? Payload);

public sealed record SyncQueuesPair(
    SyncQueueEntryDto? Ios,
    SyncQueueEntryDto? Windows);

public sealed record SyncQueuesGetResult(
    bool NotModified,
    string Etag,
    long ServerTimeMs,
    long ClockSkewMs,
    SyncQueuesPair? Queues);

public sealed record SyncQueuePutRequest(
    string Platform,
    bool IsPlaying,
    string CurrentEntryId,
    string CurrentTrackTitle,
    string CurrentTrackArtist,
    int TrackCount,
    long UpdatedAtMs,
    JsonElement Payload);

public sealed record SyncQueuePutResult(
    string Platform,
    string? Sha256,
    long UpdatedAtMs,
    bool Unchanged,
    bool Skipped,
    bool MigrationPaused);

public sealed record SyncForegroundResult(
    bool Foreground,
    bool MigrationPolling);
