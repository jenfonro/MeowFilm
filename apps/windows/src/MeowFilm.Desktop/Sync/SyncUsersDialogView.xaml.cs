using System.Collections.ObjectModel;
using MeowFilm.Core.Runtime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Desktop;

public sealed class SyncUserDisplayRow(string username, string role, string? initialPassword = null)
{
    public string Username { get; } = username;
    public string Role { get; } = role;
    public string? InitialPassword { get; } = initialPassword;
    public string RoleLabel => Role == "admin" ? "管理员" : "普通用户";

    internal bool ContentEquals(SyncUserDisplayRow other) =>
        string.Equals(Username, other.Username, StringComparison.Ordinal) &&
        string.Equals(Role, other.Role, StringComparison.Ordinal) &&
        string.Equals(InitialPassword, other.InitialPassword, StringComparison.Ordinal);
}

public sealed partial class SyncUsersDialogView : UserControl, IDesktopDebugModal
{
    private readonly IDesktopSyncService sync;
    private readonly Dictionary<string, string> createdPasswords = new(StringComparer.Ordinal);
    private bool busy;

    public ObservableCollection<SyncUserDisplayRow> Rows { get; } = [];

    public SyncUsersDialogView(IDesktopSyncService sync)
    {
        this.sync = sync;
        InitializeComponent();
        Loaded += (_, _) => _ = LoadUsersAsync();
    }

    private void SetBusy(bool value)
    {
        busy = value;
        DesktopButton.SetIsBusy(RefreshUsersButton, value);
        AddUserButton.IsEnabled = !value;
    }

    private async Task LoadUsersAsync()
    {
        if (busy) return;
        SetBusy(true);
        try
        {
            var users = await sync.ListUsersAsync();
            ReconcileRows(users);
            EmptyStateText.Visibility = Rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        catch (Exception ex)
        {
            NoticeOutlet.Post(this, SyncDialogs.FormatError(ex), level: "error");
        }
        finally
        {
            SetBusy(false);
        }
    }

    private void ReconcileRows(IReadOnlyList<SyncServerUser> users)
    {
        var desired = new List<SyncUserDisplayRow>(users.Count);
        var keepNames = new HashSet<string>(StringComparer.Ordinal);
        foreach (var user in users)
        {
            createdPasswords.TryGetValue(user.Username, out var remembered);
            desired.Add(new SyncUserDisplayRow(user.Username, user.Role, remembered));
            keepNames.Add(user.Username);
        }

        // Remove deleted users without clearing unchanged rows.
        for (int i = Rows.Count - 1; i >= 0; i--)
        {
            if (!keepNames.Contains(Rows[i].Username))
                Rows.RemoveAt(i);
        }

        // Insert new users or update changed rows in place while preserving order.
        for (int targetIndex = 0; targetIndex < desired.Count; targetIndex++)
        {
            var next = desired[targetIndex];
            int currentIndex = -1;
            for (int j = targetIndex; j < Rows.Count; j++)
            {
                if (string.Equals(Rows[j].Username, next.Username, StringComparison.Ordinal))
                {
                    currentIndex = j;
                    break;
                }
            }

            if (currentIndex < 0)
            {
                Rows.Insert(targetIndex, next);
            }
            else
            {
                if (currentIndex != targetIndex)
                    Rows.Move(currentIndex, targetIndex);
                if (!Rows[targetIndex].ContentEquals(next))
                    Rows[targetIndex] = next;
            }
        }
    }

    private void Refresh_Click(object sender, RoutedEventArgs e) => _ = LoadUsersAsync();

    private void Close_Click(object sender, RoutedEventArgs e) =>
        DesktopModalHost.Find(this)?.Close(this);

    private async void AddUser_Click(object sender, RoutedEventArgs e)
    {
        var usernameBox = new TextBox
        {
            PlaceholderText = "用户名（2-32 位字母/数字/._-）",
            Style = (Style)Application.Current.Resources["MeowFilm.TextBox"]
        };
        var passwordBox = new PasswordBox { PlaceholderText = "密码（至少 6 位）" };
        var roleCombo = new ComboBox
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Style = (Style)Application.Current.Resources["MeowFilm.SettingsComboBox"]
        };
        roleCombo.Items.Add(new ComboBoxItem { Content = "普通用户", Tag = "user" });
        if (sync.Profile?.ProviderKind != "openlist")
            roleCombo.Items.Add(new ComboBoxItem { Content = "管理员", Tag = "admin" });
        roleCombo.SelectedIndex = 0;

        AutomationProperties.SetName(usernameBox, "新用户名");
        AutomationProperties.SetName(passwordBox, "新用户密码");
        AutomationProperties.SetName(roleCombo, "新用户角色");

        var errorText = new TextBlock
        {
            Style = (Style)Application.Current.Resources["MeowFilm.ErrorText"],
            Visibility = Visibility.Collapsed,
            TextWrapping = TextWrapping.Wrap
        };
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = "用户名", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(usernameBox);
        panel.Children.Add(new TextBlock { Text = "密码", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(passwordBox);
        panel.Children.Add(new TextBlock { Text = "角色", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(roleCombo);
        panel.Children.Add(errorText);

        string? createdName = null, createdPass = null;
        var res = await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
        {
            Title = "新建用户",
            Content = panel,
            PrimaryButtonText = "创建",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 400,
            OnPrimaryAsync = async () =>
            {
                string u = usernameBox.Text.Trim();
                string p = passwordBox.Password;
                string role = (roleCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "user";
                if (u.Length < 2 || p.Length < 6)
                {
                    errorText.Text = "请输入 2 位以上用户名与 6 位以上密码";
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
                try
                {
                    await sync.CreateUserAsync(u, p, role);
                    createdName = u;
                    createdPass = p;
                    return true;
                }
                catch (Exception ex)
                {
                    errorText.Text = SyncDialogs.FormatError(ex);
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
            }
        }, stack: true);

        if (res == DesktopDialogResult.Primary && createdName is not null)
        {
            createdPasswords[createdName] = createdPass ?? "";
            NoticeOutlet.Post(this, $"已创建用户 {createdName}");
            await LoadUsersAsync();
        }
    }

    private async void EditUser_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: SyncUserDisplayRow row }) return;
        var passwordBox = new PasswordBox { PlaceholderText = "留空则不修改密码" };
        var roleCombo = new ComboBox
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Style = (Style)Application.Current.Resources["MeowFilm.SettingsComboBox"]
        };
        roleCombo.Items.Add(new ComboBoxItem { Content = "普通用户", Tag = "user" });
        if (sync.Profile?.ProviderKind != "openlist")
            roleCombo.Items.Add(new ComboBoxItem { Content = "管理员", Tag = "admin" });
        roleCombo.SelectedIndex = row.Role == "admin" && roleCombo.Items.Count > 1 ? 1 : 0;

        AutomationProperties.SetName(passwordBox, "重置密码");
        AutomationProperties.SetName(roleCombo, "用户角色");

        var errorText = new TextBlock
        {
            Style = (Style)Application.Current.Resources["MeowFilm.ErrorText"],
            Visibility = Visibility.Collapsed,
            TextWrapping = TextWrapping.Wrap
        };
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = $"用户：{row.Username}" });
        panel.Children.Add(new TextBlock { Text = "新密码", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(passwordBox);
        if (sync.Profile?.ProviderKind != "openlist")
        {
            panel.Children.Add(new TextBlock { Text = "角色", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
            panel.Children.Add(roleCombo);
        }
        panel.Children.Add(errorText);

        var res = await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
        {
            Title = "编辑用户",
            Content = panel,
            PrimaryButtonText = "保存",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 400,
            OnPrimaryAsync = async () =>
            {
                string? nextPass = passwordBox.Password.Length > 0 ? passwordBox.Password : null;
                string? nextRole = sync.Profile?.ProviderKind == "openlist"
                    ? null
                    : (roleCombo.SelectedItem as ComboBoxItem)?.Tag as string;
                if (nextPass is not null && nextPass.Length < 6)
                {
                    errorText.Text = "新密码至少 6 位";
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
                if (nextPass is null && nextRole == row.Role)
                {
                    errorText.Text = "未做任何修改";
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
                try
                {
                    await sync.UpdateUserAsync(row.Username, nextPass, nextRole);
                    if (nextPass is not null) createdPasswords[row.Username] = nextPass;
                    return true;
                }
                catch (Exception ex)
                {
                    errorText.Text = SyncDialogs.FormatError(ex);
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
            }
        }, stack: true);

        if (res == DesktopDialogResult.Primary)
        {
            NoticeOutlet.Post(this, $"已更新用户 {row.Username}");
            await LoadUsersAsync();
        }
    }

    private async void DeleteUser_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: SyncUserDisplayRow row }) return;
        var res = await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
        {
            Title = "删除用户",
            Message = $"确定删除用户「{row.Username}」及其同步数据吗？",
            PrimaryButtonText = "删除",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close,
            OnPrimaryAsync = async () =>
            {
                try
                {
                    await sync.DeleteUserAsync(row.Username);
                    createdPasswords.Remove(row.Username);
                    return true;
                }
                catch (Exception ex)
                {
                    NoticeOutlet.Post(this, SyncDialogs.FormatError(ex), level: "error");
                    return false;
                }
            }
        }, stack: true);

        if (res == DesktopDialogResult.Primary)
        {
            NoticeOutlet.Post(this, $"已删除用户 {row.Username}");
            await LoadUsersAsync();
        }
    }

    private async void CopyConnect_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: SyncUserDisplayRow row }) return;
        createdPasswords.TryGetValue(row.Username, out var password);
        await SyncDialogs.ShowExportConnectPackageAsync(this, sync, row.Username, password ?? row.InitialPassword, stack: true);
    }

    DesktopDebugDialogDescription IDesktopDebugModal.DescribeDebugDialog() =>
        new("sync-users-dialog", "sync-users-dialog", "用户管理", "", this,
            [new DesktopDebugButton("新建用户", "add", !busy), new DesktopDebugButton("刷新", "refresh", !busy), new DesktopDebugButton("关闭", "close", true)]);

    Task<object> IDesktopDebugModal.HandleDebugActionAsync(string action)
    {
        if (action is "close" or "cancel" or "dismiss")
        {
            DesktopModalHost.Find(this)?.Close(this);
            return Task.FromResult<object>(new { dialog = "sync-users-dialog", action = "close" });
        }
        if (action == "refresh")
        {
            _ = LoadUsersAsync();
            return Task.FromResult<object>(new { dialog = "sync-users-dialog", action = "refresh" });
        }
        return Task.FromResult<object>(new { dialog = "sync-users-dialog", action });
    }
}
