using System.IO;
using MeowFilm.Core.Debug;
using System.Globalization;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace MeowFilm.Desktop;

public partial class GeneralSettingsView : UserControl
{
    private readonly IDesktopAppearance appearance;
    private readonly IDesktopClosePreferences? closePreferences;
    private readonly IDesktopDataManagement? dataManagement;
    private readonly IDesktopCachePreferences? cachePreferences;
    private readonly IDesktopSyncService? syncService;
    private readonly Action? resetUserData;
    private ComboBoxItem? customImageCacheLimitItem;
    private ComboBoxItem? customFilmVideoCacheLimitItem;
    private ComboBoxItem? customFilmVideoMemoryBufferItem;
    private bool restoringImageCacheLimit, restoringFilmVideoCacheLimit, restoringFilmVideoMemoryBuffer, restoringCloseBehavior;
    private string currentArea = "appearance";
    internal string CurrentArea => currentArea;
    internal IDesktopDataManagement? DataManagement => dataManagement;
    internal IDesktopSyncService? SyncService => syncService;
    public GeneralSettingsView(IDesktopAppearance appearance, IEnumerable<IDesktopGeneralSettingsSource> sources,
        IDesktopClosePreferences? closePreferences = null, IDesktopMediaControlSettings? mediaControls = null,
        Action? resetUserData = null, IDesktopDataManagement? dataManagement = null,
        IDesktopCachePreferences? cachePreferences = null, IDesktopSyncService? syncService = null)
    {
        this.appearance = appearance;
        this.closePreferences = closePreferences;
        this.dataManagement = dataManagement;
        this.cachePreferences = cachePreferences;
        this.syncService = syncService;
        this.resetUserData = resetUserData;
        InitializeComponent();
        RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (owner, _) =>
        {
            if (!DesktopPresentation.GetIsVisible(owner) && ShortcutsPage.Content is MediaControlSettingsView mediaView)
                mediaView.NotifyHidden();
        });
        DataArea.Visibility = dataManagement is not null || resetUserData is not null
            ? Visibility.Visible : Visibility.Collapsed;
        DataTransferSection.Visibility = dataManagement is not null ? Visibility.Visible : Visibility.Collapsed;
        UserDataSection.Visibility = resetUserData is not null ? Visibility.Visible : Visibility.Collapsed;
        ImageCacheSection.Visibility = cachePreferences is not null ? Visibility.Visible : Visibility.Collapsed;
        FilmVideoCacheSection.Visibility = cachePreferences is not null ? Visibility.Visible : Visibility.Collapsed;
        ThemeSelection.Presets = [new(AppearanceColors.DefaultColor, "浅蓝", AppearanceColors.DefaultColor)];
        WindowBehaviorPage.DataContext = closePreferences;
        Unloaded += (_, _) =>
        {
            if (!IsLoaded && ShortcutsPage.Content is MediaControlSettingsView mediaView)
                mediaView.NotifyHidden();
        };
        if (closePreferences is not null)
        {
            Unloaded += (_, _) =>
            {
                if (IsLoaded) return;
                closePreferences.PropertyChanged -= ClosePreferenceChanged;
            };
            Loaded += (_, _) =>
            {
                closePreferences.PropertyChanged -= ClosePreferenceChanged;
                closePreferences.PropertyChanged += ClosePreferenceChanged;
                RestoreCloseBehavior();
            };
            WindowArea.Visibility = Visibility.Visible;
        }
        if (cachePreferences is not null)
        {
            Unloaded += (_, _) =>
            {
                if (IsLoaded) return;
                cachePreferences.PropertyChanged -= CachePreferenceChanged;
            };
            Loaded += (_, _) =>
            {
                cachePreferences.PropertyChanged -= CachePreferenceChanged;
                cachePreferences.PropertyChanged += CachePreferenceChanged;
                RestoreImageCacheLimit();
                RestoreFilmVideoCacheLimit();
                RestoreFilmVideoMemoryBuffer();
            };
        }
        DataContext = appearance;
        if (mediaControls is not null)
        {
            ShortcutsPage.Content = new MediaControlSettingsView(mediaControls);
            ShortcutsArea.Visibility = Visibility.Visible;
        }
        else ShortcutsArea.Visibility = Visibility.Collapsed;
        if (syncService is not null)
        {
            SyncPage.Content = new SyncSettingsView(syncService);
            SyncArea.Visibility = Visibility.Visible;
        }
        else SyncArea.Visibility = Visibility.Collapsed;
        foreach (var source in sources)
        {
            if (source.AppearanceSettingsView is { } appearanceView) AppearanceContributions.Children.Add(appearanceView);
            if (source.CacheSettingsView is { } cacheView) CacheContributions.Children.Add(cacheView);
        }
    }
    private void ClosePreferenceChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (closePreferences is null) return;
        if (args.PropertyName is null or "" or nameof(IDesktopClosePreferences.Behavior))
            RestoreCloseBehavior();
    }
    private void CachePreferenceChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (cachePreferences is null) return;
        if (args.PropertyName is null or "" or nameof(IDesktopCachePreferences.ImageCacheLimitMb))
            RestoreImageCacheLimit();
        if (args.PropertyName is null or "" or nameof(IDesktopCachePreferences.FilmVideoCacheLimitMb))
        {
            RestoreFilmVideoCacheLimit();
            FilmVideoMemoryBufferPanel.Visibility = cachePreferences.FilmVideoCacheLimitMb == 0 ? Visibility.Visible : Visibility.Collapsed;
            RestoreFilmVideoMemoryBuffer();
        }
        if (args.PropertyName is null or "" or nameof(IDesktopCachePreferences.FilmVideoMemoryBufferMb))
            RestoreFilmVideoMemoryBuffer();
    }
    private void RestoreCloseBehavior()
    {
        if (closePreferences is null || restoringCloseBehavior) return;
        restoringCloseBehavior = true;
        try { CloseBehaviorSelection.SelectedItem = CloseBehaviorSelection.Items.OfType<ComboBoxItem>().Single(item => Equals(item.Tag, closePreferences.Behavior.ToString())); }
        finally { restoringCloseBehavior = false; }
    }
    private void RestoreImageCacheLimit()
    {
        if (cachePreferences is null) return;
        restoringImageCacheLimit = true;
        try
        {
            int limit = cachePreferences.ImageCacheLimitMb;
            if (customImageCacheLimitItem is not null)
            {
                ImageCacheLimitSelection.Items.Remove(customImageCacheLimitItem);
                customImageCacheLimitItem = null;
            }
            string tag = limit.ToString(CultureInfo.InvariantCulture);
            var match = ImageCacheLimitSelection.Items.OfType<ComboBoxItem>()
                .FirstOrDefault(item => Equals(item.Tag, tag));
            if (match is null)
            {
                string label = $"{limit} MB";
                customImageCacheLimitItem = new ComboBoxItem { Content = label, Tag = tag };
                AutomationProperties.SetName(customImageCacheLimitItem, label);
                ImageCacheLimitSelection.Items.Add(customImageCacheLimitItem);
                match = customImageCacheLimitItem;
            }
            ImageCacheLimitSelection.SelectedItem = match;
        }
        finally { restoringImageCacheLimit = false; }
    }
    private void RestoreFilmVideoCacheLimit()
    {
        if (cachePreferences is null) return;
        restoringFilmVideoCacheLimit = true;
        try
        {
            int limit = cachePreferences.FilmVideoCacheLimitMb;
            if (customFilmVideoCacheLimitItem is not null) { FilmVideoCacheLimitSelection.Items.Remove(customFilmVideoCacheLimitItem); customFilmVideoCacheLimitItem = null; }
            string tag = limit.ToString(CultureInfo.InvariantCulture);
            var match = FilmVideoCacheLimitSelection.Items.OfType<ComboBoxItem>().FirstOrDefault(item => Equals(item.Tag, tag));
            if (match is null)
            {
                string label = $"{limit} MB";
                customFilmVideoCacheLimitItem = new ComboBoxItem { Content = label, Tag = tag };
                AutomationProperties.SetName(customFilmVideoCacheLimitItem, label);
                FilmVideoCacheLimitSelection.Items.Add(customFilmVideoCacheLimitItem);
                match = customFilmVideoCacheLimitItem;
            }
            FilmVideoCacheLimitSelection.SelectedItem = match;
            FilmVideoMemoryBufferPanel.Visibility = limit == 0 ? Visibility.Visible : Visibility.Collapsed;
            RestoreFilmVideoMemoryBuffer();
        }
        finally { restoringFilmVideoCacheLimit = false; }
    }
    private void RestoreFilmVideoMemoryBuffer()
    {
        if (cachePreferences is null || restoringFilmVideoMemoryBuffer) return;
        restoringFilmVideoMemoryBuffer = true;
        try
        {
            int limit = cachePreferences.FilmVideoMemoryBufferMb;
            if (customFilmVideoMemoryBufferItem is not null) { FilmVideoMemoryBufferSelection.Items.Remove(customFilmVideoMemoryBufferItem); customFilmVideoMemoryBufferItem = null; }
            string tag = limit.ToString(CultureInfo.InvariantCulture);
            var match = FilmVideoMemoryBufferSelection.Items.OfType<ComboBoxItem>().FirstOrDefault(item => Equals(item.Tag, tag));
            if (match is null)
            {
                string label = limit >= 1024 && limit % 1024 == 0 ? $"{limit / 1024} GB" : $"{limit} MB";
                customFilmVideoMemoryBufferItem = new ComboBoxItem { Content = label, Tag = tag };
                AutomationProperties.SetName(customFilmVideoMemoryBufferItem, label);
                FilmVideoMemoryBufferSelection.Items.Add(customFilmVideoMemoryBufferItem);
                match = customFilmVideoMemoryBufferItem;
            }
            FilmVideoMemoryBufferSelection.SelectedItem = match;
        }
        finally { restoringFilmVideoMemoryBuffer = false; }
    }
    private void FilmVideoMemoryBuffer_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (restoringFilmVideoMemoryBuffer || cachePreferences is null ||
            FilmVideoMemoryBufferSelection.SelectedItem is not ComboBoxItem { Tag: string tag } ||
            !int.TryParse(tag, NumberStyles.Integer, CultureInfo.InvariantCulture, out int limitMb) || limitMb == cachePreferences.FilmVideoMemoryBufferMb) return;
        _ = RunPersistentAsync(async () => { try { await cachePreferences.SaveFilmVideoMemoryBufferAsync(limitMb); } finally { RestoreFilmVideoMemoryBuffer(); } }, cachePreferences, "内存缓冲设置保存失败");
    }

    private void Area_Checked(object sender, RoutedEventArgs e)
    {
        if (AppearancePage is null || sender is not RadioButton { Tag: string area }) return;
        if (currentArea == "shortcuts" && area != "shortcuts" &&
            ShortcutsPage.Content is MediaControlSettingsView mediaView)
            mediaView.NotifyHidden();
        currentArea = area;
        AppearancePage.Visibility = area == "appearance" ? Visibility.Visible : Visibility.Collapsed;
        CachePage.Visibility = area == "cache" ? Visibility.Visible : Visibility.Collapsed;
        DataManagementPage.Visibility = area == "data" ? Visibility.Visible : Visibility.Collapsed;
        WindowBehaviorPage.Visibility = area == "window" ? Visibility.Visible : Visibility.Collapsed;
        ShortcutsPage.Visibility = area == "shortcuts" ? Visibility.Visible : Visibility.Collapsed;
        SyncPage.Visibility = area == "sync" ? Visibility.Visible : Visibility.Collapsed;
        SettingsScroller.ChangeView(null, 0, null, true);
    }

    internal bool SelectArea(string area)
    {
        var normalized = area.Trim().ToLowerInvariant() switch
        {
            "media-controls" => "shortcuts",
            var other => other
        };
        var target = Areas.Children.OfType<RadioButton>()
            .FirstOrDefault(tab => tab.Visibility == Visibility.Visible &&
                string.Equals(tab.Tag as string, normalized, StringComparison.OrdinalIgnoreCase));
        if (target is null) return false;
        if (target.IsChecked != true) target.IsChecked = true;
        else Area_Checked(target, new RoutedEventArgs());
        return true;
    }

    internal string? SelectAreaByIndex(int index)
    {
        var visible = Areas.Children.OfType<RadioButton>().Where(tab => tab.Visibility == Visibility.Visible).ToArray();
        if (index < 0 || index >= visible.Length) return null;
        var target = visible[index];
        if (target.IsChecked != true) target.IsChecked = true;
        else Area_Checked(target, new RoutedEventArgs());
        return target.Tag as string ?? currentArea;
    }

    internal object[] DescribeDebugTabs() => DesktopDebugTabs.FromRadioButtons(Areas.Children.OfType<RadioButton>()
        .Where(tab => tab.Visibility == Visibility.Visible)).ToArray();

    internal object BuildDebugSnapshot()
    {
        return new
        {
            domain = "general",
            section = currentArea,
            tabs = DescribeDebugTabs(),
            appearance = new
            {
                themeColor = appearance.ThemeColor,
                canEdit = appearance.CanEdit,
                hasLoadError = appearance.HasLoadError
            },
            cache = cachePreferences is null ? null : new
            {
                imageCacheLimitMb = cachePreferences.ImageCacheLimitMb,
                filmVideoCacheLimitMb = cachePreferences.FilmVideoCacheLimitMb,
                filmVideoMemoryBufferMb = cachePreferences.FilmVideoMemoryBufferMb,
                filmVideoMemoryBufferVisible = cachePreferences.FilmVideoCacheLimitMb == 0,
                canEdit = cachePreferences.CanEdit,
                hasLoadError = cachePreferences.HasLoadError
            },
            windowBehavior = closePreferences is null ? null : new
            {
                behavior = closePreferences.Behavior.ToString(),
                canEdit = closePreferences.CanEdit,
                hasLoadError = closePreferences.HasLoadError
            },
            dataManagement = dataManagement is null ? null : new
            {
                isBusy = dataManagement.IsBusy
            },
            sync = syncService?.Profile is { } sp ? new
            {
                enabled = sp.Enabled,
                providerKind = sp.ProviderKind,
                mode = sp.Mode,
                serverRole = sp.ServerRole,
                credentialsHidden = sp.CredentialsHidden,
                musicSyncMode = sp.MusicSyncMode,
                novelFollowServer = sp.NovelFollowServer,
                migrationPaused = sp.MigrationPaused,
                pendingInitialConnection = sp.PendingInitialConnection
            } : null,
            canResetUserData = resetUserData is not null
        };
    }

    internal async Task<bool> TryDebugSetAsync(string key, JsonElement value)
    {
        switch (key.Trim().ToLowerInvariant())
        {
            case "themecolor" or "theme_color" or "theme":
                if (value.ValueKind != JsonValueKind.String || string.IsNullOrWhiteSpace(value.GetString()) ||
                    !AppearanceColors.TryParse(value.GetString()!, out var parsed))
                    return false;
                if (!appearance.CanEdit) await appearance.LoadAsync();
                await appearance.SaveAsync(value.GetString()!);
                ThemeSelection.RestoreSelection();
                return string.Equals(appearance.ThemeColor, AppearanceColors.Hex(parsed), StringComparison.OrdinalIgnoreCase);
            case "closebehavior" or "close_behavior":
                if (closePreferences is null || value.ValueKind != JsonValueKind.String ||
                    !Enum.TryParse<WindowCloseBehavior>(value.GetString(), ignoreCase: true, out var behavior))
                    return false;
                if (!closePreferences.CanEdit) await closePreferences.LoadAsync();
                await closePreferences.SaveAsync(behavior);
                RestoreCloseBehavior();
                return closePreferences.Behavior == behavior;
            case "imagecachelimitmb" or "image_cache_limit_mb":
                if (cachePreferences is null || value.ValueKind != JsonValueKind.Number ||
                    !value.TryGetInt32(out int limitMb) || limitMb is < 0 or > 1048576)
                    return false;
                if (!cachePreferences.CanEdit) await cachePreferences.LoadAsync();
                await cachePreferences.SaveImageCacheLimitAsync(limitMb);
                RestoreImageCacheLimit();
                return cachePreferences.ImageCacheLimitMb == limitMb;
            case "filmvideomemorybuffermb" or "film_video_memory_buffer_mb":
                if (cachePreferences is null || value.ValueKind != JsonValueKind.Number || !value.TryGetInt32(out int memoryLimitMb) || memoryLimitMb is < 32 or > 4096) return false;
                if (!cachePreferences.CanEdit) await cachePreferences.LoadAsync();
                await cachePreferences.SaveFilmVideoMemoryBufferAsync(memoryLimitMb);
                RestoreFilmVideoMemoryBuffer();
                return cachePreferences.FilmVideoMemoryBufferMb == memoryLimitMb;
            case "filmvideocachelimitmb" or "film_video_cache_limit_mb":
                if (cachePreferences is null || value.ValueKind != JsonValueKind.Number || !value.TryGetInt32(out int videoLimitMb) || videoLimitMb is < 0 or > 1048576) return false;
                if (!cachePreferences.CanEdit) await cachePreferences.LoadAsync();
                await cachePreferences.SaveFilmVideoCacheLimitAsync(videoLimitMb);
                RestoreFilmVideoCacheLimit();
                return cachePreferences.FilmVideoCacheLimitMb == videoLimitMb;
            default:
                return false;
        }
    }
    private void Area_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (sender is RadioButton current && NavigateArea(current, e.Key)) e.Handled = true;
    }
    internal bool NavigateArea(RadioButton current, VirtualKey key)
    {
        if (key is not (VirtualKey.Home or VirtualKey.End or VirtualKey.Left or VirtualKey.Right)) return false;
        var tabs = Areas.Children.OfType<RadioButton>().Where(tab => tab.Visibility == Visibility.Visible).ToArray();
        int index = Array.IndexOf(tabs, current);
        if (index < 0) return false;
        int next = key switch { VirtualKey.Home => 0, VirtualKey.End => tabs.Length - 1,
            VirtualKey.Left => (index + tabs.Length - 1) % tabs.Length, _ => (index + 1) % tabs.Length };
        tabs[next].IsChecked = true; tabs[next].Focus(FocusState.Programmatic);
        return true;
    }
    private void View_Loaded(object sender, RoutedEventArgs e)
    {
        SetDataTransferEnabled(dataManagement is null || !dataManagement.IsBusy);
        if (!appearance.CanEdit)
            _ = RunPersistentAsync(appearance.LoadAsync, appearance, "主题设置读取失败");
        if (closePreferences is not null && !closePreferences.CanEdit)
            _ = RunPersistentAsync(closePreferences.LoadAsync, closePreferences, "窗口行为读取失败");
        if (cachePreferences is not null && !cachePreferences.CanEdit)
            _ = RunPersistentAsync(cachePreferences.LoadAsync, cachePreferences, "图片缓存设置读取失败");
    }
    private void Reload_Click(object sender, RoutedEventArgs e) =>
        _ = RunPersistentAsync(appearance.LoadAsync, appearance, "主题设置读取失败");
    private void Theme_Committed(object? sender, ColorSelectionEventArgs e) =>
        _ = RunPersistentAsync(async () =>
        {
            try { await appearance.SaveAsync(e.Value); }
            finally { ThemeSelection.RestoreSelection(); }
        }, appearance, "主题设置保存失败");
    private void CloseReload_Click(object sender, RoutedEventArgs e)
    {
        if (closePreferences is not null)
            _ = RunPersistentAsync(closePreferences.LoadAsync, closePreferences, "窗口行为读取失败");
    }
    private void CacheReload_Click(object sender, RoutedEventArgs e)
    {
        if (cachePreferences is not null)
            _ = RunPersistentAsync(cachePreferences.LoadAsync, cachePreferences, "图片缓存设置读取失败");
    }
    private void ImageCacheLimit_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (restoringImageCacheLimit || cachePreferences is null ||
            ImageCacheLimitSelection.SelectedItem is not ComboBoxItem { Tag: string tag } ||
            !int.TryParse(tag, NumberStyles.Integer, CultureInfo.InvariantCulture, out int limitMb) ||
            limitMb == cachePreferences.ImageCacheLimitMb)
            return;
        _ = RunPersistentAsync(async () =>
        {
            try { await cachePreferences.SaveImageCacheLimitAsync(limitMb); }
            finally { RestoreImageCacheLimit(); }
        }, cachePreferences, "图片缓存设置保存失败");
    }
    private async void ClearImageCache_Click(object sender, RoutedEventArgs e)
    {
        if (cachePreferences is null) return;
        var windowRoot = XamlRoot?.Content as UIElement;
        var request = new DesktopDialogRequest
        {
            Title = "清空图片缓存",
            Message = "确定清空音乐、影视与小说的全部已缓存图片吗？",
            PrimaryButtonText = "清空",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close,
            OnPrimaryAsync = async () =>
            {
                await cachePreferences.ClearImageCacheAsync();
                return true;
            }
        };
        DesktopButton.SetIsBusy(ClearImageCacheButton, true);
        try
        {
            if (await DesktopModalHost.ShowDialogAsync(this, request) == DesktopDialogResult.Primary)
            {
                NoticeOutlet.Clear(windowRoot, cachePreferences);
                NoticeOutlet.Post(this, "已清空图片缓存");
            }
        }
        finally { DesktopButton.SetIsBusy(ClearImageCacheButton, false); }
    }
    private void FilmVideoCacheLimit_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (restoringFilmVideoCacheLimit || cachePreferences is null ||
            FilmVideoCacheLimitSelection.SelectedItem is not ComboBoxItem { Tag: string tag } ||
            !int.TryParse(tag, NumberStyles.Integer, CultureInfo.InvariantCulture, out int limitMb) || limitMb == cachePreferences.FilmVideoCacheLimitMb) return;
        _ = RunPersistentAsync(async () => { try { await cachePreferences.SaveFilmVideoCacheLimitAsync(limitMb); } finally { RestoreFilmVideoCacheLimit(); } }, cachePreferences, "视频缓存设置保存失败");
    }
    private async void ClearFilmVideoCache_Click(object sender, RoutedEventArgs e)
    {
        if (cachePreferences is null) return;
        var request = new DesktopDialogRequest { Title = "清空视频缓存", Message = "确定清空全部已缓存视频吗？", PrimaryButtonText = "清空", CloseButtonText = "取消", DefaultButton = DesktopDialogDefaultButton.Close,
            OnPrimaryAsync = async () => { await cachePreferences.ClearFilmVideoCacheAsync(); return true; } };
        DesktopButton.SetIsBusy(ClearFilmVideoCacheButton, true);
        try { if (await DesktopModalHost.ShowDialogAsync(this, request) == DesktopDialogResult.Primary) { NoticeOutlet.Clear(XamlRoot?.Content as UIElement, cachePreferences); NoticeOutlet.Post(this, "已清空视频缓存"); } }
        finally { DesktopButton.SetIsBusy(ClearFilmVideoCacheButton, false); }
    }
    private void SetDataTransferEnabled(bool enabled)
    {
        ImportSettingsButton.IsEnabled = enabled;
        ImportUrlSettingsButton.IsEnabled = enabled;
        ExportSettingsButton.IsEnabled = enabled;
        ClearUserDataButton.IsEnabled = enabled;
    }
    private void ImportSettings_Click(object sender, RoutedEventArgs e)
    {
        if (dataManagement is null || dataManagement.IsBusy) return;
        BeginDataTransfer(ImportSettingsButton);
        _ = RunDataTransferAsync(ImportSettingsButton,
            async () =>
            {
                var receipt = await dataManagement.ImportAsync(this);
                if (receipt is not null && IsLoaded)
                {
                    ThemeSelection.RestoreSelection();
                    if (closePreferences is not null) RestoreCloseBehavior();
                    if (cachePreferences is not null) RestoreImageCacheLimit();
                    if (cachePreferences is not null) RestoreFilmVideoCacheLimit();
                    NoticeOutlet.Post(this, receipt.SummaryText());
                }
            },
            "导入失败，请检查 JSON 文件格式后重试");
    }
    private async void ImportUrlSettings_Click(object sender, RoutedEventArgs e)
    {
        if (dataManagement is null || dataManagement.IsBusy) return;
        var input = new TextBox { PlaceholderText = "设置数据 URL", Width = 360, Style = (Style)Application.Current.Resources["MeowFilm.TextBox"] };
        var request = new DesktopDialogRequest { Title = "网络导入", Content = input, Width = 360, PrimaryButtonText = "导入", CloseButtonText = "取消", OnPrimaryAsync = async () =>
        {
            BeginDataTransfer(ImportUrlSettingsButton);
            bool imported = false;
            await RunDataTransferAsync(ImportUrlSettingsButton, async () =>
            {
                var receipt = await dataManagement.ImportFromUrlAsync(input.Text);
                imported = true;
                if (IsLoaded)
                {
                    ThemeSelection.RestoreSelection();
                    if (closePreferences is not null) RestoreCloseBehavior();
                    if (cachePreferences is not null) RestoreImageCacheLimit();
                    if (cachePreferences is not null) RestoreFilmVideoCacheLimit();
                    NoticeOutlet.Post(this, receipt.SummaryText());
                }
            }, "导入失败，请检查 URL 后重试");
            return imported;
        }};
        await DesktopModalHost.ShowDialogAsync(this, request);
    }
    private void ExportSettings_Click(object sender, RoutedEventArgs e)
    {
        OpenExportOptionsDialog();
    }
    internal bool OpenExportOptionsDialog()
    {
        if (dataManagement is null || dataManagement.IsBusy || !IsLoaded) return false;
        _ = ShowExportOptionsAndRunAsync();
        return true;
    }
    private async Task ShowExportOptionsAndRunAsync()
    {
        if (dataManagement is null || dataManagement.IsBusy || !IsLoaded) return;
        var options = await SyncDialogs.ShowExportOptionsAsync(this);
        if (options is null || !IsLoaded) return;
        BeginDataTransfer(ExportSettingsButton);
        _ = RunDataTransferAsync(ExportSettingsButton,
            async () =>
            {
                bool completed = await dataManagement.ExportAsync(this, options.Value);
                if (completed && IsLoaded) NoticeOutlet.Post(this, "已导出全部数据");
            },
            "导出失败，请检查目标路径权限后重试");
    }
    private void BeginDataTransfer(Button trigger)
    {
        SetDataTransferEnabled(false);
        trigger.IsEnabled = true;
        DesktopButton.SetIsBusy(trigger, true);
    }
    private async Task RunDataTransferAsync(Button trigger, Func<Task> action, string errorMessage)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch
        {
            if (IsLoaded) NoticeOutlet.Post(this, errorMessage, level: "error");
        }
        finally
        {
            DesktopButton.SetIsBusy(trigger, false);
            SetDataTransferEnabled(true);
        }
    }
    private void ClearUserData_Click(object sender, RoutedEventArgs e) => resetUserData?.Invoke();
    private void CloseBehavior_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (closePreferences is null || CloseBehaviorSelection.SelectedItem is not ComboBoxItem { Tag: string choice } || !Enum.TryParse<WindowCloseBehavior>(choice, out var behavior) ||
            behavior == closePreferences.Behavior) return;
        _ = RunPersistentAsync(async () =>
        {
            try { await closePreferences.SaveAsync(behavior); }
            finally { RestoreCloseBehavior(); }
        }, closePreferences, "窗口行为保存失败");
    }
    private async Task RunPersistentAsync(Func<Task> action, object identity, string failureMessage)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try
        {
            await action();
            NoticeOutlet.Clear(windowRoot, identity);
        }
        catch (OperationCanceledException) { }
        catch
        {
            if (IsLoaded && DesktopVisual.IsVisible(this))
                NoticeOutlet.Post(this, failureMessage, identity, level: "error");
            else
                NoticeOutlet.PostPersistent(windowRoot, failureMessage, identity);
        }
    }
}
