using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

public sealed partial class PanAccounts(IRuntimeClient runtime, IStorageDatabase store, OwnerDispatcher dispatcher) : INotifyPropertyChanged, IAsyncDisposable
{
    private readonly PanSettingsStore settings = new(runtime, store);
    private readonly object pendingLock = new();
    private readonly HashSet<Task> pending = [];
    private readonly Dictionary<string, long> verificationAttempts = new(StringComparer.Ordinal);
    private CancellationTokenSource? loading;
    private Task load = Task.CompletedTask;
    private Task nativeWrites = Task.CompletedTask;
    private bool active, stopping, reloadPending;
    private bool loadFailed;
    public ObservableCollection<PanAccountRow> Rows { get; } = [];
    public bool IsLoading => loading is not null;
    public bool LoadFailed => loadFailed;
    private bool RuntimeActive => runtime is IRuntimeRecovery
        { State: RuntimeConnectionState.Starting or RuntimeConnectionState.Ready } or IRuntimeSession { IsConnected: true };
    internal OwnerDispatcher Dispatcher => dispatcher;
    internal event Action<string>? NoticeRaised;
    public event PropertyChangedEventHandler? PropertyChanged;

    private void Changed([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new(name));
    internal void Notify(string message) { if (!stopping && message.Length > 0) NoticeRaised?.Invoke(message); }
    private async Task<JsonElement> Call(string operation, object? parameters = null,
        CancellationToken token = default, TimeSpan? timeout = null)
    {
        var envelope = timeout is { } deadline
            ? await runtime.CallAsync("pan." + operation, parameters, deadline, token)
            : await runtime.CallAsync("pan." + operation, parameters, token);
        return PanSettingsStore.UnwrapPanResult(envelope).Clone();
    }
    private Task Track(Task work)
    {
        lock (pendingLock) pending.Add(work);
        return Observe();
        async Task Observe()
        {
            try { await work; }
            finally { lock (pendingLock) pending.Remove(work); }
        }
    }
    private static string Error(Exception error) => error switch
    {
        PanAccountException { Code: "SHARE_EXPIRED" } => "分享已取消或已过期",
        PanAccountException { Code: "SHARE_NOT_FOUND" } => "分享不存在或文件已删除",
        PanAccountException { Code: "SHARE_PASSWORD_REQUIRED" } => "该分享需要提取码",
        PanAccountException { Code: "SHARE_PASSWORD_INVALID" } => "分享提取码错误",
        PanAccountException { Code: "PERMISSION_DENIED" } => "无权访问该资源",
        PanAccountException { Code: "CHALLENGE_REQUIRED" } => "需要完成账号安全验证",
        PanAccountException { Code: "AUTH_REQUIRED" } => "请先登录对应网盘账号",
        PanAccountException { Code: "AUTH_FAILED" } => "网盘登录态已失效，请重新登录",
        PanAccountException { Code: "RATE_LIMITED" } => "请求过于频繁，请稍后重试",
        PanAccountException { Code: "NETWORK_ERROR" } => "网络连接失败",
        PanAccountException { Code: "TIMEOUT" } => "请求超时，请稍后重试",
        PanAccountException { Code: "UPSTREAM_HTTP" or "UPSTREAM_ERROR" } => "上游服务请求失败",
        PanAccountException { Code: "UPSTREAM_FORMAT" } => "网盘服务返回格式错误",
        PanAccountException { Code: "LOGIN_EXPIRED" } => "二维码已过期",
        PanAccountException { Code: "STALE_ACCOUNT" } => "网盘账号已变更",
        BridgeException { Code: "STALE_ACCOUNT" } => "网盘账号已变更",
        PanAccountException { Code: "STORAGE_ERROR" or "CORRUPT_STORAGE" } => "网盘凭据保存失败",
        BridgeException { Code: "STORAGE_ERROR" or "CORRUPT_STORAGE" } => "网盘凭据保存失败",
        PanAccountException { Code: "INVALID_REQUEST" } => "请检查网盘凭据格式",
        BridgeException { Code: "INVALID_REQUEST" } => "请检查网盘凭据格式",
        PanAccountException { Code: "UNSUPPORTED_OPERATION" } => "当前网盘不支持此操作",
        PanAccountException { Code: "NOT_CONFIGURED" } => "请先配置网盘账号",
        PanAccountException { Code: "NOT_FOUND" } => "未找到网盘资源",
        PanAccountException { Code: "CANCELLED" } => "",
        PanAccountException { Code: "CLOSED" or "DISCONNECTED" } or BridgeException { Code: "CLOSED" or "DISCONNECTED" } => "运行器不可用，请重试",
        PanAccountException { Code: "PAN_FAILURE" } => "网盘操作失败",
        PanAccountException { Code: "INVALID_RESPONSE" } or BridgeException { Code: "INVALID_RESPONSE" } => "网盘响应无效",
        _ => "网盘操作失败，请重试"
    };

    public Task ActivateAsync()
    {
        dispatcher.VerifyAccess();
        if (stopping) return Task.CompletedTask;
        if (active) return load;
        active = true;
        foreach (var row in Rows) { row.Active = true; row.Changed(); }
        if (Rows.Count > 0 && Rows.All(row => row.HasSnapshot) && !reloadPending && !loadFailed)
        {
            return Task.CompletedTask;
        }
        return ReloadAsync();
    }

    internal async Task PreloadLocalAsync(CancellationToken token = default)
    {
        if (Rows.Count == 0) foreach (var provider in PanSettingsStore.Providers) Rows.Add(new PanAccountRow(provider));
        var accounts = (await settings.ReadAsync(token)).ToDictionary(account => account.Provider);
        foreach (var row in Rows) row.Publish(accounts[row.Provider]);
    }

    public Task ReloadAsync()
    {
        if (!active || stopping) return load;
        if (loading is not null || LoginOpen || Rows.Any(row => row.IsBusy))
        {
            reloadPending = true;
            return load;
        }
        reloadPending = false;
        var request = new CancellationTokenSource();
        loading = request;
        loadFailed = false;
        Notify("");
        Changed(nameof(IsLoading)); Changed(nameof(LoadFailed));
        return load = Track(Read());

        async Task Read()
        {
            try
            {
                await nativeWrites;
                request.Token.ThrowIfCancellationRequested();
                if (Rows.Count == 0)
                {
                    var rows = PanSettingsStore.Providers.Select(value => new PanAccountRow(value)).ToArray();
                    if (!active) return;
                    foreach (var row in rows) { row.Active = true; Rows.Add(row); }
                }
                var accounts = (await settings.ReadAsync(request.Token)).ToDictionary(account => account.Provider);
                foreach (var row in Rows)
                    if (!row.IsBusy && !row.Editing) row.Publish(accounts[row.Provider]);
            }
            catch (OperationCanceledException) when (request.IsCancellationRequested) { }
            catch (Exception error)
            {
                if (active) { loadFailed = true; Notify(Error(error)); }
            }
            finally
            {
                if (ReferenceEquals(loading, request)) loading = null;
                request.Dispose();
                Changed(nameof(IsLoading)); Changed(nameof(LoadFailed));
                FlushPendingReload();
            }
        }
    }

    private void FlushPendingReload()
    {
        if (reloadPending && active && !stopping && loading is null && !LoginOpen && !Rows.Any(row => row.IsBusy))
            _ = ReloadAsync();
    }

    public Task RefreshAsync(PanAccountRow row)
    {
        if (!active || stopping || !Rows.Contains(row) || !row.HasSnapshot || !row.Configured ||
            row.IsBusy || row.Editing || row.IsVerifying || !row.SupportsRefresh) return Task.CompletedTask;
        var before = Task.WhenAll(cleanup, nativeWrites);
        return RunRow(row, async (request, current) =>
        {
            row.SetRefreshing(true);
            try
            {
                await before;
                if (!current()) return;
                var reply = await Call("refresh", new { provider = row.Provider }, request.Token);
                if (!reply.GetProperty("refreshed").GetBoolean()) throw new BridgeException("INVALID_RESPONSE");
                var reported = PanAccountSnapshot.Read(reply.GetProperty("account"));
                var saved = await settings.ReadAsync(row.Provider, request.Token);
                if (!current()) return;
                row.Publish(saved);
                ValidateOnlineAccount(row.Provider, reported, saved);
                var signedIn = saved with { Status = reported.Status };
                row.Publish(signedIn);
                settings.SetVerified(signedIn);
            }
            finally { row.SetRefreshing(false); }
        });
    }

    public Task LogoutAsync(PanAccountRow row)
    {
        if (!active || stopping || !Rows.Contains(row) || !row.CanLogout) return Task.CompletedTask;
        var before = nativeWrites;
        return nativeWrites = RunRow(row, async (request, current) =>
        {
            row.SetLoggingOut(true);
            try
            {
                await Task.Yield(); // Publish the drain before an admitted clear can outlive its page.
                await before;
                if (!current()) return;
                var outcome = await settings.ClearAsync(row.Provider, request.Token);
                if (current())
                {
                    row.Publish(outcome.Account);
                    Notify(outcome.Delivery is RuntimeSettingsDelivery.Failed
                        ? "本地账号已退出，运行器撤销旧账号暂未生效" : "已退出网盘账号");
                }
            }
            finally { row.SetLoggingOut(false); }
        });
    }

    private Task SaveCredentialsAsync(PanLoginSession session, Dictionary<string, object> credentials)
    {
        var before = nativeWrites;
        long? savedRevision = null;
        session.Save = nativeWrites = RunRow(session.Row, async (request, current) =>
        {
            await Task.Yield();
            try
            {
                await before;
                if (!current()) return;
                var outcome = await settings.SaveAsync(session.Row.Provider, credentials, request.Token);
                credentials.Clear();
                if (!current()) return;
                session.Row.Publish(outcome.Account);
                savedRevision = outcome.Account.Revision;
                if (outcome.Delivery is RuntimeSettingsDelivery.Failed)
                    Notify("凭据已保存本地，运行器暂未生效");
                else Notify("网盘凭据已保存");
                if (ReferenceEquals(login, session)) _ = CloseLoginAsync();
            }
            finally
            {
                credentials.Clear(); session.ManualSaving = false;
                if (ReferenceEquals(login, session)) LoginChanged();
            }
        });
        return Track(VerifySavedAsync(session.Save));

        async Task VerifySavedAsync(Task save)
        {
            await save;
            await cleanup;
            if (savedRevision is not null && session.Row.Revision == savedRevision) VerifyOnUse(session.Row.Provider);
        }
    }

    internal void VerifyOnUse(string provider)
    {
        foreach (var row in Rows)
        {
            if (provider != row.Provider || stopping || !row.Configured || !row.SupportsRefresh ||
                row.Status != "unverified" || row.Revision is not long revision || verificationAttempts.GetValueOrDefault(row.Provider) == revision) continue;
            verificationAttempts[row.Provider] = revision;
            _ = Track(VerifyAccountAsync(row, revision));
        }
    }

    private async Task VerifyAccountAsync(PanAccountRow row, long revision)
    {
        bool settled = false;
        row.SetVerifying(true);
        try
        {
            await nativeWrites;
            if (stopping || !RuntimeActive || row.Revision != revision) return;
            var reply = await Call("refresh", new { provider = row.Provider });
            if (!reply.GetProperty("refreshed").GetBoolean()) throw new BridgeException("INVALID_RESPONSE");
            var reported = PanAccountSnapshot.Read(reply.GetProperty("account"));
            var saved = await settings.ReadAsync(row.Provider, CancellationToken.None);
            ValidateOnlineAccount(row.Provider, reported, saved);
            var signedIn = saved with { Status = reported.Status };
            if (stopping || row.Revision != revision || saved.Revision != revision) return;
            settings.SetVerified(signedIn);
            row.Publish(signedIn);
            settled = true;
        }
        catch (PanAccountException error) when (error.Code is "AUTH_REQUIRED" or "AUTH_FAILED")
        {
            try
            {
                var saved = await settings.ReadAsync(row.Provider, CancellationToken.None);
                if (stopping || row.Revision != revision || saved.Revision != revision) return;
                var expired = saved with { Status = "expired" };
                settings.SetVerified(expired);
                row.Publish(expired);
                settled = true;
            }
            catch (Exception readError)
            {
                DebugLog.Warn(DebugCategories.Storage, "pan.accounts", "verify.expire.failed",
                    new { provider = row.Provider }, error: readError);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Storage, "pan.accounts", "verify.failed",
                new { provider = row.Provider }, error: error);
        }
        finally
        {
            if (!settled && verificationAttempts.GetValueOrDefault(row.Provider) == revision) verificationAttempts.Remove(row.Provider);
            if (verificationAttempts.GetValueOrDefault(row.Provider) == revision || !verificationAttempts.ContainsKey(row.Provider))
                row.SetVerifying(false);
        }
    }

    private Task RunRow(PanAccountRow row, Func<CancellationTokenSource, Func<bool>, Task> execute)
    {
        var revision = row.Revision;
        var request = new CancellationTokenSource();
        row.Request = request; row.Changed();
        Notify("");
        return Track(Run());
        bool Current() => ReferenceEquals(row.Request, request) && !stopping;
        async Task Run()
        {
            try { await execute(request, Current); }
            catch (OperationCanceledException) when (request.IsCancellationRequested) { }
            catch (Exception error)
            {
                if (Current())
                {
                    if (error is PanAccountException { Code: "AUTH_REQUIRED" or "AUTH_FAILED" or "STALE_ACCOUNT" } ||
                        error is BridgeException { Code: "STALE_ACCOUNT" })
                    {
                        try
                        {
                            var saved = await settings.ReadAsync(row.Provider, request.Token);
                            if (!Current()) return;
                            bool expired = error is PanAccountException { Code: "AUTH_REQUIRED" or "AUTH_FAILED" } &&
                                saved.Configured == true && saved.Revision == revision;
                            var expiredSnapshot = expired ? saved with { Status = "expired" } : saved;
                            row.Publish(expiredSnapshot);
                            if (expired) settings.SetVerified(expiredSnapshot);
                        }
                        catch (OperationCanceledException) when (request.IsCancellationRequested) { return; }
                        catch (Exception readError)
                        {
                            DebugLog.Warn(DebugCategories.Storage, "pan.accounts", "refresh.reload.error",
                                new { provider = row.Provider }, error: readError);
                            if (!Current()) return;
                        }
                    }
                    Notify(Error(error));
                }
            }
            finally
            {
                if (ReferenceEquals(row.Request, request)) row.Request = null;
                request.Dispose(); row.Changed();
                if (ReferenceEquals(login?.Row, row)) LoginChanged();
                FlushPendingReload();
            }
        }
    }

    private static void ValidateOnlineAccount(string provider, PanAccountSnapshot reported, PanAccountSnapshot saved)
    {
        if (reported.Provider != provider) throw new BridgeException("INVALID_RESPONSE");
        if (reported.ErrorCode is { } code) throw new PanAccountException(code);
        if (saved.ErrorCode is { } savedCode) throw new PanAccountException(savedCode);
        if (reported.Revision != saved.Revision) throw new PanAccountException("STALE_ACCOUNT");
        if (reported.Status != "signedIn" || saved.Configured != true)
            throw new BridgeException("INVALID_RESPONSE");
    }

    public Task DeactivateAsync()
    {
        active = false;
        foreach (var row in Rows) { row.Active = false; row.Changed(); }
        return CloseLoginAsync();
    }

    public async Task<JsonObject> ExportTransferJsonAsync(CancellationToken token = default)
    {
        var (rows, _) = await new PanCredentialRepository(store).ReadAllAsync(token).ConfigureAwait(false);
        var result = new JsonObject();
        foreach (var row in rows)
        {
            if (row.Cookie is null && row.Username is null && row.Password is null && row.Authorization is null && row.RefreshedAtMs is null)
            {
                result[row.Provider] = null;
                continue;
            }
            var obj = new JsonObject();
            if (!string.IsNullOrEmpty(row.Cookie)) obj["cookie"] = row.Cookie;
            if (!string.IsNullOrEmpty(row.Username)) obj["username"] = row.Username;
            if (!string.IsNullOrEmpty(row.Password)) obj["password"] = row.Password;
            if (!string.IsNullOrEmpty(row.Authorization)) obj["authorization"] = row.Authorization;
            if (row.RefreshedAtMs is { } refreshed) obj["refreshedAt"] = refreshed;
            result[row.Provider] = obj;
        }
        return new JsonObject { ["accounts"] = result };
    }

    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement panBlock, CancellationToken token = default, long? skipIfDirtyAfterSeq = null)
    {
        var result = new SettingsTransferGroupResult("pan", "accounts");
        if (!panBlock.TryGetProperty("accounts", out var accountsValue)) return result;
        if (accountsValue.ValueKind != JsonValueKind.Object) return result.AddUnadopted("invalid_accounts");
        var accounts = accountsValue;
        var imports = new Dictionary<string, PanCredentialsInput?>(StringComparer.Ordinal);
        var knownProviders = PanSettingsStore.Providers.ToDictionary(provider => provider.Provider, StringComparer.Ordinal);
        foreach (var property in accounts.EnumerateObject())
        {
            if (!knownProviders.TryGetValue(property.Name, out var descriptor))
            {
                result.AddUnadopted("unknown_provider");
                continue;
            }
            var providerValue = property.Value;
            if (providerValue.ValueKind == JsonValueKind.Null) { imports[property.Name] = null; continue; }
            if (providerValue.ValueKind != JsonValueKind.Object) { result.AddUnadopted("invalid_provider"); continue; }
            var fields = new Dictionary<string, object>();
            bool invalidField = false;
            foreach (var field in providerValue.EnumerateObject())
            {
                if (!descriptor.CredentialFields.Contains(field.Name, StringComparer.Ordinal)) { invalidField = true; continue; }
                var raw = field.Value;
                if (field.Name == "refreshedAt")
                {
                    if (raw.ValueKind == JsonValueKind.Number && raw.TryGetInt64(out long refreshedAt) && refreshedAt >= 0 && refreshedAt <= BridgeCodec.MaximumSafeInteger) fields[field.Name] = refreshedAt;
                    else invalidField = true;
                    continue;
                }
                if (raw.ValueKind != JsonValueKind.String || raw.GetString() is not { } text)
                {
                    invalidField = true;
                    continue;
                }
                bool valid = field.Name == "password"
                    ? text.Length > 0 && !text.Contains('\0')
                    : !string.IsNullOrWhiteSpace(text) && !text.Any(character => character is '\0' or '\r' or '\n');
                if (!valid) { invalidField = true; continue; }
                fields[field.Name] = text;
            }
            if (invalidField) { result.AddUnadopted("invalid_credential"); continue; }
            try { imports[property.Name] = PanSettingsStore.ParseImport(property.Name, fields); }
            catch (BridgeException) { result.AddUnadopted("invalid_credential"); }
        }
        var imported = await new PanCredentialRepository(store).ImportAsync(imports, token, skipIfDirtyAfterSeq).ConfigureAwait(false);
        foreach (var provider in imported.Changed) settings.InvalidateProvider(provider);
        result.Applied += imported.Applied;
        result.Unchanged += imported.Unchanged;
        result.Unadopted += imported.Unadopted;
        if (imported.Changed.Count > 0 && runtime is IRuntimeSettingsNotifications notifications)
        {
            var delivery = await notifications.NotifySettingsChangedWithResultAsync(RuntimeSettingsChange.PanAccounts(imported.Changed), token);
            if (delivery is RuntimeSettingsDelivery.Failed failed)
                result.Warnings.Add("runtime_not_applied:" + (failed.ErrorCode ?? "failed"));
        }
        if (imported.Changed.Count > 0)
            await dispatcher.EnqueueAsync(async () => { if (active) await ReloadAsync(); else reloadPending = true; });
        return result;
    }

    internal async Task PrepareShutdownAsync()
    {
        stopping = true;
        await DeactivateAsync();
        while (true) { Task[] tasks; lock (pendingLock) tasks = pending.ToArray(); if (tasks.Length == 0) break; await Task.WhenAll(tasks); }
    }
    public async ValueTask DisposeAsync() => await PrepareShutdownAsync();
}
