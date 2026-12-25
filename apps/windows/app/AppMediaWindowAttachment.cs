using System.ComponentModel;
using Microsoft.UI.Xaml;
using Windows.Foundation;
using MeowFilm.Desktop;

namespace MeowFilm.App;

/// <summary>Owns window media attachments and their settings subscription, including partial startup cleanup.</summary>
internal sealed class AppMediaWindowAttachment : IAsyncDisposable
{
    private readonly DesktopWindow window;
    private readonly IDesktopMediaControlSettings settings;
    private IAsyncDisposable? systemMedia, shortcuts;
    private Action<bool>? setSystemEnabled;
    private bool stopped;
    private Task? disposing;
    private readonly HashSet<DesktopWindow> trustedWindows = new(ReferenceEqualityComparer.Instance);
    private readonly Dictionary<DesktopWindow, TypedEventHandler<object, WindowEventArgs>> trustedWindowClosedHandlers = new(ReferenceEqualityComparer.Instance);
    private readonly object updateGate = new();
    private readonly HashSet<Task> pendingUpdates = [];

    internal AppMediaWindowAttachment(DesktopWindow window, IDesktopMediaControlSettings settings)
    {
        window.Dispatcher.VerifyAccess();
        this.window = window; this.settings = settings;
        settings.PropertyChanged += Changed;
        window.Closed += Closed;
    }

    internal void OwnSystemMedia(IAsyncDisposable attachment, Action<bool> setEnabled)
    {
        systemMedia = attachment;
        setSystemEnabled = setEnabled;
        UpdateSystemMedia();
    }

    internal void OwnShortcuts(IAsyncDisposable attachment)
    {
        shortcuts = attachment;
        if (attachment is MediaShortcutWindowAttachment shortcutAttachment)
            foreach (var secondary in trustedWindows) shortcutAttachment.RegisterTrustedWindow(secondary);
    }

    internal void RegisterTrustedWindow(DesktopWindow secondary)
    {
        window.Dispatcher.VerifyAccess();
        if (stopped || !trustedWindows.Add(secondary)) return;
        TypedEventHandler<object, WindowEventArgs> closed = (_, _) => UnregisterTrustedWindow(secondary);
        trustedWindowClosedHandlers.Add(secondary, closed);
        secondary.Closed += closed;
        if (shortcuts is MediaShortcutWindowAttachment shortcutAttachment)
            shortcutAttachment.RegisterTrustedWindow(secondary);
    }

    internal void UnregisterTrustedWindow(DesktopWindow secondary)
    {
        window.Dispatcher.VerifyAccess();
        if (!trustedWindows.Remove(secondary)) return;
        if (trustedWindowClosedHandlers.Remove(secondary, out var closed)) secondary.Closed -= closed;
        if (shortcuts is MediaShortcutWindowAttachment shortcutAttachment)
            shortcutAttachment.UnregisterTrustedWindow(secondary);
    }

    private void Changed(object? sender, PropertyChangedEventArgs args)
    {
        if (stopped || args.PropertyName is not (null or "" or
            nameof(IDesktopMediaControlSettings.Preferences) or nameof(IDesktopMediaControlSettings.IsAvailable))) return;
        if (window.Dispatcher.HasThreadAccess) UpdateSystemMedia();
        else if (!window.Dispatcher.IsClosing)
            Track(UpdateSystemMediaOnOwnerAsync());
    }

    private void Track(Task task)
    {
        lock (updateGate) pendingUpdates.Add(task);
        _ = task.ContinueWith(completed => { lock (updateGate) pendingUpdates.Remove(completed); },
            CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
    }

    private async Task UpdateSystemMediaOnOwnerAsync()
    {
        try
        {
            await window.Dispatcher.EnqueueAsync(() => { if (!stopped) UpdateSystemMedia(); }).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { }
        catch (InvalidOperationException) when (window.Dispatcher.IsClosing) { }
    }

    private void UpdateSystemMedia() => setSystemEnabled?.Invoke(settings.IsAvailable && settings.Preferences.SystemMediaEnabled);

    private void Closed(object? sender, WindowEventArgs args) => Stop();

    private void Stop()
    {
        if (stopped) return;
        stopped = true;
        settings.PropertyChanged -= Changed;
        window.Closed -= Closed;
        setSystemEnabled?.Invoke(false);
    }

    public ValueTask DisposeAsync()
    {
        window.Dispatcher.VerifyAccess();
        if (disposing is null || disposing.IsFaulted || disposing.IsCanceled) disposing = DisposeCore();
        return new(disposing);
    }

    private async Task DisposeCore()
    {
        Stop();
        if (shortcuts is MediaShortcutWindowAttachment shortcutAttachment)
            foreach (var secondary in trustedWindows) shortcutAttachment.UnregisterTrustedWindow(secondary);
        foreach (var pair in trustedWindowClosedHandlers) pair.Key.Closed -= pair.Value;
        trustedWindowClosedHandlers.Clear();
        trustedWindows.Clear();
        // The shortcut callback still uses the product's playback owners until
        // its actual Task settles. Keep those attachments alive across that wait.
        if (shortcuts is not null)
        {
            await shortcuts.DisposeAsync();
            shortcuts = null;
        }
        if (systemMedia is not null)
        {
            Task[] updates;
            lock (updateGate) updates = pendingUpdates.ToArray();
            await Task.WhenAll(updates);
            await systemMedia.DisposeAsync();
            systemMedia = null;
            setSystemEnabled = null;
        }
    }
}
