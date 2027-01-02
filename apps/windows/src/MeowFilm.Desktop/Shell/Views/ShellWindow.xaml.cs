using System.ComponentModel;
using MeowFilm.Core.Debug;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using DispatcherQueuePriority = Microsoft.UI.Dispatching.DispatcherQueuePriority;

namespace MeowFilm.Desktop;

public sealed partial class ShellWindow : DesktopWindow
{
    private readonly ShellState _state = new();
    private readonly ShellModuleCoordinator _modules;
    private readonly ShellSidebarCoordinator _sidebar;
    private readonly ShellInputCoordinator _input;
    private readonly ShellSearchCoordinator _search;
    private readonly ShellCloseCoordinator _closeCoordinator;
    private readonly ShellSurfaceCoordinator _surfaces;
    private readonly RectangleGeometry _presentationClip = new();
    private readonly CloseWindowDialog _closeDialog = new();
    private readonly UserDataResetDialog _resetDialog = new();
    private readonly PointerEventHandler _searchPointerHandler;
    private readonly PointerEventHandler _rootPointerHandler;
    private ShellDebugAdapter? _debugAdapter;
    private NativeCaption? _nativeCaption;
    internal Artwork.ArtworkService? ArtworkLoader { get; }
    private bool _loaded, _isClosing, _isClosed;
    private bool _wasBackgroundOrMinimized, _handoffPromptOpen;
    private long _queueVisibilityToken;

    public ShellWindow(IReadOnlyList<IDesktopModule> modules, IReadOnlyList<IDesktopPage> pages,
        Func<Task> shutdown,
        IDesktopAppearance? appearance = null, IDesktopClosePreferences? closePreferences = null,
        IDesktopMediaControlSettings? mediaControls = null, Func<Task>? resetUserData = null,
        IDesktopDataManagement? dataManagement = null, IDesktopCachePreferences? cachePreferences = null,
        Artwork.ArtworkService? artwork = null, IDesktopSearchHistory? searchHistory = null,
        IDesktopSyncService? syncService = null)
    {
        ArgumentNullException.ThrowIfNull(modules);
        ArgumentNullException.ThrowIfNull(pages);
        ArgumentNullException.ThrowIfNull(shutdown);
        if (modules.Count == 0) throw new ArgumentException("At least one module is required.", nameof(modules));
        var ids = new HashSet<string>(StringComparer.Ordinal);
        var sessions = new List<ModuleSession>(modules.Count);
        foreach (var module in modules)
        {
            if (module is null || string.IsNullOrWhiteSpace(module.Id) || !ids.Add(module.Id))
                throw new ArgumentException("Modules must have distinct, non-empty identities.", nameof(modules));
            sessions.Add(new(module));
        }
        if (pages.Any(page => page is null || string.IsNullOrWhiteSpace(page.Id) || !ids.Add(page.Id)))
            throw new ArgumentException("Pages must have distinct, non-empty identities.", nameof(pages));
        _resetUserData = resetUserData;
        ArtworkLoader = artwork;
        MediaControls = mediaControls;
        CachePreferences = cachePreferences;
        SearchHistory = searchHistory;
        SyncService = syncService;
        InitializeComponent();
        Bindings?.Initialize();
        AttachRoot();
        _modules = new ShellModuleCoordinator(this, sessions, pages);
        _surfaces = new ShellSurfaceCoordinator(this, PlayerDetailSurface, PlayerDetailHost, PlayerDetailTransform, QueueSurface, QueueHost, QueueTransform, QueueDismissSurface);
        _sidebar = new ShellSidebarCoordinator(this);
        _input = new ShellInputCoordinator(this);
        _search = new ShellSearchCoordinator(this, SearchBox, SearchTargetPicker, SearchInput, SearchDivider,
            SearchHistorySurface, SearchHistoryScroll, PresentationSurface, searchHistory,
            () => _modules.CurrentPage, () => _modules.ActiveRequest);
        SearchHistoryList.ItemsSource = _search.HistoryRows;
        _searchPointerHandler = OnSearchBoxPointerPressed;
        _rootPointerHandler = OnRootPointerPressed;
        SearchBox.AddHandler(UIElement.PointerPressedEvent, _searchPointerHandler, true);
        Root.AddHandler(UIElement.PointerPressedEvent, _rootPointerHandler, true);
        _closeCoordinator = new ShellCloseCoordinator(this, shutdown, closePreferences);
        SessionEnding += (_, _) => PrepareForSessionEnding();
        Root.Loading += (_, _) => RegisterArtwork();
        Root.Loaded += OnLoaded;
        VisibilityChanged += (_, _) =>
        {
            if (_closeCoordinator.IsHiddenToTray)
            {
                _wasBackgroundOrMinimized = true;
                NotifySyncBackground();
            }
            ApplyPresentationVisibility();
        };
        WindowStateChanged += (_, _) => ApplyPresentationVisibility();
        Root.Unloaded += (_, _) => ApplyPresentationVisibility();
        PresentationSurface.Clip = _presentationClip;
        _queueVisibilityToken = QueueSurface.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, OnQueueVisibilityChanged);
        Root.AddHandler(UIElement.PreviewKeyDownEvent, new KeyEventHandler((_, e) => _input.OnPreviewKeyDown(e)), true);
        Root.AddHandler(UIElement.PreviewKeyUpEvent, new KeyEventHandler((_, e) => _input.OnPreviewKeyUp(e)), true);
        Root.GotFocus += (_, _) => _input.OnGotKeyboardFocus();
        PlayerSurfaceInput.AddDismissRequestedHandler(Root, OnQueueDismissClick);
        ShellWindowStartupSize.ApplyToPrimaryScreen(this, Handle);
        _nativeCaption = new(
            this, CaptionDragRegion,
            () => _surfaces.Detail.IsOpen || _modules.IsImmersiveActive,
            () => IsAnyModalOpen,
            [BackButton, ForwardButton, SearchInput, PageHeaderHost, CaptionBar],
            [WindowCaptionButtons, PlayerDetailBackButton, ModalHost, NotificationOverlay, SearchHistorySurface],
            () => _modules.ImmersiveCaptionRegions);
        _closeCoordinator.InitializeTrayIcon();
        ModalHost.Attach(this);
        ModalHost.OpenStateChanged += OnModalOpenStateChanged;
        Activated += OnWindowActivated;
        Root.ActualThemeChanged += OnRootActualThemeChanged;
        Deactivated += OnWindowDeactivated;
        NativeMessage += OnShellNativeMessage;
        SearchTargetPicker.Opened += OnSearchTargetPickerOpened;
        SearchInput.SizeChanged += OnSearchLayoutChanged;
        PresentationSurface.SizeChanged += OnSearchLayoutChanged;
        _modules.InitializeGeneralSettings(appearance, closePreferences, dataManagement, cachePreferences, syncService);
        _closeDialog.ChoiceRequested += _closeCoordinator.OnCloseChoiceRequested;
        _closeDialog.CancelRequested += _closeCoordinator.CancelCloseChoice;
        _closeDialog.ForceDismissRequested += () => _closeCoordinator.DismissCloseChoice(restoreFocus: false);
        _resetDialog.ConfirmAsync = ConfirmUserDataResetAsync;
        _resetDialog.CancelRequested += CancelUserDataReset;
        _resetDialog.ExitRequested += OnUserDataResetExit;
        NoticeOutlet.SetReceiver(Root, notice =>
            Notices.Show(notice.Identity, notice.Message, notice.Persistent, notice.Level));
        NoticeOutlet.SetClearReceiver(Root, identity => Notices.Clear(identity));
        DesktopVisual.SetOverlayCanvas(Root, TransientOverlay);
        SystemAppearance.Changed += OnSystemAppearanceChanged;
        _modules.SubscribeModules();
        _sidebar.Initialize(pages);
        _modules.InitializeHeaderPresentation();
        _modules.InitializeSettingsNavigation();
        ApplyAccessibilityPresentation();
    }

    public Task OpenSearchAsync(string query, string target) => _modules.OpenSearchAsync(query, target);
    public Task ShutdownCompletion => _closeCoordinator.ShutdownCompletion;
    public IDesktopMediaControlSettings? MediaControls { get; }
    public IDesktopSearchHistory? SearchHistory { get; }
    public IDesktopSyncService? SyncService { get; }
    internal IDesktopCachePreferences? CachePreferences { get; }
    internal event EventHandler? PresentationChanged;
    internal event EventHandler? ShutdownStarting;
    public Func<string?>? ActivePlaybackOwnerProvider { get; set; }
    public IDebugShellHost DebugHost => _debugAdapter ??= new ShellDebugAdapter(this);
    public bool ShutdownSucceeded => _closeCoordinator.ShutdownSucceeded;
    public bool CleanupCompleted => _closeCoordinator.CleanupCompleted;
    public bool IsHiddenToTray => _closeCoordinator.IsHiddenToTray;

    internal ShellState State => _state;
    internal NativeCaption? Caption => _nativeCaption;
    internal CloseWindowDialog CloseDialog => _closeDialog;
    internal UserDataResetDialog ResetDialog => _resetDialog;
    internal bool CanResetUserData => _resetUserData is not null;
    internal void RefreshCaptionImmediate() => _nativeCaption?.RefreshImmediate();
    internal ShellModuleCoordinator Modules => _modules;
    internal ShellSurfaceCoordinator Surfaces => _surfaces;
    internal ShellSidebarCoordinator Sidebar => _sidebar;
    internal ShellInputCoordinator Input => _input;
    internal ShellSearchCoordinator SearchCoordinator => _search;
    internal ShellCloseCoordinator CloseCoordinator => _closeCoordinator;
    internal bool IsLoaded => _loaded;
    internal bool IsClosing => _isClosing;
    internal bool IsClosed => _isClosed;
    internal bool IsRequestBusy => _state.IsBusy || _modules.ActiveRequest is not null;
    internal bool IsContentVisible => IsWindowContentVisible && !IsSystemModalOpen && !_surfaces.Detail.IsOpen && !_surfaces.Queue.IsOpen;
    internal DesktopModalHost? ActiveModalHost => ModalHost.IsOpen ? ModalHost : null;
    internal bool IsSystemModalOpen => ModalHost.IsOpen &&
        (ReferenceEquals(ModalHost.ActiveContent, _closeDialog) || ReferenceEquals(ModalHost.ActiveContent, _resetDialog));
    internal bool IsAnyModalOpen => ModalHost.IsOpen;
    internal void ShowSystemModal(FrameworkElement content, Action? onCloseRequested = null) =>
        ModalHost.Show(Root, content, dismissOnOutside: false, onCloseRequested: onCloseRequested, priority: DesktopModalPriority.System);

    internal void DismissSystemModal(FrameworkElement content, bool restoreFocus = true) =>
        ModalHost.Close(content, restoreFocus);

    public void RestoreFromTray() => _closeCoordinator.RestoreFromTray();
    public void PrepareForSessionEnding() => _closeCoordinator.PrepareForSessionEnding();
    public Task CloseAfterReleaseAsync() => _closeCoordinator.CloseAfterReleaseAsync();
    public CancellationToken GetPageNavigationToken(IDesktopPage page, string moduleId, string route) => _modules.GetPageNavigationToken(page, moduleId, route);
    public Task NavigateFromPageAsync(IDesktopPage page, string moduleId, string route, CancellationToken cancellationToken = default) => _modules.NavigateFromPageAsync(page, moduleId, route, cancellationToken);

    internal void CancelFromUi()
    {
        if (_isClosing) return;
        _modules.CancelPageActivation(); _modules.CancelActive();
        if (_modules.CurrentPage is not null) _modules.ResetPageNavigation();

        _search.ApplyPresentation(force: true);
        SetStatus();
        _sidebar.RestoreSelection();
    }

    internal void MarkClosingForRelease()
    {
        _isClosing = true; ApplyPresentationVisibility(); _state.IsInteractive = false;
        ShutdownStarting?.Invoke(this, EventArgs.Empty);
        RetireHeaderPresentation(); _modules.CancelActive(); _modules.CancelPageActivation();
    }

    protected override void OnStateChanged(EventArgs e)
    {
        base.OnStateChanged(e);
        _closeCoordinator.OnWindowStateChanged(WindowState);
        if (WindowState == DesktopWindowState.Minimized || _closeCoordinator.IsHiddenToTray)
        {
            _wasBackgroundOrMinimized = true;
            NotifySyncBackground();
        }
        else if (_loaded && !_isClosing && _wasBackgroundOrMinimized && IsActive)
        {
            _wasBackgroundOrMinimized = false;
            _ = HandleSyncForegroundAsync();
        }
        UpdateCaption();
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        RegisterArtwork();
        Bindings.Update();
        if (_loaded || _isClosing) return;
        _loaded = true;
        if (Root.XamlRoot is { } root) root.Changed += (_, _) => ApplyPresentationVisibility();
        ApplyPresentationVisibility();
        RunUiAction(async () =>
        {
            await _modules.ActivateAsync(_modules.CurrentSession ?? _modules.Sessions[0]);
            if (!_isClosing && !_isClosed)
                _ = HandleSyncForegroundAsync();
        });
    }

    internal bool IsMusicHandoffSurfaceEligible()
    {
        if (!IsContentVisible || _isClosing || _isClosed || IsAnyModalOpen) return false;
        if (_modules.CurrentPage is { Page: IMusicHandoffEligibleSurface pageSurface })
            return pageSurface.IsMusicHandoffEligible;
        if (_modules.CurrentPage is null &&
            _modules.CurrentSession is { IsSettingsOpen: false, Module: IMusicHandoffEligibleSurface moduleSurface })
            return moduleSurface.IsMusicHandoffEligible;
        return false;
    }

    private void NotifySyncBackground()
    {
        if (SyncService is { } sync && !_isClosing && !_isClosed)
            _ = ObserveSyncAsync(() => sync.NotifyAppForegroundAsync(false));
    }

    private async Task HandleSyncForegroundAsync()
    {
        if (SyncService is not { } sync || _isClosing || _isClosed) return;
        await ObserveSyncAsync(() => sync.NotifyAppForegroundAsync(true));
        if (_isClosing || _isClosed) return;
        await ObserveSyncAsync(() => sync.TriggerSyncAsync());
        if (_isClosing || _isClosed || _handoffPromptOpen || !IsMusicHandoffSurfaceEligible()) return;

        MusicHandoffPromptInfo? prompt = null;
        try { prompt = await sync.ProbeMusicHandoffAsync(consume: false); }
        catch { return; }

        if (prompt is null || _isClosing || _isClosed || _handoffPromptOpen || !IsMusicHandoffSurfaceEligible()) return;
        // Consume-once: mark consumed right at the moment we commit to presenting the prompt on an eligible visible page.
        if (!sync.TryConsumeMusicHandoff(prompt)) return;
        _handoffPromptOpen = true;
        try
        {
            bool accept = await SyncDialogs.ShowMusicHandoffAsync(Root, prompt);
            if (accept && !_isClosing && !_isClosed)
                await sync.AcceptMusicHandoffAsync();
        }
        catch (Exception ex)
        {
            if (!_isClosing && !_isClosed)
                NoticeOutlet.Post(Root, SyncDialogs.FormatError(ex), level: "error");
        }
        finally
        {
            _handoffPromptOpen = false;
        }
    }

    private static async Task ObserveSyncAsync(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch { }
    }

    private void OnQueueVisibilityChanged(DependencyObject sender, DependencyProperty property)
    {
        if (QueueSurface.Visibility == Visibility.Visible)
            QueueSurface.Width = Math.Min(386, Math.Max(280, PresentationSurface.ActualWidth - 24));
    }

    private void OnPresentationSizeChanged(object sender, SizeChangedEventArgs args)
    {
        _presentationClip.Rect = new Rect(0, 0, args.NewSize.Width, args.NewSize.Height);
        if (QueueSurface.Visibility == Visibility.Visible)
            QueueSurface.Width = Math.Min(386, Math.Max(280, args.NewSize.Width - 24));
    }

    private void RegisterArtwork()
    {
        if (Root.XamlRoot is { } root && ArtworkLoader is { } loader)
            Artwork.WindowArtworkRegistry.Register(root, loader);
    }

    internal void PresentationApplied() { ApplyPresentationVisibility(); PresentationChanged?.Invoke(this, EventArgs.Empty); }

    private void ApplyPresentationVisibility()
    {
        bool visible = IsWindowContentVisible;
        bool contentVisible = IsContentVisible;
        foreach (var session in _modules.Sessions.Where(session => session.Mounted))
        {
            bool selected = ReferenceEquals(session, _modules.CurrentSession) && _modules.CurrentPage is null;
            if (session.MainHost.Content is FrameworkElement main)
            {
                DesktopPresentation.SetIsHiddenToTray(main, _closeCoordinator.IsHiddenToTray);
                DesktopPresentation.SetIsHostVisible(main, visible && selected && !session.IsSettingsOpen);
                DesktopPresentation.SetIsVisible(main, contentVisible && selected && !session.IsSettingsOpen);
            }
            if (session.SettingsHost.Content is FrameworkElement settings)
                DesktopPresentation.SetIsVisible(settings, contentVisible && selected && session.IsSettingsOpen && !_modules.IsGeneralSettingsOpen);
        }
        if (_modules.GeneralSettingsHost.Content is FrameworkElement generalSettings)
        {
            DesktopPresentation.SetIsHostVisible(generalSettings, visible && _modules.IsGeneralSettingsOpen);
            DesktopPresentation.SetIsVisible(generalSettings, contentVisible && _modules.IsGeneralSettingsOpen);
        }
        foreach (var page in _modules.Pages)
            DesktopPresentation.SetIsVisible(page.Page.View, contentVisible && ReferenceEquals(page, _modules.CurrentPage));
        if (PlayerDetailHost.Content is FrameworkElement detail)
            DesktopPresentation.SetIsVisible(detail, visible && !IsSystemModalOpen && _surfaces.Detail.IsOpen);
        if (QueueHost.Content is FrameworkElement queue)
            DesktopPresentation.SetIsVisible(queue, visible && !IsSystemModalOpen && _surfaces.Queue.IsOpen);
        if (!contentVisible || IsAnyModalOpen) _search.CloseHistory();
    }

    private bool IsWindowContentVisible => _loaded && !_isClosing && Root.IsLoaded && IsVisible &&
        WindowState != DesktopWindowState.Minimized && Root.XamlRoot?.IsHostVisible == true;

    internal void SetStatus(string message = "", bool busy = false, bool error = false)
    {
        if (DebugLog.IsEnabled && (message.Length > 0 || error))
            DebugLog.Write(error ? "warn" : "debug", DebugCategories.UiNav, "shell.status",
                "status.changed", new { message, busy, error });
        _state.IsBusy = busy;
        if (error && !string.IsNullOrWhiteSpace(message))
            Notices.Show(this, message, level: "error");
        else if (!busy)
            Notices.Clear(this);
    }

    internal void RunUiAction(Func<Task> action) { if (!_isClosing) _ = RunUiActionCoreAsync(action); }

    private async Task RunUiActionCoreAsync(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { if (!_isClosing) SetStatus(); }
        catch (Exception) { if (!_isClosing) SetStatus("暂时无法完成操作", error: true); }
    }

    internal void QueueUi(Action action)
    {
        if (_isClosing || Dispatcher.IsClosing) return;
        _ = ShellTasks.ObserveAsync(Dispatcher.EnqueueAsync(() =>
        {
            if (_isClosing) return;
            try { action(); }
            catch (Exception) { SetStatus("暂时无法完成操作", error: true); }
        }, DispatcherQueuePriority.Normal));
    }

    private void OnModuleItemClick(object sender, ItemClickEventArgs e) => _sidebar.OnModuleItemClick(sender, e);
    private void OnNavigationItemClick(object sender, ItemClickEventArgs e) => _sidebar.OnNavigationItemClick(sender, e);
    private void OnNavigationContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args) => _sidebar.OnContainerContentChanging(args);
    private void OnSettingsClick(object sender, RoutedEventArgs e) => RunUiAction(_modules.OpenSettingsAsync);
    private void OnPublicPageItemClick(object sender, ItemClickEventArgs e) => _modules.OnPublicPageItemClick(sender, e);
    private void OnQueueDismissClick(object sender, RoutedEventArgs e) => RunUiAction(_surfaces.CloseQueueAsync);
    private void OnBackClick(object sender, RoutedEventArgs e) => RunUiAction(_modules.GoBackAsync);
    private void OnForwardClick(object sender, RoutedEventArgs e) => RunUiAction(_modules.GoForwardAsync);
    private void OnSearchCompositionStarted(TextBox sender, TextCompositionStartedEventArgs args) => _search.OnCompositionStarted();
    private void OnSearchCompositionEnded(TextBox sender, TextCompositionEndedEventArgs args) => _search.OnCompositionEnded();
    private void OnSearchTextChanged(object sender, TextChangedEventArgs e) => _search.OnTextChanged();
    private void OnSearchKeyDown(object sender, KeyRoutedEventArgs e) => _input.OnSearchKeyDown(e);
    private void OnSearchGotFocus(object sender, RoutedEventArgs e) => _search.OpenHistory();
    private void OnSearchLostFocus(object sender, RoutedEventArgs e) => _search.CloseHistory();
    private void OnSearchHistoryItemClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string query }) _search.SelectHistory(query);
    }
    private void OnSearchHistoryRemoveClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string query }) _ = ShellTasks.ObserveAsync(_search.RemoveHistoryAsync(query));
    }
    private void OnSearchHistoryClearClick(object sender, RoutedEventArgs e) =>
        _ = ShellTasks.ObserveAsync(_search.ClearHistoryAsync());

    private void OnSearchBoxPointerPressed(object sender, PointerRoutedEventArgs e) => _search.OpenHistory();

    private void OnRootPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (!_search.IsHistoryOpen || e.OriginalSource is not DependencyObject source) return;
        if (DesktopVisual.Contains(SearchBox, source) || DesktopVisual.Contains(SearchHistorySurface, source)) return;
        _search.CloseHistory();
    }

    private void OnModalOpenStateChanged(object? sender, EventArgs args)
    {
        _search.CloseHistory();
        _nativeCaption?.RefreshImmediate();
        ApplyPresentationVisibility();
    }

    private void OnRootActualThemeChanged(FrameworkElement sender, object args)
    {
        UpdateCaption();
        _search.RefreshAppearance();
    }

    private void OnWindowActivated(object sender, WindowActivatedEventArgs args)
    {
        UpdateCaption();
        if (args.WindowActivationState == WindowActivationState.Deactivated) return;
        if (_loaded && !_isClosing && _wasBackgroundOrMinimized && WindowState != DesktopWindowState.Minimized)
        {
            _wasBackgroundOrMinimized = false;
            _ = HandleSyncForegroundAsync();
        }
    }

    private void OnWindowDeactivated(object? sender, EventArgs args)
    {
        _search.CloseHistory();
    }

    private nint OnShellNativeMessage(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (message == 0x00A1) _search.CloseHistory();
        return 0;
    }

    private void OnSearchTargetPickerOpened(object? sender, EventArgs args) => _search.CloseHistory();

    private void OnSearchLayoutChanged(object sender, SizeChangedEventArgs args) => _search.RefreshLayout();

    private void OnSystemAppearanceChanged(object? sender, EventArgs args) => QueueUi(() => { ApplyAccessibilityPresentation(); _modules.ApplyPresentation(); _search.RefreshAppearance(); });

    protected override void OnClosing(CancelEventArgs e)
    {
        base.OnClosing(e);
        if (_closeCoordinator.AllowClose || _closeCoordinator.IsSessionEnding || e.Cancel) return;
        e.Cancel = true;
        if (_isClosing || _resetDialog.IsOpen) return;
        if (_closeCoordinator.HasPreferences) { _closeCoordinator.QueueCloseChoice(); return; }
        BeginShutdown();
    }

    internal void BeginShutdown()
    {
        if (_isClosed || (_isClosing && !(_userDataResetStarted && _closeCoordinator.IsSessionEnding)) ||
            (_resetDialog.IsOpen && !_closeCoordinator.IsSessionEnding)) return;
        if (_closeCoordinator.IsSessionEnding) DismissSystemModal(_resetDialog, restoreFocus: false);
        _closeCoordinator.DismissCloseChoice(restoreFocus: false);
        _search.CloseHistory();
        _isClosing = true; ApplyPresentationVisibility(); _state.IsInteractive = false;
        ShutdownStarting?.Invoke(this, EventArgs.Empty);
        RetireHeaderPresentation(); _modules.CancelActive(); _modules.CancelPageActivation();
        _modules.CancelAllRequests();
        if (_closeCoordinator.IsSessionEnding)
        {
            _ = _closeCoordinator.EnsureShutdownAsync();
            _ = _closeCoordinator.RequestFinalCloseAsync();
        }
        else
        {
            _ = _closeCoordinator.ShutdownAndCloseAsync();
        }
    }

    protected override void OnClosed(EventArgs e)
    {
        DesktopTheme.SetIsHighContrast(Root, false);
        DesktopVisual.SetOverlayCanvas(Root, null);
        TransientOverlay.Children.Clear();
        _isClosed = true; _isClosing = true;
        ShutdownStarting?.Invoke(this, EventArgs.Empty);
        _search.CloseHistory();
        QueueSurface.UnregisterPropertyChangedCallback(UIElement.VisibilityProperty, _queueVisibilityToken);
        _search.Dispose();
        NativeMessage -= OnShellNativeMessage;
        Activated -= OnWindowActivated;
        Deactivated -= OnWindowDeactivated;
        ModalHost.OpenStateChanged -= OnModalOpenStateChanged;
        SearchTargetPicker.Opened -= OnSearchTargetPickerOpened;
        SearchInput.SizeChanged -= OnSearchLayoutChanged;
        PresentationSurface.SizeChanged -= OnSearchLayoutChanged;
        Root.ActualThemeChanged -= OnRootActualThemeChanged;
        SearchBox.RemoveHandler(UIElement.PointerPressedEvent, _searchPointerHandler);
        Root.RemoveHandler(UIElement.PointerPressedEvent, _rootPointerHandler);
        _closeCoordinator.Dispose();
        _modules.CancelActive(); _modules.CancelPageActivation(); _modules.CancelAllRequests();
        SystemAppearance.Changed -= OnSystemAppearanceChanged;
        _modules.DisposeSubscriptions();
        _sidebar.Dispose();
        RetireHeaderPresentation(); _surfaces.Dispose();
        _nativeCaption?.Dispose(); _nativeCaption = null;
        if (!_userDataResetStarted || _closeCoordinator.IsSessionEnding) _ = _closeCoordinator.EnsureShutdownAsync();
        else _closeCoordinator.CompleteShutdownWithoutWork();
        base.OnClosed(e);
    }

    internal void ApplyAccessibilityPresentation()
    {
        bool highContrast = SystemAppearance.IsHighContrast;
        DesktopTheme.SetIsHighContrast(Root, highContrast);
        var background = (Brush)DesktopVisual.Resource(Root, highContrast ? "MeowFilm.Brush.Window" : "MeowFilm.Brush.AppBackground");
        WindowFrame.Background = ApplicationBackground.Background = background;
        SidebarMaterial.Visibility = SidebarTint.Visibility = highContrast ? Visibility.Collapsed : Visibility.Visible;
        SidebarEdge.Visibility = highContrast || SidebarBackground.Visibility == Visibility.Collapsed ? Visibility.Collapsed : Visibility.Visible;
        UpdateCaption();
    }

    internal void UpdateCaption()
    {
        bool maximized = WindowState == DesktopWindowState.Maximized;
        MaximizeCaptionButton.Content = maximized ? "\uE923" : "\uE922";
        AutomationProperties.SetName(MaximizeCaptionButton, maximized ? "向下还原" : "最大化");
        WindowCaptionButtons.RequestedTheme = _surfaces.Detail.IsOpen || _modules.IsImmersiveDark ? ElementTheme.Dark : ElementTheme.Light;
        WindowCaptionButtons.Opacity = IsActive ? 1.0 : 0.68;
        _nativeCaption?.Refresh();
    }

    private void OnMinimizeCaptionClick(object sender, RoutedEventArgs e) { if (AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter p) p.Minimize(); }
    private void OnMaximizeCaptionClick(object sender, RoutedEventArgs e)
    {
        if (AppWindow.Presenter is not Microsoft.UI.Windowing.OverlappedPresenter p) return;
        if (p.State == Microsoft.UI.Windowing.OverlappedPresenterState.Maximized) p.Restore(); else p.Maximize();
    }
    private void OnCloseCaptionClick(object sender, RoutedEventArgs e) => Close();



    internal void RetireHeaderPresentation() => PageHeaderHost.Retire();

    private readonly Func<Task>? _resetUserData;
    private bool _userDataResetStarted, _userDataResetBusy;

    internal bool IsUserDataResetStarted => _userDataResetStarted;

    internal void ConfirmUserDataReset()
    {
        if (_resetUserData is null || _isClosing || _isClosed || _closeCoordinator.IsSessionEnding ||
            _closeCoordinator.IsChoiceQueued || IsSystemModalOpen) return;
        _resetDialog.PrepareOpen();
        ShowSystemModal(_resetDialog, onCloseRequested: CancelUserDataReset);
        _resetDialog.FocusInitial();
    }

    internal void CancelUserDataReset()
    {
        if (_userDataResetStarted || !_resetDialog.IsOpen || _isClosing || _closeCoordinator.IsSessionEnding) return;
        DismissSystemModal(_resetDialog, restoreFocus: true);
    }

    private async Task ConfirmUserDataResetAsync()
    {
        if (_resetUserData is null || _userDataResetBusy || _isClosed || _closeCoordinator.IsSessionEnding || !_resetDialog.IsOpen) return;
        _userDataResetBusy = _userDataResetStarted = true;
        _isClosing = true;
        _state.IsInteractive = false;

        RetireHeaderPresentation();
        SetStatus();
        _modules.CancelActive();
        _modules.CancelPageActivation();
        _modules.CancelAllRequests();
        _resetDialog.SetBusy("正在清除…");
        try
        {
            await _resetUserData();
            ShowUserDataResetFailure("清除尚未完成，请重试");
        }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Lifecycle, "shell.reset", "user_data_reset.failed", error: error);
            ShowUserDataResetFailure(error is UserDataResetFailureException resetError ? resetError.Message : "清除未完成，请重试",
                error is UserDataResetFailureException { CanRetry: true });
        }
        finally { _userDataResetBusy = false; }
    }

    internal void OnUserDataResetExit()
    {
        if (!_userDataResetStarted || _userDataResetBusy || _isClosed || _closeCoordinator.IsSessionEnding || !_resetDialog.IsOpen) return;
        _userDataResetStarted = false;
        _isClosing = true;
        ShutdownStarting?.Invoke(this, EventArgs.Empty);
        _ = _closeCoordinator.ShutdownAndCloseAsync();
    }

    private void ShowUserDataResetFailure(string message, bool canRetry = true)
    {
        if (_isClosed || _closeCoordinator.IsSessionEnding) return;
        _isClosing = false;
        _resetDialog.ShowFailure(message, canRetry);
    }
}

public sealed class UserDataResetFailureException(string message, bool canRetry, Exception? inner = null) : Exception(message, inner)
{
    public bool CanRetry { get; } = canRetry;
}

internal sealed class ShellState : INotifyPropertyChanged
{
    private bool busy, interactive = true, back, forward;
    public event PropertyChangedEventHandler? PropertyChanged;
    public bool IsBusy { get => busy; set => Set(ref busy, value); }
    public bool IsInteractive { get => interactive; set => Set(ref interactive, value); }
    public bool CanGoBack { get => back; set => Set(ref back, value); }
    public bool CanGoForward { get => forward; set => Set(ref forward, value); }
    private void Set(ref bool field, bool value, [System.Runtime.CompilerServices.CallerMemberName] string? name = null)
    {
        if (field == value) return;
        field = value; PropertyChanged?.Invoke(this, new(name));
    }
}
