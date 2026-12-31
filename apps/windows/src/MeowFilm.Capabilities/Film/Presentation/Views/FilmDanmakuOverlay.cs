using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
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
    private sealed class Lane
    {
        internal readonly TranslateTransform Transform = new();
        internal readonly TextBlock Label = new() { IsHitTestVisible = false };
        internal FilmComment? Comment;
        internal double Width;
    }
    private readonly Canvas surface = new();
    private readonly RectangleGeometry clip = new();
    private readonly List<Lane> lanes = [];
    private FilmPlaybackSession? session;
    private bool rendering;
    private FilmComment[] items = [];
    private FilmDanmakuSettings? preferences;
    private double previous = -1;
    private int cursor;
    private double safeTopInset, safeBottomInset;
    internal FilmDanmakuOverlay()
    {
        Content = surface;
        Clip = clip;
        IsHitTestVisible = false;
        SizeChanged += (_, _) => { previous = -1; Refresh(); };
        Loaded += (_, _) => Refresh();
        Unloaded += (_, _) => Stop();
    }
    internal void Bind(FilmPlaybackSession? value)
    {
        if (session is not null)
        {
            session.PropertyChanged -= Changed;
            session.PlayerSettings.Changed -= Refresh;
        }
        session = value;
        if (value is not null)
        {
            value.PropertyChanged += Changed;
            value.PlayerSettings.Changed += Refresh;
        }
        Refresh();
    }
    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (args.PropertyName is nameof(FilmPlaybackSession.IsPlaying) or nameof(FilmPlaybackSession.HasOutput) or
            nameof(FilmPlaybackSession.Comments) || !rendering && args.PropertyName == nameof(FilmPlaybackSession.Position))
            Refresh();
    }
    private void Stop()
    {
        if (rendering) CompositionTarget.Rendering -= Frame;
        rendering = false;
    }
    private void Refresh()
    {
        if (!IsLoaded || session is not { HasOutput: true, PlayerSettings.Current.Enabled: true, Comments.Length: > 0 })
        {
            Stop();
            surface.Visibility = Visibility.Collapsed;
            return;
        }
        if (!ReferenceEquals(items, session.Comments) || preferences != session.PlayerSettings.Current)
        {
            items = session.Comments;
            preferences = session.PlayerSettings.Current;
            previous = -1;
        }
        surface.Visibility = Visibility.Visible;
        if (!session.IsPlaying) Stop();
        else if (!rendering) { rendering = true; CompositionTarget.Rendering += Frame; }
        Render();
    }
    private void Frame(object? sender, object args) => Render();
    internal void SetSafeInsets(double top, double bottom)
    {
        if (Math.Abs(safeTopInset - top) < 1 && Math.Abs(safeBottomInset - bottom) < 1) return;
        safeTopInset = top; safeBottomInset = bottom; previous = -1; Refresh();
    }
    private void Render()
    {
        if (session is null || preferences is not { } options || ActualWidth <= 0) return;
        double time = session.Position;
        if (time == previous) return;
        double font = 22 * options.FontScale / 100d, height = font * 1.55;
        double top = Math.Clamp(safeTopInset, 0, Math.Max(0, ActualHeight - height));
        double bottom = Math.Clamp(safeBottomInset, 0, Math.Max(0, ActualHeight - top - height));
        double usableHeight = Math.Max(height, ActualHeight - top - bottom);
        int count = Math.Max(1, (int)(usableHeight * options.DisplayArea / (100 * height)));
        if (previous < 0 || time < previous || time - previous > 1)
        {
            foreach (var lane in lanes) { lane.Comment = null; lane.Label.Visibility = Visibility.Collapsed; }
            clip.Rect = new(0, top, ActualWidth, Math.Min(usableHeight, height * count));
            surface.Opacity = options.Opacity / 100d;
            int low = 0, high = items.Length;
            while (low < high)
            {
                int middle = (low + high) / 2;
                if (items[middle].Time < time - 7) low = middle + 1; else high = middle;
            }
            cursor = low;
        }
        previous = time;
        foreach (var lane in lanes)
        {
            if (lane.Comment is not { } row) continue;
            if (time - row.Time >= Duration(row))
            {
                lane.Comment = null;
                lane.Label.Visibility = Visibility.Collapsed;
            }
            else Position(lane, row);
        }
        while (cursor < items.Length && items[cursor].Time <= time)
        {
            var row = items[cursor++];
            if (time - row.Time >= Duration(row) || options.BlockColor && row.Color != 0xffffff ||
                options.BlockAdvanced && row.Mode == "advanced" || options.BlockScroll && row.Mode == "scroll" ||
                options.BlockFixed && row.Mode is "top" or "bottom") continue;
            for (int i = 0; i < count; ++i)
            {
                int index = row.Mode == "bottom" ? count - 1 - i : i;
                while (lanes.Count <= index)
                {
                    var fresh = new Lane();
                    fresh.Label.RenderTransform = fresh.Transform;
                    surface.Children.Add(fresh.Label);
                    lanes.Add(fresh);
                }
                var lane = lanes[index];
                if (lane.Comment is not null) continue;
                lane.Comment = row;
                lane.Label.Visibility = Visibility.Visible;
                lane.Label.Text = row.Count > 1 && !options.BlockRepeatCount ? $"{row.Text} ×{row.Count}" : row.Text;
                lane.Label.FontSize = font;
                lane.Label.Foreground = new SolidColorBrush(Color.FromArgb(255, (byte)(row.Color >> 16), (byte)(row.Color >> 8), (byte)row.Color));
                lane.Label.Measure(new(double.PositiveInfinity, height));
                lane.Width = lane.Label.DesiredSize.Width;
                lane.Transform.Y = top + index * height;
                Position(lane, row);
                break;
            }
        }
        static double Duration(FilmComment row) => row.Mode is "top" or "bottom" ? 4 : 7;
        void Position(Lane lane, FilmComment row) => lane.Transform.X = row.Mode is "top" or "bottom"
            ? (ActualWidth - lane.Width) / 2 : ActualWidth - (ActualWidth + lane.Width) * (time - row.Time) / Duration(row);
    }
}
