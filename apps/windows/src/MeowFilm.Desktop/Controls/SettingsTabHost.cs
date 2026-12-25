using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace MeowFilm.Desktop;

/// <summary>One sliding underline for the direct radio buttons of a horizontal settings panel.</summary>
public sealed class SettingsTabHost : Grid
{
    private readonly Border indicator = new()
    {
        Height = 2, CornerRadius = new CornerRadius(1),
        HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom,
        IsHitTestVisible = false, Visibility = Visibility.Collapsed
    };
    private Panel? tabsHost, observedHost;
    private RadioButton[] tabs = [];
    private Visual? visual;
    private IDisposable? themeObservation, visibilityObservation;
    private bool positioned, wasVisible, selectionQueued, layoutQueued;
    private double currentX, currentWidth;

    public Panel? TabsHost
    {
        get => tabsHost ?? Children.OfType<Panel>().FirstOrDefault();
        set
        {
            if (value is not null && !IsDescendantPanel(value))
                throw new ArgumentException("TabsHost must be a descendant panel.", nameof(value));
            tabsHost = value; RefreshTabs();
        }
    }

    private bool IsDescendantPanel(Panel candidate)
    {
        HashSet<DependencyObject> visited = new(ReferenceEqualityComparer.Instance) { this };

        bool Visit(DependencyObject child) =>
            ReferenceEquals(child, candidate) || (visited.Add(child) && Walk(child));

        bool Walk(DependencyObject node)
        {
            if (node is Panel panel)
            {
                foreach (var child in panel.Children)
                    if (Visit(child)) return true;
            }
            if (node is Border { Child: { } borderChild } && Visit(borderChild)) return true;
            if (node is ContentControl { Content: UIElement contentChild } && Visit(contentChild)) return true;
            if (node is ContentPresenter { Content: UIElement presenterChild } && Visit(presenterChild)) return true;
            if (node is ScrollViewer { Content: UIElement scrollChild } && Visit(scrollChild)) return true;
            if (node is Viewbox { Child: { } viewboxChild } && Visit(viewboxChild)) return true;
            if (IsLoaded)
            {
                int count = VisualTreeHelper.GetChildrenCount(node);
                for (int i = 0; i < count; i++)
                    if (Visit(VisualTreeHelper.GetChild(node, i))) return true;
            }
            return false;
        }

        return Walk(this);
    }

    public SettingsTabHost()
    {
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    private void OnLoaded(object sender, RoutedEventArgs args)
    {
        if (visual is not null) { RefreshTabs(); return; }
        ElementCompositionPreview.SetIsTranslationEnabled(indicator, true);
        Children.Add(indicator);
        visual = ElementCompositionPreview.GetElementVisual(indicator);
        visual.Properties.InsertVector3("Translation", Vector3.Zero);
        SizeChanged += OnSizeChanged;
        themeObservation = DesktopTheme.Observe(this, RefreshBrush);
        visibilityObservation = DesktopVisual.ObserveVisibility(this, OnVisibilityChanged);
        RefreshTabs();
    }

    private void OnUnloaded(object sender, RoutedEventArgs args)
    {
        if (IsLoaded) return;
        StopAnimation();
        themeObservation?.Dispose(); themeObservation = null;
        visibilityObservation?.Dispose(); visibilityObservation = null;
        SizeChanged -= OnSizeChanged;
        DetachTabs();
        Children.Remove(indicator);
        visual = null;
        positioned = wasVisible = selectionQueued = layoutQueued = false;
    }

    public void RefreshTabs()
    {
        if (visual is null) return;
        DetachTabs();
        observedHost = TabsHost;
        if (observedHost is not null)
        {
            observedHost.SizeChanged += OnSizeChanged;
            tabs = observedHost.Children.OfType<RadioButton>().ToArray();
            foreach (var tab in tabs)
            {
                tab.Checked += OnTabChanged;
                tab.Unchecked += OnTabChanged;
                tab.SizeChanged += OnSizeChanged;
            }
        }
        UpdateIndicator(animate: false);
    }

    private void DetachTabs()
    {
        if (observedHost is not null) observedHost.SizeChanged -= OnSizeChanged;
        observedHost = null;
        foreach (var tab in tabs)
        {
            tab.Checked -= OnTabChanged;
            tab.Unchecked -= OnTabChanged;
            tab.SizeChanged -= OnSizeChanged;
        }
        tabs = [];
    }

    private void RefreshBrush() => indicator.Background = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Accent");

    private void OnVisibilityChanged(bool visible)
    {
        if (!visible) StopAnimation();
        else if (!wasVisible) UpdateIndicator(animate: false);
        wasVisible = visible;
    }

    private void OnSizeChanged(object sender, SizeChangedEventArgs args) => UpdateIndicator(animate: false);

    private void OnTabChanged(object sender, RoutedEventArgs args)
    {
        // Read the group once after the paired Unchecked and Checked notifications.
        if (selectionQueued) return;
        selectionQueued = DispatcherQueue.TryEnqueue(() =>
        {
            selectionQueued = false;
            UpdateIndicator(animate: true);
        });
    }

    private void UpdateIndicator(bool animate)
    {
        if (!IsLoaded || visual is null) return;
        var selected = tabs.FirstOrDefault(tab => tab.IsChecked == true && tab.Visibility == Visibility.Visible && tab.ActualWidth > 0);
        if (selected is null)
        {
            StopAnimation();
            indicator.Visibility = Visibility.Collapsed;
            positioned = false;
            if (!layoutQueued && tabs.Any(tab => tab.IsChecked == true && tab.Visibility == Visibility.Visible && tab.ActualWidth <= 0))
                layoutQueued = DispatcherQueue.TryEnqueue(() =>
                {
                    layoutQueued = false;
                    UpdateIndicator(animate: false);
                });
            return;
        }

        double targetX = selected.TransformToVisual(this).TransformPoint(new Point(0, 0)).X;
        double targetWidth = selected.ActualWidth;
        if (positioned && Math.Abs(targetX - currentX) < 0.5 && Math.Abs(targetWidth - currentWidth) < 0.5) return;
        indicator.Visibility = Visibility.Visible;
        indicator.Width = targetWidth;
        if (!animate || !positioned || !wasVisible || !DesktopVisual.CanAnimate(this) ||
            (Math.Abs(targetX - currentX) < 0.5 && Math.Abs(targetWidth - currentWidth) < 0.5))
        {
            StopAnimation();
            visual.Properties.InsertVector3("Translation", new Vector3((float)targetX, 0f, 0f));
            visual.Scale = Vector3.One;
        }
        else
        {
            visual.Properties.InsertVector3("Translation", new Vector3((float)targetX, 0f, 0f));
            visual.Scale = Vector3.One;
            visual.CenterPoint = Vector3.Zero;
            var easing = visual.Compositor.CreateCubicBezierEasingFunction(new Vector2(0.2f, 0f), new Vector2(0f, 1f));
            var offset = visual.Compositor.CreateScalarKeyFrameAnimation();
            offset.Duration = TimeSpan.FromMilliseconds(180);
            offset.InsertKeyFrame(0f, (float)currentX);
            offset.InsertKeyFrame(1f, (float)targetX, easing);
            visual.StartAnimation("Translation.X", offset);
            var scale = visual.Compositor.CreateScalarKeyFrameAnimation();
            scale.Duration = TimeSpan.FromMilliseconds(180);
            scale.InsertKeyFrame(0f, (float)(currentWidth / targetWidth));
            scale.InsertKeyFrame(1f, 1f, easing);
            visual.StartAnimation("Scale.X", scale);
        }
        currentX = targetX;
        currentWidth = targetWidth;
        positioned = true;
    }

    private void StopAnimation()
    {
        visual?.StopAnimation("Translation.X");
        visual?.StopAnimation("Scale.X");
    }
}
