using System.Numerics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Text;
using Windows.Foundation;

namespace MeowFilm.Desktop;

/// <summary>
/// Unifies dropdown placement, surface chrome, and active-dropdown tracking across all WinUI ComboBox
/// and ShellSearchScope consumers: opens cleanly below the trigger field and aligns width.
/// </summary>
public static class DropdownPlacement
{
    public static readonly DependencyProperty EnabledProperty = DependencyProperty.RegisterAttached(
        "Enabled", typeof(bool), typeof(DropdownPlacement),
        new PropertyMetadata(false, OnEnabledChanged));
    private static readonly DependencyProperty OpenCleanupProperty = DependencyProperty.RegisterAttached(
        "OpenCleanup", typeof(Action), typeof(DropdownPlacement), new PropertyMetadata(null));
    private static readonly DependencyProperty OpenMirrorTextProperty = DependencyProperty.RegisterAttached(
        "OpenMirrorText", typeof(TextBlock), typeof(DropdownPlacement), new PropertyMetadata(null));
    private static readonly DependencyProperty OpenMirrorPresenterProperty = DependencyProperty.RegisterAttached(
        "OpenMirrorPresenter", typeof(ContentPresenter), typeof(DropdownPlacement), new PropertyMetadata(null));
    private static readonly DependencyProperty MountedRegistryProperty = DependencyProperty.RegisterAttached(
        "MountedRegistry", typeof(List<ComboBox>), typeof(DropdownPlacement), new PropertyMetadata(null));
    private static readonly DependencyProperty ActiveScopeProperty = DependencyProperty.RegisterAttached(
        "ActiveScope", typeof(ShellSearchScope), typeof(DropdownPlacement), new PropertyMetadata(null));
    private static readonly DependencyProperty ActiveComboProperty = DependencyProperty.RegisterAttached(
        "ActiveCombo", typeof(ComboBox), typeof(DropdownPlacement), new PropertyMetadata(null));
    private static readonly DependencyProperty ActiveHistoryProperty = DependencyProperty.RegisterAttached(
        "ActiveHistory", typeof(SearchHistoryState), typeof(DropdownPlacement), new PropertyMetadata(null));
    private static readonly string[] LabelPropertyCandidates = ["Label", "Title", "Name", "Text", "DisplayName"];
    private static readonly string[] ValuePropertyCandidates = ["Id", "Key", "Value", "Code"];

    private static readonly List<WeakReference<ComboBox>> mountedComboBoxes = [];
    private static ComboBox? activeComboBox;
    private static ShellSearchScope? activeSearchScope;

    private sealed record SearchHistoryState(FrameworkElement Trigger, FrameworkElement Popup, Func<IReadOnlyList<string>> ItemsProvider);

    public static bool GetEnabled(DependencyObject element) => (bool)element.GetValue(EnabledProperty);
    public static void SetEnabled(DependencyObject element, bool value) => element.SetValue(EnabledProperty, value);

    internal static void NotifySearchScopeOpened(ShellSearchScope scope)
    {
        activeSearchScope = scope;
        if (scope.XamlRoot?.Content is FrameworkElement root)
            root.SetValue(ActiveScopeProperty, scope);
    }

    internal static void NotifySearchScopeClosed(ShellSearchScope scope)
    {
        if (ReferenceEquals(activeSearchScope, scope)) activeSearchScope = null;
        if (scope.XamlRoot?.Content is FrameworkElement root && ReferenceEquals(root.GetValue(ActiveScopeProperty), scope))
            root.ClearValue(ActiveScopeProperty);
    }

    internal static IReadOnlyList<ComboBox> GetMountedComboBoxes(FrameworkElement root) =>
        root.GetValue(MountedRegistryProperty) is List<ComboBox> list ? list : mountedComboBoxes.Select(w => w.TryGetTarget(out var c) ? c : null).OfType<ComboBox>().ToArray();

    internal static ComboBox? ActiveComboBox =>
        activeComboBox is { IsDropDownOpen: true } combo ? combo : mountedComboBoxes.Select(w => w.TryGetTarget(out var c) ? c : null).FirstOrDefault(item => item?.IsDropDownOpen == true);

    internal static ShellSearchScope? ActiveSearchScope =>
        activeSearchScope is { IsLoaded: true, IsEnabled: true, IsDropDownOpen: true } scope &&
        DesktopVisual.IsVisible(scope) ? scope : null;

    internal static void NotifySearchHistoryOpened(FrameworkElement trigger, FrameworkElement popup, Func<IReadOnlyList<string>> itemsProvider)
    {
        if (popup.XamlRoot?.Content is FrameworkElement root)
            root.SetValue(ActiveHistoryProperty, new SearchHistoryState(trigger, popup, itemsProvider));
    }

    internal static void NotifySearchHistoryClosed(FrameworkElement popup)
    {
        if (popup.XamlRoot?.Content is FrameworkElement root &&
            root.GetValue(ActiveHistoryProperty) is SearchHistoryState state &&
            ReferenceEquals(state.Popup, popup))
            root.ClearValue(ActiveHistoryProperty);
    }

    internal static object? DescribeActiveDropdown(FrameworkElement root)
    {
        var combo = root.GetValue(ActiveComboProperty) is ComboBox { IsDropDownOpen: true } rooted
            ? rooted
            : GetMountedComboBoxes(root).FirstOrDefault(item => item.IsDropDownOpen && DesktopVisual.IsVisible(item)) ?? ActiveComboBox;
        if (combo is not null)
            return DescribeComboBox(combo, root);

        var scope = root.GetValue(ActiveScopeProperty) as ShellSearchScope ?? ActiveSearchScope;
        if (scope is { IsLoaded: true, IsEnabled: true, IsDropDownOpen: true } && DesktopVisual.IsVisible(scope))
            return DescribeSearchScope(scope, root);

        if (root.GetValue(ActiveHistoryProperty) is SearchHistoryState history && DesktopVisual.IsVisible(history.Popup))
            return DescribeSearchHistory(history, root);

        return null;
    }

    private static object DescribeSearchHistory(SearchHistoryState state, FrameworkElement root) => new
    {
        open = true,
        kind = "search-history",
        triggerBounds = TryMeasureBounds(state.Trigger, root),
        popupBounds = TryMeasureBounds(state.Popup, root),
        items = state.ItemsProvider().ToArray()
    };

    internal static object DescribeSearchScope(ShellSearchScope scope, FrameworkElement root)
    {
        var triggerBounds = TryMeasureBounds(scope, root);
        object? popupBounds = null;
        if (scope.IsDropDownOpen && scope.XamlRoot is { } xamlRoot)
        {
            foreach (var popup in VisualTreeHelper.GetOpenPopupsForXamlRoot(xamlRoot))
            {
                if (popup.Child is FrameworkElement child && child.ActualWidth > 0 && child.ActualHeight > 0)
                {
                    try
                    {
                        var origin = child.TransformToVisual(root).TransformPoint(new Point(0, 0));
                        popupBounds = new
                        {
                            x = Math.Round(origin.X, 1),
                            y = Math.Round(origin.Y, 1),
                            w = Math.Round(child.ActualWidth, 1),
                            h = Math.Round(child.ActualHeight, 1)
                        };
                        break;
                    }
                    catch { }
                }
            }
        }
        return new
        {
            open = scope.IsDropDownOpen,
            kind = "search-scope",
            name = string.IsNullOrWhiteSpace(scope.Name) ? null : scope.Name,
            automationName = NullIfEmpty(AutomationProperties.GetName(scope)),
            selectedValue = scope.SelectedValue,
            selectedLabel = scope.SelectedItem?.Label,
            selectedIndex = scope.ItemsSource.ToList().FindIndex(item => string.Equals(item.Id, scope.SelectedValue, StringComparison.Ordinal)),
            options = scope.ItemsSource.Select((item, index) => new
            {
                index,
                id = item.Id,
                label = item.Label,
                selected = string.Equals(item.Id, scope.SelectedValue, StringComparison.Ordinal)
            }).ToArray(),
            triggerBounds,
            popupBounds
        };
    }

    private static Popup? GetTemplatePopup(ComboBox combo) =>
        VisualTreeHelper.GetChildrenCount(combo) > 0
            ? (VisualTreeHelper.GetChild(combo, 0) as FrameworkElement)?.FindName("Popup") as Popup
            : null;

    internal static object DescribeComboBox(ComboBox combo, FrameworkElement root)
    {
        var triggerBounds = TryMeasureBounds(combo, root);
        object? popupBounds = null;
        if (combo.IsDropDownOpen && GetTemplatePopup(combo) is { Child: FrameworkElement child } popup)
        {
            double width = child.ActualWidth > 0 ? child.ActualWidth : child.Width;
            double height = child.ActualHeight > 0 ? child.ActualHeight : child.Height;
            try
            {
                var origin = combo.TransformToVisual(root).TransformPoint(new Point(popup.HorizontalOffset, popup.VerticalOffset));
                popupBounds = new
                {
                    x = Math.Round(origin.X, 1),
                    y = Math.Round(origin.Y, 1),
                    w = Math.Round(double.IsNaN(width) ? 0 : width, 1),
                    h = Math.Round(double.IsNaN(height) ? 0 : height, 1)
                };
            }
            catch { }
        }
        var options = new List<object>(combo.Items.Count);
        for (int i = 0; i < combo.Items.Count; i++)
        {
            var item = combo.Items[i];
            options.Add(new
            {
                index = i,
                label = DescribeItemLabel(combo, item),
                value = DescribeItemValue(combo, item),
                selected = i == combo.SelectedIndex
            });
        }
        return new
        {
            open = combo.IsDropDownOpen,
            kind = combo is EqualWidthComboBox ? "equal-width-combobox" : "combobox",
            name = string.IsNullOrWhiteSpace(combo.Name) ? null : combo.Name,
            automationName = NullIfEmpty(AutomationProperties.GetName(combo)),
            selectedIndex = combo.SelectedIndex,
            selectedValue = DescribeItemValue(combo, combo.SelectedItem),
            selectedLabel = DescribeItemLabel(combo, combo.SelectedItem),
            options = options.ToArray(),
            triggerBounds,
            popupBounds
        };
    }

    internal static string? DescribeItemLabel(ComboBox combo, object? item)
    {
        if (item is null) return null;
        if (item is string text) return text;
        if (item is ComboBoxItem cbi) return cbi.Content?.ToString();
        if (!string.IsNullOrWhiteSpace(combo.DisplayMemberPath))
        {
            var prop = item.GetType().GetProperty(combo.DisplayMemberPath);
            if (prop?.GetValue(item)?.ToString() is { } display) return display;
        }
        foreach (string candidate in LabelPropertyCandidates)
        {
            var prop = item.GetType().GetProperty(candidate);
            if (prop?.GetValue(item)?.ToString() is { Length: > 0 } value) return value;
        }
        return item.ToString();
    }

    internal static string? DescribeItemValue(ComboBox combo, object? item)
    {
        if (item is null) return null;
        if (item is string text) return text;
        if (item is ComboBoxItem cbi) return cbi.Tag?.ToString() ?? cbi.Content?.ToString();
        if (!string.IsNullOrWhiteSpace(combo.SelectedValuePath))
        {
            var prop = item.GetType().GetProperty(combo.SelectedValuePath);
            if (prop?.GetValue(item)?.ToString() is { } val) return val;
        }
        foreach (string candidate in ValuePropertyCandidates)
        {
            var prop = item.GetType().GetProperty(candidate);
            if (prop?.GetValue(item)?.ToString() is { Length: > 0 } value) return value;
        }
        return DescribeItemLabel(combo, item);
    }

    private static string? NullIfEmpty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value;

    private static void RegisterCombo(ComboBox combo)
    {
        if (!mountedComboBoxes.Any(w => w.TryGetTarget(out var current) && ReferenceEquals(current, combo))) mountedComboBoxes.Add(new WeakReference<ComboBox>(combo));
        if (combo.XamlRoot?.Content is FrameworkElement root)
        {
            if (root.GetValue(MountedRegistryProperty) is not List<ComboBox> list)
            {
                list = [];
                root.SetValue(MountedRegistryProperty, list);
            }
            if (!list.Contains(combo)) list.Add(combo);
        }
    }

    private static void UnregisterCombo(ComboBox combo)
    {
        mountedComboBoxes.RemoveAll(w => !w.TryGetTarget(out var current) || ReferenceEquals(current, combo));
        if (combo.XamlRoot?.Content is FrameworkElement root &&
            root.GetValue(MountedRegistryProperty) is List<ComboBox> list)
            list.Remove(combo);
    }

    private static void OnEnabledChanged(DependencyObject sender, DependencyPropertyChangedEventArgs args)
    {
        if (sender is not ComboBox combo) return;
        if ((bool)args.NewValue)
        {
            combo.Loaded -= OnLoaded;
            combo.Loaded += OnLoaded;
            combo.DropDownOpened -= OnDropDownOpened;
            combo.DropDownOpened += OnDropDownOpened;
            combo.DropDownClosed -= OnDropDownClosed;
            combo.DropDownClosed += OnDropDownClosed;
            combo.SizeChanged -= OnSizeChanged;
            combo.SizeChanged += OnSizeChanged;
            combo.Unloaded -= OnUnloaded;
            combo.Unloaded += OnUnloaded;
            if (combo.IsLoaded) ConfigurePopupBeforeOpen(combo);
        }
        else
        {
            combo.Loaded -= OnLoaded;
            combo.DropDownOpened -= OnDropDownOpened;
            combo.DropDownClosed -= OnDropDownClosed;
            combo.SizeChanged -= OnSizeChanged;
            combo.Unloaded -= OnUnloaded;
            DetachOpenSubscriptions(combo);
            ClearActiveCombo(combo);
            UnregisterCombo(combo);
        }
    }

    private static void OnLoaded(object sender, RoutedEventArgs args)
    {
        if (sender is ComboBox combo)
        {
            RegisterCombo(combo);
            ConfigurePopupBeforeOpen(combo);
        }
    }

    private static void ConfigurePopupBeforeOpen(ComboBox combo)
    {
        if (GetTemplatePopup(combo) is { IsOpen: false } popup)
            popup.ShouldConstrainToRootBounds = true;
    }

    private static void OnUnloaded(object sender, RoutedEventArgs args)
    {
        if (sender is ComboBox combo && !combo.IsLoaded)
        {
            DetachOpenSubscriptions(combo);
            HideOpenTriggerMirror(combo);
            ClearActiveCombo(combo);
            UnregisterCombo(combo);
        }
    }

    private static void OnDropDownClosed(object? sender, object args)
    {
        if (sender is ComboBox combo)
        {
            DetachOpenSubscriptions(combo);
            HideOpenTriggerMirror(combo);
            ClearActiveCombo(combo);
        }
    }

    private static void DetachOpenSubscriptions(ComboBox combo)
    {
        if (combo.GetValue(OpenCleanupProperty) is Action cleanup)
        {
            combo.ClearValue(OpenCleanupProperty);
            cleanup();
        }
        HideOpenTriggerMirror(combo);
    }

    private static void ClearActiveCombo(ComboBox combo)
    {
        if (ReferenceEquals(activeComboBox, combo)) activeComboBox = null;
        if (combo.XamlRoot?.Content is FrameworkElement root && ReferenceEquals(root.GetValue(ActiveComboProperty), combo))
            root.ClearValue(ActiveComboProperty);
    }

    private static void OnSizeChanged(object sender, SizeChangedEventArgs args)
    {
        if (sender is ComboBox { IsDropDownOpen: true } combo)
            PositionPopup(combo);
    }

    private static void OnDropDownOpened(object? sender, object args)
    {
        if (sender is not ComboBox combo) return;
        DetachOpenSubscriptions(combo);
        RegisterCombo(combo);
        activeComboBox = combo;
        if (combo.XamlRoot?.Content is FrameworkElement root)
            root.SetValue(ActiveComboProperty, combo);
        var popup = GetTemplatePopup(combo);
        combo.SelectionChanged += OnOpenSelectionChanged;
        void OnOpenSelectionChanged(object _, SelectionChangedEventArgs __) => SyncOpenTriggerMirror(combo);
        void CleanupSelection() => combo.SelectionChanged -= OnOpenSelectionChanged;
        Action? popupCleanup = null;
        if (popup is not null)
        {
            ApplyMenuChrome(combo, popup);
            var menuChild = popup.Child as FrameworkElement;
            void ChildSized(object _, SizeChangedEventArgs __) { if (combo.IsDropDownOpen) { PositionPopup(combo, popup); SyncOpenTriggerMirror(combo); } }
            void Cleanup()
            {
                popup.Closed -= OnPopupClosed;
                if (menuChild is not null) menuChild.SizeChanged -= ChildSized;
            }
            popupCleanup = Cleanup;
            void OnPopupClosed(object? _, object __) => DetachOpenSubscriptions(combo);
            popup.Closed += OnPopupClosed;
            if (menuChild is not null) menuChild.SizeChanged += ChildSized;
        }
        combo.SetValue(OpenCleanupProperty, (Action)(() => { CleanupSelection(); popupCleanup?.Invoke(); HideOpenTriggerMirror(combo); }));
        SyncOpenTriggerMirror(combo);
        PositionPopup(combo, popup);
        combo.DispatcherQueue?.TryEnqueue(() =>
        {
            if (combo.IsLoaded && combo.IsDropDownOpen) { PositionPopup(combo, popup); SyncOpenTriggerMirror(combo); }
        });
    }

    private static void SyncOpenTriggerMirror(ComboBox combo)
    {
        if (combo.IsEditable || !combo.IsDropDownOpen || combo.SelectedItem is null)
        {
            HideOpenTriggerMirror(combo);
            return;
        }
        ContentPresenter? presenter = VisualTreeHelper.GetChildrenCount(combo) > 0
            ? (VisualTreeHelper.GetChild(combo, 0) as FrameworkElement)?.FindName("ContentPresenter") as ContentPresenter
            : null;
        string? label = DescribeItemLabel(combo, combo.SelectedItem);
        if (presenter?.Parent is not Grid parent || string.IsNullOrEmpty(label))
        {
            HideOpenTriggerMirror(combo);
            return;
        }
        var mirror = combo.GetValue(OpenMirrorTextProperty) as TextBlock;
        if (mirror is null)
        {
            mirror = new TextBlock { IsHitTestVisible = false, TextTrimming = TextTrimming.CharacterEllipsis, FontWeight = FontWeights.Normal };
            combo.SetValue(OpenMirrorTextProperty, mirror);
            parent.Children.Add(mirror);
        }
        else if (!ReferenceEquals(mirror.Parent, parent))
        {
            if (mirror.Parent is Panel oldParent) oldParent.Children.Remove(mirror);
            parent.Children.Add(mirror);
        }
        if (combo.GetValue(OpenMirrorPresenterProperty) is ContentPresenter previous && !ReferenceEquals(previous, presenter))
            previous.Opacity = 1;
        combo.SetValue(OpenMirrorPresenterProperty, presenter);
        presenter.Opacity = 0;
        mirror.Text = label;
        mirror.Margin = presenter.Margin;
        mirror.Padding = presenter.Padding;
        mirror.HorizontalAlignment = presenter.HorizontalAlignment;
        mirror.VerticalAlignment = presenter.VerticalAlignment == VerticalAlignment.Stretch
            ? combo.VerticalContentAlignment : presenter.VerticalAlignment;
        mirror.FontFamily = combo.FontFamily;
        mirror.FontSize = combo.FontSize;
        mirror.Foreground = combo.Foreground;
        Grid.SetRow(mirror, Grid.GetRow(presenter));
        Grid.SetColumn(mirror, Grid.GetColumn(presenter));
        mirror.Visibility = Visibility.Visible;
    }

    private static void HideOpenTriggerMirror(ComboBox combo)
    {
        if (combo.GetValue(OpenMirrorTextProperty) is TextBlock mirror)
            mirror.Visibility = Visibility.Collapsed;
        if (combo.GetValue(OpenMirrorPresenterProperty) is ContentPresenter presenter)
        {
            combo.ClearValue(OpenMirrorPresenterProperty);
            presenter.Opacity = 1;
        }
    }

    private static void ApplyMenuChrome(ComboBox combo, Popup popup)
    {
        if (popup.Child is not Border border) return;
        if (DesktopVisual.Resource(combo, "MeowFilm.Brush.FloatingSurface") is Brush surfaceBrush)
            border.Background = surfaceBrush;
        if (DesktopVisual.Resource(combo, "MeowFilm.Brush.Border") is Brush borderBrush)
            border.BorderBrush = borderBrush;
        border.CornerRadius = new CornerRadius(8);
    }

    private static void PositionPopup(ComboBox combo, Popup? knownPopup = null)
    {
        if (!combo.IsLoaded || combo.ActualWidth <= 0 || combo.ActualHeight <= 0) return;
        var popup = knownPopup ?? GetTemplatePopup(combo);
        if (popup is null) return;

        if (!popup.IsOpen) popup.ShouldConstrainToRootBounds = true;
        if (popup.Child is FrameworkElement menu)
        {
            if (menu.MinWidth != combo.ActualWidth) menu.MinWidth = combo.ActualWidth;
            if (combo is EqualWidthComboBox)
            {
                if (menu.MaxWidth != combo.ActualWidth) menu.MaxWidth = combo.ActualWidth;
                if (menu.Width != combo.ActualWidth) menu.Width = combo.ActualWidth;
            }
            // WinUI ComboBox shifts PopupBorder via RenderTransform / Translation to align selected item over trigger.
            if (menu.RenderTransform is TranslateTransform transform && transform.Y != 0)
                transform.Y = 0;
            else if (menu.RenderTransform is CompositeTransform composite && composite.TranslateY != 0)
                composite.TranslateY = 0;
            if (menu.Translation.Y != 0)
                menu.Translation = new Vector3(menu.Translation.X, 0, menu.Translation.Z);
        }

        double gap = 4;
        double belowOffset = combo.ActualHeight + gap;
        double verticalOffset = belowOffset;

        if (combo.XamlRoot is { Content: UIElement rootContent } root && popup.Child is FrameworkElement content)
        {
            try
            {
                double menuHeight = content.ActualHeight > 0 ? content.ActualHeight : Math.Min(combo.MaxDropDownHeight, 260);
                var origin = combo.TransformToVisual(rootContent).TransformPoint(new Point(0, 0));
                double availableBelow = root.Size.Height - (origin.Y + combo.ActualHeight);
                if (availableBelow < Math.Min(menuHeight + gap, 140) && origin.Y > availableBelow)
                    verticalOffset = -(menuHeight + gap);
            }
            catch { return; }
        }

        if (Math.Abs(popup.HorizontalOffset) > 0.5) popup.HorizontalOffset = 0;
        if (Math.Abs(popup.VerticalOffset - verticalOffset) > 0.5) popup.VerticalOffset = verticalOffset;
    }

    private static object? TryMeasureBounds(FrameworkElement element, FrameworkElement root)
    {
        if (!element.IsLoaded) return null;
        try
        {
            var pt = element.TransformToVisual(root).TransformPoint(new Point(0, 0));
            return new
            {
                x = Math.Round(pt.X, 1),
                y = Math.Round(pt.Y, 1),
                w = Math.Round(element.ActualWidth, 1),
                h = Math.Round(element.ActualHeight, 1)
            };
        }
        catch { return null; }
    }
}
