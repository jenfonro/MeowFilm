using System.Diagnostics;
using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.System;
using Windows.UI;

namespace MeowFilm.Desktop;

/// <summary>
/// Neutral desktop seek slider with composition rail animation, optional marker ratio,
/// buffered cache fraction, and second-boundary preview tooltip.
/// </summary>
public sealed class SeekBar : Slider
{
    private const double UpperEnvelope = 43;
    private const double HoverShadeHeight = 40;
    private const double DriftRecalibrateThresholdSeconds = 0.25;

    [ThreadStatic] private static SolidColorBrush? defaultPlayedBrush, defaultRailBrush, headStrokeBrush, previewForegroundBrush;
    [ThreadStatic] private static SolidColorBrush? defaultDarkRailBrush;
    private static SolidColorBrush DefaultPlayedBrush => defaultPlayedBrush ??= DesktopVisual.Brush("#808080");
    private static SolidColorBrush DefaultRailBrush => defaultRailBrush ??= DesktopVisual.Brush("#12000000");
    private static SolidColorBrush DefaultDarkRailBrush => defaultDarkRailBrush ??= DesktopVisual.Brush("#24FFFFFF");
    private static SolidColorBrush DefaultHeadBrush => DesktopVisual.WhiteBrush;
    private static SolidColorBrush TransparentBrush => DesktopVisual.TransparentBrush;
    private static SolidColorBrush HeadStrokeBrush => headStrokeBrush ??= new(Color.FromArgb(51, 0, 0, 0));
    private static SolidColorBrush PreviewForegroundBrush => previewForegroundBrush ??= new(Microsoft.UI.Colors.Black);
    private static SolidColorBrush PreviewBackgroundBrush => DesktopVisual.WhiteBrush;

    public static readonly DependencyProperty MarkerRatioProperty = VisualProperty(nameof(MarkerRatio), typeof(double), double.NaN);
    public static readonly DependencyProperty PlayedBrushProperty = VisualProperty(nameof(PlayedBrush), typeof(Brush), null);
    public static readonly DependencyProperty RailBrushProperty = VisualProperty(nameof(RailBrush), typeof(Brush), null);
    public static readonly DependencyProperty RailAtTopProperty = VisualProperty(nameof(RailAtTop), typeof(bool), false);
    public static readonly DependencyProperty IsPageVisibleProperty = DependencyProperty.Register(nameof(IsPageVisible), typeof(bool), typeof(SeekBar),
        new PropertyMetadata(true, (owner, _) => ((SeekBar)owner).OnPageVisibilityChanged()));
    public static readonly DependencyProperty CacheFractionProperty = DependencyProperty.Register(nameof(CacheFraction), typeof(double), typeof(SeekBar),
        new PropertyMetadata(0d, (owner, _) => ((SeekBar)owner).UpdateCacheWidth()));
    public static readonly DependencyProperty IsPlayingProperty = Property(nameof(IsPlaying), typeof(bool), false);
    public static readonly DependencyProperty PlaybackRateProperty = Property(nameof(PlaybackRate), typeof(double?), null);
    public static readonly DependencyProperty PresentationKeyProperty = DependencyProperty.Register(nameof(PresentationKey), typeof(string), typeof(SeekBar),
        new PropertyMetadata("", (owner, _) => { var bar = (SeekBar)owner; if (!bar.CancelScrub()) bar.RefreshFull(resample: true); }));

    private static DependencyProperty Property(string name, Type type, object? value) => DependencyProperty.Register(name, type, typeof(SeekBar),
        new PropertyMetadata(value, (owner, _) => ((SeekBar)owner).RefreshFull(resample: true)));

    private static DependencyProperty VisualProperty(string name, Type type, object? value) => DependencyProperty.Register(name, type, typeof(SeekBar),
        new PropertyMetadata(value, (owner, _) => ((SeekBar)owner).RefreshFull(resample: false)));

    public double MarkerRatio { get => (double)GetValue(MarkerRatioProperty); set => SetValue(MarkerRatioProperty, value); }
    public Brush? PlayedBrush { get => (Brush?)GetValue(PlayedBrushProperty); set => SetValue(PlayedBrushProperty, value); }
    public Brush? RailBrush { get => (Brush?)GetValue(RailBrushProperty); set => SetValue(RailBrushProperty, value); }
    public bool RailAtTop { get => (bool)GetValue(RailAtTopProperty); set => SetValue(RailAtTopProperty, value); }
    public bool IsPageVisible { get => (bool)GetValue(IsPageVisibleProperty); set => SetValue(IsPageVisibleProperty, value); }
    public double CacheFraction { get => (double)GetValue(CacheFractionProperty); set => SetValue(CacheFractionProperty, value); }
    public bool IsPlaying { get => (bool)GetValue(IsPlayingProperty); set => SetValue(IsPlayingProperty, value); }
    public double? PlaybackRate { get => (double?)GetValue(PlaybackRateProperty); set => SetValue(PlaybackRateProperty, value); }
    public string PresentationKey { get => (string)GetValue(PresentationKeyProperty); set => SetValue(PresentationKeyProperty, value); }

    private Grid? surface;
    private readonly Rectangle rail = new() { Height = 2, HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Top },
        cache = new() { Height = 2, Opacity = .28, HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Top },
        played = new() { Height = 2, HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Top },
        shade = new() { Height = HoverShadeHeight, HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Top },
        lowerHit = new() { Height = 16, Fill = TransparentBrush, HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Top };
    private readonly Ellipse marker = new() { Width = 4, Height = 4, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top },
        head = new() { Width = 14, Height = 14, Stroke = HeadStrokeBrush, StrokeThickness = 1, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top };
    private readonly Visual railVisual, cacheVisual, playedVisual, headVisual, shadeVisual, markerVisual, previewVisual;
    private ExpressionAnimation? headPositionExpression;
    private LinearEasingFunction? linearEasing;
    private ScalarKeyFrameAnimation? playedScaleAnimation, headProgressAnimation;
    private bool progressAnimating;
    private double animStartFraction, animRate, animMin, animMax;
    private long sampledAt;
    private long hoverAnimUntil;
    private float currentHoverScaleY = 1f, currentHeadOpacity, currentShadeOpacity, currentMarkerOpacity;
    private Color? cachedShadeTone;
    private LinearGradientBrush? cachedShadeBrush;
    private double lastRenderedFraction = -1, lastLayoutWidth = -1, lastLayoutHeight = -1;
    private bool? lastRailAtTop;
    private readonly TextBlock previewText = new()
    {
        FontSize = 12,
        FontFamily = DesktopTypography.AutoFontFamily,
        Foreground = PreviewForegroundBrush,
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Center
    };
    private readonly Border preview = new()
    {
        CornerRadius = new CornerRadius(16),
        Padding = new Thickness(12, 5, 12, 5),
        Background = PreviewBackgroundBrush,
        IsHitTestVisible = false,
        Visibility = Visibility.Collapsed,
        HorizontalAlignment = HorizontalAlignment.Left,
        VerticalAlignment = VerticalAlignment.Top
    };
    private bool pointerGesture, pointerWithin, hoverExpanded, hoverShade;
    private long lastPreviewSec = -1, lastPreviewMaxSec = -1;
    private int lastPreviewLength;
    private Size lastPreviewSize;
    private double lastPreviewLeft = -1, lastPreviewTop = double.NaN;
    private double pointerPreviewX = double.NaN;
    private IDisposable? highContrastObservation;

    public bool IsScrubbing { get; private set; }
    public double DisplayValue => progressAnimating
        ? Math.Min(Maximum, Minimum + animStartFraction * (Maximum - Minimum) + Stopwatch.GetElapsedTime(sampledAt).TotalSeconds * animRate)
        : Value;
    private double RailOrigin => RailAtTop ? UpperEnvelope : 0;

    public event EventHandler? ScrubStarted;
    public event EventHandler? ScrubCommitted;
    public event EventHandler? ScrubCancelled;

    public SeekBar()
    {
        DefaultStyleKey = typeof(SeekBar);
        MinHeight = 0; Height = 16; SmallChange = 5; LargeChange = 15; IsTabStop = true;
        Typography.SetNumeralAlignment(previewText, FontNumeralAlignment.Tabular);
        ElementCompositionPreview.SetIsTranslationEnabled(head, true);
        ElementCompositionPreview.SetIsTranslationEnabled(marker, true);
        railVisual = ElementCompositionPreview.GetElementVisual(rail);
        cacheVisual = ElementCompositionPreview.GetElementVisual(cache);
        playedVisual = ElementCompositionPreview.GetElementVisual(played);
        headVisual = ElementCompositionPreview.GetElementVisual(head);
        shadeVisual = ElementCompositionPreview.GetElementVisual(shade);
        markerVisual = ElementCompositionPreview.GetElementVisual(marker);
        previewVisual = ElementCompositionPreview.GetElementVisual(preview);
        railVisual.CenterPoint = cacheVisual.CenterPoint = playedVisual.CenterPoint = new Vector3(0f, 1f, 0f);
        headVisual.Opacity = 0f;
        shadeVisual.Opacity = 0f;
        markerVisual.Opacity = 0f;
        headVisual.Properties.InsertScalar("Progress", 0);
        headVisual.Properties.InsertScalar("HeadY", 0);
        markerVisual.Properties.InsertVector3("Translation", Vector3.Zero);
        ElementCompositionPreview.SetIsTranslationEnabled(preview, true);
        cache.IsHitTestVisible = played.IsHitTestVisible = marker.IsHitTestVisible = false;
        shade.IsHitTestVisible = false;
        preview.Child = previewText;
        Canvas.SetZIndex(preview, 1);

        ActualThemeChanged += (_, _) => RefreshHover(animate: false);
        ValueChanged += (_, _) => OnValueChanged();
        SizeChanged += (_, _) => RefreshFull(resample: false);
        Loaded += (_, _) =>
        {
            StartHeadPositionExpression();
            ResetPreviewCache();
            RefreshFull(resample: true);
            RefreshHover(animate: false);
            highContrastObservation ??= DesktopTheme.Observe(this, () => RefreshFull(resample: false));
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            Deactivate();
            DisposeAnimations();
            highContrastObservation?.Dispose();
            highContrastObservation = null;
        };
        RegisterPropertyChangedCallback(IsEnabledProperty, (_, _) => { if (!(!IsEnabled && CancelScrub())) RefreshFull(resample: false); });
        RegisterPropertyChangedCallback(MaximumProperty, (_, _) => RefreshFull(resample: true));
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) => OnPageVisibilityChanged());
        GotFocus += (_, _) => { if (!pointerGesture) RefreshFull(resample: false); };
        LostFocus += (_, _) => { if (!CancelScrub()) RefreshFull(resample: false); };
    }

    private void OnPageVisibilityChanged()
    {
        if (!IsPageVisible || Visibility != Visibility.Visible)
            Deactivate();
        RefreshFull(resample: false);
    }

    private void Deactivate()
    {
        pointerWithin = false;
        pointerPreviewX = double.NaN;
        CancelScrub();
        StopProgressAnimation();
        RefreshHover(false, false, false, allowAnimation: false);
        ClosePreview();
    }

    protected override void OnPointerEntered(PointerRoutedEventArgs e)
    {
        pointerPreviewX = e.GetCurrentPoint(this).Position.X;
        SetPointerWithin(true);
    }

    protected override void OnPointerExited(PointerRoutedEventArgs e)
    {
        pointerPreviewX = double.NaN;
        SetPointerWithin(false);
    }

    protected override void OnPointerMoved(PointerRoutedEventArgs e)
    {
        double x = e.GetCurrentPoint(this).Position.X;
        pointerPreviewX = x;
        if (pointerGesture && IsScrubbing)
            UpdateScrub(ValueAt(x));
        else if (pointerWithin && IsEnabled && !IsScrubbing)
            UpdatePreview(ValueAt(x));
    }

    protected override void OnPointerCaptureLost(PointerRoutedEventArgs e) { if (pointerGesture) CancelScrub(); }
    protected override void OnPointerWheelChanged(PointerRoutedEventArgs e) { }
    protected override void OnKeyDown(KeyRoutedEventArgs e) => e.Handled |= HandleSeekKey(e.Key, true, e.KeyStatus.WasKeyDown);
    protected override void OnKeyUp(KeyRoutedEventArgs e) => e.Handled |= HandleSeekKey(e.Key, false);

    protected override void OnPointerPressed(PointerRoutedEventArgs e)
    {
        if (!IsEnabled || !e.GetCurrentPoint(this).IsInContact || !CapturePointer(e.Pointer)) return;
        e.Handled = true; pointerGesture = true; Focus(FocusState.Pointer); BeginScrub();
        double x = e.GetCurrentPoint(this).Position.X;
        pointerPreviewX = x;
        UpdateScrub(ValueAt(x));
    }

    protected override void OnPointerReleased(PointerRoutedEventArgs e)
    {
        if (!pointerGesture) return;
        e.Handled = true;
        double x = e.GetCurrentPoint(this).Position.X;
        pointerPreviewX = x;
        UpdateScrub(ValueAt(x));
        EndScrub(true);
    }

    protected override void OnApplyTemplate()
    {
        StopHeadPositionExpression();
        surface?.Children.Clear();
        base.OnApplyTemplate();
        surface = GetTemplateChild("RailCanvas") as Grid;
        if (surface is null) return;
        StartHeadPositionExpression();
        surface.Children.Add(lowerHit);
        surface.Children.Add(shade);
        surface.Children.Add(rail);
        surface.Children.Add(cache);
        surface.Children.Add(played);
        surface.Children.Add(marker);
        surface.Children.Add(head);
        surface.Children.Add(preview);
        lastLayoutWidth = lastLayoutHeight = -1;
        ResetPreviewCache();
        lastRailAtTop = null;
        RefreshFull(resample: true);
        RefreshHover(animate: false);
    }

    private void StartHeadPositionExpression()
    {
        if (surface is null || headPositionExpression is not null) return;
        var surfaceVisual = ElementCompositionPreview.GetElementVisual(surface);
        headPositionExpression = headVisual.Compositor.CreateExpressionAnimation(
            "Vector3(Clamp(props.Progress * surface.Size.X, 7.5, Max(7.5, surface.Size.X - 7.5)) - 7, props.HeadY, 0)");
        headPositionExpression.SetReferenceParameter("surface", surfaceVisual);
        headPositionExpression.SetReferenceParameter("props", headVisual.Properties);
        headVisual.StartAnimation("Translation", headPositionExpression);
    }

    private void StopHeadPositionExpression()
    {
        headVisual.StopAnimation("Translation");
        headPositionExpression?.Dispose();
        headPositionExpression = null;
    }

    private void ResetPreviewCache()
    {
        lastPreviewSec = lastPreviewMaxSec = -1;
        lastPreviewLength = 0;
        lastPreviewLeft = -1;
        lastPreviewTop = double.NaN;
    }

    private double Fraction(double value) => Maximum <= Minimum ? 0 : Math.Clamp((value - Minimum) / (Maximum - Minimum), 0, 1);
    public double ValueAt(double x) => Minimum + Math.Clamp(x / Math.Max(1, ActualWidth), 0, 1) * (Maximum - Minimum);

    private bool ActiveVisible => IsLoaded && IsPageVisible && Visibility == Visibility.Visible;

    private bool CanKeepProgressAnimation(double width, bool visible) =>
        progressAnimating && !IsScrubbing && visible && IsPlaying && width > 0 &&
        DesktopVisual.CanAnimate(this) && !string.IsNullOrEmpty(PresentationKey) &&
        Math.Abs(animMin - Minimum) < 1e-6 &&
        Math.Abs(animMax - Maximum) < 1e-6 &&
        PlaybackRate is { } rate && Math.Abs(rate - animRate) < 1e-6;

    private void UpdateCacheWidth()
    {
        if (surface is null) return;
        double fraction = double.IsFinite(CacheFraction) ? Math.Clamp(CacheFraction, 0, 1) : 0;
        cacheVisual.Scale = new Vector3((float)fraction, currentHoverScaleY, 1f);
    }

    private void OnValueChanged()
    {
        if (surface is null) return;
        double width = Math.Max(0, ActualWidth);
        bool visible = ActiveVisible;
        if (CanKeepProgressAnimation(width, visible) &&
            Math.Abs(Value - DisplayValue) < DriftRecalibrateThresholdSeconds)
        {
            if (pointerWithin && !double.IsNaN(pointerPreviewX)) UpdatePreview(ValueAt(pointerPreviewX));
            return;
        }
        SyncProgressVisuals(Value, width, visible);
        if (IsEnabled && IsScrubbing) UpdatePreview(Value);
        else if (IsEnabled && pointerWithin && !double.IsNaN(pointerPreviewX)) UpdatePreview(ValueAt(pointerPreviewX));
    }

    private void RefreshFull(bool resample)
    {
        double targetHeight = RailAtTop ? UpperEnvelope + 16 : 16;
        if (Math.Abs(Height - targetHeight) > 0.1) Height = targetHeight;
        if (surface is null) return;
        double display = resample ? Value : DisplayValue;
        double width = Math.Max(0, ActualWidth);
        double height = Math.Max(0, ActualHeight);
        double origin = RailOrigin;
        bool visible = ActiveVisible;

        if (Math.Abs(lastLayoutWidth - width) > 0.1 || Math.Abs(lastLayoutHeight - height) > 0.1 || lastRailAtTop != RailAtTop)
        {
            if (lastRailAtTop != RailAtTop) cachedShadeBrush = null;
            lastLayoutWidth = width;
            lastLayoutHeight = height;
            lastRailAtTop = RailAtTop;
            surface.Height = height;
            lowerHit.Margin = new Thickness(0, origin, 0, 0);
            shade.Margin = new Thickness(0, RailAtTop ? origin - HoverShadeHeight : origin, 0, 0);
            rail.Margin = cache.Margin = played.Margin = new Thickness(0, origin + 1, 0, 0);
            marker.Margin = new Thickness(0);
            head.Margin = new Thickness(0);
            headVisual.Properties.InsertScalar("HeadY", (float)(origin - 5));
            UpdateCacheWidth();
        }

        bool highContrast = DesktopTheme.GetIsHighContrast(this);
        var activeBrush = highContrast
            ? DesktopVisual.Resource(this, "SystemControlHighlightAccentBrush") as Brush ?? DefaultPlayedBrush
            : PlayedBrush ?? DefaultPlayedBrush;
        var trackBrush = highContrast
            ? DesktopVisual.Resource(this, "SystemControlForegroundBaseLowBrush") as Brush ?? DefaultRailBrush
            : RailBrush ?? (ActualTheme == ElementTheme.Dark ? DefaultDarkRailBrush : DefaultRailBrush);
        var headFill = highContrast ? activeBrush : DefaultHeadBrush;

        if (!ReferenceEquals(rail.Fill, trackBrush)) rail.Fill = trackBrush;
        if (!ReferenceEquals(cache.Fill, activeBrush)) cache.Fill = activeBrush;
        if (!ReferenceEquals(played.Fill, activeBrush)) played.Fill = activeBrush;
        if (!ReferenceEquals(marker.Fill, headFill)) marker.Fill = headFill;
        if (!ReferenceEquals(head.Fill, headFill)) head.Fill = headFill;

        var shadeTone = (activeBrush as SolidColorBrush)?.Color ?? Color.FromArgb(255, 128, 128, 128);
        if (cachedShadeTone != shadeTone || cachedShadeBrush is null)
        {
            cachedShadeTone = shadeTone;
            cachedShadeBrush = new LinearGradientBrush
            {
                StartPoint = new Point(0, 0),
                EndPoint = new Point(0, 1),
                GradientStops =
                {
                    new GradientStop { Color = Color.FromArgb(RailAtTop ? (byte)0 : (byte)36, shadeTone.R, shadeTone.G, shadeTone.B), Offset = 0 },
                    new GradientStop { Color = Color.FromArgb(RailAtTop ? (byte)36 : (byte)0, shadeTone.R, shadeTone.G, shadeTone.B), Offset = 1 }
                }
            };
        }
        if (!ReferenceEquals(shade.Fill, cachedShadeBrush)) shade.Fill = cachedShadeBrush;

        if (double.IsFinite(MarkerRatio) && MarkerRatio is > 0 and < 1 && width > 0)
        {
            markerVisual.Properties.InsertVector3("Translation", new Vector3((float)Math.Clamp(MarkerRatio * width - 2, 0, Math.Max(0, width - 4)), (float)origin, 0));
            marker.Visibility = Visibility.Visible;
        }
        else
            marker.Visibility = Visibility.Collapsed;

        bool active = IsEnabled && (pointerWithin || IsScrubbing || FocusState != FocusState.Unfocused);
        bool interactive = IsEnabled && visible;
        bool showShade = RailAtTop && interactive && (pointerWithin || IsScrubbing) && !highContrast;
        RefreshHover(IsEnabled && (pointerWithin || IsScrubbing), active, showShade, allowAnimation: interactive && !highContrast);
        SyncProgressVisuals(display, width, visible);
        if (IsEnabled && IsScrubbing) UpdatePreview(Value);
        else if (IsEnabled && pointerWithin && !double.IsNaN(pointerPreviewX)) UpdatePreview(ValueAt(pointerPreviewX));
        else ClosePreview();
    }

    private void SyncProgressVisuals(double display, double width, bool visible)
    {
        double fraction = Fraction(display);
        if (CanKeepProgressAnimation(width, visible))
        {
            double remainingSeconds = (Maximum - display) / animRate;
            if (remainingSeconds > 0.05) return;
        }
        StopProgressAnimation();
        ApplyFractionVisuals(fraction, width);
        if (!IsScrubbing && visible && IsPlaying && width > 0 && DesktopVisual.CanAnimate(this) &&
            !string.IsNullOrEmpty(PresentationKey) && PlaybackRate is { } rate && rate > 0 && Maximum > display + 0.05)
        {
            StartProgressAnimation(fraction, rate, (Maximum - display) / rate);
        }
    }

    private void ApplyFractionVisuals(double fraction, double width)
    {
        double clamped = Math.Clamp(fraction, 0, 1);
        if (Math.Abs(lastRenderedFraction - clamped) > 1e-5)
        {
            lastRenderedFraction = clamped;
            headVisual.Properties.InsertScalar("Progress", (float)clamped);
            if (Stopwatch.GetTimestamp() < hoverAnimUntil)
                StartHoverScalar(playedVisual.Compositor, playedVisual, "Scale.X", (float)clamped, (float)clamped, TimeSpan.FromMilliseconds(1));
            else playedVisual.Scale = new Vector3((float)clamped, currentHoverScaleY, 1f);
        }
    }

    private void StartProgressAnimation(double fraction, double rate, double remainingSeconds)
    {
        var compositor = railVisual.Compositor;
        linearEasing ??= compositor.CreateLinearEasingFunction();
        playedScaleAnimation ??= compositor.CreateScalarKeyFrameAnimation();
        headProgressAnimation ??= compositor.CreateScalarKeyFrameAnimation();

        var duration = TimeSpan.FromSeconds(remainingSeconds);
        playedScaleAnimation.InsertKeyFrame(0f, (float)fraction);
        playedScaleAnimation.InsertKeyFrame(1f, 1f, linearEasing);
        playedScaleAnimation.Duration = duration;

        headProgressAnimation.InsertKeyFrame(0f, (float)fraction);
        headProgressAnimation.InsertKeyFrame(1f, 1f, linearEasing);
        headProgressAnimation.Duration = duration;

        playedVisual.StartAnimation("Scale.X", playedScaleAnimation);
        headVisual.Properties.StartAnimation("Progress", headProgressAnimation);

        progressAnimating = true;
        animStartFraction = fraction;
        animRate = rate;
        animMin = Minimum;
        animMax = Maximum;
        sampledAt = Stopwatch.GetTimestamp();
        lastRenderedFraction = -1;
    }

    private void StopProgressAnimation()
    {
        if (!progressAnimating) return;
        progressAnimating = false;
        playedVisual.StopAnimation("Scale.X");
        headVisual.Properties.StopAnimation("Progress");
        lastRenderedFraction = -1;
    }

    private void DisposeAnimations()
    {
        StopHeadPositionExpression();
        playedScaleAnimation?.Dispose(); playedScaleAnimation = null;
        headProgressAnimation?.Dispose(); headProgressAnimation = null;
        linearEasing?.Dispose(); linearEasing = null;
    }

    private void SetPointerWithin(bool within)
    {
        if (pointerWithin == within) return;
        pointerWithin = within;
        RefreshFull(resample: false);
    }

    private static void StartHoverScalar(Compositor compositor, Visual visual, string property, float from, float to, TimeSpan duration)
    {
        using var animation = compositor.CreateScalarKeyFrameAnimation();
        animation.InsertKeyFrame(0f, from);
        animation.InsertKeyFrame(1f, to);
        animation.Duration = duration;
        visual.StartAnimation(property, animation);
    }

    private void RefreshHover(bool animate)
    {
        bool active = IsEnabled && (pointerWithin || IsScrubbing || FocusState != FocusState.Unfocused);
        bool highContrast = DesktopTheme.GetIsHighContrast(this);
        bool showShade = RailAtTop && IsEnabled && ActiveVisible && (pointerWithin || IsScrubbing) && !highContrast;
        RefreshHover(IsEnabled && (pointerWithin || IsScrubbing), active, showShade, allowAnimation: animate && !highContrast);
    }

    private void RefreshHover(bool expanded, bool active, bool showShade, bool allowAnimation = true)
    {
        float targetScaleY = expanded ? 4f : 1f;
        float targetHead = active ? 1f : 0f;
        float targetShade = showShade ? 1f : 0f;
        float markerOpacity = (ActualTheme == ElementTheme.Dark || active) ? 1f : 0f;
        if (hoverExpanded == expanded && hoverShade == showShade &&
            Math.Abs(currentHoverScaleY - targetScaleY) < 0.01f &&
            Math.Abs(currentHeadOpacity - targetHead) < 0.01f &&
            Math.Abs(currentShadeOpacity - targetShade) < 0.01f &&
            Math.Abs(currentMarkerOpacity - markerOpacity) < 0.01f &&
            (allowAnimation && ActiveVisible && DesktopVisual.CanAnimate(this) || Stopwatch.GetTimestamp() >= hoverAnimUntil))
            return;

        bool animate = allowAnimation && ActiveVisible && DesktopVisual.CanAnimate(this);
        float fromScale = currentHoverScaleY, fromHead = currentHeadOpacity, fromShade = currentShadeOpacity, fromMarker = currentMarkerOpacity;

        hoverExpanded = expanded;
        hoverShade = showShade;
        currentHoverScaleY = targetScaleY;
        currentHeadOpacity = targetHead;
        currentShadeOpacity = targetShade;
        currentMarkerOpacity = markerOpacity;

        if (!animate)
        {
            hoverAnimUntil = 0;
            railVisual.StopAnimation("Scale.Y"); cacheVisual.StopAnimation("Scale.Y"); playedVisual.StopAnimation("Scale.Y");
            headVisual.StopAnimation("Opacity"); shadeVisual.StopAnimation("Opacity"); markerVisual.StopAnimation("Opacity");
            railVisual.Scale = new Vector3(1f, targetScaleY, 1f);
            cacheVisual.Scale = new Vector3((float)(double.IsFinite(CacheFraction) ? Math.Clamp(CacheFraction, 0, 1) : 0), targetScaleY, 1f);
            headVisual.Opacity = targetHead; shadeVisual.Opacity = targetShade;
            markerVisual.Opacity = markerOpacity;
            if (!progressAnimating) playedVisual.Scale = new Vector3((float)Math.Clamp(Fraction(DisplayValue), 0, 1), targetScaleY, 1f);
            else StartHoverScalar(railVisual.Compositor, playedVisual, "Scale.Y", targetScaleY, targetScaleY, TimeSpan.FromMilliseconds(1));
        }
        else
        {
            var duration = TimeSpan.FromMilliseconds(120);
            StartHoverScalar(railVisual.Compositor, railVisual, "Scale.Y", fromScale, targetScaleY, duration);
            StartHoverScalar(cacheVisual.Compositor, cacheVisual, "Scale.Y", fromScale, targetScaleY, duration);
            StartHoverScalar(playedVisual.Compositor, playedVisual, "Scale.Y", fromScale, targetScaleY, duration);
            StartHoverScalar(headVisual.Compositor, headVisual, "Opacity", fromHead, targetHead, duration);
            StartHoverScalar(shadeVisual.Compositor, shadeVisual, "Opacity", fromShade, targetShade, duration);
            StartHoverScalar(markerVisual.Compositor, markerVisual, "Opacity", fromMarker, markerOpacity, duration);
            hoverAnimUntil = Stopwatch.GetTimestamp() + (long)(Stopwatch.Frequency * 0.12);
        }
    }

    private void BeginScrub()
    {
        if (IsScrubbing) return;
        IsScrubbing = true;
        StopProgressAnimation();
        RefreshFull(resample: false);
        ScrubStarted?.Invoke(this, EventArgs.Empty);
    }

    private void UpdateScrub(double value)
    {
        Value = Math.Clamp(value, Minimum, Maximum);
    }

    private void EndScrub(bool commit)
    {
        pointerGesture = false;
        ReleasePointerCaptures();
        if (!IsScrubbing) return;
        IsScrubbing = false;
        RefreshFull(resample: false);
        if (commit) ScrubCommitted?.Invoke(this, EventArgs.Empty);
        else ScrubCancelled?.Invoke(this, EventArgs.Empty);
    }

    public bool CancelScrub()
    {
        if (!IsScrubbing && !pointerGesture) return false;
        EndScrub(commit: false);
        return true;
    }

    private bool HandleSeekKey(VirtualKey key, bool down, bool repeat = false)
    {
        if (key == VirtualKey.Escape && down && IsScrubbing) return CancelScrub();
        if (!IsEnabled || key is not (VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down or
            VirtualKey.Home or VirtualKey.End or VirtualKey.PageUp or VirtualKey.PageDown)) return false;
        if (!down)
        {
            if (IsScrubbing && !pointerGesture) EndScrub(true);
            return true;
        }
        if (repeat && !IsScrubbing) return true;
        BeginScrub();
        UpdateScrub(key switch
        {
            VirtualKey.Home => Minimum,
            VirtualKey.End => Maximum,
            VirtualKey.PageUp => Value + LargeChange,
            VirtualKey.PageDown => Value - LargeChange,
            VirtualKey.Left or VirtualKey.Down => Value - SmallChange,
            _ => Value + SmallChange
        });
        return true;
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new SeekPeer(this);

    private sealed class SeekPeer(SeekBar owner) : FrameworkElementAutomationPeer(owner), IRangeValueProvider
    {
        protected override string GetClassNameCore() => nameof(SeekBar);
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Slider;
        protected override object GetPatternCore(PatternInterface patternInterface) =>
            patternInterface == PatternInterface.RangeValue ? this : base.GetPatternCore(patternInterface);
        bool IRangeValueProvider.IsReadOnly => !owner.IsEnabled;
        double IRangeValueProvider.LargeChange => owner.LargeChange;
        double IRangeValueProvider.SmallChange => owner.SmallChange;
        double IRangeValueProvider.Minimum => owner.Minimum;
        double IRangeValueProvider.Maximum => owner.Maximum;
        double IRangeValueProvider.Value => owner.Value;
        void IRangeValueProvider.SetValue(double value)
        {
            if (!owner.IsEnabled) throw new InvalidOperationException("The seek control is disabled.");
            if (!double.IsFinite(value) || value < owner.Minimum || value > owner.Maximum) throw new ArgumentOutOfRangeException(nameof(value));
            owner.BeginScrub(); owner.UpdateScrub(value); owner.EndScrub(true);
        }
    }

    private void UpdatePreview(double value)
    {
        if (surface is null || ActualWidth <= 0) { ClosePreview(); return; }
        long sec = Math.Max(0, (long)Math.Floor(Math.Clamp(value, Minimum, Maximum)));
        long maxSec = Math.Max(0, (long)Math.Floor(Math.Max(0, Maximum)));
        if (sec != lastPreviewSec || maxSec != lastPreviewMaxSec)
        {
            lastPreviewSec = sec;
            lastPreviewMaxSec = maxSec;
            string text = $"{FormatSeconds(sec)} / {FormatSeconds(maxSec)}";
            if (text.Length != lastPreviewLength)
            {
                lastPreviewLength = text.Length;
                lastPreviewSize = default;
            }
            previewText.Text = text;
        }
        if (preview.Visibility != Visibility.Visible)
            preview.Visibility = Visibility.Visible;
        if (lastPreviewSize == default)
        {
            preview.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            lastPreviewSize = preview.DesiredSize;
        }
        double fraction = Fraction(value);
        double left = Math.Clamp(fraction * ActualWidth - lastPreviewSize.Width / 2, 0, Math.Max(0, ActualWidth - lastPreviewSize.Width));
        double top = RailOrigin - lastPreviewSize.Height - 8;
        if (Math.Abs(lastPreviewLeft - left) > 0.2 || double.IsNaN(lastPreviewTop) || Math.Abs(lastPreviewTop - top) > 0.2)
        {
            lastPreviewLeft = left;
            lastPreviewTop = top;
            previewVisual.Properties.InsertVector3("Translation", new Vector3((float)left, (float)top, 0));
        }
    }

    private void ClosePreview()
    {
        if (preview.Visibility != Visibility.Collapsed)
            preview.Visibility = Visibility.Collapsed;
    }

    private static string FormatSeconds(long seconds)
    {
        long hours = seconds / 3600;
        long minutes = seconds % 3600 / 60;
        long secs = seconds % 60;
        return hours > 0 ? $"{hours}:{minutes:D2}:{secs:D2}" : $"{minutes:D2}:{secs:D2}";
    }
}
