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
    private readonly HashSet<Task> pending = [];
    private readonly HashSet<(string Provider, long Revision)> verificationAttempts = [];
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
    internal void Notify(string message) { if (message.Length > 0) NoticeRaised?.Invoke(message); }
    private async Task<JsonElement> Call(string operation, object? parameters = null,
        CancellationToken token = default, TimeSpan? timeout = null)
    {
        var envelope = timeout is { } deadline
            ? await runtime.CallAsync("pan." + operation, parameters, deadline, token)
            : await runtime.CallAsync("pan." + operation, parameters, token);
        if (envelope.GetProperty("contract").GetString() != "pan.runtime.v1")
            throw new BridgeException("INVALID_RESPONSE");
        if (!envelope.GetProperty("ok").GetBoolean())
            throw new PanAccountException(envelope.GetProperty("code").GetString()!);
        return envelope.GetProperty("value").Clone();
    }
    private Task Track(Task work)
    {
        pending.Add(work);
        return Observe();
        async Task Observe()
        {
            try { await work; }
            finally { pending.Remove(work); }
        }
    }
    private static string Error(Exception error) => error switch
    {
        PanAccountException { Code: "AUTH_REQUIRED" or "AUTH_FAILED" } => "网盘凭据已失效",
        PanAccountException { Code: "LOGIN_EXPIRED" } => "二维码已过期",
        PanAccountException { Code: "CHALLENGE_REQUIRED" } => "网盘需要登录验证",
        PanAccountException { Code: "STALE_ACCOUNT" } => "网盘账号已变更",
        BridgeException { Code: "STALE_ACCOUNT" } => "网盘账号已变更",
        PanAccountException { Code: "STORAGE_ERROR" or "CORRUPT_STORAGE" } => "网盘凭据保存失败",
        BridgeException { Code: "STORAGE_ERROR" or "CORRUPT_STORAGE" } => "网盘凭据保存失败",
        PanAccountException { Code: "INVALID_REQUEST" } => "请检查网盘凭据格式",
        BridgeException { Code: "INVALID_REQUEST" } => "请检查网盘凭据格式",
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
            StartBackgroundVerification();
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
                if (RuntimeActive) _ = Track(SyncExpiredInBackgroundAsync());
                StartBackgroundVerification();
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

    private async Task SyncExpiredInBackgroundAsync()
    {
        try
        {
            await settings.SyncExpiredAsync(CancellationToken.None);
            if (!active || stopping) return;
            var accounts = (await settings.ReadAsync(CancellationToken.None)).ToDictionary(account => account.Provider);
            if (!active || stopping) return;
            foreach (var row in Rows)
                if (!row.IsBusy && !row.Editing && accounts.TryGetValue(row.Provider, out var account)) row.Publish(account);
        }
        catch (OperationCanceledException) { }
        catch (Exception error) when (error is BridgeException { Code: "CLOSED" or "DISCONNECTED" } or PanAccountException { Code: "CLOSED" or "DISCONNECTED" }) { }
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
                var account = await settings.ClearAsync(row.Provider, request.Token);
                if (current()) { row.Publish(account); Notify("已退出网盘账号"); }
            }
            finally { row.SetLoggingOut(false); }
        });
    }

    private void StartBackgroundVerification()
    {
        if (!active || stopping || LoginOpen || !RuntimeActive) return;
        foreach (var row in Rows.ToArray())
        {
            if (!row.HasSnapshot || row.Editing || row.IsBusy || row.IsVerifying || !row.Configured ||
                !row.SupportsRefresh || row.Status != "unverified") continue;
            if (row.Revision is not { } revision || revision <= 0) continue;
            if (!verificationAttempts.Add((row.Provider, revision))) continue;
            _ = Track(VerifyAccountAsync(row, revision));
        }
    }

    private async Task VerifyAccountAsync(PanAccountRow row, long revision)
    {
        bool attempted = false;
        row.SetVerifying(true);
        try
        {
            await nativeWrites;
            if (!active || stopping || !RuntimeActive || row.Revision != revision || row.Editing || row.IsBusy) return;
            attempted = true;
            var reply = await Call("refresh", new { provider = row.Provider });
            if (!reply.GetProperty("refreshed").GetBoolean()) throw new BridgeException("INVALID_RESPONSE");
            var reported = PanAccountSnapshot.Read(reply.GetProperty("account"));
            var saved = await settings.ReadAsync(row.Provider, CancellationToken.None);
            ValidateOnlineAccount(row.Provider, reported, saved);
            var signedIn = saved with { Status = reported.Status };
            settings.SetVerified(signedIn);
            if (active && !stopping && row.Revision == revision && !row.IsBusy) row.Publish(signedIn);
        }
        catch (PanAccountException error) when (error.Code is "AUTH_REQUIRED" or "AUTH_FAILED")
        {
            try
            {
                var saved = await settings.ReadAsync(row.Provider, CancellationToken.None);
                if (!active || stopping || saved.Revision != revision) return;
                var expired = saved with { Status = "expired" };
                settings.SetVerified(expired);
                if (!row.IsBusy) row.Publish(expired);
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
            if (!attempted) verificationAttempts.Remove((row.Provider, revision));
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
            var obj = new JsonObject();
            if (!string.IsNullOrEmpty(row.Cookie)) obj["cookie"] = row.Cookie;
            if (!string.IsNullOrEmpty(row.Username)) obj["username"] = row.Username;
            if (!string.IsNullOrEmpty(row.Password)) obj["password"] = row.Password;
            if (!string.IsNullOrEmpty(row.Authorization)) obj["authorization"] = row.Authorization;
            if (row.RefreshedAtMs is { } refreshed) obj["refreshedAt"] = refreshed;
            if (obj.Count > 0) result[row.Provider] = obj;
        }
        return new JsonObject { ["accounts"] = result };
    }

    public async Task ImportTransferJsonAsync(JsonElement panBlock, CancellationToken token = default)
    {
        if (!SettingsTransferJson.TryGetObject(panBlock, "accounts", out var accounts)) return;
        foreach (var descriptor in PanSettingsStore.Providers)
        {
            string provider = descriptor.Provider;
            if (!SettingsTransferJson.TryGetObject(accounts, provider, out var entry))
            { await settings.ClearAsync(provider, token).ConfigureAwait(false); continue; }
            var fields = new Dictionary<string, object>();
            if (descriptor.HasField("cookie") && SettingsTransferJson.TryGetString(entry, "cookie", out var cookie) && !string.IsNullOrWhiteSpace(cookie)) fields["cookie"] = cookie;
            if (descriptor.HasField("username") && SettingsTransferJson.TryGetString(entry, "username", out var username) && !string.IsNullOrWhiteSpace(username)) fields["username"] = username;
            if (descriptor.HasField("password") && SettingsTransferJson.TryGetString(entry, "password", out var password)) fields["password"] = password;
            if (descriptor.HasField("authorization") && SettingsTransferJson.TryGetString(entry, "authorization", out var authorization) && !string.IsNullOrWhiteSpace(authorization)) fields["authorization"] = authorization;
            if (descriptor.HasField("refreshedAt") && SettingsTransferJson.TryGetInt64(entry, "refreshedAt", out var refreshedAt) && refreshedAt >= 0) fields["refreshedAt"] = refreshedAt;
            await settings.SaveAsync(provider, fields, token).ConfigureAwait(false);
        }
        await dispatcher.EnqueueAsync(async () => { if (active) await ReloadAsync(); else reloadPending = true; });
    }

    internal async Task PrepareShutdownAsync()
    {
        stopping = true;
        await DeactivateAsync();
        while (pending.Count > 0) await Task.WhenAll(pending.ToArray());
    }
    public async ValueTask DisposeAsync() => await PrepareShutdownAsync();
}
