using System.ComponentModel;
using System.Diagnostics;
using System.Numerics;
using System.Text.Json;
using MeowFilm.Desktop;
using Microsoft.UI.Composition;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.UI;

namespace MeowFilm.Capabilities;

internal sealed record FilmComment(double Time, string Mode, uint Color, string Text, int Count)
{
    internal static FilmComment[] Read(JsonElement items)
    {
        var rows = new List<FilmComment>();
        var recent = new Dictionary<(string, string, uint), int>();
        foreach (var item in items.EnumerateArray())
        {
            var row = new FilmComment(FilmJson.Number(item, "timeMs") / 1000, FilmJson.Text(item, "mode"),
                item.GetProperty("color").GetUInt32(), FilmJson.Text(item, "text"), 1);
            var key = (row.Text, row.Mode, row.Color);
            if (recent.TryGetValue(key, out int index) && row.Time - rows[index].Time < 2)
                rows[index] = rows[index] with { Count = rows[index].Count + 1 };
            else { recent[key] = rows.Count; rows.Add(row); }
        }
        return rows.ToArray();
    }
}

internal sealed class FilmDanmakuOverlay : UserControl
{
    private const double LaneGap = 24;
    private const double ScrollDuration = 7;
    private const double FixedDuration = 4;
    private const int MaxPoolSize = 128;
    private const int MaxBrushCacheSize = 256;
    private const string TranslationX = "Translation.X";

    private sealed class DanmakuVisual
    {
        internal readonly TextBlock Label = new()
        {
            IsHitTestVisible = false, TextWrapping = TextWrapping.NoWrap, FontWeight = FontWeights.Normal
        };
        internal readonly Visual Visual;
        internal FilmComment? Comment;
        internal double StartTime, Duration, Width, Y;
        internal int Lane;
        internal bool IsScrolling, IsBottom;
        internal double ExitTime => StartTime + Duration;

        internal DanmakuVisual()
        {
            ElementCompositionPreview.SetIsTranslationEnabled(Label, true);
            Visual = ElementCompositionPreview.GetElementVisual(Label);
        }
    }

    private readonly Canvas surface = new() { Visibility = Visibility.Collapsed };
    private readonly RectangleGeometry clip = new();
    private readonly TextBlock measureLabel = new() { TextWrapping = TextWrapping.NoWrap, FontWeight = FontWeights.Normal };
    private readonly List<DanmakuVisual> active = [];
    private readonly Stack<DanmakuVisual> pool = new();
    private readonly Dictionary<uint, SolidColorBrush> brushCache = new();
    private readonly DispatcherQueueTimer scheduler;
    private DanmakuVisual?[] scrollLanes = [], topLanes = [], bottomLanes = [];
    private FilmPlaybackSession? session;
    private FilmComment[] items = [];
    private FilmDanmakuSettings? preferences;
    private LinearEasingFunction? linearEasing;
    private IDisposable? visibilityObservation;
    private bool hostVisible, clockAdvancing;
    private double anchorMediaTime, anchorRate;
    private long anchorTick;
    private double safeTopInset, safeBottomInset, currentSafeTop;
    private double lastWidth, lastHeight, font, laneHeight;
    private int cursor;
    private int currentLaneCount => scrollLanes.Length;
    private bool IsAdvancing => IsLoaded && hostVisible && session is { HasOutput: true, IsPlaying: true, IsBuffering: false };

    internal FilmDanmakuOverlay()
    {
        Content = surface;
        Clip = clip;
        IsHitTestVisible = false;
        scheduler = DispatcherQueue.CreateTimer();
        scheduler.IsRepeating = false;
        scheduler.Tick += (_, _) => OnSchedulerTick();
        Loaded += (_, _) => visibilityObservation ??= DesktopVisual.ObserveVisibility(this, OnHostVisibilityChanged);
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            visibilityObservation?.Dispose();
            visibilityObservation = null;
            hostVisible = false;
            RebuildLayoutAndRepopulate();
            // Pooled labels also hold element visuals from the outgoing host.
            surface.Children.Clear();
            pool.Clear();
            linearEasing?.Dispose();
            linearEasing = null;
        };
        SizeChanged += (_, _) =>
        {
            if (Math.Abs(lastWidth - ActualWidth) > 0.5 || Math.Abs(lastHeight - ActualHeight) > 0.5)
                RebuildLayoutAndRepopulate();
        };
    }

    internal void Bind(FilmPlaybackSession? value)
    {
        if (ReferenceEquals(session, value)) return;
        if (session is not null)
        {
            session.PropertyChanged -= OnSessionChanged;
            session.PlayerSettings.Changed -= OnSettingsChanged;
        }
        session = value;
        if (value is not null)
        {
            value.PropertyChanged += OnSessionChanged;
            value.PlayerSettings.Changed += OnSettingsChanged;
        }
        RebuildLayoutAndRepopulate();
    }

    internal void SetSafeInsets(double top, double bottom)
    {
        if (Math.Abs(safeTopInset - top) < 1 && Math.Abs(safeBottomInset - bottom) < 1) return;
        safeTopInset = top;
        safeBottomInset = bottom;
        RebuildLayoutAndRepopulate();
    }

    private void OnHostVisibilityChanged(bool visible)
    {
        hostVisible = visible;
        RebuildLayoutAndRepopulate();
    }

    private void OnSettingsChanged()
    {
        var options = session!.PlayerSettings.Current;
        if (preferences is { } previous && options == previous with { Opacity = options.Opacity })
        {
            preferences = options;
            surface.Opacity = options.Opacity / 100d;
            return;
        }
        RebuildLayoutAndRepopulate();
    }

    private void OnSessionChanged(object? sender, PropertyChangedEventArgs args)
    {
        var playback = session!;
        switch (args.PropertyName)
        {
            case nameof(FilmPlaybackSession.Comments):
                RebuildLayoutAndRepopulate();
                break;
            case nameof(FilmPlaybackSession.HasOutput):
                if (!playback.HasOutput || surface.Visibility == Visibility.Collapsed)
                    RebuildLayoutAndRepopulate();
                else
                    SyncPlaybackState(playback);
                break;
            case nameof(FilmPlaybackSession.IsPlaying):
            case nameof(FilmPlaybackSession.IsBuffering):
                SyncPlaybackState(playback);
                break;
            case nameof(FilmPlaybackSession.PlaybackRate):
                if (surface.Visibility == Visibility.Visible && clockAdvancing && IsAdvancing && anchorRate != PlaybackRate(playback))
                {
                    double now = CurrentMediaTime();
                    AnchorClock(playback, now);
                    RefreshActive(now);
                }
                break;
            case nameof(FilmPlaybackSession.Position):
                if (surface.Visibility != Visibility.Visible || !playback.HasOutput) break;
                if (clockAdvancing != IsAdvancing)
                {
                    SyncPlaybackState(playback);
                    break;
                }
                double position = playback.Position;
                if (!clockAdvancing)
                {
                    if (position != anchorMediaTime) RebuildLayoutAndRepopulate();
                    break;
                }
                double drift = position - CurrentMediaTime();
                if (drift < -0.35 || drift > 1)
                    RebuildLayoutAndRepopulate();
                else if (drift > 0.35)
                {
                    AnchorClock(playback, position);
                    RefreshActive(position);
                }
                break;
        }
    }

    private void SyncPlaybackState(FilmPlaybackSession playback)
    {
        if (surface.Visibility != Visibility.Visible || !playback.HasOutput || clockAdvancing == IsAdvancing) return;
        double now = playback.Position;
        double drift = now - CurrentMediaTime();
        if (drift < -0.35 || drift > 1)
        {
            RebuildLayoutAndRepopulate();
            return;
        }
        AnchorClock(playback, now);
        RefreshActive(now);
    }

    private static double PlaybackRate(FilmPlaybackSession playback) => Math.Clamp(playback.PlaybackRate, 0.25, 4.0);

    private double CurrentMediaTime() => clockAdvancing
        ? anchorMediaTime + Stopwatch.GetElapsedTime(anchorTick).TotalSeconds * anchorRate
        : anchorMediaTime;

    private void AnchorClock(FilmPlaybackSession playback, double mediaTime)
    {
        anchorMediaTime = mediaTime;
        anchorTick = Stopwatch.GetTimestamp();
        anchorRate = PlaybackRate(playback);
        clockAdvancing = IsAdvancing;
    }

    private void RebuildLayoutAndRepopulate()
    {
        scheduler.Stop();
        ClearActive();
        clockAdvancing = false;
        lastWidth = ActualWidth;
        lastHeight = ActualHeight;
        preferences = session?.PlayerSettings.Current;
        items = session?.Comments ?? [];
        if (!IsLoaded || !hostVisible || session is not { HasOutput: true, PlayerSettings.Current.Enabled: true, Comments.Length: > 0 } playback)
        {
            surface.Visibility = Visibility.Collapsed;
            return;
        }

        var options = playback.PlayerSettings.Current;
        font = 22 * options.FontScale / 100d;
        laneHeight = font * 1.55;
        double top = Math.Clamp(safeTopInset, 0, Math.Max(0, ActualHeight - laneHeight));
        double bottom = Math.Clamp(safeBottomInset, 0, Math.Max(0, ActualHeight - top - laneHeight));
        double usableHeight = Math.Max(0, ActualHeight - top - bottom);
        currentSafeTop = top;
        int laneCount = ActualWidth > 0 && usableHeight >= laneHeight && laneHeight > 0
            ? Math.Max(0, (int)(usableHeight * options.DisplayArea / (100d * laneHeight))) : 0;
        if (laneCount != currentLaneCount)
        {
            scrollLanes = new DanmakuVisual?[laneCount];
            topLanes = new DanmakuVisual?[laneCount];
            bottomLanes = new DanmakuVisual?[laneCount];
        }
        clip.Rect = new Rect(0, top, Math.Max(0, ActualWidth), Math.Min(usableHeight, laneHeight * laneCount));
        surface.Opacity = options.Opacity / 100d;
        if (currentLaneCount <= 0)
        {
            surface.Visibility = Visibility.Collapsed;
            return;
        }

        surface.Visibility = Visibility.Visible;
        double now = playback.Position;
        AnchorClock(playback, now);
        int low = 0, high = items.Length;
        while (low < high)
        {
            int middle = (low + high) / 2;
            if (items[middle].Time < now - ScrollDuration) low = middle + 1; else high = middle;
        }
        cursor = low;
        EmitDue(now);
        ScheduleNextTick(now);
    }

    private void RefreshActive(double now)
    {
        RecycleExpired(now, clockAdvancing ? 0.01 : 0);
        foreach (var item in active)
            if (item.IsScrolling) PositionVisual(item, now);
        EmitDue(now);
        ScheduleNextTick(now);
    }

    private void OnSchedulerTick()
    {
        if (!IsAdvancing || surface.Visibility != Visibility.Visible || currentLaneCount <= 0) return;
        double now = CurrentMediaTime();
        RecycleExpired(now, 0);
        EmitDue(now);
        ScheduleNextTick(now);
    }

    private void ScheduleNextTick(double now)
    {
        scheduler.Stop();
        if (!IsAdvancing || surface.Visibility != Visibility.Visible || currentLaneCount <= 0) return;
        double nextMedia = cursor < items.Length ? items[cursor].Time : double.PositiveInfinity;
        foreach (var item in active) nextMedia = Math.Min(nextMedia, item.ExitTime);
        if (double.IsPositiveInfinity(nextMedia)) return;
        scheduler.Interval = TimeSpan.FromMilliseconds(Math.Clamp((nextMedia - now) / anchorRate * 1000d, 16d, 60000d));
        scheduler.Start();
    }

    private void EmitDue(double now)
    {
        var options = preferences!;
        while (cursor < items.Length && items[cursor].Time <= now)
        {
            var row = items[cursor++];
            bool isBottom = row.Mode == "bottom";
            bool isScrolling = !isBottom && row.Mode != "top";
            double duration = isScrolling ? ScrollDuration : FixedDuration;
            double remaining = row.Time + duration - now;
            if (remaining <= (isScrolling && clockAdvancing ? 0.01 : 0) ||
                options.BlockColor && row.Color != 0xffffff || options.BlockAdvanced && row.Mode == "advanced" ||
                options.BlockScroll && row.Mode == "scroll" || options.BlockFixed && !isScrolling) continue;

            string displayText = row.Count > 1 && !options.BlockRepeatCount ? $"{row.Text} ×{row.Count}" : row.Text;
            measureLabel.FontSize = font;
            measureLabel.Text = displayText;
            measureLabel.Measure(new Size(double.PositiveInfinity, laneHeight));
            double width = measureLabel.DesiredSize.Width;
            var lanes = Lanes(isScrolling, isBottom);
            int lane = isScrolling ? TryAcquireScrollLane(row.Time, width, now) : Array.IndexOf(lanes, null);
            if (lane < 0) continue;

            if (!pool.TryPop(out var item))
            {
                item = new DanmakuVisual();
                surface.Children.Add(item.Label);
            }
            item.Comment = row;
            item.StartTime = row.Time;
            item.Duration = duration;
            item.Width = width;
            item.Lane = lane;
            item.IsScrolling = isScrolling;
            item.IsBottom = isBottom;
            item.Y = currentSafeTop + (isBottom ? currentLaneCount - 1 - lane : lane) * laneHeight;
            item.Label.Text = displayText;
            item.Label.FontSize = font;
            item.Label.Foreground = GetBrush(row.Color);
            item.Label.Visibility = Visibility.Visible;
            lanes[lane] = item;
            active.Add(item);
            PositionVisual(item, now);
        }
    }

    private DanmakuVisual?[] Lanes(bool isScrolling, bool isBottom) => isScrolling ? scrollLanes : isBottom ? bottomLanes : topLanes;

    private int TryAcquireScrollLane(double start, double width, double now)
    {
        double head = ComputeScrollX(width, start, ScrollDuration, now);
        for (int lane = 0; lane < scrollLanes.Length; ++lane)
        {
            if (scrollLanes[lane] is not { } prev) return lane;
            double end = Math.Min(prev.ExitTime, start + ScrollDuration);
            if (end <= now) return lane;
            // Relative motion is linear, so checking both ends covers the entire shared interval.
            if (ComputeScrollX(prev.Width, prev.StartTime, prev.Duration, now) + prev.Width <= head - LaneGap &&
                ComputeScrollX(prev.Width, prev.StartTime, prev.Duration, end) + prev.Width <=
                    ComputeScrollX(width, start, ScrollDuration, end) - LaneGap) return lane;
        }
        return -1;
    }

    private double ComputeScrollX(double width, double start, double duration, double time) =>
        ActualWidth - (ActualWidth + width) * (time - start) / duration;

    private void PositionVisual(DanmakuVisual item, double now)
    {
        float x = (float)(item.IsScrolling ? ComputeScrollX(item.Width, item.StartTime, item.Duration, now) : (ActualWidth - item.Width) / 2);
        var visual = item.Visual;
        visual.StopAnimation(TranslationX);
        visual.Properties.InsertVector3("Translation", new Vector3(x, (float)item.Y, 0));
        if (!item.IsScrolling || !clockAdvancing) return;

        var compositor = visual.Compositor;
        linearEasing ??= compositor.CreateLinearEasingFunction();
        using var animation = compositor.CreateScalarKeyFrameAnimation();
        animation.InsertKeyFrame(0, x);
        animation.InsertKeyFrame(1, (float)-item.Width, linearEasing);
        animation.Duration = TimeSpan.FromSeconds((item.ExitTime - now) / anchorRate);
        visual.StartAnimation(TranslationX, animation);
    }

    private SolidColorBrush GetBrush(uint color)
    {
        color &= 0xffffffu;
        if (brushCache.TryGetValue(color, out var brush)) return brush;
        brush = new SolidColorBrush(Color.FromArgb(255, (byte)(color >> 16), (byte)(color >> 8), (byte)color));
        if (brushCache.Count < MaxBrushCacheSize) brushCache.Add(color, brush);
        return brush;
    }

    private void RecycleExpired(double now, double minimumRemaining)
    {
        for (int i = active.Count - 1; i >= 0; --i)
        {
            var item = active[i];
            if (item.ExitTime - now > (item.IsScrolling ? minimumRemaining : 0)) continue;
            Recycle(item);
            active.RemoveAt(i);
        }
    }

    private void Recycle(DanmakuVisual item)
    {
        item.Visual.StopAnimation(TranslationX);
        item.Visual.Properties.InsertVector3("Translation", Vector3.Zero);
        var lanes = Lanes(item.IsScrolling, item.IsBottom);
        if (ReferenceEquals(lanes[item.Lane], item)) lanes[item.Lane] = null;
        item.Comment = null;
        item.Lane = -1;
        item.Label.Visibility = Visibility.Collapsed;
        if (pool.Count < MaxPoolSize) pool.Push(item);
        else surface.Children.Remove(item.Label);
    }

    private void ClearActive()
    {
        foreach (var item in active) Recycle(item);
        active.Clear();
        Array.Clear(scrollLanes);
        Array.Clear(topLanes);
        Array.Clear(bottomLanes);
    }
}
