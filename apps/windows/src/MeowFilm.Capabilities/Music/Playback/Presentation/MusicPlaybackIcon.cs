using MeowFilm.Desktop;
// SPDX-License-Identifier: GPL-3.0-only
// iWebPlus-derived heart/FM/scene artwork retains Apache-2.0 attribution; see LICENSES/NOTICE.md.
using Microsoft.UI.Xaml;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

/// <summary>Retained WinUI vector artwork for playback modes and FM scenes.</summary>
public sealed class MusicPlaybackIcon : UserControl
{
    public static readonly DependencyProperty KeyProperty = DependencyProperty.Register(nameof(Key),
        typeof(string), typeof(MusicPlaybackIcon), new PropertyMetadata("", (owner, _) => ((MusicPlaybackIcon)owner).Rebuild()));
    public string Key { get => (string)GetValue(KeyProperty); set => SetValue(KeyProperty, value); }
    private sealed record Shape(string? Data = null, double StrokeWidth = 0, bool Round = true,
        string? Label = null, double X = 0, double Baseline = 0, double Size = 0,
        double RotationAngle = 0, double RotationCenterX = 0, double RotationCenterY = 0);
    private sealed record Icon(double Viewport, Shape[] Shapes);
    private static readonly IReadOnlyDictionary<string, Icon> Icons = CreateIcons();
    private readonly List<TextBlock> textElements = [];
    private readonly List<(Microsoft.UI.Xaml.Shapes.Path Path, bool IsStroke)> pathElements = [];
    public MusicPlaybackIcon()
    {
        Width = Height = 20; IsTabStop = false; IsHitTestVisible = false;
        Visibility = Visibility.Collapsed;
        RegisterPropertyChangedCallback(ForegroundProperty, (_, _) => UpdateForeground());
        Loaded += (_, _) => UpdateForeground();
        ActualThemeChanged += (_, _) => UpdateForeground();
    }
    private void Rebuild()
    {
        textElements.Clear();
        pathElements.Clear();
        if (!Icons.TryGetValue(Key, out var icon))
        {
            Content = null;
            Visibility = Visibility.Collapsed;
            return;
        }
        Visibility = Visibility.Visible;
        var canvas = new Canvas { Width = icon.Viewport, Height = icon.Viewport };
        foreach (var shape in icon.Shapes)
        {
            if (shape.Label is { } label)
            {
                var text = new TextBlock
                {
                    Text = label,
                    FontSize = shape.Size,
                    FontWeight = FontWeights.Normal,
                    Foreground = Foreground,
                    RenderTransform = shape.RotationAngle != 0
                        ? new RotateTransform { Angle = shape.RotationAngle, CenterX = shape.RotationCenterX, CenterY = shape.RotationCenterY }
                        : null
                };
                text.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
                Canvas.SetLeft(text, shape.X - text.DesiredSize.Width / 2);
                Canvas.SetTop(text, shape.Baseline - text.BaselineOffset);
                canvas.Children.Add(text);
                textElements.Add(text);
            }
            else
            {
                bool isStroke = shape.StrokeWidth > 0;
                var path = new Microsoft.UI.Xaml.Shapes.Path
                {
                    Data = DesktopVisual.Geometry(shape.Data!),
                    Fill = isStroke ? null : Foreground,
                    Stroke = isStroke ? Foreground : null,
                    StrokeThickness = shape.StrokeWidth,
                    StrokeStartLineCap = shape.Round ? PenLineCap.Round : PenLineCap.Flat,
                    StrokeEndLineCap = shape.Round ? PenLineCap.Round : PenLineCap.Flat,
                    StrokeLineJoin = shape.Round ? PenLineJoin.Round : PenLineJoin.Miter
                };
                canvas.Children.Add(path);
                pathElements.Add((path, isStroke));
            }
        }
        Content = new Viewbox { Child = canvas, Stretch = Stretch.Uniform };
    }
    private void UpdateForeground()
    {
        var brush = Foreground;
        foreach (var text in textElements) text.Foreground = brush;
        foreach (var (path, isStroke) in pathElements)
        {
            if (isStroke) path.Stroke = brush;
            else path.Fill = brush;
        }
    }
    private static Shape Fill(string data) => new(Data: data);
    private static Shape Stroke(string data, double width, bool round = true) => new(Data: data, StrokeWidth: width, Round: round);
    private static Shape Text(string value, double x, double baseline, double size,
        double rotationAngle = 0, double rotationCenterX = 0, double rotationCenterY = 0) =>
        new(Label: value, X: x, Baseline: baseline, Size: size,
            RotationAngle: rotationAngle, RotationCenterX: rotationCenterX, RotationCenterY: rotationCenterY);

    private static IReadOnlyDictionary<string, Icon> CreateIcons()
    {
        // Ordinary modes use rounded circular arcs with separated tangent arrow cues.
        var repeat = Stroke("M 5.9 5.9 A 8.4 8.4 0 1 1 5.9 18.1", 1.8);
        var repeatArrow = Stroke("M 4.2 5.8 L 4.2 9.8 L 8 9.8", 1.8);
        var singleOne = Stroke("M 10.6 9.6 L 12 8.5 L 12 15.5 M 10.4 15.5 L 13.6 15.5", 1.6);
        const string lyricFive = "M 14.4 8.7 L 10.5 8.7 L 10.2 11.2 C 11.3 10.6 14 10.7 14.5 12.4 C 15 14.2 13.5 15.3 11.7 15.2 C 10.7 15.1 10 14.7 9.5 14";
        var fm = Stroke("M 12 12 C 9 7 7 7 5 8 C 1 10 1 14 5 16 C 7 17 9 17 12 12 C 15 7 17 7 19 8 C 23 10 23 14 19 16 C 17 17 15 17 12 12 Z", 1.8, round: false);
        return new Dictionary<string, Icon>(StringComparer.Ordinal)
        {
            ["repeat"] = new(24, [repeat, repeatArrow]),
            ["single"] = new(24, [repeat, repeatArrow, singleOne]),
            ["shuffle"] = new(24, [
                Stroke("M 2.8 6.5 L 5.6 6.5 C 9.2 6.5 14.8 17.5 18.4 17.5 L 20.8 17.5 M 2.8 17.5 L 5.6 17.5 C 8.2 17.5 9.6 15.9 10.9 14 M 13.1 10 C 14.4 8.1 15.8 6.5 18.4 6.5 L 20.8 6.5", 1.8),
                Stroke("M 18.5 3.8 L 21.2 6.5 L 18.5 9.2 M 18.5 14.8 L 21.2 17.5 L 18.5 20.2", 1.8)]),
            ["heartbeat"] = new(24, [
                Stroke("M 20.6 6 C 19.1 4.4 16.9 4.2 15.2 5.3 C 14.1 6 13 6.9 12 8 C 11 6.9 9.9 6 8.8 5.3 C 7.1 4.2 4.9 4.4 3.4 6 C 1.8 7.7 2.1 10 3.8 11.7 L 12 19.8 L 20.2 11.7 C 21.9 10 22.2 7.7 20.6 6 Z", 1.7),
                Stroke("M 3.4 12 L 7.6 12 L 9.5 8.5 L 13.3 16.3 L 15.1 12 L 20.6 12", 1.8)]),
            ["lyric-delay"] = new(24, [
                Stroke("M 5.7 6.1 A 8.8 8.8 0 1 1 5.7 17.9", 1.2),
                Stroke("M 5.1 5.7 L 7.7 6.1 L 6.8 8.5", 1.2),
                Stroke(lyricFive, 1.2)]),
            ["lyric-advance"] = new(24, [
                Stroke("M 18.3 6.1 A 8.8 8.8 0 1 0 18.3 17.9", 1.2),
                Stroke("M 18.9 5.7 L 16.3 6.1 L 17.2 8.5", 1.2),
                Stroke(lyricFive, 1.2)]),
            ["lyric-translation"] = new(24, [Stroke("M 3.5 5.5 L 14.5 5.5 M 9 3.2 L 9 5.5 M 11.8 5.5 C 10.8 11 8 13.8 3.5 15.8 M 5.5 8.2 C 6.6 11.8 9.2 13.8 12 15.6 M 13.2 20.5 L 17 10.5 L 20.8 20.5 M 14.6 17 L 19.4 17", 1.25)]),
            ["fm"] = new(24, [fm]),
            ["sparkles"] = new(24, [
                Fill("F1 M 12 3 Q 13.4 9.6 20 11 Q 13.4 12.4 12 19 Q 10.6 12.4 4 11 Q 10.6 9.6 12 3 Z M 20 1 Q 20.5 3.5 23 4 Q 20.5 4.5 20 7 Q 19.5 4.5 17 4 Q 19.5 3.5 20 1 Z M 4 17 Q 4.7 20.3 8 21 Q 4.7 21.7 4 24 Q 3.3 21.7 0 21 Q 3.3 20.3 4 17 Z")]),
            ["return"] = new(24, [Stroke("M 8 4 L 3 9 L 8 14 M 3 9 L 15 9 A 6 6 0 0 1 15 21 L 11 21", 1.8)]),
            // Valid official FM scenes, preserving official key spellings.
            ["EXERCISE"] = new(32, [
                Fill("F1 M 23 5 A 3 3 0 1 0 17 5 A 3 3 0 1 0 23 5 Z"),
                Stroke("M 19 11 L 15 18 L 20 22 L 22 28 M 14 19 L 10 24 L 5 24 M 19 11 L 12 9 L 7 12 M 19 11 L 23 14 L 28 11", 3.5)]),
            ["SLEEP_HELP"] = new(32, [
                Fill("F1 M 28 18 A 12 12 0 0 1 14 4 A 12 12 0 1 0 28 18 Z"),
                Stroke("M 22 4 L 28 4 L 22 11 L 28 11", 2)]),
            ["RELAX"] = new(32, [
                Fill("F1 M 20 7 A 3 3 0 1 0 14 7 A 3 3 0 1 0 20 7 Z"),
                Stroke("M 17 13 L 13 20 L 21 19 L 23 14 M 17 13 L 11 14 L 6 8 M 17 13 L 23 10 L 27 4 M 3 10 C 9 23 23 25 29 8 M 13 25 L 11 29 M 22 24 L 23 29", 2.8)]),
            ["FOCUS"] = new(32, [
                Fill("F1 M 7 6 L 21 9 L 21 29 L 7 26 Q 4 25.5 4 22 L 4 10 Q 4 6 7 6 Z"),
                Stroke("M 7 6 L 7 4 L 25 7 Q 27 7.3 27 9 L 27 25", 2.5)]),
            ["SWEET"] = new(32, [
                Stroke("M 13 22 L 5 15 C -1 9 7 3 12 8 L 13 9 L 14 8 C 18 4 24 8 22 13", 2.5),
                Fill("F1 M 22 28 L 14 20 C 9 15 16 9 20 13 L 22 15 L 24 13 C 28 9 34 15 29 20 Z")]),
            ["RHYTHM_BLUES"] = new(32, [
                Fill("F1 M 27 8 A 6 6 0 1 0 15 8 A 6 6 0 1 0 27 8 Z"),
                Stroke("M 16 12 L 7 22 L 11 25 L 22 15 M 9 26 C 6 30 11 31 14 28 L 21 20 Q 25 16 28 19", 2.5)]),
            ["GAMES"] = new(32, [
                Fill("F0 M 10 7 L 22 7 C 27 7 29 12 30 22 C 31 29 25 30 22 24 L 20 21 L 12 21 L 10 24 C 7 30 1 29 2 22 C 3 12 5 7 10 7 Z M 8 12 L 8 15 L 5 15 L 5 18 L 8 18 L 8 21 L 11 21 L 11 18 L 14 18 L 14 15 L 11 15 L 11 12 Z M 21 12 A 1.5 1.5 0 1 0 21 15 A 1.5 1.5 0 0 0 21 12 Z M 26 17 A 1.5 1.5 0 1 0 26 20 A 1.5 1.5 0 0 0 26 17 Z")]),
            ["RAP"] = new(32, [
                Stroke("M 7 3 C 8 13 22 15 25 3 M 3 14 L 27 9 L 30 25 L 6 30 Z", 2.5),
                Text("RICH", 17, 23, 8, rotationAngle: -12, rotationCenterX: 17, rotationCenterY: 20)]),
            ["K_POP"] = new(32, [
                Text("한", 16, 26, 28)]),
            ["ELECTRONIC"] = new(32, [
                Fill("F1 M 4 17 L 10 17 L 10 22 L 4 22 Z M 4 24 L 10 24 L 10 29 L 4 29 Z M 4 10 L 10 10 L 10 15 L 4 15 Z M 13 24 L 19 24 L 19 29 L 13 29 Z M 13 17 L 19 17 L 19 22 L 13 22 Z M 22 24 L 28 24 L 28 29 L 22 29 Z M 22 17 L 28 17 L 28 22 L 22 22 Z M 22 10 L 28 10 L 28 15 L 22 15 Z M 22 3 L 28 3 L 28 8 L 22 8 Z")]),
            ["COMMUTE"] = new(32, [
                Fill("F0 M 9 3 L 23 3 A 5 5 0 0 1 28 8 L 28 25 A 3 3 0 0 1 25 28 L 25 30 L 21 30 L 21 28 L 11 28 L 11 30 L 7 30 L 7 28 A 3 3 0 0 1 4 25 L 4 8 A 5 5 0 0 1 9 3 Z M 11 5 L 11 7 L 21 7 L 21 5 Z M 7 10 L 7 19 Q 16 22 25 19 L 25 10 Z M 7 23 L 7 25 L 12 25 L 12 23 Z M 20 23 L 20 25 L 25 25 L 25 23 Z")]),
            ["ROCK"] = new(32, [
                Stroke("M 6 18 L 6 9 A 2 2 0 0 1 10 9 L 10 17 A 2 2 0 0 0 14 17 L 14 14 A 2 2 0 0 0 10 14 M 14 17 A 2 2 0 0 0 18 17 L 18 13 A 2 2 0 0 0 14 13 M 18 15 L 18 4 A 2 2 0 0 1 22 4 L 22 16 M 6 18 C 6 25 9 29 15 29 C 22 29 25 24 27 17 C 28 14 24 12 22 15 L 17 20", 2.3)]),
            ["CHINESE"] = new(32, [
                Stroke("M 7 3 L 25 3 A 3 3 0 0 1 28 6 L 28 26 A 3 3 0 0 1 25 29 L 7 29 A 3 3 0 0 1 4 26 L 4 6 A 3 3 0 0 1 7 3 Z", 2),
                Text("中", 16, 24, 23)]),
            ["ENGLISH"] = new(32, [
                Text("En", 16, 26, 25)]),
            ["YUEYU"] = new(32, [
                Text("勁", 16, 26, 28)]),
            ["MANYAO"] = new(32, [
                Text("DJ", 16, 26, 27)]),
            ["JINGDIAN"] = new(32, [
                Fill("F0 M 5 5 L 27 5 A 3 3 0 0 1 30 8 L 30 25 A 3 3 0 0 1 27 28 L 5 28 A 3 3 0 0 1 2 25 L 2 8 A 3 3 0 0 1 5 5 Z M 10 11 A 5 5 0 1 0 10 21 L 22 21 A 5 5 0 1 0 22 11 Z"),
                Fill("F1 M 12.5 16 A 2.5 2.5 0 1 0 7.5 16 A 2.5 2.5 0 1 0 12.5 16 Z"),
                Fill("F1 M 24.5 16 A 2.5 2.5 0 1 0 19.5 16 A 2.5 2.5 0 1 0 24.5 16 Z")]),
            ["LIGHT"] = new(32, [
                Fill("F1 M 28 3 C 9 3 3 11 7 21 L 22 9 L 10 24 C 21 26 27 17 28 3 Z"),
                Stroke("M 5 29 C 8 21 14 15 22 9", 2.2)]),
            ["GUOFENG"] = new(32, [
                Fill("F0 M 2 14 Q 16 -4 30 14 L 16 27 Z M 9 15 L 14 23 L 11 13 Z M 15 11 L 15 23 L 17 23 L 17 11 Z M 23 13 L 18 23 L 25 15 Z")]),
            ["FOLK"] = new(32, [
                Fill("F0 M 13 13 C 9 8 3 12 5 16 C 0 18 1 24 5 27 C 10 31 16 28 17 24 C 22 25 25 19 20 16 L 27 9 L 24 6 Z M 12 16 A 3 3 0 1 0 12 22 A 3 3 0 0 0 12 16 Z"),
                Fill("F1 M 24 6 L 28 2 L 30 4 L 26 8 Z")]),
            ["ACG"] = new(32, [
                Fill("F1 M 2 28 L 12 4 L 22 4 L 27 13 L 21 13 L 18 8 L 15 8 L 8 28 Z"),
                Stroke("M 22 17 L 15 17 L 11 28 L 18 28 M 27 17 L 23 17 L 21 28 L 29 28 L 27 22 L 24 22", 2.4)]),
            ["GUDIAN"] = new(32, [
                Fill("F0 M 5 15 L 27 15 A 3 3 0 0 1 30 18 L 30 23 L 2 23 L 2 18 A 3 3 0 0 1 5 15 Z M 5 18 L 5 20 L 27 20 L 27 18 Z"),
                Stroke("M 4 15 L 23 3 M 20 5 L 26 15 M 7 24 L 7 29 M 24 24 L 24 29", 2.7)]),
            ["JAZZ"] = new(32, [
                Fill("F1 M 24 3 C 19 1 16 4 16 10 L 16 21 A 3 3 0 0 1 10 21 L 10 14 L 2 14 L 5 24 C 7 32 21 32 22 22 L 22 10 C 22 8 24 8 25 9 L 25 12 L 29 12 L 29 8 C 29 6 27 3 24 3 Z")]),
            ["JAPANESE"] = new(32, [
                Fill("F1 M 16 13 C 9 7 13 0 16 5 C 19 0 23 7 16 13 Z M 19 15 C 22 6 30 8 26 12 C 32 13 26 20 19 15 Z M 18 19 C 27 19 27 28 23 25 C 24 31 16 28 18 19 Z M 14 19 C 16 28 8 31 9 25 C 5 28 5 19 14 19 Z M 13 15 C 6 20 0 13 6 12 C 2 8 10 6 13 15 Z"),
                Fill("F1 M 17.5 16 A 1.5 1.5 0 1 0 14.5 16 A 1.5 1.5 0 1 0 17.5 16 Z")]),
            ["GLOBAL"] = new(32, [
                Stroke("M 28 16 A 12 12 0 1 0 4 16 A 12 12 0 1 0 28 16 Z", 2.5),
                Fill("F1 M 9 6 L 15 4 L 16 9 L 11 12 L 12 17 L 6 15 L 5 11 Z M 17 14 L 24 15 L 27 20 L 21 27 L 18 24 L 18 20 L 14 18 Z")]),
            ["FRANCH"] = new(32, [
                Fill("F0 M 15 2 L 17 2 L 18 11 L 21 19 L 30 30 L 23 30 L 19 24 L 13 24 L 9 30 L 2 30 L 11 19 L 14 11 Z M 16 11 L 14 18 L 18 18 Z M 13 20 L 12 22 L 20 22 L 19 20 Z"),
                Stroke("M 10 19 L 22 19 M 13 11 L 19 11", 1.8)]),
            ["BLUE"] = new(32, [
                Fill("F0 M 7 5 L 25 5 L 30 14 L 30 25 L 2 25 L 2 14 Z M 8 8 L 5 14 L 27 14 L 24 8 Z M 5 17 L 5 22 L 8 22 L 8 17 Z M 10 17 L 10 22 L 13 22 L 13 17 Z M 15 17 L 15 22 L 18 22 L 18 17 Z M 20 17 L 20 22 L 23 22 L 23 17 Z M 25 17 L 25 22 L 27 22 L 27 17 Z")]),
            ["DANCE"] = new(32, [
                Fill("F1 M 21 5 A 3 3 0 1 0 15 5 A 3 3 0 1 0 21 5 Z"),
                Stroke("M 17 11 L 14 18 M 17 11 L 10 13 L 6 9 M 17 11 L 24 6 L 26 2 M 15 24 L 13 30 M 18 24 L 22 28", 2.8),
                Fill("F1 M 14 16 L 23 23 C 18 27 12 26 8 22 Z")]),
            ["LATIN"] = new(32, [
                Fill("F1 M 12 3 L 5 22 L 25 22 L 25 19 L 10 19 L 16 3 Z"),
                Text("ATIN", 16, 30, 8)]),
            ["PUNK"] = new(32, [
                Fill("F0 M 3 17 L 17 10 L 20 13 L 27 3 L 30 5 L 21 15 L 17 30 L 12 20 Z M 13 15 L 18 20 L 20 15 L 17 12 Z")]),
            ["COUNTRY"] = new(32, [
                Fill("F0 M 2 13 L 13 3 L 24 13 L 21 13 L 21 29 L 5 29 L 5 13 Z M 10 19 L 10 29 L 16 29 L 16 19 Z"),
                Fill("F1 M 27 9 L 23 17 L 25 17 L 22 24 L 26 24 L 26 29 L 28 29 L 28 24 L 31 24 L 28 17 L 30 17 Z"),
                Stroke("M 2 29 L 30 29", 2)]),
            ["YINGSHI"] = new(32, [
                Fill("F0 M 3 14 L 29 14 L 29 27 A 2 2 0 0 1 27 29 L 5 29 A 2 2 0 0 1 3 27 Z M 13 17 L 13 25 L 20 21 Z"),
                Fill("F1 M 3 6 L 8 5 L 13 11 L 5 13 Z M 11 4 L 16 3 L 21 9 L 16 10 Z M 19 3 L 27 2 L 29 8 L 24 9 Z")]),
        };
    }
}
