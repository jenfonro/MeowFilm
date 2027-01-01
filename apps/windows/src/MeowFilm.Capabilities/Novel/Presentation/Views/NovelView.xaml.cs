using System.Diagnostics;
using System.Numerics;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.UI.ViewManagement;

namespace MeowFilm.Capabilities;

public sealed partial class NovelView : UserControl, IDesktopHeaderSource, IDisposable
{
    private sealed record DockRestoreState(bool ResumeAuto, bool ShowAutoPanel, NovelAnchor? Anchor);

    private readonly NovelCapability module;
    private readonly bool isPopoutHost;
    private readonly Action<bool>? requestDock;
    private readonly NovelSidebarView? sidebar;
    private readonly NovelReadingSurface surface;
    private readonly NovelReaderIntroView intro;
    private readonly NovelOperationLifetime saves = new();
    private readonly DispatcherTimer saveTimer = new() { Interval = TimeSpan.FromMilliseconds(220) };
    private readonly DispatcherTimer autoResumeTimer = new() { Interval = TimeSpan.FromMilliseconds(800) };
    private readonly Stopwatch clock = new();
    private double lastFrame, autoElapsed, lastAutoSave;
    private CatalogBrowseView? browseView;
    private bool automatic, automaticTempPaused, disposed, hostVisible, suppressSliderSeek, suppressAutoSpeedChange;
    private bool lastControlsVisible, lastReaderVisible, lastIntroBackVisible, lastChapterBackVisible;
    private NovelAppearance? lastPresentedAppearance;
    private bool? lastHighContrast;
    private bool? lastShelfState;
    private SolidColorBrush? cachedPanelBrush, cachedPanelFgBrush, cachedPanelBorderBrush;
    private SolidColorBrush? cachedShelfDangerBg, cachedShelfDangerBorder, cachedShelfDangerFg;
    private Point? introDragStart;
    private uint? introDragPointer;
    private bool introStageDragging, introBoundaryAnimating;
    private double introDragLastX, introDragLastTime, introDragVelocity, introDragDisplacement;
    private readonly Stopwatch introDragClock = new();
    private FrameworkElement? activeIntroModal;
    private FrameworkElement? activeReaderSheet;
    private TaskCompletionSource? activeReaderSheetTcs;
    private bool activeReaderSheetDismissOnOutside;
    private Func<bool>? activeReaderSheetCanDismiss;
    private Task automaticOperation = Task.CompletedTask;
    private string renderedRoute = "", renderedDataKey = "";
    private NovelBookSession? renderedSession;
    private DesktopWindow? attachedWindow;
    private NovelReaderWindow? readerWindow;
    private bool dockingReaderWindow;
    private DockRestoreState? pendingDockRestore;
    private TaskCompletionSource? dockReadyTcs;
    private readonly long visibleToken, hostVisibleToken;
    private readonly Dictionary<string, double> scrollPositions = [];

    internal IReadOnlyList<FrameworkElement> CaptionInteractiveRegions =>
        ReaderSurface.Visibility != Visibility.Visible
            ? []
            : ReaderControls.Visibility == Visibility.Visible
                ? [BackButton, TopRightActions]
                : IntroBackButton.Visibility == Visibility.Visible
                    ? [IntroBackButton]
                    : ReaderTopStatusBar.Visibility == Visibility.Visible ? [ReaderChapterBackButton] : [];

    private FrameworkElement ReaderModalOwner => ReaderSurface;

    private NovelView ActiveReader => !isPopoutHost && readerWindow is { IsClosed: false } rw ? rw.ReaderView : this;

    internal bool IsReaderPoppedOut => !isPopoutHost && readerWindow is { IsClosed: false };
    internal object? ReaderWindowBounds => readerWindow is { IsClosed: false } rw ? rw.BoundsState : null;
    internal FrameworkElement? ReaderWindowRoot => readerWindow is { IsClosed: false } rw ? rw.Root : null;
    internal FrameworkElement? ActiveInteractionOwner =>
        readerWindow is { IsClosed: false } rw && DesktopVisual.IsVisible(rw.ReaderView)
            ? rw.ReaderView
            : DesktopVisual.IsVisible(this) ? this : null;

    internal bool IsAutoReadPanelOpen => automatic && AutoReadPanel.Visibility == Visibility.Visible;
    internal NovelAnchor CaptureLiveAnchor() => surface.MaterializeScrollPosition();
    internal void ApplyReadingAnchor(NovelAnchor nextAnchor) => surface.ApplyAnchor(nextAnchor);

    private string LocalActiveReaderPanel =>
        automatic
            ? (automaticTempPaused ? "auto_pause" : AutoReadPanel.Visibility == Visibility.Visible ? "auto_panel" : "auto_read")
            : activeReaderSheet switch
            {
                NovelCatalogDialogView => "catalog",
                NovelSwitchSourceDialogView => "switch_source",
                NovelReaderSettingsSheet sheet => sheet.ActiveSubPanelName,
                NovelClickAreaEditorView => "click_zones",
                FrameworkElement element when ReferenceEquals(element, activeIntroModal) => "intro_modal",
                _ => ReaderControls.Visibility == Visibility.Visible ? "controls" : "none"
            };

    internal string DebugActiveReaderPanel => ActiveReader.LocalActiveReaderPanel;
    internal bool DebugAutoReading => ActiveReader.automatic;
    internal string DebugReaderPageStatus => ActiveReader.surface.PageStatus;
    internal Task<bool> DebugTurnReaderPageAsync(int delta) => ActiveReader.surface.TurnAsync(delta);

    public NovelView(NovelCapability module) : this(module, isPopoutHost: false, requestDock: null) { }

    internal NovelView(NovelCapability module, bool isPopoutHost, Action<bool>? requestDock)
    {
        this.module = module;
        this.isPopoutHost = isPopoutHost;
        this.requestDock = requestDock;
        sidebar = isPopoutHost ? null : new(module);
        surface = new NovelReadingSurface(module.Sources) { ReportError = module.Notify };
        intro = new(module);
        suppressAutoSpeedChange = true;
        InitializeComponent();
        suppressAutoSpeedChange = false;
        ReaderSurfaceHost.Content = surface;
        IntroHost.Content = intro;
        surface.PositionChanged += (_, _) => { UpdatePosition(); ScheduleSave(); };
        surface.BackgroundChanged += UpdatePaperBackdrop;
        readerClockTimer.Tick += ReaderClockTimer_Tick;
        surface.LayoutCompleted += (_, _) => UpdatePosition();
        surface.ControlsRequested += (_, _) => ToggleReaderControls();
        surface.InterceptCanvasTap = InterceptAutoReadPanelTap;
        surface.MapToViewport = pt => (surface.TransformToVisual(Stage).TransformPoint(pt), new Windows.Foundation.Size(Stage.ActualWidth, Stage.ActualHeight));
        surface.TransientMotionInteracted += (_, _) => TemporarilyPauseAutomatic();
        surface.DragStarted += (_, _) => SetControlsVisible(false);
        surface.ScrollOffsetChanged += SyncIntroScrollPosition;
        surface.ActiveStreamChapterChanged += OnActiveStreamChapterChanged;
        surface.BoundaryIntroDragging += OnSurfaceBoundaryIntroDragging;
        surface.BoundaryIntroFinished += OnSurfaceBoundaryIntroFinished;
        surface.BoundaryTurnToIntroRequested += OnSurfaceBoundaryTurnToIntroRequested;
        surface.AttachStageInput();
        Stage.PointerCaptureLost += (_, _) => CancelIntroStageDragOnCaptureLost();
        ReaderSurface.KeyDown += ReaderSheetLayer_KeyDown;
        KeyDown += (s, e) => { if (activeReaderSheet is not null && !e.Handled) ReaderSheetLayer_KeyDown(s, e); };
        intro.ControlsRequested = () => { ResetIntroStagePointer(); ToggleReaderControls(); };
        intro.StartReadingRequested = StartReadingFromIntroAsync;
        intro.ContentHeightChanged += (_, _) => SyncIntroHeightToSurface();
        surface.CrossChapterAsync = index => ChangeChapterAsync(index, automatic, fromPage: true);
        surface.RunInteraction = module.RunUi;
        saveTimer.Tick += (_, _) => { saveTimer.Stop(); if (!disposed) module.RunUi(_ => SavePositionCoreAsync()); };
        autoResumeTimer.Tick += (_, _) => { autoResumeTimer.Stop(); if (!disposed) automaticTempPaused = false; };
        if (!isPopoutHost)
        {
            visibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (_, _) =>
            {
                if (disposed) return;
                if (!DesktopPresentation.GetIsVisible(this) && !IsReaderPoppedOut) PauseReadingCore();
                SyncReaderClock();
            });
            hostVisibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, (_, _) => SyncHostVisible());
        }
        Loaded += (_, _) =>
        {
            if (disposed) return;
            AttachWindow();
            if (!isPopoutHost) SyncHostVisible();
            clock.Restart();
            lastFrame = 0;
            SyncReaderClock();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            hostVisible = false;
            readerClockTimer.Stop();
            if (disposed)
            {
                CompositionTarget.Rendering -= Rendering;
                clock.Stop();
                DetachWindow();
                return;
            }
            if (isPopoutHost)
            {
                CompositionTarget.Rendering -= Rendering;
                clock.Stop();
                PauseReadingCore(save: false);
                DetachWindow();
                return;
            }
            if (!IsReaderPoppedOut)
            {
                CompositionTarget.Rendering -= Rendering;
                clock.Stop();
                PauseReadingCore();
                module.CancelPresentation();
                module.Session?.Cancel();
            }
            DetachWindow();
        };
    }

    private void TemporarilyPauseAutomatic()
    {
        if (!automatic) return;
        automaticTempPaused = true;
        autoResumeTimer.Stop();
        autoResumeTimer.Start();
    }

    private void SetControlsVisible(bool visible)
    {
        var next = visible ? Visibility.Visible : Visibility.Collapsed;
        bool changed = ReaderControls.Visibility != next;
        ReaderControls.Visibility = next;
        UpdateIntroBackVisibility();
        UpdateReaderStatusVisibility();
        if (changed) NotifyCaptionRegionsChanged();
    }

    private void UpdateIntroBackVisibility()
    {
        bool show = ReaderSurface.Visibility == Visibility.Visible
            && module.Session is { IntroStage: true }
            && ReaderControls.Visibility != Visibility.Visible
            && ReaderSheetLayer.Visibility != Visibility.Visible;
        var next = show ? Visibility.Visible : Visibility.Collapsed;
        bool changed = IntroBackButton.Visibility != next || IntroBackLayer.Visibility != next;
        IntroBackLayer.Visibility = next;
        IntroBackButton.Visibility = next;
        if (changed) NotifyCaptionRegionsChanged();
    }

    private void NotifyCaptionRegionsChanged()
    {
        if (isPopoutHost) return;
        bool controlsVis = ReaderControls.Visibility == Visibility.Visible;
        bool readerVis = ReaderSurface.Visibility == Visibility.Visible;
        bool introBackVis = IntroBackButton.Visibility == Visibility.Visible;
        bool chapterBackVis = ReaderTopStatusBar.Visibility == Visibility.Visible;
        if (controlsVis == lastControlsVisible && readerVis == lastReaderVisible &&
            introBackVis == lastIntroBackVisible && chapterBackVis == lastChapterBackVisible) return;
        lastControlsVisible = controlsVis;
        lastReaderVisible = readerVis;
        lastIntroBackVisible = introBackVis;
        lastChapterBackVisible = chapterBackVis;
        module.RaisePropertyChanged(nameof(IDesktopImmersiveSource.ImmersiveCaptionRegions));
    }

    private void SyncHostVisible()
    {
        bool next = !disposed && IsLoaded && DesktopPresentation.GetIsHostVisible(this);
        if (next == hostVisible) return;
        hostVisible = next;
        if (next)
        {
            Present();
            module.Discovery.ResumeDiscoveryIfVisible();
            module.RefreshReaderSettings();
        }
        SyncReaderClock();
    }

    internal FrameworkElement SidebarView => sidebar ?? throw new InvalidOperationException("Popout novel reader host does not own a sidebar.");

    public DesktopHeaderContribution Header => new(
        module.Route switch
        {
            NovelCapability.HomeRoute => "小说",
            NovelCapability.DataRoute => "栏目详情",
            _ => ""
        },
        SearchVisible: module.Route != NovelCapability.ReaderRoute)
    {
        SearchTargetId = "novel",
        SearchContextId = module.Route
    };

    public event EventHandler? HeaderChanged;
    internal void PostNotice(string text) => NoticeOutlet.Post(ActiveReader, text);
    internal Task SavePositionOnlyAsync() => ActiveReader.SavePositionCoreAsync();

    private string CurrentDataScrollKey =>
        module.Discovery.ExploreSource is { } src && module.Discovery.DataSections.Contains(module.Discovery.ActiveNovelData)
            ? $"{NovelCapability.DataRoute}:{src.InstallationId}:{module.Discovery.ActiveNovelData.Key}"
            : NovelCapability.DataRoute;

    internal void ResetBrowseScroll()
    {
        foreach (var key in scrollPositions.Keys.Where(k =>
            k == NovelCapability.HomeRoute || k == NovelCapability.DataRoute || k.StartsWith(NovelCapability.DataRoute + ":", StringComparison.Ordinal)).ToArray())
        {
            scrollPositions.Remove(key);
        }
        browseView?.ResetHomeScroll();
        browseView?.ResetDataScroll();
    }

    internal void ClearDataScrollMemory()
    {
        scrollPositions.Remove(CurrentDataScrollKey);
        browseView?.ResetDataScroll();
    }

    private void SaveCurrentScrollPosition()
    {
        if (browseView is null) return;
        if (renderedRoute == NovelCapability.HomeRoute) scrollPositions[NovelCapability.HomeRoute] = browseView.HomeScrollHost.VerticalOffset;
        else if (renderedRoute == NovelCapability.DataRoute) scrollPositions[renderedDataKey] = browseView.DataScrollHost.VerticalOffset;
    }

    private double ComputePaperWidth(NovelAppearance value)
    {
        double stageWidth = Stage.ActualWidth > 0 ? Stage.ActualWidth : 960;
        return stageWidth > 460
            ? Math.Clamp(value.ContentWidth, 320, Math.Max(320, stageWidth - 96))
            : Math.Max(320, stageWidth);
    }

    private double ComputeSheetWidth(double paperWidth)
    {
        double stageWidth = Stage.ActualWidth > 0 ? Stage.ActualWidth : paperWidth;
        return Math.Clamp(paperWidth - 24, 280, Math.Max(280, stageWidth - 24));
    }

    private void UpdatePaperGeometry(NovelAppearance value)
    {
        double paperWidth = ComputePaperWidth(value);
        double sheetWidth = ComputeSheetWidth(paperWidth);
        Paper.Width = paperWidth;
        IntroBackLayer.Width = paperWidth;
        ReaderControls.Width = paperWidth;
        AutoReadPanel.Width = paperWidth;
        if (activeReaderSheet is FrameworkElement sheet &&
            (sheet is NovelCatalogDialogView or NovelSwitchSourceDialogView or NovelReaderSettingsSheet ||
             ReferenceEquals(sheet, activeIntroModal)))
        {
            sheet.Width = IsBottomReaderDrawer(sheet) ? paperWidth : sheetWidth;
        }
    }

    private void Stage_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!disposed && ReaderSurface.Visibility == Visibility.Visible)
            UpdatePaperGeometry(module.Library.ReadingAppearance);
    }

    private void PaperViewport_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        PaperViewportClip.Rect = new Rect(0, 0, PaperViewport.ActualWidth, PaperViewport.ActualHeight);
        intro.SetViewportHeight(PaperViewport.ActualHeight);
        SyncIntroHeightToSurface();
        UpdatePaperBackdrop();
    }

    private void SyncIntroHeightToSurface()
    {
        if (disposed || ReaderSurface.Visibility != Visibility.Visible) return;
        double h = Math.Max(PaperViewport.ActualHeight, intro.MeasuredContentHeight);
        if (module.Library.ReadingAppearance.Mode == "scroll" && h > 0)
            IntroHost.Height = h;
        if (h > 0) surface.SetIntroHeight(h);
    }

    private void SyncIntroScrollPosition(double scrollOffset, double introSegHeight)
    {
        if (disposed || introBoundaryAnimating || introStageDragging) return;
        if (module.Library.ReadingAppearance.Mode != "scroll") return;
        UpdatePaperFadeVisibility(scrollOffset, introSegHeight);
        if (introSegHeight <= 0 || module.Session?.HasStreamIntro != true)
        {
            IntroHost.Visibility = Visibility.Collapsed;
            IntroHostTransform.X = 0;
            IntroHostTransform.Y = 0;
            return;
        }
        bool visible = scrollOffset < introSegHeight - 0.5;
        IntroHostTransform.X = 0;
        IntroHostTransform.Y = -scrollOffset;
        IntroHost.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        ReaderSurfaceHostTransform.X = 0;
        IntroCoverShadow.Visibility = Visibility.Collapsed;
    }

    private void OnActiveStreamChapterChanged(int chapterIndex)
    {
        if (disposed || module.Session is not { } session) return;
        UpdateIntroChromeState(session);
        UpdateIntroBackVisibility();
        UpdatePosition();
        if (chapterIndex >= 0)
            module.RunUi(_ => SavePositionCoreAsync());
    }

    private void UpdateIntroChromeState(NovelBookSession session)
    {
        UpdateReaderDrawerControls();
        AutoToolButton.IsEnabled = !session.IntroStage;
        AutoToolButton.Visibility = session.IntroStage ? Visibility.Collapsed : Visibility.Visible;
        AutoToolColumn.Width = session.IntroStage ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        ProgressSlider.IsEnabled = !session.IntroStage;

        bool canPurchase = !session.IntroStage &&
            session.Chapter is { IsVip: true, IsPay: false } &&
            module.Sources.Sources.Any(s => s.InstallationId == session.Book.InstallationId && s.Enabled && s.Actions.Contains("payAction"));
        MoreButton.Visibility = canPurchase ? Visibility.Visible : Visibility.Collapsed;

        bool canPrev = !session.IntroStage && (session.Chapter?.Index ?? 0) > 0;
        bool canNext = session.IntroStage
            ? session.Chapters.Count > 0
            : (session.Chapter?.Index ?? -1) + 1 < session.Chapters.Count;
        PreviousChapterButton.IsEnabled = canPrev;
        PreviousChapterButton.Opacity = canPrev ? 1 : 0.45;
        NextChapterButton.IsEnabled = canNext;
        NextChapterButton.Opacity = canNext ? 1 : 0.45;
    }

    internal void Present()
    {
        if (disposed) return;
        sidebar?.Present();
        bool poppedOut = !isPopoutHost && readerWindow is { IsClosed: false } && module.Session is not null;
        bool showReader = isPopoutHost ? module.Session is not null : !poppedOut && module.Route == NovelCapability.ReaderRoute && module.Session is not null;
        bool wasReaderVisible = ReaderSurface.Visibility == Visibility.Visible;
        bool changed = isPopoutHost ? !ReferenceEquals(renderedSession, module.Session) : renderedRoute != module.Route || !ReferenceEquals(renderedSession, module.Session);
        if (!isPopoutHost && changed) SaveCurrentScrollPosition();
        BrowseHost.Visibility = isPopoutHost || showReader ? Visibility.Collapsed : Visibility.Visible;
        ReaderSurface.Visibility = showReader ? Visibility.Visible : Visibility.Collapsed;
        if (showReader && module.Session is { } session)
        {
            var value = module.Library.ReadingAppearance;
            bool highContrast = DesktopTheme.GetIsHighContrast(this);
            bool appearanceDirty = lastPresentedAppearance is null
                || lastHighContrast != highContrast
                || !NovelLibraryStore.AppearanceEquals(lastPresentedAppearance, value);

            if (appearanceDirty)
            {
                bool dark = !highContrast && NovelTextStyle.IsDark(value);

                var stageColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.StageColor(value);
                var paperColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.BodyColor(value);
                var textColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.TextColor(value);
                var paperBorder = highContrast ? textColor : NovelTextStyle.PaperBorderColor(value);
                var panelColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.PanelColor(value);
                var panelFgColor = highContrast ? textColor : NovelTextStyle.PanelForeground(value);
                var panelMutedColor = highContrast ? textColor : NovelTextStyle.PanelMutedForeground(value);
                var panelCellColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.ButtonFace) : NovelTextStyle.PanelCellColor(value);
                var panelSelectedBg = highContrast ? textColor : NovelTextStyle.PanelSelectedCellColor(value);
                var panelSelectedFg = highContrast ? paperColor : NovelTextStyle.PanelSelectedForeground(value);
                var panelBorderColor = highContrast ? textColor : NovelTextStyle.PanelBorderColor(value);

                var panelBrush = new SolidColorBrush(panelColor);
                var panelFgBrush = new SolidColorBrush(panelFgColor);
                var panelMutedBrush = new SolidColorBrush(panelMutedColor);
                var panelCellBrush = new SolidColorBrush(panelCellColor);
                var panelBorderBrush = new SolidColorBrush(panelBorderColor);
                var textBrush = new SolidColorBrush(textColor);

                cachedPanelBrush = panelBrush;
                cachedPanelFgBrush = panelFgBrush;
                cachedPanelBorderBrush = panelBorderBrush;
                cachedShelfDangerBg = new SolidColorBrush(NovelTextStyle.DangerSoftColor(value));
                cachedShelfDangerBorder = new SolidColorBrush(Windows.UI.Color.FromArgb(dark ? (byte)0x55 : (byte)0x40, 255, 59, 48));
                cachedShelfDangerFg = new SolidColorBrush(NovelTextStyle.DangerColor);

                var controlTheme = highContrast ? ElementTheme.Default : dark ? ElementTheme.Dark : ElementTheme.Light;
                Paper.RequestedTheme = controlTheme;
                IntroBackLayer.RequestedTheme = controlTheme;
                ReaderControls.RequestedTheme = controlTheme;
                AutoReadPanel.RequestedTheme = controlTheme;

                Stage.Background = new SolidColorBrush(stageColor);
                paperScrollMode = value.Mode == "scroll";
                paperHighContrast = highContrast;
                paperBackdropColor = paperScrollMode ? OpaquePaperOverStage(paperColor, stageColor) : paperColor;
                Paper.Background = new SolidColorBrush(paperBackdropColor);
                Paper.BorderBrush = new SolidColorBrush(paperBorder);
                Foreground = textBrush;
                BrightnessMask.Opacity = highContrast ? 0 : Math.Clamp(1 - value.Brightness, 0, 0.7);
                UpdatePaperGeometry(value);

                var hairlineBrush = new SolidColorBrush(highContrast ? textColor : NovelTextStyle.HairlineColor(value));
                Topbar.Background = panelBrush;
                TopbarHairline.Background = hairlineBrush;
                BottomBarHairline.Background = hairlineBrush;
                var statusForeground = new SolidColorBrush(highContrast ? textColor : Windows.UI.Color.FromArgb(0xB0, textColor.R, textColor.G, textColor.B));
                ReaderChapterBackButton.Foreground = statusForeground;
                ReaderProgressText.Foreground = statusForeground;
                ReaderTimeText.Foreground = statusForeground;
                AutoReadStatusEntryButton.Foreground = statusForeground;

                // Top bar buttons
                BackButton.Background = panelBrush;
                BackButton.BorderBrush = panelBorderBrush;
                BackButton.Foreground = panelFgBrush;

                SourcePill.Background = panelBrush;
                SourcePill.BorderBrush = panelBorderBrush;
                SourcePill.Foreground = panelFgBrush;
                SourcePill.Content = "换源";

                PopoutButton.Background = panelBrush;
                PopoutButton.BorderBrush = panelBorderBrush;
                PopoutButton.Foreground = panelFgBrush;
                PopoutButton.Visibility = isPopoutHost ? Visibility.Collapsed : Visibility.Visible;

                MoreButton.Background = panelBrush;
                MoreButton.BorderBrush = panelBorderBrush;
                MoreButton.Foreground = panelFgBrush;

                // Side buttons
                var sideBackground = new SolidColorBrush(highContrast ? panelCellColor : NovelTextStyle.SideButtonBackground(value));
                var sideBorder = new SolidColorBrush(highContrast ? textColor : NovelTextStyle.SideButtonBorder(value));
                foreach (var sideBtn in new[] { IntroButton, RefreshButton, NightButton, IntroBackButton })
                {
                    sideBtn.Background = sideBackground;
                    sideBtn.BorderBrush = sideBorder;
                    sideBtn.Foreground = panelFgBrush;
                }
                NightIcon.Kind = dark ? DesktopIconKind.Sun : DesktopIconKind.Moon;
                AutomationProperties.SetName(NightButton, dark ? "切换到日间主题" : "切换到夜间主题");

                // Bottom bar
                BottomBar.Background = panelBrush;

                foreach (var btn in new Control[] { PreviousChapterButton, NextChapterButton, CatalogToolButton, AutoToolButton, SettingsToolButton })
                    btn.Foreground = panelFgBrush;

                var trackValueBrush = dark ? new SolidColorBrush(NovelTextStyle.PanelSelectedCellColor(value)) : panelFgBrush;
                var thumbBrush = new SolidColorBrush(dark ? Windows.UI.Color.FromArgb(255, 0xE6, 0xE2, 0xD8) : Windows.UI.Color.FromArgb(255, 0xFF, 0xFF, 0xFF));
                foreach (var slider in new[] { ProgressSlider, AutoSpeedSlider })
                {
                    slider.Resources["SliderTrackFill"] = panelCellBrush;
                    slider.Resources["SliderTrackFillPointerOver"] = panelCellBrush;
                    slider.Resources["SliderTrackFillPressed"] = panelCellBrush;
                    slider.Resources["SliderTrackValueFill"] = trackValueBrush;
                    slider.Resources["SliderTrackValueFillPointerOver"] = trackValueBrush;
                    slider.Resources["SliderTrackValueFillPressed"] = trackValueBrush;
                    slider.Resources["SliderThumbBackground"] = thumbBrush;
                    slider.Resources["SliderThumbBackgroundPointerOver"] = thumbBrush;
                    slider.Resources["SliderThumbBackgroundPressed"] = thumbBrush;
                }

                // Auto-read overlays
                AutoReadPanel.Background = panelBrush;
                AutoReadHairline.Background = hairlineBrush;
                AutoModeTrack.Background = panelCellBrush;
                bool isPaged = value.AutoReadMode == "paged";
                var selectedBgBrush = new SolidColorBrush(panelSelectedBg);
                var selectedFgBrush = new SolidColorBrush(panelSelectedFg);
                AutoModePagedButton.Background = isPaged ? selectedBgBrush : DesktopVisual.TransparentBrush;
                AutoModePagedButton.Foreground = isPaged ? selectedFgBrush : panelMutedBrush;
                AutoModeScrollButton.Background = !isPaged ? selectedBgBrush : DesktopVisual.TransparentBrush;
                AutoModeScrollButton.Foreground = !isPaged ? selectedFgBrush : panelMutedBrush;
                AutoSlowLabel.Foreground = panelMutedBrush;
                AutoFastLabel.Foreground = panelMutedBrush;
                ExitAutoButton.Background = panelCellBrush;
                ExitAutoButton.Foreground = panelFgBrush;

                suppressAutoSpeedChange = true;
                try { AutoSpeedSlider.Value = Math.Clamp(value.AutoSpeed, 1, 10); }
                finally { suppressAutoSpeedChange = false; }

                lastPresentedAppearance = value;
                lastHighContrast = highContrast;
            }
            else if (!wasReaderVisible)
            {
                UpdatePaperGeometry(value);
            }

            bool onShelf = session.Entry.OnShelf;
            if (appearanceDirty || lastShelfState != onShelf)
            {
                lastShelfState = onShelf;
                ShelfAction.Content = onShelf ? "移出书架" : "加入书架";
                AutomationProperties.SetName(ShelfAction, onShelf ? "移出书架" : "加入书架");
                if (onShelf)
                {
                    ShelfAction.Background = cachedShelfDangerBg;
                    ShelfAction.BorderBrush = cachedShelfDangerBorder;
                    ShelfAction.Foreground = cachedShelfDangerFg;
                }
                else
                {
                    ShelfAction.Background = cachedPanelBrush;
                    ShelfAction.BorderBrush = cachedPanelBorderBrush;
                    ShelfAction.Foreground = cachedPanelFgBrush;
                }
            }

            // Intro vs Reading content synthesis
            var dockRestore = !isPopoutHost ? pendingDockRestore : null;
            if (!isPopoutHost) pendingDockRestore = null;
            bool isScrollMode = value.Mode == "scroll";
            surface.IsAutoScrolling = automatic && isScrollMode;
            intro.SetEmbeddedScrollDisabled(isScrollMode);

            if (!introStageDragging && !introBoundaryAnimating)
            {
                if (isScrollMode)
                {
                    IntroHost.VerticalAlignment = VerticalAlignment.Top;
                    ReaderSurfaceHost.Visibility = Visibility.Visible;
                    ReaderSurfaceHost.IsHitTestVisible = true;
                    ReaderSurfaceHostTransform.X = 0;
                    IntroCoverShadow.Visibility = Visibility.Collapsed;
                    if (session.HasStreamIntro || session.IntroStage)
                    {
                        intro.Present(session);
                        intro.SetViewportHeight(PaperViewport.ActualHeight);
                        SyncIntroHeightToSurface();
                    }
                    else
                    {
                        IntroHost.Visibility = Visibility.Collapsed;
                        IntroHostTransform.X = 0;
                        IntroHostTransform.Y = 0;
                    }
                    surface.Present(session, value);
                    if (dockRestore?.Anchor is { } dockAnchor)
                        surface.ApplyAnchor(dockAnchor);
                    surface.ResumeImages();
                    SyncIntroScrollPosition(surface.CurrentOffset, surface.IntroSegmentHeight);
                }
                else
                {
                    IntroHost.Height = double.NaN;
                    IntroHost.VerticalAlignment = VerticalAlignment.Stretch;
                    IntroHostTransform.X = 0;
                    IntroHostTransform.Y = 0;
                    ReaderSurfaceHostTransform.X = 0;
                    IntroCoverShadow.Visibility = Visibility.Collapsed;
                    IntroHost.Visibility = session.IntroStage ? Visibility.Visible : Visibility.Collapsed;
                    ReaderSurfaceHost.Visibility = Visibility.Visible;
                    ReaderSurfaceHost.IsHitTestVisible = !session.IntroStage;
                    if (session.IntroStage)
                    {
                        intro.Present(session);
                        surface.Present(session, value);
                        surface.ResumeImages();
                    }
                    else
                    {
                        surface.Present(session, value);
                        if (dockRestore?.Anchor is { } dockAnchor)
                            surface.ApplyAnchor(dockAnchor);
                        surface.ResumeImages();
                    }
                }
            }

            UpdatePaperBackdrop();
            UpdatePaperFadeVisibility(surface.CurrentOffset, surface.IntroSegmentHeight);
            UpdateIntroChromeState(session);

            if (changed && dockRestore is null) SetControlsVisible(false);
            else
            {
                UpdateIntroBackVisibility();
                NotifyCaptionRegionsChanged();
            }
            UpdatePosition();
            if (dockRestore is { ResumeAuto: true } && !session.IntroStage)
                StartAutomaticReading(dockRestore.ShowAutoPanel);
            if (!isPopoutHost)
            {
                dockReadyTcs?.TrySetResult();
                dockReadyTcs = null;
            }
        }
        if (!isPopoutHost && !showReader)
        {
            if (!poppedOut) PauseReadingCore();
            if (module.Session is null)
            {
                dockReadyTcs?.TrySetResult();
                dockReadyTcs = null;
            }
            UpdateIntroBackVisibility();
            NotifyCaptionRegionsChanged();
            browseView ??= new CatalogBrowseView(module.Discovery);
            BrowseHost.Content = browseView;
            string key = module.Route == NovelCapability.DataRoute ? CurrentDataScrollKey : module.Route;
            if (changed || key != renderedDataKey)
            {
                var scroll = module.Route == NovelCapability.DataRoute ? browseView.DataScrollHost : browseView.HomeScrollHost;
                if (scrollPositions.TryGetValue(key, out double offset)) scroll.ChangeView(null, offset, null, true);
            }
        }
        UpdateReaderStatusVisibility();
        renderedRoute = module.Route;
        renderedDataKey = isPopoutHost ? "" : CurrentDataScrollKey;
        renderedSession = module.Session;
        if (!isPopoutHost)
        {
            if (changed) HeaderChanged?.Invoke(this, EventArgs.Empty);
            if (readerWindow is { IsClosed: false } rw)
                rw.ReaderView.Present();
        }
    }

    private void UpdatePosition()
    {
        if (module.Session is not { } session) return;
        double progress = session.IntroStage ? 0 : surface.CaptureAnchor().Ratio;
        if (!session.IntroStage)
        {
            var title = string.IsNullOrWhiteSpace(session.ContentTitle) ? session.Chapter?.Name : session.ContentTitle;
            ReaderChapterTitle.Text = string.IsNullOrWhiteSpace(title) ? session.Book.Name : title;
            ReaderProgressText.Text = Math.Clamp(progress, 0, 1).ToString("0.0%", System.Globalization.CultureInfo.InvariantCulture);
        }
        UpdateReaderStatusVisibility();
        if (ReaderControls.Visibility == Visibility.Visible)
        {
            suppressSliderSeek = true;
            try { ProgressSlider.Value = progress * 100; }
            finally { suppressSliderSeek = false; }
        }
    }

    private void ScheduleSave()
    {
        if (module.Session?.IntroStage != false) return;
        if (automatic)
        {
            if (clock.Elapsed.TotalMilliseconds - lastAutoSave < 2500) return;
            lastAutoSave = clock.Elapsed.TotalMilliseconds;
            module.RunUi(_ => SavePositionCoreAsync());
        }
        else { saveTimer.Stop(); saveTimer.Start(); }
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        PauseReadingCore();
        if (isPopoutHost)
        {
            module.RunUi(async _ =>
            {
                await SavePositionCoreAsync();
                requestDock?.Invoke(false);
            });
            return;
        }
        module.RunUi(async _ => { await SavePositionCoreAsync(); module.RequestBack(); });
    }

    private void Catalog_Click(object sender, RoutedEventArgs e)
    {
        if (activeReaderSheet is NovelCatalogDialogView) CloseReaderSheet();
        else module.RunUi(ct => CatalogAsync(ct));
    }
    private void SwitchSource_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => SwitchSourceAsync(ct));
    private void ToggleShelf_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session is { } session) module.RunUi(ct => session.ShelfAsync(ct));
    }
    private void Appearance_Click(object sender, RoutedEventArgs e)
    {
        if (activeReaderSheet is NovelReaderSettingsSheet) CloseReaderSheet();
        else module.RunUi(ct => AppearanceAsync(token: ct));
    }
    private void Popout_Click(object sender, RoutedEventArgs e)
    {
        if (!isPopoutHost) PopoutReader();
    }

    internal void PopoutReader()
    {
        if (isPopoutHost || readerWindow is { IsClosed: false } || module.Route != NovelCapability.ReaderRoute || module.Session is null) return;
        bool resumeAuto = automatic;
        bool showAutoPanel = resumeAuto && IsAutoReadPanelOpen;
        NovelAnchor? currentAnchor = module.Session is { IntroStage: false } ? surface.MaterializeScrollPosition() : null;
        _ = SavePositionCoreAsync(currentAnchor);
        CloseActiveReaderModal();
        PauseReadingCore(save: false);
        SetControlsVisible(false);
        surface.SuspendForHiddenHost();

        var popoutView = new NovelView(module, isPopoutHost: true, activateMain => DockReader(activateMain, fromWindowClosing: false));
        var window = new NovelReaderWindow(popoutView, activateMain => DockReader(activateMain, fromWindowClosing: false));
        readerWindow = window;
        module.RegisterTrustedWindow?.Invoke(window);
        window.Closing += (_, _) =>
        {
            if (!dockingReaderWindow)
                DockReader(activateMainReader: false, fromWindowClosing: true);
        };
        Present();
        if (currentAnchor is not null)
            popoutView.ApplyReadingAnchor(currentAnchor);
        window.Show();
        window.Activate();
        if (resumeAuto)
            popoutView.StartAutomaticReading(showAutoPanel);
    }

    internal void DockReader() => DockReader(activateMainReader: true, fromWindowClosing: false);

    internal async Task DockReaderAsync(CancellationToken token)
    {
        if (readerWindow is not { IsClosed: false } window) return;
        var closedTask = window.ClosedTask;
        var readyTcs = module.Session is not null
            ? new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)
            : null;
        dockReadyTcs = readyTcs;
        DockReader(activateMainReader: true, fromWindowClosing: false);
        await closedTask.WaitAsync(token);
        if (readyTcs is not null)
            await readyTcs.Task.WaitAsync(token);
    }

    internal void DockReader(bool activateMainReader, bool fromWindowClosing = false)
    {
        if (isPopoutHost)
        {
            requestDock?.Invoke(activateMainReader);
            return;
        }
        var window = readerWindow;
        if (window is null) return;
        readerWindow = null;

        var popout = window.ReaderView;
        bool resumeAuto = activateMainReader && popout.automatic;
        bool showAutoPanel = resumeAuto && popout.IsAutoReadPanelOpen;
        NovelAnchor? latestAnchor = module.Session is { IntroStage: false } ? popout.CaptureLiveAnchor() : null;

        popout.CloseActiveReaderModal();
        _ = popout.SavePositionCoreAsync(latestAnchor);
        popout.PauseReadingCore(save: false);
        window.PrepareClose();
        popout.Dispose();

        if (activateMainReader && module.Session is not null)
        {
            pendingDockRestore = new DockRestoreState(resumeAuto, showAutoPanel, latestAnchor);
            module.RequestShowReaderInMainWindow();
            (attachedWindow ?? DesktopWindow.GetWindow(this))?.Activate();
        }
        else
        {
            pendingDockRestore = null;
            if (latestAnchor is not null)
                surface.ApplyAnchor(latestAnchor);
            dockReadyTcs?.TrySetResult();
            dockReadyTcs = null;
        }

        Present();

        if (!fromWindowClosing && !window.IsClosed)
        {
            _ = window.DispatcherQueue.TryEnqueue(() =>
            {
                if (window.IsClosed) return;
                dockingReaderWindow = true;
                try { window.Close(); }
                finally { dockingReaderWindow = false; }
            });
        }
    }

    internal Task<byte[]> CaptureReaderWindowPngAsync(CancellationToken token) =>
        readerWindow is { IsClosed: false } rw
            ? rw.CaptureReaderWindowPngAsync(token)
            : throw new InvalidOperationException("NOVEL_READER_WINDOW_CLOSED");

    private void PreviousChapter_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session?.IntroStage == true) return;
        module.RunUi(ct => ChangeChapterAsync((module.Session?.Chapter?.Index ?? 0) - 1, token: ct));
    }

    private void NextChapter_Click(object sender, RoutedEventArgs e) =>
        module.RunUi(ct => ChangeChapterAsync(module.Session is { IntroStage: true } ? 0 : (module.Session?.Chapter?.Index ?? -1) + 1, token: ct));

    private void MoreButton_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session is not { Chapter: { IsVip: true, IsPay: false } } session) return;
        if (!module.Sources.Sources.Any(s => s.InstallationId == session.Book.InstallationId && s.Enabled && s.Actions.Contains("payAction"))) return;
        var flyout = new MenuFlyout
        {
            Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedRight,
            MenuFlyoutPresenterStyle = DesktopVisual.TryAppStyle("MeowFilm.ContextMenu")
        };
        var item = new MenuFlyoutItem
        {
            Text = "购买本章",
            FontWeight = Microsoft.UI.Text.FontWeights.Normal,
            Style = DesktopVisual.TryAppStyle("MeowFilm.MenuItem")
        };
        item.Click += (_, _) => module.RunUi(PurchaseAsync);
        flyout.Items.Add(item);
        flyout.ShowAt(MoreButton);
    }

    private void ToggleReaderControls()
    {
        if (InterceptAutoReadPanelTap()) return;
        SetControlsVisible(ReaderControls.Visibility != Visibility.Visible);
    }

    private async Task StartReadingFromIntroAsync(CancellationToken ct)
    {
        if (module.Session is not { } session || session.Chapters.Count == 0) return;
        if (module.Library.ReadingAppearance.Mode == "scroll" && session.HasPreloadedChapter(0) && surface.ScrollToChapterTop(0))
        {
            await SavePositionCoreAsync();
            return;
        }
        await session.ReadAsync(0, token: ct);
    }

    private void ResetIntroStagePointer()
    {
        introDragStart = null;
        introDragPointer = null;
        introStageDragging = false;
        introDragDisplacement = 0;
    }

    private void CancelIntroStageDragOnCaptureLost()
    {
        if (!introStageDragging) { ResetIntroStagePointer(); return; }
        double displacement = introDragDisplacement;
        double width = Math.Max(1, PaperViewport.ActualWidth);
        ResetIntroStagePointer();
        AnimateIntroBoundaryTransition(direction: 1, fromDisplacement: displacement, width: width, commit: false);
    }

    private void ApplyIntroBoundaryVisuals(string mode, int direction, double displacement, double width)
    {
        double clamped = direction > 0 ? Math.Clamp(displacement, -width, 0) : Math.Clamp(displacement, 0, width);
        double progress = Math.Clamp(Math.Abs(clamped) / Math.Max(1, width), 0, 1);
        IntroHostTransform.Y = 0;
        if (mode == "cover")
        {
            IntroHostTransform.X = direction > 0 ? clamped : -width + clamped;
            ReaderSurfaceHostTransform.X = 0;
            IntroCoverShadow.Visibility = Visibility.Visible;
            IntroCoverShadow.Opacity = 0.24 + progress * 0.36;
            IntroCoverShadowTransform.X = direction > 0 ? width + clamped : clamped;
        }
        else if (mode == "slide")
        {
            IntroCoverShadow.Visibility = Visibility.Collapsed;
            IntroHostTransform.X = direction > 0 ? clamped : -width + clamped;
            ReaderSurfaceHostTransform.X = direction > 0 ? width + clamped : clamped;
        }
        else
        {
            IntroCoverShadow.Visibility = Visibility.Collapsed;
            IntroHostTransform.X = 0;
            ReaderSurfaceHostTransform.X = 0;
        }
    }

    private void OnSurfaceBoundaryIntroDragging(int direction, double displacement, double width, bool active)
    {
        if (disposed || module.Session is not { } session) return;
        string mode = module.Library.ReadingAppearance.Mode;
        if (mode == "scroll") return;
        if (active)
        {
            introBoundaryAnimating = true;
            SetControlsVisible(false);
            IntroHost.VerticalAlignment = VerticalAlignment.Stretch;
            if (IntroHost.Visibility != Visibility.Visible)
            {
                intro.Present(session);
                IntroHost.Visibility = Visibility.Visible;
            }
            ReaderSurfaceHost.Visibility = Visibility.Visible;
            ApplyIntroBoundaryVisuals(mode, direction, displacement, width);
        }
    }

    private void OnSurfaceBoundaryIntroFinished(int direction, double displacement, double width, bool commit)
    {
        if (disposed) return;
        AnimateIntroBoundaryTransition(direction, displacement, width, commit);
    }

    private void OnSurfaceBoundaryTurnToIntroRequested()
    {
        if (disposed || module.Session is not { IntroStage: false } session) return;
        string mode = module.Library.ReadingAppearance.Mode;
        if (mode == "scroll") return;
        intro.Present(session);
        IntroHost.VerticalAlignment = VerticalAlignment.Stretch;
        IntroHost.Visibility = Visibility.Visible;
        ReaderSurfaceHost.Visibility = Visibility.Visible;
        double width = Math.Max(1, PaperViewport.ActualWidth);
        ApplyIntroBoundaryVisuals(mode, direction: -1, displacement: 0, width: width);
        AnimateIntroBoundaryTransition(direction: -1, fromDisplacement: 0, width: width, commit: true);
    }

    private void TransitionIntroToFirstChapterPaged()
    {
        if (disposed || introBoundaryAnimating || module.Session is not { IntroStage: true, Chapters.Count: > 0 } session) return;
        string mode = module.Library.ReadingAppearance.Mode;
        if (mode == "scroll") return;
        SetControlsVisible(false);
        IntroHost.VerticalAlignment = VerticalAlignment.Stretch;
        IntroHost.Visibility = Visibility.Visible;
        ReaderSurfaceHost.Visibility = Visibility.Visible;
        surface.PrepareIntroNextPreview(session, module.Library.ReadingAppearance);
        double width = Math.Max(1, PaperViewport.ActualWidth);
        ApplyIntroBoundaryVisuals(mode, direction: 1, displacement: 0, width: width);
        AnimateIntroBoundaryTransition(direction: 1, fromDisplacement: 0, width: width, commit: true);
    }

    private void AnimateIntroBoundaryTransition(int direction, double fromDisplacement, double width, bool commit)
    {
        if (disposed || module.Session is not { } session)
        {
            introBoundaryAnimating = false;
            return;
        }
        var value = module.Library.ReadingAppearance;
        string mode = value.Mode;
        bool animate = mode is ("cover" or "slide") && SystemAppearance.AnimationsEnabled && value.AnimateMs > 0 && width >= 1 && IsLoaded && XamlRoot is { IsHostVisible: true };

        void Finish()
        {
            if (disposed) return;
            if (IsLoaded && XamlRoot is { IsHostVisible: true })
            {
                var iv = ElementCompositionPreview.GetElementVisual(IntroHost);
                var sv = ElementCompositionPreview.GetElementVisual(ReaderSurfaceHost);
                var shv = ElementCompositionPreview.GetElementVisual(IntroCoverShadow);
                iv.StopAnimation("Offset");
                sv.StopAnimation("Offset");
                shv.StopAnimation("Offset");
                iv.Offset = Vector3.Zero;
                sv.Offset = Vector3.Zero;
                shv.Offset = Vector3.Zero;
            }
            IntroHostTransform.X = 0;
            IntroHostTransform.Y = 0;
            ReaderSurfaceHostTransform.X = 0;
            IntroCoverShadowTransform.X = 0;
            IntroCoverShadow.Visibility = Visibility.Collapsed;
            IntroCoverShadow.Opacity = 1;
            introBoundaryAnimating = false;

            if (commit)
            {
                if (direction > 0)
                {
                    if (session.HasPreloadedChapter(0))
                    {
                        session.ActivateStreamChapter(0);
                        Present();
                        module.RunUi(_ => SavePositionCoreAsync());
                    }
                    else
                    {
                        module.RunUi(ct => session.ReadAsync(0, token: ct));
                    }
                }
                else
                {
                    module.RunUi(async _ =>
                    {
                        await SavePositionCoreAsync();
                        session.ActivateStreamChapter(-1);
                        Present();
                    });
                }
            }
            else
            {
                Present();
            }
        }

        if (!animate)
        {
            Finish();
            return;
        }

        introBoundaryAnimating = true;
        var compositor = ElementCompositionPreview.GetElementVisual(PaperViewport).Compositor;
        var introVisual = ElementCompositionPreview.GetElementVisual(IntroHost);
        var surfaceVisual = ElementCompositionPreview.GetElementVisual(ReaderSurfaceHost);
        var shadowVisual = ElementCompositionPreview.GetElementVisual(IntroCoverShadow);
        var easing = compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, .61f), new Vector2(.36f, 1f));
        var duration = TimeSpan.FromMilliseconds(Math.Max(1, value.AnimateMs));

        float w = (float)width;
        float clamped = (float)(direction > 0 ? Math.Clamp(fromDisplacement, -width, 0) : Math.Clamp(fromDisplacement, 0, width));
        float fromIntroX = direction > 0 ? clamped : -w + clamped;
        float toIntroX = commit ? (direction > 0 ? -w : 0f) : (direction > 0 ? 0f : -w);
        float fromSurfaceX = mode == "slide" ? (direction > 0 ? w + clamped : clamped) : 0f;
        float toSurfaceX = mode == "slide" ? (commit ? (direction > 0 ? 0f : w) : (direction > 0 ? w : 0f)) : 0f;

        IntroHostTransform.X = 0;
        ReaderSurfaceHostTransform.X = 0;
        IntroCoverShadowTransform.X = 0;

        var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
        var ia = compositor.CreateVector3KeyFrameAnimation();
        ia.InsertKeyFrame(0, new Vector3(fromIntroX, 0, 0));
        ia.InsertKeyFrame(1, new Vector3(toIntroX, 0, 0), easing);
        ia.Duration = duration;
        introVisual.StartAnimation("Offset", ia);

        if (mode == "slide")
        {
            var sa = compositor.CreateVector3KeyFrameAnimation();
            sa.InsertKeyFrame(0, new Vector3(fromSurfaceX, 0, 0));
            sa.InsertKeyFrame(1, new Vector3(toSurfaceX, 0, 0), easing);
            sa.Duration = duration;
            surfaceVisual.StartAnimation("Offset", sa);
        }
        else if (mode == "cover")
        {
            IntroCoverShadow.Visibility = Visibility.Visible;
            IntroCoverShadow.Opacity = 0.6;
            float fromShadowX = direction > 0 ? w + clamped : clamped;
            float toShadowX = commit ? (direction > 0 ? 0f : w) : (direction > 0 ? w : 0f);
            var sha = compositor.CreateVector3KeyFrameAnimation();
            sha.InsertKeyFrame(0, new Vector3(fromShadowX, 0, 0));
            sha.InsertKeyFrame(1, new Vector3(toShadowX, 0, 0), easing);
            sha.Duration = duration;
            shadowVisual.StartAnimation("Offset", sha);
        }

        batch.Completed += (_, _) => DispatcherQueue.TryEnqueue(Finish);
        batch.End();
    }

    private void ReaderWheel(object sender, PointerRoutedEventArgs e)
    {
        if (IsReaderChromePointer(e)) return;
        int delta = e.GetCurrentPoint(ReadingContentLayer).Properties.MouseWheelDelta;
        if (delta == 0) return;
        e.Handled = true;
        if (module.Session is not { } session) return;
        if (module.Library.ReadingAppearance.Mode == "scroll")
        {
            surface.HandleWheel(delta);
            return;
        }
        if (session.IntroStage)
        {
            if (delta < 0) TransitionIntroToFirstChapterPaged();
            return;
        }
        surface.HandleWheel(delta);
    }

    private bool IsReaderChromePointer(PointerRoutedEventArgs e) => e.OriginalSource is DependencyObject source &&
        (DesktopVisual.Contains(IntroBackButton, source) ||
         DesktopVisual.Contains(ReaderControls, source) ||
         DesktopVisual.Contains(ReaderTopStatusBar, source) ||
         DesktopVisual.Contains(ReaderBottomStatusBar, source) ||
         DesktopVisual.Contains(AutoReadPanel, source) ||
         DesktopVisual.Contains(ReaderSheetLayer, source));

    private void Stage_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (module.Session is not { } session) return;
        if (ReaderSheetLayer.Visibility == Visibility.Visible || introBoundaryAnimating) return;
        if (IsReaderChromePointer(e)) return;
        var point = e.GetCurrentPoint(Stage);
        if (!point.Properties.IsLeftButtonPressed) return;
        if (module.Library.ReadingAppearance.Mode == "scroll" || !session.IntroStage)
        {
            surface.ForwardStagePointerPressed(e);
            return;
        }
        introDragStart = point.Position;
        introDragPointer = e.Pointer.PointerId;
        introStageDragging = false;
        introDragLastX = point.Position.X;
        introDragLastTime = 0;
        introDragVelocity = 0;
        introDragDisplacement = 0;
        introDragClock.Restart();
    }

    private void Stage_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (module.Session is not { } session) return;
        if (module.Library.ReadingAppearance.Mode == "scroll" || !session.IntroStage)
        {
            surface.ForwardStagePointerMoved(e);
            return;
        }
        if (introDragStart is not { } start || introDragPointer != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(Stage);
        if (!point.Properties.IsLeftButtonPressed)
        {
            CancelIntroStageDragOnCaptureLost();
            return;
        }
        double dx = point.Position.X - start.X;
        if (!introStageDragging)
        {
            // Paged intro only allows leftward drag (dx < 0) to enter chapter 1.
            if (dx >= -8) return;
            if (session.Chapters.Count == 0 || session.Loading) return;
            introStageDragging = true;
            SetControlsVisible(false);
            Stage.CapturePointer(e.Pointer);
            IntroHost.VerticalAlignment = VerticalAlignment.Stretch;
            IntroHost.Visibility = Visibility.Visible;
            ReaderSurfaceHost.Visibility = Visibility.Visible;
            surface.PrepareIntroNextPreview(session, module.Library.ReadingAppearance);
        }
        double now = introDragClock.Elapsed.TotalMilliseconds;
        introDragVelocity = (point.Position.X - introDragLastX) / Math.Max(1, now - introDragLastTime);
        introDragLastX = point.Position.X;
        introDragLastTime = now;
        double width = Math.Max(1, PaperViewport.ActualWidth);
        introDragDisplacement = Math.Clamp(dx, -width, 0);
        ApplyIntroBoundaryVisuals(module.Library.ReadingAppearance.Mode, direction: 1, displacement: introDragDisplacement, width: width);
        e.Handled = true;
    }

    private void Stage_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (ReaderSheetLayer.Visibility == Visibility.Visible) return;
        if (module.Session is not { } session) return;
        if (module.Library.ReadingAppearance.Mode == "scroll" || !session.IntroStage)
        {
            surface.ForwardStagePointerReleased(e);
            return;
        }
        if (introDragStart is not { } start || introDragPointer != e.Pointer.PointerId) return;
        var end = e.GetCurrentPoint(Stage).Position;
        bool wasDragging = introStageDragging;
        double displacement = introDragDisplacement;
        double velocity = introDragVelocity;
        ResetIntroStagePointer();
        if (wasDragging)
        {
            Stage.ReleasePointerCapture(e.Pointer);
            double width = Math.Max(1, PaperViewport.ActualWidth);
            bool commit = displacement < 0 && (Math.Abs(displacement) >= Math.Max(56, width * 0.18) || Math.Abs(velocity) >= 0.45);
            AnimateIntroBoundaryTransition(direction: 1, fromDisplacement: displacement, width: width, commit: commit);
            e.Handled = true;
            return;
        }
        if (Math.Abs(end.X - start.X) < 10 && Math.Abs(end.Y - start.Y) < 10)
        {
            if (InterceptAutoReadPanelTap()) return;
            ToggleReaderControls();
        }
    }

    private async Task PurchaseAsync(CancellationToken token)
    {
        PauseReadingCore();
        if (module.Session is not { Chapter: { IsVip: true, IsPay: false } chapter } session) return;
        var source = module.Sources.Require(session.Book);
        if (!source.Actions.Contains("payAction")) return;
        string bookIdentity = session.Book.SourceIdentity;
        var request = new DesktopDialogRequest
        {
            Title = "购买本章",
            Message = $"确认通过“{source.Name}”购买《{session.Book.Name}》的“{chapter.Name}”？",
            PrimaryButtonText = "确认购买",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary
        };
        if (await DesktopModalHost.ShowDialogAsync(ReaderModalOwner, request, token) == DesktopDialogResult.Primary &&
            ReferenceEquals(module.Session, session) && session.Book.SourceIdentity == bookIdentity &&
            chapter.ContentEquals(session.Chapter) && module.Sources.IsCurrent(source))
            await session.PurchaseAsync(token);
    }

    private void Progress_Changed(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (!suppressSliderSeek && module.Session?.IntroStage == false)
            surface.Seek(e.NewValue / 100);
    }

    private void Refresh_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseCoreAsync();
        if (module.Session is { } session)
        {
            if (session.IntroStage) await session.LoadMetadataAsync(ct);
            else await session.ReadAsync(session.Chapter!.Index, session.Entry.Anchor, ct);
        }
    });

    private void Night_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseCoreAsync();
        var value = module.Library.Appearance;
        int index = value.Theme == 6 ? 0 : 6;
        var theme = NovelAppearance.Themes[index];
        await module.Library.UpdateAppearanceAsync(current => current with
        {
            Theme = index,
            StageColor = "",
            Background = theme.Paper,
            PopupColor = "",
            Foreground = theme.Foreground
        }, ct);
    });

    private void Intro_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => IntroModalAsync(ct));

    private async Task IntroModalAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        if (module.Session is not { } session) return;
        double sheetWidth = ComputeSheetWidth(ComputePaperWidth(module.Library.ReadingAppearance));
        var card = new NovelReaderIntroView(module, isModalCard: true)
        {
            Width = sheetWidth,
            MaxHeight = 460,
            Margin = new Thickness(12, 24, 12, 16)
        };
        card.DismissRequested = () => CloseReaderSheet(card);
        card.Present(session);
        activeIntroModal = card;
        try
        {
            await ShowReaderSheetAsync(
                card,
                dismissOnOutside: true,
                onOpened: onOpened,
                token: token,
                horizontalAlignment: HorizontalAlignment.Center,
                verticalAlignment: VerticalAlignment.Center);
        }
        finally
        {
            if (ReferenceEquals(activeIntroModal, card)) activeIntroModal = null;
        }
    }

    private async Task ChangeChapterAsync(int index, bool keepAutomatic = false, CancellationToken token = default, bool fromPage = false)
    {
        if (!keepAutomatic) PauseReadingCore();
        if (token == default) token = module.PresentationToken;
        if (module.Session is not { } session || index < -1 || index >= session.Chapters.Count) return;
        await SavePositionCoreAsync();
        if (index == -1) { session.ShowIntro(); return; }
        if (fromPage && session.Chapter is { } current && index == current.Index - 1)
            await session.ReadChapterEndAsync(index, token);
        else
            await session.ReadAsync(index, token: token);
        surface.Present(session, module.Library.ReadingAppearance);
    }

    private void EnsureAutoReadModeSynced(string autoReadMode) => module.RunUi(async ct =>
    {
        // Finish a turn already on screen before applying a different layout mode.
        await automaticOperation;
        ct.ThrowIfCancellationRequested();
        await module.Library.UpdateAppearanceAsync(current =>
        {
            string nextMode = autoReadMode == "scroll"
                ? "scroll"
                : current.Mode == "scroll" ? "slide" : current.Mode;
            return current with { AutoReadMode = autoReadMode, Mode = nextMode };
        }, ct);
    });

    internal void StartAutomaticReading(bool openPanel)
    {
        if (disposed || module.Session?.IntroStage != false) return;
        CloseLocalReaderModal();
        automatic = true;
        AutoToolLabel.Text = "退出自动";
        CompositionTarget.Rendering -= Rendering;
        CompositionTarget.Rendering += Rendering;
        automaticTempPaused = false;
        autoElapsed = 0;
        autoResumeTimer.Stop();
        SetControlsVisible(false);
        SetAutoReadPanelOpen(openPanel);
        EnsureAutoReadModeSynced(module.Library.Appearance.AutoReadMode);
    }

    private void ToggleAutomatic_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session?.IntroStage != false) return;
        if (automatic)
        {
            PauseReadingCore();
            SetControlsVisible(true);
            return;
        }
        StartAutomaticReading(openPanel: false);
    }

    private void AutoModePaged_Click(object sender, RoutedEventArgs e) => EnsureAutoReadModeSynced("paged");
    private void AutoModeScroll_Click(object sender, RoutedEventArgs e) => EnsureAutoReadModeSynced("scroll");

    private void AutoSpeedSlider_Changed(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (suppressAutoSpeedChange || !IsLoaded) return;
        double speed = Math.Clamp(Math.Round(e.NewValue), 1, 10);
        if (Math.Abs(speed - module.Library.Appearance.AutoSpeed) < 0.01) return;
        module.RunUi(ct => module.Library.UpdateAppearanceDebouncedAsync(current => current with { AutoSpeed = speed }, ct));
    }

    private void ExitAuto_Click(object sender, RoutedEventArgs e)
    {
        PauseReadingCore();
        SetControlsVisible(true);
    }

    private void Rendering(object? sender, object e)
    {
        double now = clock.Elapsed.TotalSeconds, dt = Math.Clamp(now - lastFrame, 0, .1);
        lastFrame = now;
        if (!automatic || automaticTempPaused || !automaticOperation.IsCompleted) return;
        automaticOperation = AdvanceAutomaticAsync(dt);
    }

    private async Task AdvanceAutomaticAsync(double dt)
    {
        bool active = isPopoutHost
            ? !disposed && IsLoaded && DesktopVisual.IsVisible(this) &&
              attachedWindow is { IsVisible: true } pw && pw.WindowState != DesktopWindowState.Minimized
            : !IsReaderPoppedOut && DesktopVisual.IsVisible(this) && DesktopPresentation.GetIsVisible(this) &&
              DesktopPresentation.GetIsHostVisible(this) && attachedWindow?.WindowState != DesktopWindowState.Minimized &&
              module.Route == NovelCapability.ReaderRoute;
        if (!active)
        {
            PauseReadingCore();
            return;
        }
        if (module.Session?.Loading == true) return;
        try
        {
            var settings = module.Library.ReadingAppearance;
            if (settings.Mode == "scroll")
            {
                if (!surface.AdvanceScroll((12 + (settings.AutoSpeed - 1) * 123 / 9) * dt) && !await surface.TurnAsync(1))
                    PauseReadingCore();
            }
            else
            {
                autoElapsed += dt;
                if (autoElapsed >= 25 - settings.AutoSpeed * 2)
                {
                    autoElapsed = 0;
                    if (!await surface.TurnAsync(1)) PauseReadingCore();
                }
            }
        }
        catch (OperationCanceledException) { PauseReadingCore(); }
        catch (Exception) { PauseReadingCore(); module.Notify("自动阅读已暂停"); }
    }

    internal void PauseReading()
    {
        PauseReadingCore();
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            rw.ReaderView.PauseReadingCore();
    }

    private void PauseReadingCore(bool save = true)
    {
        bool wasAutomatic = automatic;
        automatic = false;
        surface.IsAutoScrolling = false;
        AutoToolLabel.Text = "自动阅读";
        CompositionTarget.Rendering -= Rendering;
        automaticTempPaused = false;
        autoElapsed = 0;
        autoResumeTimer.Stop();
        surface.MaterializeScrollPosition();
        SetAutoReadPanelOpen(false);
        if (save && wasAutomatic && !disposed)
            module.RunUi(_ => SavePositionCoreAsync());
    }

    private Task SavePositionCoreAsync(NovelAnchor? explicitAnchor = null)
    {
        saveTimer.Stop();
        bool canSave = isPopoutHost
            ? !disposed
            : renderedRoute == NovelCapability.ReaderRoute && !IsReaderPoppedOut;
        if (!canSave || (renderedSession ?? module.Session) is not { HasContent: true, IntroStage: false } session)
            return Task.CompletedTask;
        var anchor = explicitAnchor ?? surface.MaterializeScrollPosition();
        return saves.Run(async token => { await session.SaveProgressAsync(anchor, token); return true; });
    }

    internal Task SaveAndPauseAsync() => ActiveReader.SaveAndPauseCoreAsync();

    private async Task SaveAndPauseCoreAsync()
    {
        PauseReadingCore(save: false);
        string? bookId = (renderedSession ?? module.Session)?.Entry.BookId;
        await SavePositionCoreAsync();
        await module.Library.ReleaseReadingOutboxAsync(bookId);
    }

    private async Task SaveAndReleaseReadingOutboxAsync()
    {
        string? bookId = (renderedSession ?? module.Session)?.Entry.BookId;
        await SavePositionCoreAsync();
        await module.Library.ReleaseReadingOutboxAsync(bookId);
    }

    private async Task ShowReaderSheetAsync(
        FrameworkElement sheet,
        bool dismissOnOutside,
        Action? onOpened,
        CancellationToken token,
        Func<bool>? canDismiss = null,
        HorizontalAlignment horizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment verticalAlignment = VerticalAlignment.Bottom)
    {
        CloseLocalReaderModal();
        bool belowControls = IsBottomReaderDrawer(sheet);
        Canvas.SetZIndex(ReaderSheetLayer, belowControls ? 10 : 30);
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        activeReaderSheet = sheet;
        activeReaderSheetTcs = tcs;
        activeReaderSheetDismissOnOutside = dismissOnOutside;
        activeReaderSheetCanDismiss = canDismiss;
        ReaderSheetPresenter.HorizontalAlignment = horizontalAlignment;
        ReaderSheetPresenter.VerticalAlignment = verticalAlignment;
        ReaderSheetPresenter.Content = sheet;
        ReaderSheetLayer.Visibility = Visibility.Visible;
        if (belowControls) SetControlsVisible(true);
        UpdateReaderDrawerControls();
        UpdateIntroBackVisibility();
        UpdateReaderStatusVisibility();
        UpdatePaperGeometry(module.Library.ReadingAppearance);
        _ = DispatcherQueue.TryEnqueue(() =>
        {
            if (!disposed && ReferenceEquals(activeReaderSheet, sheet))
                onOpened?.Invoke();
        });
        using var reg = token.Register(() => _ = DispatcherQueue.TryEnqueue(() =>
        {
            if (!disposed) CloseReaderSheet(sheet, force: true);
        }));
        try
        {
            await tcs.Task;
        }
        finally
        {
            CloseReaderSheet(sheet, force: true);
        }
    }

    private static bool IsBottomReaderDrawer(FrameworkElement? sheet) =>
        sheet is NovelCatalogDialogView or NovelReaderSettingsSheet;

    private void UpdateReaderDrawerControls()
    {
        bool drawerOpen = IsBottomReaderDrawer(activeReaderSheet);
        ProgressRow.Visibility = RightSideTools.Visibility = drawerOpen ? Visibility.Collapsed : Visibility.Visible;
        LeftSideToolHost.Visibility = drawerOpen || module.Session is not { IntroStage: false }
            ? Visibility.Collapsed : Visibility.Visible;
        ReaderSheetPresenter.Margin = drawerOpen ? new Thickness(0, 0, 0, Math.Max(0, BottomBar.ActualHeight - 1)) : new Thickness(0);
    }

    private void BottomBar_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (IsBottomReaderDrawer(activeReaderSheet))
            ReaderSheetPresenter.Margin = new Thickness(0, 0, 0, Math.Max(0, e.NewSize.Height - 1));
    }

    private void CloseReaderSheet(FrameworkElement? expected = null, bool force = false)
    {
        if (activeReaderSheet is null) return;
        if (expected is not null && !ReferenceEquals(activeReaderSheet, expected)) return;
        if (!force && activeReaderSheetCanDismiss is not null && !activeReaderSheetCanDismiss()) return;
        var tcs = activeReaderSheetTcs;
        ReaderSheetPresenter.Content = null;
        ReaderSheetLayer.Visibility = Visibility.Collapsed;
        activeReaderSheet = null;
        activeReaderSheetTcs = null;
        activeReaderSheetCanDismiss = null;
        UpdateReaderDrawerControls();
        UpdateIntroBackVisibility();
        UpdateReaderStatusVisibility();
        tcs?.TrySetResult();
    }

    private void ReaderSheetDismiss_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        e.Handled = true;
        if (activeReaderSheetDismissOnOutside)
        {
            CloseReaderSheet();
            if (activeReaderSheet is null) SetControlsVisible(false);
        }
    }

    private void ReaderSheetLayer_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Escape || activeReaderSheet is null) return;
        if (activeReaderSheet is IDesktopEscapeInterceptor interceptor && interceptor.TryHandleEscape())
        {
            e.Handled = true;
            return;
        }
        e.Handled = true;
        CloseReaderSheet();
    }

    internal Task<int?> SelectChapterAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token) =>
        ActiveReader.SelectChapterCoreAsync(chapters, token);

    private async Task<int?> SelectChapterCoreAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token)
    {
        await SaveAndPauseCoreAsync();
        var labels = await module.FormatChaptersForDisplayAsync(chapters, token);
        NovelCatalogDialogView? sheet = null;
        sheet = NovelCatalogDialogView.CreateSheet(
            module,
            labels,
            module.Session?.Chapter?.Index ?? 0,
            token,
            () => CloseReaderSheet(sheet),
            refresh: null);
        await ShowReaderSheetAsync(
            sheet,
            dismissOnOutside: true,
            onOpened: () => sheet.OnSheetOpened(),
            token: token);
        return sheet.AcceptedIndex;
    }

    private async Task CatalogAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseCoreAsync();
        if (module.Session is not { } session) return;
        if (session.Chapters.Count == 0) await session.LoadMetadataAsync(token);
        var labels = await module.FormatChaptersForDisplayAsync(session.Chapters, token);
        NovelCatalogDialogView? sheet = null;
        sheet = NovelCatalogDialogView.CreateSheet(
            module,
            labels,
            session.Chapter?.Index ?? 0,
            token,
            () => CloseReaderSheet(sheet),
            async ct =>
            {
                await session.LoadMetadataAsync(ct);
                return await module.FormatChaptersForDisplayAsync(session.Chapters, ct);
            });
        await ShowReaderSheetAsync(
            sheet,
            dismissOnOutside: true,
            onOpened: () =>
            {
                sheet.OnSheetOpened();
                onOpened?.Invoke();
            },
            token: token);
        if (sheet.AcceptedIndex is int index)
        {
            SetControlsVisible(false);
            await ChangeChapterAsync(index, token: token);
        }
    }

    private async Task SwitchSourceAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        if (module.Session is { } session)
            await NovelSwitchSourceDialogView.ShowInSheetAsync(
                ReaderModalOwner,
                module,
                session,
                token,
                (sheet, opened, canDismiss) =>
                {
                    if (sheet is NovelSwitchSourceDialogView dialog)
                        dialog.RequestClose = () => CloseReaderSheet(dialog, force: true);
                    return ShowReaderSheetAsync(sheet, dismissOnOutside: true, onOpened: opened, token: token, canDismiss: canDismiss);
                },
                onOpened);
    }

    private async Task AppearanceAsync(string? subPanel = null, Action? onOpened = null, CancellationToken token = default)
    {
        await SaveAndPauseCoreAsync();
        var actualToken = token == default ? module.PresentationToken : token;
        NovelReaderSettingsSheet? sheet = null;
        sheet = new NovelReaderSettingsSheet(
            module,
            actualToken,
            openClickAreaEditor: () => module.RunUi(ct => ClickZonesAsync(null, ct)))
        {
            Width = ComputeSheetWidth(ComputePaperWidth(module.Library.ReadingAppearance)),
            RequestClose = () => CloseReaderSheet(sheet)
        };
        if (subPanel is not null) sheet.SelectSubPanel(subPanel);
        await ShowReaderSheetAsync(
            sheet,
            dismissOnOutside: true,
            onOpened: onOpened,
            token: actualToken,
            horizontalAlignment: HorizontalAlignment.Center,
            verticalAlignment: VerticalAlignment.Bottom);
        surface.MaterializeScrollPosition();
    }

    private async Task ClickZonesAsync(Action? onOpened = null, CancellationToken token = default)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        var actualToken = token == default ? module.PresentationToken : token;
        NovelClickAreaEditorView? editor = null;
        editor = new NovelClickAreaEditorView(module)
        {
            RequestClose = () => CloseReaderSheet(editor)
        };
        await ShowReaderSheetAsync(
            editor,
            dismissOnOutside: false,
            onOpened: onOpened,
            token: actualToken,
            horizontalAlignment: HorizontalAlignment.Stretch,
            verticalAlignment: VerticalAlignment.Stretch);
    }

    private void CloseLocalReaderModal()
    {
        CloseReaderSheet(force: true);
        var current = DesktopModalHost.Find(ReaderModalOwner)?.ActiveContent;
        if (current is NovelCatalogDialogView or NovelSwitchSourceDialogView or NovelReaderSettingsSheet or NovelClickAreaEditorView ||
            ReferenceEquals(current, activeIntroModal))
            DesktopModalHost.CloseFor(ReaderModalOwner, current);
    }

    internal void CloseActiveReaderModal()
    {
        CloseLocalReaderModal();
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            rw.ReaderView.CloseLocalReaderModal();
    }

    internal Task<object> DebugSetReaderPanelAsync(string panel, CancellationToken token) =>
        ActiveReader.SetReaderPanelCoreAsync(panel, token);

    private async Task<object> SetReaderPanelCoreAsync(string panel, CancellationToken token)
    {
        string normalized = (panel ?? "none").Trim().ToLowerInvariant() switch
        {
            "" or "close" => "none",
            "toc" => "catalog",
            "source" or "sources" => "switch_source",
            "intro" => "intro_modal",
            "font" => "settings:font",
            "background" or "bg" or "theme" => "settings:background",
            "spacing" or "layout" => "settings:spacing",
            "more" => "settings:more",
            "zones" or "click_area" => "click_zones",
            var raw => raw
        };
        CloseLocalReaderModal();
        switch (normalized)
        {
            case "none":
                if (automatic) PauseReadingCore();
                SetControlsVisible(false);
                break;
            case "controls":
                if (automatic) PauseReadingCore();
                SetControlsVisible(true);
                break;
            case "auto_read":
                if (!automatic) StartAutomaticReading(openPanel: false);
                else
                {
                    automaticTempPaused = false;
                    SetAutoReadPanelOpen(false);
                }
                break;
            case "auto_panel":
                if (!automatic) StartAutomaticReading(openPanel: true);
                else
                {
                    automaticTempPaused = false;
                    SetAutoReadPanelOpen(true);
                }
                break;
            case "auto_pause":
                if (!automatic) StartAutomaticReading(openPanel: false);
                TemporarilyPauseAutomatic();
                break;
            case "catalog":
            case "switch_source":
            case "intro_modal":
            case "settings":
            case "settings:font":
            case "settings:background":
            case "settings:spacing":
            case "settings:more":
            case "click_zones":
            {
                SetControlsVisible(false);
                var opened = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                Action callback = () => opened.TrySetResult();
                module.RunUi(async ct =>
                {
                    try
                    {
                        switch (normalized)
                        {
                            case "catalog": await CatalogAsync(ct, callback); break;
                            case "switch_source": await SwitchSourceAsync(ct, callback); break;
                            case "intro_modal": await IntroModalAsync(ct, callback); break;
                            case "click_zones": await ClickZonesAsync(callback, ct); break;
                            default: await AppearanceAsync(normalized.Contains(':') ? normalized[(normalized.IndexOf(':') + 1)..] : null, callback, ct); break;
                        }
                        opened.TrySetResult();
                    }
                    catch (Exception error)
                    {
                        if (!opened.Task.IsCompleted) { opened.TrySetException(error); return; }
                        throw;
                    }
                });
                await opened.Task.WaitAsync(token);
                break;
            }
            default:
                throw DebugApiException.InvalidArgument("Unknown novel reader panel.");
        }
        return new { panel = normalized, activePanel = LocalActiveReaderPanel, autoReading = automatic };
    }

    internal Task<object> DebugSeekReaderRatioAsync(double ratio) =>
        ActiveReader.SeekReaderRatioCoreAsync(ratio);

    private async Task<object> SeekReaderRatioCoreAsync(double ratio)
    {
        if ((!isPopoutHost && module.Route != NovelCapability.ReaderRoute) || module.Session is not { IntroStage: false })
            throw DebugApiException.InvalidState("Novel reader is not showing chapter content.");
        surface.Seek(Math.Clamp(ratio, 0, 1));
        await SavePositionCoreAsync();
        var anchor = surface.CaptureAnchor();
        return new
        {
            ratio = anchor.Ratio,
            blockIndex = anchor.BlockIndex,
            utf16Offset = anchor.Utf16Offset,
            sublineRatio = anchor.SublineRatio,
            inTitleZone = anchor.InTitleZone,
            pageStatus = surface.PageStatus
        };
    }

    private void AttachWindow()
    {
        DetachWindow();
        attachedWindow = DesktopWindow.GetWindow(this);
        if (attachedWindow is not null)
        {
            attachedWindow.Deactivated += WindowDeactivated;
            attachedWindow.WindowStateChanged += WindowStateChanged;
            attachedWindow.Closed += WindowClosed;
        }
    }

    internal Task<object> DebugReaderWheelAsync(int delta) =>
        ActiveReader.ReaderWheelCoreAsync(delta);

    private async Task<object> ReaderWheelCoreAsync(int delta)
    {
        if (module.Library.ReadingAppearance.Mode == "scroll")
        {
            surface.HandleWheelImmediate(delta);
            await SavePositionCoreAsync();
        }
        else if (module.Session?.IntroStage == true)
        {
            if (delta < 0) TransitionIntroToFirstChapterPaged();
        }
        else
        {
            surface.HandleWheel(delta);
            await SavePositionCoreAsync();
        }
        return new
        {
            delta,
            introStage = module.Session?.IntroStage,
            pageStatus = surface.PageStatus,
            ratio = surface.CaptureAnchor().Ratio
        };
    }

    internal Task<object> DebugReaderTapAsync(double xRatio, double yRatio) =>
        ActiveReader.ReaderTapCoreAsync(xRatio, yRatio);

    private Task<object> ReaderTapCoreAsync(double xRatio, double yRatio)
    {
        double w = Math.Max(1, Stage.ActualWidth);
        double h = Math.Max(1, Stage.ActualHeight);
        double rx = Math.Clamp(xRatio, 0, 1);
        double ry = Math.Clamp(yRatio, 0, 1);
        var pt = new Point(rx * w, ry * h);
        if (!InterceptAutoReadPanelTap())
        {
            if (module.Session?.IntroStage == true) ToggleReaderControls();
            else surface.HandleViewportClick(pt, new Windows.Foundation.Size(w, h));
        }
        return Task.FromResult<object>(new
        {
            xRatio = rx,
            yRatio = ry,
            activePanel = LocalActiveReaderPanel,
            pageStatus = surface.PageStatus
        });
    }

    internal Task<object> DebugReaderDragAsync(double startXRatio, double startYRatio, double endXRatio, double endYRatio, int steps) =>
        ActiveReader.ReaderDragCoreAsync(startXRatio, startYRatio, endXRatio, endYRatio, steps);

    private async Task<object> ReaderDragCoreAsync(double startXRatio, double startYRatio, double endXRatio, double endYRatio, int steps)
    {
        if (module.Session is { IntroStage: true } session && module.Library.ReadingAppearance.Mode != "scroll")
        {
            double pw = Math.Max(1, PaperViewport.ActualWidth);
            double dx = (Math.Clamp(endXRatio, 0, 1) - Math.Clamp(startXRatio, 0, 1)) * pw;
            if (dx < -8 && session.Chapters.Count > 0 && !session.Loading)
            {
                bool commit = Math.Abs(dx) >= Math.Max(56, pw * 0.18);
                IntroHost.VerticalAlignment = VerticalAlignment.Stretch;
                IntroHost.Visibility = Visibility.Visible;
                ReaderSurfaceHost.Visibility = Visibility.Visible;
                surface.PrepareIntroNextPreview(session, module.Library.ReadingAppearance);
                ApplyIntroBoundaryVisuals(module.Library.ReadingAppearance.Mode, direction: 1, displacement: Math.Clamp(dx, -pw, 0), width: pw);
                AnimateIntroBoundaryTransition(direction: 1, fromDisplacement: Math.Clamp(dx, -pw, 0), width: pw, commit: commit);
            }
            return new
            {
                pageStatus = surface.PageStatus,
                ratio = surface.CaptureAnchor().Ratio,
                activePanel = LocalActiveReaderPanel
            };
        }
        double w = Math.Max(1, surface.ActualWidth);
        double h = Math.Max(1, surface.ActualHeight);
        var startPt = new Point(Math.Clamp(startXRatio, 0, 1) * w, Math.Clamp(startYRatio, 0, 1) * h);
        var endPt = new Point(Math.Clamp(endXRatio, 0, 1) * w, Math.Clamp(endYRatio, 0, 1) * h);
        surface.DebugSimulatePointerDrag(startPt, endPt, Math.Clamp(steps, 2, 24));
        await SavePositionCoreAsync();
        return new
        {
            pageStatus = surface.PageStatus,
            ratio = surface.CaptureAnchor().Ratio,
            activePanel = LocalActiveReaderPanel
        };
    }

    private void WindowDeactivated(object? sender, EventArgs e)
    {
        if (isPopoutHost)
        {
            module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
            return;
        }
        if (IsReaderPoppedOut) return;
        PauseReadingCore();
        module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
    }

    private void WindowStateChanged(object? sender, EventArgs e)
    {
        SyncReaderClock();
        if (!isPopoutHost && IsReaderPoppedOut) return;
        if (attachedWindow?.WindowState == DesktopWindowState.Minimized)
        {
            PauseReadingCore();
            module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
        }
    }

    private void WindowClosed(object sender, WindowEventArgs e)
    {
        readerClockTimer.Stop();
        PauseReadingCore(save: false);
        if (!disposed) module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
        DetachWindow();
    }

    private void DetachWindow()
    {
        if (attachedWindow is null) return;
        attachedWindow.Deactivated -= WindowDeactivated;
        attachedWindow.WindowStateChanged -= WindowStateChanged;
        attachedWindow.Closed -= WindowClosed;
        attachedWindow = null;
    }

    private async Task DrainSavesCoreAsync() { await automaticOperation; await saves.PauseAsync(); }

    internal async Task DrainSavesAsync()
    {
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            await rw.ReaderView.DrainSavesCoreAsync();
        await DrainSavesCoreAsync();
    }

    internal async Task DrainImagesAsync()
    {
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            await rw.ReaderView.surface.DrainImagesAsync();
        await surface.DrainImagesAsync();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        if (!isPopoutHost && readerWindow is { } window)
        {
            readerWindow = null;
            window.PrepareClose();
            window.ReaderView.Dispose();
            if (!window.IsClosed)
            {
                dockingReaderWindow = true;
                try { window.Close(); }
                finally { dockingReaderWindow = false; }
            }
        }
        dockReadyTcs?.TrySetResult();
        dockReadyTcs = null;
        PauseReadingCore(save: false);
        DetachWindow();
        CompositionTarget.Rendering -= Rendering;
        saveTimer.Stop();
        autoResumeTimer.Stop();
        readerClockTimer.Stop();
        readerClockTimer.Tick -= ReaderClockTimer_Tick;
        surface.BackgroundChanged -= UpdatePaperBackdrop;
        intro.Detach();
        surface.Dispose();
        if (!isPopoutHost)
        {
            UnregisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, visibleToken);
            UnregisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, hostVisibleToken);
        }
    }
}
