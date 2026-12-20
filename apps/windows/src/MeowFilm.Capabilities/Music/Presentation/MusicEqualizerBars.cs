using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

/// <summary>Three-bar playing indicator. The render thread animates the bars; no dispatcher timers or polling.</summary>
public sealed class MusicEqualizerBars : Grid
{
    public static readonly DependencyProperty IsPlayingProperty = DependencyProperty.Register(nameof(IsPlaying), typeof(bool),
        typeof(MusicEqualizerBars), new PropertyMetadata(false, (owner, _) => ((MusicEqualizerBars)owner).ApplyState()));
    public static readonly DependencyProperty BarBrushProperty = DependencyProperty.Register(nameof(BarBrush), typeof(Brush),
        typeof(MusicEqualizerBars), new PropertyMetadata(null, (owner, _) => ((MusicEqualizerBars)owner).ApplyBrush()));

    public bool IsPlaying { get => (bool)GetValue(IsPlayingProperty); set => SetValue(IsPlayingProperty, value); }
    public Brush? BarBrush { get => (Brush?)GetValue(BarBrushProperty); set => SetValue(BarBrushProperty, value); }

    private static readonly double[] RestingScale = [0.34, 0.62, 0.46];
    private static readonly double[] PeakScale = [1.0, 0.92, 1.0];
    private static readonly TimeSpan[] Periods = [TimeSpan.FromMilliseconds(620), TimeSpan.FromMilliseconds(820), TimeSpan.FromMilliseconds(720)];

    private readonly Border[] bars = new Border[3];
    private readonly Visual[] visuals = new Visual[3];
    private readonly ScalarKeyFrameAnimation[] animations = new ScalarKeyFrameAnimation[3];
    private bool animating;

    public MusicEqualizerBars()
    {
        ColumnSpacing = 2;
        Width = 12;
        Height = 12;
        VerticalAlignment = VerticalAlignment.Center;
        HorizontalAlignment = HorizontalAlignment.Center;
        IsHitTestVisible = false;
        for (int index = 0; index < 3; index++)
        {
            ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var bar = new Border { VerticalAlignment = VerticalAlignment.Stretch, CornerRadius = new CornerRadius(1) };
            SetColumn(bar, index);
            bars[index] = bar;
            Children.Add(bar);
        }
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) => ApplyState());
        Loaded += (_, _) => ApplyState();
        Unloaded += (_, _) => Stop();
        SizeChanged += (_, _) => { if (animating) ApplyCenterPoints(); };
        EffectiveViewportChanged += (_, args) => { if (args.EffectiveViewport.Width <= 0 || args.EffectiveViewport.Height <= 0) Stop(); else ApplyState(); };
        ApplyBrush();
    }

    private void ApplyBrush()
    {
        foreach (var bar in bars) bar.Background = BarBrush;
    }

    private void ApplyState()
    {
        if (!IsLoaded || Visibility != Visibility.Visible) { Stop(); return; }
        if (IsPlaying) Start();
        else { Stop(); Rest(); }
    }

    private void Rest()
    {
        for (int index = 0; index < 3; index++) SetBarScale(index, RestingScale[index]);
    }

    private void Start()
    {
        if (animating) return;
        animating = true;
        for (int index = 0; index < 3; index++)
        {
            var visual = ElementCompositionPreview.GetElementVisual(bars[index]);
            visuals[index] = visual;
            var animation = visual.Compositor.CreateScalarKeyFrameAnimation();
            animation.Duration = Periods[index];
            animation.IterationBehavior = AnimationIterationBehavior.Forever;
            animation.InsertKeyFrame(0f, (float)RestingScale[index]);
            animation.InsertKeyFrame(0.35f, (float)PeakScale[index]);
            animation.InsertKeyFrame(0.7f, (float)(RestingScale[index] * 0.55));
            animation.InsertKeyFrame(1f, (float)RestingScale[index]);
            animations[index] = animation;
            visual.StartAnimation("Scale.Y", animation);
        }
        ApplyCenterPoints();
    }

    private void ApplyCenterPoints()
    {
        for (int index = 0; index < 3; index++)
            if (visuals[index] is { } visual && bars[index].ActualHeight > 0)
                visual.CenterPoint = new Vector3((float)(bars[index].ActualWidth / 2), (float)bars[index].ActualHeight, 0f);
    }

    private void SetBarScale(int index, double value)
    {
        var visual = visuals[index] ??= ElementCompositionPreview.GetElementVisual(bars[index]);
        visual.CenterPoint = new Vector3((float)(bars[index].ActualWidth / 2), (float)bars[index].ActualHeight, 0f);
        visual.Scale = new Vector3(1f, (float)value, 1f);
    }

    private void Stop()
    {
        if (!animating) return;
        animating = false;
        for (int index = 0; index < 3; index++)
        {
            if (visuals[index] is not { } visual) continue;
            visual.StopAnimation("Scale.Y");
            visual.Scale = new Vector3(1f, (float)RestingScale[index], 1f);
        }
    }
}
