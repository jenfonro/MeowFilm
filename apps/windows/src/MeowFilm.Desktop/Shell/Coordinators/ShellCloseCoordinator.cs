using MeowFilm.Core.Debug;

namespace MeowFilm.Desktop;

internal sealed class ShellCloseCoordinator(
    ShellWindow shell,
    Func<Task> shutdown,
    IDesktopClosePreferences? closePreferences) : IDisposable
{
    private readonly TaskCompletionSource _shutdownCompletion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private DesktopTrayIcon? _trayIcon;
    private DesktopWindowState _trayRestoreState = DesktopWindowState.Normal;
    private bool _hiddenToTray;
    private bool _closeChoiceQueued;
    private bool _sessionEnding;
    private bool _allowClose;
    private bool _closeQueued;
    private Task? _activeDialog;
    private Task? _shutdownTask;
    private int _shutdownStarted;

    public bool HasPreferences => closePreferences is not null;
    public bool IsHiddenToTray => _hiddenToTray;
    public bool IsChoiceQueued => _closeChoiceQueued;
    public bool IsSessionEnding => _sessionEnding;
    public bool AllowClose => _allowClose;
    public Task ShutdownCompletion => _shutdownCompletion.Task;
    public bool ShutdownSucceeded { get; private set; }
    public bool CleanupCompleted { get; private set; }

    public Task EnsureShutdownAsync()
    {
        if (Interlocked.Exchange(ref _shutdownStarted, 1) == 0)
        {
            try { _shutdownTask = shutdown() ?? Task.FromException(new InvalidOperationException()); }
            catch (Exception error) { _shutdownTask = Task.FromException(error); }
            _ = ShellTasks.ObserveAsync(_shutdownTask);
            _ = CompleteShutdownAsync();
        }
        return _shutdownCompletion.Task;
    }

    public void CompleteShutdownWithoutWork() => _shutdownCompletion.TrySetResult();

    public Task RequestFinalCloseAsync()
    {
        if (_closeQueued || shell.IsClosed || shell.Dispatcher.IsClosing) return Task.CompletedTask;
        _closeQueued = true;
        try
        {
            _allowClose = true;
            shell.Close();
            if (!shell.IsClosed) _allowClose = false;
        }
        catch (OperationCanceledException) { }
        catch (InvalidOperationException) when (shell.Dispatcher.IsClosing) { }
        finally { _closeQueued = false; }
        return Task.CompletedTask;
    }

    public async Task ShutdownAndCloseAsync()
    {
        await EnsureShutdownAsync();
        await RequestFinalCloseAsync();
    }

    public async Task CloseAfterReleaseAsync()
    {
        DismissCloseChoice(restoreFocus: false);
        shell.MarkClosingForRelease();
        await EnsureShutdownAsync();
        await _shutdownTask!;
        await RequestFinalCloseAsync();
    }

    private async Task CompleteShutdownAsync()
    {
        try { await _shutdownTask!; ShutdownSucceeded = CleanupCompleted = true; }
        catch (Exception error)
        {
            ShutdownSucceeded = false; CleanupCompleted = false;
            DebugLog.Warn(DebugCategories.Lifecycle, "shell", "shutdown.failed", error: error);
        }
        finally { _shutdownCompletion.TrySetResult(); }
    }

    public void InitializeTrayIcon()
    {
        if (closePreferences is null) return;
        _trayIcon = new DesktopTrayIcon(shell, RestoreFromTray, ExitFromTray, OnTrayUnavailable);
        if (!_trayIcon.TryShow()) OnTrayUnavailable();
    }

    public void OnWindowStateChanged(DesktopWindowState state)
    {
        if (state != DesktopWindowState.Minimized) _trayRestoreState = state;
    }

    public void QueueCloseChoice()
    {
        if (_closeChoiceQueued || shell.CloseDialog.IsOpen) return;
        _closeChoiceQueued = true;
        _ = ChooseCloseBehaviorAsync();
    }

    public async Task ChooseCloseBehaviorAsync()
    {
        try
        {
            // Do not change visibility or re-enter Close inside the native Closing callback.
            await shell.Dispatcher.EnqueueAsync(() => { });
            if (shell.IsClosing || shell.IsClosed || _sessionEnding) return;
            switch (closePreferences!.Behavior)
            {
                case WindowCloseBehavior.MinimizeToTray:
                    HideToTray();
                    break;
                case WindowCloseBehavior.Exit:
                    shell.BeginShutdown();
                    break;
                case WindowCloseBehavior.Ask:
                    shell.CloseDialog.PrepareOpen();
                    shell.ShowSystemModal(shell.CloseDialog, onCloseRequested: CancelCloseChoice);
                    shell.CloseDialog.FocusInitial();
                    break;
            }
        }
        catch (OperationCanceledException) { /* Dispatcher teardown owns the window. */ }
        catch (InvalidOperationException) when (shell.Dispatcher.IsClosing) { }
        finally { _closeChoiceQueued = false; }
    }

    public void OnCloseChoiceRequested(WindowCloseBehavior behavior)
    {
        if (_activeDialog is { IsCompleted: false }) return;
        _activeDialog = HandleCloseChoiceRequestedAsync(behavior);
    }

    private async Task HandleCloseChoiceRequestedAsync(WindowCloseBehavior behavior)
    {
        if (shell.IsClosing || shell.IsClosed || _sessionEnding || !shell.CloseDialog.IsOpen || shell.CloseDialog.IsPending) return;
        shell.CloseDialog.SetPending(true);
        try
        {
            if (shell.CloseDialog.ShouldRemember)
            {
                if (behavior == WindowCloseBehavior.MinimizeToTray && !EnsureTrayAvailable()) return;
                await closePreferences!.SaveAsync(behavior);
            }
            // A tray exit, startup abort or system shutdown can retire a pending save.
            if (!shell.CloseDialog.IsOpen || shell.IsClosing || shell.IsClosed || _sessionEnding) return;
            if (behavior == WindowCloseBehavior.MinimizeToTray) HideToTray();
            else shell.BeginShutdown();
        }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Lifecycle, "shell", "close_preferences.save.failed", error: error);
            if (shell.CloseDialog.IsOpen && !shell.IsClosing && !shell.IsClosed)
                shell.Notices.Show(shell.CloseDialog, "窗口行为未保存，请重试");
        }
        finally
        {
            if (shell.CloseDialog.IsOpen) shell.CloseDialog.SetPending(false);
        }
    }

    public void CancelCloseChoice()
    {
        if (!shell.CloseDialog.IsPending) DismissCloseChoice();
    }

    public void DismissCloseChoice(bool restoreFocus = true)
    {
        if (!shell.CloseDialog.IsOpen) return;
        shell.DismissSystemModal(shell.CloseDialog, restoreFocus);
        shell.Notices.Clear(shell.CloseDialog);
    }

    public void RestoreFromTray()
    {
        shell.Dispatcher.VerifyAccess();
        if (shell.IsClosed || _sessionEnding) return;
        var restore = _trayRestoreState;
        bool restoreState = _hiddenToTray || shell.WindowState == DesktopWindowState.Minimized;
        _hiddenToTray = false;
        shell.PresentationApplied();
        if (!shell.IsVisible) shell.Show();
        if (restoreState) shell.WindowState = restore;
        shell.Activate();
    }

    public void PrepareForSessionEnding()
    {
        shell.Dispatcher.VerifyAccess();
        if (_sessionEnding) return;
        _sessionEnding = true;
        DismissCloseChoice(restoreFocus: false);
        shell.BeginShutdown();
    }

    public async Task<object> HandleDebugCloseRequestAsync(bool forceExit = false)
    {
        if (shell.ResetDialog.IsOpen && !shell.ResetDialog.IsPending && shell.IsUserDataResetStarted)
        {
            _ = shell.Dispatcher.EnqueueAsync(shell.OnUserDataResetExit);
            return new
            {
                requested = true,
                dialogOpen = false,
                hiddenToTray = _hiddenToTray,
                isClosing = true
            };
        }
        if (forceExit)
        {
            if (shell.IsClosing || shell.IsClosed)
            {
                return new
                {
                    requested = false,
                    dialogOpen = false,
                    hiddenToTray = false,
                    isClosing = true
                };
            }
            DismissCloseChoice(restoreFocus: false);
            _ = shell.Dispatcher.EnqueueAsync(ExitFromTray);
            return new
            {
                requested = true,
                dialogOpen = false,
                hiddenToTray = false,
                isClosing = true
            };
        }
        if (shell.IsClosing || shell.IsClosed || shell.ResetDialog.IsOpen)
        {
            return new
            {
                requested = false,
                dialogOpen = shell.CloseDialog.IsOpen,
                hiddenToTray = _hiddenToTray,
                isClosing = shell.IsClosing
            };
        }
        if (closePreferences is not null)
        {
            if (!shell.CloseDialog.IsOpen && !_closeChoiceQueued)
            {
                _closeChoiceQueued = true;
                await ChooseCloseBehaviorAsync();
            }
        }
        else
        {
            shell.Close();
        }
        return new
        {
            requested = true,
            dialogOpen = shell.CloseDialog.IsOpen,
            hiddenToTray = _hiddenToTray,
            isClosing = shell.IsClosing
        };
    }

    public void Dispose()
    {
        DismissCloseChoice(restoreFocus: false);
        _trayIcon?.Dispose();
        _trayIcon = null;
    }

    private bool EnsureTrayAvailable()
    {
        if (_trayIcon?.TryShow() == true) return true;
        OnTrayUnavailable();
        return false;
    }

    private void HideToTray()
    {
        if (!EnsureTrayAvailable()) return;
        DismissCloseChoice(restoreFocus: false);
        if (shell.WindowState != DesktopWindowState.Minimized) _trayRestoreState = shell.WindowState;
        _hiddenToTray = true;
        shell.PresentationApplied();
        shell.Hide();
    }

    private void ExitFromTray()
    {
        if (shell.IsClosed || _sessionEnding) return;
        RestoreFromTray();
        if (shell.ResetDialog.IsOpen)
        {
            if (shell.IsUserDataResetStarted) { shell.OnUserDataResetExit(); return; }
            shell.CancelUserDataReset();
        }
        shell.BeginShutdown();
    }

    private void OnTrayUnavailable()
    {
        if (shell.IsClosed || _sessionEnding) return;
        if (_hiddenToTray) RestoreFromTray();
        shell.Notices.Show(shell.CloseDialog, "系统托盘不可用，主窗口保持打开");
    }
}
