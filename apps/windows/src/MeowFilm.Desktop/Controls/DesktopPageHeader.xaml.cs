using System.Collections.ObjectModel;
using System.ComponentModel;
using MeowFilm.Core.Debug;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

internal sealed record DesktopHeaderActionItem(object Presentation, DesktopHeaderAction Action) : INotifyPropertyChanged
{
    private bool isEnabled = Action.IsEnabled;

    public string Label => Action.Label;
    public string AutomationName => Action.AutomationName;
    public string Glyph => Action.Glyph ?? "";
    public bool HasGlyph => !string.IsNullOrEmpty(Action.Glyph);
    public bool IsEnabled => isEnabled;
    public event PropertyChangedEventHandler? PropertyChanged;

    public void RefreshEnabled()
    {
        var enabled = Action.IsEnabled;
        if (isEnabled == enabled) return;
        isEnabled = enabled;
        PropertyChanged?.Invoke(this, new(nameof(IsEnabled)));
    }
}

/// <summary>Owns contribution layout, source subscriptions and the lifetime of mounted header actions.</summary>
public partial class DesktopPageHeader : UserControl
{
    private sealed record Presentation(IDesktopHeaderSource? Source, DesktopHeaderContribution Fallback,
        string? HeadingFallback, IReadOnlyList<DesktopHeaderAction> AdditionalActions);

    public static readonly DependencyProperty NavigationProperty = DependencyProperty.Register(
        nameof(Navigation), typeof(FrameworkElement), typeof(DesktopPageHeader), new PropertyMetadata(null, SlotsChanged));
    public static readonly DependencyProperty CenterProperty = DependencyProperty.Register(
        nameof(Center), typeof(FrameworkElement), typeof(DesktopPageHeader), new PropertyMetadata(null, SlotsChanged));

    private readonly ObservableCollection<DesktopHeaderActionItem> actions = [];
    private Presentation? presentation;
    private EventHandler? headerChanged;
    private CancellationTokenSource? lifetime;
    private readonly HashSet<Task> inFlightActions = [];

    public DesktopPageHeader()
    {
        InitializeComponent();
        HeaderActions.ItemsSource = actions;
        LeadingSlot.SizeChanged += OnInteractiveSlotSizeChanged;
        TrailingSlot.SizeChanged += OnInteractiveSlotSizeChanged;
        HeaderActions.SizeChanged += OnInteractiveSlotSizeChanged;
        Loaded += (_, _) =>
        {
            if (presentation is null || lifetime is not null) return;
            try { StartPresentation(); Refresh(); }
            catch (Exception) { OperationFailed?.Invoke(this, EventArgs.Empty); }
        };
        Unloaded += (_, _) => { if (!IsLoaded) ReleasePresentation(); };
    }

    private void OnInteractiveSlotSizeChanged(object sender, SizeChangedEventArgs args) =>
        InteractiveRegionsChanged?.Invoke(this, EventArgs.Empty);

    private static void SlotsChanged(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        var header = (DesktopPageHeader)owner;
        if (header.NavigationSlot is not null) header.NavigationSlot.Content = header.Navigation;
        if (header.CenterSlot is not null) header.CenterSlot.Content = header.Center;
    }

    public FrameworkElement? Navigation
    {
        get => (FrameworkElement?)GetValue(NavigationProperty);
        set => SetValue(NavigationProperty, value);
    }
    public FrameworkElement? Center
    {
        get => (FrameworkElement?)GetValue(CenterProperty);
        set => SetValue(CenterProperty, value);
    }

    public DesktopHeaderContribution? Contribution { get; private set; }
    public event EventHandler? ContributionChanged;
    internal event EventHandler? InteractiveRegionsChanged;
    public event EventHandler? ActionCancelled;
    public event EventHandler? OperationFailed;
    internal IEnumerable<FrameworkElement> CaptionInteractiveRegions
    {
        get
        {
            if (LeadingSlot.Content is FrameworkElement leading) yield return leading;
            if (TrailingSlot.Content is FrameworkElement trailing) yield return trailing;
            if (actions.Count > 0) yield return HeaderActions;
        }
    }

    /// <summary>
    /// A heading fallback opts into the leading title layout. Existing slots follow that title;
    /// ordinary contributions remain trailing unless their SlotPlacement explicitly selects a side.
    /// Navigation remains mounted across presentations and never belongs to an action lifetime.
    /// </summary>
    public void Present(IDesktopHeaderSource? source, DesktopHeaderContribution fallback,
        string? headingFallback = null, IReadOnlyList<DesktopHeaderAction>? additionalActions = null)
    {
        if (!DispatcherQueue.HasThreadAccess) throw new InvalidOperationException("DESKTOP_HEADER_THREAD");
        ArgumentNullException.ThrowIfNull(fallback);
        if (!ReferenceEquals(presentation?.Source, source)) ReleasePresentation();
        presentation = new(source, fallback, headingFallback, additionalActions ?? []);
        if (lifetime is null) StartPresentation();
        Refresh();
    }

    public void Retire()
    {
        if (!DispatcherQueue.HasThreadAccess) throw new InvalidOperationException("DESKTOP_HEADER_THREAD");
        ReleasePresentation();
        presentation = null;
    }

    private void StartPresentation()
    {
        lifetime = new CancellationTokenSource();
        if (presentation?.Source is not { } source) return;
        var activeLifetime = lifetime;
        headerChanged = (_, _) =>
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!ReferenceEquals(lifetime, activeLifetime) || !ReferenceEquals(presentation?.Source, source)) return;
                try { Refresh(); }
                catch (Exception) { OperationFailed?.Invoke(this, EventArgs.Empty); }
            });
        };
        source.HeaderChanged += headerChanged;
    }

    private void Refresh()
    {
        if (presentation is not { } current || lifetime is null) return;
        var contribution = current.Source?.Header ?? current.Fallback;
        var leading = contribution.SlotPlacement == DesktopHeaderSlotPlacement.Leading ||
            contribution.SlotPlacement == DesktopHeaderSlotPlacement.Automatic && current.HeadingFallback is not null;
        var slotHost = leading ? LeadingSlot : TrailingSlot;
        var otherHost = leading ? TrailingSlot : LeadingSlot;
        ClearSlot(otherHost);
        otherHost.Visibility = Visibility.Collapsed;
        var slot = contribution.Slot;
        if (!ReferenceEquals(slotHost.Content, slot))
        {
            ClearSlot(slotHost);
            if (slot is not null && (!slot.DispatcherQueue.HasThreadAccess || VisualTreeHelper.GetParent(slot) is not null))
                throw new InvalidOperationException("DESKTOP_HEADER_SLOT_ATTACHED");
            if (slot is not null) slot.Loaded += Slot_Loaded;
            slotHost.Content = slot;
        }
        slotHost.Visibility = slot is null ? Visibility.Collapsed : Visibility.Visible;
        Heading.Text = string.IsNullOrWhiteSpace(contribution.Title) ? current.HeadingFallback ?? "" : contribution.Title;
        Heading.Visibility = current.HeadingFallback is null ? Visibility.Collapsed : Visibility.Visible;
        var sourceActions = contribution.HeaderActions;
        var additionalActions = current.AdditionalActions;
        var sameActions = actions.Count == sourceActions.Count + additionalActions.Count;
        for (var index = 0; sameActions && index < actions.Count; index++)
        {
            var action = index < sourceActions.Count ? sourceActions[index] : additionalActions[index - sourceActions.Count];
            sameActions = ReferenceEquals(actions[index].Presentation, current) && ReferenceEquals(actions[index].Action, action);
        }
        if (sameActions)
        {
            foreach (var item in actions) item.RefreshEnabled();
        }
        else
        {
            actions.Clear();
            foreach (var action in sourceActions)
                actions.Add(new(current, action));
            foreach (var action in additionalActions)
                actions.Add(new(current, action));
        }
        TrailingHeader.Visibility = !leading && slot is not null || actions.Count > 0
            ? Visibility.Visible : Visibility.Collapsed;
        Contribution = contribution;
        ContributionChanged?.Invoke(this, EventArgs.Empty);
        HeaderLayout.InvalidateMeasure();
        InteractiveRegionsChanged?.Invoke(this, EventArgs.Empty);
    }

    private void ReleasePresentation()
    {
        if (presentation?.Source is { } source && headerChanged is not null)
            source.HeaderChanged -= headerChanged;
        headerChanged = null;
        var previous = lifetime;
        lifetime = null;
        actions.Clear();
        ClearSlot(LeadingSlot);
        ClearSlot(TrailingSlot);
        LeadingSlot.Visibility = TrailingSlot.Visibility = TrailingHeader.Visibility = Heading.Visibility = Visibility.Collapsed;
        Contribution = null;
        if (previous is not null)
        {
            try { previous.Cancel(); }
            catch (Exception) { /* Contributor cancellation failures cannot reopen a retired presentation. */ }
            finally
            {
                if (inFlightActions.Count == 0) previous.Dispose();
                else _ = Task.WhenAll(inFlightActions).ContinueWith(_ => previous.Dispose(), TaskScheduler.Default);
            }
        }
    }

    private void Slot_Loaded(object sender, RoutedEventArgs args) =>
        InteractiveRegionsChanged?.Invoke(this, EventArgs.Empty);

    private void ClearSlot(ContentControl host)
    {
        if (host.Content is not FrameworkElement slot) return;
        slot.Loaded -= Slot_Loaded;
        host.Content = null;
    }

    internal async Task<object> InvokeDebugActionAsync(string? id, string? label, int? index)
    {
        if (!IsEnabled || TrailingHeader.Visibility != Visibility.Visible || lifetime is not { } current ||
            presentation is null || actions.Count == 0)
            throw DebugApiException.InvalidState("No active header actions.");
        var item = index is { } at ? at >= 0 && at < actions.Count ? actions[at] : null
            : id is not null ? actions.FirstOrDefault(item => string.Equals(item.Action.Id, id, StringComparison.OrdinalIgnoreCase))
            : label is not null ? actions.FirstOrDefault(item =>
                string.Equals(item.Action.Label, label, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(item.Action.AutomationName, label, StringComparison.OrdinalIgnoreCase))
            : actions.Count == 1 ? actions[0] : null;
        if (item is null) throw DebugApiException.NotFound("Header action not found.");
        if (!ReferenceEquals(presentation, item.Presentation) || !actions.Any(action => ReferenceEquals(action, item)) ||
            !item.Action.IsEnabled)
            throw DebugApiException.InvalidState("Header action is not enabled or mounted.");
        var token = current.Token;
        try
        {
            await item.Action.ExecuteAsync(token);
            token.ThrowIfCancellationRequested();
        }
        catch (OperationCanceledException)
        {
            if (IsCurrent()) ActionCancelled?.Invoke(this, EventArgs.Empty);
            throw;
        }
        catch (Exception)
        {
            if (IsCurrent()) OperationFailed?.Invoke(this, EventArgs.Empty);
            throw;
        }
        finally
        {
            if (IsCurrent())
            {
                try { Refresh(); }
                catch (Exception)
                {
                    OperationFailed?.Invoke(this, EventArgs.Empty);
                    throw;
                }
            }
        }
        return new { invoked = true, id = item.Action.Id, label = item.Action.Label };

        bool IsCurrent() => ReferenceEquals(lifetime, current) && ReferenceEquals(presentation, item.Presentation);
    }

    private async void OnActionClick(object sender, RoutedEventArgs e)
    {
        if (!IsEnabled || sender is not Button { Tag: DesktopHeaderActionItem item } ||
            lifetime is not { } current || !ReferenceEquals(presentation, item.Presentation) ||
            !actions.Any(action => ReferenceEquals(action, item))) return;
        var token = current.Token;
        try
        {
            if (!item.Action.IsEnabled) return;
            await item.Action.ExecuteAsync(token);
            token.ThrowIfCancellationRequested();
        }
        catch (OperationCanceledException)
        {
            if (IsCurrent()) ActionCancelled?.Invoke(this, EventArgs.Empty);
        }
        catch (Exception)
        {
            if (IsCurrent()) OperationFailed?.Invoke(this, EventArgs.Empty);
        }
        finally
        {
            if (IsCurrent())
            {
                try { Refresh(); }
                catch (Exception) { OperationFailed?.Invoke(this, EventArgs.Empty); }
            }
        }

        bool IsCurrent() => ReferenceEquals(lifetime, current) && ReferenceEquals(presentation, item.Presentation);
    }
}
