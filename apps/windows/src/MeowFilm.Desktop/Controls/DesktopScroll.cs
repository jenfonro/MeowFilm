using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
namespace MeowFilm.Desktop;
public static class DesktopScroll
{
    public static readonly DependencyProperty IdleAutoHideProperty = DependencyProperty.RegisterAttached("IdleAutoHide", typeof(bool), typeof(DesktopScroll), new PropertyMetadata(false, OnChanged));
    private static readonly DependencyProperty StateProperty = DependencyProperty.RegisterAttached("State", typeof(State), typeof(DesktopScroll), new PropertyMetadata(null));
    public static void SetIdleAutoHide(DependencyObject o, bool v) => o.SetValue(IdleAutoHideProperty, v);
    public static bool GetIdleAutoHide(DependencyObject o) => (bool)o.GetValue(IdleAutoHideProperty);
    private sealed class State(ScrollViewer viewer)
    {
        public readonly DispatcherQueueTimer Timer = viewer.DispatcherQueue.CreateTimer();
        public bool Attached;
    }
    private static void OnChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is not ScrollViewer viewer)
        {
            if (d is FrameworkElement element && (bool)e.NewValue)
            {
                element.Loaded += AttachDescendant;
                if (element.IsLoaded) AttachDescendant(element, new RoutedEventArgs());
            }
            return;
        }
        if ((bool)e.NewValue)
        {
            var state = new State(viewer); viewer.SetValue(StateProperty, state); state.Timer.Interval = TimeSpan.FromMilliseconds(1400); state.Timer.Tick += (_, _) => SetBarsVisible(viewer, false);
            viewer.Loaded += OnLoaded; viewer.ViewChanged += OnViewChanged; viewer.PointerMoved += OnPointerActivity; viewer.PointerWheelChanged += OnPointerWheel; state.Attached = true;
            if (viewer.IsLoaded) SetBarsVisible(viewer, true);
        }
        else if (viewer.GetValue(StateProperty) is State state)
        {
            state.Timer.Stop(); viewer.Loaded -= OnLoaded; viewer.ViewChanged -= OnViewChanged; viewer.PointerMoved -= OnPointerActivity; viewer.PointerWheelChanged -= OnPointerWheel; viewer.ClearValue(StateProperty); SetBarsVisible(viewer, true);
        }
    }
    private static void AttachDescendant(object sender, RoutedEventArgs e)
    {
        if (sender is not DependencyObject root) return;
        var viewer = FindScrollViewer(root);
        if (viewer is not null) SetIdleAutoHide(viewer, true);
    }
    private static ScrollViewer? FindScrollViewer(DependencyObject root)
    {
        if (root is ScrollViewer viewer) return viewer;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            if (FindScrollViewer(VisualTreeHelper.GetChild(root, i)) is { } found) return found;
        return null;
    }
    private static void OnLoaded(object sender, RoutedEventArgs e) { if (sender is ScrollViewer v) Activity(v); }
    private static void OnViewChanged(object? sender, ScrollViewerViewChangedEventArgs e) { if (sender is ScrollViewer v) Activity(v); }
    private static void OnPointerActivity(object sender, PointerRoutedEventArgs e) { if (sender is ScrollViewer v) Activity(v); }
    private static void OnPointerWheel(object sender, PointerRoutedEventArgs e) { if (sender is ScrollViewer v) Activity(v); }
    private static void Activity(ScrollViewer viewer) { if (viewer.GetValue(StateProperty) is not State state) return; SetBarsVisible(viewer, true); state.Timer.Stop(); state.Timer.Start(); }
    private static void SetBarsVisible(ScrollViewer viewer, bool visible)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(viewer); i++) SetBarsVisible(VisualTreeHelper.GetChild(viewer, i), visible);
    }
    private static void SetBarsVisible(DependencyObject node, bool visible)
    {
        if (node is ScrollBar bar) bar.Opacity = visible ? 1 : 0;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(node); i++) SetBarsVisible(VisualTreeHelper.GetChild(node, i), visible);
    }
}
