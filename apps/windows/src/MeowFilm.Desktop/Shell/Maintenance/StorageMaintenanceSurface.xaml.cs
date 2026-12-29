using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Platform.Storage;
using System.Threading;

namespace MeowFilm.Desktop;

public sealed partial class StorageMaintenanceSurface : UserControl
{
    public StorageStartupDiagnosis Diagnosis { get; private set; }
    public StorageRepairPreview? Preview { get; private set; }
    public string Stage { get; private set; } = "idle";
    public string? LastError { get; private set; }
    private int loaded;
    private TaskCompletionSource changed = NewChanged();
    private ContentDialog? resetDialog;
    private object storageFault = new { dataError = (string?)null, cacheError = (string?)null };
    internal object StorageFault => Volatile.Read(ref storageFault);
    private int isBusy, hasDialog;
    internal event Action<bool>? LoadedStateChanged;
    public bool IsSurfaceLoaded => Volatile.Read(ref loaded) != 0;
    public bool StageIsBusy => Volatile.Read(ref isBusy) != 0;
    public bool HasActiveDialog => Volatile.Read(ref hasDialog) != 0;
    public object? ActiveDialog => resetDialog is null ? null : new { open = true, id = "maintenance-reset-all", kind = "confirmation", title = "清空全部数据？", buttons = new object[] { new { label = "取消", action = "cancel", enabled = true }, new { label = "清空全部数据", action = "confirm", enabled = true, automationName = "RESET_ALL_USER_DATA" } } };
    public event Func<Task>? PreviewRequested;
    public event Func<Task>? ConfirmRequested;
    public event Action? CancelRequested;
    public event Func<Task>? RetryRequested;
    public event Func<Task>? ResetRequested;
    public event Action? QuitRequested;

    public Task RequestPreviewAsync() => PreviewRequested?.Invoke() ?? Task.CompletedTask;
    public Task RequestConfirmAsync() => ConfirmRequested?.Invoke() ?? Task.CompletedTask;
    public void RequestCancel()
    {
        if (Preview is not null) CancelRequested?.Invoke();
        Preview = null; Stage = "idle"; LastError = null; Refresh(); SignalChanged();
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
        Diagnosis = diagnosis; Preview = null; Stage = "idle"; LastError = null; Refresh();
    }
    public void SetPreview(StorageRepairPreview preview) { Preview = preview; Stage = "preview_ready"; LastError = null; Refresh(); SignalChanged(); }
    public void SetBusy(string stage) { Stage = stage; LastError = null; Refresh(); SignalChanged(); }
    public void SetError(Exception error) { Stage = "error"; LastError = error.Message; Refresh(); SignalChanged(); }
    internal async Task ShowResetDialogAsync()
    {
        resetDialog = new ContentDialog { XamlRoot = XamlRoot, Title = "清空全部数据？", Content = "清空全部数据", PrimaryButtonText = "清空全部数据", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close };
        Volatile.Write(ref hasDialog, 1);
        SignalChanged();
        try { if (await resetDialog.ShowAsync() == ContentDialogResult.Primary) await RequestResetAsync(); }
        finally { resetDialog = null; Volatile.Write(ref hasDialog, 0); SignalChanged(); }
    }
    public async Task<object> DebugDialogActionAsync(string action)
    {
        if (resetDialog is null) throw MeowFilm.Core.Debug.DebugApiException.InvalidState("No active maintenance dialog.");
        if (action is "cancel" or "dismiss" or "close") { resetDialog.Hide(); return new { action = "cancel" }; }
        if (action == "confirm")
        {
            resetDialog.Hide(); await RequestResetAsync(); return new { action = "confirm", reset = true };
        }
        throw MeowFilm.Core.Debug.DebugApiException.InvalidArgument("Unsupported maintenance dialog action.");
    }
    internal Task WaitForChangeAsync(CancellationToken token) => changed.Task.WaitAsync(token);
    private void Refresh()
    {
        Volatile.Write(ref storageFault, new { dataError = Diagnosis.Data.ErrorCode, cacheError = Diagnosis.Cache.ErrorCode });
        Volatile.Write(ref isBusy, Stage is "previewing" or "applying" or "resetting" ? 1 : 0);
        DataFault.Text = Diagnosis.Data.ErrorCode is null ? "永久库：正常" : $"永久库：{Diagnosis.Data.ErrorCode} {Diagnosis.Data.ErrorDetail}";
        CacheFault.Text = Diagnosis.Cache.ErrorCode is null ? "缓存库：正常" : $"缓存库：{Diagnosis.Cache.ErrorCode} {Diagnosis.Cache.ErrorDetail}";
        RepairSummary.Text = Preview is null ? LastError ?? "" : $"恢复 {Preview.Restored.Sum(x => x.Rows)}　跳过 {Preview.Skipped.Sum(x => x.Rows)}　无法判定 {Preview.Undetermined.Count}";
        PreviewChoices.Visibility = Stage == "preview_ready" ? Visibility.Visible : Visibility.Collapsed;
    }
    private async void OnPreview(object sender, RoutedEventArgs e) { if (PreviewRequested is not null) await PreviewRequested(); }
    private async void OnConfirm(object sender, RoutedEventArgs e) { if (ConfirmRequested is not null) await ConfirmRequested(); }
    private void OnCancel(object sender, RoutedEventArgs e) => RequestCancel();
    private async void OnRetry(object sender, RoutedEventArgs e) { if (RetryRequested is not null) await RetryRequested(); }
    private async void OnReset(object sender, RoutedEventArgs e)
    {
        await ShowResetDialogAsync();
    }
    private void OnQuit(object sender, RoutedEventArgs e) => QuitRequested?.Invoke();
    private static TaskCompletionSource NewChanged() => new(TaskCreationOptions.RunContinuationsAsynchronously);
    private void SignalChanged() { var previous = Interlocked.Exchange(ref changed, NewChanged()); previous.TrySetResult(); }
}
