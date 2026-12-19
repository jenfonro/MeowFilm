using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

/// <summary>Button busy state: hides the label behind a centered ring while keeping the measured width and enabled visuals.</summary>
public static class DesktopButton
{
    public static readonly DependencyProperty IsBusyProperty = DependencyProperty.RegisterAttached(
        "IsBusy", typeof(bool), typeof(DesktopButton), new PropertyMetadata(false, OnIsBusyChanged));

    public static bool GetIsBusy(DependencyObject element) => (bool)element.GetValue(IsBusyProperty);
    public static void SetIsBusy(DependencyObject element, bool value) => element.SetValue(IsBusyProperty, value);

    private sealed class State
    {
        public bool Hooked;
        public bool Applied;
        public bool PriorHitTestVisible;
        public bool PriorIsTabStop;
        public double PriorOpacity = 1d;
    }

    private static readonly ConditionalWeakTable<Control, State> States = new();

    private static void OnIsBusyChanged(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        if (owner is not Control control) return;
        var state = States.GetValue(control, static _ => new State());
        if (!state.Hooked)
        {
            state.Hooked = true;
            control.Loaded += OnControlLoaded;
            control.RegisterPropertyChangedCallback(Control.TemplateProperty,
                (_, _) => control.DispatcherQueue?.TryEnqueue(() => Apply(control, state)));
        }
        Apply(control, state);
    }

    private static void OnControlLoaded(object sender, RoutedEventArgs args)
    {
        if (sender is Control control && States.TryGetValue(control, out var state))
            Apply(control, state);
    }

    private static void Apply(Control control, State state)
    {
        bool busy = GetIsBusy(control);
        FrameworkElement? presenter = FindNamed<FrameworkElement>(control, "Content")
            ?? FindNamed<FrameworkElement>(control, "StateContent")
            ?? FindNamed<FrameworkElement>(control, "ContentPresenter");
        ProgressRing? ring = FindNamed<ProgressRing>(control, "BusyRing");
        if (busy)
        {
            if (!state.Applied)
            {
                state.Applied = true;
                state.PriorHitTestVisible = control.IsHitTestVisible;
                state.PriorIsTabStop = control.IsTabStop;
                state.PriorOpacity = presenter?.Opacity ?? 1d;
                control.IsHitTestVisible = false;
                control.IsTabStop = false;
            }
            if (presenter is not null) presenter.Opacity = 0;
            if (ring is not null)
            {
                ring.Visibility = Visibility.Visible;
                ring.IsActive = control.IsLoaded;
            }
            return;
        }
        if (state.Applied)
        {
            state.Applied = false;
            control.IsHitTestVisible = state.PriorHitTestVisible;
            control.IsTabStop = state.PriorIsTabStop;
            if (presenter is not null) presenter.Opacity = state.PriorOpacity;
            state.PriorOpacity = 1d;
        }
        if (ring is not null)
        {
            ring.IsActive = false;
            ring.Visibility = Visibility.Collapsed;
        }
    }

    private static T? FindNamed<T>(DependencyObject root, string name) where T : FrameworkElement
    {
        int count = VisualTreeHelper.GetChildrenCount(root);
        for (int index = 0; index < count; index++)
        {
            var child = VisualTreeHelper.GetChild(root, index);
            if (child is T match && string.Equals(match.Name, name, StringComparison.Ordinal)) return match;
            if (FindNamed<T>(child, name) is { } nested) return nested;
        }
        return null;
    }
}
