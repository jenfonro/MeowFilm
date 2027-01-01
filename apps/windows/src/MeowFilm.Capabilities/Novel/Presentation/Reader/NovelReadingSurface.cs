using System.Diagnostics;
using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Text;
using Windows.Foundation;
using Windows.UI;
using Microsoft.UI.Text;
using Windows.UI.ViewManagement;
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
using WinSize = Windows.Foundation.Size;

namespace MeowFilm.Capabilities;

/// <summary>Native paragraph/UTF-16 layout supporting multi-chapter continuous scroll and cross-chapter/intro paging.</summary>
public sealed partial class NovelReadingSurface : Microsoft.UI.Xaml.Controls.Grid, IDisposable
{
    private const double BaseHorizontalGutter = 20, BaseTopPadding = 44, BaseBottomPadding = 42,
        ChapterTitleTopSpacing = 12, ChapterTitleBottomSpacing = 22,
        ScrollPreloadBottomThreshold = 240, AutoScrollPreloadBottomThreshold = 480,
        TopPullTriggerDistance = 88, TopPullMaxDistance = 140, TopPullDamping = 0.65,
        StreamFooterHeight = 80;

    private double PadX => BaseHorizontalGutter + appearance.Margin;
    private double PadTop => BaseTopPadding + appearance.TopMargin;
    private double PadBottom => BaseBottomPadding + appearance.BottomMargin;

    private sealed record Row(
        int ChapterIndex,
        string ChapterUrl,
        int Block,
        int Offset,
        double Y,
        double Height,
        CanvasTextLayout? Layout = null,
        double TextY = 0,
        string Image = "",
        double Width = 0,
        double ImageOffset = 0,
        double ImageHeight = 0,
        string BookUrl = "",
        string InstallationId = "",
        long Revision = 0);

    private sealed record ChapterSegment(
        int ChapterIndex,
        NovelChapter? Chapter,
        string Title,
        IReadOnlyList<NovelBlock> Blocks,
        string ImageStyle,
        double StartY,
        double EndY,
        int FirstRowIndex,
        int RowCount,
        double[] ContentPositions);

    private sealed class ImageLease
    {
        internal bool Released;
        internal CanvasBitmap? Bitmap;
        internal Task Task = System.Threading.Tasks.Task.CompletedTask;
    }

    internal delegate void BoundaryIntroDragHandler(int direction, double displacement, double width, bool active);
    internal delegate void BoundaryIntroFinishHandler(int direction, double displacement, double width, bool commit);

    private readonly NovelSourceService sources;
    private readonly CanvasDevice device = CanvasDevice.GetSharedDevice();
    private readonly List<CanvasTextLayout> layouts = [];
    private readonly List<Row> rows = [];
    private readonly List<ChapterSegment> segments = [];
    private readonly Dictionary<int, List<double>> chapterPages = [];
    private List<double> pages = [];
    private readonly Dictionary<(string BookUrl, string ChapterUrl, int Block), ImageLease> images = [];
    private readonly Dictionary<(string BookUrl, string ChapterUrl, int Block), (int Width, int Height)> dimensions = [];
    private readonly HashSet<Task> releasing = [];
    private CancellationTokenSource? backgroundRequest;
    private byte[]? backgroundBytes;
    private readonly HashSet<Task> backgrounds = [];
    private NovelBookSession? session;
    private NovelAppearance? rawAppearance;
    private NovelAppearance appearance = new();
    private NovelAnchor anchor = new();
    private double offset, totalHeight, textWidth, introHeight;
    private int page, activeChapterIndex = -1;
    private int renderChapterIndex = -1, renderPageIndex;
    private bool renderLoadingFrame;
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
                new XamlMedia.GradientStop { Color = Windows.UI.Color.FromArgb(0x66, 0, 0, 0), Offset = 0 },
                new XamlMedia.GradientStop { Color = Windows.UI.Color.FromArgb(0, 0, 0, 0), Offset = 1 }
            }
        }
    };
    private readonly XamlMedia.TranslateTransform frameTransform = new(), previousTransform = new(), coverShadowTransform = new();
    private readonly XamlMedia.RectangleGeometry surfaceClip = new();
    private readonly IDisposable contrastObservation;
    private readonly NovelPageRaster raster = new();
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
    private double topPullDistance;
    private bool topPullTriggered;
    private bool pendingWheelNudgeUp;
    private const double TileHeight = 512d;
    private int dragDirection, dragOriginalPage, dragOriginalChapterIndex;
    private int dragTargetChapterIndex, dragTargetPage;
    private bool dragTargetIsLoading;
    private bool pageDragging, introBoundaryDragging;
    private readonly Stopwatch dragClock = new();
    private uint? pressedPointer;
    private double PixelsPerDip => XamlRoot?.RasterizationScale ?? 1;
    private Point? pressed;
    private bool dragged;
    private NovelAnchor? pendingAnchor;
    private bool restoreRatio;
    private bool preserveScroll;
    private int preserveScrollChapterIndex = int.MinValue;
    private double preserveScrollWithinSeg, preserveScrollOldSegStartY;
    private bool suppressSelfSessionPresent;
    private string? displayedSourceKey;
    private string? displayedChapterUrl;
    private bool displayedIntroStage;
    private IReadOnlyList<NovelBlock>? displayedBlocks;
    private string displayedStreamSignature = "";
    private (bool Preloading, bool AutoSwitching, int? NoSourceIndex)? footerState;
    private int? pendingPagedAdvanceIndex;
    private bool deferredStreamRefresh;

    internal bool IsLayoutDirty => dirty;
    internal double CurrentOffset => offset;
    internal double IntroSegmentHeight => segments.Count > 0 && segments[0].ChapterIndex == -1 ? segments[0].EndY - segments[0].StartY : 0;
    internal bool IsAutoScrolling { get; set; }

    public event EventHandler? PositionChanged;
    internal event Action? BackgroundChanged;
    internal CanvasBitmap? PaperBackgroundBitmap => backgroundImage;
    internal Microsoft.UI.Xaml.Media.ImageSource? PaperBackgroundSource { get; private set; }

    public event EventHandler? LayoutCompleted;
    public event EventHandler? ControlsRequested;
    public event EventHandler? TransientMotionInteracted;
    internal event Action<double, double>? ScrollOffsetChanged;
    internal event Action<int>? ActiveStreamChapterChanged;
    internal event BoundaryIntroDragHandler? BoundaryIntroDragging;
    internal event BoundaryIntroFinishHandler? BoundaryIntroFinished;
    internal event Action? BoundaryTurnToIntroRequested;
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
            backgroundRequest?.Cancel(); backgroundRequest = null; ClearBackground();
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
            resizeNeedsLayout = appearance.Mode != "scroll" || Math.Abs(nextTextWidth - textWidth) > 0.5;
            if (!resizeNeedsLayout)
            {
                InvalidateVisual();
                return;
            }
            if (appearance.Mode == "scroll") ReflowPreservingScroll();
            else Reflow();
        };
        resizeTimer.Tick += (_, _) =>
        {
            resizeTimer.Stop();
            resizePending = false;
            if (disposed || resourcesPaused) return;
            if (resizeNeedsLayout)
            {
                if (appearance.Mode == "scroll") ReflowPreservingScroll();
                else Reflow();
            }
            else InvalidateVisual();
        };
        PointerPressed += Pressed; PointerReleased += Released; PointerMoved += Moved;
        PointerCaptureLost += (_, _) =>
        {
            if (introBoundaryDragging)
            {
                introBoundaryDragging = false;
                BoundaryIntroFinished?.Invoke(dragDirection, dragDisplacement, Math.Max(1, ActualWidth), false);
            }
            pressed = null; pressedPointer = null; dragged = false; topPullDistance = 0; topPullTriggered = false;
        };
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

    internal void SetIntroHeight(double height)
    {
        double normalized = double.IsFinite(height) && height > 0 ? height : 0;
        if (Math.Abs(normalized - introHeight) < 0.5) return;
        introHeight = normalized;
        if (appearance.Mode == "scroll" && session?.HasStreamIntro == true)
            ReflowPreservingScroll();
    }

    private static string ComputeStreamSignature(NovelBookSession value)
    {
        var stream = value.StreamChapters;
        if (stream.Count == 0) return value.IntroStage ? "intro" : (value.Chapter?.ChapterUrl ?? "");
        var sb = new System.Text.StringBuilder(stream.Count * 24);
        foreach (var item in stream)
        {
            sb.Append(item.Index).Append(':')
              .Append(item.Chapter?.ChapterUrl ?? "intro").Append(':')
              .Append(item.Blocks.Count).Append(':')
              .Append(item.Title.Length).Append('|');
        }
        return sb.ToString();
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

        string sourceKey = $"{value.Entry.BookId}|{value.Book.InstallationId}|{value.Book.Revision}";
        bool sourceChanged = !ReferenceEquals(session, value) || displayedSourceKey != sourceKey;
        string? chapterUrl = value.IntroStage ? null : value.Chapter?.ChapterUrl;
        string streamSignature = ComputeStreamSignature(value);
        bool streamChanged = displayedStreamSignature != streamSignature;
        bool chapterChanged = sourceChanged || displayedIntroStage != value.IntroStage || displayedChapterUrl != chapterUrl;
        bool contentChanged = chapterChanged || (!value.IntroStage && !ReferenceEquals(displayedBlocks, value.Blocks));
        bool appearanceChanged = HasLayoutOrVisualDifference(appearance, normalized);

        if (!appearanceChanged) appearance = normalized;
        session = value;
        var footerSegment = segments.LastOrDefault(segment => segment.ChapterIndex >= 0);
        int footerNextIndex = footerSegment is not null ? footerSegment.ChapterIndex + 1 : 0;
        var nextFooterState = (value.IsPreloadingChapter(footerNextIndex), value.IsAutoSwitchingNextChapter, value.NextChapterNoSourceIndex);
        bool footerChanged = footerState != nextFooterState;
        footerState = nextFooterState;
        if (footerChanged && appearance.Mode == "scroll")
            ReflowPreservingScroll();

        if (suppressSelfSessionPresent && !appearanceChanged)
        {
            displayedSourceKey = sourceKey;
            displayedChapterUrl = chapterUrl;
            displayedIntroStage = value.IntroStage;
            displayedBlocks = value.Blocks;
            displayedStreamSignature = streamSignature;
            if (streamChanged)
            {
                PruneImagesForStream();
                if (appearance.Mode == "scroll") ReflowPreservingScroll();
                else if (pageDragging || pendingTurn != 0) deferredStreamRefresh = true;
                else ReflowPreservingPage();
            }
            else if (footerChanged && appearance.Mode != "scroll")
            {
                InvalidateVisual();
            }
            return;
        }

        if (sourceChanged)
        {
            displayedSourceKey = sourceKey;
            if (value.HasCrossSourceStreamChapters) PruneImagesForStream();
            else { ReleaseAllImages(); dimensions.Clear(); }
        }
        else if (streamChanged)
        {
            PruneImagesForStream();
        }

        if (contentChanged)
        {
            displayedChapterUrl = chapterUrl;
            displayedIntroStage = value.IntroStage;
            displayedBlocks = value.Blocks;
            displayedStreamSignature = streamSignature;
            pendingAnchor = value.IntroStage ? null : (value.Entry.Anchor ?? new());
            preserveScroll = false;
            dirty = true;
            bool nextRestore = value.ConsumeRatioRestore();
            restoreRatio = chapterChanged ? nextRestore : restoreRatio || nextRestore;
            activeChapterIndex = value.IntroStage ? -1 : (value.Chapter?.Index ?? 0);
        }
        else
        {
            if (value.RestoreByRatio)
                restoreRatio |= value.ConsumeRatioRestore();
            if (streamChanged)
            {
                displayedStreamSignature = streamSignature;
                if (appearance.Mode == "scroll")
                {
                    CapturePreserveScrollAnchor();
                    dirty = true;
                }
                else if (pageDragging || pendingTurn != 0)
                {
                    deferredStreamRefresh = true;
                }
                else
                {
                    ReflowPreservingPage();
                }
            }
        }

        if (appearanceChanged)
        {
            bool modeChanged = appearance.Mode != normalized.Mode;
            if (!contentChanged)
            {
                pendingAnchor = value.IntroStage ? null : CaptureAnchor();
                preserveScroll = false;
            }
            appearance = normalized;
            dirty = true;
            if (modeChanged) bufferValid = false;
            LoadBackground();
        }

        if (dirty)
        {
            if (!pageDragging && !introBoundaryDragging) StopTurn();
            InvalidateMeasure();
            InvalidateVisual();
        }
        else
        {
            if (footerChanged)
                InvalidateVisual();
            if (appearance.Mode == "scroll") ScrollOffsetChanged?.Invoke(offset, IntroSegmentHeight);
        }

        if (appearance.Mode != "scroll" && pendingPagedAdvanceIndex is { } pendingIndex)
        {
            if (value.NextChapterNoSourceIndex == pendingIndex || value.HasPrefetchFailed(pendingIndex))
                pendingPagedAdvanceIndex = null;
            else if (!value.IsAutoSwitchingNextChapter && value.HasMountedChapter(pendingIndex))
            {
                pendingPagedAdvanceIndex = null;
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (disposed || session is null || !session.HasMountedChapter(pendingIndex)) return;
                    EnsureLayout();
                    if (chapterPages.TryGetValue(pendingIndex, out var pendingPages) && pendingPages.Count > 0)
                        CommitPagedStreamChapter(pendingIndex, 0);
                });
            }
        }
        else if (appearance.Mode == "scroll") pendingPagedAdvanceIndex = null;
    }

    private static bool HasLayoutOrVisualDifference(NovelAppearance a, NovelAppearance b) =>
        a.Mode != b.Mode || a.FontSize != b.FontSize || a.FontFamily != b.FontFamily ||
        a.FontWeight != b.FontWeight || a.LineHeight != b.LineHeight ||
        a.ParagraphSpacing != b.ParagraphSpacing || a.Margin != b.Margin ||
        a.TopMargin != b.TopMargin || a.BottomMargin != b.BottomMargin ||
        a.ContentWidth != b.ContentWidth || a.Theme != b.Theme || a.Background != b.Background ||
        a.Foreground != b.Foreground || !ReferenceEquals(a.BackgroundImage, b.BackgroundImage) ||
        a.AnimateMs != b.AnimateMs || a.Conversion != b.Conversion;

    internal void PrepareIntroNextPreview(NovelBookSession value, NovelAppearance settings)
    {
        Present(value, settings);
        EnsureLayout();
        if (chapterPages.TryGetValue(0, out var firstPages) && firstPages.Count > 0)
        {
            renderChapterIndex = 0;
            renderPageIndex = 0;
            renderLoadingFrame = false;
            RenderPagedFrame(0, 0);
            LoadVisibleImages(allowIntroPreview: true);
        }
        else if (ActualWidth < 1 || ActualHeight < 1)
        {
            renderChapterIndex = 0;
            renderPageIndex = 0;
            renderLoadingFrame = !value.HasPreloadedChapter(0);
            if (renderLoadingFrame) RequestPreloadChapter(0);
            InvalidateVisual();
        }
        else
        {
            renderChapterIndex = 0;
            renderPageIndex = 0;
            renderLoadingFrame = true;
            RenderLoadingPageFrame();
            RequestPreloadChapter(0);
        }
    }

    internal bool ScrollToChapterTop(int chapterIndex)
    {
        if (appearance.Mode != "scroll") return false;
        EnsureLayout();
        var seg = FindSegment(chapterIndex);
        if (seg is null) return false;
        offset = Math.Clamp(seg.StartY, 0, Math.Max(0, totalHeight - ActualHeight));
        wheelTarget = offset;
        scrollVelocity = 0;
        momentumActive = false;
        PublishPosition();
        return true;
    }

    private void PruneImagesForStream()
    {
        if (session is null || images.Count == 0) return;
        var keep = new HashSet<(string BookUrl, string ChapterUrl)>();
        foreach (var item in session.StreamChapters)
        {
            if (item.Chapter is { ChapterUrl.Length: > 0 } ch) keep.Add((item.BookUrl, ch.ChapterUrl));
        }
        if (session.Chapter is { ChapterUrl.Length: > 0 } active) keep.Add((session.Book.BookUrl, active.ChapterUrl));
        foreach (var key in images.Keys.ToArray())
        {
            if (!keep.Contains((key.BookUrl, key.ChapterUrl)))
            {
                ReleaseImage(key);
                dimensions.Remove(key);
            }
        }
    }

    private void CapturePreserveScrollAnchor()
    {
        if (segments.Count == 0 || dirty)
        {
            preserveScroll = false;
            return;
        }
        var current = SegmentAtY(offset + 0.5) ?? segments[0];
        preserveScroll = true;
        preserveScrollChapterIndex = current.ChapterIndex;
        preserveScrollOldSegStartY = current.StartY;
        preserveScrollWithinSeg = offset - current.StartY;
    }

    private void ReflowPreservingScroll()
    {
        if (disposed) return;
        if (!dirty && segments.Count > 0) CapturePreserveScrollAnchor();
        StopTurn();
        bufferValid = false;
        dirty = true;
        InvalidateVisual();
    }

    private void ReflowPreservingPage()
    {
        if (disposed) return;
        if (!dirty && !pageDragging && !introBoundaryDragging)
        {
            if (session?.IntroStage == true) pendingAnchor = null;
            else
            {
                CaptureViewportAnchor();
                pendingAnchor = anchor;
            }
        }
        bufferValid = false;
        dirty = true;
        InvalidateVisual();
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
        if (rows.Count == 0) return -1;
        int lo = 0, hi = rows.Count;
        while (lo < hi) { int mid = lo + (hi - lo) / 2; if (rows[mid].Y + rows[mid].Height <= y) lo = mid + 1; else hi = mid; }
        return Math.Min(lo, rows.Count - 1);
    }

    private ChapterSegment? FindSegment(int chapterIndex)
    {
        for (int i = 0; i < segments.Count; i++)
            if (segments[i].ChapterIndex == chapterIndex) return segments[i];
        return null;
    }

    private ChapterSegment? SegmentAtY(double y)
    {
        if (segments.Count == 0) return null;
        for (int i = 0; i < segments.Count; i++)
        {
            var seg = segments[i];
            if (y < seg.EndY || i == segments.Count - 1) return seg;
        }
        return segments[^1];
    }

    private ChapterSegment? ActiveContentSegment()
    {
        if (activeChapterIndex >= 0 && FindSegment(activeChapterIndex) is { } hit) return hit;
        if (session?.Chapter is { } ch && FindSegment(ch.Index) is { } bySession) return bySession;
        for (int i = 0; i < segments.Count; i++)
            if (segments[i].ChapterIndex >= 0) return segments[i];
        return null;
    }

    private void Rendering(object? sender, object e)
    {
        double now = frameClock.Elapsed.TotalSeconds, dt = Math.Clamp(now - lastFrameTime, 0, .1); lastFrameTime = now;
        if (appearance.Mode != "scroll" || dirty || pressedPointer is not null || !DesktopVisual.IsVisible(this)) return;
        bool changed = false;
        double maxOffset = Math.Max(0, totalHeight - ActualHeight);
        if (momentumActive)
        {
            offset = Math.Clamp(offset + scrollVelocity * dt, 0, maxOffset);
            scrollVelocity *= Math.Pow(0.035, dt);
            changed = true;
            if (Math.Abs(scrollVelocity) < 2) { scrollVelocity = 0; momentumActive = false; }
        }
        double distance = wheelTarget - offset;
        if (Math.Abs(distance) >= .05)
        {
            offset += Math.Abs(distance) < .5 ? distance : distance * Math.Min(1, dt * 18);
            offset = Math.Clamp(offset, 0, maxOffset);
            changed = true;
        }
        if (changed) PublishPosition();
        if (!momentumActive && Math.Abs(wheelTarget - offset) < .05) StopRendering();
    }

    private void StartRendering() { if (!IsLoaded) return; XamlMedia.CompositionTarget.Rendering -= Rendering; XamlMedia.CompositionTarget.Rendering += Rendering; }
    private void StopRendering() { XamlMedia.CompositionTarget.Rendering -= Rendering; }

    private void SyncActiveStreamChapterFromReadingLine()
    {
        if (appearance.Mode != "scroll" || session is null || segments.Count == 0) return;
        double readingLineY = offset + Math.Clamp(ActualHeight * 0.35, 48, 180);
        var hit = SegmentAtY(readingLineY);
        if (hit is null) return;
        if (hit.ChapterIndex == activeChapterIndex && (hit.ChapterIndex == -1) == session.IntroStage) return;

        double localY = offset - hit.StartY;
        string oldSource = session.Book.InstallationId;
        activeChapterIndex = hit.ChapterIndex;
        suppressSelfSessionPresent = true;
        bool activated;
        try { activated = session.ActivateStreamChapter(hit.ChapterIndex); }
        finally { suppressSelfSessionPresent = false; }

        bool switchedSource = oldSource != session.Book.InstallationId;
        if (switchedSource) activeChapterIndex = session.Chapter?.Index ?? hit.ChapterIndex;
        displayedIntroStage = session.IntroStage;
        displayedChapterUrl = session.IntroStage ? null : session.Chapter?.ChapterUrl;
        displayedBlocks = session.Blocks;

        string nextSig = ComputeStreamSignature(session);
        if (nextSig != displayedStreamSignature)
        {
            displayedStreamSignature = nextSig;
            PruneImagesForStream();
            if (!switchedSource) ReflowPreservingScroll();
        }
        if (switchedSource)
        {
            displayedSourceKey = $"{session.Entry.BookId}|{session.Book.InstallationId}|{session.Book.Revision}";
            displayedStreamSignature = nextSig;
            pendingAnchor = null;
            preserveScroll = false;
            restoreRatio = false;
            dirty = true;
            EnsureLayout();
            activeChapterIndex = session.Chapter?.Index ?? activeChapterIndex;
            if (FindSegment(activeChapterIndex) is { } matched)
            {
                offset = Math.Clamp(matched.StartY + localY, 0, Math.Max(0, totalHeight - ActualHeight));
                wheelTarget = offset;
                CaptureViewportAnchor();
            }
        }
        if (activated)
            ActiveStreamChapterChanged?.Invoke(session.Chapter?.Index ?? hit.ChapterIndex);
    }

    private void CheckScrollBoundaries()
    {
        if (appearance.Mode != "scroll" || session is null || segments.Count == 0) return;
        double bottomThreshold = IsAutoScrolling ? Math.Max(AutoScrollPreloadBottomThreshold, ActualHeight * 0.8) : ScrollPreloadBottomThreshold;
        double remaining = totalHeight - ActualHeight - offset;
        if (remaining <= bottomThreshold)
        {
            ChapterSegment? lastContent = null;
            for (int i = segments.Count - 1; i >= 0; i--)
            {
                if (segments[i].ChapterIndex >= 0) { lastContent = segments[i]; break; }
            }
            if (session.HasPendingAutoSwitchedNext) return;
            int nextIndex = lastContent is not null ? lastContent.ChapterIndex + 1 : 0;
            if (nextIndex >= 0 && nextIndex < session.Chapters.Count && session.NextChapterNoSourceIndex != nextIndex)
            {
                if (session.HasPrefetchFailed(nextIndex)) _ = session.LoadNextChapterFromBottomAsync(nextIndex);
                else RequestPreloadChapter(nextIndex);
            }
        }
    }

    private void RequestPreloadChapter(int index)
    {
        if (session is null || index < 0 || index >= session.Chapters.Count) return;
        if (session.HasMountedChapter(index) || session.IsPreloadingChapter(index) || session.IsAutoSwitchingNextChapter ||
            session.NextChapterNoSourceIndex == index || session.HasPrefetchFailed(index)) return;
        _ = session.PreloadChapterAsync(index);
    }

    private void CaptureViewportAnchor()
    {
        var seg = ActiveContentSegment();
        if (seg is null || seg.Chapter is not { } chapter || seg.RowCount == 0) return;
        double top = appearance.Mode == "scroll"
            ? Math.Clamp(offset + PadTop, seg.StartY + PadTop, Math.Max(seg.StartY + PadTop, seg.EndY - 0.5))
            : offset + PadTop;
        int index = RowAtInSegment(seg, top + .01);
        if (index < 0 || index >= rows.Count) return;
        var first = rows[index];
        if (first.Block < 0)
        {
            int lastTitle = index;
            int segEndRow = seg.FirstRowIndex + seg.RowCount;
            while (lastTitle + 1 < segEndRow && rows[lastTitle + 1].Block < 0) lastTitle++;
            double titleStart = seg.StartY + PadTop;
            double titleEnd = rows[lastTitle].Y + rows[lastTitle].Height;
            anchor = new(chapter.ChapterUrl, chapter.Name, chapter.Index, 0, 0, 0,
                Math.Clamp((top - titleStart) / Math.Max(1, titleEnd - titleStart), 0, 1), true);
            return;
        }
        double fraction = first.Image.Length > 0
            ? Math.Clamp((top - ImageStartInSegment(seg, first.Block)) / Math.Max(1, first.ImageHeight), 0, 1) : 0;
        anchor = new(chapter.ChapterUrl, chapter.Name, chapter.Index, Math.Max(0, first.Block), Math.Max(0, first.Offset),
            Math.Clamp(ContentRatio(seg, first.Block, first.Offset, fraction), 0, 1),
            Math.Clamp((top - first.Y) / Math.Max(1, first.Height), 0, 1), false);
    }

    private static double ContentRatio(ChapterSegment seg, int block, int utf16, double imageFraction = 0)
    {
        if (seg.ContentPositions.Length <= 1 || seg.ContentPositions[^1] == 0 || block < 0 || block >= seg.Blocks.Count) return 0;
        return Math.Clamp((seg.ContentPositions[block] + (seg.Blocks[block].Type == "text" ? utf16 : imageFraction)) / seg.ContentPositions[^1], 0, 1);
    }

    private int RowAtInSegment(ChapterSegment seg, double y)
    {
        int lo = seg.FirstRowIndex, hi = seg.FirstRowIndex + seg.RowCount;
        if (lo >= hi) return -1;
        while (lo < hi) { int mid = lo + (hi - lo) / 2; if (rows[mid].Y + rows[mid].Height <= y) lo = mid + 1; else hi = mid; }
        return Math.Min(lo, seg.FirstRowIndex + seg.RowCount - 1);
    }

    private int FirstBlockRowInSegment(ChapterSegment seg, int block)
    {
        int lo = seg.FirstRowIndex, hi = seg.FirstRowIndex + seg.RowCount;
        if (lo >= hi) return -1;
        while (lo < hi) { int mid = lo + (hi - lo) / 2; if (rows[mid].Block < block) lo = mid + 1; else hi = mid; }
        return Math.Min(lo, seg.FirstRowIndex + seg.RowCount - 1);
    }

    private double ImageStartInSegment(ChapterSegment seg, int block)
    {
        int idx = FirstBlockRowInSegment(seg, block);
        return idx >= 0 ? rows[idx].Y : seg.StartY;
    }

    private static NovelAnchor AnchorAtRatio(double ratio, ChapterSegment? seg) =>
        seg?.Chapter is not { } chapter ? new() :
        ratio <= 0 ? new NovelAnchor(chapter.ChapterUrl, chapter.Name, chapter.Index, 0, 0, 0, 0, true) :
        NovelAnchorResolver.RatioAnchor(ratio, seg.Blocks, chapter);

    private double PositionOf(NovelAnchor saved, ChapterSegment? seg)
    {
        if (seg is null || seg.RowCount == 0 || seg.Blocks.Count == 0) return seg?.StartY ?? 0;
        int segEndRow = seg.FirstRowIndex + seg.RowCount;
        if (saved.InTitleZone && rows[seg.FirstRowIndex].Block < 0)
        {
            int end = FirstBlockRowInSegment(seg, 0);
            double titleStart = seg.StartY + PadTop;
            double bottom = end > seg.FirstRowIndex ? rows[end - 1].Y + rows[end - 1].Height : rows[seg.FirstRowIndex].Y + rows[seg.FirstRowIndex].Height;
            return Math.Max(seg.StartY, seg.StartY + saved.SublineRatio * Math.Max(0, bottom - titleStart));
        }
        int block = Math.Clamp(saved.BlockIndex, 0, seg.Blocks.Count - 1);
        int lo = FirstBlockRowInSegment(seg, block);
        int hi = FirstBlockRowInSegment(seg, block + 1);
        if (lo < 0) return seg.StartY;
        if (hi < 0 || hi >= segEndRow) hi = segEndRow;
        else if (rows[hi].Block == block) hi = Math.Min(segEndRow, hi + 1);
        int first = lo;
        while (lo < hi) { int mid = lo + (hi - lo) / 2; if (rows[mid].Block == block && rows[mid].Offset <= saved.Utf16Offset) lo = mid + 1; else hi = mid; }
        var target = rows[Math.Max(first, lo - 1)];
        if (target.Image.Length > 0 && seg.ContentPositions.Length > target.Block)
        {
            double fraction = Math.Clamp(saved.Ratio * seg.ContentPositions[^1] - seg.ContentPositions[target.Block], 0, 1);
            return ImageStartInSegment(seg, target.Block) + fraction * target.ImageHeight - PadTop;
        }
        return target.Y + saved.SublineRatio * target.Height - PadTop;
    }

    public string PageStatus => appearance.Mode == "scroll"
        ? (session?.IntroStage == true ? "0%" : $"{CaptureAnchor().Ratio:P0}")
        : (session?.IntroStage == true ? "封面" : $"{page + 1} / {Math.Max(1, pages.Count)}");

    public void Seek(double ratio)
    {
        TransientMotionInteracted?.Invoke(this, EventArgs.Empty); EnsureLayout();
        var seg = ActiveContentSegment();
        if (seg is null) return;
        double target = PositionOf(AnchorAtRatio(ratio, seg), seg);
        if (appearance.Mode == "scroll") offset = Math.Clamp(target, seg.StartY, Math.Max(seg.StartY, Math.Min(seg.EndY - ActualHeight, totalHeight - ActualHeight)));
        else if (pages.Count == 0) { page = 0; offset = seg.StartY; pendingAnchor = AnchorAtRatio(ratio, seg); }
        else { page = Math.Max(0, pages.FindLastIndex(p => p <= target + .1)); offset = pages[page]; }
        wheelTarget = offset;
        PublishPosition();
    }

    public async Task<bool> TurnAsync(int delta)
    {
        EnsureLayout();
        if (session is null || delta == 0) return false;
        if (session.IntroStage)
        {
            if (delta < 0) return false;
            if (appearance.Mode == "scroll")
            {
                double next = Math.Clamp(offset + Math.Max(1, ActualHeight * .85), 0, Math.Max(0, totalHeight - ActualHeight));
                if (next > offset + .1) { offset = next; wheelTarget = offset; PublishPosition(); return true; }
            }
            if (session.Chapters.Count > 0) { await session.ReadAsync(0); return true; }
            return false;
        }

        if (appearance.Mode == "scroll")
        {
            double maxOffset = Math.Max(0, totalHeight - ActualHeight);
            double next = Math.Clamp(offset + delta * Math.Max(1, ActualHeight * .85), 0, maxOffset);
            if (Math.Abs(next - offset) > .1) { offset = next; wheelTarget = offset; PublishPosition(); return true; }
            if (delta > 0)
            {
                var lastContent = segments.LastOrDefault(s => s.ChapterIndex >= 0);
                int nextIdx = (lastContent?.ChapterIndex ?? session.Chapter?.Index ?? -1) + 1;
                if (nextIdx >= 0 && nextIdx < session.Chapters.Count)
                {
                    if (session.NextChapterNoSourceIndex == nextIdx) return false;
                    await session.LoadNextChapterFromBottomAsync(nextIdx);
                    return false;
                }
            }
            else if (delta < 0)
            {
                var firstSeg = segments.FirstOrDefault();
                if (firstSeg is { ChapterIndex: > 0 })
                {
                    var preloaded = await session.PreloadChapterAsync(firstSeg.ChapterIndex - 1);
                    if (preloaded is not null) return true;
                    if (CrossChapterAsync is not null) { await CrossChapterAsync(firstSeg.ChapterIndex - 1); return true; }
                }
            }
            return false;
        }

        if (page + delta >= 0 && page + delta < pages.Count)
        {
            AnimateTurn(delta);
            page += delta;
            offset = pages[page];
            renderChapterIndex = activeChapterIndex;
            renderPageIndex = page;
            renderLoadingFrame = false;
            EnsurePagedAdjacentPreload();
            PublishPosition();
            return true;
        }

        int currentIdx = session.Chapter?.Index ?? activeChapterIndex;
        int targetIdx = currentIdx + delta;
        if (targetIdx == -1 && delta < 0)
        {
            if (BoundaryTurnToIntroRequested is not null)
            {
                BoundaryTurnToIntroRequested.Invoke();
                return true;
            }
            if (CrossChapterAsync is not null) { await CrossChapterAsync(-1); return true; }
            return false;
        }
        if (targetIdx >= 0 && targetIdx < session.Chapters.Count)
        {
            if (delta > 0 && session.NextChapterNoSourceIndex == targetIdx) return false;
            if (chapterPages.TryGetValue(targetIdx, out var targetPages) && targetPages.Count > 0 && session.HasPreloadedChapter(targetIdx))
            {
                AnimateTurn(delta);
                int landPage = delta < 0 ? targetPages.Count - 1 : 0;
                CommitPagedStreamChapter(targetIdx, landPage);
                return true;
            }
            if (delta > 0)
            {
                pendingPagedAdvanceIndex = targetIdx;
                await session.LoadNextChapterFromBottomAsync(targetIdx);
                return false;
            }
            if (CrossChapterAsync is not null) { await CrossChapterAsync(targetIdx); return true; }
        }
        return false;
    }

    private void CommitPagedStreamChapter(int targetIdx, int targetPage)
    {
        if (session is null) return;
        activeChapterIndex = targetIdx;
        pendingAnchor = null;
        restoreRatio = false;
        if (chapterPages.TryGetValue(targetIdx, out var targetPages) && targetPages.Count > 0)
        {
            pages = targetPages;
            page = Math.Clamp(targetPage, 0, pages.Count - 1);
            offset = pages[page];
            wheelTarget = offset;
            renderChapterIndex = targetIdx;
            renderPageIndex = page;
            renderLoadingFrame = false;
            CaptureViewportAnchor();
        }

        string oldSourceId = session.Book.InstallationId;
        suppressSelfSessionPresent = true;
        bool activated;
        try { activated = session.ActivateStreamChapter(targetIdx); }
        finally { suppressSelfSessionPresent = false; }

        bool switchedSource = oldSourceId != session.Book.InstallationId;
        if (session.Chapter is not null) activeChapterIndex = session.Chapter.Index;
        if (switchedSource)
        {
            displayedSourceKey = $"{session.Entry.BookId}|{session.Book.InstallationId}|{session.Book.Revision}";
            displayedStreamSignature = ComputeStreamSignature(session);
            pendingAnchor = null;
            restoreRatio = false;
            dirty = true;
            EnsureLayout();
            activeChapterIndex = session.Chapter?.Index ?? activeChapterIndex;
            if (chapterPages.TryGetValue(activeChapterIndex, out var committedPages) && committedPages.Count > 0)
            {
                pages = committedPages;
                page = 0;
                offset = pages[0];
                wheelTarget = offset;
                renderChapterIndex = activeChapterIndex;
                renderPageIndex = 0;
                renderLoadingFrame = false;
            }
        }
        displayedIntroStage = session.IntroStage;
        displayedChapterUrl = session.IntroStage ? null : session.Chapter?.ChapterUrl;
        displayedBlocks = session.Blocks;

        EnsurePagedAdjacentPreload();
        PublishPosition();
        if (activated) ActiveStreamChapterChanged?.Invoke(session.Chapter?.Index ?? targetIdx);

        string nextSig = ComputeStreamSignature(session);
        if (nextSig != displayedStreamSignature)
        {
            displayedStreamSignature = nextSig;
            PruneImagesForStream();
            deferredStreamRefresh = true;
            if (pendingTurn == 0 && !pageDragging)
            {
                deferredStreamRefresh = false;
                ReflowPreservingPage();
            }
        }
    }

    private void EnsurePagedAdjacentPreload()
    {
        if (appearance.Mode == "scroll" || session is null || activeChapterIndex < 0) return;
        if (page >= Math.Max(0, pages.Count - 2) && activeChapterIndex + 1 < session.Chapters.Count)
            RequestPreloadChapter(activeChapterIndex + 1);
        if (page <= 1 && activeChapterIndex > 0)
            RequestPreloadChapter(activeChapterIndex - 1);
    }

    public bool AdvanceScroll(double distance)
    {
        EnsureLayout();
        CheckScrollBoundaries();
        double next = Math.Clamp(offset + distance, 0, Math.Max(0, totalHeight - ActualHeight));
        if (next <= offset + .01) return false;
        offset = next; wheelTarget = offset; PublishPosition(); return true;
    }

    private void PublishPosition()
    {
        if (appearance.Mode == "scroll")
        {
            SyncActiveStreamChapterFromReadingLine();
            CheckScrollBoundaries();
            ScrollOffsetChanged?.Invoke(offset, IntroSegmentHeight);
        }
        CaptureViewportAnchor();
        LoadVisibleImages();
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
        StopTurn(); bufferValid = false;
        if (appearance.Mode != "scroll" || session?.IntroStage != true)
            pendingAnchor ??= CaptureAnchor();
        preserveScroll = false;
        dirty = true; InvalidateVisual();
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

    private IReadOnlyList<NovelStreamChapter> BuildStreamItemsForLayout()
    {
        if (session is null) return [];
        if (session.StreamChapters.Count > 0) return session.StreamChapters;
        if (session.HasContent && session.Chapter is not null)
        {
            return [new NovelStreamChapter(session.Chapter.Index, session.Chapter, session.ContentTitle,
                session.Blocks, session.ImageStyle, session.Book.InstallationId, session.Book.Revision, BookUrl: session.Book.BookUrl)];
        }
        if (session.IntroStage)
            return [new NovelStreamChapter(-1, null, session.Book.Name, [], "", session.Book.InstallationId, session.Book.Revision, BookUrl: session.Book.BookUrl)];
        return [];
    }

    private void EnsureLayout()
    {
        if (!dirty || ActualWidth < 1 || ActualHeight < 1) return;
        var saved = pendingAnchor ?? CaptureAnchor();
        bool hadPendingAnchor = pendingAnchor is not null;
        pendingAnchor = null;

        foreach (var layout in layouts) layout.Dispose();
        layouts.Clear(); rows.Clear(); segments.Clear(); chapterPages.Clear(); pages = [];

        textWidth = Math.Max(1, ActualWidth - PadX * 2);
        double viewportContentHeight = Math.Max(1, ActualHeight - PadTop - PadBottom);
        highContrast = DesktopTheme.GetIsHighContrast(this);
        foreground = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.Color(appearance.Foreground);
        background = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.Color(appearance.Background);

        CanvasTextFormat CreateFormat(string family, double size) => new()
        {
            FontFamily = family, FontSize = (float)size,
            FontWeight = new Windows.UI.Text.FontWeight { Weight = (ushort)appearance.FontWeight },
            WordWrapping = CanvasWordWrapping.Wrap,
            Direction = CanvasTextDirection.LeftToRightThenTopToBottom,
            LineSpacingMode = CanvasLineSpacingMode.Uniform,
            LineSpacing = (float)(size * appearance.LineHeight),
            LineSpacingBaseline = (float)(size * (appearance.LineHeight - 1) / 2 + size * .8)
        };

        using var titleFormat = CreateFormat(appearance.FontFamily, Math.Max(22, appearance.FontSize + 5));
        titleFormat.HorizontalAlignment = CanvasHorizontalAlignment.Left;
        using var bodyFormat = CreateFormat(appearance.FontFamily, appearance.FontSize);

        var streamItems = BuildStreamItemsForLayout();
        double y = 0;

        foreach (var item in streamItems)
        {
            if (item.Index == -1)
            {
                double segHeight = appearance.Mode == "scroll" ? Math.Max(ActualHeight, introHeight) : ActualHeight;
                segments.Add(new ChapterSegment(-1, null, item.Title, [], "", y, y + segHeight, rows.Count, 0, [0]));
                if (appearance.Mode == "scroll") y += segHeight;
                continue;
            }

            double segStart = y;
            int firstRow = rows.Count;
            double pageStart = segStart;
            var segPages = new List<double> { segStart };
            string chapterUrl = item.Chapter?.ChapterUrl ?? "";

            y += PadTop;
            if (item.Title.Length > 0)
            {
                y += ChapterTitleTopSpacing;
                AddText(item.Index, chapterUrl, item.BookUrl, item.InstallationId, item.Revision, item.Title, -1, titleFormat, segPages, ref pageStart, ref y);
                y += ChapterTitleBottomSpacing;
            }

            var positions = new double[item.Blocks.Count + 1];
            for (int blockIndex = 0; blockIndex < item.Blocks.Count; blockIndex++)
            {
                var block = item.Blocks[blockIndex];
                positions[blockIndex + 1] = positions[blockIndex] + (block.Type == "text" ? Math.Max(1, block.Text.Length) : 1);
                if (block.Type == "image")
                {
                    var key = (item.BookUrl, chapterUrl, blockIndex);
                    var size = dimensions.GetValueOrDefault(key);
                    double imageWidth = textWidth;
                    double imageHeight = size.Width > 0 ? textWidth * size.Height / size.Width : Math.Min(viewportContentHeight, textWidth * .65);
                    if (appearance.Mode != "scroll" && imageHeight > viewportContentHeight && item.ImageStyle != "FULL")
                    { imageWidth *= viewportContentHeight / imageHeight; imageHeight = viewportContentHeight; }
                    double used = 0;
                    do
                    {
                        double slice = appearance.Mode == "scroll" ? imageHeight : Math.Min(viewportContentHeight, imageHeight - used);
                        AddRow(new Row(item.Index, chapterUrl, blockIndex, 0, y, slice, Image: block.Src, Width: imageWidth, ImageOffset: used, ImageHeight: imageHeight,
                            BookUrl: item.BookUrl, InstallationId: item.InstallationId, Revision: item.Revision), segPages, ref pageStart);
                        y += slice; used += slice;
                    } while (used < imageHeight - .1);
                    y += appearance.ParagraphSpacing;
                    continue;
                }
                if (block.Type == "text")
                {
                    AddText(item.Index, chapterUrl, item.BookUrl, item.InstallationId, item.Revision, block.Text, blockIndex, bodyFormat, segPages, ref pageStart, ref y);
                    y += appearance.ParagraphSpacing;
                }
            }

            y += PadBottom;
            double segEnd = y;
            chapterPages[item.Index] = segPages;
            segments.Add(new ChapterSegment(item.Index, item.Chapter, item.Title, item.Blocks, item.ImageStyle,
                segStart, segEnd, firstRow, rows.Count - firstRow, positions));
        }

        double footerPadding = 0;
        if (appearance.Mode == "scroll" && session is not null)
        {
            var lastContent = segments.LastOrDefault(s => s.ChapterIndex >= 0);
            int nextIdx = lastContent is not null ? lastContent.ChapterIndex + 1 : 0;
            if (nextIdx >= 0 && nextIdx < session.Chapters.Count &&
                (session.IsPreloadingChapter(nextIdx) || session.NextChapterNoSourceIndex == nextIdx || session.IsAutoSwitchingNextChapter))
                footerPadding = StreamFooterHeight;
        }
        totalHeight = Math.Max(ActualHeight, y + footerPadding);

        activeChapterIndex = session?.IntroStage == true ? -1 : (session?.Chapter?.Index ?? (segments.FirstOrDefault(s => s.ChapterIndex >= 0)?.ChapterIndex ?? -1));
        var activeSeg = ActiveContentSegment();
        if (activeSeg is not null && chapterPages.TryGetValue(activeSeg.ChapterIndex, out var activePages))
            pages = activePages;
        else
            pages = [0];

        bool restoreFromRatio = restoreRatio;
        restoreRatio = false;
        double maxOffset = Math.Max(0, totalHeight - ActualHeight);

        if (appearance.Mode == "scroll")
        {
            if (preserveScroll && FindSegment(preserveScrollChapterIndex) is { } preservedSeg)
            {
                double deltaY = preservedSeg.StartY - preserveScrollOldSegStartY;
                offset = Math.Clamp(preservedSeg.StartY + preserveScrollWithinSeg, 0, maxOffset);
                wheelTarget = Math.Clamp(wheelTarget + deltaY, 0, maxOffset);
                if (pendingWheelNudgeUp && deltaY > 0.5)
                {
                    pendingWheelNudgeUp = false;
                    wheelTarget = Math.Clamp(offset - Math.Min(deltaY, 120), 0, maxOffset);
                    StartRendering();
                }
            }
            else if (session?.IntroStage == true && !hadPendingAnchor)
            {
                offset = 0;
                wheelTarget = 0;
            }
            else if (activeSeg is not null)
            {
                if (restoreFromRatio) saved = AnchorAtRatio(saved.Ratio, activeSeg);
                double targetY = PositionOf(saved, activeSeg);
                offset = Math.Clamp(targetY, 0, maxOffset);
                wheelTarget = offset;
            }
            else
            {
                offset = 0;
                wheelTarget = 0;
            }
            preserveScroll = false;
        }
        else
        {
            preserveScroll = false;
            if (activeSeg is not null && pages.Count > 0)
            {
                if (activeChapterIndex < 0)
                {
                    page = 0;
                    offset = pages[0];
                    renderChapterIndex = activeSeg.ChapterIndex;
                    renderPageIndex = 0;
                    renderLoadingFrame = false;
                }
                else
                {
                    if (restoreFromRatio) saved = AnchorAtRatio(saved.Ratio, activeSeg);
                    double targetY = PositionOf(saved, activeSeg);
                    page = Math.Max(0, pages.FindLastIndex(p => p <= targetY + .1));
                    offset = pages[page];
                    renderChapterIndex = activeSeg.ChapterIndex;
                    renderPageIndex = page;
                    renderLoadingFrame = false;
                }
            }
            else
            {
                page = 0;
                offset = 0;
                renderChapterIndex = activeChapterIndex;
                renderPageIndex = 0;
                if (activeChapterIndex >= 0 || session?.HasPreloadedChapter(0) == true)
                    renderLoadingFrame = false;
            }
            wheelTarget = offset;
        }

        dirty = false;
        bufferValid = false;

        if (restoreFromRatio || appearance.Mode == "scroll")
        {
            CaptureViewportAnchor();
        }
        else if (activeSeg?.Chapter is { } current)
        {
            int block = Math.Clamp(saved.BlockIndex, 0, Math.Max(0, activeSeg.Blocks.Count - 1));
            int textOffset = block < activeSeg.Blocks.Count && activeSeg.Blocks[block].Type == "text"
                ? NovelAnchorResolver.AlignUtf16Offset(saved.Utf16Offset, activeSeg.Blocks[block].Text) : 0;
            anchor = saved with
            {
                ChapterUrl = current.ChapterUrl,
                ChapterTitle = current.Name,
                ChapterIndex = current.Index,
                BlockIndex = block,
                Utf16Offset = textOffset
            };
        }

        if (appearance.Mode == "scroll")
            ScrollOffsetChanged?.Invoke(offset, IntroSegmentHeight);
        else
            EnsurePagedAdjacentPreload();

        LoadVisibleImages();
        LayoutCompleted?.Invoke(this, EventArgs.Empty);
    }

    private void AddText(int chapterIndex, string chapterUrl, string bookUrl, string installationId, long revision,
        string text, int blockIndex, CanvasTextFormat format,
        List<double> segPages, ref double pageStart, ref double y)
    {
        if (text.Length == 0) return;
        int rawLead = 0, indentCount = 0;
        string displayText = text;
        if (blockIndex >= 0)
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
            int rawOffset = blockIndex < 0 ? start : start <= indentCount ? 0 : Math.Min(text.Length, rawLead + (start - indentCount));
            AddRow(new Row(chapterIndex, chapterUrl, blockIndex, rawOffset, y, lineHeight, layout, textY,
                BookUrl: bookUrl, InstallationId: installationId, Revision: revision), segPages, ref pageStart);
            y += lineHeight; textY += lineHeight; start += line.CharacterCount;
        }
    }

    private void AddRow(Row row, List<double> segPages, ref double pageStart)
    {
        if (appearance.Mode != "scroll" && row.Y + row.Height > pageStart + ActualHeight - PadBottom && row.Y > pageStart + PadTop)
        {
            pageStart = row.Y - PadTop;
            segPages.Add(pageStart);
        }
        rows.Add(row);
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
        if (!scroll)
        {
            int targetIdx = activeChapterIndex >= 0 ? activeChapterIndex : (ActiveContentSegment()?.ChapterIndex ?? -1);
            if (targetIdx >= 0 && chapterPages.TryGetValue(targetIdx, out var targetPages) && targetPages.Count > 0)
            {
                renderChapterIndex = targetIdx;
                renderPageIndex = targetIdx == activeChapterIndex ? Math.Clamp(page, 0, targetPages.Count - 1) : 0;
                renderLoadingFrame = false;
                bufferOriginY = targetPages[renderPageIndex];
                drawOffset = bufferOriginY;
            }
            else
            {
                if (renderLoadingFrame)
                {
                    RenderLoadingPageFrame();
                    return;
                }
                renderChapterIndex = activeChapterIndex;
                renderPageIndex = page;
                bufferOriginY = offset;
                drawOffset = bufferOriginY;
            }
            drawHeight = ActualHeight;
        }
        else
        {
            drawHeight = ActualHeight + TileHeight * 2;
            bufferOriginY = Math.Max(0, offset - TileHeight);
            drawOffset = bufferOriginY;
        }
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

    private void RenderPagedFrame(int targetChapterIdx, int targetPageIdx)
    {
        if (disposed || resourcesPaused || ActualWidth < 1 || ActualHeight < 1) return;
        if (!chapterPages.TryGetValue(targetChapterIdx, out var targetPages) || targetPages.Count == 0)
        {
            RenderLoadingPageFrame();
            return;
        }
        int clampedPage = Math.Clamp(targetPageIdx, 0, targetPages.Count - 1);
        renderChapterIndex = targetChapterIdx;
        renderPageIndex = clampedPage;
        renderLoadingFrame = false;
        drawHeight = ActualHeight;
        bufferOriginY = targetPages[clampedPage];
        drawOffset = bufferOriginY;
        frame.Height = drawHeight; frame.VerticalAlignment = Xaml.VerticalAlignment.Top;
        frame.Source = raster.Render(new(ActualWidth, drawHeight), PixelsPerDip, DrawPage);
        frameTransform.Y = 0;
        bufferValid = true;
    }

    private void RenderLoadingPageFrame()
    {
        if (disposed || resourcesPaused || ActualWidth < 1 || ActualHeight < 1) return;
        renderLoadingFrame = true;
        drawHeight = ActualHeight;
        frame.Height = drawHeight; frame.VerticalAlignment = Xaml.VerticalAlignment.Top;
        frame.Source = raster.Render(new(ActualWidth, drawHeight), PixelsPerDip, DrawLoadingCanvas);
        frameTransform.Y = 0;
        bufferValid = false;
    }

    private void DrawLoadingCanvas(CanvasDrawingSession context)
    {
        var bounds = new Rect(0, 0, ActualWidth, drawHeight);
        context.FillRectangle(bounds, background);
        if (backgroundImage is not null && !highContrast) context.DrawImage(backgroundImage, bounds);
        using var format = new CanvasTextFormat
        {
            FontFamily = appearance.FontFamily,
            FontSize = 15,
            FontWeight = FontWeights.Normal,
            HorizontalAlignment = CanvasHorizontalAlignment.Center,
            VerticalAlignment = CanvasVerticalAlignment.Center
        };
        var muted = Color.FromArgb(0x99, foreground.R, foreground.G, foreground.B);
        context.DrawText("正在加载", bounds, muted, format);
    }

    private void DrawPage(CanvasDrawingSession context)
    {
        bool scroll = appearance.Mode == "scroll";
        if (!scroll)
        {
            var bounds = new Rect(0, 0, ActualWidth, drawHeight);
            context.FillRectangle(bounds, background);
            if (backgroundImage is not null && !highContrast) context.DrawImage(backgroundImage, bounds);
        }
        double x = (ActualWidth - textWidth) / 2;
        double topClip = scroll ? 0 : PadTop;
        double bottomClip = scroll ? 0 : PadBottom;
        double start = drawOffset + topClip;
        double end = drawOffset + drawHeight - bottomClip;
        if (!scroll)
        {
            var seg = FindSegment(renderChapterIndex);
            if (seg is not null && chapterPages.TryGetValue(renderChapterIndex, out var targetPages))
            {
                double nextPageEnd = renderPageIndex + 1 < targetPages.Count ? targetPages[renderPageIndex + 1] + PadTop : seg.EndY;
                end = Math.Min(end, Math.Min(seg.EndY, nextPageEnd));
            }
        }
        double clipHeight = Math.Max(0, end - drawOffset - topClip);
        CanvasTextFormat? placeholderFormat = null;
        try
        {
            using (scroll ? null : context.CreateLayer(1, new Rect(0, topClip, ActualWidth, clipHeight)))
            {
                CanvasTextLayout? lastLayout = null;
                int startRow = Math.Max(0, RowAt(start));
            for (int i = startRow; i < rows.Count; i++)
            {
                var row = rows[i];
                if (!scroll && row.ChapterIndex != renderChapterIndex)
                {
                    if (row.Y >= end) break;
                    continue;
                }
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
                    var key = (row.BookUrl, row.ChapterUrl, row.Block);
                    if (images.TryGetValue(key, out var image) && image.Bitmap is { } bitmap)
                        context.DrawImage(bitmap, new Rect((ActualWidth - row.Width) / 2, row.Y - drawOffset - row.ImageOffset, row.Width, row.ImageHeight));
                    else
                    {
                        placeholderFormat ??= new CanvasTextFormat { FontFamily = "Segoe UI", FontSize = (float)appearance.FontSize, FontWeight = FontWeights.Normal };
                        var seg = FindSegment(row.ChapterIndex);
                        string alt = seg is not null && row.Block >= 0 && row.Block < seg.Blocks.Count ? seg.Blocks[row.Block].Alt : "";
                        context.DrawText(alt.Length > 0 ? alt : "图片", (float)x, (float)(row.Y - drawOffset), foreground, placeholderFormat);
                    }
                }
            }
            }

            if (!scroll && session is not null && session.NextChapterNoSourceIndex == renderChapterIndex + 1 &&
                renderPageIndex == Math.Max(0, pages.Count - 1))
            {
                using var noticeFormat = new CanvasTextFormat
                {
                    FontFamily = appearance.FontFamily,
                    FontSize = 13,
                    FontWeight = FontWeights.Normal,
                    HorizontalAlignment = CanvasHorizontalAlignment.Center,
                    VerticalAlignment = CanvasVerticalAlignment.Center
                };
                context.DrawText("暂无可用书源", new Rect(0, drawHeight - PadBottom - 28, ActualWidth, 24), foreground, noticeFormat);
            }

            if (scroll && session is not null)
            {
                var lastContent = segments.LastOrDefault(s => s.ChapterIndex >= 0);
                int nextIdx = lastContent is not null ? lastContent.ChapterIndex + 1 : 0;
                if (nextIdx >= 0 && nextIdx < session.Chapters.Count && (session.IsPreloadingChapter(nextIdx) || session.NextChapterNoSourceIndex == nextIdx || session.IsAutoSwitchingNextChapter))
                {
                    double footerY = totalHeight - StreamFooterHeight - drawOffset;
                    double footerTextY = footerY + 8;
                    if (footerTextY < drawHeight && footerTextY + 40 > 0)
                    {
                        using var footerFormat = new CanvasTextFormat
                        {
                            FontFamily = appearance.FontFamily,
                            FontSize = 14,
                            FontWeight = FontWeights.Normal,
                            HorizontalAlignment = CanvasHorizontalAlignment.Center,
                            VerticalAlignment = CanvasVerticalAlignment.Center
                        };
                        var muted = Color.FromArgb(0xCC, foreground.R, foreground.G, foreground.B);
                        context.DrawText(session.NextChapterNoSourceIndex == nextIdx ? "暂无可用书源" : "正在加载", new Rect(0, footerTextY, ActualWidth, 40), muted, footerFormat);
                    }
                }
            }
        }
        finally { placeholderFormat?.Dispose(); }
    }

    private void StopTurn()
    {
        pendingTurn = 0;
        if (!disposed && IsLoaded && XamlRoot is { IsHostVisible: true })
        {
            var fv = ElementCompositionPreview.GetElementVisual(frame);
            var pv = ElementCompositionPreview.GetElementVisual(previous);
            var sv = ElementCompositionPreview.GetElementVisual(coverShadow);
            fv.StopAnimation("Offset");
            pv.StopAnimation("Offset");
            sv.StopAnimation("Offset");
            fv.Offset = Vector3.Zero;
            pv.Offset = Vector3.Zero;
            sv.Offset = Vector3.Zero;
        }
        previous.Source = null; frameTransform.X = previousTransform.X = 0;
        coverShadow.Visibility = Xaml.Visibility.Collapsed; coverShadowTransform.X = 0; coverShadow.Opacity = 1;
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
        preserveScroll = false;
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
    }

    private void AnimateTurn(int delta)
    {
        StopTurn();
        if (disposed || resourcesPaused || !IsLoaded || !DesktopVisual.IsVisible(this) ||
            appearance.Mode is "none" or "scroll" || !SystemAppearance.AnimationsEnabled || ActualWidth < 1) return;
        RenderFrame();
        previous.Source = raster.Snapshot();
        Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(previous, appearance.Mode == "cover" && delta > 0 ? 2 : 0);
        Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(frame, appearance.Mode == "cover" && delta > 0 ? 0 : 2);
        Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(coverShadow, 3);
        pendingTurn = delta;
    }

    private void StartTurn(Action? onCompleted = null)
    {
        int direction = pendingTurn; pendingTurn = 0;
        if (disposed || resourcesPaused || !IsLoaded || !DesktopVisual.IsVisible(this) ||
            appearance.Mode is "none" or "scroll" || !SystemAppearance.AnimationsEnabled || ActualWidth < 1)
        {
            dragDisplacement = 0;
            StopTurn();
            onCompleted?.Invoke();
            return;
        }
        var compositor = ElementCompositionPreview.GetElementVisual(this).Compositor;
        var frameVisual = ElementCompositionPreview.GetElementVisual(frame);
        var previousVisual = ElementCompositionPreview.GetElementVisual(previous);
        var shadowVisual = ElementCompositionPreview.GetElementVisual(coverShadow);
        float width = (float)ActualWidth;
        float fromFrame = appearance.Mode == "cover"
            ? (direction < 0 ? -width + (float)dragDisplacement : 0)
            : direction * width + (float)dragDisplacement;
        float toFrame = 0;
        float fromPrevious = appearance.Mode == "cover"
            ? (direction > 0 ? (float)dragDisplacement : 0)
            : (float)dragDisplacement;
        float toPrevious = appearance.Mode == "cover"
            ? (direction > 0 ? -width : 0)
            : direction * -width;

        frameTransform.X = 0;
        previousTransform.X = 0;
        coverShadowTransform.X = 0;

        var easing = compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, .61f), new Vector2(.36f, 1f));
        var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
        var duration = TimeSpan.FromMilliseconds(Math.Max(1, appearance.AnimateMs));

        var a = compositor.CreateVector3KeyFrameAnimation();
        a.InsertKeyFrame(0, new Vector3(fromFrame, 0, 0));
        a.InsertKeyFrame(1, new Vector3(toFrame, 0, 0), easing);
        a.Duration = duration;

        var b = compositor.CreateVector3KeyFrameAnimation();
        b.InsertKeyFrame(0, new Vector3(fromPrevious, 0, 0));
        b.InsertKeyFrame(1, new Vector3(toPrevious, 0, 0), easing);
        b.Duration = duration;

        frameVisual.StartAnimation("Offset", a);
        previousVisual.StartAnimation("Offset", b);

        if (appearance.Mode == "cover")
        {
            coverShadow.Visibility = Xaml.Visibility.Visible;
            coverShadow.Opacity = 0.6;
            float fromShadow = direction > 0 ? width + (float)dragDisplacement : (float)dragDisplacement;
            float toShadow = direction > 0 ? 0 : width;
            var s = compositor.CreateVector3KeyFrameAnimation();
            s.InsertKeyFrame(0, new Vector3(fromShadow, 0, 0));
            s.InsertKeyFrame(1, new Vector3(toShadow, 0, 0), easing);
            s.Duration = duration;
            shadowVisual.StartAnimation("Offset", s);
        }

        dragDisplacement = 0;
        batch.Completed += (_, _) => DispatcherQueue.TryEnqueue(() =>
        {
            if (disposed || resourcesPaused || !IsLoaded || XamlRoot is not { IsHostVisible: true }) return;
            StopTurn();
            onCompleted?.Invoke();
            if (deferredStreamRefresh)
            {
                deferredStreamRefresh = false;
                ReflowPreservingPage();
            }
        });
        batch.End();
    }

    private void ClearBackground()
    {
        if (backgroundImage is null) return;
        backgroundImage.Dispose();
        backgroundImage = null;
        PaperBackgroundSource = null;
        BackgroundChanged?.Invoke();
    }

    private void LoadBackground()
    {
        if (!ReferenceEquals(backgroundBytes, appearance.BackgroundImage))
        {
            backgroundBytes = appearance.BackgroundImage;
            backgroundRequest?.Cancel(); backgroundRequest = null; ClearBackground();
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
                    if (ReferenceEquals(owner, backgroundRequest))
                    {
                        backgroundImage = bitmap.CreateBitmap(device);
                        PaperBackgroundSource = bitmap.CreateSource();
                        BackgroundChanged?.Invoke();
                        if (appearance.Mode != "scroll") InvalidateVisual();
                    }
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

    private void LoadVisibleImages(bool allowIntroPreview = false)
    {
        if (session is null || !DesktopVisual.IsVisible(this) || disposed || resourcesPaused || dirty || rows.Count == 0) return;
        if (appearance.Mode != "scroll" && session.IntroStage && !allowIntroPreview) return;
        var visible = new Dictionary<(string BookUrl, string ChapterUrl, int Block), Row>();
        double startY = offset;
        double endY = offset + ActualHeight;
        int startRow = Math.Max(0, RowAt(startY));
        for (int i = startRow; i < rows.Count && rows[i].Y < endY; i++)
        {
            var row = rows[i];
            if (appearance.Mode != "scroll" && row.ChapterIndex != renderChapterIndex) continue;
            if (row.Image.Length > 0 && row.ChapterUrl.Length > 0)
            {
                var key = (row.BookUrl, row.ChapterUrl, row.Block);
                if (!images.ContainsKey(key)) visible[key] = row;
            }
        }
        foreach (var (key, row) in visible)
        {
            var lease = new ImageLease(); images.Add(key, lease);
            string url = row.Image;
            var book = session.Book with { InstallationId = row.InstallationId, Revision = row.Revision, BookUrl = row.BookUrl };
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
                bool readSucceeded = false;
                try
                {
                    var source = await sources.RequireAsync(book, ct);
                    reference = await sources.ImageAsync(source, url, book.BookUrl, "content", ct);
                    bytes = await sources.ReadImageAsync(reference, ct);
                    readSucceeded = true;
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
                            if (!readSucceeded)
                            {
                                DebugLog.Warn(DebugCategories.Novel, "reader.image", "release.after_read_error", new { reference }, error: error);
                            }
                            else if (NovelSourceService.IsTransportEndedReleaseError(error))
                            {
                                DebugLog.Warn(DebugCategories.Novel, "reader.image", "release.transport_ended", new { reference }, error: error);
                            }
                            else
                            {
                                DebugLog.Warn(DebugCategories.Novel, "reader.image", "release.failed", new { reference }, error: error);
                                if (!lease.Released) ReportError?.Invoke("图片资源释放失败");
                            }
                        }
                    }
                }
                try
                {
                    var bitmap = await Task.Run(() => ReaderImagePixels.Decode(bytes, 0), ct);
                    ct.ThrowIfCancellationRequested();
                    if (!images.TryGetValue(key, out var current) || !ReferenceEquals(current, lease)) return;
                    lease.Bitmap = bitmap.CreateBitmap(device);
                    dimensions[key] = (bitmap.PixelWidth, bitmap.PixelHeight);
                    if (appearance.Mode == "scroll") ReflowPreservingScroll();
                    else ReflowPreservingPage();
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

    private void ReleaseImage((string BookUrl, string ChapterUrl, int Block) key)
    {
        if (!images.Remove(key, out var lease)) return;
        lease.Bitmap?.Dispose(); lease.Bitmap = null;
        var task = Release(); releasing.Add(task); _ = Observe();
        async Task Observe() { try { await task; } finally { releasing.Remove(task); } }
        async Task Release()
        {
            try { await lease.Task; }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Novel, "reader.image", "drain.failed", new { bookUrl = key.BookUrl, chapterUrl = key.ChapterUrl, block = key.Block }, error: error);
            }
            finally { lease.Released = true; }
        }
    }

    private void ReleaseAllImages() { foreach (var key in images.Keys.ToArray()) ReleaseImage(key); }

    public async Task DrainImagesAsync()
    {
        resourcesPaused = true; ClearFrame(); backgroundRequest?.Cancel(); backgroundRequest = null; ClearBackground(); ReleaseAllImages();
        await Task.WhenAll(releasing.Concat(backgrounds).ToArray());
    }

    internal void ResumeImages() { resourcesPaused = false; LoadBackground(); LoadVisibleImages(); InvalidateVisual(); }

    private void BeginPointerContact(Point point)
    {
        wheelTarget = offset; StopTurn();
        dragStartX = dragLastX = point.X; dragLastTime = 0; dragVelocity = 0; dragClock.Restart();
        dragged = false; pressed = new(point.X, point.Y);
        topPullDistance = 0; topPullTriggered = false;
    }

    private bool ResolvePagedDragTarget(int direction, out int targetChapterIdx, out int targetPageIdx, out bool isLoading)
    {
        targetChapterIdx = activeChapterIndex;
        targetPageIdx = page;
        isLoading = false;
        if (session is null) return false;

        if (direction > 0)
        {
            if (page + 1 < pages.Count)
            {
                targetChapterIdx = activeChapterIndex;
                targetPageIdx = page + 1;
                return true;
            }
            int nextIdx = activeChapterIndex + 1;
            if (nextIdx >= session.Chapters.Count || session.NextChapterNoSourceIndex == nextIdx) return false;
            targetChapterIdx = nextIdx;
            if (chapterPages.TryGetValue(nextIdx, out var nextPages) && nextPages.Count > 0 && session.HasPreloadedChapter(nextIdx))
            {
                targetPageIdx = 0;
                isLoading = false;
            }
            else
            {
                targetPageIdx = 0;
                isLoading = true;
                RequestPreloadChapter(nextIdx);
            }
            return true;
        }
        else
        {
            if (page > 0)
            {
                targetChapterIdx = activeChapterIndex;
                targetPageIdx = page - 1;
                return true;
            }
            int prevIdx = activeChapterIndex - 1;
            if (prevIdx == -1)
            {
                targetChapterIdx = -1;
                targetPageIdx = 0;
                return true;
            }
            if (prevIdx < 0) return false;
            targetChapterIdx = prevIdx;
            if (chapterPages.TryGetValue(prevIdx, out var prevPages) && prevPages.Count > 0 && session.HasPreloadedChapter(prevIdx))
            {
                targetPageIdx = prevPages.Count - 1;
                isLoading = false;
            }
            else
            {
                targetPageIdx = -1;
                isLoading = true;
                RequestPreloadChapter(prevIdx);
            }
            return true;
        }
    }

    private void EndPointerContact(Point end)
    {
        if (pressed is not { } start) return;
        bool moved = dragged; pressed = null;

        if (introBoundaryDragging)
        {
            introBoundaryDragging = false;
            double width = Math.Max(1, ActualWidth);
            bool commit = Math.Abs(dragDisplacement) >= Math.Max(56, width * .18) || Math.Abs(dragVelocity) >= .45;
            BoundaryIntroFinished?.Invoke(dragDirection, dragDisplacement, width, commit);
            dragDisplacement = 0;
            return;
        }

        if (pageDragging)
        {
            pageDragging = false;
            double width = Math.Max(1, ActualWidth);
            bool commit = Math.Abs(dragDisplacement) >= Math.Max(56, width * .18) || Math.Abs(dragVelocity) >= .45;
            if (commit)
            {
                int committedChapter = dragTargetChapterIndex;
                int committedPage = dragTargetPage;
                bool targetLoading = dragTargetIsLoading;
                int committedDir = dragDirection;
                pendingTurn = dragDirection;
                StartTurn(() =>
                {
                    if (committedChapter == dragOriginalChapterIndex)
                    {
                        page = committedPage;
                        offset = pages[page];
                        renderChapterIndex = activeChapterIndex;
                        renderPageIndex = page;
                        renderLoadingFrame = false;
                        EnsurePagedAdjacentPreload();
                        PublishPosition();
                    }
                    else if (!targetLoading && session?.HasPreloadedChapter(committedChapter) == true)
                    {
                        CommitPagedStreamChapter(committedChapter, committedPage);
                    }
                    else if (CrossChapterAsync is not null)
                    {
                        RunCrossChapter(committedChapter, committedDir);
                    }
                });
            }
            else
            {
                pendingTurn = 0;
                if (appearance.Mode == "none" || !SystemAppearance.AnimationsEnabled)
                {
                    RestoreOriginalPageAfterCancel();
                    return;
                }
                var compositor = ElementCompositionPreview.GetElementVisual(this).Compositor;
                var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
                var easing = compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, .61f), new Vector2(.36f, 1f));
                var duration = TimeSpan.FromMilliseconds(Math.Max(1, appearance.AnimateMs));
                var fv = ElementCompositionPreview.GetElementVisual(frame);
                var pv = ElementCompositionPreview.GetElementVisual(previous);
                var sv = ElementCompositionPreview.GetElementVisual(coverShadow);
                float curFrameX = (float)frameTransform.X;
                float curPrevX = (float)previousTransform.X;
                float curShadowX = (float)coverShadowTransform.X;
                float targetFrameX = appearance.Mode == "cover"
                    ? (dragDirection < 0 ? -(float)width : 0)
                    : dragDirection * (float)width;
                frameTransform.X = 0;
                previousTransform.X = 0;
                coverShadowTransform.X = 0;
                var fa = compositor.CreateVector3KeyFrameAnimation();
                fa.InsertKeyFrame(0, new Vector3(curFrameX, 0, 0));
                fa.InsertKeyFrame(1, new Vector3(targetFrameX, 0, 0), easing);
                fa.Duration = duration;
                var pa = compositor.CreateVector3KeyFrameAnimation();
                pa.InsertKeyFrame(0, new Vector3(curPrevX, 0, 0));
                pa.InsertKeyFrame(1, Vector3.Zero, easing);
                pa.Duration = duration;
                fv.StartAnimation("Offset", fa);
                pv.StartAnimation("Offset", pa);
                if (appearance.Mode == "cover")
                {
                    float targetShadowX = dragDirection > 0 ? (float)width : 0;
                    var sa = compositor.CreateVector3KeyFrameAnimation();
                    sa.InsertKeyFrame(0, new Vector3(curShadowX, 0, 0));
                    sa.InsertKeyFrame(1, new Vector3(targetShadowX, 0, 0), easing);
                    sa.Duration = duration;
                    sv.StartAnimation("Offset", sa);
                }
                batch.Completed += (_, _) => DispatcherQueue.TryEnqueue(RestoreOriginalPageAfterCancel);
                batch.End();
            }
            return;
        }

        if (!moved)
        {
            scrollVelocity = 0; momentumActive = false;
            topPullDistance = 0; topPullTriggered = false;
            HandleClick(end);
            return;
        }

        if (appearance.Mode == "scroll")
        {
            if (topPullTriggered && segments.FirstOrDefault() is { ChapterIndex: > 0 } firstSeg)
            {
                pendingWheelNudgeUp = false;
                RequestPreloadChapter(firstSeg.ChapterIndex - 1);
            }
            topPullDistance = 0;
            topPullTriggered = false;
            momentumActive = Math.Abs(scrollVelocity) > 2;
            if (momentumActive) StartRendering();
            return;
        }

        double dx = end.X - dragStartX;
        if (Math.Abs(dx) > Math.Max(56, ActualWidth * .18))
            Turn(dx < 0 ? 1 : -1);
    }

    private void RestoreOriginalPageAfterCancel()
    {
        if (disposed || resourcesPaused || !IsLoaded || XamlRoot is null) return;
        activeChapterIndex = dragOriginalChapterIndex;
        if (chapterPages.TryGetValue(activeChapterIndex, out var restoredPages) && restoredPages.Count > 0)
        {
            pages = restoredPages;
            page = Math.Clamp(dragOriginalPage, 0, pages.Count - 1);
            offset = pages[page];
        }
        renderChapterIndex = activeChapterIndex;
        renderPageIndex = page;
        renderLoadingFrame = false;
        dragDisplacement = 0;
        StopTurn();
        InvalidateVisual();
        if (deferredStreamRefresh)
        {
            deferredStreamRefresh = false;
            ReflowPreservingPage();
        }
    }

    private void RunCrossChapter(int targetChapterIndex, int direction)
    {
        if (CrossChapterAsync is null) return;
        if (RunInteraction is { } run) run(() => CrossChapterAsync(targetChapterIndex));
        else _ = Observe();
        async Task Observe()
        {
            try { await CrossChapterAsync(targetChapterIndex); }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Novel, "reader", "cross_chapter.failed", new { targetChapterIndex, direction }, error: error);
                ReportError?.Invoke(NovelCapability.FormatReaderError(error));
            }
        }
    }

    private bool UpdatePointerContact(Point point)
    {
        if (pressed is not { } start) return false;
        if (appearance.Mode == "scroll")
        {
            double dy = start.Y - point.Y;
            if (Math.Abs(dy) < 3 && !dragged) return false;
            if (dy < 0 && offset <= 0.5 && segments.FirstOrDefault() is { ChapterIndex: > 0 } firstSeg)
            {
                topPullDistance = Math.Min(TopPullMaxDistance, topPullDistance + (-dy) * TopPullDamping);
                if (!topPullTriggered && topPullDistance >= TopPullTriggerDistance)
                {
                    topPullTriggered = true;
                    RequestPreloadChapter(firstSeg.ChapterIndex - 1);
                }
            }
            else
            {
                topPullDistance = 0;
            }
            ScrollDrag(dy); pressed = point; dragged = true; return true;
        }

        double displacement = point.X - dragStartX;
        if (!dragged && Math.Abs(displacement) < 8) return false;
        dragged = true;
        DragStarted?.Invoke(this, EventArgs.Empty);
        double now = dragClock.Elapsed.TotalMilliseconds;
        dragVelocity = (point.X - dragLastX) / Math.Max(1, now - dragLastTime); dragLastX = point.X; dragLastTime = now;

        if (appearance.Mode == "none") return true;
        if (appearance.Mode is not ("cover" or "slide")) return false;

        if (!pageDragging && !introBoundaryDragging)
        {
            TransientMotionInteracted?.Invoke(this, EventArgs.Empty);
            EnsureLayout();
            dragDirection = displacement < 0 ? 1 : -1;
            if (!ResolvePagedDragTarget(dragDirection, out int targetIdx, out int targetPg, out bool isLoading))
                return false;

            if (targetIdx == -1)
            {
                introBoundaryDragging = true;
                dragOriginalChapterIndex = activeChapterIndex;
                dragOriginalPage = page;
                dragTargetChapterIndex = -1;
                dragTargetPage = 0;
                dragDisplacement = Math.Clamp(displacement, 0, ActualWidth);
                BoundaryIntroDragging?.Invoke(-1, dragDisplacement, Math.Max(1, ActualWidth), true);
                return true;
            }

            dragOriginalChapterIndex = activeChapterIndex;
            dragOriginalPage = page;
            dragTargetChapterIndex = targetIdx;
            dragTargetPage = targetPg;
            dragTargetIsLoading = isLoading;

            RenderFrame();
            previous.Source = raster.Snapshot();

            if (isLoading)
                RenderLoadingPageFrame();
            else
                RenderPagedFrame(targetIdx, targetPg);

            pageDragging = true;
            Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(previous, appearance.Mode == "cover" && dragDirection > 0 ? 2 : 0);
            Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(frame, appearance.Mode == "cover" && dragDirection > 0 ? 0 : 2);
            Microsoft.UI.Xaml.Controls.Canvas.SetZIndex(coverShadow, 3);
        }

        if (introBoundaryDragging)
        {
            dragDisplacement = Math.Clamp(displacement, 0, ActualWidth);
            BoundaryIntroDragging?.Invoke(-1, dragDisplacement, Math.Max(1, ActualWidth), true);
            return true;
        }

        double width = Math.Max(1, ActualWidth);
        dragDisplacement = dragDirection > 0 ? Math.Clamp(displacement, -width, 0) : Math.Clamp(displacement, 0, width);
        double progress = Math.Clamp(Math.Abs(dragDisplacement) / width, 0, 1);

        if (appearance.Mode == "cover")
        {
            coverShadow.Visibility = Xaml.Visibility.Visible;
            coverShadow.Opacity = 0.24 + progress * 0.36;
            previousTransform.X = dragDirection > 0 ? dragDisplacement : 0;
            frameTransform.X = dragDirection < 0 ? -width + dragDisplacement : 0;
            coverShadowTransform.X = dragDirection > 0 ? dragDisplacement + width : dragDisplacement;
        }
        else
        {
            coverShadow.Visibility = Xaml.Visibility.Collapsed;
            previousTransform.X = dragDisplacement;
            frameTransform.X = dragDirection * width + dragDisplacement;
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
        EnsureLayout();
        offset = Math.Clamp(offset + distance, 0, Math.Max(0, totalHeight - ActualHeight));
        wheelTarget = offset;
        scrollVelocity = distance / Math.Max(.001, dragClock.Elapsed.TotalSeconds);
        dragClock.Restart();
        PublishPosition();
    }

    internal void HandleViewportClick(Point viewportPoint, WinSize viewportSize)
    {
        if (InterceptCanvasTap?.Invoke() == true) return;
        wheelTarget = offset;
        if (session?.IntroStage == true || (appearance.Mode == "scroll" && IntroSegmentHeight > 0 && offset + viewportPoint.Y < IntroSegmentHeight))
        {
            ControlsRequested?.Invoke(this, EventArgs.Empty);
            return;
        }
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
            EnsureLayout();
            double maximum = Math.Max(0, totalHeight - ActualHeight);
            bool atRest = Math.Abs(wheelTarget - offset) < .5;
            if (delta > 0 && offset <= .5 && atRest)
            {
                if (segments.FirstOrDefault() is { ChapterIndex: > 0 } firstSeg)
                {
                    pendingWheelNudgeUp = true;
                    RequestPreloadChapter(firstSeg.ChapterIndex - 1);
                }
                return;
            }
            if (delta < 0 && offset >= maximum - .5 && atRest)
            {
                CheckScrollBoundaries();
                return;
            }
            wheelTarget = Math.Clamp(wheelTarget - delta, 0, maximum);
            StartRendering();
        }
        else Turn(delta < 0 ? 1 : -1);
    }

    internal void HandleWheelImmediate(int delta)
    {
        TransientMotionInteracted?.Invoke(this, EventArgs.Empty);
        if (appearance.Mode == "scroll")
        {
            EnsureLayout();
            double maximum = Math.Max(0, totalHeight - ActualHeight);
            if (delta > 0 && offset <= .5)
            {
                if (segments.FirstOrDefault() is { ChapterIndex: > 0 } firstSeg)
                {
                    pendingWheelNudgeUp = true;
                    RequestPreloadChapter(firstSeg.ChapterIndex - 1);
                }
                return;
            }
            if (delta < 0 && offset >= maximum - .5)
            {
                CheckScrollBoundaries();
                return;
            }
            offset = Math.Clamp(offset - delta, 0, maximum);
            wheelTarget = offset;
            scrollVelocity = 0;
            momentumActive = false;
            PublishPosition();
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
                ReportError?.Invoke(NovelCapability.FormatReaderError(error));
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
        foreach (var layout in layouts) layout.Dispose(); layouts.Clear(); rows.Clear(); segments.Clear(); chapterPages.Clear(); ClearBackground();
    }
}
