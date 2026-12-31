using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Feedback;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Sync;
using MeowFilm.Desktop;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media.Imaging;
using SkiaSharp;

namespace MeowFilm.Capabilities;

public sealed record MusicPlatformAccount(string Platform, string Name, string State,
    string DisplayName = "", string UserId = "", long Generation = 0, string Avatar = "", bool ShareEnabled = false)
{
    public string Platform { get; } = Platform;
    public string Name { get; } = Name;
    public string State { get; } = State;
    public string DisplayName { get; } = DisplayName;
    public string UserId { get; } = UserId;
    public long Generation { get; } = Generation;
    public bool ShareEnabled { get; } = ShareEnabled;

    public string StateText => State switch
    {
        "none" => "未登录", "saved" => "会话已保存，待验证", "verified" => "会话验证成功",
        "revoked" => "会话已撤销", _ => "未读取"
    };
    public bool HasSession => State is "saved" or "verified" or "revoked";
}

public sealed partial class MusicAccountsController : INotifyPropertyChanged, IAsyncDisposable
{
    private readonly MusicAccountOwner accounts;
    private readonly MusicPreferencesService preferences;
    private readonly Func<FrameworkElement> modalOwner;
    private readonly DispatcherQueue dispatcher;
    private CancellationTokenSource? qrCancellation;
    private Task qrWork = Task.CompletedTask;
    private readonly SemaphoreSlim qrTransitions = new(1, 1);
    private bool stopping, disposed;
    private MusicFeedbackSettings? feedback;
    private MusicPlatformAccount? selectedAccount;
    private string accountStatus = "";
    private WriteableBitmap? accountQrImage;
    private string? qrPlatform;
    private MusicAccountQrChallenge? qrChallenge;
    private bool qrLoading;
    private Task? disposal;

    public MusicAccountsController(MusicAccountOwner accounts, MusicPreferencesService preferences,
        MusicLibrarySyncService sync, DispatcherQueue dispatcher, Func<FrameworkElement> modalOwner)
    {
        this.accounts = accounts; this.preferences = preferences;
        this.dispatcher = dispatcher; this.modalOwner = modalOwner;
        LibrarySync = new(sync, () => disposed, dispatcher);
        foreach (string platform in AccountRules.Platforms)
        {
            Accounts.Add(new(platform, MusicPlatformInfo.DisplayName(platform), "unknown"));
            var row = new MusicFeedbackPlatformRow(platform);
            FeedbackPlatforms.Add(row);
            PlatformSettings.Add(new(this, row, platform, MusicPlatformInfo.DisplayName(platform), accounts));
        }
        accounts.SessionChanged += SessionChanged;
        accounts.DetailsChanged += DetailsChanged;
        accounts.ShareChanged += ShareChanged;
        preferences.FeedbackSettingsChanged += FeedbackChanged;
    }

    public ObservableCollection<MusicPlatformAccount> Accounts { get; } = [];
    public ObservableCollection<MusicPlatformSettingsRow> PlatformSettings { get; } = [];
    public ObservableCollection<MusicFeedbackPlatformRow> FeedbackPlatforms { get; } = [];
    public MusicLibrarySyncViewModel LibrarySync { get; }
    public event PropertyChangedEventHandler? PropertyChanged;
    public event Action<string>? Notice;
    public event Action<string>? LoginSucceeded;
    public bool CanEdit => !disposed;
    internal bool CanEditFeedback => feedback is not null && !disposed;
    public MusicPlatformAccount? SelectedAccount { get => selectedAccount; set { selectedAccount = value; AccountBindings(); } }
    public string AccountStatus => accountStatus;
    private bool accountMutationBusy, sendingAccountSms, loggingInAccountSms;
    public bool AccountBusy => accountMutationBusy;
    public bool IsSendingAccountSms => sendingAccountSms;
    public bool IsLoggingInAccountSms => loggingInAccountSms;
    public bool CanManageAccount => !disposed && selectedAccount is not null && !accountTransferBusy && !accountMutationBusy;
    public WriteableBitmap? AccountQrImage => accountQrImage;
    public bool IsAccountQrLoading => qrLoading;
    public bool HasAccountQr => accountQrImage is not null;
    public bool IsAccountQrRefreshRequired => HasAccountQr && (qrChallenge is null || qrChallenge.ExpiresAt <= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() || accountStatus is not ("" or "等待扫码" or "等待确认"));
    public bool CanBeginAccountQr => CanManageAccount && !qrLoading;
    public bool CanCancelAccount => qrCancellation is not null;
    public string AccountQrAccessibleName => (SelectedAccount?.Name ?? "") + "登录二维码";
    private void Changed([CallerMemberName] string name = "") => PropertyChanged?.Invoke(this, new(name));
    private void AccountBindings()
    {
        Changed("");
        foreach (var row in PlatformSettings) row.Refresh();
    }
    private void SessionChanged(string platform) => dispatcher.TryEnqueue(() =>
    {
        if (disposed) return;
        PlatformSettings.First(row => row.Platform == platform).InvalidateDetails();
        _ = ObserveAsync(ReadAccountsAsync());
    });
    private void DetailsChanged(string platform) => dispatcher.TryEnqueue(() =>
    {
        if (disposed) return;
        PlatformSettings.First(row => row.Platform == platform).ReloadDetailsFromCache();
    });
    private void ShareChanged(string platform) => dispatcher.TryEnqueue(() =>
    {
        if (disposed) return;
        _ = ObserveAsync(ReadAccountsAsync());
    });
    private void FeedbackChanged(MusicFeedbackSettings value) => dispatcher.TryEnqueue(() => AcceptFeedback(value));
    private void AcceptFeedback(MusicFeedbackSettings value)
    {
        feedback = value;
        foreach (var row in FeedbackPlatforms) row.Apply(value.Enabled.Contains(row.Platform));
        AccountBindings();
    }
    private async Task ObserveAsync(Task work)
    {
        try { await work; }
        catch (OperationCanceledException) { }
        catch (Exception error) { Notice?.Invoke(MusicErrors.ErrorText(error)); }
    }
    internal async Task PreloadLocalAsync(CancellationToken token = default)
    {
        await ReadAccountsAsync();
        token.ThrowIfCancellationRequested();
        AcceptFeedback(await preferences.GetFeedbackSettingsAsync(token));
    }
    public async Task ReadAccountsAsync()
    {
        var result = await accounts.ListAccountsAsync();
        foreach (var item in result.Items)
        {
            int index = Accounts.IndexOf(Accounts.First(row => row.Platform == item.Platform));
            var next = new MusicPlatformAccount(item.Platform, MusicPlatformInfo.DisplayName(item.Platform), item.State,
                item.Profile?.DisplayName ?? "", item.Profile?.UserId ?? "", item.Generation, item.Profile?.Avatar ?? "", item.ShareEnabled);
            if (next.Generation < Accounts[index].Generation) continue;
            if (Accounts[index] != next) Accounts[index] = next;
            if (selectedAccount?.Platform == next.Platform) selectedAccount = next;
        }
        AccountBindings();
    }
    public async Task RefreshAfterImportAsync()
    {
        await ReadAccountsAsync();
        AcceptFeedback(await preferences.GetFeedbackSettingsAsync());
        LibrarySync.InvalidateStatus();
        if (LibrarySync.IsActive) await LibrarySync.RefreshStatusAsync();
    }
    public async Task ActivatePlatformSettingsAsync(CancellationToken token = default)
    {
        if (feedback is null || Accounts.Any(a => a.State == "unknown"))
        {
            await ReadAccountsAsync();
            token.ThrowIfCancellationRequested();
            AcceptFeedback(await preferences.GetFeedbackSettingsAsync(token));
        }
        token.ThrowIfCancellationRequested();
        await LibrarySync.ActivateAsync(token);
        token.ThrowIfCancellationRequested();
        await Task.WhenAll(PlatformSettings.Select(row => row.ActivateAsync(token)));
    }
    public async Task DeactivateAsync()
    {
        await CancelAccountAsync();
        await Task.WhenAll(PlatformSettings.Select(row => row.DeactivateAsync()));
        await LibrarySync.DeactivateAsync();
    }
    public async Task OpenPlatformLoginAsync(MusicPlatformSettingsRow row)
    {
        SelectedAccount = Accounts.First(account => account.Platform == row.Platform);
        await BeginAccountQrAsync();
    }
    public async Task SetPlatformFeedbackAsync(MusicPlatformSettingsRow row, bool enabled)
    {
        var current = feedback ?? throw new MusicOperationException("NOT_READY");
        var enabledPlatforms = current.Enabled.Where(p => p != row.Platform).ToList();
        if (enabled) enabledPlatforms.Add(row.Platform);
        AcceptFeedback(await preferences.SaveFeedbackSettingsAsync(current.Revision, enabledPlatforms, CancellationToken.None));
    }
    public async Task SetPlatformShareAsync(MusicPlatformSettingsRow row, bool enabled)
    {
        await accounts.SetShareEnabledAsync(row.Platform, enabled, CancellationToken.None);
        await ReadAccountsAsync();
    }
    internal MusicPlatformAccount? AccountDetailsSelection(string platform) => Accounts.FirstOrDefault(row => row.Platform == platform && row.HasSession);
    internal void AccountDetailsObserved(MusicAccountDetails details)
    {
        int index = Accounts.IndexOf(Accounts.First(row => row.Platform == details.Platform));
        var old = Accounts[index];
        if (details.Generation < old.Generation) return;
        var next = new MusicPlatformAccount(old.Platform, old.Name, details.State,
            details.Profile?.DisplayName ?? "", details.Profile?.UserId ?? "", details.Generation, details.Profile?.Avatar ?? "", old.ShareEnabled);
        if (next == old) return;
        Accounts[index] = next; AccountBindings();
    }
    internal bool CanLogoutAccount(MusicPlatformAccount account) => !disposed && account.HasSession;
    public async Task LogoutAccountAsync(MusicPlatformAccount account, bool confirmed)
    {
        if (!confirmed) return;
        await CancelAccountAsync();
        accountMutationBusy = true; AccountBindings();
        try { await accounts.LogoutAccountAsync(account.Platform); await ReadAccountsAsync(); }
        finally { accountMutationBusy = false; AccountBindings(); }
    }
    private Task<bool> ConfirmResetSyncAccountAsync(string platform, CancellationToken token) => ConfirmAsync("解绑旧账号的同步关系？", "平台同步", token);
    public async Task ResetPlatformSyncAccountAsync(string platform)
    {
        if (await ConfirmResetSyncAccountAsync(platform, CancellationToken.None)) await LibrarySync.ResetAccountAsync(platform, true);
    }
    public async Task SetPlatformSyncAsync(MusicPlatformSettingsRow row, string kind, bool enabled)
    {
        if (enabled && await LibrarySync.RequiresEnableSyncChoiceAsync(row.Platform, kind))
            await ChooseSyncModeAsync(row, kind);
        else
            await LibrarySync.SetAsync(row.Sync, kind, enabled);
    }

    internal async Task ChooseSyncModeAsync(MusicPlatformSettingsRow row, string kind)
    {
        var result = await DesktopModalHost.ShowDialogAsync(modalOwner(), new DesktopDialogRequest
        {
            Title = kind == "favorites" ? "开启收藏同步" : "开启歌单同步",
            Message = "本地已有内容，选择同步方式。",
            PrimaryButtonText = "与平台合并",
            SecondaryButtonText = "以本地覆盖平台",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary
        });
        if (result == DesktopDialogResult.None) return;
        if (result == DesktopDialogResult.Secondary)
        {
            var preview = await LibrarySync.PrepareOverwritePreviewAsync(row.Platform, kind);
            if (await ReviewAsync(preview)) await LibrarySync.ApproveAndEnableOverwriteAsync(preview);
            return;
        }
        await LibrarySync.SetAsync(row.Sync, kind, true);
    }
    public Task<MusicLibrarySyncResult> DownloadPlatformPlaylistsAsync(string platform, CancellationToken cancellationToken = default) =>
        LibrarySync.DownloadPlatformPlaylistsAsync(platform, cancellationToken);

    public async Task ConfirmPlatformSyncAsync()
    {
        var preview = await LibrarySync.LoadConfirmationPreviewAsync();
        if (await ReviewAsync(preview)) await LibrarySync.ConfirmAsync(preview);
    }

    internal MusicSyncOverwritePreviewDialogView? ConfirmationPreview { get; private set; }

    private async Task<bool> ReviewAsync(MusicSyncConfirmationPreview preview)
    {
        bool overwrite = preview.Mode == MusicSyncConfirmationMode.OverwriteRemote;
        var view = new MusicSyncOverwritePreviewDialogView(preview);
        ConfirmationPreview = view;
        try
        {
            return await DesktopModalHost.ShowDialogAsync(modalOwner(), new DesktopDialogRequest
            {
                Title = overwrite ? "以本地覆盖平台" : "确认同步变更",
                Content = view,
                PrimaryButtonText = overwrite ? "确认覆盖" : "确认继续",
                CloseButtonText = "取消",
                DefaultButton = DesktopDialogDefaultButton.Close,
                DismissOnOutside = false
            }) == DesktopDialogResult.Primary;
        }
        finally { ConfirmationPreview = null; }
    }
    private async Task<bool> ConfirmAsync(string message, string title, CancellationToken token) =>
        await DesktopModalHost.ShowDialogAsync(modalOwner(), new DesktopDialogRequest { Title = title, Message = message, PrimaryButtonText = "确认", CloseButtonText = "取消" }, token) == DesktopDialogResult.Primary;
    private static string AccountError(Exception error) => MusicErrors.ErrorText(error);
    public async Task BeginAccountQrAsync()
    {
        if (!CanBeginAccountQr) return;
        qrCancellation?.Cancel();
        await qrTransitions.WaitAsync();
        try
        {
            LeaveAccountSms();
            accountStatus = "";
            await CancelQrCoreAsync();
            if (SelectedAccount is not { } selected || disposed) return;
            StartQrPolling(selected.Platform);
        }
        finally { qrTransitions.Release(); }
    }

    /// <summary>Switching back to the QR tab resumes an unexpired challenge instead of requesting a new code.</summary>
    public async Task ResumeAccountQrAsync()
    {
        if (!CanBeginAccountQr) return;
        await qrTransitions.WaitAsync();
        try
        {
            LeaveAccountSms();
            if (SelectedAccount is not { } selected || disposed) return;
            if (qrChallenge is not null && qrPlatform == selected.Platform)
            {
                if (!qrWork.IsCompleted) await qrWork;
                if (qrChallenge is { } challenge && qrPlatform == selected.Platform &&
                    challenge.ExpiresAt > DateTimeOffset.UtcNow.ToUnixTimeMilliseconds())
                {
                    accountStatus = "等待扫码";
                    StartQrPolling(selected.Platform);
                    AccountBindings();
                    return;
                }
            }
            await CancelQrCoreAsync();
            accountStatus = "";
            StartQrPolling(selected.Platform);
        }
        finally { qrTransitions.Release(); }
    }

    /// <summary>Tab switch pauses polling only; the unexpired challenge and QR image are preserved.</summary>
    internal void PauseAccountQr()
    {
        var cancellation = qrCancellation;
        qrCancellation = null;
        cancellation?.Cancel();
    }

    private void StartQrPolling(string platform)
    {
        var cancellation = new CancellationTokenSource();
        qrCancellation = cancellation; qrPlatform = platform;
        qrWork = RunQrAsync(platform, cancellation);
    }

    private async Task RunQrAsync(string platform, CancellationTokenSource cancellation)
    {
        var token = cancellation.Token;
        try
        {
            var challenge = qrChallenge;
            if (challenge is null)
            {
                qrLoading = true;
                AccountBindings();
                challenge = await accounts.BeginQrAsync(platform, CancellationToken.None);
                token.ThrowIfCancellationRequested();
                qrChallenge = challenge;
                accountQrImage = challenge.DisplayKind == "png" ? MusicAccountQrImage.DecodePng(challenge.ImageBase64!) : MusicAccountQrImage.Create(challenge.Url!);
                qrLoading = false;
                accountStatus = "等待扫码"; AccountBindings();
            }
            while (!token.IsCancellationRequested)
            {
                long remainingToExpiresAtMs = challenge.ExpiresAt - DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                if (remainingToExpiresAtMs <= 0) { accountStatus = "二维码已过期"; break; }
                var reply = await accounts.PollQrAsync(platform, challenge.ChallengeId, CancellationToken.None);
                token.ThrowIfCancellationRequested();
                accountStatus = reply.Status switch { "waiting" => "等待扫码", "confirming" => "等待确认", "refused" => "已拒绝登录", "authenticated" => "登录成功", _ => "二维码已过期" };
                AccountBindings();
                if (reply.Status is not ("waiting" or "confirming")) { if (reply.Status == "authenticated") { qrPlatform = null; await ReadAccountsAsync(); if (!token.IsCancellationRequested && !disposed) LoginSucceeded?.Invoke(platform); } break; }
                remainingToExpiresAtMs = challenge.ExpiresAt - DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                if (remainingToExpiresAtMs <= 0) continue;
                await Task.Delay(TimeSpan.FromMilliseconds(Math.Min(3000, remainingToExpiresAtMs)), token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) when (token.IsCancellationRequested && MusicErrors.ErrorCode(error) is "CANCELLED" or "STALE_SESSION") { }
        catch (Exception error) { Notice?.Invoke(MusicErrors.ErrorText(error)); }
        finally { qrLoading = false; if (ReferenceEquals(qrCancellation, cancellation)) { qrCancellation = null; } cancellation.Dispose(); AccountBindings(); }
    }
    public async Task CancelAccountAsync()
    {
        qrCancellation?.Cancel();
        await qrTransitions.WaitAsync();
        try { LeaveAccountSms(); await CancelQrCoreAsync(); accountStatus = ""; AccountBindings(); }
        finally { qrTransitions.Release(); }
    }
    private async Task CancelQrCoreAsync()
    {
        var cancellation = qrCancellation;
        if (cancellation is null && qrPlatform is null && qrChallenge is null) return;
        cancellation?.Cancel();
        var active = qrWork;
        var cancel = qrPlatform is { } platform ? accounts.CancelAccountAsync(platform) : Task.CompletedTask;
        try { await Task.WhenAll(active, cancel); }
        finally
        {
            if (ReferenceEquals(qrCancellation, cancellation)) { qrCancellation = null; qrPlatform = null; qrChallenge = null; accountQrImage = null; }
            AccountBindings();
        }
    }
    public ValueTask DisposeAsync() => new(disposal ??= DisposeCoreAsync());
    private async Task DisposeCoreAsync()
    {
        stopping = true;
        await DeactivateAsync();
        await accountTransferSettlement;
        disposed = true;
        accounts.SessionChanged -= SessionChanged;
        accounts.DetailsChanged -= DetailsChanged;
        accounts.ShareChanged -= ShareChanged;
        preferences.FeedbackSettingsChanged -= FeedbackChanged;
        foreach (var row in PlatformSettings) await row.DisposeAsync();
        await LibrarySync.DisposeAsync();
    }
}
