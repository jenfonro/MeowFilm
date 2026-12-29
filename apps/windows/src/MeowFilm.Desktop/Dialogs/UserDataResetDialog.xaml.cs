using MeowFilm.Core.Debug;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Desktop;

public partial class UserDataResetDialog : UserControl, IDesktopDebugModal
{
    private bool confirming;
    private bool canRetry = true;

    internal event Action? ConfirmRequested;
    internal Func<Task>? ConfirmAsync { get; set; }
    internal event Action? CancelRequested;
    internal event Action? ExitRequested;
    internal bool IsOpen => Parent is DesktopModalHost host && host.IsPresented(this);
    internal bool IsPending { get; private set; }
    internal FrameworkElement SurfaceElement => DialogSurface;

    public UserDataResetDialog() => InitializeComponent();

    internal void PrepareOpen()
    {
        canRetry = true;
        confirming = true;
        IsPending = false;
        DialogTitle.Text = "清除全部数据？";
        ConfirmationText.Visibility = CancelChoice.Visibility = DismissButton.Visibility = Visibility.Visible;
        ExitChoice.Visibility = Visibility.Collapsed;
        ConfirmChoice.Content = "清除全部数据";
        AutomationProperties.SetName(ConfirmChoice, "清除全部数据");
        DesktopButton.SetIsBusy(ConfirmChoice, false);
        ConfirmChoice.IsEnabled = true;
        ConfirmChoice.Visibility = Visibility.Visible;
        FailureText.Text = "";
        FailureText.Visibility = Visibility.Collapsed;
    }

    internal void FocusInitial() => CancelChoice.Focus(FocusState.Programmatic);

    internal void SetBusy(string title)
    {
        canRetry = true;
        confirming = false;
        IsPending = true;
        DialogTitle.Text = title;
        ConfirmationText.Visibility = CancelChoice.Visibility = DismissButton.Visibility = Visibility.Collapsed;
        ExitChoice.Visibility = Visibility.Visible;
        ConfirmChoice.Content = "重试清除";
        AutomationProperties.SetName(ConfirmChoice, "重试清除");
        DesktopButton.SetIsBusy(ConfirmChoice, true);
        ConfirmChoice.Visibility = Visibility.Visible;
        ConfirmChoice.IsEnabled = true;
        ExitChoice.IsEnabled = false;
        FailureText.Text = "";
        FailureText.Visibility = Visibility.Collapsed;
        DialogFocusTarget.Focus(FocusState.Programmatic);
    }

    internal void ShowFailure(string message, bool canRetry = true)
    {
        this.canRetry = canRetry;
        IsPending = false;
        DialogTitle.Text = "清除未完成";
        DesktopButton.SetIsBusy(ConfirmChoice, false);
        ExitChoice.IsEnabled = true;
        ConfirmChoice.IsEnabled = canRetry;
        ConfirmChoice.Visibility = canRetry ? Visibility.Visible : Visibility.Collapsed;
        FailureText.Text = message;
        FailureText.Visibility = Visibility.Visible;
        DialogFocusTarget.Focus(FocusState.Programmatic);
    }

    private void OnConfirmClick(object sender, RoutedEventArgs e)
    {
        if (!IsOpen || IsPending) return;
        if (ConfirmAsync is not null) _ = ConfirmAsync();
        else ConfirmRequested?.Invoke();
    }

    private void OnExitClick(object sender, RoutedEventArgs e)
    {
        if (IsOpen && !confirming && !IsPending) ExitRequested?.Invoke();
    }

    private void OnCancelClick(object sender, RoutedEventArgs e)
    {
        if (IsOpen && confirming && !IsPending) CancelRequested?.Invoke();
    }

    DesktopDebugDialogDescription IDesktopDebugModal.DescribeDebugDialog() => new(
        Id: "user-data-reset",
        Kind: "user-data-reset",
        FallbackTitle: confirming ? "清除全部本机数据" : IsPending ? DialogTitle.Text : "清除未完成",
        Message: confirming ? "清空本机数据确认框" : IsPending ? "正在清空本机数据" : "清空本机数据失败提示框",
        Surface: DialogSurface,
        Buttons: confirming
            ? [new("取消", "cancel", !IsPending), new("确认清除", "confirm", !IsPending, "清除全部数据")]
            : [new("退出", "exit", !IsPending), new("重试清除", "confirm", !IsPending && canRetry)]);

    async Task<object> IDesktopDebugModal.HandleDebugActionAsync(string act)
    {
        if (act is "cancel" or "dismiss" or "close")
        {
            if (!confirming || IsPending)
                throw DebugApiException.InvalidState("User data reset dialog cannot be cancelled in its current state.");
            CancelRequested?.Invoke();
            return new { dialog = "user-data-reset", action = "cancel" };
        }
        if (act == "exit")
        {
            if (confirming || IsPending)
                throw DebugApiException.InvalidState("Exit action is only available after reset failure.");
            ExitRequested?.Invoke();
            return new { dialog = "user-data-reset", action = "exit" };
        }
        if (act == "confirm")
        {
            if (!confirming && !canRetry)
                throw DebugApiException.InvalidState("User data reset cannot be retried in this process.");
            if (IsPending)
                throw DebugApiException.InvalidState("User data reset is currently in progress.");
            if (ConfirmAsync is not null) await ConfirmAsync();
            else ConfirmRequested?.Invoke();
            return new { dialog = "user-data-reset", action = "confirm" };
        }
        throw DebugApiException.InvalidArgument($"Unsupported action '{act}' for dialog 'user-data-reset'.");
    }
}
