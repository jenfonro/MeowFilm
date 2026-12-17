using Microsoft.UI.Xaml;

namespace MeowFilm.Desktop;

/// <summary>Tree-local notification endpoint. The shell owns the receiver, never a global event bus.</summary>
public static class NoticeOutlet
{
    private static readonly DependencyProperty ReceiverProperty = DependencyProperty.RegisterAttached(
        "Receiver", typeof(Action<DesktopNoticeEventArgs>), typeof(NoticeOutlet), new PropertyMetadata(null));

    private static readonly DependencyProperty ClearReceiverProperty = DependencyProperty.RegisterAttached(
        "ClearReceiver", typeof(Action<object>), typeof(NoticeOutlet), new PropertyMetadata(null));

    public static void SetReceiver(FrameworkElement root, Action<DesktopNoticeEventArgs>? receiver) =>
        root.SetValue(ReceiverProperty, receiver);

    public static void SetClearReceiver(FrameworkElement root, Action<object>? clearReceiver) =>
        root.SetValue(ClearReceiverProperty, clearReceiver);

    public static void Post(FrameworkElement owner, string message, object? identity = null, string level = "info")
    {
        if (string.IsNullOrWhiteSpace(message) || !owner.IsLoaded || !DesktopVisual.IsVisible(owner)) return;
        if (owner.XamlRoot?.Content is FrameworkElement root &&
            root.GetValue(ReceiverProperty) is Action<DesktopNoticeEventArgs> receive)
            receive(new(identity ?? new object(), message, level: level));
    }

    public static void PostPersistent(
        UIElement? windowRoot,
        string message,
        object? identity = null,
        string level = "error",
        string? actionText = null,
        Action? action = null)
    {
        if (string.IsNullOrWhiteSpace(message) || windowRoot is null) return;
        if (windowRoot.GetValue(ReceiverProperty) is Action<DesktopNoticeEventArgs> receive)
            receive(new(identity ?? new object(), message, persistent: true, level: level, actionText: actionText, action: action));
    }

    public static void Clear(UIElement? windowRoot, object identity)
    {
        if (windowRoot is null) return;
        if (windowRoot.GetValue(ClearReceiverProperty) is Action<object> clear)
            clear(identity);
    }
}

public sealed class DesktopNoticeEventArgs(
    object identity,
    string message,
    bool persistent = false,
    string level = "info",
    string? actionText = null,
    Action? action = null) : EventArgs
{
    public object Identity { get; } = identity;
    public string Message { get; } = message;
    public bool Persistent { get; } = persistent;
    public string Level { get; } = level;
    public string? ActionText { get; } = actionText;
    public Action? Action { get; } = action;
}
