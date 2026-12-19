using Microsoft.UI.Xaml.Media.Imaging;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

public sealed partial class PanAccounts
{
    private sealed class PanLoginSession(PanAccountRow row, bool qr, Task before)
    {
        internal readonly PanAccountRow Row = row;
        internal readonly Task Before = before;
        internal readonly CancellationTokenSource Lifetime = new();
        internal CancellationTokenSource? Poll;
        internal bool Qr = qr;
        internal Task Start = Task.CompletedTask, PollWork = Task.CompletedTask, Save = Task.CompletedTask;
        internal string? SessionId;
        internal long ExpiresAt;
        internal WriteableBitmap? Image;
        internal string Status = "";
        internal bool QrLoading, ManualSaving, Confirmed;
    }
    private PanLoginSession? login;
    private Task cleanup = Task.CompletedTask;
    public bool LoginOpen => login is not null;
    public PanAccountRow? LoginRow => login?.Row;
    public string LoginTitle => login?.Row.Name ?? "";
    public bool QrMode => login?.Qr == true;
    public bool QrLoading => login is { Qr: true } session && session.QrLoading;
    public bool ManualSaving => login?.ManualSaving == true;
    public bool CanSave => active && login is { Qr: false };
    public bool CanChangeMethod => login is { } session && !session.ManualSaving;
    public bool CanRetryQr => active && login is { Qr: true, QrLoading: false };
    public WriteableBitmap? QrImage => login?.Image;
    public string LoginStatus => login?.Status ?? "";
    public string QrAccessibleName => LoginTitle + "登录二维码";

    private bool Current(PanLoginSession session) => active && !stopping && ReferenceEquals(login, session) &&
        !session.Lifetime.IsCancellationRequested;
    private void LoginChanged()
    {
        foreach (string name in new[] { nameof(LoginOpen), nameof(LoginRow), nameof(LoginTitle), nameof(QrMode),
            nameof(QrLoading), nameof(ManualSaving), nameof(CanSave), nameof(CanChangeMethod), nameof(CanRetryQr),
            nameof(QrImage), nameof(LoginStatus), nameof(QrAccessibleName) }) Changed(name);
    }
    private static bool ValidQr(PanLoginSession session) =>
        session.SessionId is not null && session.Image is not null &&
        session.ExpiresAt > DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    public Task OpenLoginAsync(PanAccountRow row)
    {
        if (!active || stopping || !Rows.Contains(row) || !row.CanLogin) return Task.CompletedTask;
        return SetLogin(row, row.SupportsQr);
    }
    public Task OpenCredentialsAsync(PanAccountRow row)
    {
        if (!active || stopping || !Rows.Contains(row) || !row.CanEdit) return Task.CompletedTask;
        return SetLogin(row, qr: false);
    }
    public Task SwitchMethodAsync(bool qr)
    {
        if (!active || login is not { } session || !CanChangeMethod || qr && !session.Row.SupportsQr)
            return Task.CompletedTask;
        if (session.Qr == qr) return Task.CompletedTask;
        session.Qr = qr;
        if (!qr)
        {
            // Switching tabs pauses polling only: the unexpired challenge and the manual form stay intact.
            PausePolling(session);
            session.Status = "";
            LoginChanged();
            return Task.CompletedTask;
        }
        if (ValidQr(session))
        {
            session.Status = "等待扫码";
            StartPolling(session);
            LoginChanged();
            return Task.CompletedTask;
        }
        if (session.QrLoading)
        {
            LoginChanged();
            return session.Start;
        }
        session.Start = Track(StartQr(session));
        return session.Start;
    }
    public Task RetryQrAsync()
    {
        if (!CanRetryQr || login is not { } session) return Task.CompletedTask;
        PausePolling(session);
        return session.Start = Track(StartQr(session));
    }

    private Task SetLogin(PanAccountRow row, bool qr)
    {
        RetireLogin();
        var session = new PanLoginSession(row, qr, Task.WhenAll(cleanup, nativeWrites));
        login = session;
        row.Editing = true; row.Changed();
        Notify("");
        if (qr) return session.Start = Track(StartQr(session));
        LoginChanged();
        return Task.CompletedTask;
    }

    private Task StartQr(PanLoginSession session)
    {
        session.Qr = true;
        session.Image = null; session.SessionId = null; session.ExpiresAt = 0;
        session.Status = "";
        session.QrLoading = true;
        LoginChanged();
        return Start();

        async Task Start()
        {
            await Task.Yield(); // Publish the task before close/method changes can retire it.
            try
            {
                await session.Before;
                if (!Current(session)) return;
                // Keep start's response observable after UI cancellation, so a late challenge
                // is always cancelled by Cleanup instead of becoming an orphan on the runtime.
                var reply = await Call("login.start", new { provider = session.Row.Provider });
                session.SessionId = reply.GetProperty("sessionId").GetString()!;
                if (!Current(session)) return;
                if (reply.GetProperty("provider").GetString() != session.Row.Provider ||
                    reply.GetProperty("status").GetString() != "pending")
                    throw new BridgeException("INVALID_RESPONSE");
                session.ExpiresAt = reply.GetProperty("expiresAt").GetInt64();
                var challenge = reply.GetProperty("challenge");
                session.Image = PanQrImage.Create(challenge.GetProperty("type").GetString()!,
                    challenge.GetProperty("url").GetString()!);
                if (session.Qr)
                {
                    session.Status = "等待扫码";
                    StartPolling(session);
                }
                else session.Status = "";
            }
            catch (Exception error)
            {
                if (Current(session)) Notify(Error(error));
            }
            finally
            {
                session.QrLoading = false;
                if (Current(session)) LoginChanged();
            }
        }
    }

    private void StartPolling(PanLoginSession session)
    {
        PausePolling(session);
        var cancellation = CancellationTokenSource.CreateLinkedTokenSource(session.Lifetime.Token);
        session.Poll = cancellation;
        session.PollWork = Task.WhenAll(session.PollWork, Track(PollSessionAsync(session, cancellation)));
    }

    private void PausePolling(PanLoginSession session)
    {
        var cancellation = session.Poll;
        if (cancellation is null) return;
        session.Poll = null;
        cancellation.Cancel();
    }

    private async Task PollSessionAsync(PanLoginSession session, CancellationTokenSource cancellation)
    {
        await Task.Yield();
        try
        {
            while (Current(session) && session.Qr && session.Image is not null &&
                   ReferenceEquals(session.Poll, cancellation))
            {
                await Task.Delay(TimeSpan.FromSeconds(2), cancellation.Token);
                if (!Current(session) || !session.Qr || !ReferenceEquals(session.Poll, cancellation)) break;
                await PollLoginAsync(session, cancellation);
            }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        finally
        {
            if (ReferenceEquals(session.Poll, cancellation)) session.Poll = null;
            cancellation.Dispose();
        }
    }

    private async Task PollLoginAsync(PanLoginSession session, CancellationTokenSource cancellation)
    {
        if (session.ExpiresAt <= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds())
        {
            session.Image = null; session.SessionId = null; session.Status = "二维码已过期"; LoginChanged();
            return;
        }
        if (session.SessionId is not { } sessionId) return;
        try
        {
            // Baidu's /channel/unicast long-poll holds for up to 40s in Node; extend the RPC budget to 45s.
            var reply = await Call("login.poll", new { sessionId }, cancellation.Token,
                session.Row.Provider == "baidu" ? TimeSpan.FromSeconds(45) : null);
            if (!Current(session) || !ReferenceEquals(session.Poll, cancellation)) return;
            if (reply.GetProperty("sessionId").GetString() != sessionId ||
                reply.TryGetProperty("provider", out var provider) && provider.GetString() != session.Row.Provider)
                throw new BridgeException("INVALID_RESPONSE");
            switch (reply.GetProperty("status").GetString())
            {
                case "pending": session.Status = "等待扫码"; break;
                case "scanned": session.Status = "等待确认"; break;
                case "confirmed":
                    var reported = PanAccountSnapshot.Read(reply.GetProperty("account"));
                    var account = await settings.ReadAsync(session.Row.Provider, session.Lifetime.Token);
                    if (!Current(session) || !ReferenceEquals(session.Poll, cancellation)) return;
                    ValidateOnlineAccount(session.Row.Provider, reported, account);
                    var signedIn = account with { Status = reported.Status };
                    settings.SetVerified(signedIn);
                    if (!session.Row.IsBusy) session.Row.Publish(signedIn);
                    session.Confirmed = true;
                    Notify("网盘登录成功");
                    _ = CloseLoginAsync();
                    return;
                case "expired": session.Image = null; session.SessionId = null; session.Status = "二维码已过期"; break;
                case "cancelled": session.Image = null; session.SessionId = null; session.Status = "登录已取消"; break;
                default: throw new BridgeException("INVALID_RESPONSE");
            }
            LoginChanged();
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (!Current(session) || !ReferenceEquals(session.Poll, cancellation)) return;
            PausePolling(session);
            if (error is PanAccountException { Code: "LOGIN_EXPIRED" })
            { session.Image = null; session.SessionId = null; session.Status = "二维码已过期"; }
            Notify(Error(error)); LoginChanged();
        }
    }

    public Task SaveAsync(IReadOnlyDictionary<string, string> draft)
    {
        if (!CanSave || login is not { } session || session.ManualSaving || session.Row.IsBusy) return Task.CompletedTask;
        var credentials = new Dictionary<string, object>();
        try
        {
            if (draft.Keys.Any(key => !session.Row.CredentialFields.Any(field => field.Id == key)))
                throw new BridgeException("INVALID_REQUEST");
            foreach (var field in session.Row.CredentialFields.Where(field => field.IsUserEditable))
                if (draft.TryGetValue(field.Id, out string? value) && (field.Id == "password" ? value.Length > 0 : !string.IsNullOrWhiteSpace(value)))
                    credentials.Add(field.Id, field.Parse(value));
        }
        catch (Exception error)
        {
            credentials.Clear(); Notify(Error(error)); return Task.CompletedTask;
        }
        session.Status = ""; session.ManualSaving = true; LoginChanged();
        var before = nativeWrites;
        return session.Save = nativeWrites = RunRow(session.Row, async (request, current) =>
        {
            await Task.Yield();
            try
            {
                await before;
                if (!current() || !ReferenceEquals(login, session)) return;
                var account = await settings.SaveAsync(session.Row.Provider, credentials, request.Token);
                credentials.Clear();
                if (!current() || !ReferenceEquals(login, session)) return;
                session.Row.Publish(account);
                await ValidateSavedCredentialsAsync(session, request, current);
            }
            finally
            {
                credentials.Clear(); session.ManualSaving = false;
                if (ReferenceEquals(login, session)) LoginChanged();
            }
        });
    }

    private async Task ValidateSavedCredentialsAsync(PanLoginSession session, CancellationTokenSource request, Func<bool> current)
    {
        var row = session.Row;
        try
        {
            var reply = await Call("refresh", new { provider = row.Provider }, request.Token);
            if (!reply.GetProperty("refreshed").GetBoolean()) throw new BridgeException("INVALID_RESPONSE");
            var reported = PanAccountSnapshot.Read(reply.GetProperty("account"));
            var saved = await settings.ReadAsync(row.Provider, request.Token);
            if (!current() || !ReferenceEquals(login, session)) return;
            ValidateOnlineAccount(row.Provider, reported, saved);
            var signedIn = saved with { Status = reported.Status };
            settings.SetVerified(signedIn);
            row.Publish(signedIn);
            Notify("网盘登录成功");
            _ = CloseLoginAsync();
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested) { throw; }
        catch (PanAccountException error) when (error.Code is "AUTH_REQUIRED" or "AUTH_FAILED")
        {
            var saved = await settings.ReadAsync(row.Provider, request.Token);
            if (!current() || !ReferenceEquals(login, session)) return;
            var expired = saved with { Status = "expired" };
            settings.SetVerified(expired);
            row.Publish(expired);
            session.Status = "凭据已失效，请重新登录";
            if (ReferenceEquals(login, session)) LoginChanged();
            Notify(Error(error));
        }
        catch (Exception error) when (error is PanAccountException
            { Code: "NETWORK_ERROR" or "TIMEOUT" or "UPSTREAM_HTTP" or "UPSTREAM_ERROR" } or
            BridgeException { Code: "DISCONNECTED" or "TIMEOUT" or "CLOSED" })
        {
            if (!current() || !ReferenceEquals(login, session)) return;
            DebugLog.Warn(DebugCategories.Storage, "pan.accounts", "save.verify.failed",
                new { provider = row.Provider }, error: error);
            if (row.Revision is { } revision) verificationAttempts.Add((row.Provider, revision));
            session.Status = "已保存，稍后可在列表刷新验证";
            LoginChanged();
            Notify("凭据已保存，稍后可在列表刷新验证");
        }
    }

    public Task CloseLoginAsync()
    {
        RetireLogin();
        LoginChanged();
        return cleanup;
    }
    private void RetireLogin()
    {
        var retired = login;
        if (retired is null) return;
        var before = cleanup;
        login = null;
        PausePolling(retired);
        retired.Lifetime.Cancel();
        retired.Row.Editing = false; retired.Row.Changed();
        cleanup = Track(Cleanup());
        async Task Cleanup()
        {
            try
            {
                await before;
                await retired.Start;
                if (retired.SessionId is { } sessionId && !retired.Confirmed)
                    await Call("login.cancel", new { sessionId });
            }
            catch (PanAccountException error) when (error.Code is "LOGIN_EXPIRED" or "CANCELLED" or "CLOSED") { }
            catch (BridgeException error) when (error.Code is "CANCELLED" or "CLOSED") { }
            catch (Exception error) { if (active && !stopping) Notify(Error(error)); }
            finally
            {
                await retired.PollWork;
                await retired.Save;
                retired.Image = null;
                retired.Lifetime.Dispose();
                FlushPendingReload();
            }
        }
    }
}
