using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public partial class PanAccountsView : UserControl
{
    private PanAccounts? observed;
    private bool active, loginShowing;
    private IDisposable? visibility;
    private DesktopWindow? window;
    private Button? loginAnchor;
    private CancellationTokenSource? loginLifetime, logoutCts;
    private (PanAccountRow Row, long? Revision)? logout;
    public PanAccounts? Accounts => DataContext as PanAccounts;
    private bool Active => IsLoaded && DesktopVisual.IsVisible(this) && window is { IsVisible: true, WindowState: not DesktopWindowState.Minimized };
    private bool DialogOpen => loginShowing || logoutCts is not null;

    public PanAccountsView()
    {
        InitializeComponent();
        Loaded += (_, _) => Attach();
        Unloaded += (_, _) => { if (!IsLoaded) Detach(); };
        DataContextChanged += (_, _) => { Bindings.Update(); if (IsLoaded) { Detach(); Attach(); } };
    }
    private void Attach()
    {
        if (visibility is not null || Accounts is not { } owner) return;
        observed = owner;
        owner.PropertyChanged += OwnerChanged;
        owner.NoticeRaised += Notify;
        window = DesktopWindow.GetWindow(this);
        if (window is not null) { window.WindowStateChanged += WindowChanged; window.VisibilityChanged += WindowChanged; }
        visibility = DesktopVisual.ObserveVisibility(this, _ => UpdateActivity());
    }
    private void Detach()
    {
        active = false;
        loginAnchor = null;
        visibility?.Dispose(); visibility = null;
        if (window is not null) { window.WindowStateChanged -= WindowChanged; window.VisibilityChanged -= WindowChanged; window = null; }
        loginLifetime?.Cancel(); RetireLogoutDialog();
        if (observed is not { } old) return;
        old.PropertyChanged -= OwnerChanged;
        old.NoticeRaised -= Notify;
        observed = null;
        _ = RunOwnerActionAsync(old.DeactivateAsync);
    }
    private void Notify(string message) => NoticeOutlet.Post(this, message);
    private void OwnerChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!ReferenceEquals(sender, observed)) return;
        if (logout is { } confirmation && (!confirmation.Row.CanLogout || confirmation.Row.Revision != confirmation.Revision)) RetireLogoutDialog();
        if (e.PropertyName == nameof(PanAccounts.LoginOpen))
        {
            if (observed?.LoginOpen == true) ShowLogin();
            else loginLifetime?.Cancel();
        }
    }
    private void WindowChanged(object? sender, EventArgs e) => UpdateActivity();
    private void UpdateActivity()
    {
        bool next = Active;
        if (active == next || observed is not { } owner) return;
        active = next;
        if (!active)
        {
            loginAnchor = null;
            loginLifetime?.Cancel();
            RetireLogoutDialog();
            _ = RunOwnerActionAsync(owner.DeactivateAsync);
        }
        else _ = RunOwnerActionAsync(owner.ActivateAsync);
    }
    private async Task RunOwnerActionAsync(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (Exception) { Notify("网盘操作失败，请重试"); }
    }
    private async void ShowLogin()
    {
        if (DialogOpen || !Active || observed is not { LoginOpen: true } owner) return;
        loginShowing = true;
        using var lifetime = new CancellationTokenSource();
        loginLifetime = lifetime;
        var content = new PanAccountLoginDialogView(owner);
        try
        {
            await DesktopModalHost.ShowSurfaceAsync(this, content, cancellationToken: lifetime.Token,
                onOpened: () => DesktopVisual.FocusFirst(content));
        }
        catch (OperationCanceledException) { }
        catch (Exception) { Notify("网盘操作失败，请重试"); }
        finally
        {
            content.Detach();
            await RunOwnerActionAsync(owner.CloseLoginAsync);
            if (ReferenceEquals(loginLifetime, lifetime)) loginLifetime = null;
            loginShowing = false;
            var anchor = loginAnchor; loginAnchor = null;
            if (Active && !DialogOpen && anchor is { IsEnabled: true } && DesktopVisual.IsVisible(anchor)) anchor.Focus(FocusState.Programmatic);
        }
    }
    private void RetireLogoutDialog()
    {
        logout = null;
        logoutCts?.Cancel();
        logoutCts = null;
    }
    private async void ShowLogoutDialog(PanAccountRow row, long? revision, Button? anchor)
    {
        if (DialogOpen || !Active) return;
        using var lifetime = new CancellationTokenSource();
        logoutCts = lifetime; logout = (row, revision);
        try
        {
            var result = await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
            {
                Title = "退出网盘账号", Message = "退出此账号？", PrimaryButtonText = "确定", CloseButtonText = "取消", DefaultButton = DesktopDialogDefaultButton.Close
            }, lifetime.Token);
            if (result == DesktopDialogResult.Primary && Active && Accounts is { } owner && row.Revision == revision)
                await RunOwnerActionAsync(() => owner.LogoutAsync(row));
        }
        catch (OperationCanceledException) { }
        catch (Exception) { Notify("网盘操作失败，请重试"); }
        finally
        {
            if (ReferenceEquals(logoutCts, lifetime)) { logoutCts = null; logout = null; }
            if (Active && !DialogOpen && anchor is { IsEnabled: true } && DesktopVisual.IsVisible(anchor)) anchor.Focus(FocusState.Programmatic);
        }
    }
    private void Login_Click(object sender, RoutedEventArgs e) => OpenLogin(sender, false);
    private void EditCredentials_Click(object sender, RoutedEventArgs e) => OpenLogin(sender, true);
    private async void OpenLogin(object sender, bool edit)
    {
        if (DialogOpen || !Active || observed is not { } owner || sender is not Button { DataContext: PanAccountRow row } anchor) return;
        loginAnchor = anchor;
        await RunOwnerActionAsync(() => edit ? owner.OpenCredentialsAsync(row) : owner.OpenLoginAsync(row));
    }
    private async void Refresh_Click(object sender, RoutedEventArgs e)
    { if (Active && Accounts is { } owner && sender is Button { DataContext: PanAccountRow row }) await RunOwnerActionAsync(() => owner.RefreshAsync(row)); }
    private async void Reload_Click(object sender, RoutedEventArgs e)
    { if (Active && Accounts is { } owner) await RunOwnerActionAsync(owner.ReloadAsync); }
    private void Logout_Click(object sender, RoutedEventArgs e)
    { if (Active && sender is Button { DataContext: PanAccountRow row } anchor && row.CanLogout) ShowLogoutDialog(row, row.Revision, anchor); }

    private PanAccountRow ResolveDebugRow(PanAccounts owner, string? platform)
    {
        if (owner.Rows.Count == 0)
            throw DebugApiException.InvalidState("Pan account rows are not loaded.");
        if (string.IsNullOrWhiteSpace(platform))
            return owner.Rows.FirstOrDefault(r => r.CanLogin) ?? owner.Rows[0];
        var key = platform.Trim();
        return DebugLookup.ResolveItem(owner.Rows, JsonSerializer.SerializeToElement(new { id = key }), "Pan platform",
            (row, value) => string.Equals(row.Provider, value, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(row.Name, value, StringComparison.OrdinalIgnoreCase));
    }

    internal async Task<object> DebugAccountLoginAsync(string? platform, bool close, string? mode, CancellationToken cancellationToken)
    {
        if (Accounts is not { } owner)
            throw DebugApiException.InvalidState("Pan accounts owner is unavailable.");
        if (close)
        {
            loginLifetime?.Cancel();
            await owner.CloseLoginAsync();
            return new { executed = true, domain = "film", command = "account.login", closed = true, loginOpen = owner.LoginOpen };
        }
        if (observed is null) Attach();
        var row = ResolveDebugRow(owner, platform);
        if (logoutCts is not null) RetireLogoutDialog();
        var normalizedMode = mode?.Trim().ToLowerInvariant();
        if (normalizedMode == "manual")
        {
            if (!row.CanEdit)
                throw DebugApiException.InvalidState($"Pan account '{row.Provider}' cannot open credential editor right now.");
            await owner.OpenCredentialsAsync(row);
        }
        else if (row.CanLogin)
        {
            await owner.OpenLoginAsync(row);
            if (normalizedMode == "qr" && !owner.QrMode && row.SupportsQr)
                await owner.SwitchMethodAsync(qr: true);
        }
        else if (row.CanEdit)
        {
            await owner.OpenCredentialsAsync(row);
        }
        else
        {
            throw DebugApiException.InvalidState($"Pan account '{row.Provider}' cannot start login (status: {row.Status ?? "unknown"}).");
        }
        ShowLogin();
        return new
        {
            executed = true,
            domain = "film",
            command = "account.login",
            platform = row.Provider,
            name = row.Name,
            loginOpen = owner.LoginOpen,
            qrMode = owner.QrMode
        };
    }

    internal async Task<object> DebugAccountLogoutAsync(string? platform, bool close, bool confirm, CancellationToken cancellationToken)
    {
        if (Accounts is not { } owner)
            throw DebugApiException.InvalidState("Pan accounts owner is unavailable.");
        if (close)
        {
            RetireLogoutDialog();
            return new { executed = true, domain = "film", command = "account.logout", closed = true };
        }
        if (observed is null) Attach();
        var row = ResolveDebugRow(owner, platform);
        if (!row.CanLogout)
            throw DebugApiException.InvalidState($"Pan account '{row.Provider}' cannot logout (status: {row.Status ?? "unknown"}).");
        if (loginShowing)
        {
            loginLifetime?.Cancel();
            await owner.CloseLoginAsync();
        }
        if (confirm)
        {
            RetireLogoutDialog();
            await owner.LogoutAsync(row);
            return new
            {
                executed = true,
                domain = "film",
                command = "account.logout",
                platform = row.Provider,
                name = row.Name,
                confirmed = true,
                status = row.Status
            };
        }
        RetireLogoutDialog();
        ShowLogoutDialog(row, row.Revision, null);
        return new
        {
            executed = true,
            domain = "film",
            command = "account.logout",
            platform = row.Provider,
            name = row.Name,
            popupOpen = true
        };
    }
}
