using MeowFilm.Core.Runtime;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Desktop;

public sealed partial class SyncSettingsView : UserControl
{
    private readonly IDesktopSyncService sync;
    private readonly DispatcherQueue uiDispatcher;
    private bool applying;
    private bool busy;

    public SyncSettingsView(IDesktopSyncService sync)
    {
        this.sync = sync;
        uiDispatcher = DispatcherQueue;
        InitializeComponent();
    }

    private string SelectedProvider => (ProviderCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "http";
    private string SelectedMode => (ModeCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "single";
    private string SelectedMusicMode => (MusicSyncModeCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "server";

    private void SetBusyControlsEnabled(bool enabled)
    {
        MusicSyncModeCombo.IsEnabled = enabled;
        NovelFollowServerCheck.IsEnabled = enabled;
        MigrateSubdirButton.IsEnabled = enabled && sync.Profile?.MigrationPaused != true;
    }

    private void View_Loaded(object sender, RoutedEventArgs e)
    {
        sync.ProfileChanged -= OnProfileChanged;
        sync.ProfileChanged += OnProfileChanged;
        if (sync.Profile is { } existing)
            ApplyProfile(existing);
        _ = LoadProfileAsync();
    }

    private void View_Unloaded(object sender, RoutedEventArgs e)
    {
        if (IsLoaded) return;
        sync.ProfileChanged -= OnProfileChanged;
    }

    private void OnProfileChanged(object? sender, SyncProfileSnapshot snapshot)
    {
        _ = uiDispatcher.TryEnqueue(() =>
        {
            if (IsLoaded) ApplyProfile(snapshot);
        });
    }

    private async Task LoadProfileAsync()
    {
        try
        {
            var profile = await sync.LoadProfileAsync();
            if (IsLoaded) ApplyProfile(profile);
        }
        catch (Exception ex)
        {
            if (IsLoaded) NoticeOutlet.Post(this, SyncDialogs.FormatError(ex), level: "error");
        }
    }

    private void ApplyProfile(SyncProfileSnapshot p)
    {
        applying = true;
        try
        {
            SelectComboTag(ProviderCombo, p.ProviderKind);
            SelectComboTag(ModeCombo, p.Mode);
            SelectComboTag(MusicSyncModeCombo, p.MusicSyncMode);
            NovelFollowServerCheck.IsChecked = p.NovelFollowServer;

            EndpointBox.Text = p.CredentialsHidden ? "" : p.Endpoint;
            BasePathBox.Text = p.ProviderKind == "http" ? "" : p.BasePath;
            UsernameBox.Text = p.CredentialsHidden ? "" : p.Username;
            AccountPasswordBox.Password = "";
            AccountPasswordBox.PlaceholderText = p.HasPassword ? "已保存（留空保持不变）" : "密码";
            ServerUsernameBox.Text = p.ServerUsername;
            ServerPasswordBox.Password = "";
            ServerPasswordBox.PlaceholderText = p.HasServerPassword ? "已保存（留空保持不变）" : "服务器密码";

            UpdateFormVisibility(p);
            UpdateConnectedPresentation(p);
        }
        finally
        {
            applying = false;
        }
    }

    private static void SelectComboTag(ComboBox combo, string tag)
    {
        var match = combo.Items.OfType<ComboBoxItem>()
            .FirstOrDefault(item => string.Equals(item.Tag as string, tag, StringComparison.OrdinalIgnoreCase));
        combo.SelectedItem = match ?? combo.Items.FirstOrDefault();
    }

    private void UpdateFormVisibility(SyncProfileSnapshot? p)
    {
        string provider = SelectedProvider;
        string mode = SelectedMode;
        bool hiddenCreds = p is { CredentialsHidden: true } && provider == "webdav" && mode == "server";
        bool connected = p?.Enabled == true;
        bool isServer = mode == "server";
        bool isAdmin = p?.IsServerAdmin == true;
        bool isStandardUser = p?.IsServerStandardUser == true;

        UnconnectedSection.Visibility = connected ? Visibility.Collapsed : Visibility.Visible;
        ConnectedSection.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        HiddenCredentialsNotice.Visibility = hiddenCreds ? Visibility.Visible : Visibility.Collapsed;
        EndpointField.Visibility = hiddenCreds ? Visibility.Collapsed : Visibility.Visible;
        AccountCredentialsRow.Visibility = hiddenCreds ? Visibility.Collapsed : Visibility.Visible;

        EndpointLabel.Text = provider switch
        {
            "openlist" => "OpenList 地址",
            "webdav" => "WebDAV 地址",
            _ => "服务地址"
        };
        UsernameLabel.Text = provider == "webdav" ? "WebDAV 用户名" : "用户名";
        PasswordLabel.Text = provider == "webdav" ? "WebDAV 密码" : "密码";

        bool showBasePath = provider switch
        {
            "http" => false,
            "openlist" => !(connected && isStandardUser),
            "webdav" => !hiddenCreds,
            _ => false
        };
        BasePathField.Visibility = showBasePath ? Visibility.Visible : Visibility.Collapsed;
        WebDavServerCredentialsRow.Visibility = provider == "webdav" && isServer ? Visibility.Visible : Visibility.Collapsed;
        SetBusyControlsEnabled(!busy);
    }

    private void UpdateConnectedPresentation(SyncProfileSnapshot? p)
    {
        bool connected = p?.Enabled == true;
        ConnectedSection.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        UnconnectedSection.Visibility = connected ? Visibility.Collapsed : Visibility.Visible;
        if (!connected || p is null) return;
        bool isServer = p.Mode == "server";
        bool isAdmin = p.IsServerAdmin == true;

        ConnectedProviderText.Text = p.ProviderKind switch
        {
            "openlist" => "OpenList",
            "webdav" => "WebDAV",
            _ => "HTTP 服务"
        };
        ConnectedModeText.Text = isServer ? "服务器模式" : "单人模式";
        ServerOptionsSection.Visibility = connected && isServer ? Visibility.Visible : Visibility.Collapsed;
        ChangePasswordButton.Visibility = connected && isServer ? Visibility.Visible : Visibility.Collapsed;
        ManageUsersButton.Visibility = connected && isServer && isAdmin ? Visibility.Visible : Visibility.Collapsed;
        MigrateSubdirButton.Visibility = connected && isServer && isAdmin && (p.ProviderKind is "openlist" or "webdav")
            ? Visibility.Visible : Visibility.Collapsed;
        ServerActionButtonsPanel.Visibility = ManageUsersButton.Visibility == Visibility.Visible
            || ChangePasswordButton.Visibility == Visibility.Visible
            || MigrateSubdirButton.Visibility == Visibility.Visible
            ? Visibility.Visible : Visibility.Collapsed;
        SetBusyControlsEnabled(!busy);

        if (p.MigrationPaused)
        {
            MigrationBanner.Visibility = Visibility.Visible;
            MigrationStatusTextBlock.Text = string.IsNullOrWhiteSpace(p.MigrationStatusText)
                ? "管理员正在迁移服务器目录，同步已暂停等待完成"
                : p.MigrationStatusText;
        }
        else
        {
            MigrationBanner.Visibility = Visibility.Collapsed;
            MigrationStatusTextBlock.Text = "";
        }
        SetBusyControlsEnabled(!busy);
        MigrateSubdirButton.IsEnabled = !busy && !p.MigrationPaused;
    }

    private void Provider_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (applying) return;
        UpdateFormVisibility(sync.Profile);
    }

    private void Mode_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (applying) return;
        UpdateFormVisibility(sync.Profile);
    }

    private void ServerOption_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (applying || sync.Profile?.Enabled != true) return;
        _ = SaveSubOptionsOnlyAsync();
    }

    private void NovelFollowServer_Click(object sender, RoutedEventArgs e)
    {
        if (applying || sync.Profile?.Enabled != true) return;
        _ = SaveSubOptionsOnlyAsync();
    }

    private async Task SaveSubOptionsOnlyAsync()
    {
        if (busy)
        {
            if (sync.Profile is { } current) ApplyProfile(current);
            return;
        }
        busy = true;
        SetBusyControlsEnabled(false);
        try
        {
            // Sub-option updates preserve hidden WebDAV credentials and never re-trigger initial confirmation.
            var res = await sync.SaveProfileAsync(new SyncProfileSaveRequest
            {
                MusicSyncMode = SelectedMusicMode,
                NovelFollowServer = NovelFollowServerCheck.IsChecked == true
            });
            if (IsLoaded)
            {
                ApplyProfile(res.Profile);
                NoticeOutlet.Post(this, "同步选项已更新");
            }
        }
        catch (Exception ex)
        {
            if (IsLoaded)
            {
                if (sync.Profile is { } profile) ApplyProfile(profile);
                NoticeOutlet.Post(this, SyncDialogs.FormatError(ex), level: "error");
            }
        }
        finally
        {
            busy = false;
            SetBusyControlsEnabled(true);
        }
    }

    private async void SaveConnect_Click(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        busy = true;
        SetBusyControlsEnabled(false);
        DesktopButton.SetIsBusy(SaveConnectButton, true);
        try
        {
            var current = sync.Profile;
            string provider = SelectedProvider;
            string mode = SelectedMode;
            bool hiddenCreds = current is { CredentialsHidden: true } && provider == "webdav" && mode == "server";

            // Capture user-entered credentials BEFORE ApplyProfile resets password boxes.
            string enteredServerUser = ServerUsernameBox.Text.Trim();
            string enteredServerPass = ServerPasswordBox.Password;
            string enteredAccountUser = UsernameBox.Text.Trim();
            string enteredAccountPass = AccountPasswordBox.Password;

            var request = new SyncProfileSaveRequest
            {
                ProviderKind = provider,
                Mode = mode,
                Endpoint = hiddenCreds ? null : EndpointBox.Text.Trim(),
                BasePath = provider == "http" ? "" : (hiddenCreds ? null : BasePathBox.Text.Trim()),
                Username = hiddenCreds ? null : enteredAccountUser,
                Password = hiddenCreds ? null : (enteredAccountPass.Length > 0 ? enteredAccountPass : null),
                ServerUsername = provider == "webdav" && mode == "server" ? enteredServerUser : null,
                ServerPassword = provider == "webdav" && mode == "server" && enteredServerPass.Length > 0 ? enteredServerPass : null,
                MusicSyncMode = SelectedMusicMode,
                NovelFollowServer = NovelFollowServerCheck.IsChecked == true
            };

            var res = await sync.SaveProfileAsync(request);
            if (!IsLoaded) return;
            ApplyProfile(res.Profile);

            if (res.NeedsServerSetup)
            {
                string defaultUser = provider == "webdav" ? enteredServerUser : enteredAccountUser;
                string defaultPass = provider == "webdav" ? enteredServerPass : enteredAccountPass;
                var setup = await SyncDialogs.ShowColdServerSetupAsync(
                    this, provider, mode, res.CanInitializeServer, defaultUser, defaultPass);
                if (!setup.Confirmed) return;
                // HTTP/OpenList cold setup reuses saved draft credentials (null, null); WebDAV uses modal credentials.
                string? setupUser = provider == "webdav" ? setup.Username : null;
                string? setupPass = provider == "webdav" ? setup.Password : null;
                var setupResult = await sync.SetupServerAsync(mode, setupUser, setupPass);
                if (!IsLoaded) return;
                ApplyProfile(setupResult.Profile);
                NoticeOutlet.Post(this, "同步服务已初始化并连接");
                return;
            }

            if (res.NeedsInitialResolution)
            {
                var strategy = await SyncDialogs.ShowInitialResolutionAsync(this);
                if (strategy is null)
                {
                    var cancelled = await sync.CancelPendingConnectAsync();
                    if (IsLoaded) ApplyProfile(cancelled);
                    return;
                }
                var resolved = await sync.ResolveInitialAsync(strategy);
                if (!IsLoaded) return;
                ApplyProfile(resolved.Profile);
                NoticeOutlet.Post(this, strategy == "use_remote" ? "已下载远端数据并完成同步" : "已上传本机数据并完成同步");
                return;
            }

            if (res.MigrationPaused)
            {
                NoticeOutlet.Post(this, "管理员正在迁移服务器目录，同步已暂停等待完成");
                return;
            }

            NoticeOutlet.Post(this, "同步已连接");
        }
        catch (Exception ex)
        {
            if (IsLoaded) NoticeOutlet.Post(this, SyncDialogs.FormatError(ex), level: "error");
        }
        finally
        {
            busy = false;
            SetBusyControlsEnabled(true);
            DesktopButton.SetIsBusy(SaveConnectButton, false);
        }
    }

    private async void QuickImport_Click(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        var imported = await SyncDialogs.ShowQuickImportAsync(this, sync);
        if (imported is null || !IsLoaded) return;
        var profile = await sync.LoadProfileAsync();
        if (!IsLoaded) return;
        ApplyProfile(profile);
        if (imported.Imported.NeedsPasswordInput)
        {
            NoticeOutlet.Post(this, "已导入连接配置，请输入密码后点击保存并连接");
            return;
        }
        NoticeOutlet.Post(this, "已导入连接配置，正在连接");
        SaveConnect_Click(SaveConnectButton, new RoutedEventArgs());
    }

    private async void SyncNow_Click(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        busy = true;
        SetBusyControlsEnabled(false);
        DesktopButton.SetIsBusy(SyncNowButton, true);
        try
        {
            var res = await sync.TriggerSyncAsync();
            if (!IsLoaded) return;
            var profile = await sync.LoadProfileAsync();
            if (IsLoaded) ApplyProfile(profile);
            NoticeOutlet.Post(this, res.MigrationPaused ? "服务器正在迁移目录，同步已暂停" : "同步已完成");
        }
        catch (Exception ex)
        {
            if (IsLoaded) NoticeOutlet.Post(this, SyncDialogs.FormatError(ex), level: "error");
        }
        finally
        {
            busy = false;
            SetBusyControlsEnabled(true);
            DesktopButton.SetIsBusy(SyncNowButton, false);
        }
    }

    private async void Disconnect_Click(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        var confirm = await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
        {
            Title = "退出云同步",
            Message = "确定退出当前云同步吗？退出后将停止多端同步，本机已有数据将被保留。",
            PrimaryButtonText = "退出",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close
        });
        if (confirm != DesktopDialogResult.Primary) return;

        busy = true;
        SetBusyControlsEnabled(false);
        DesktopButton.SetIsBusy(DisconnectButton, true);
        try
        {
            var profile = await sync.DisconnectAsync();
            if (IsLoaded)
            {
                ApplyProfile(profile);
                NoticeOutlet.Post(this, "已退出云同步");
            }
        }
        catch (Exception ex)
        {
            if (IsLoaded) NoticeOutlet.Post(this, SyncDialogs.FormatError(ex), level: "error");
        }
        finally
        {
            busy = false;
            SetBusyControlsEnabled(true);
            DesktopButton.SetIsBusy(DisconnectButton, false);
        }
    }

    private async void ChangePassword_Click(object sender, RoutedEventArgs e)
    {
        if (await SyncDialogs.ShowChangePasswordAsync(this, sync) && IsLoaded)
            NoticeOutlet.Post(this, "密码已更新");
    }

    private async void ManageUsers_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new SyncUsersDialogView(sync);
        await DesktopModalHost.ShowSurfaceAsync(this, dialog, dismissOnOutside: false);
    }

    private async void MigrateSubdir_Click(object sender, RoutedEventArgs e)
    {
        var currentBase = sync.Profile?.BasePath ?? "";
        var migrated = await SyncDialogs.ShowMigrateSubdirAsync(this, sync, currentBase);
        if (migrated is not null && IsLoaded)
        {
            ApplyProfile(migrated.Profile);
            NoticeOutlet.Post(this, "服务器子目录迁移完成");
        }
    }
}
