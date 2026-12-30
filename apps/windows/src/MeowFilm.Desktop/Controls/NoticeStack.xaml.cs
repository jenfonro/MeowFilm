using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

public sealed record NoticeSnapshot(string Id, string Level, string Message);

internal sealed class NoticeEntry(
    object source,
    string message,
    bool persistent,
    string level) : INotifyPropertyChanged
{
    private string message = message;
    private string level = level;
    private bool persistent = persistent;

    public string Id { get; } = Guid.NewGuid().ToString("N");
    public object Source { get; } = source;
    public DateTimeOffset ExpiresAtUtc { get; set; } = DateTimeOffset.UtcNow.AddSeconds(3);
    public bool Hovered { get; set; }
    public bool Presented { get; set; }
    public Border? Card { get; set; }
    public TextBlock? MessageElement { get; set; }

    public string Level
    {
        get => level;
        set
        {
            if (level == value) return;
            level = value;
            PropertyChanged?.Invoke(this, new(nameof(Level)));
            RefreshCardLevel();
        }
    }

    public string Message
    {
        get => message;
        set
        {
            if (message == value) return;
            message = value;
            PropertyChanged?.Invoke(this, new(nameof(Message)));
        }
    }

    public bool Persistent
    {
        get => persistent;
        set
        {
            if (persistent == value) return;
            persistent = value;
            PropertyChanged?.Invoke(this, new(nameof(Persistent)));
            PropertyChanged?.Invoke(this, new(nameof(DismissVisibility)));
        }
    }

    public void RefreshCardLevel()
    {
        if (Card is not { } card) return;
        card.Background = (Brush)DesktopVisual.Resource(card, Level == "error" ? "MeowFilm.Brush.ErrorSurface" : "MeowFilm.Brush.FloatingSurface");
        card.BorderBrush = (Brush)DesktopVisual.Resource(card, Level == "error" ? "MeowFilm.Brush.Error" : "MeowFilm.Brush.Border");
    }
    public Visibility DismissVisibility => Visibility.Visible;

    public event PropertyChangedEventHandler? PropertyChanged;
}

/// <summary>Per-window, bounded notifications inside the common content composition.</summary>
public sealed partial class NoticeStack : UserControl
{
    private IDisposable? themeObservation;
    private readonly ObservableCollection<NoticeEntry> items = [];
    private readonly DispatcherTimer expiryTimer = new() { Interval = TimeSpan.FromMilliseconds(250) };

    public IReadOnlyList<NoticeSnapshot> ActiveNotices =>
        items.Select(item => new NoticeSnapshot(item.Id, item.Level, item.Message)).ToArray();

    public event EventHandler? NoticesChanged;

    public NoticeStack()
    {
        InitializeComponent();
        NoticeItems.ItemsSource = items;
        expiryTimer.Tick += OnExpiryTick;
        Loaded += (_, _) => themeObservation ??= DesktopTheme.Observe(this, () =>
        {
            foreach (var entry in items) entry.RefreshCardLevel();
        });
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            themeObservation?.Dispose(); themeObservation = null;
            Clear();
        };
    }

    public void Show(
        object source,
        string message,
        bool persistent = false,
        string? level = null)
    {
        if (string.IsNullOrWhiteSpace(message)) return;
        string resolvedLevel = string.IsNullOrWhiteSpace(level) ? (persistent ? "error" : "info") : level;

        if (items.FirstOrDefault(item => ReferenceEquals(item.Source, source) || Equals(item.Source, source)) is { } existing)
        {
            existing.Message = message;
            existing.Level = resolvedLevel;
            existing.Persistent = persistent;
            existing.ExpiresAtUtc = DateTimeOffset.UtcNow.AddSeconds(3);
            while (items.Count(item => !item.Persistent) > 3)
                RemoveCore(items.First(item => !item.Persistent && !ReferenceEquals(item, existing)));
            SyncTimer();
            RaiseLiveRegion(existing.MessageElement);
            NoticesChanged?.Invoke(this, EventArgs.Empty);
            return;
        }

        if (!persistent)
        {
            foreach (var duplicate in items.Where(item => !item.Persistent && item.Message == message).ToArray())
                RemoveCore(duplicate);
            while (items.Count(item => !item.Persistent) >= 3)
                RemoveCore(items.First(item => !item.Persistent));
        }

        var entry = new NoticeEntry(source, message, persistent, resolvedLevel);
        items.Add(entry);
        SyncTimer();
        NoticesChanged?.Invoke(this, EventArgs.Empty);
    }

    public void Clear(object source)
    {
        bool removed = false;
        foreach (var match in items.Where(item => ReferenceEquals(item.Source, source) || Equals(item.Source, source)).ToArray())
        {
            RemoveCore(match);
            removed = true;
        }
        if (removed)
        {
            SyncTimer();
            NoticesChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    private void OnExpiryTick(object? sender, object e)
    {
        var now = DateTimeOffset.UtcNow;
        bool removed = false;
        foreach (var entry in items.Where(item => !item.Persistent && item.ExpiresAtUtc <= now).ToArray())
        {
            if (entry.Hovered || (entry.Card is not null && DesktopVisual.ContainsFocus(entry.Card)))
            {
                entry.ExpiresAtUtc = now.AddSeconds(3);
                continue;
            }
            RemoveCore(entry);
            removed = true;
        }
        if (removed)
        {
            SyncTimer();
            NoticesChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    private void SyncTimer()
    {
        bool needsTimer = items.Any(item => !item.Persistent);
        if (needsTimer && !expiryTimer.IsEnabled) expiryTimer.Start();
        else if (!needsTimer && expiryTimer.IsEnabled) expiryTimer.Stop();
    }

    private void OnCardLoaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Border { DataContext: NoticeEntry entry } card) return;
        entry.Card = card;
        entry.RefreshCardLevel();
        if (!entry.Presented)
        {
            entry.Presented = true;
            if (DesktopVisual.CanAnimate(card) && card.RenderTransform is TranslateTransform transform)
            {
                card.Opacity = 0;
                DesktopVisual.AnimateDouble(transform, "Y", -20, 0, TimeSpan.FromMilliseconds(220));
                DesktopVisual.AnimateDouble(card, "Opacity", 0, 1, TimeSpan.FromMilliseconds(180), () => card.Opacity = 1);
            }
        }
    }

    private void OnMessageTextLoaded(object sender, RoutedEventArgs e)
    {
        if (sender is not TextBlock { DataContext: NoticeEntry entry } text) return;
        entry.MessageElement = text;
        RaiseLiveRegion(text);
    }

    private static void RaiseLiveRegion(TextBlock? text)
    {
        if (text is not null && AutomationPeer.ListenerExists(AutomationEvents.LiveRegionChanged))
            FrameworkElementAutomationPeer.CreatePeerForElement(text)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }

    private void OnCardPointerEntered(object sender, PointerRoutedEventArgs e)
    {
        if (sender is Border { DataContext: NoticeEntry entry }) entry.Hovered = true;
    }

    private void OnCardPointerExited(object sender, PointerRoutedEventArgs e)
    {
        if (sender is Border { DataContext: NoticeEntry entry }) entry.Hovered = false;
    }

    private void OnDismissClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: NoticeEntry entry }) Remove(entry);
    }

    private void RemoveCore(NoticeEntry entry)
    {
        entry.Card = null;
        entry.MessageElement = null;
        items.Remove(entry);
    }

    private void Remove(NoticeEntry entry)
    {
        RemoveCore(entry);
        SyncTimer();
        NoticesChanged?.Invoke(this, EventArgs.Empty);
    }

    internal void Clear()
    {
        if (items.Count == 0) return;
        foreach (var entry in items.ToArray()) RemoveCore(entry);
        SyncTimer();
        NoticesChanged?.Invoke(this, EventArgs.Empty);
    }
}
