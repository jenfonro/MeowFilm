using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using MeowFilm.Core.Debug;

namespace MeowFilm.Desktop;

internal sealed class ShellSurfaceCoordinator : IDisposable
{
    internal sealed class Activation
    {
        internal readonly CancellationTokenSource Source = new();
        private Task? cancellation;
        internal Task CancelAsync() => cancellation ??= Source.CancelAsync();
        internal async Task FinishAsync()
        {
            try { if (cancellation is not null) await cancellation; }
            finally { Source.Dispose(); }
        }
    }

    internal sealed class Slot(DesktopGlobalSurface kind, FrameworkElement surface, ContentControl host, TranslateTransform transform)
    {
        internal DesktopGlobalSurface Kind { get; } = kind;
        internal FrameworkElement Surface { get; } = surface;
        internal ContentControl Host { get; } = host;
        internal TranslateTransform Transform { get; } = transform;
        internal ModuleSession? Session;
        internal IDesktopGlobalSurfaceSource? Source;
        internal Activation? Activation;
        internal Storyboard? Motion;
        internal bool IsOpen;
    }

    private readonly ShellWindow shell;
    private readonly FrameworkElement queueDismiss;
    private readonly List<(IDesktopGlobalSurfaceSource Source, EventHandler<DesktopGlobalSurfaceRequestEventArgs> Handler)> subscriptions = [];
    internal Slot Detail { get; }
    internal Slot Queue { get; }

    internal ShellSurfaceCoordinator(ShellWindow shell, FrameworkElement detailSurface, ContentControl detailHost,
        TranslateTransform detailTransform, FrameworkElement queueSurface, ContentControl queueHost,
        TranslateTransform queueTransform, FrameworkElement queueDismiss)
    {
        this.shell = shell; this.queueDismiss = queueDismiss;
        Detail = new(DesktopGlobalSurface.PlayerDetail, detailSurface, detailHost, detailTransform);
        Queue = new(DesktopGlobalSurface.PlayQueue, queueSurface, queueHost, queueTransform);
    }

    internal void Subscribe(ModuleSession session)
    {
        if (session.Module is not IDesktopGlobalSurfaceSource source) return;
        EventHandler<DesktopGlobalSurfaceRequestEventArgs> handler = (_, args) => shell.QueueUi(() =>
        {
            if (!CanPresent(session)) return;
            var slot = args.Surface switch { DesktopGlobalSurface.PlayerDetail => Detail, DesktopGlobalSurface.PlayQueue => Queue, _ => null };
            if (slot is null) return;
            shell.RunUiAction(() => slot.IsOpen ? CloseAsync(slot) : OpenAsync(slot, session, source));
        });
        source.GlobalSurfaceRequested += handler;
        subscriptions.Add((source, handler));
    }

    internal bool CanPresent(ModuleSession session) => !shell.IsClosing && shell.Modules.CurrentSession is { } current &&
        (shell.Modules.CurrentPage is not null || current.IsSettingsOpen || current.Module is not IDesktopImmersiveSource { IsImmersive: true }) &&
        ReferenceEquals(shell.Modules.PlayerSession, session) && session.Module.PlayerView is not null;

    internal Task OpenPlayerDetailAsync(ModuleSession session, IDesktopGlobalSurfaceSource source) => OpenAsync(Detail, session, source);
    internal Task OpenQueueAsync(ModuleSession session, IDesktopGlobalSurfaceSource source) => OpenAsync(Queue, session, source);
    internal Task ClosePlayerDetailAsync() => CloseAsync(Detail);
    internal Task CloseQueueAsync() => CloseAsync(Queue);

    private async Task OpenAsync(Slot slot, ModuleSession session, IDesktopGlobalSurfaceSource source)
    {
        if (!CanPresent(session)) return;
        var view = source.GetGlobalSurface(slot.Kind) ?? throw new InvalidOperationException("GLOBAL_SURFACE_UNAVAILABLE");
        if (!ReferenceEquals(slot.Host.Content, view))
        {
            slot.Host.Content = null; ShellModuleCoordinator.ValidateView(view, slot.Host); slot.Host.Content = view;
        }
        CancelActivation(slot);
        var activation = new Activation();
        slot.Activation = activation; slot.Source = source; slot.Session = session; slot.IsOpen = true;
        slot.Surface.Visibility = Visibility.Visible;
        if (ReferenceEquals(slot, Queue))
        {
            PlayerMenuInput.For(shell.Root).QueueOpened(() => shell.RunUiAction(CloseQueueAsync));
            PlayerSurfaceInput.SetQueueOpen(shell.Root, true);
            queueDismiss.Visibility = Visibility.Visible;
        }
        shell.Modules.ApplyPresentation(); shell.RefreshCaptionImmediate();
        if (ReferenceEquals(slot, Detail) && DesktopVisual.ContainsFocus(shell.HeaderChrome))
            shell.PlayerDetailBackButton.Focus(FocusState.Programmatic);
        Animate(slot, true);
        shell.QueueUi(() => { if (slot.IsOpen && ReferenceEquals(slot.Session, session) && ReferenceEquals(slot.Host.Content, view)) DesktopVisual.FocusFirst(slot.Host); });
        try { await source.ActivateGlobalSurfaceAsync(slot.Kind, activation.Source.Token); }
        catch (OperationCanceledException) when (activation.Source.IsCancellationRequested) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.UiNav, "shell.surface", "activation.failed", error: error);
            if (slot.IsOpen && ReferenceEquals(slot.Activation, activation))
                shell.SetStatus(ReferenceEquals(slot, Detail) ? "播放器暂时无法加载完整内容" : "播放列表暂时无法加载", error: true);
        }
        finally
        {
            if (ReferenceEquals(slot.Activation, activation)) slot.Activation = null;
            await activation.FinishAsync();
        }
    }

    private Task CloseAsync(Slot slot, bool applyPresentation = true)
    {
        if (!slot.IsOpen && slot.Surface.Visibility != Visibility.Visible) return Task.CompletedTask;
        slot.IsOpen = false; CancelActivation(slot); slot.Source?.DeactivateGlobalSurface(slot.Kind);
        if (ReferenceEquals(slot, Queue))
        {
            PlayerMenuInput.For(shell.Root).QueueClosed(); PlayerSurfaceInput.SetQueueOpen(shell.Root, false);
            queueDismiss.Visibility = Visibility.Collapsed;
        }
        if (applyPresentation) shell.Modules.ApplyPresentation(); else shell.UpdateCaption();
        Animate(slot, false);
        return Task.CompletedTask;
    }

    internal void ApplyPresentation(bool applyPresentation)
    {
        foreach (var slot in new[] { Detail, Queue })
            if (slot.IsOpen && (slot.Session is not { } session || !CanPresent(session))) _ = CloseAsync(slot, applyPresentation);
    }

    private void Animate(Slot slot, bool open)
    {
        bool detail = ReferenceEquals(slot, Detail);
        double presented = detail ? slot.Transform.Y : slot.Transform.X;
        StopMotion(slot);
        double width = slot.Surface.ActualWidth > 0 ? slot.Surface.ActualWidth : slot.Surface.Width;
        double distance = detail ? Math.Max(1, shell.Root.ActualHeight) : Math.Max(1, width) + 24;
        double from = Math.Clamp(presented, 0, distance), to = open ? 0 : distance;
        if (open && from < 1) from = distance;
        SetPosition(from);
        if (!SystemAppearance.AnimationsEnabled || SystemAppearance.IsHighContrast || !shell.IsVisible || Math.Abs(to - from) < .5)
        { Complete(); return; }
        var animation = new DoubleAnimation { From = from, To = to,
            Duration = new Duration(TimeSpan.FromMilliseconds((open ? (detail ? 520 : 180) : (detail ? 360 : 120)) * Math.Abs(to - from) / distance)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }, EnableDependentAnimation = true };
        Storyboard.SetTarget(animation, slot.Transform); Storyboard.SetTargetProperty(animation, detail ? "Y" : "X");
        var motion = new Storyboard(); motion.Children.Add(animation); slot.Motion = motion;
        motion.Completed += (_, _) => { if (ReferenceEquals(slot.Motion, motion)) Complete(); };
        motion.Begin();
        void SetPosition(double value) { if (detail) slot.Transform.Y = value; else slot.Transform.X = value; }
        void Complete()
        {
            StopMotion(slot); SetPosition(to);
            if (!slot.IsOpen) { slot.Surface.Visibility = Visibility.Collapsed; slot.Source = null; slot.Session = null; }
            shell.RefreshCaptionImmediate();
        }
    }
    private static void StopMotion(Slot slot) { var motion = slot.Motion; slot.Motion = null; motion?.Stop(); }
    private static void CancelActivation(Slot slot)
    {
        var activation = slot.Activation; slot.Activation = null;
        if (activation is not null) _ = ShellTasks.ObserveAsync(activation.CancelAsync());
    }
    public void Dispose()
    {
        foreach (var slot in new[] { Detail, Queue })
        {
            slot.IsOpen = false; CancelActivation(slot); StopMotion(slot);
            slot.Source?.DeactivateGlobalSurface(slot.Kind); slot.Host.Content = null;
        }
        PlayerMenuInput.For(shell.Root).QueueClosed(); PlayerSurfaceInput.SetQueueOpen(shell.Root, false);
        foreach (var (source, handler) in subscriptions) source.GlobalSurfaceRequested -= handler;
        subscriptions.Clear();
    }
}
