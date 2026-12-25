using System.Diagnostics;
using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Text;
using Windows.Foundation;
using Windows.UI;
using Microsoft.UI.Text;
using Windows.UI.ViewManagement;
using System.IO;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Composition;
using Windows.System;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Xaml = Microsoft.UI.Xaml;
using XamlMedia = Microsoft.UI.Xaml.Media;
using XamlAnimation = Microsoft.UI.Xaml.Media.Animation;
using WinSize = Windows.Foundation.Size;

namespace MeowFilm.Capabilities;

/// <summary>Native paragraph/UTF-16 layout. The current chapter retains images admitted by its viewport.</summary>
public sealed partial class NovelReadingSurface : Microsoft.UI.Xaml.Controls.Grid, IDisposable
{
    private const double BaseHorizontalGutter = 28, BaseTopPadding = 44, BaseBottomPadding = 30,
        ChapterTitleTopSpacing = 12, ChapterTitleBottomSpacing = 26;
    private double PadX => BaseHorizontalGutter + appearance.Margin;
    private double PadTop => BaseTopPadding + appearance.TopMargin;
    private double PadBottom => BaseBottomPadding + appearance.BottomMargin;
    private sealed record Row(int Block, int Offset, double Y, double Height, CanvasTextLayout? Layout = null, double TextY = 0, string Image = "", double Width = 0, double ImageOffset = 0, double ImageHeight = 0);
    private sealed class ImageLease
    {
        internal bool Released;
        internal CanvasBitmap? Bitmap;
        internal Task Task = System.Threading.Tasks.Task.CompletedTask;
    }
    private readonly NovelSourceService sources;
    private readonly CanvasDevice device = CanvasDevice.GetSharedDevice();
    private readonly List<CanvasTextLayout> layouts = [];
    private readonly List<Row> rows = [];
    private readonly List<double> pages = [];
    private readonly Dictionary<int, ImageLease> images = [];
    private readonly Dictionary<int, (int Width, int Height)> dimensions = [];
    private readonly HashSet<Task> releasing = [];
    private double[] contentPositions = [0];
    private CancellationTokenSource? backgroundRequest;
    private byte[]? backgroundBytes;
    private readonly HashSet<Task> backgrounds = [];
    private NovelBookSession? session;
    private NovelAppearance? rawAppearance;
    private NovelAppearance appearance = new();
    private NovelAnchor anchor = new();
    private double offset, totalHeight, textWidth;
    private int page;
    private bool dirty = true, disposed, resourcesPaused, highContrast;
    private Color background = Microsoft.UI.Colors.White, foreground = Microsoft.UI.Colors.Black;
    private CanvasBitmap? backgroundImage;
    private readonly Microsoft.UI.Xaml.Controls.Image frame = new() { Stretch = XamlMedia.Stretch.None, IsHitTestVisible = false };
    private readonly Microsoft.UI.Xaml.Controls.Image previous = new() { Stretch = XamlMedia.Stretch.None, IsHitTestVisible = false };
    private readonly Microsoft.UI.Xaml.Controls.Border coverShadow = new()
    {
        Width = 10,
        IsHitTestVisible = false,
        Visibility = Xaml.Visibility.Collapsed,
        HorizontalAlignment = Xaml.HorizontalAlignment.Left,
        VerticalAlignment = Xaml.VerticalAlignment.Stretch,
        Background = new XamlMedia.LinearGradientBrush
        {
            StartPoint = new Point(0, 0),
            EndPoint = new Point(1, 0),
            GradientStops =
            {
                new XamlMedia.GradientStop { Color = Windows.UI.Color.FromArgb(0x28, 0, 0, 0), Offset = 0 },
                new XamlMedia.GradientStop { Color = Windows.UI.Color.FromArgb(0, 0, 0, 0), Offset = 1 }
            }
        }
    };
    private readonly XamlMedia.TranslateTransform frameTransform = new(), previousTransform = new(), coverShadowTransform = new();
    private readonly XamlMedia.RectangleGeometry surfaceClip = new();
    private readonly IDisposable contrastObservation;
    private readonly NovelPageRaster raster = new();
    private XamlAnimation.Storyboard? turnAnimation;
    private Xaml.XamlRoot? xamlRoot;
    private bool renderQueued;
    private bool resizePending;
    private bool resizeNeedsLayout;
    private readonly Microsoft.UI.Xaml.DispatcherTimer resizeTimer = new() { Interval = TimeSpan.FromMilliseconds(120) };
    private int pendingTurn;
    private double bufferOriginY, wheelTarget, drawOffset, drawHeight;
    private bool bufferValid;
    private readonly Stopwatch frameClock = new();
    private double lastFrameTime;
    private double dragStartX, dragDisplacement, dragLastX, dragLastTime, dragVelocity;
    private double scrollVelocity;
    private bool momentumActive;
    private const double TileHeight = 512d;
    private int dragDirection, dragOriginalPage;
    private bool pageDragging;
    private readonly Stopwatch dragClock = new();
    private uint? pressedPointer;
    private double PixelsPerDip => XamlRoot?.RasterizationScale ?? 1;
    private Point? pressed;
    private bool dragged;
    private NovelAnchor? pendingAnchor;
    private bool restoreRatio;
    private string? displayedChapterUrl;
    private IReadOnlyList<NovelBlock>? displayedBlocks;
    internal bool IsLayoutDirty => dirty;
    public event EventHandler? PositionChanged;
    public event EventHandler? LayoutCompleted;
    public event EventHandler? ControlsRequested;
    public event EventHandler? TransientMotionInteracted;
    public Func<bool>? InterceptCanvasTap;
    internal Func<Point, (Point Point, WinSize Size)>? MapToViewport;
    public Func<int, Task>? CrossChapterAsync { get; set; }
    public Action<Func<Task>>? RunInteraction { get; set; }
    public Action<string>? ReportError { get; set; }
    public NovelReadingSurface(NovelSourceService sources)
    {
        this.sources = sources; IsTabStop = true;
        Background = DesktopVisual.TransparentBrush;
        Clip = surfaceClip;
        previous.RenderTransform = previousTransform; frame.RenderTransform = frameTransform;
        coverShadow.RenderTransform = coverShadowTransform;
        Children.Add(previous); Children.Add(coverShadow); Children.Add(frame);
        sources.Changed += SourcesChanged;
        AutomationProperties.SetName(this, "小说正文");
        Loaded += (_, _) =>
        {
            if (disposed) return;
            DetachRoot();
            xamlRoot = XamlRoot;
            if (xamlRoot is not null) xamlRoot.Changed += RootChanged;
            frameClock.Restart(); lastFrameTime = 0;
            ResumeImages();
            Reflow();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            StopRendering(); frameClock.Stop();
            DetachRoot(); ReleaseAllImages();
            backgroundRequest?.Cancel(); backgroundRequest = null; backgroundImage?.Dispose(); backgroundImage = null;
        };
        contrastObservation = DesktopTheme.Observe(this, () => { if (!disposed && !resourcesPaused) Reflow(); });
        SystemAppearance.Changed += HighContrastChanged;
        SizeChanged += (_, _) =>
        {
            if (disposed || resourcesPaused) return;
            double nextTextWidth = Math.Max(1, ActualWidth - (BaseHorizontalGutter + appearance.Margin) * 2);
            resizePending = true;
            resizeTimer.Stop();
            resizeTimer.Start();
            resizeNeedsLayout = appearance.Mode != "scroll" || nextTextWidth != textWidth;
            if (!resizeNeedsLayout)
            {
                InvalidateVisual();
                return;
            }
            Reflow();
        };
        resizeTimer.Tick += (_, _) =>
        {
            resizeTimer.Stop();
            resizePending = false;
            if (disposed || resourcesPaused) return;
            if (resizeNeedsLayout) Reflow();
            else InvalidateVisual();
        };
        PointerPressed += Pressed; PointerReleased += Released; PointerMoved += Moved;
        PointerCaptureLost += (_, _) => { pressed = null; pressedPointer = null; dragged = false; };
        KeyDown += KeyPressed;
    }
    private void HighContrastChanged(object? sender, EventArgs args) =>
        DispatcherQueue.TryEnqueue(() => { if (!disposed) Reflow(); });
    private void RootChanged(Xaml.XamlRoot sender, Xaml.XamlRootChangedEventArgs args)
    { if (Math.Abs(PixelsPerDip - raster.Scale) > .001) Reflow(); }
    protected override AutomationPeer OnCreateAutomationPeer() => new FrameworkElementAutomationPeer(this);
    private void DetachRoot()
    { if (xamlRoot is not null) xamlRoot.Changed -= RootChanged; xamlRoot = null; }
    private void SourcesChanged(object? sender, EventArgs e)
    {
        if (disposed) return;
        if (DispatcherQueue.HasThreadAccess) ApplySourcesChanged();
        else _ = DispatcherQueue.TryEnqueue(() => { if (!disposed) ApplySourcesChanged(); });
    }
    private void ApplySourcesChanged()
    {
        if (session is null || sources.Sources.Any(s => s.Enabled &&
            s.InstallationId == session.Book.InstallationId && s.Revision == session.Book.Revision)) return;
        ReleaseAllImages(); InvalidateVisual();
    }
    public void Present(NovelBookSession value, NovelAppearance settings)
    {
        NovelAppearance normalized;
        if (ReferenceEquals(rawAppearance, settings))
            normalized = appearance;
        else
        {
            rawAppearance = settings;
            normalized = settings.ForReading();
        }
        string? chapterUrl = value.Chapter?.ChapterUrl;
        bool chapterChanged = !ReferenceEquals(session, value) || displayedChapterUrl != chapterUrl;
        bool contentChanged = chapterChanged || !ReferenceEquals(displayedBlocks, value.Blocks);
        session = value;
        if (contentChanged)
        {
            displayedChapterUrl = chapterUrl;
            ReleaseAllImages(); dimensions.Clear();
            pendingAnchor = value.Entry.Anchor ?? new(); displayedBlocks = value.Blocks; dirty = true;
            bool nextRestore = value.ConsumeRatioRestore();
            restoreRatio = chapterChanged ? nextRestore : restoreRatio || nextRestore;
            contentPositions = new double[value.Blocks.Count + 1];
            for (int i = 0; i < value.Blocks.Count; i++)
                contentPositions[i + 1] = contentPositions[i] + (value.Blocks[i].Type == "text" ? Math.Max(1, value.Blocks[i].Text.Length) : 1);
        }
        else if (value.RestoreByRatio)
        {
            restoreRatio |= value.ConsumeRatioRestore();
        }
        if (appearance != normalized)
        {
            if (!contentChanged) pendingAnchor = CaptureAnchor();
            appearance = normalized; dirty = true; LoadBackground();
        }
        if (dirty) { StopTurn(); InvalidateMeasure(); InvalidateVisual(); }
    }
    public NovelAnchor CaptureAnchor() => pendingAnchor ?? anchor;
    public NovelAnchor MaterializeScrollPosition()
    {
        wheelTarget = offset;
        if (!dirty) CaptureViewportAnchor();
        return CaptureAnchor();
    }
    private int RowAt(double y)
    {
        int lo = 0, hi = rows.Count;
        while (lo < hi) { int mid = lo + (hi - lo) / 2; if (rows[mid].Y + rows[mid].Height <= y) lo = mid + 1; else hi = mid; }
        return Math.Min(lo, rows.Count - 1);
    }
    private void Rendering(object? sender, object e)
    {
        double now = frameClock.Elapsed.TotalSeconds, dt = Math.Clamp(now - lastFrameTime, 0, .1); lastFrameTime = now;
        if (appearance.Mode != "scroll" || dirty || pressedPointer is not null || !DesktopVisual.IsVisible(this)) return;
        bool changed = false;
        if (momentumActive)
        {
            offset = Math.Clamp(offset + scrollVelocity * dt, 0, Math.Max(0, totalHeight - ActualHeight));
            scrollVelocity *= Math.Pow(0.035, dt);
            changed = true;
            if (Math.Abs(scrollVelocity) < 2) { scrollVelocity = 0; momentumActive = false; }
        }
        double distance = wheelTarget - offset;
        if (Math.Abs(distance) >= .05)
        {
            offset += Math.Abs(distance) < .5 ? distance : distance * Math.Min(1, dt * 18);
            changed = true;
        }
        if (changed) PublishPosition();
        if (!momentumActive && Math.Abs(wheelTarget - offset) < .05) StopRendering();
    }
    private void StartRendering() { if (!IsLoaded) return; XamlMedia.CompositionTarget.Rendering -= Rendering; XamlMedia.CompositionTarget.Rendering += Rendering; }
    private void StopRendering() { XamlMedia.CompositionTarget.Rendering -= Rendering; }

    private void CaptureViewportAnchor()
    {
        if (session?.Chapter is not { } chapter) return;
        if (rows.Count == 0) return;
        double top = offset + PadTop;
        int index = RowAt(top + .01);
        var first = rows[index];
        if (first.Block < 0)
        {
            int lastTitle = index;
            while (lastTitle + 1 < rows.Count && rows[lastTitle + 1].Block < 0) lastTitle++;
            double titleEnd = rows[lastTitle].Y + rows[lastTitle].Height;
            anchor = new(chapter.ChapterUrl, chapter.Name, chapter.Index, 0, 0, 0,
                Math.Clamp((top - PadTop) / Math.Max(1, titleEnd - PadTop), 0, 1), true);
            return;
        }
        double fraction = first.Image.Length > 0
            ? Math.Clamp((top - ImageStart(first.Block)) / first.ImageHeight, 0, 1) : 0;
        anchor = new(chapter.ChapterUrl, chapter.Name, chapter.Index, Math.Max(0, first.Block), Math.Max(0, first.Offset),
            Math.Clamp(ContentRatio(first.Block, first.Offset, fraction), 0, 1),
            Math.Clamp((top - first.Y) / Math.Max(1, first.Height), 0, 1), false);
    }
    // Ratio uses stable content weights, not layout pixels. Together with blockIndex
    // it encodes an image-relative position without extending the public anchor.
    private double ContentRatio(int block, int utf16, double imageFraction = 0) => contentPositions[^1] == 0 ? 0 :
        Math.Clamp((contentPositions[block] + (session!.Blocks[block].Type == "text" ? utf16 : imageFraction)) / contentPositions[^1], 0, 1);
    private int FirstBlockRow(int block)
    {
        int lo = 0, hi = rows.Count;
        while (lo < hi) { int mid = lo + (hi - lo) / 2; if (rows[mid].Block < block) lo = mid + 1; else hi = mid; }
        return Math.Min(lo, rows.Count - 1);
    }
    private double ImageStart(int block) => rows[FirstBlockRow(block)].Y;
    private NovelAnchor AnchorAtRatio(double ratio) =>
        session?.Chapter is not { } chapter ? new() :
        ratio <= 0 ? new NovelAnchor(chapter.ChapterUrl, chapter.Name, chapter.Index, 0, 0, 0, 0, true) :
        NovelAnchorResolver.RatioAnchor(ratio, session.Blocks, chapter);
    private double PositionOf(NovelAnchor saved)
    {
        if (session is null || session.Blocks.Count == 0) return 0;
        if (rows.Count == 0) return 0;
        if (saved.InTitleZone && rows[0].Block < 0)
        {
            int end = FirstBlockRow(0);
            double bottom = end > 0 ? rows[end - 1].Y + rows[end - 1].Height : rows[0].Y + rows[0].Height;
            return Math.Max(0, saved.SublineRatio * (bottom - PadTop));
        }
        int block = Math.Clamp(saved.BlockIndex, 0, session.Blocks.Count - 1);
        int lo = FirstBlockRow(block), hi = FirstBlockRow(block + 1);
        if (hi < rows.Count && rows[hi].Block == block) hi++;
        int first = lo;
        while (lo < hi) { int mid = lo + (hi - lo) / 2; if (rows[mid].Block == block && rows[mid].Offset <= saved.Utf16Offset) lo = mid + 1; else hi = mid; }
        var target = rows[Math.Max(first, lo - 1)];
        if (target.Image.Length > 0)
        {
            double fraction = Math.Clamp(saved.Ratio * contentPositions[^1] - contentPositions[target.Block], 0, 1);
            return ImageStart(target.Block) + fraction * target.ImageHeight - PadTop;
        }
        return target.Y + saved.SublineRatio * target.Height - PadTop;
    }
    public string PageStatus => appearance.Mode == "scroll" ? $"{CaptureAnchor().Ratio:P0}" : $"{page + 1} / {Math.Max(1, pages.Count)}";
    public void Seek(double ratio)
    {
        TransientMotionInteracted?.Invoke(this, EventArgs.Empty); EnsureLayout();
        double target = PositionOf(AnchorAtRatio(ratio));
        if (appearance.Mode == "scroll") offset = Math.Clamp(target, 0, Math.Max(0, totalHeight - ActualHeight));
        else if (pages.Count == 0) { page = 0; offset = 0; pendingAnchor = AnchorAtRatio(ratio); }
        else { page = Math.Max(0, pages.FindLastIndex(p => p <= target + .1)); offset = pages[page]; }
        wheelTarget = offset;
        PublishPosition();
    }
    public async Task<bool> TurnAsync(int delta)
    {
        EnsureLayout();
        if (session?.IntroStage == true && delta > 0) { await session.ReadAsync(0); return true; }
        if (appearance.Mode == "scroll")
        {
            double next = Math.Clamp(offset + delta * Math.Max(1, ActualHeight * .85), 0, Math.Max(0, totalHeight - ActualHeight));
            if (Math.Abs(next - offset) > .1) { offset = next; wheelTarget = offset; PublishPosition(); return true; }
        }
        else if (page + delta >= 0 && page + delta < pages.Count)
        {
            AnimateTurn(delta); page += delta; offset = pages[page]; PublishPosition(); return true;
        }
        if (session?.Chapter is { } chapter && chapter.Index + delta >= -1 && chapter.Index + delta < session.Chapters.Count && CrossChapterAsync is not null)
        { await CrossChapterAsync(chapter.Index + delta); return true; }
        return false;
    }
    public bool AdvanceScroll(double distance)
    {
        EnsureLayout();
        double next = Math.Clamp(offset + distance, 0, Math.Max(0, totalHeight - ActualHeight));
        if (next <= offset + .01) return false;
        offset = next; wheelTarget = offset; PublishPosition(); return true;
    }
    private void PublishPosition()
    {
        CaptureViewportAnchor(); LoadVisibleImages();
        if (appearance.Mode == "scroll" && bufferValid && offset >= bufferOriginY && offset + ActualHeight <= bufferOriginY + drawHeight &&
            (bufferOriginY == 0 || offset - bufferOriginY >= TileHeight * .5) &&
            (bufferOriginY + drawHeight >= totalHeight || bufferOriginY + drawHeight - offset - ActualHeight >= TileHeight * .5))
            frameTransform.Y = -(offset - bufferOriginY);
        else InvalidateVisual();
        PositionChanged?.Invoke(this, EventArgs.Empty);
    }
    internal void Reflow()
    {
        if (disposed) return;
        StopTurn(); bufferValid = false; pendingAnchor ??= CaptureAnchor(); dirty = true; InvalidateVisual();
    }
    protected override WinSize MeasureOverride(WinSize availableSize)
    {
        var size = new WinSize(double.IsInfinity(availableSize.Width) ? 700 : availableSize.Width,
            double.IsInfinity(availableSize.Height) ? 600 : availableSize.Height);
        double frameHeight = !double.IsNaN(frame.Height) && frame.Height > 0 ? frame.Height : size.Height;
        previous.Measure(size);
        coverShadow.Measure(new WinSize(10, size.Height));
        frame.Measure(new WinSize(size.Width, frameHeight));
        return size;
    }
    protected override WinSize ArrangeOverride(WinSize finalSize)
    {
        surfaceClip.Rect = new(0, 0, finalSize.Width, finalSize.Height);
        double frameHeight = !double.IsNaN(frame.Height) && frame.Height > 0 ? frame.Height : finalSize.Height;
        previous.Arrange(new Rect(0, 0, finalSize.Width, finalSize.Height));
        coverShadow.Arrange(new Rect(0, 0, 10, finalSize.Height));
        frame.Arrange(new Rect(0, 0, finalSize.Width, frameHeight));
        return finalSize;
    }
    private void EnsureLayout()
    {
        if (!dirty || ActualWidth < 1 || ActualHeight < 1) return;
        var saved = pendingAnchor ?? CaptureAnchor(); pendingAnchor = null;
        foreach (var layout in layouts) layout.Dispose(); layouts.Clear(); rows.Clear(); pages.Clear();
        textWidth = Math.Max(1, ActualWidth - PadX * 2);
        double height = Math.Max(1, ActualHeight - PadTop - PadBottom), y = PadTop, pageStart = 0;
        highContrast = DesktopTheme.GetIsHighContrast(this);
        foreground = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.Color(appearance.Foreground);
        background = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.Color(appearance.Background);
        CanvasTextFormat CreateFormat(string family, double size, bool bold) => new()
        {
            FontFamily = family, FontSize = (float)size,
            FontWeight = new Windows.UI.Text.FontWeight { Weight = (ushort)appearance.FontWeight },
            WordWrapping = CanvasWordWrapping.Wrap,
            Direction = CanvasTextDirection.LeftToRightThenTopToBottom,
            LineSpacingMode = CanvasLineSpacingMode.Uniform,
            LineSpacing = (float)(size * appearance.LineHeight),
            LineSpacingBaseline = (float)(size * (appearance.LineHeight - 1) / 2 + size * .8)
        };
        if (session?.ContentTitle is { Length: > 0 } title)
        {
            y += ChapterTitleTopSpacing;
            using var titleFormat = CreateFormat(appearance.FontFamily, Math.Max(24, appearance.FontSize + 6), false);
            titleFormat.HorizontalAlignment = CanvasHorizontalAlignment.Center;
            Text(title, -1, titleFormat);
            y += ChapterTitleBottomSpacing;
        }
        using var bodyFormat = CreateFormat(appearance.FontFamily, appearance.FontSize, true);
        int blockIndex = -1;
        foreach (var block in session?.Blocks ?? [])
        {
            blockIndex++;
            if (block.Type == "image")
            {
                var size = dimensions.GetValueOrDefault(blockIndex);
                double imageWidth = textWidth, imageHeight = size.Width > 0 ? textWidth * size.Height / size.Width : Math.Min(height, textWidth * .65);
                if (appearance.Mode != "scroll" && imageHeight > height && session?.ImageStyle != "FULL")
                { imageWidth *= height / imageHeight; imageHeight = height; }
                double used = 0;
                do
                {
                    double slice = appearance.Mode == "scroll" ? imageHeight : Math.Min(height, imageHeight - used);
                    Add(new(blockIndex, 0, y, slice, Image: block.Src, Width: imageWidth, ImageOffset: used, ImageHeight: imageHeight));
                    y += slice; used += slice;
                } while (used < imageHeight - .1);
                y += appearance.ParagraphSpacing; continue;
            }
            if (block.Type == "text") { Text(block.Text, blockIndex, bodyFormat); y += appearance.ParagraphSpacing; }
        }
        void Text(string text, int index, CanvasTextFormat format)
        {
            if (text.Length == 0) return;
            int rawLead = 0, indentCount = 0;
            string displayText = text;
            if (index >= 0)
            {
                while (rawLead < text.Length && (char.IsWhiteSpace(text[rawLead]) || text[rawLead] == '\u3000')) rawLead++;
                if (rawLead == text.Length) return;
                indentCount = 2;
                displayText = "\u3000\u3000" + text[rawLead..];
            }
            var layout = new CanvasTextLayout(device, displayText, format, (float)textWidth, 0);

            layouts.Add(layout);
            int start = 0; double textY = 0;
            foreach (var line in layout.LineMetrics)
            {
                double lineHeight = line.Height;
                int rawOffset = index < 0 ? start : start <= indentCount ? 0 : Math.Min(text.Length, rawLead + (start - indentCount));
                Add(new(index, rawOffset, y, lineHeight, layout, textY));
                y += lineHeight; textY += lineHeight; start += line.CharacterCount;
            }
        }
        if (pages.Count == 0) pages.Add(0);
        totalHeight = Math.Max(ActualHeight, y + PadBottom);
        if (restoreRatio) saved = AnchorAtRatio(saved.Ratio);
        double targetY = PositionOf(saved);
        bool restoreFromRatio = restoreRatio; restoreRatio = false;
        if (appearance.Mode == "scroll") offset = Math.Clamp(targetY, 0, Math.Max(0, totalHeight - ActualHeight));
        else { page = Math.Max(0, pages.FindLastIndex(p => p <= targetY + .1)); offset = pages[page]; }
        dirty = false; bufferValid = false; wheelTarget = offset;
        if (restoreFromRatio) CaptureViewportAnchor();
        else if (session?.Chapter is { } current)
        {
            int block = Math.Clamp(saved.BlockIndex, 0, Math.Max(0, session.Blocks.Count - 1));
            int textOffset = block < session.Blocks.Count && session.Blocks[block].Type == "text"
                ? NovelAnchorResolver.AlignUtf16Offset(saved.Utf16Offset, session.Blocks[block].Text) : 0;
            anchor = saved with { ChapterUrl = current.ChapterUrl, ChapterTitle = current.Name, ChapterIndex = current.Index,
                BlockIndex = block, Utf16Offset = textOffset };
        }
        LoadVisibleImages();
        LayoutCompleted?.Invoke(this, EventArgs.Empty);
        void Add(Row row)
        {
            if (pages.Count == 0) pages.Add(0);
            if (appearance.Mode != "scroll" && row.Y + row.Height > pageStart + ActualHeight - PadBottom && row.Y > pageStart + PadTop)
            {
                pageStart = row.Y - PadTop; pages.Add(pageStart);
            }
            rows.Add(row);
        }
    }
    private void InvalidateVisual()
    {
        if (renderQueued || disposed) return;
        renderQueued = DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Normal, () =>
        {
            renderQueued = false;
            if (disposed || resourcesPaused || !IsLoaded || !DesktopVisual.IsVisible(this)) return;
            RenderFrame();
            if (pendingTurn != 0) StartTurn();
        });
    }
    private void RenderFrame()
    {
        if (disposed || resourcesPaused) return;
        if (resizePending && frame.Source is not null) return;
        EnsureLayout();
        if (ActualWidth < 1 || ActualHeight < 1) return;
        bool scroll = appearance.Mode == "scroll";
        drawHeight = scroll ? ActualHeight + TileHeight * 2 : ActualHeight;
        bufferOriginY = scroll ? Math.Max(0, offset - TileHeight) : offset;
        drawOffset = bufferOriginY;
        frame.Height = drawHeight; frame.VerticalAlignment = Xaml.VerticalAlignment.Top;
        if (Math.Abs(frame.ActualHeight - drawHeight) > 0.5)
        {
            InvalidateMeasure();
            InvalidateArrange();
        }
        frame.Source = raster.Render(new(ActualWidth, drawHeight), PixelsPerDip, DrawPage);
        frameTransform.Y = scroll ? -(offset - bufferOriginY) : 0;
        bufferValid = true;
    }
    private void DrawPage(CanvasDrawingSession context)
    {
        var bounds = new Rect(0, 0, ActualWidth, drawHeight);
        context.FillRectangle(bounds, background);
        if (backgroundImage is not null && !highContrast) context.DrawImage(backgroundImage, bounds);
        double x = (ActualWidth - textWidth) / 2;
        bool scroll = appearance.Mode == "scroll";
        double topClip = scroll ? 0 : PadTop;
        double bottomClip = scroll ? 0 : PadBottom;
        double start = drawOffset + topClip;
        double end = !scroll && page + 1 < pages.Count ? pages[page + 1] + PadTop : drawOffset + drawHeight - bottomClip;
        double clipHeight = Math.Max(0, Math.Min(drawHeight - bottomClip, end - drawOffset) - topClip);
        using var clip = scroll ? null : context.CreateLayer(1, new Rect(0, topClip, ActualWidth, clipHeight));
        CanvasTextLayout? lastLayout = null;
        CanvasTextFormat? placeholderFormat = null;
        try
        {
            for (int i = Math.Max(0, RowAt(start)); i < rows.Count; i++)
            {
                var row = rows[i];
                if (row.Y + row.Height <= start) continue;
                if (row.Y >= end) break;
                if (row.Layout is { } layout)
                {
                    if (!ReferenceEquals(layout, lastLayout))
                    {
                        lastLayout = layout;
                        context.DrawTextLayout(layout, new Vector2((float)x, (float)(row.Y - drawOffset - row.TextY)), foreground);
                    }
                }
                else if (row.Image.Length > 0)
                {
                    if (images.TryGetValue(row.Block, out var image) && image.Bitmap is { } bitmap)
                        context.DrawImage(bitmap, new Rect((ActualWidth - row.Width) / 2, row.Y - drawOffset - row.ImageOffset, row.Width, row.ImageHeight));
                    else
                    {
                        placeholderFormat ??= new CanvasTextFormat { FontFamily = "Segoe UI", FontSize = (float)appearance.FontSize };
                        context.DrawText(session?.Blocks[row.Block].Alt ?? "图片", (float)x, (float)(row.Y - drawOffset), foreground, placeholderFormat);
                    }
                }
            }
        }
        finally { placeholderFormat?.Dispose(); }
    }
    private void StopTurn()
    {
        turnAnimation?.Stop(); turnAnimation = null; pendingTurn = 0;
        if (!disposed && IsLoaded && XamlRoot is { IsHostVisible: true })
        {
            var fv = ElementCompositionPreview.GetElementVisual(frame);
            var pv = ElementCompositionPreview.GetElementVisual(previous);
            fv.StopAnimation("Offset");
            pv.StopAnimation("Offset");
            fv.Offset = Vector3.Zero;
            pv.Offset = Vector3.Zero;
        }
        previous.Source = null; frameTransform.X = previousTransform.X = 0;
        coverShadow.Visibility = Xaml.Visibility.Collapsed; coverShadowTransform.X = 0;
    }
    private void ClearFrame()
    {
        StopTurn(); frame.Source = null; raster.Clear();
    }
    internal void ApplyAnchor(NovelAnchor nextAnchor)
    {
        StopTurn();
        anchor = nextAnchor;
        pendingAnchor = nextAnchor;
        dirty = true;
        bufferValid = false;
        if (!resourcesPaused && IsLoaded && DesktopVisual.IsVisible(this))
            InvalidateVisual();
    }

    internal void SuspendForHiddenHost()
    {
        resourcesPaused = true;
        StopRendering();
        resizeTimer.Stop();
        resizePending = false;
        ClearFrame();
        backgroundRequest?.Cancel();
        backgroundRequest = null;
        backgroundImage?.Dispose();
        backgroundImage = null;
        ReleaseAllImages();
    }
    private void AnimateTurn(int delta)
    {
        StopTurn();
        if (disposed || resourcesPaused || !IsLoaded || !DesktopVisual.IsVisible(this) ||
            appearance.Mode is "none" or "scroll" || !SystemAppearance.AnimationsEnabled || ActualWidth < 1) return;
        RenderFrame();
        previous.Source = raster.Snapshot(); pendingTurn = delta;
    }
    private void StartTurn()
    {
        int direction = pendingTurn; pendingTurn = 0;
        if (disposed || resourcesPaused || !IsLoaded || !DesktopVisual.IsVisible(this) ||
            appearance.Mode is "none" or "scroll" || !SystemAppearance.AnimationsEnabled || ActualWidth < 1)
        { StopTurn(); return; }
        var compositor = ElementCompositionPreview.GetElementVisual(this).Compositor;
        var frameVisual = ElementCompositionPreview.GetElementVisual(frame);
        var previousVisual = ElementCompositionPreview.GetElementVisual(previous);
        float width = (float)ActualWidth;
        float fromFrame = appearance.Mode == "cover" && direction > 0 ? 0 : direction * width + (float)dragDisplacement;
        float toFrame = appearance.Mode == "cover" && direction > 0 ? 0 : 0;
        float fromPrevious = appearance.Mode == "cover" && direction > 0 ? (float)(-ActualWidth + dragDisplacement) : (float)dragDisplacement;
        float toPrevious = direction * -width;
        var easing = compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, .61f), new Vector2(.36f, 1f));
        var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
        var duration = TimeSpan.FromMilliseconds(Math.Max(1, appearance.AnimateMs));
        var a = compositor.CreateVector3KeyFrameAnimation(); a.InsertKeyFrame(0, new Vector3(fromFrame, 0, 0)); a.InsertKeyFrame(1, new Vector3(toFrame, 0, 0), easing); a.Duration = duration;
        var b = compositor.CreateVector3KeyFrameAnimation(); b.InsertKeyFrame(0, new Vector3(fromPrevious, 0, 0)); b.InsertKeyFrame(1, new Vector3(toPrevious, 0, 0), easing); b.Duration = duration;
        frameVisual.StartAnimation("Offset", a); previousVisual.StartAnimation("Offset", b);
        turnAnimation = null; dragDisplacement = 0;
        batch.Completed += (_, _) => DispatcherQueue.TryEnqueue(() =>
        {
            if (disposed || resourcesPaused || !IsLoaded || XamlRoot is not { IsHostVisible: true }) return;
            frameVisual.StopAnimation("Offset");
            previousVisual.StopAnimation("Offset");
            frameVisual.Offset = Vector3.Zero;
            previousVisual.Offset = Vector3.Zero;
            StopTurn();
        });
        batch.End();
    }
    private void LoadBackground()
    {
        if (!ReferenceEquals(backgroundBytes, appearance.BackgroundImage))
        {
            backgroundBytes = appearance.BackgroundImage;
            backgroundRequest?.Cancel(); backgroundRequest = null; backgroundImage?.Dispose(); backgroundImage = null;
        }
        if (backgroundImage is not null || backgroundRequest is not null) return;
        if (appearance.BackgroundImage is null || !DesktopVisual.IsVisible(this) || resourcesPaused || disposed) return;
        byte[] bytes = appearance.BackgroundImage; var owner = backgroundRequest = new();
        var operation = Load(); backgrounds.Add(operation); _ = Observe();
        async Task Observe() { try { await operation; } finally { backgrounds.Remove(operation); } }
        async Task Load()
        {
            try
            {
                await sources.VisualAsync(async ct =>
                {
                    var bitmap = await Task.Run(() => ReaderImagePixels.Decode(bytes, 0), ct); ct.ThrowIfCancellationRequested();
                    if (ReferenceEquals(owner, backgroundRequest)) { backgroundImage?.Dispose(); backgroundImage = bitmap.CreateBitmap(device); InvalidateVisual(); }
                }, owner.Token);
            }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Novel, "reader.background", "load.failed", new { byteCount = bytes.Length }, error: error);
                if (!owner.IsCancellationRequested) ReportError?.Invoke("阅读背景图片无法打开");
            }
            finally { if (ReferenceEquals(owner, backgroundRequest)) backgroundRequest = null; owner.Dispose(); }
        }
    }
    private void LoadVisibleImages()
    {
        if (session is null || !DesktopVisual.IsVisible(this) || disposed || resourcesPaused || dirty) return;
        if (!sources.Sources.Any(s => s.Enabled && s.InstallationId == session.Book.InstallationId &&
            s.Revision == session.Book.Revision)) return;
        var visible = new HashSet<int>();
        for (int i = Math.Max(0, RowAt(offset)); i < rows.Count && rows[i].Y < offset + ActualHeight; i++)
            if (rows[i].Image.Length > 0 && !images.ContainsKey(rows[i].Block)) visible.Add(rows[i].Block);
        foreach (int index in visible)
        {
            var lease = new ImageLease(); images.Add(index, lease);
            var book = session.Book; string url = session.Blocks[index].Src;
            lease.Task = LoadTracked();
            async Task LoadTracked()
            {
                try { await sources.VisualAsync(book, Load, CancellationToken.None); }
                catch (OperationCanceledException) { }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.Novel, "reader.image", "visual.failed", new { url }, error: error);
                    if (!lease.Released) ReportError?.Invoke("正文图片加载失败");
                }
            }
            async Task Load(CancellationToken ct)
            {
                byte[] bytes;
                string? reference = null;
                try
                {
                    var source = await sources.RequireAsync(book, ct);
                    reference = await sources.ImageAsync(source, url, book.BookUrl, "content", ct);
                    bytes = await sources.ReadImageAsync(reference, ct);
                }
                catch (OperationCanceledException) { return; }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.Novel, "reader.image", "load.failed", new { url }, error: error);
                    if (!lease.Released) ReportError?.Invoke("正文图片加载失败");
                    return;
                }
                finally
                {
                    if (reference is not null)
                    {
                        try { await sources.ReleaseImageAsync(reference); }
                        catch (Exception error)
                        {
                            DebugLog.Warn(DebugCategories.Novel, "reader.image", "release.failed", new { reference }, error: error);
                            ReportError?.Invoke("图片资源释放失败");
                        }
                    }
                }
                try
                {
                    var bitmap = await Task.Run(() => ReaderImagePixels.Decode(bytes, 0), ct);
                    ct.ThrowIfCancellationRequested();
                    if (!images.TryGetValue(index, out var current) || !ReferenceEquals(current, lease)) return;
                    lease.Bitmap = bitmap.CreateBitmap(device); dimensions[index] = (bitmap.PixelWidth, bitmap.PixelHeight); Reflow();
                }
                catch (OperationCanceledException) { }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.Novel, "reader.image", "decode.failed", new { url }, error: error);
                    if (!lease.Released) ReportError?.Invoke("正文图片加载失败");
                }
            }
        }
    }
    private void ReleaseImage(int index)
    {
        if (!images.Remove(index, out var lease)) return;
        lease.Bitmap?.Dispose(); lease.Bitmap = null;
        var task = Release(); releasing.Add(task); _ = Observe();
        async Task Observe() { try { await task; } finally { releasing.Remove(task); } }
        async Task Release()
        {
            try { await lease.Task; }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Novel, "reader.image", "drain.failed", new { index }, error: error);
                ReportError?.Invoke("图片资源释放失败");
            }
            finally { lease.Released = true; }
        }
    }
    private void ReleaseAllImages() { foreach (int index in images.Keys.ToArray()) ReleaseImage(index); }
    public async Task DrainImagesAsync()
    {
        resourcesPaused = true; ClearFrame(); backgroundRequest?.Cancel(); backgroundRequest = null; backgroundImage?.Dispose(); backgroundImage = null; ReleaseAllImages();
        await Task.WhenAll(releasing.Concat(backgrounds).ToArray());
    }
    internal void ResumeImages() { resourcesPaused = false; LoadBackground(); LoadVisibleImages(); InvalidateVisual(); }
    private void BeginPointerContact(Point point)
    {
        wheelTarget = offset; StopTurn();
        dragStartX = dragLastX = point.X; dragLastTime = 0; dragVelocity = 0; dragClock.Restart();
        dragged = false; pressed = new(point.X, point.Y);
    }
    private void EndPointerContact(Point end)
    {
        if (pressed is not { } start) return;
        bool moved = dragged; pressed = null;
        if (pageDragging)
        {
            pageDragging = false;
            bool commit = Math.Abs(dragDisplacement) >= ActualWidth * .18 || Math.Abs(dragVelocity) >= .45;
            if (commit) { pendingTurn = dragDirection; StartTurn(); PublishPosition(); }
            else
            {
                pendingTurn = 0;
                var compositor = ElementCompositionPreview.GetElementVisual(this).Compositor;
                var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
                var easing = compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, .61f), new Vector2(.36f, 1f));
                var duration = TimeSpan.FromMilliseconds(Math.Max(1, appearance.AnimateMs));
                var fv = ElementCompositionPreview.GetElementVisual(frame); var pv = ElementCompositionPreview.GetElementVisual(previous);
                var fa = compositor.CreateVector3KeyFrameAnimation(); fa.InsertKeyFrame(0, new Vector3((float)frameTransform.X,0,0)); fa.InsertKeyFrame(1, Vector3.Zero, easing); fa.Duration = duration;
                var pa = compositor.CreateVector3KeyFrameAnimation(); pa.InsertKeyFrame(0, new Vector3((float)previousTransform.X,0,0)); pa.InsertKeyFrame(1, Vector3.Zero, easing); pa.Duration = duration;
                fv.StartAnimation("Offset", fa); pv.StartAnimation("Offset", pa);
                batch.Completed += (_, _) => DispatcherQueue.TryEnqueue(() =>
                {
                    if (disposed || resourcesPaused || !IsLoaded || XamlRoot is null || dragOriginalPage < 0 || dragOriginalPage >= pages.Count) return;
                    page = dragOriginalPage;
                    offset = pages[page];
                    StopTurn();
                    InvalidateVisual();
                }); batch.End();
            }
        }
        else if (!moved) { scrollVelocity = 0; momentumActive = false; HandleClick(end); }
        else if (appearance.Mode == "scroll")
        {
            double dy = end.Y - start.Y;
            double max = Math.Max(0, totalHeight - ActualHeight);
            if (Math.Abs(dy) >= 64 && ((dy > 0 && offset <= .5) || (dy < 0 && offset >= max - .5)))
                Turn(dy > 0 ? -1 : 1);
            else { momentumActive = Math.Abs(scrollVelocity) > 2; if (momentumActive) StartRendering(); }
        }
        else if (Math.Abs(end.X - dragStartX) > ActualWidth * .18) Turn(end.X < dragStartX ? 1 : -1);
    }
    private bool UpdatePointerContact(Point point)
    {
        if (pressed is not { } start) return false;
        if (appearance.Mode == "scroll")
        {
            if (Math.Abs(point.Y - start.Y) < 3 && !dragged) return false;
            ScrollDrag(start.Y - point.Y); pressed = point; dragged = true; return true;
        }
        if (appearance.Mode is not ("cover" or "slide")) return false;
        double displacement = point.X - dragStartX;
        if (!dragged && Math.Abs(displacement) < 8) return false;
        dragged = true;
        DragStarted?.Invoke(this, EventArgs.Empty);
        double now = dragClock.Elapsed.TotalMilliseconds;
        dragVelocity = (point.X - dragLastX) / Math.Max(1, now - dragLastTime); dragLastX = point.X; dragLastTime = now;
        if (!pageDragging)
        {
            TransientMotionInteracted?.Invoke(this, EventArgs.Empty);
            EnsureLayout(); dragDirection = displacement < 0 ? 1 : -1;
            if (page + dragDirection < 0 || page + dragDirection >= pages.Count) return false;
            dragOriginalPage = page; RenderFrame(); previous.Source = raster.Snapshot();
            page += dragDirection; offset = pages[page]; RenderFrame(); pageDragging = true;
            Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(previous, appearance.Mode == "cover" && dragDirection > 0 ? 2 : 0);
            Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(coverShadow, 3);
        }
        dragDisplacement = dragDirection > 0 ? Math.Clamp(displacement, -ActualWidth, 0) : Math.Clamp(displacement, 0, ActualWidth);
        if (appearance.Mode == "cover")
        {
            coverShadow.Visibility = Xaml.Visibility.Visible;
            previousTransform.X = dragDirection > 0 ? dragDisplacement : 0;
            frameTransform.X = dragDirection < 0 ? -ActualWidth + dragDisplacement : 0;
            coverShadowTransform.X = dragDirection > 0 ? dragDisplacement + ActualWidth : dragDisplacement;
        }
        else
        {
            coverShadow.Visibility = Xaml.Visibility.Collapsed;
            previousTransform.X = dragDisplacement;
            frameTransform.X = dragDirection * ActualWidth + dragDisplacement;
        }
        return true;
    }
    internal void DebugSimulatePointerDrag(Point start, Point end, int steps)
    {
        EnsureLayout();
        BeginPointerContact(start);
        int count = Math.Max(1, steps);
        for (int i = 1; i <= count; i++)
        {
            double t = (double)i / count;
            UpdatePointerContact(new Point(start.X + (end.X - start.X) * t, start.Y + (end.Y - start.Y) * t));
        }
        EndPointerContact(end);
    }
    private void Pressed(object sender, PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(this);
        if (!point.Properties.IsLeftButtonPressed && e.Pointer.PointerDeviceType == Microsoft.UI.Input.PointerDeviceType.Mouse) return;
        if (pressedPointer is not null) return;
        Focus(Xaml.FocusState.Pointer);
        InteractionStarted?.Invoke(this, EventArgs.Empty);
        if (!CapturePointer(e.Pointer)) return;
        pressedPointer = e.Pointer.PointerId;
        BeginPointerContact(new Point(point.Position.X, point.Position.Y));
        e.Handled = true;
    }
    private void Released(object sender, PointerRoutedEventArgs e)
    {
        if (pressedPointer != e.Pointer.PointerId || pressed is null) return;
        var position = e.GetCurrentPoint(this).Position; var end = new Point(position.X, position.Y);
        pressedPointer = null; ReleasePointerCapture(e.Pointer);
        EndPointerContact(end);
        e.Handled = true;
    }
    private void Moved(object sender, PointerRoutedEventArgs e)
    {
        if (pressedPointer != e.Pointer.PointerId || pressed is null) return;
        if (UpdatePointerContact(e.GetCurrentPoint(this).Position)) e.Handled = true;
    }
    private void ScrollDrag(double distance)
    {
        TransientMotionInteracted?.Invoke(this, EventArgs.Empty);
        EnsureLayout(); offset = Math.Clamp(offset + distance, 0, Math.Max(0, totalHeight - ActualHeight)); wheelTarget = offset; scrollVelocity = distance / Math.Max(.001, dragClock.Elapsed.TotalSeconds); dragClock.Restart(); PublishPosition();
    }
    internal void HandleViewportClick(Point viewportPoint, WinSize viewportSize)
    {
        if (InterceptCanvasTap?.Invoke() == true) return;
        wheelTarget = offset;
        double w = Math.Max(1, viewportSize.Width);
        double h = Math.Max(1, viewportSize.Height);
        int row = Math.Clamp((int)(viewportPoint.Y / h * 3), 0, 2);
        string action;
        if (appearance.ClickAreaMode == "three-zone")
        {
            action = appearance.ClickZones.ThreeZoneArray()[row];
        }
        else
        {
            int column = Math.Clamp((int)(viewportPoint.X / w * 3), 0, 2);
            action = appearance.ClickZones.NineGridArray()[row * 3 + column];
        }
        if (action == "previous") Turn(-1);
        else if (action == "next") Turn(1);
        else if (action == "menu") ControlsRequested?.Invoke(this, EventArgs.Empty);
    }
    private void HandleClick(Point point)
    {
        var (vpPoint, vpSize) = MapToViewport?.Invoke(point) ?? (point, new WinSize(ActualWidth, ActualHeight));
        HandleViewportClick(vpPoint, vpSize);
    }
    internal void HandleWheel(int delta)
    {
        TransientMotionInteracted?.Invoke(this, EventArgs.Empty);
        if (appearance.Mode == "scroll")
        {
            double maximum = Math.Max(0, totalHeight - ActualHeight);
            bool atRest = Math.Abs(wheelTarget - offset) < .1;
            if (atRest && (delta < 0 && offset >= maximum - .1 || delta > 0 && offset <= .1)) Turn(delta < 0 ? 1 : -1);
            else { wheelTarget = Math.Clamp(wheelTarget - delta, 0, maximum); StartRendering(); }
        }
        else Turn(delta < 0 ? 1 : -1);
    }
    private void KeyPressed(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is VirtualKey.Right or VirtualKey.PageDown or VirtualKey.Space or VirtualKey.Down) { TransientMotionInteracted?.Invoke(this, EventArgs.Empty); Turn(1); e.Handled = true; }
        if (e.Key is VirtualKey.Left or VirtualKey.PageUp or VirtualKey.Up) { TransientMotionInteracted?.Invoke(this, EventArgs.Empty); Turn(-1); e.Handled = true; }
        if (e.Key == VirtualKey.Escape) { ControlsRequested?.Invoke(this, EventArgs.Empty); e.Handled = true; }
    }
    private void Turn(int direction)
    {
        if (RunInteraction is { } run) run(async () => { await TurnAsync(direction); });
        else _ = Observe();
        async Task Observe()
        {
            try { await TurnAsync(direction); }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Novel, "reader", "turn.failed", new { direction }, error: error);
                ReportError?.Invoke("章节加载失败");
            }
        }
    }
    public void Dispose()
    {
        if (disposed) return; disposed = true; resizeTimer.Stop(); sources.Changed -= SourcesChanged;
        StopRendering(); frameClock.Stop();
        DetachRoot(); ClearFrame();
        SystemAppearance.Changed -= HighContrastChanged;
        contrastObservation.Dispose();
        backgroundRequest?.Cancel(); ReleaseAllImages();
        foreach (var layout in layouts) layout.Dispose(); layouts.Clear(); rows.Clear(); backgroundImage?.Dispose(); backgroundImage = null;
    }
}
