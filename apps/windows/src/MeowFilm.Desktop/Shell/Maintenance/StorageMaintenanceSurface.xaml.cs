using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Threading;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Core.Debug;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Desktop;

public sealed class MaintenancePreviewRow : INotifyPropertyChanged
{
    private bool isExpanded;

    public event PropertyChangedEventHandler? PropertyChanged;

    public string Id { get; }
    public bool IsCategory { get; }
    public string Category { get; }
    public string Title { get; }
    public string CountText { get; }
    public string Detail { get; }
    public int Count { get; }
    public StorageRepairUnrecognizedItem? Item { get; }
    public Visibility CategoryVisibility => IsCategory ? Visibility.Visible : Visibility.Collapsed;
    public Visibility ItemVisibility => IsCategory ? Visibility.Collapsed : Visibility.Visible;
    public string ChevronGlyph => isExpanded ? "\uE70D" : "\uE76C";

    public bool IsExpanded
    {
        get => isExpanded;
        set
        {
            if (isExpanded == value) return;
            isExpanded = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(IsExpanded)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ChevronGlyph)));
        }
    }

    private MaintenancePreviewRow(
        string id,
        bool isCategory,
        string category,
        string title,
        string countText,
        string detail,
        int count,
        StorageRepairUnrecognizedItem? item)
    {
        Id = id;
        IsCategory = isCategory;
        Category = category;
        Title = title;
        CountText = countText;
        Detail = detail;
        Count = count;
        Item = item;
    }

    public static MaintenancePreviewRow FromCategory(StorageRepairCategorySummary summary) =>
        new(
            id: "category." + summary.Category,
            isCategory: true,
            category: summary.Category,
            title: summary.Title,
            countText: $"{summary.Count} 项",
            detail: "",
            count: summary.Count,
            item: null);

    public static MaintenancePreviewRow FromItem(StorageRepairUnrecognizedItem item) =>
        new(
            id: "item." + item.Id,
            isCategory: false,
            category: item.Category,
            title: item.Target,
            countText: "",
            detail: StorageRepairDisplay.FormatItemDetail(item),
            count: 0,
            item: item);
}

public sealed partial class StorageMaintenanceSurface : UserControl
{
    public const string HeaderTitle = "检测到数据库损坏";
    public const string HeaderSubtitle = "是否进行修复";

    public StorageStartupDiagnosis Diagnosis { get; private set; }
    public StorageRepairPreview? Preview { get; private set; }
    public string Stage { get; private set; } = "idle";
    public string? LastError { get; private set; }
    public ObservableCollection<MaintenancePreviewRow> PreviewRows { get; } = [];

    private readonly HashSet<string> expandedCategories = new(StringComparer.Ordinal);
    private int loaded;
    private TaskCompletionSource changed = NewChanged();
    private ContentDialog? activeDialog;
    private string? activeDialogKind;
    private string? activeDialogMessage;
    private object storageFault = new { dataError = (string?)null, cacheError = (string?)null };
    private int isBusy, hasDialog;

    internal object StorageFault => Volatile.Read(ref storageFault);
    internal event Action<bool>? LoadedStateChanged;
    public bool IsSurfaceLoaded => Volatile.Read(ref loaded) != 0;
    public bool StageIsBusy => Volatile.Read(ref isBusy) != 0;
    public bool HasActiveDialog => Volatile.Read(ref hasDialog) != 0;

    public string? BusyTitle => Stage switch
    {
        "previewing" => "正在扫描数据",
        "applying" => "正在修复数据",
        "resetting" => "正在清空数据",
        _ => null
    };

    public IReadOnlyList<string> ExpandedCategories =>
        StorageRepairDisplay.CategoryOrder.Where(expandedCategories.Contains).ToArray();

    public bool IsCategoryExpanded(string category) => expandedCategories.Contains(category);

    public object? ActiveDialog => activeDialog is null
        ? null
        : activeDialogKind switch
        {
            "reset" => new
            {
                open = true,
                id = "maintenance-reset-all",
                kind = "confirmation",
                title = "清空全部数据？",
                buttons = new object[]
                {
                    new { label = "取消", action = "cancel", enabled = true },
                    new { label = "清空全部数据", action = "confirm", enabled = true, automationName = "RESET_ALL_USER_DATA" }
                }
            },
            "error" => new
            {
                open = true,
                id = "maintenance-error",
                kind = "alert",
                title = "维护失败",
                message = activeDialogMessage,
                buttons = new object[]
                {
                    new { label = "确定", action = "close", enabled = true }
                }
            },
            _ => null
        };

    public event Func<Task<bool>>? PreviewRequested;
    public event Func<Task>? ConfirmRequested;
    public event Action? CancelRequested;
    public event Func<Task>? RetryRequested;
    public event Func<Task>? ResetRequested;
    public event Action? QuitRequested;

    public Task<bool> RequestPreviewAsync() => PreviewRequested?.Invoke() ?? Task.FromResult(false);
    public Task RequestConfirmAsync() => ConfirmRequested?.Invoke() ?? Task.CompletedTask;

    public void RequestCancel()
    {
        if (Preview is not null) CancelRequested?.Invoke();
        ClearPreviewToIdle();
    }

    public Task RequestRetryAsync() => RetryRequested?.Invoke() ?? Task.CompletedTask;
    public Task RequestResetAsync() => ResetRequested?.Invoke() ?? Task.CompletedTask;
    public void RequestQuit() => QuitRequested?.Invoke();

    public StorageMaintenanceSurface(StorageStartupDiagnosis diagnosis)
    {
        Diagnosis = diagnosis;
        InitializeComponent();
        Loaded += (_, _) => { Volatile.Write(ref loaded, 1); LoadedStateChanged?.Invoke(true); SignalChanged(); };
        Unloaded += (_, _) => { Volatile.Write(ref loaded, 0); LoadedStateChanged?.Invoke(false); SignalChanged(); };
        Refresh();
    }

    public void UpdateDiagnosis(StorageStartupDiagnosis diagnosis)
    {
        Diagnosis = diagnosis;
        ClearPreviewToIdle();
    }

    public void SetPreview(StorageRepairPreview preview)
    {
        Preview = preview;
        expandedCategories.Clear();
        PreviewRows.Clear();
        foreach (var summary in preview.Categories)
            PreviewRows.Add(MaintenancePreviewRow.FromCategory(summary));
        Stage = "preview_ready";
        LastError = null;
        Refresh();
        SignalChanged();
    }

    public void ClearPreviewToIdle()
    {
        Preview = null;
        expandedCategories.Clear();
        PreviewRows.Clear();
        Stage = "idle";
        LastError = null;
        Refresh();
        SignalChanged();
    }

    public void SetBusy(string stage)
    {
        Stage = stage;
        LastError = null;
        Refresh();
        SignalChanged();
    }

    public void SetError(Exception error, bool clearPreview = false)
    {
        if (clearPreview)
        {
            Preview = null;
            expandedCategories.Clear();
            PreviewRows.Clear();
        }
        Stage = "error";
        LastError = error.Message;
        Refresh();
        SignalChanged();
    }

    public (bool Expanded, int ItemCount) ToggleCategory(string category, bool? expanded = null)
    {
        if (Stage != "preview_ready" || Preview is null)
            throw DebugApiException.InvalidState("Repair preview is not active.");
        if (!StorageRepairDisplay.IsValidCategory(category))
            throw DebugApiException.InvalidArgument($"Unsupported category '{category}'.");

        var summary = Preview.Categories.FirstOrDefault(group => string.Equals(group.Category, category, StringComparison.Ordinal));
        if (summary is null)
            throw DebugApiException.NotFound($"Category '{category}' is not present in the current repair preview.");

        int categoryIndex = -1;
        for (int i = 0; i < PreviewRows.Count; i++)
        {
            if (PreviewRows[i].IsCategory && string.Equals(PreviewRows[i].Category, category, StringComparison.Ordinal))
            {
                categoryIndex = i;
                break;
            }
        }
        if (categoryIndex < 0)
            throw DebugApiException.InvalidState($"Category row '{category}' is missing.");

        bool currentlyExpanded = expandedCategories.Contains(category);
        bool targetExpanded = expanded ?? !currentlyExpanded;
        if (targetExpanded != currentlyExpanded)
        {
            if (targetExpanded)
            {
                expandedCategories.Add(category);
                PreviewRows[categoryIndex].IsExpanded = true;
                int insertAt = categoryIndex + 1;
                foreach (var item in summary.Items)
                    PreviewRows.Insert(insertAt++, MaintenancePreviewRow.FromItem(item));
            }
            else
            {
                expandedCategories.Remove(category);
                PreviewRows[categoryIndex].IsExpanded = false;
                int removeAt = categoryIndex + 1;
                while (removeAt < PreviewRows.Count && !PreviewRows[removeAt].IsCategory)
                    PreviewRows.RemoveAt(removeAt);
            }
            SignalChanged();
        }

        return (targetExpanded, summary.Count);
    }

    public object? BuildPreviewDebugSnapshot()
    {
        if (Preview is not { } preview) return null;
        return new
        {
            repairId = preview.RepairId,
            dataAction = preview.DataAction,
            cacheAction = preview.CacheAction,
            archiveHint = preview.ArchiveHint,
            unrecognizedCount = preview.UnrecognizedCount,
            categories = preview.Categories.Select(group => new
            {
                category = group.Category,
                title = group.Title,
                count = group.Count,
                expanded = IsCategoryExpanded(group.Category),
                items = group.Items.Select(item => new
                {
                    id = item.Id,
                    kind = item.Kind,
                    scope = item.Scope,
                    target = item.Target,
                    affectedCount = item.AffectedCount
                }).ToArray()
            }).ToArray()
        };
    }

    internal async Task ShowResetDialogAsync()
    {
        if (StageIsBusy || HasActiveDialog || XamlRoot is null) return;
        bool confirmed = false;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "清空全部数据？",
            Content = "清空全部数据",
            PrimaryButtonText = "清空全部数据",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        activeDialog = dialog;
        activeDialogKind = "reset";
        activeDialogMessage = null;
        Volatile.Write(ref hasDialog, 1);
        SignalChanged();
        try
        {
            confirmed = await dialog.ShowAsync() == ContentDialogResult.Primary;
        }
        finally
        {
            activeDialog = null;
            activeDialogKind = null;
            activeDialogMessage = null;
            Volatile.Write(ref hasDialog, 0);
            SignalChanged();
        }
        if (confirmed)
        {
            try { await RequestResetAsync(); }
            catch (Exception error) { await ShowErrorDialogAsync(error.Message); }
        }
    }

    internal async Task ShowErrorDialogAsync(string message)
    {
        if (XamlRoot is null || HasActiveDialog) return;
        string text = string.IsNullOrWhiteSpace(message) ? "操作失败" : message;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "维护失败",
            Content = text,
            CloseButtonText = "确定",
            DefaultButton = ContentDialogButton.Close
        };
        activeDialog = dialog;
        activeDialogKind = "error";
        activeDialogMessage = text;
        Volatile.Write(ref hasDialog, 1);
        SignalChanged();
        try
        {
            await dialog.ShowAsync();
        }
        finally
        {
            activeDialog = null;
            activeDialogKind = null;
            activeDialogMessage = null;
            Volatile.Write(ref hasDialog, 0);
            SignalChanged();
        }
    }

    public async Task<object> DebugDialogActionAsync(string action)
    {
        if (activeDialog is null)
            throw DebugApiException.InvalidState("No active maintenance dialog.");

        if (activeDialogKind == "error")
        {
            if (action is "close" or "dismiss" or "cancel" or "ok" or "confirm")
            {
                activeDialog.Hide();
                return new { action = "close" };
            }
            throw DebugApiException.InvalidArgument("Unsupported maintenance dialog action.");
        }

        if (activeDialogKind == "reset")
        {
            if (action is "cancel" or "dismiss" or "close")
            {
                activeDialog.Hide();
                return new { action = "cancel" };
            }
            if (action == "confirm")
            {
                activeDialog.Hide();
                await RequestResetAsync();
                return new { action = "confirm", reset = true };
            }
            throw DebugApiException.InvalidArgument("Unsupported maintenance dialog action.");
        }

        throw DebugApiException.InvalidState("No active maintenance dialog.");
    }

    internal Task WaitForChangeAsync(CancellationToken token) => changed.Task.WaitAsync(token);

    private void Refresh()
    {
        bool busy = Stage is "previewing" or "applying" or "resetting";
        bool hasPreview = Preview is not null;
        Volatile.Write(ref storageFault, new { dataError = Diagnosis.Data.ErrorCode, cacheError = Diagnosis.Cache.ErrorCode });
        Volatile.Write(ref isBusy, busy ? 1 : 0);

        BusyIndicator.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        BusyRing.IsActive = busy;
        BusyText.Text = BusyTitle ?? "";

        InitialActions.Visibility = hasPreview ? Visibility.Collapsed : Visibility.Visible;
        PreviewContainer.Visibility = hasPreview ? Visibility.Visible : Visibility.Collapsed;
        PreviewActions.Visibility = hasPreview ? Visibility.Visible : Visibility.Collapsed;

        PreviewHeading.Text = Preview is { } preview ? $"无法识别的数据（{preview.UnrecognizedCount} 项）" : "";

        StartRepairButton.IsEnabled = !busy;
        ResetAllButton.IsEnabled = !busy;
        RetryButton.IsEnabled = !busy;
        QuitButton.IsEnabled = !busy;
        ConfirmRepairButton.IsEnabled = !busy && Stage == "preview_ready";
        CancelRepairButton.IsEnabled = !busy;
        PreviewQuitButton.IsEnabled = !busy;
    }

    private void OnPreviewItemClick(object sender, ItemClickEventArgs e)
    {
        if (StageIsBusy || HasActiveDialog || Stage != "preview_ready") return;
        if (e.ClickedItem is MaintenancePreviewRow { IsCategory: true } row)
            ToggleCategory(row.Category);
    }

    private async void OnPreview(object sender, RoutedEventArgs e)
    {
        if (StageIsBusy || HasActiveDialog || Stage is not ("idle" or "error")) return;
        try { await RequestPreviewAsync(); }
        catch (Exception error) { await ShowErrorDialogAsync(error.Message); }
    }

    private async void OnConfirm(object sender, RoutedEventArgs e)
    {
        if (StageIsBusy || HasActiveDialog || Stage != "preview_ready") return;
        try { await RequestConfirmAsync(); }
        catch (Exception error) { await ShowErrorDialogAsync(error.Message); }
    }

    private void OnCancel(object sender, RoutedEventArgs e)
    {
        if (StageIsBusy || HasActiveDialog) return;
        RequestCancel();
    }

    private async void OnRetry(object sender, RoutedEventArgs e)
    {
        if (StageIsBusy || HasActiveDialog) return;
        try { await RequestRetryAsync(); }
        catch (Exception error) { await ShowErrorDialogAsync(error.Message); }
    }

    private async void OnReset(object sender, RoutedEventArgs e)
    {
        if (StageIsBusy || HasActiveDialog) return;
        await ShowResetDialogAsync();
    }

    private void OnQuit(object sender, RoutedEventArgs e)
    {
        if (StageIsBusy) return;
        RequestQuit();
    }

    private static TaskCompletionSource NewChanged() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    private void SignalChanged()
    {
        var previous = Interlocked.Exchange(ref changed, NewChanged());
        previous.TrySetResult();
    }
}
