using System.ComponentModel;
using System.Runtime.CompilerServices;
using MeowFilm.Capabilities.Accounts;

namespace MeowFilm.Capabilities;

/// <summary>Display-only account consumer. Activation reads local state; only Refresh contacts a platform.</summary>
public sealed class MusicAccountDetailsViewModel(MusicAccountOwner source) : INotifyPropertyChanged, IAsyncDisposable
{
    private readonly MusicAccountOwner source = source ?? throw new ArgumentNullException(nameof(source));
    private MusicPlatformAccount? account;
    private MusicAccountDetails? snapshot;
    private CancellationTokenSource? visible, request, expiration;
    private Task requests = Task.CompletedTask, expirationTask = Task.CompletedTask;
    private Task? disposal;
    private bool busy, disposed;
    private string status = "";
    private (MusicPlatformAccount Selected, CancellationTokenSource Request)? activeRefresh;
    private (string Platform, long ExpectedGeneration, string UserId, string Status)? settledRefreshError;
    private (string Platform, long Generation)? settledRefreshSuccess;

    private static readonly string[] AllProperties =
    [
        nameof(IsBusy), nameof(CanRefresh), nameof(DisplayName), nameof(Avatar), nameof(Status), nameof(MembershipSummary)
    ];

    public event PropertyChangedEventHandler? PropertyChanged;
    public event Action<MusicAccountDetails>? Observed;
    public bool IsBusy => busy;
    public bool CanRefresh => !disposed && visible is not null && !busy &&
        (snapshot?.State ?? account?.State) is "saved" or "verified";
    public string DisplayName => snapshot?.Profile?.DisplayName ?? "";
    public string Avatar => snapshot?.Profile?.Avatar is { } address &&
        Uri.TryCreate(address, UriKind.Absolute, out var uri) && uri.Scheme is "https" or "http" &&
        uri.UserInfo.Length == 0 ? address : "";
    public string Status => status;
    public string MembershipSummary
    {
        get
        {
            if (snapshot is null) return visible is null ? "" : "权益未确认";
            long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            if (snapshot.Membership.Vip == true && snapshot.Membership.ExpiresAt is { } expired && expired <= now)
                return "VIP无效";
            if (snapshot.MembershipFreshness != MusicAccountDetailsFreshness.Fresh ||
                snapshot.MembershipRecheckAt <= now || snapshot.Membership.Vip is null) return "权益未确认";
            if (snapshot.Membership.Vip == false) return "VIP无效";
            string tier = snapshot.Membership.Tier switch
            {
                "svip" or "huge_vip" or "concept:svip" => "SVIP",
                _ => "VIP"
            };
            if (snapshot.Membership.ExpiresAt is not { } expiry) return tier + "有效";
            try
            {
                return tier + "有效 · " + DateTimeOffset.FromUnixTimeMilliseconds(expiry)
                    .ToLocalTime().ToString("yyyy.MM.dd");
            }
            catch (ArgumentOutOfRangeException) { return "权益未确认"; }
        }
    }

    public void SelectAccount(MusicPlatformAccount? value)
    {
        if (disposed || Equals(account, value)) return;
        if (activeRefresh is { } active && value is not null && value.Platform == active.Selected.Platform &&
            value.UserId == active.Selected.UserId && value.Generation == active.Selected.Generation + 1 &&
            (value.State is "saved" or "verified")) { account = value; Notify(); return; }
        if (settledRefreshError is { } settled && value is not null && value.Platform == settled.Platform &&
            value.UserId == settled.UserId && value.Generation == settled.ExpectedGeneration && value.State == "saved")
        { account = value; settledRefreshError = null; _ = ReadAsyncPreservingStatus(); Notify(); return; }
        settledRefreshError = null; settledRefreshSuccess = null; Cancel(expiration);
        account = value; snapshot = null; busy = false; status = "";
        if (visible is not null && value is not null) _ = ReadAsync(); else Notify();
    }
    public void Invalidate(string platform)
    {
        if (disposed || account?.Platform != platform) return;
        if (activeRefresh is { Selected.Platform: var activePlatform } active && activePlatform == platform)
        { Cancel(expiration); snapshot = null; Notify(); return; }
        if (settledRefreshError is { } settled && settled.Platform == platform && account.Generation == settled.ExpectedGeneration)
        { Cancel(expiration); snapshot = null; _ = ReadAsyncPreservingStatus(); return; }
        settledRefreshError = null; settledRefreshSuccess = null; Cancel(expiration);
        snapshot = null; busy = false; status = "";
        if (visible is not null) _ = ReadAsync(); else Notify();
    }

    public Task ActivateAsync(CancellationToken token = default)
    {
        if (disposed) return Task.CompletedTask;
        if (visible is not null) return requests;
        visible = CancellationTokenSource.CreateLinkedTokenSource(token);
        if (account is not null && (snapshot is null || snapshot.Platform != account.Platform || snapshot.Generation != account.Generation)) { settledRefreshError = null; settledRefreshSuccess = null; status = ""; return ReadAsync(); }
        if (account is not null && snapshot is { } retained)
        {
            Notify(); ScheduleExpiration(account);
            if (retained.State == "verified" && retained.MembershipFreshness != MusicAccountDetailsFreshness.Fresh) source.TriggerBackgroundDetailsRefresh(retained.Platform, retained.Generation);
            return Task.CompletedTask;
        }
        Notify();
        return Task.CompletedTask;
    }
    public Task ReadAsync() => Start(refresh: false);
    private Task ReadAsyncPreservingStatus() => Start(refresh: false, preserveStatus: true);
    public async Task RefreshAsync()
    {
        if (disposed || visible is null) return;
        if (busy)
        {
            try { await requests; }
            catch { }
        }
        if (CanRefresh) await Start(refresh: true);
    }
    internal void ReloadFromCache()
    {
        if (disposed) return;
        if (visible is null) snapshot = null;
        else if (activeRefresh is { } active && account is { } current && current.Platform == active.Selected.Platform && current.Generation == active.Selected.Generation) _ = ReadAsyncPreservingStatus();
        else if (settledRefreshError is { } settled && account is { } currentError && currentError.Platform == settled.Platform && currentError.Generation == settled.ExpectedGeneration) _ = ReadAsyncPreservingStatus();
        else { settledRefreshError = null; settledRefreshSuccess = null; status = ""; _ = ReadAsync(); }
    }

    private Task Start(bool refresh, bool preserveStatus = false)
    {
        if (disposed || visible is null || account is null || busy) return Task.CompletedTask;
        var selected = account;
        var cancellation = CancellationTokenSource.CreateLinkedTokenSource(visible.Token);
        Cancel(expiration); Cancel(request); request = cancellation;
        busy = true; if (!preserveStatus) status = ""; if (refresh) { settledRefreshError = null; settledRefreshSuccess = null; activeRefresh = (selected, cancellation); } Notify();
        return requests = Run();

        async Task Run()
        {
            bool refreshAuthFailure = false;
            await Task.Yield();
            try
            {
                // A replaced page or selection never frees an old physical request early.
                cancellation.Token.ThrowIfCancellationRequested();
                var result = refresh
                    ? await source.RefreshDetailsAsync(selected.Platform, selected.Generation, CancellationToken.None)
                    : await source.ReadDetailsAsync(selected.Platform, CancellationToken.None);
                cancellation.Token.ThrowIfCancellationRequested();
                if (!Current()) return;
                if (result.Platform != selected.Platform || result.Generation < selected.Generation ||
                    result.Generation > 9_007_199_254_740_991L ||
                    refresh && result.Generation != selected.Generation && !(selected.State == "saved" && result.State == "verified" && result.Generation == selected.Generation + 1) ||
                    result.State is not ("none" or "saved" or "verified" or "revoked") ||
                    refresh && selected.State is not ("saved" or "verified"))
                    throw new MusicOperationException("STALE_SESSION");
                snapshot = result;
                if (!refresh && result.State == "verified" && result.MembershipFreshness != MusicAccountDetailsFreshness.Fresh) source.TriggerBackgroundDetailsRefresh(result.Platform, result.Generation);
                status = result.ErrorCode is { Length: > 0 } code ? Error(code) :
                    refresh && result.VerificationDeferred ? "等待平台验证" : preserveStatus ? status : "";
                foreach (var observer in Observed?.GetInvocationList() ?? [])
                {
                    try { ((Action<MusicAccountDetails>)observer)(result); }
                    catch { /* A display observer cannot alter the authoritative read/CAS outcome. */ }
                }
            }
            catch (OperationCanceledException) { if (refresh && Current()) status = "已取消"; }
            catch (Exception error)
            {
                if (!Current()) return;
                string code = MusicErrors.ErrorCode(error) ?? "INVALID_RESPONSE";
                if (code is "STALE_SESSION" or "SESSION_CHANGED" or "IDENTITY_MISMATCH" or
                    "AUTH_REQUIRED" or "AUTH_EXPIRED" or "INVALID_CREDENTIALS" or
                    "HANDOFF_UNCONFIRMED" or "CLOSED")
                    snapshot = null;
                status = Error(code);
                refreshAuthFailure = refresh && selected.State == "verified" && code is ("AUTH_REQUIRED" or "AUTH_EXPIRED" or "INVALID_CREDENTIALS" or "IDENTITY_MISMATCH");
            }
            finally
            {
                bool current = Current();
                if (ReferenceEquals(request, cancellation)) request = null;
                if (activeRefresh is { Request: var activeRequest } && ReferenceEquals(activeRequest, cancellation)) activeRefresh = null;
                if (refreshAuthFailure && snapshot is null && account is { } currentAccount && currentAccount.Generation == selected.Generation)
                    settledRefreshError = (selected.Platform, selected.Generation + 1, selected.UserId, status);
                else if (refresh && snapshot is { } settledSnapshot) settledRefreshSuccess = (settledSnapshot.Platform, settledSnapshot.Generation);
                cancellation.Dispose();
                if (current)
                {
                    busy = false; Notify();
                    ScheduleExpiration(account!);
                }
            }
            bool Current() => !disposed && visible is not null && !cancellation.IsCancellationRequested &&
                ReferenceEquals(request, cancellation) && account is { } current && current.Platform == selected.Platform &&
                (current.Generation == selected.Generation || (refresh && current.Generation == selected.Generation + 1 && current.UserId == selected.UserId)) && (selected.UserId.Length == 0 || current.UserId == selected.UserId);
        }
    }
    private void ScheduleExpiration(MusicPlatformAccount selected)
    {
        Cancel(expiration);
        if (visible is null || snapshot is null) return;
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        long[] deadlines = [snapshot.ProfileExpiresAt, snapshot.MembershipRecheckAt, snapshot.Membership.ExpiresAt ?? 0];
        long next = deadlines.Where(t => t > now && t - now <= 30L * 24 * 60 * 60 * 1000).DefaultIfEmpty(0).Min();
        if (next == 0) return;
        var cancellation = CancellationTokenSource.CreateLinkedTokenSource(visible.Token);
        expiration = cancellation;
        expirationTask = Expire();
        async Task Expire()
        {
            try
            {
                await Task.Delay(TimeSpan.FromMilliseconds(Math.Max(1, next - now)), cancellation.Token);
                if (!ReferenceEquals(account, selected) || visible is null || disposed) return;
                // One deadline-driven local read, not a polling or HTTP refresh loop.
                if (account is not null && !busy) await ReadAsync();
                else Notify();
            }
            catch (OperationCanceledException) { }
            finally
            {
                if (ReferenceEquals(expiration, cancellation)) expiration = null;
                cancellation.Dispose();
            }
        }
    }
    public async Task DeactivateAsync()
    {
        var old = visible; visible = null;
        Cancel(request); Cancel(expiration); Cancel(old);
        busy = false; status = ""; Notify();
        try { await expirationTask; }
        finally { old?.Dispose(); }
    }
    public ValueTask DisposeAsync()
    {
        if (disposal is not null) return new(disposal);
        disposed = true;
        return new(disposal = DisposeCore());
        async Task DisposeCore()
        {
            // Cache one receipt before cancellation or bindings can re-enter.
            await Task.Yield();
            await DeactivateAsync();
            await requests.ConfigureAwait(false);
            await expirationTask.ConfigureAwait(false);
        }
    }
    private static void Cancel(CancellationTokenSource? source)
    {
        try { source?.Cancel(); } catch (ObjectDisposedException) { }
    }
    private void Notify()
    {
        foreach (string name in AllProperties) Changed(name);
    }
    private void Changed([CallerMemberName] string name = "") => PropertyChanged?.Invoke(this, new(name));
    private static string Error(string code) => code switch
    {
        "AUTH_REQUIRED" or "AUTH_EXPIRED" or "INVALID_CREDENTIALS" => "账号会话无效或已过期",
        "STALE_SESSION" or "SESSION_CHANGED" or "IDENTITY_MISMATCH" => "账号会话已变更",
        "HANDOFF_UNCONFIRMED" => "账号写入待核对",
        "RATE_LIMITED" => "请求过于频繁",
        "VERIFICATION_REQUIRED" or "DEVICE_CONTEXT_REQUIRED" => "等待平台验证",
        "CANCELLED" => "已取消",
        "CLOSED" => "已停止",
        "UNSUPPORTED" => "资料读取不可用",
        _ => "资料或权益读取失败"
    };
}
