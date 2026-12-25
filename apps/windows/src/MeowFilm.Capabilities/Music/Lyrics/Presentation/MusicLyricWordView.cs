using MeowFilm.Desktop;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Capabilities.Library;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

/// <summary>Retained native text with complementary compositor-owned normal and highlight clips.</summary>
public sealed class MusicLyricWordView : Grid
{
    private const string SplitExpression = "v.Size.X * Clamp((t.Position - start) * invDur, 0.0, 1.0)";
    private const string RtlSplitExpression = "v.Size.X * (1.0 - Clamp((t.Position - start) * invDur, 0.0, 1.0))";
    private const string FullWidthExpression = "v.Size.X";
    private const string BottomExpression = "v.Size.Y + 4";
    [ThreadStatic] private static SolidColorBrush? defaultHighlight;
    private static SolidColorBrush DefaultHighlight => defaultHighlight ??= DesktopVisual.Brush("#DC143C");
    [ThreadStatic] private static (Windows.UI.Color Color, SolidColorBrush Brush)? highContrastNormalCache;
    [ThreadStatic] private static (Windows.UI.Color Color, SolidColorBrush Brush)? highContrastHighlightCache;

    private static SolidColorBrush CachedBrush(ref (Windows.UI.Color Color, SolidColorBrush Brush)? cache, Windows.UI.Color color)
    {
        if (cache is { } existing && existing.Color == color) return existing.Brush;
        var created = new SolidColorBrush(color);
        cache = (color, created);
        return created;
    }

    private readonly TextBlock normal = new() { FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
    private readonly TextBlock highlighted = new() { FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
    private readonly Visual normalVisual, highlightVisual;
    private RectangleClip? normalClip, highlightClip;
    private ExpressionAnimation? normalSplitExpression, highlightSplitExpression;
    private ExpressionAnimation? normalFullExpression, highlightFullExpression;
    private ExpressionAnimation? normalBottomExpression, highlightBottomExpression;
    private bool expressionRtl;
    private MusicLyricWord? word;
    private MusicLyricList? presenter;
    private CompositionPropertySet? boundTimeline;
    private double progress;
    private double boundStart = double.NaN;
    private double boundDuration = double.NaN;
    private bool animating, activeLine, boundRtl;
    private string? compensationText;
    private double compensationFontSize = double.NaN, trailingCompensation;

    public MusicLyricWord? Word
    {
        get => word;
        set
        {
            if (ReferenceEquals(word, value)) return;
            word = value;
            RefreshWord();
        }
    }

    public double WordProgress => animating && presenter is not null && word is { } current
        ? MusicLyricTiming.Progress(current.Time, current.Duration, presenter.CurrentPosition)
        : progress;

    public MusicLyricWordView()
    {
        IsHitTestVisible = false;
        Children.Add(normal);
        Children.Add(highlighted);
        normal.Visibility = Visibility.Visible;
        highlighted.Visibility = Visibility.Collapsed;
        normalVisual = ElementCompositionPreview.GetElementVisual(normal);
        highlightVisual = ElementCompositionPreview.GetElementVisual(highlighted);
        SizeChanged += OnSizeChanged;
    }

    internal void SetActiveLine(bool active)
    {
        if (activeLine == active) return;
        activeLine = active;
        if (!active)
        {
            StopHighlight(0);
            normalVisual.Clip = null;
            highlightVisual.Clip = null;
            normal.Visibility = Visibility.Visible;
            highlighted.Visibility = Visibility.Collapsed;
            return;
        }
        progress = 0;
        normal.Visibility = Visibility.Visible;
        highlighted.Visibility = Visibility.Collapsed;
        ApplyClip(0);
        if (presenter is not null) presenter.RefreshWords();
    }

    internal void AttachPresenter(MusicLyricList? list, FrameworkElement? rowHost)
    {
        if (ReferenceEquals(presenter, list))
        {
            if (list is not null) list.Register(this, rowHost ?? this);
            return;
        }
        DetachPresenter();
        presenter = list;
        if (list is not null) list.Register(this, rowHost ?? this);
        RefreshPosition();
    }

    internal void DetachPresenter()
    {
        presenter?.Unregister(this);
        presenter = null;
        StopHighlight();
        DisposeClipExpressions();
        boundTimeline = null;
        boundStart = boundDuration = double.NaN;
    }

    internal void SetColors(Brush? normalBrush, Brush? highlightBrush, bool highContrast)
    {
        normal.Foreground = highContrast
            ? CachedBrush(ref highContrastNormalCache, SystemAppearance.GetColorValue(Windows.UI.ViewManagement.UIColorType.Foreground))
            : normalBrush;
        highlighted.Foreground = highContrast
            ? CachedBrush(ref highContrastHighlightCache, SystemAppearance.GetColorValue(Windows.UI.ViewManagement.UIColorType.Accent))
            : highlightBrush ?? DefaultHighlight;
    }

    private void OnSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!activeLine) return;
        if (animating) return;
        ApplyClip(progress);
        if (presenter is not null) presenter.RefreshWords();
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        string text = normal.Text;
        int end = text.Length;
        while (end > 0 && char.IsWhiteSpace(text[end - 1])) end--;
        if (end == text.Length) return base.MeasureOverride(availableSize);
        if (compensationText == text && compensationFontSize == normal.FontSize)
            return new(base.MeasureOverride(availableSize).Width + trailingCompensation, base.MeasureOverride(availableSize).Height);
        Run? run = normal.Inlines.FirstOrDefault() is Run r ? r : null;
        if (run is not null)
        {
            _ = normal.ContentStart;
        }
        var size = base.MeasureOverride(availableSize);
        if (run is null) return size;
        var suffix = run.ContentEnd.GetPositionAtOffset(end - text.Length, LogicalDirection.Forward)
            .GetCharacterRect(LogicalDirection.Forward);
        var last = run.ContentEnd.GetCharacterRect(LogicalDirection.Backward);
        trailingCompensation = Math.Abs(last.X - suffix.X);
        compensationText = text; compensationFontSize = normal.FontSize;
        return new(size.Width + trailingCompensation, size.Height);
    }

    private void RefreshWord()
    {
        StopHighlight(0);
        string text = word?.Text ?? "";
        if (normal.Text != text)
        {
            compensationText = null;
            normal.Text = highlighted.Text = text;
            AutomationProperties.SetName(this, text);
            InvalidateMeasure();
        }
        RefreshPosition();
    }

    private void RefreshPosition()
    {
        if (presenter is not null) presenter.RefreshWords();
        else PresentStatic(0);
    }

    internal void PresentStatic(double position)
    {
        if (!activeLine)
        {
            StopHighlight(0);
            return;
        }
        double next = word is { } current && double.IsFinite(position)
            ? MusicLyricTiming.Progress(current.Time, current.Duration, position) : 0;
        if (!animating && Math.Abs(progress - next) < 1e-6) return;
        StopHighlight(next);
    }

    internal bool BindTimeline(CompositionPropertySet? timeline, double position, bool timelineActive)
    {
        if (!activeLine || word is not { } current || !double.IsFinite(position))
        {
            StopHighlight(0);
            return false;
        }
        double next = MusicLyricTiming.Progress(current.Time, current.Duration, position);
        if (!timelineActive || timeline is null || ActualWidth <= 0 || Visibility != Visibility.Visible || next >= 1.0)
        {
            if (animating || Math.Abs(progress - next) >= 1e-6) StopHighlight(next);
            return false;
        }
        bool rtl = FlowDirection == FlowDirection.RightToLeft;
        EnsureClips();
        EnsureClipExpressions(rtl);
        var normalClip = this.normalClip!;
        var highlightClip = this.highlightClip!;
        normalClip.Top = highlightClip.Top = -4f;
        bool rebind = !animating || !ReferenceEquals(boundTimeline, timeline) || boundRtl != rtl;
        if (rebind || !ReferenceEquals(boundTimeline, timeline))
        {
            normalSplitExpression!.SetReferenceParameter("t", timeline);
            highlightSplitExpression!.SetReferenceParameter("t", timeline);
            boundTimeline = timeline;
            rebind = true;
        }
        if (rebind || Math.Abs(boundStart - current.Time) > 1e-6)
        {
            boundStart = current.Time;
            normalSplitExpression!.SetScalarParameter("start", (float)current.Time);
            highlightSplitExpression!.SetScalarParameter("start", (float)current.Time);
            rebind = true;
        }
        if (rebind || Math.Abs(boundDuration - current.Duration) > 1e-6)
        {
            boundDuration = current.Duration;
            float invDur = current.Duration > 0 ? (float)(1.0 / current.Duration) : 1e6f;
            normalSplitExpression!.SetScalarParameter("invDur", invDur);
            highlightSplitExpression!.SetScalarParameter("invDur", invDur);
            rebind = true;
        }
        progress = next;
        if (rebind)
        {
            StopClipAnimations(normalClip);
            StopClipAnimations(highlightClip);
            normalClip.Top = highlightClip.Top = -4f;
            normalClip.StartAnimation("Bottom", normalBottomExpression!);
            highlightClip.StartAnimation("Bottom", highlightBottomExpression!);
            if (rtl)
            {
                normalClip.Left = 0f;
                normalClip.StartAnimation("Right", normalSplitExpression!);
                highlightClip.StartAnimation("Left", highlightSplitExpression!);
                highlightClip.StartAnimation("Right", highlightFullExpression!);
            }
            else
            {
                highlightClip.Left = 0f;
                highlightClip.StartAnimation("Right", highlightSplitExpression!);
                normalClip.StartAnimation("Left", normalSplitExpression!);
                normalClip.StartAnimation("Right", normalFullExpression!);
            }
            normal.Visibility = Visibility.Visible;
            highlighted.Visibility = Visibility.Visible;
            boundRtl = rtl;
            animating = true;
        }
        return true;
    }

    internal void StopHighlight(double? settledProgress = null)
    {
        double target = settledProgress ?? (activeLine ? WordProgress : 0);
        animating = false;
        progress = target;
        if (normalClip is not null) StopClipAnimations(normalClip);
        if (highlightClip is not null) StopClipAnimations(highlightClip);
        ApplyClip(progress);
    }

    private void EnsureClips()
    {
        if (normalClip is null)
        {
            var compositor = normalVisual.Compositor;
            normalClip = compositor.CreateRectangleClip();
            highlightClip = compositor.CreateRectangleClip();
            normalClip.Top = highlightClip.Top = -4f;
        }
        if (!ReferenceEquals(normalVisual.Clip, normalClip)) normalVisual.Clip = normalClip!;
        if (!ReferenceEquals(highlightVisual.Clip, highlightClip)) highlightVisual.Clip = highlightClip!;
    }

    private void EnsureClipExpressions(bool rtl)
    {
        if (normalSplitExpression is not null && expressionRtl == rtl) return;
        DisposeClipExpressions();
        var compositor = normalVisual.Compositor;
        string splitExpr = rtl ? RtlSplitExpression : SplitExpression;
        normalSplitExpression = CreateVisualExpression(compositor, splitExpr, normalVisual);
        highlightSplitExpression = CreateVisualExpression(compositor, splitExpr, highlightVisual);
        normalFullExpression = CreateVisualExpression(compositor, FullWidthExpression, normalVisual);
        highlightFullExpression = CreateVisualExpression(compositor, FullWidthExpression, highlightVisual);
        normalBottomExpression = CreateVisualExpression(compositor, BottomExpression, normalVisual);
        highlightBottomExpression = CreateVisualExpression(compositor, BottomExpression, highlightVisual);
        expressionRtl = rtl;
        boundTimeline = null;
        boundStart = boundDuration = double.NaN;
    }

    private static ExpressionAnimation CreateVisualExpression(Compositor compositor, string expression, Visual visual)
    {
        var animation = compositor.CreateExpressionAnimation(expression);
        animation.SetReferenceParameter("v", visual);
        return animation;
    }

    private void StopClipAnimations(RectangleClip clip)
    {
        clip.StopAnimation("Left");
        clip.StopAnimation("Right");
        clip.StopAnimation("Bottom");
    }

    private void DisposeClipExpressions()
    {
        normalSplitExpression?.Dispose(); normalSplitExpression = null;
        highlightSplitExpression?.Dispose(); highlightSplitExpression = null;
        normalFullExpression?.Dispose(); normalFullExpression = null;
        highlightFullExpression?.Dispose(); highlightFullExpression = null;
        normalBottomExpression?.Dispose(); normalBottomExpression = null;
        highlightBottomExpression?.Dispose(); highlightBottomExpression = null;
    }

    private void ApplyClip(double value)
    {
        progress = value;
        if (!activeLine || !animating && value <= 0)
        {
            normalVisual.Clip = null;
            highlightVisual.Clip = null;
            normal.Visibility = Visibility.Visible;
            highlighted.Visibility = Visibility.Collapsed;
            return;
        }
        if (!animating && value >= 1)
        {
            normalVisual.Clip = null;
            highlightVisual.Clip = null;
            normal.Visibility = Visibility.Collapsed;
            highlighted.Visibility = Visibility.Visible;
            return;
        }
        EnsureClips();
        var normalClip = this.normalClip!;
        var highlightClip = this.highlightClip!;
        normal.Visibility = value < 1 || animating ? Visibility.Visible : Visibility.Collapsed;
        highlighted.Visibility = value > 0 || animating ? Visibility.Visible : Visibility.Collapsed;
        bool rtl = FlowDirection == FlowDirection.RightToLeft;
        float width = (float)ActualWidth;
        float height = (float)ActualHeight;
        float split = width * (float)Math.Clamp(value, 0, 1);
        normalClip.Top = highlightClip.Top = -4f;
        normalClip.Bottom = highlightClip.Bottom = height + 4f;
        if (rtl)
        {
            highlightClip.Left = width - split;
            highlightClip.Right = width;
            normalClip.Left = 0f;
            normalClip.Right = width - split;
        }
        else
        {
            highlightClip.Left = 0f;
            highlightClip.Right = split;
            normalClip.Left = split;
            normalClip.Right = width;
        }
    }
}
