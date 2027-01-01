using System.IO;
using MeowFilm.Core.Runtime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace MeowFilm.Desktop;

/// <summary>Standardized DesktopModalHost dialogs for multi-backend sync and export filtering.</summary>
public static class SyncDialogs
{
    public static string FormatError(Exception error)
    {
        if (error is BridgeException bridge)
        {
            return bridge.Code switch
            {
                "INVALID_CREDENTIALS" or "AUTH_FAILED" => "用户名或密码错误",
                "UNAUTHORIZED" or "TOKEN_EXPIRED" => "登录已失效，请重新连接",
                "FORBIDDEN" => "当前账号无管理员权限",
                "NOT_INITIALIZED" => "远端尚未初始化同步服务",
                "ALREADY_INITIALIZED" => "远端已初始化",
                "USER_ALREADY_EXISTS" => "用户名已存在",
                "CANNOT_DELETE_SELF" => "不能删除当前管理员账号",
                "LAST_ADMIN" => "至少保留一名管理员",
                "CAS_MISMATCH" => "远端配置已被其他设备更新，请刷新后重试",
                "MIGRATION_PAUSED" or "MIGRATION_IN_PROGRESS" => "服务器正在迁移目录，同步已暂停",
                "ACCOUNT_IDENTITY_CHANGED" => "服务端账号身份已变更，请重新连接",
                "INVALID_REQUEST" => "参数格式无效，请检查输入",
                "UNSUPPORTED_OPERATION" => "当前后端不支持此操作",
                "TIMEOUT" => "连接超时，请检查服务地址与网络",
                "CLOSED" or "DISCONNECTED" => "运行器暂不可用，请重试",
                _ => "同步操作失败：" + bridge.Code
            };
        }
        return "同步操作失败，请重试";
    }

    /// <summary>First-connect existing data decision: returns "use_remote", "use_local", or null (cancelled).</summary>
    public static async Task<string?> ShowInitialResolutionAsync(FrameworkElement owner)
    {
        var result = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "远端已有同步数据",
            Message = "检测到远端已有同步数据，请选择保留方式",
            PrimaryButtonText = "使用远端数据（下载覆盖本机）",
            SecondaryButtonText = "使用本机数据（上传覆盖远端）",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 460,
            MaxWidth = 520,
            DismissOnOutside = false
        });
        return result switch
        {
            DesktopDialogResult.Primary => "use_remote",
            DesktopDialogResult.Secondary => "use_local",
            _ => null
        };
    }

    /// <summary>Cold server setup dialog. Returns (Confirmed, Username, Password).</summary>
    public static async Task<(bool Confirmed, string Username, string Password)> ShowColdServerSetupAsync(
        FrameworkElement owner,
        string providerKind,
        string mode,
        bool? canInitializeServer,
        string defaultUsername,
        string defaultPassword)
    {
        if (providerKind == "openlist" && canInitializeServer == false)
        {
            await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
            {
                Title = "无法创建多用户服务",
                Message = "当前 OpenList 账号不是管理员，无法初始化多用户同步服务。",
                CloseButtonText = "关闭",
                DefaultButton = DesktopDialogDefaultButton.Close
            });
            return (false, "", "");
        }

        string title = mode == "server" ? "初始化多用户同步服务" : "初始化同步服务";
        string prompt = mode == "server"
            ? "远端尚未初始化多用户同步服务，是否作为管理员创建？"
            : "远端尚未初始化同步服务，是否立即创建？";

        if (providerKind == "webdav" && mode == "server")
        {
            var userBox = new TextBox
            {
                Text = defaultUsername,
                PlaceholderText = "管理员用户名",
                Style = (Style)Application.Current.Resources["MeowFilm.TextBox"]
            };
            AutomationProperties.SetName(userBox, "管理员用户名");
            var passBox = new PasswordBox
            {
                Password = defaultPassword,
                PlaceholderText = "管理员密码（至少 6 位）"
            };
            AutomationProperties.SetName(passBox, "管理员密码");
            var errorText = new TextBlock
            {
                Style = (Style)Application.Current.Resources["MeowFilm.ErrorText"],
                Visibility = Visibility.Collapsed,
                TextWrapping = TextWrapping.Wrap
            };
            var panel = new StackPanel { Spacing = 10 };
            panel.Children.Add(new TextBlock { Text = prompt, TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new TextBlock { Text = "服务器管理员用户名", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
            panel.Children.Add(userBox);
            panel.Children.Add(new TextBlock { Text = "服务器管理员密码", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
            panel.Children.Add(passBox);
            panel.Children.Add(errorText);

            string? chosenUser = null, chosenPass = null;
            var result = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
            {
                Title = title,
                Content = panel,
                PrimaryButtonText = "创建",
                CloseButtonText = "取消",
                DefaultButton = DesktopDialogDefaultButton.Primary,
                Width = 420,
                OnPrimaryAsync = () =>
                {
                    string u = userBox.Text.Trim();
                    string p = passBox.Password;
                    if (u.Length < 2 || p.Length < 6)
                    {
                        errorText.Text = "请输入 2 位以上用户名与 6 位以上密码";
                        errorText.Visibility = Visibility.Visible;
                        return Task.FromResult(false);
                    }
                    chosenUser = u;
                    chosenPass = p;
                    return Task.FromResult(true);
                }
            });
            return result == DesktopDialogResult.Primary && chosenUser is not null
                ? (true, chosenUser, chosenPass ?? "")
                : (false, "", "");
        }

        var confirm = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = title,
            Message = prompt,
            PrimaryButtonText = "创建",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary
        });
        return confirm == DesktopDialogResult.Primary
            ? (true, defaultUsername, defaultPassword)
            : (false, "", "");
    }

    /// <summary>Quick import dialog (paste text or pick .json/.mfsync file).</summary>
    public static async Task<SyncPackageImportResult?> ShowQuickImportAsync(FrameworkElement owner, IDesktopSyncService sync)
    {
        var textBox = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            Height = 140,
            PlaceholderText = "粘贴连接信息 JSON 或加密字符串",
            Style = (Style)Application.Current.Resources["MeowFilm.TextBox"]
        };
        AutomationProperties.SetName(textBox, "连接信息内容");

        var errorText = new TextBlock
        {
            Style = (Style)Application.Current.Resources["MeowFilm.ErrorText"],
            Visibility = Visibility.Collapsed,
            TextWrapping = TextWrapping.Wrap
        };

        var fileButton = new Button
        {
            Content = "选择文件",
            HorizontalAlignment = HorizontalAlignment.Left,
            Style = (Style)Application.Current.Resources["MeowFilm.Button"]
        };
        AutomationProperties.SetName(fileButton, "选择连接信息文件");
        fileButton.Click += async (_, _) =>
        {
            try
            {
                var path = await DesktopFilePicker.OpenAsync(owner, "导入", ".json", ".mfsync");
                if (string.IsNullOrWhiteSpace(path)) return;
                textBox.Text = await File.ReadAllTextAsync(path);
                errorText.Visibility = Visibility.Collapsed;
            }
            catch
            {
                errorText.Text = "读取文件失败";
                errorText.Visibility = Visibility.Visible;
            }
        };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(fileButton);
        panel.Children.Add(textBox);
        panel.Children.Add(errorText);

        SyncPackageImportResult? imported = null;
        var result = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "快速导入连接信息",
            Content = panel,
            PrimaryButtonText = "导入",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 460,
            MaxWidth = 520,
            OnPrimaryAsync = async () =>
            {
                string raw = textBox.Text.Trim();
                if (raw.Length == 0)
                {
                    errorText.Text = "请粘贴连接信息或选择文件";
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
                try
                {
                    imported = await sync.ImportPackageAsync(raw, applyDraft: true);
                    return true;
                }
                catch (Exception ex)
                {
                    errorText.Text = FormatError(ex);
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
            }
        });
        return result == DesktopDialogResult.Primary ? imported : null;
    }

    /// <summary>Change own password dialog (keeps current JWT/token valid).</summary>
    public static async Task<bool> ShowChangePasswordAsync(FrameworkElement owner, IDesktopSyncService sync)
    {
        var oldBox = new PasswordBox { PlaceholderText = "当前密码" };
        var newBox = new PasswordBox { PlaceholderText = "新密码（至少 6 位）" };
        var confirmBox = new PasswordBox { PlaceholderText = "确认新密码" };
        AutomationProperties.SetName(oldBox, "当前密码");
        AutomationProperties.SetName(newBox, "新密码");
        AutomationProperties.SetName(confirmBox, "确认新密码");
        var errorText = new TextBlock
        {
            Style = (Style)Application.Current.Resources["MeowFilm.ErrorText"],
            Visibility = Visibility.Collapsed,
            TextWrapping = TextWrapping.Wrap
        };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = "当前密码", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(oldBox);
        panel.Children.Add(new TextBlock { Text = "新密码", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(newBox);
        panel.Children.Add(new TextBlock { Text = "确认新密码", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(confirmBox);
        panel.Children.Add(errorText);

        var result = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "修改密码",
            Content = panel,
            PrimaryButtonText = "保存",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 400,
            OnPrimaryAsync = async () =>
            {
                if (oldBox.Password.Length == 0 || newBox.Password.Length < 6)
                {
                    errorText.Text = "请输入当前密码与 6 位以上新密码";
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
                if (newBox.Password != confirmBox.Password)
                {
                    errorText.Text = "两次输入的新密码不一致";
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
                try
                {
                    await sync.ChangePasswordAsync(oldBox.Password, newBox.Password);
                    return true;
                }
                catch (Exception ex)
                {
                    errorText.Text = FormatError(ex);
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
            }
        });
        return result == DesktopDialogResult.Primary;
    }

    /// <summary>Admin server subdirectory migration with explicit double confirmation (keeps old directory).</summary>
    public static async Task<SyncSubdirMigrateResult?> ShowMigrateSubdirAsync(
        FrameworkElement owner,
        IDesktopSyncService sync,
        string currentBasePath)
    {
        var pathBox = new TextBox
        {
            Text = currentBasePath,
            PlaceholderText = "例如 /sync",
            Style = (Style)Application.Current.Resources["MeowFilm.TextBox"]
        };
        AutomationProperties.SetName(pathBox, "新的服务器子目录");
        var errorText = new TextBlock
        {
            Style = (Style)Application.Current.Resources["MeowFilm.ErrorText"],
            Visibility = Visibility.Collapsed,
            TextWrapping = TextWrapping.Wrap
        };
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = "目标同步子目录", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(pathBox);
        panel.Children.Add(errorText);

        string? nextPath = null;
        var step1 = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "修改服务器子目录",
            Content = panel,
            PrimaryButtonText = "下一步",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 420,
            OnPrimaryAsync = () =>
            {
                string trimmed = pathBox.Text.Trim();
                if (trimmed == currentBasePath.Trim())
                {
                    errorText.Text = "请输入不同的目标子目录";
                    errorText.Visibility = Visibility.Visible;
                    return Task.FromResult(false);
                }
                nextPath = trimmed;
                return Task.FromResult(true);
            }
        });
        if (step1 != DesktopDialogResult.Primary || nextPath is null) return null;

        SyncSubdirMigrateResult? migrated = null;
        var step2 = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "确认迁移服务器子目录",
            Message = $"将把全部同步数据复制到新子目录「{(nextPath.Length == 0 ? "/" : nextPath)}」并统一切换用户目录。旧目录不会被删除，迁移期间所有其他设备将暂停同步等待完成。",
            PrimaryButtonText = "开始迁移",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close,
            Width = 460,
            DismissOnOutside = false,
            OnPrimaryAsync = async () =>
            {
                try
                {
                    migrated = await sync.MigrateSubdirAsync(nextPath);
                    return true;
                }
                catch (Exception ex)
                {
                    NoticeOutlet.Post(owner, FormatError(ex), level: "error");
                    return false;
                }
            }
        });
        return step2 == DesktopDialogResult.Primary ? migrated : null;
    }

    /// <summary>Admin "Copy Connection Info" preset modal with Copy and Export-to-File actions.</summary>
    public static async Task ShowExportConnectPackageAsync(
        FrameworkElement owner,
        IDesktopSyncService sync,
        string username,
        string? prefilledPassword = null,
        bool stack = true)
    {
        var musicModeCombo = new ComboBox
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Style = (Style)Application.Current.Resources["MeowFilm.SettingsComboBox"]
        };
        musicModeCombo.Items.Add(new ComboBoxItem { Content = "服务器模式", Tag = "server" });
        musicModeCombo.Items.Add(new ComboBoxItem { Content = "共享模式", Tag = "shared" });
        musicModeCombo.SelectedIndex = 0;
        AutomationProperties.SetName(musicModeCombo, "预设音乐模式");

        var novelFollowSwitch = new CheckBox
        {
            IsChecked = true,
            Style = (Style)Application.Current.Resources["MeowFilm.Switch"]
        };
        AutomationProperties.SetName(novelFollowSwitch, "书源跟随服务器");

        var passwordBox = new PasswordBox
        {
            Password = prefilledPassword ?? "",
            PlaceholderText = "可选（留空则由用户导入后补填）"
        };
        AutomationProperties.SetName(passwordBox, "连接包用户密码");

        var errorText = new TextBlock
        {
            Style = (Style)Application.Current.Resources["MeowFilm.ErrorText"],
            Visibility = Visibility.Collapsed,
            TextWrapping = TextWrapping.Wrap
        };

        var novelRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        novelRow.Children.Add(new TextBlock { Text = "书源跟随服务器", VerticalAlignment = VerticalAlignment.Center });
        novelRow.Children.Add(novelFollowSwitch);

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = $"用户：{username}" });
        panel.Children.Add(new TextBlock { Text = "预设音乐模式", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(musicModeCombo);
        panel.Children.Add(novelRow);
        panel.Children.Add(new TextBlock { Text = "用户密码", Style = (Style)Application.Current.Resources["MeowFilm.FormFieldLabel"] });
        panel.Children.Add(passwordBox);
        panel.Children.Add(errorText);

        SyncPackagePresets ReadPresets()
        {
            string mode = (musicModeCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "server";
            return new SyncPackagePresets(mode, novelFollowSwitch.IsChecked == true);
        }

        var result = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "复制连接信息",
            Content = panel,
            PrimaryButtonText = "复制",
            SecondaryButtonText = "导出为文件",
            CloseButtonText = "关闭",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 420,
            OnPrimaryAsync = async () =>
            {
                try
                {
                    var pkg = await sync.ExportPackageAsync(username, passwordBox.Password, ReadPresets());
                    var dataPackage = new DataPackage();
                    dataPackage.SetText(pkg.Text);
                    Clipboard.SetContent(dataPackage);
                    Clipboard.Flush();
                    NoticeOutlet.Post(owner, "已复制连接信息");
                    return true;
                }
                catch (Exception ex)
                {
                    errorText.Text = FormatError(ex);
                    errorText.Visibility = Visibility.Visible;
                    return false;
                }
            }
        }, stack: stack);

        if (result == DesktopDialogResult.Secondary)
        {
            try
            {
                var pkg = await sync.ExportPackageAsync(username, passwordBox.Password, ReadPresets());
                string rawExt = string.IsNullOrWhiteSpace(pkg.Extension) ? (pkg.Encrypted ? "mfsync" : "json") : pkg.Extension.TrimStart('.');
                string ext = "." + rawExt;
                string suggested = $"meowfilm-sync-{username}";
                var path = await DesktopFilePicker.SaveAsync(owner, "导出", suggested, ext);
                if (!string.IsNullOrWhiteSpace(path))
                {
                    await DesktopFilePicker.WriteAllTextAtomicAsync(path, pkg.Text);
                    NoticeOutlet.Post(owner, "已导出连接信息文件");
                }
            }
            catch (Exception ex)
            {
                NoticeOutlet.Post(owner, FormatError(ex), level: "error");
            }
        }
    }

    /// <summary>Cross-device music playback handoff prompt (5 allowed pages only).</summary>
    public static async Task<bool> ShowMusicHandoffAsync(FrameworkElement owner, MusicHandoffPromptInfo prompt)
    {
        var result = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "跨端音乐播放",
            Message = $"检测到 {prompt.PeerDisplayName} 端正在播放《{prompt.TrackTitle}》，是否切换到本机继续播放？",
            PrimaryButtonText = "切换播放",
            CloseButtonText = "暂不",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            Width = 420
        });
        return result == DesktopDialogResult.Primary;
    }

    /// <summary>Export all data confirmation options.</summary>
    public static async Task<SettingsExportOptions?> ShowExportOptionsAsync(FrameworkElement owner)
    {
        var personal = new CheckBox { Content = "个人数据", IsChecked = true, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        AutomationProperties.SetName(personal, "个人数据");
        var subtitle = new TextBlock
        {
            Text = "播放列表、播放历史、歌单、收藏、书架、阅读进度与云同步设置",
            Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Gray),
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(28, -4, 0, 8)
        };
        var accounts = new CheckBox { Content = "音乐平台账号", IsChecked = false, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        AutomationProperties.SetName(accounts, "音乐平台账号");
        var panel = new StackPanel { Spacing = 4 };
        panel.Children.Add(personal);
        panel.Children.Add(subtitle);
        panel.Children.Add(accounts);
        var result = await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = "导出全部数据", Content = panel,
            PrimaryButtonText = "导出", CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary, Width = 420,
            DismissOnOutside = false
        });
        return result == DesktopDialogResult.Primary
            ? new SettingsExportOptions(personal.IsChecked == true, accounts.IsChecked == true)
            : null;
    }
}
