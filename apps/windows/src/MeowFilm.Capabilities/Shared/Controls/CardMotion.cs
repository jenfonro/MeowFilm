using MeowFilm.Capabilities;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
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
    public static readonly DependencyProperty AnimationProgressProperty = DependencyProperty.Register(nameof(AnimationProgress), typeof(double), typeof(CardMotion),
        new PropertyMetadata(0d, (owner, args) => { var motion=(CardMotion)owner; if (!motion.SuppressCallback && motion.target is { } element) SetProgress(element, (double)args.NewValue); }));

    private static readonly DependencyProperty MotionStateProperty = DependencyProperty.RegisterAttached("MotionState", typeof(Motion), typeof(CardMotion), new PropertyMetadata(null));
    private static readonly DependencyProperty TargetRegistrationProperty = DependencyProperty.RegisterAttached("TargetRegistration", typeof(TargetRegistration), typeof(CardMotion), new PropertyMetadata(null));

    private readonly FrameworkElement? target;
    internal bool SuppressCallback;
    public double AnimationProgress { get => (double)GetValue(AnimationProgressProperty); set => SetValue(AnimationProgressProperty, value); }
    public CardMotion() { }
    private CardMotion(FrameworkElement target) => this.target = target;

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
        internal Storyboard? Storyboard;
        internal IDisposable? Visibility;
        internal readonly CardMotion AnimationTarget;
        internal readonly List<FrameworkElement> Targets = [];
        internal Motion(FrameworkElement target) { AnimationTarget = new(target); BoundDataContext = target.DataContext; }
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
        double scale = GetHoverScale(target);
        if (scale > 0)
        {
            if (target.RenderTransform is not ScaleTransform transform)
            {
                transform = new ScaleTransform();
                target.RenderTransform = transform;
            }
            double factor = 1d + progress * scale;
            transform.ScaleX = factor;
            transform.ScaleY = factor;
        }
        double effective = GetKeepVisible(target) ? 1d : progress;
        if (GetHoverOpacity(target))
            target.Opacity = effective;
        if (GetHoverHitTest(target))
            target.IsHitTestVisible = effective > 0;
        if (GetHoverVisibility(target))
            target.Visibility = effective > 0 ? Visibility.Visible : Visibility.Collapsed;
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
        if (element is Microsoft.UI.Xaml.Controls.Control control)
            control.RegisterPropertyChangedCallback(Microsoft.UI.Xaml.Controls.Control.IsEnabledProperty, (_, _) => Refresh(element, state));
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
        if (!motion.Pointer && !motion.Focus && motion.Storyboard is null && Math.Abs(from) <= .001)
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
        if (motion.Storyboard is null && Math.Abs(from - to) <= .001) return;
        motion.AnimationTarget.SuppressCallback = true; motion.Storyboard?.Stop(); motion.AnimationTarget.SuppressCallback = false; motion.Storyboard = null;
        if (DesktopVisual.CanAnimate(element) && Math.Abs(from - to) > .001)
        {
            motion.AnimationTarget.SuppressCallback = true;
            motion.AnimationTarget.AnimationProgress = from;
            motion.AnimationTarget.SuppressCallback = false;
            Storyboard? animation = null;
            animation = DesktopVisual.AnimateDouble(motion.AnimationTarget, nameof(AnimationProgress), from, to,
                TimeSpan.FromMilliseconds(to > 0 ? 220 : 160), () =>
                {
                    if (!ReferenceEquals(motion.Storyboard, animation)) return;
                    motion.AnimationTarget.SuppressCallback = true;
                    motion.AnimationTarget.AnimationProgress = to;
                    motion.Storyboard?.Stop();
                    motion.AnimationTarget.SuppressCallback = false;
                    motion.Storyboard = null;
                    if (Math.Abs(GetProgress(element) - to) > .001) SetProgress(element, to);
                });
            motion.Storyboard = animation;
        }
        else
        {
            motion.AnimationTarget.SuppressCallback = true;
            motion.AnimationTarget.AnimationProgress = to;
            motion.AnimationTarget.SuppressCallback = false;
            if (Math.Abs(GetProgress(element) - to) > .001) SetProgress(element, to);
        }
    }

    private static void Reset(FrameworkElement element, Motion motion)
    {
        motion.Pointer = motion.Focus = false;
        motion.Visibility?.Dispose(); motion.Visibility = null;
        motion.AnimationTarget.SuppressCallback = true;
        motion.Storyboard?.Stop();
        motion.AnimationTarget.AnimationProgress = 0;
        motion.AnimationTarget.SuppressCallback = false;
        motion.Storyboard = null;
        if (GetProgress(element) != 0) SetProgress(element, 0);
    }
}
