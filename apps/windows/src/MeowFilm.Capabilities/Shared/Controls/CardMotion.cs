using MeowFilm.Capabilities;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Hosting;
using System.Numerics;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

// One local hover/focus progress value; it does not change content or playback state.
public sealed class CardMotion : DependencyObject
{
    public static readonly DependencyProperty EnabledProperty = DependencyProperty.RegisterAttached("Enabled", typeof(bool), typeof(CardMotion),
        new PropertyMetadata(false, EnabledChanged));
    public static readonly DependencyProperty HostProperty = DependencyProperty.RegisterAttached("Host", typeof(FrameworkElement), typeof(CardMotion),
        new PropertyMetadata(null, HostChanged));
    public static readonly DependencyProperty ProgressProperty = DependencyProperty.RegisterAttached("Progress", typeof(double), typeof(CardMotion), new PropertyMetadata(0d));
    public static readonly DependencyProperty HoverScaleProperty = DependencyProperty.RegisterAttached("HoverScale", typeof(double), typeof(CardMotion),
        new PropertyMetadata(0d, TargetPropertyChanged));
    public static readonly DependencyProperty HoverOpacityProperty = DependencyProperty.RegisterAttached("HoverOpacity", typeof(bool), typeof(CardMotion),
        new PropertyMetadata(false, TargetPropertyChanged));
    public static readonly DependencyProperty HoverHitTestProperty = DependencyProperty.RegisterAttached("HoverHitTest", typeof(bool), typeof(CardMotion),
        new PropertyMetadata(false, TargetPropertyChanged));
    public static readonly DependencyProperty HoverVisibilityProperty = DependencyProperty.RegisterAttached("HoverVisibility", typeof(bool), typeof(CardMotion),
        new PropertyMetadata(false, TargetPropertyChanged));
    public static readonly DependencyProperty KeepVisibleProperty = DependencyProperty.RegisterAttached("KeepVisible", typeof(bool), typeof(CardMotion),
        new PropertyMetadata(false, TargetPropertyChanged));

    private static readonly DependencyProperty MotionStateProperty = DependencyProperty.RegisterAttached("MotionState", typeof(Motion), typeof(CardMotion), new PropertyMetadata(null));
    private static readonly DependencyProperty TargetRegistrationProperty = DependencyProperty.RegisterAttached("TargetRegistration", typeof(TargetRegistration), typeof(CardMotion), new PropertyMetadata(null));


    public static bool GetEnabled(DependencyObject owner) => (bool)owner.GetValue(EnabledProperty);
    public static void SetEnabled(DependencyObject owner, bool value) => owner.SetValue(EnabledProperty, value);
    public static FrameworkElement? GetHost(DependencyObject owner) => (FrameworkElement?)owner.GetValue(HostProperty);
    public static void SetHost(DependencyObject owner, FrameworkElement? value) => owner.SetValue(HostProperty, value);
    public static double GetProgress(DependencyObject owner) => (double)owner.GetValue(ProgressProperty);
    public static void SetProgress(DependencyObject owner, double value)
    {
        owner.SetValue(ProgressProperty, value);
        if (owner is FrameworkElement element && element.GetValue(MotionStateProperty) is Motion motion)
            foreach (var target in motion.Targets) ApplyTarget(target, value);
    }
    public static double GetHoverScale(DependencyObject owner) => (double)owner.GetValue(HoverScaleProperty);
    public static void SetHoverScale(DependencyObject owner, double value) => owner.SetValue(HoverScaleProperty, value);
    public static bool GetHoverOpacity(DependencyObject owner) => (bool)owner.GetValue(HoverOpacityProperty);
    public static void SetHoverOpacity(DependencyObject owner, bool value) => owner.SetValue(HoverOpacityProperty, value);
    public static bool GetHoverHitTest(DependencyObject owner) => (bool)owner.GetValue(HoverHitTestProperty);
    public static void SetHoverHitTest(DependencyObject owner, bool value) => owner.SetValue(HoverHitTestProperty, value);
    public static bool GetHoverVisibility(DependencyObject owner) => (bool)owner.GetValue(HoverVisibilityProperty);
    public static void SetHoverVisibility(DependencyObject owner, bool value) => owner.SetValue(HoverVisibilityProperty, value);
    public static bool GetKeepVisible(DependencyObject owner) => (bool)owner.GetValue(KeepVisibleProperty);
    public static void SetKeepVisible(DependencyObject owner, bool value) => owner.SetValue(KeepVisibleProperty, value);

    private sealed class Motion
    {
        internal bool Pointer, Focus;
        internal object? BoundDataContext;
        internal IDisposable? Visibility;
        internal Control? EnabledControl;
        internal long EnabledCallbackToken;
        internal bool HasEnabledCallback;
        internal readonly List<FrameworkElement> Targets = [];
        internal Motion(FrameworkElement target) { BoundDataContext = target.DataContext; }
    }

    private sealed class TargetRegistration
    {
        internal FrameworkElement? Host;
        internal bool Hooked;
    }

    private static TargetRegistration EnsureTargetRegistration(FrameworkElement element)
    {
        if (element.GetValue(TargetRegistrationProperty) is TargetRegistration existing) return existing;
        var reg = new TargetRegistration();
        element.SetValue(TargetRegistrationProperty, reg);
        return reg;
    }

    private static void HostChanged(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        if (owner is not FrameworkElement element) return;
        var reg = EnsureTargetRegistration(element);
        HookTargetLifecycle(element, reg);
        AttachTarget(element, reg);
    }

    private static void TargetPropertyChanged(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        if (owner is not FrameworkElement element) return;
        var reg = EnsureTargetRegistration(element);
        HookTargetLifecycle(element, reg);
        if (element.IsLoaded || GetEnabled(element) || GetHost(element) is not null)
            AttachTarget(element, reg);
        else
            ApplyTarget(element, 0);
    }

    private static void HookTargetLifecycle(FrameworkElement element, TargetRegistration reg)
    {
        if (reg.Hooked) return;
        reg.Hooked = true;
        element.Loaded += (_, _) => AttachTarget(element, reg);
        element.Unloaded += (_, _) =>
        {
            if (element.IsLoaded) { AttachTarget(element, reg); return; }
            DetachTarget(element, reg);
        };
    }

    private static void AttachTarget(FrameworkElement element, TargetRegistration reg)
    {
        FrameworkElement? host = GetHost(element) ?? (GetEnabled(element) ? element : null);
        if (!ReferenceEquals(reg.Host, host)) DetachTarget(element, reg);
        if (host is null || host.GetValue(MotionStateProperty) is not Motion motion)
        {
            ApplyTarget(element, 0);
            return;
        }
        reg.Host = host;
        if (!motion.Targets.Contains(element)) motion.Targets.Add(element);
        ApplyTarget(element, GetProgress(host));
    }

    private static void DetachTarget(FrameworkElement element, TargetRegistration reg)
    {
        if (reg.Host is { } host && host.GetValue(MotionStateProperty) is Motion motion)
            motion.Targets.Remove(element);
        reg.Host = null;
        ApplyTarget(element, 0);
    }

    private static void ApplyTarget(FrameworkElement target, double progress)
    {
        var visual = ElementCompositionPreview.GetElementVisual(target);
        double factor = 1d + progress * GetHoverScale(target);
        visual.Scale = new Vector3((float)factor, (float)factor, 1f);
        double effective = GetKeepVisible(target) ? 1d : progress;
        if (GetHoverOpacity(target)) visual.Opacity = (float)effective;
        if (GetHoverHitTest(target)) target.IsHitTestVisible = effective > 0;
        if (GetHoverVisibility(target)) target.Visibility = effective > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private static void AnimateTarget(FrameworkElement target, double progress, TimeSpan duration)
    {
        var visual = ElementCompositionPreview.GetElementVisual(target);
        visual.CenterPoint = new Vector3((float)(target.ActualWidth / 2), (float)(target.ActualHeight / 2), 0);
        if (GetHoverScale(target) > 0)
        {
            float factor = (float)(1d + progress * GetHoverScale(target));
            var animation = visual.Compositor.CreateVector3KeyFrameAnimation();
            animation.Duration = duration;
            animation.InsertKeyFrame(1f, new Vector3(factor, factor, 1f));
            visual.StartAnimation(nameof(visual.Scale), animation);
        }
        double effective = GetKeepVisible(target) ? 1d : progress;
        if (GetHoverOpacity(target))
        {
            var animation = visual.Compositor.CreateScalarKeyFrameAnimation();
            animation.Duration = duration;
            animation.InsertKeyFrame(1f, (float)effective);
            visual.StartAnimation(nameof(visual.Opacity), animation);
        }
        if (GetHoverHitTest(target)) target.IsHitTestVisible = effective > 0;
        if (GetHoverVisibility(target)) target.Visibility = effective > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private static void StopCompositionTarget(FrameworkElement target)
    {
        var visual = ElementCompositionPreview.GetElementVisual(target);
        visual.StopAnimation(nameof(visual.Scale));
        visual.StopAnimation(nameof(visual.Opacity));
    }

    private static void UnwatchEnabled(Motion motion)
    {
        if (!motion.HasEnabledCallback || motion.EnabledControl is null) return;
        motion.EnabledControl.UnregisterPropertyChangedCallback(Control.IsEnabledProperty, motion.EnabledCallbackToken);
        motion.HasEnabledCallback = false;
        motion.EnabledControl = null;
    }

    private static void EnabledChanged(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        if (owner is not FrameworkElement element) return;
        if (element.GetValue(MotionStateProperty) is Motion existing)
        {
            Refresh(element, existing);
            return;
        }
        if (args.NewValue is not true) return;
        var state = new Motion(element);
        element.SetValue(MotionStateProperty, state);
        if (GetHoverScale(element) > 0 || GetHoverOpacity(element) || GetHoverHitTest(element) || GetHoverVisibility(element) || GetKeepVisible(element))
        {
            var reg = EnsureTargetRegistration(element);
            HookTargetLifecycle(element, reg);
            AttachTarget(element, reg);
        }
        element.PointerEntered += (_, _) => SetPointerActive(element, true);
        element.PointerExited += (_, _) => SetPointerActive(element, false);
        element.GotFocus += (_, _) => { state.Focus = true; Refresh(element, state); };
        element.LostFocus += (_, _) =>
        {
            element.DispatcherQueue.TryEnqueue(() =>
            {
                state.Focus = element.XamlRoot is { } root &&
                    Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(root) is DependencyObject focused &&
                    DesktopVisual.Contains(element, focused);
                Refresh(element, state);
            });
        };
        void Loaded() => Refresh(element, state);
        element.Loaded += (_, _) => Loaded();
        element.DataContextChanged += (_, _) =>
        {
            bool sameCard = state.BoundDataContext is ICatalogCardDisplay prev && element.DataContext is ICatalogCardDisplay next &&
                prev.Id.Length > 0 && string.Equals(prev.Id, next.Id, StringComparison.Ordinal);
            state.BoundDataContext = element.DataContext;
            if (!sameCard) Reset(element, state);
        };
        void WatchEnabled()
        {
            if (element is not Control control || state.HasEnabledCallback) return;
            state.EnabledControl = control;
            state.EnabledCallbackToken = control.RegisterPropertyChangedCallback(Control.IsEnabledProperty, (_, _) => Refresh(element, state));
            state.HasEnabledCallback = true;
        }
        element.Loaded += (_, _) => WatchEnabled();
        element.Unloaded += (_, _) =>
        {
            if (element.IsLoaded) { Loaded(); return; }
            Reset(element, state);
        };
        if (element.IsLoaded) Loaded();
    }

    internal static void SetPointerActive(FrameworkElement element, bool active)
    {
        if (element.GetValue(MotionStateProperty) is not Motion motion) return;
        motion.Pointer = active; Refresh(element, motion);
    }

    private static void Refresh(FrameworkElement element, Motion motion)
    {
        double from = GetProgress(element), to = motion.Pointer || motion.Focus ? 1 : 0;
        if (!motion.Pointer && !motion.Focus && Math.Abs(from) <= .001)
            return;
        if (!GetEnabled(element) || !DesktopVisual.IsVisible(element) ||
            element is Microsoft.UI.Xaml.Controls.Control { IsEnabled: false })
        {
            Reset(element, motion);
            return;
        }
        motion.Visibility ??= DesktopVisual.ObserveVisibility(element, visible =>
        {
            if (!visible) Reset(element, motion);
        });
        if (Math.Abs(from - to) <= .001) return;
        if (DesktopVisual.CanAnimate(element))
        {
            foreach (var target in motion.Targets) AnimateTarget(target, to, TimeSpan.FromMilliseconds(to > 0 ? 220 : 160));
            element.SetValue(ProgressProperty, to);
        }
        else SetProgress(element, to);
    }

    private static void Reset(FrameworkElement element, Motion motion)
    {
        motion.Pointer = motion.Focus = false;
        motion.Visibility?.Dispose(); motion.Visibility = null;
        foreach (var target in motion.Targets) StopCompositionTarget(target);
        UnwatchEnabled(motion);
        if (GetProgress(element) != 0) SetProgress(element, 0);
    }
}
