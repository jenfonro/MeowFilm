using System.ComponentModel;
using MeowFilm.Core.Debug;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Media;
using DispatcherQueuePriority = Microsoft.UI.Dispatching.DispatcherQueuePriority;

namespace MeowFilm.Desktop;

internal sealed partial class ShellModuleCoordinator
{
    internal NavigationHistory History { get; } = new();
    internal ShellPageSession[] Pages { get; }
    internal ShellPageSession? CurrentPage { get; private set; }
    private Func<Task>? retry;
    private RequestPlan? _retryPlan;
    public static readonly TimeSpan OperationTimeout = TimeSpan.FromSeconds(30);

    private readonly ShellWindow _shell;
    private readonly List<ModuleSession> _sessions;
    private readonly Dictionary<ModuleSession, Task> sessionSerials = [];
    private CancellationTokenSource? active;
    private Func<Task>? cancelActive;
    private RequestPlan? activePlan;
    private readonly List<RequestPlan> requests = [];
    private readonly List<(IDesktopNavigationSource Source, EventHandler<DesktopNavigationRequestEventArgs> Handler)> _navigationSubscriptions = [];
    private readonly List<(IDesktopSidebarSource Source, EventHandler Handler)> _sidebarSubscriptions = [];
    private ModuleSession? _current;
    private ModuleSession? _activeContentSession;
    private ModuleSession? _playerSession;
    private ModuleSession? _settingsReturn;
    private CancellationTokenSource? _pageNavigation;

    public ShellModuleCoordinator(ShellWindow shell, List<ModuleSession> sessions, IReadOnlyList<IDesktopPage> pages)
    {
        _shell = shell;
        _sessions = sessions;
        Pages = pages.Select(page => new ShellPageSession(page)).ToArray();
    }

    public IReadOnlyList<ModuleSession> Sessions => _sessions;
    public ModuleSession? CurrentSession => _current;
    public ModuleSession? PlayerSession => _playerSession;
    public ModuleSession? SettingsReturn { get => _settingsReturn; set => _settingsReturn = value; }
    public RequestPlan? ActiveRequest => activePlan;
    internal bool IsBusy => active is not null;
    internal bool IsImmersiveActive => CurrentPage is null &&
        CurrentSession is { IsSettingsOpen: false, Module: IDesktopImmersiveSource { IsImmersive: true } };
    internal bool IsImmersiveDark => IsImmersiveActive &&
        CurrentSession!.Module is IDesktopImmersiveSource { IsImmersiveDark: true };
    internal IReadOnlyList<FrameworkElement> ImmersiveCaptionRegions => IsImmersiveActive &&
        CurrentSession!.Module is IDesktopImmersiveSource source ? source.ImmersiveCaptionRegions : [];

    public void SubscribeModules()
    {
        foreach (var session in _sessions)
        {
            session.Module.PropertyChanged += OnModulePropertyChanged;
            _shell.Surfaces.Subscribe(session);
            if (session.Module is IDesktopNavigationSource source)
            {
                EventHandler<DesktopNavigationRequestEventArgs> handler = (_, args) => OnNavigationRequested(session, args);
                source.NavigationRequested += handler;
                _navigationSubscriptions.Add((source, handler));
            }
            if (session.Module is IDesktopSidebarSource sidebar)
            {
                EventHandler handler = (_, _) => _shell.QueueUi(() =>
                {
                    if (!_shell.IsClosing && ReferenceEquals(_current, session) && CurrentPage is null)
                        _shell.RunUiAction(() => EnterModuleSettingsAsync(session));
                });
                sidebar.SettingsRequested += handler;
                _sidebarSubscriptions.Add((sidebar, handler));
            }
        }
    }

    public void DisposeSubscriptions()
    {
        foreach (var session in _sessions) session.Module.PropertyChanged -= OnModulePropertyChanged;
        foreach (var (source, handler) in _navigationSubscriptions) source.NavigationRequested -= handler;
        _navigationSubscriptions.Clear();
        foreach (var (source, handler) in _sidebarSubscriptions) source.SettingsRequested -= handler;
        _sidebarSubscriptions.Clear();
    }

    public async Task ActivateAsync(ModuleSession session)
    {
        if (_shell.IsClosing) return;
        PreparePresentation(session, applyPresentation: false);
        await RunRequestAsync(new(session));
    }

    public void LeaveActiveContentSession()
    {
        var leaving = _activeContentSession;
        _activeContentSession = null;
        if (leaving is not null)
            _ = ShellTasks.ObserveAsync(leaving.Module.LeaveNavigationAsync());
    }

    public void NotifyContentEntered(ModuleSession session)
    {
        if (_activeContentSession is { } leaving && !ReferenceEquals(leaving, session))
            LeaveActiveContentSession();
        _activeContentSession = session;
    }

    public void PreparePresentation(ModuleSession session, bool enteringContent = true, bool applyPresentation = true)
    {
        LeavePublicPage();
        if (enteringContent && !session.IsSettingsOpen)
            NotifyContentEntered(session);
        if (!ReferenceEquals(_current, session))
        {
            CancelActive();
            if (!(CurrentPage is null && (session.IsSettingsOpen || IsGeneralSettingsOpen)))
                _shell.RetireHeaderPresentation();
            Volatile.Write(ref _current, session);

            _shell.SetStatus();
        }
        Mount(session);
        if (applyPresentation) ApplyPresentation();
    }

    public void Mount(ModuleSession session)
    {
        if (session.Mounted) return;
        RefreshSuppliedViews(session);
        session.Surface.Children.Add(session.MainHost);
        session.Surface.Children.Add(session.SettingsHost);
        _shell.ContentDeck.Children.Add(session.Surface);
        session.Mounted = true;
    }

    public void RefreshSuppliedViews(ModuleSession session)
    {
        var main = session.Module.View;
        var settings = session.Module.SettingsView;
        var player = session.Module.PlayerView;
        var shown = session.IsSettingsOpen && !IsGeneralSettingsOpen ? settings : main;
        if (shown is null) throw new InvalidOperationException();
        if (ReferenceEquals(main, settings) || ReferenceEquals(main, player) || ReferenceEquals(settings, player))
            throw new InvalidOperationException();
        var host = session.IsSettingsOpen && !IsGeneralSettingsOpen ? session.SettingsHost : session.MainHost;
        ValidateView(shown, host);
        if (!ReferenceEquals(host.Content, shown)) host.Content = shown;
    }

    public static void ValidateView(FrameworkElement view, ContentControl host)
    {
        if (!view.DispatcherQueue.HasThreadAccess) throw new InvalidOperationException();
        if (!ReferenceEquals(host.Content, view) && VisualTreeHelper.GetParent(view) is not null)
            throw new InvalidOperationException();
    }

    public void ApplyPlayerPresentation(ModuleSession current)
    {
        if (_shell.Surfaces.Detail.IsOpen) return;
        var playerHost = _shell.PlayerHost;
        var currentPlayer = current.Module.PlayerView;
        if (currentPlayer is not null)
        {
            if (!ReferenceEquals(playerHost.Content, currentPlayer))
            {
                playerHost.Content = null;
                ValidateView(currentPlayer, playerHost);
                playerHost.Content = currentPlayer;
            }
            Volatile.Write(ref _playerSession, current);
        }
        else if (Volatile.Read(ref _playerSession) is { } owner)
        {
            var retainedPlayer = owner.Module.PlayerView;
            if (retainedPlayer is null)
            {
                playerHost.Content = null;
                Volatile.Write(ref _playerSession, null);
            }
            else if (!ReferenceEquals(playerHost.Content, retainedPlayer))
            {
                playerHost.Content = null;
                ValidateView(retainedPlayer, playerHost);
                playerHost.Content = retainedPlayer;
            }
        }
        else if (playerHost.Content is not null)
            playerHost.Content = null;

        _shell.PlayerFrame.Visibility = playerHost.Content is not null && !IsImmersiveActive
            ? Visibility.Visible
            : Visibility.Collapsed;
        _shell.UpdateCaption();
    }

    public void UpdateNavigationRetention()
    {
        foreach (var session in _sessions)
        {
            if (session.Module is not IDesktopNavigationRetention owner) continue;
            var locations = new HashSet<string>(StringComparer.Ordinal);
            History.CollectRetainedLocations(session, locations);
            if (CurrentPage is null && ReferenceEquals(_current, session)) Retain(session.Current);
            if (ReferenceEquals(_settingsReturn, session)) Retain(session.Current);
            foreach (var request in requests)
                if ((request.IsBack || request.IsForward) && ReferenceEquals(request.Session, session)) Retain(request.Destination);
            if (_retryPlan is { } retry && (retry.IsBack || retry.IsForward) && ReferenceEquals(retry.Session, session)) Retain(retry.Destination);
            owner.RetainNavigationLocations(locations);

            void Retain(Destination? destination)
            {
                if (destination?.Location is { } location) locations.Add(location);
            }
        }
    }

    public Task NavigateFromUiAsync(ModuleSession session, string route)
    {
        if (_shell.IsClosing) return Task.CompletedTask;
        if (DebugLog.IsEnabled)
            DebugLog.Info(DebugCategories.UiNav, "shell", "navigate",
                new { moduleId = session.Module.Id, route });
        _settingsReturn = null;
        IsGeneralSettingsOpen = false;
        if (_current is { } previous) previous.IsSettingsOpen = false;
        session.IsSettingsOpen = false;
        bool alreadyPending = ReferenceEquals(_current, session) &&
            activePlan is { } pendingPlan && ReferenceEquals(pendingPlan.Session, session) &&
            pendingPlan.Destination is { IsSearch: false } pending && string.Equals(pending.Value, route, StringComparison.Ordinal);
        PreparePresentation(session, applyPresentation: alreadyPending);
        if (alreadyPending) return Task.CompletedTask;
        return RunRequestAsync(new(session, new(route)));
    }

    public async Task RunRequestAsync(RequestPlan plan, CancellationToken cancellationToken = default, bool reportOutcome = false)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_shell.IsClosing || CurrentPage is not null || !ReferenceEquals(_current, plan.Session))
        {
            if (reportOutcome) throw new OperationCanceledException("SHELL_NAVIGATION_STALE");
            return;
        }
        CancelActive();
        if (!(CurrentPage is null && (plan.Session.IsSettingsOpen || IsGeneralSettingsOpen)))
            _shell.RetireHeaderPresentation();
        if (plan.Destination is { } target) _shell.SearchCoordinator.PrepareDestination(plan.Session, target);
        await ExecuteRequestAsync(plan, token => ExecuteModuleRequestAsync(plan, token), destination =>
        {
            if (destination is not null)
            {
                History.Commit(plan, destination);
                _shell.SearchCoordinator.CommitSearchDestination(plan.Session, destination);
            }
            RefreshSuppliedViews(plan.Session);
        }, () => RunRequestAsync(plan), cancellationToken, reportOutcome);
    }

    private async Task ExecuteRequestAsync(RequestPlan plan, Func<CancellationToken, Task<Destination?>> operation,
        Action<Destination?> commit, Func<Task> retryOperation, CancellationToken caller = default, bool reportOutcome = false)
    {
        CancelActive();
        var source = CancellationTokenSource.CreateLinkedTokenSource(caller);
        active = source; activePlan = plan; retry = null;
        var token = source.Token;
        Task? cancellation = null;
        Task CancelAsync() => cancellation ??= source.CancelAsync();
        cancelActive = CancelAsync;
        var previous = sessionSerials.TryGetValue(plan.Session, out var prev) ? prev : Task.CompletedTask;
        var settled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        sessionSerials[plan.Session] = settled.Task;
        requests.Add(plan);
        var work = RunAsync();
        _shell.SetStatus(busy: true);
        ApplyPresentation();
        try
        {
            var result = await work.WaitAsync(OperationTimeout, token);
            token.ThrowIfCancellationRequested();
            if (!Current()) return;
            commit(result);
            _shell.SetStatus();
        }
        catch (OperationCanceledException) { if (Current()) _shell.SetStatus(); if (reportOutcome) throw; }
        catch (Exception error)
        {
            if (Current())
            {
                retry = retryOperation; _retryPlan = plan;
                _shell.SetStatus(error is TimeoutException ? "操作超时" : plan.Session.Module.OperationErrorText(error), error: true);
            }
            if (reportOutcome) throw;
        }
        finally
        {
            if (Current()) { active = null; activePlan = null; cancelActive = null; ApplyPresentation(); }
            _ = ShellTasks.ObserveAsync(CancelAndDisposeAsync());
        }
        bool Current() => !_shell.IsClosing && ReferenceEquals(active, source);
        async Task<Destination?> RunAsync()
        {
            await previous.WaitAsync(OperationTimeout, token); token.ThrowIfCancellationRequested(); return await operation(token);
        }
        async Task CancelAndDisposeAsync()
        {
            var cancelled = CancelAsync();
            await ShellTasks.ObserveAsync(work);
            try { await cancelled; }
            finally
            {
                source.Dispose(); requests.Remove(plan); settled.TrySetResult();
                if (!_shell.IsClosing) UpdateNavigationRetention();
            }
        }
    }

    public void CancelActive()
    {
        if (cancelActive is { } cancel) _ = ShellTasks.ObserveAsync(cancel());
        cancelActive = null;
        active = null; activePlan = null; retry = null;
        _shell.State.IsBusy = false;
    }
    public void CancelAllRequests() { CancelActive(); CancelPageNavigation(); }

    public async Task GoForwardAsync()
    {
        if (!_shell.State.CanGoForward) return;
        var next = History.PeekForward();
        await RestoreHistoryAsync(new(next.Session, next.Destination, IsForward: true));
    }

    public async Task GoBackAsync()
    {
        if (_shell.Surfaces.Queue.IsOpen) { await _shell.Surfaces.CloseQueueAsync(); return; }
        if (_shell.Surfaces.Detail.IsOpen) { await _shell.Surfaces.ClosePlayerDetailAsync(); return; }
        if (_current is not { } current) return;
        if (CurrentPage is { } currentPage)
        {
            if (await currentPage.Page.TryGoBackAsync()) { ApplyPresentation(); return; }
            if (!History.CanGoBack ||
                !string.Equals(History.LastPageId, currentPage.Page.Id, StringComparison.Ordinal))
            {
                LeavePublicPage(); NotifyContentEntered(current); _shell.SetStatus(); ApplyPresentation(); return;
            }
            var previous = History.PeekBack();
            await RestoreHistoryAsync(new(previous.Session, previous.Destination, IsBack: true));
            return;
        }
        if (current.IsSettingsOpen)
        {
            CancelActive(); _shell.RetireHeaderPresentation();
            current.IsSettingsOpen = false; IsGeneralSettingsOpen = false;
            var restore = _settingsReturn ?? current;
            _settingsReturn = null;
            var lastPageId = History.LastPageId;
            PreparePresentation(restore, enteringContent: lastPageId is null, applyPresentation: false);
            _shell.SetStatus();
            if (lastPageId is { } pageId)
            {
                await ActivatePageAsync(Pages.Single(page => page.Page.Id == pageId), recordNavigation: false);
                return;
            }
            ApplyPresentation();
            _shell.QueueUi(() =>
            {
                if (!ReferenceEquals(_current, restore) || restore.IsSettingsOpen) return;
                if (restore.ContentFocus is Control { Visibility: Visibility.Visible, IsEnabled: true, IsTabStop: true } focus)
                    focus.Focus(FocusState.Programmatic);
                else DesktopVisual.FocusFirst(restore.MainHost);
            });
            if (!restore.Initialized) await RunRequestAsync(new(restore));
            return;
        }
        if (History.CanGoBack)
        {
            var previous = History.PeekBack();
            await RestoreHistoryAsync(new(previous.Session, previous.Destination, IsBack: true));
        }
    }

    private async Task RestoreHistoryAsync(RequestPlan plan)
    {
        if (plan.Destination?.PageId is { } pageId)
        {
            PreparePresentation(plan.Session, enteringContent: false, applyPresentation: false);
            await ActivatePageAsync(Pages.Single(item => item.Page.Id == pageId), navigation: plan);
            return;
        }
        plan.Session.IsSettingsOpen = false;
        PreparePresentation(plan.Session, applyPresentation: false);
        await RunRequestAsync(plan);
    }

    public void ResetPageNavigation() => _pageNavigation = new CancellationTokenSource();

    public void CancelPageNavigation()
    {
        var previous = _pageNavigation;
        _pageNavigation = null; // Retire admission before arbitrary cancellation callbacks.
        if (previous is not null)
            _ = RetireAsync(previous);

        static async Task RetireAsync(CancellationTokenSource source)
        {
            try { await ShellTasks.ObserveAsync(source.CancelAsync()); }
            finally { source.Dispose(); }
        }
    }

    public CancellationToken GetPageNavigationToken(IDesktopPage page, string moduleId, string route)
    {
        _shell.Dispatcher.VerifyAccess();
        ValidatePageNavigation(page, moduleId, route);
        return (_pageNavigation ?? throw new InvalidOperationException("SHELL_NAVIGATION_STALE")).Token;
    }

    public async Task NavigateFromPageAsync(IDesktopPage page, string moduleId, string route,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var activeNavigation = _pageNavigation;
        if (_shell.Dispatcher.HasThreadAccess) await NavigateAsync();
        else await _shell.Dispatcher.EnqueueAsync(NavigateAsync, DispatcherQueuePriority.Normal, cancellationToken);

        async Task NavigateAsync()
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!ReferenceEquals(activeNavigation, _pageNavigation))
                throw new OperationCanceledException("SHELL_NAVIGATION_STALE");
            var session = ValidatePageNavigation(page, moduleId, route);
            session.IsSettingsOpen = false;
            PreparePresentation(session, applyPresentation: false);
            await RunRequestAsync(new(session, new(route)), cancellationToken, reportOutcome: true);
        }
    }

    private ModuleSession ValidatePageNavigation(IDesktopPage page, string moduleId, string route)
    {
        if (_shell.IsClosing || _shell.IsClosed) throw new InvalidOperationException("SHELL_NAVIGATION_CLOSED");
        if (page is null || !ReferenceEquals(CurrentPage?.Page, page) || _pageNavigation is null)
            throw new InvalidOperationException("SHELL_NAVIGATION_STALE");
        var session = _sessions.SingleOrDefault(item => string.Equals(item.Module.Id, moduleId, StringComparison.Ordinal))
            ?? throw new InvalidOperationException("SHELL_MODULE_UNAVAILABLE");
        if (string.IsNullOrWhiteSpace(route) ||
            !session.Module.Navigation.Any(item => string.Equals(item.Route, route, StringComparison.Ordinal)))
            throw new InvalidOperationException("SHELL_ROUTE_UNAVAILABLE");
        return session;
    }

    private void OnNavigationRequested(ModuleSession session, DesktopNavigationRequestEventArgs args)
    {
        if (args is null || string.IsNullOrWhiteSpace(args.Route)) return;
        var currentSession = _current;
        var currentPage = CurrentPage;
        var route = args.Route;
        var fromPlayer = args.FromPlayer;
        var activateModule = args.ActivateModule;
        void Execute()
        {
            if (!activateModule && (!ReferenceEquals(_current, currentSession) || !ReferenceEquals(CurrentPage, currentPage)))
                return;
            if (!MayNavigate(session, fromPlayer, activateModule)) return;
            if (args.IsBack && ReferenceEquals(_current, session) && CurrentPage is null && !_shell.IsClosing)
            {
                _shell.RunUiAction(History.CanGoBack ? GoBackAsync : () => NavigateFromUiAsync(session, route));
                return;
            }
            if ((fromPlayer || activateModule) && !session.Module.Navigation.Any(item => item.Route == route)) return;
            if (ReferenceEquals(_current, session) &&
                activePlan is { } inFlight && ReferenceEquals(inFlight.Session, session) &&
                inFlight.Destination is { IsSearch: false } destination &&
                string.Equals(destination.Value, route, StringComparison.Ordinal))
                return;
            _shell.RunUiAction(() => NavigateFromUiAsync(session, route));
        }
        if (activateModule && _shell.Dispatcher.HasThreadAccess) Execute();
        else _shell.QueueUi(Execute);
    }

    private bool MayNavigate(ModuleSession session, bool fromPlayer, bool activateModule = false)
    {
        if (activateModule) return !_shell.IsClosing;
        var current = _current;
        return fromPlayer
            ? current is { IsSettingsOpen: false } && ReferenceEquals(_playerSession, session)
            : CurrentPage is { Page: IDesktopSearchPage search }
                ? ReferenceEquals(search.ContentOwner, session.Module)
                : CurrentPage is null && ReferenceEquals(current, session);
    }

    private void OnModulePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (sender is not IDesktopModule module || _shell.IsClosing || _shell.Dispatcher.IsClosing) return;
        var all = string.IsNullOrEmpty(e.PropertyName);
        bool navigation = all || e.PropertyName == nameof(IDesktopModule.Navigation);
        bool player = all || e.PropertyName == nameof(IDesktopModule.PlayerView);
        bool presentation = all || e.PropertyName is nameof(IDesktopModule.View) or nameof(IDesktopModule.SettingsView) or nameof(IDesktopModule.Title) ||
            module is IDesktopSidebarSource && e.PropertyName == nameof(IDesktopSidebarSource.SidebarView) ||
            module is IDesktopImmersiveSource && e.PropertyName is nameof(IDesktopImmersiveSource.IsImmersive) or nameof(IDesktopImmersiveSource.IsImmersiveDark);
        bool captionRegions = module is IDesktopImmersiveSource && e.PropertyName == nameof(IDesktopImmersiveSource.ImmersiveCaptionRegions);
        if (!navigation && !player && !presentation && !captionRegions) return;
        _shell.QueueUi(() =>
        {
            var session = _sessions.First(item => ReferenceEquals(item.Module, module));
            if (navigation) _shell.Sidebar.BindNavigation(session);
            if (presentation && ReferenceEquals(session, _current)) ApplyPresentation();
            else if (player && (ReferenceEquals(session, _current) || ReferenceEquals(session, _playerSession)) && _current is { } current)
            { ApplyPlayerPresentation(current); _shell.Surfaces.ApplyPresentation(true); }
            if (captionRegions && ReferenceEquals(session, _current)) _shell.RefreshCaptionImmediate();
        });
    }

    private static async Task<Destination?> ExecuteModuleRequestAsync(RequestPlan plan, CancellationToken token)
    {
        var session = plan.Session;
        token.ThrowIfCancellationRequested();
        if (!session.Initialized)
        {
            await session.Module.InitializeAsync(token);
            session.Initialized = true;
        }
        token.ThrowIfCancellationRequested();
        var destination = plan.Destination;
        if (destination is null && session.Current is null && !session.IsSettingsOpen && session.Module.Navigation.Count > 0)
            destination = new(session.Module.Navigation[0].Route);
        if (destination is null) return null;
        if (plan.IsBack || plan.IsForward)
        {
            if (string.IsNullOrEmpty(destination.Location)) throw new InvalidOperationException("SHELL_NAVIGATION_LOCATION_MISSING");
            await session.Module.RestoreNavigationAsync(destination.Location, token);
        }
        else if (destination.IsSearch) await session.Module.SearchAsync(destination.Value, token);
        else await session.Module.NavigateAsync(destination.Value, token);
        token.ThrowIfCancellationRequested();
        if (!plan.IsBack && !plan.IsForward)
        {
            var location = session.Module.CaptureNavigationLocation();
            token.ThrowIfCancellationRequested();
            if (string.IsNullOrEmpty(location)) throw new InvalidOperationException("SHELL_NAVIGATION_LOCATION_MISSING");
            destination = destination with { Location = location };
        }
        return destination;
    }

    internal void OnPublicPageItemClick(object? sender, ItemClickEventArgs args)
    {
        if (_shell.IsClosing || !ReferenceEquals(sender, _shell.PublicNavigationList)) return;
        if (args.ClickedItem is IDesktopPage page)
            _shell.RunUiAction(() => ActivatePageAsync(Pages.Single(item => ReferenceEquals(item.Page, page))));
    }
    internal Task OpenSearchAsync(string query, string target)
    {
        var session = Pages.Single(item => item.Page is IDesktopSearchPage);
        session.SearchDraft = query;
        _shell.SearchTargetPicker.SelectedValue = target;
        if (!string.IsNullOrWhiteSpace(query))
        {
            _shell.SearchCoordinator.RecordHistory(query.Trim());
            _shell.SearchCoordinator.CloseHistory();
        }
        return ActivatePageAsync(session, token => ((IDesktopSearchPage)session.Page).SubmitAsync(query, target, token));
    }
    internal async Task ActivatePageAsync(ShellPageSession session, Func<CancellationToken, Task>? operation = null,
        RequestPlan? navigation = null, bool recordNavigation = true)
    {
        if (_shell.IsClosing) return;
        CancelPageActivation(); _shell.RetireHeaderPresentation();
        var previous = CurrentPage;
        if (previous is null) LeaveActiveContentSession();
        else if (!ReferenceEquals(previous, session)) DeactivatePage(previous);
        ResetPageNavigation();
        CurrentPage = session;
        var owner = navigation?.Session ?? CurrentSession ?? Sessions[0];
        var destination = navigation?.Destination ?? new Destination(session.Page.Id, Location: session.Page.Id, PageId: session.Page.Id);
        if (session.Page is IDesktopSearchPage search) _shell.SearchCoordinator.SetBoxText(session.SearchDraft ?? search.Query);
        if (!_shell.ContentDeck.Children.Contains(session.Host))
        {
            ValidateView(session.Page.View, session.Host); session.Host.Content = session.Page.View;
            _shell.ContentDeck.Children.Add(session.Host);
        }
        var plan = navigation ?? new(owner, destination);
        await ExecuteRequestAsync(plan, async token =>
        {
            if (session.Page is IDesktopSearchPage searchPage)
            {
                var module = Sessions.Single(item => ReferenceEquals(item.Module, searchPage.ContentOwner));
                if (!module.Initialized) { await module.Module.InitializeAsync(token); module.Initialized = true; }
            }
            if (operation is not null) await operation(token); else await session.Page.ActivateAsync(token);
            return destination;
        }, value =>
        {
            if (recordNavigation) History.Commit(navigation ?? new(owner, destination), value!);
        }, () => ActivatePageAsync(session, operation, navigation, recordNavigation));
        if (DesktopVisual.ContainsFocus(_shell.SearchBox))
        {
            DesktopVisual.FocusFirst(session.Host);
            if (DesktopVisual.ContainsFocus(_shell.SearchBox))
                _shell.DispatcherQueue.TryEnqueue(() =>
                {
                    if (DesktopVisual.ContainsFocus(_shell.SearchBox)) DesktopVisual.FocusFirst(session.Host);
                });
        }
    }
    internal void CancelPageActivation() { CancelPageNavigation(); CancelActive(); retry = null; }
    internal void LeavePublicPage()
    {
        if (CurrentPage is not { } page) return;
        if (page.Page is IDesktopSearchPage) page.SearchDraft = _shell.SearchBox.Text;
        _shell.RetireHeaderPresentation(); CancelPageActivation(); CurrentPage = null;
        DeactivatePage(page); _shell.Sidebar.ClearPublicPageSelection();
    }
    private static void DeactivatePage(ShellPageSession session) { session.Page.Deactivate(); session.Host.Visibility = Visibility.Collapsed; }

    internal readonly ContentControl GeneralSettingsHost = new()
    {
        Visibility = Visibility.Collapsed, HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch
    };
    internal bool IsGeneralSettingsOpen;
    internal readonly StackPanel SettingsTabs = new()
    {
        Orientation = Orientation.Horizontal,
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new(0)
    };
    internal readonly SettingsTabHost SettingsTabsHost = new() { Margin = new(0, 6, 0, 0) };
    private bool updatingSettingsTabs;

    internal void InitializeGeneralSettings(IDesktopAppearance? appearance, IDesktopClosePreferences? closePreferences,
        IDesktopDataManagement? dataManagement = null, IDesktopCachePreferences? cachePreferences = null,
        IDesktopSyncService? syncService = null)
    {
        if (appearance is null) return;
        GeneralSettingsHost.Content = new GeneralSettingsView(appearance,
            Sessions.Select(session => session.Module).OfType<IDesktopGeneralSettingsSource>(),
            closePreferences, mediaControls: _shell.MediaControls,
            resetUserData: !_shell.CanResetUserData ? null : _shell.ConfirmUserDataReset,
            dataManagement: dataManagement,
            cachePreferences: cachePreferences,
            syncService: syncService);
        _shell.ContentDeck.Children.Add(GeneralSettingsHost);
        string? appliedColor = null;
        void Apply(bool refreshAccessibility)
        {
            if (appliedColor == appearance.ThemeColor) return;
            _shell.Resources["MeowFilm.Brush.AppBackground"] = AppearanceColors.Background(appearance.ThemeColor);
            if (refreshAccessibility) _shell.ApplyAccessibilityPresentation();
            AppearanceColors.ApplyFloatingPalette(appearance.ThemeColor);
            appliedColor = appearance.ThemeColor;
        }
        System.ComponentModel.PropertyChangedEventHandler handler = (_, e) =>
        {
            if (e.PropertyName == nameof(IDesktopAppearance.ThemeColor)) Apply(refreshAccessibility: true);
        };
        Apply(refreshAccessibility: false);
        appearance.PropertyChanged += handler;
        _shell.Closed += (_, _) => appearance.PropertyChanged -= handler;
    }

    internal void InitializeSettingsNavigation()
    {
        AutomationProperties.SetName(SettingsTabs, "设置类别");
        if (GeneralSettingsHost.Content is not null)
        {
            var general = new RadioButton
            {
                Content = "通用", GroupName = "SettingsArea",
                Style = DesktopVisual.TryAppStyle("MeowFilm.SettingsTab")
            };
            AutomationProperties.SetName(general, "通用设置");
            general.Checked += (_, _) =>
            {
                if (updatingSettingsTabs || _shell.IsClosing || CurrentSession is not { IsSettingsOpen: true }) return;
                CancelActive();
                IsGeneralSettingsOpen = true;
                ApplyPresentation();
                DesktopVisual.FocusFirst(GeneralSettingsHost);
            };
            SettingsTabs.Children.Add(general);
        }
        foreach (var session in Sessions)
        {
            var tab = new RadioButton
            {
                Content = session.Module.Title,
                Tag = session,
                GroupName = "SettingsArea",
                Style = DesktopVisual.TryAppStyle("MeowFilm.SettingsTab")
            };
            AutomationProperties.SetName(tab, session.Module.Title + "设置");
            tab.Checked += (_, _) =>
            {
                if (!updatingSettingsTabs)
                    _shell.RunUiAction(() => SwitchSettingsAsync(session));
            };
            SettingsTabs.Children.Add(tab);
        }
        if (SettingsTabs.Children.LastOrDefault() is FrameworkElement last)
            last.Margin = new(0, 0, 24, 0);
        SettingsTabsHost.Children.Add(SettingsTabs);
        SettingsTabsHost.TabsHost = SettingsTabs;
        SettingsTabsHost.RefreshTabs();
    }

    internal async Task OpenSettingsAsync()
    {
        if (CurrentSession is not { } current) return;
        if (_shell.Surfaces.Detail.IsOpen) await _shell.Surfaces.ClosePlayerDetailAsync();
        if (current.IsSettingsOpen && CurrentPage is null) { ApplyPresentation(); return; }
        var leftPublicPage = CurrentPage is not null;
        LeavePublicPage();
        CancelActive();
        if (!leftPublicPage) _shell.RetireHeaderPresentation();
        if (DesktopVisual.ContainsFocus(current.MainHost)) current.ContentFocus = DesktopVisual.Focused(_shell.Root);
        SettingsReturn = current;
        current.IsSettingsOpen = true;
        IsGeneralSettingsOpen = GeneralSettingsHost.Content is not null;

        _shell.SetStatus();
        ApplyPresentation();
        _shell.QueueUi(() =>
        {
            if (ReferenceEquals(CurrentSession, current) && current.IsSettingsOpen)
                DesktopVisual.FocusFirst(IsGeneralSettingsOpen ? GeneralSettingsHost : current.SettingsHost);
        });
        if (!IsGeneralSettingsOpen && !current.Initialized) await RunRequestAsync(new(current));
    }

    internal void EnterGeneralSettings()
    {
        var current = CurrentSession ?? Sessions[0];
        if (!current.IsSettingsOpen || CurrentPage is not null)
        {
            LeavePublicPage(); CancelActive(); _shell.RetireHeaderPresentation();
            SettingsReturn = current;
            current.IsSettingsOpen = true;
        }
        IsGeneralSettingsOpen = GeneralSettingsHost.Content is not null;
        _shell.SetStatus(); ApplyPresentation();
    }

    internal async Task EnterModuleSettingsAsync(ModuleSession targetSession)
    {
        var current = CurrentSession ?? Sessions[0];
        if (!current.IsSettingsOpen || CurrentPage is not null)
        {
            LeavePublicPage(); CancelActive(); _shell.RetireHeaderPresentation();
            SettingsReturn = current;
        }
        IsGeneralSettingsOpen = false;
        if (!ReferenceEquals(current, targetSession))
            current.IsSettingsOpen = false;
        if (!ReferenceEquals(CurrentSession, targetSession))
        {
            if (CurrentSession is { } prev) prev.IsSettingsOpen = false;
            targetSession.IsSettingsOpen = true;
            PreparePresentation(targetSession, applyPresentation: false);
        }
        else targetSession.IsSettingsOpen = true;
        _shell.SetStatus(); ApplyPresentation();
        if (!targetSession.Initialized) await RunRequestAsync(new(targetSession));
    }

    internal async Task PrepareModuleTargetAsync(ModuleSession session)
    {
        IsGeneralSettingsOpen = false;
        if (CurrentSession is { } prev) prev.IsSettingsOpen = false;
        session.IsSettingsOpen = false;
        PreparePresentation(session, applyPresentation: session.Initialized);
        if (!session.Initialized) await RunRequestAsync(new(session));
    }

    internal void CommitDebugDestination(ModuleSession session)
    {
        var location = session.Module.CaptureNavigationLocation();
        if (string.IsNullOrEmpty(location)) return;
        var destination = new Destination(location, Location: location);
        History.Commit(new(session, destination), destination);
        ApplyPresentation();
    }

    internal void SelectSettingsTab(ModuleSession current)
    {
        updatingSettingsTabs = true;
        try
        {
            foreach (var tab in SettingsTabs.Children.OfType<RadioButton>())
                tab.IsChecked = IsGeneralSettingsOpen ? tab.Tag is null : ReferenceEquals(tab.Tag, current);
        }
        finally { updatingSettingsTabs = false; }
    }

    private async Task SwitchSettingsAsync(ModuleSession target)
    {
        if (_shell.IsClosing || CurrentSession is not { IsSettingsOpen: true } current ||
            (ReferenceEquals(current, target) && !IsGeneralSettingsOpen)) return;
        CancelActive();
        IsGeneralSettingsOpen = false;
        current.IsSettingsOpen = false;
        target.IsSettingsOpen = true;
        // Keep SettingsReturn: Back returns to the original content, not to
        // whichever module's settings happened to be selected last.
        PreparePresentation(target, applyPresentation: false);
        _shell.SetStatus();
        ApplyPresentation();
        if (!target.Initialized) await RunRequestAsync(new(target));
        if (ReferenceEquals(CurrentSession, target) && target.IsSettingsOpen)
            DesktopVisual.FocusFirst(target.SettingsHost);
    }

    internal void ApplyPresentation()
    {
        if (CurrentSession is not { } current) return;
        CloseLeavingPresentationModals(current);
        if (current.Mounted && CurrentPage is null) RefreshSuppliedViews(current);
        foreach (var session in Sessions.Where(session => session.Mounted))
        {
            var selected = ReferenceEquals(session, current);
            session.Surface.Visibility = selected && CurrentPage is null ? Visibility.Visible : Visibility.Collapsed;
            session.MainHost.Visibility = session.IsSettingsOpen ? Visibility.Collapsed : Visibility.Visible;
            session.SettingsHost.Visibility = session.IsSettingsOpen && !IsGeneralSettingsOpen ? Visibility.Visible : Visibility.Collapsed;
        }
        GeneralSettingsHost.Visibility = CurrentPage is null && current.IsSettingsOpen && IsGeneralSettingsOpen
            ? Visibility.Visible : Visibility.Collapsed;
        ApplyPlayerPresentation(current);
        _shell.Sidebar.ApplyOwner(current);
        _shell.Sidebar.ApplySidebarContribution(current);
        ApplyHeaderPresentation(current);
        _shell.Surfaces.ApplyPresentation(applyPresentation: false);
        bool immersive = IsImmersiveActive;
        _shell.RootLayout.ColumnDefinitions[0].Width = new(immersive ? 0 : 216);
        _shell.HeaderChrome.Visibility = immersive ? Visibility.Collapsed : Visibility.Visible;
        _shell.PageHeaderHost.Visibility = immersive ? Visibility.Collapsed : Visibility.Visible;
        Grid.SetRow(_shell.ContentRegion, immersive ? 0 : 1);
        Grid.SetRowSpan(_shell.ContentRegion, immersive ? 2 : 1);
        _shell.SidebarBackground.Visibility = _shell.Brand.Visibility = _shell.SidebarScroll.Visibility =
            immersive ? Visibility.Collapsed : Visibility.Visible;
        _shell.SidebarEdge.Visibility = immersive || SystemAppearance.IsHighContrast ? Visibility.Collapsed : Visibility.Visible;
        _shell.State.CanGoBack = _shell.Surfaces.Queue.IsOpen || _shell.Surfaces.Detail.IsOpen || CurrentPage is not null || current.IsSettingsOpen || History.CanGoBack;
        _shell.State.CanGoForward = !_shell.Surfaces.Queue.IsOpen && !_shell.Surfaces.Detail.IsOpen && !current.IsSettingsOpen && History.CanGoForward;
        _shell.SearchCoordinator.ApplyPresentation();
        foreach (var page in Pages) page.Host.Visibility = ReferenceEquals(page, CurrentPage) ? Visibility.Visible : Visibility.Collapsed;
        _shell.Sidebar.RestoreSelection();
        UpdateNavigationRetention();
        _shell.UpdateCaption();
        _shell.PresentationApplied();
    }

    private void CloseLeavingPresentationModals(ModuleSession current)
    {
        bool publicPage = CurrentPage is not null;
        foreach (var session in Sessions.Where(session => session.Mounted))
        {
            bool leavingMain = publicPage || !ReferenceEquals(session, current) || session.IsSettingsOpen;
            bool leavingSettings = publicPage || !ReferenceEquals(session, current) || !session.IsSettingsOpen || IsGeneralSettingsOpen;
            if (leavingMain && session.MainHost.Content is FrameworkElement main)
                DesktopModalHost.CloseNormalFor(main);
            if (leavingSettings && session.SettingsHost.Content is FrameworkElement settings)
                DesktopModalHost.CloseNormalFor(settings);
        }
        if ((publicPage || !IsGeneralSettingsOpen) && GeneralSettingsHost.Content is FrameworkElement general)
            DesktopModalHost.CloseNormalFor(general);
    }

    internal void InitializeHeaderPresentation()
    {
        _shell.SearchCoordinator.Initialize(Pages);
        _shell.PageHeaderHost.ContributionChanged += (_, _) =>
        {
            if (!_shell.IsClosing && CurrentSession is { } current && _shell.PageHeaderHost.Contribution is { } contribution)
                ApplyHeaderContext(current, contribution);
        };
        _shell.PageHeaderHost.ActionCancelled += (_, _) => { if (!_shell.IsClosing) _shell.SetStatus(); };
        _shell.PageHeaderHost.OperationFailed += (_, _) => { if (!_shell.IsClosing) _shell.SetStatus("暂时无法完成操作", error: true); };
    }

    private void ApplyHeaderPresentation(ModuleSession current)
    {
        if (CurrentPage is null && current.IsSettingsOpen)
        {
            SelectSettingsTab(current);
            var additionalActions = Pages
                .Where(item => !item.Page.ShowInSidebar && item.Page is not IDesktopSearchPage)
                .Select(target => new DesktopHeaderAction(
                    "page/" + target.Page.Id, target.Page.Title,
                    token =>
                    {
                        token.ThrowIfCancellationRequested();
                        return ActivatePageAsync(target);
                    },
                    () => !_shell.IsClosing, automationName: target.Page.Title))
                .ToArray();
            _shell.PageHeaderHost.Present(null,
                new("设置", SearchVisible: false, SearchEnabled: false, Slot: SettingsTabsHost),
                "设置", additionalActions);
            return;
        }
        var source = ResolveHeaderSource(current);
        var fallback = CurrentPage is { } page
            ? new DesktopHeaderContribution(page.Page.Title, SearchVisible: false, SearchEnabled: false)
            : new DesktopHeaderContribution(current.Module.Title);
        _shell.PageHeaderHost.Present(source, fallback);
    }

    private void ApplyHeaderContext(ModuleSession current, DesktopHeaderContribution contribution)
    {
        _shell.SearchCoordinator.ApplyHeaderContext(current, contribution);
        var title = string.IsNullOrWhiteSpace(contribution.Title) ? current.Module.Title : contribution.Title;
        AutomationProperties.SetName(_shell.ContentDeck, title);
        _shell.Title = string.IsNullOrWhiteSpace(title) ? "meowfilm" : $"meowfilm · {title}";
    }

    private IDesktopHeaderSource? ResolveHeaderSource(ModuleSession current)
    {
        if (CurrentPage is { } page)
            return page.Page as IDesktopHeaderSource ?? page.Host.Content as IDesktopHeaderSource;
        return (current.IsSettingsOpen ? current.SettingsHost.Content : current.MainHost.Content) as IDesktopHeaderSource;
    }
}

internal sealed class NavigationHistory
{
    private const int HistoryLimit = 64;
    private readonly List<(ModuleSession Session, Destination Destination)> _history = [];
    private readonly List<(ModuleSession Session, Destination Destination)> _future = [];

    public bool CanGoBack => _history.Count > 1;
    public bool CanGoForward => _future.Count > 0;
    public string? LastPageId => _history.LastOrDefault().Destination?.PageId;
    public IReadOnlyList<(ModuleSession Session, Destination Destination)> Entries => _history;

    public (ModuleSession Session, Destination Destination) PeekBack() => _history[^2];
    public (ModuleSession Session, Destination Destination) PeekForward() => _future[^1];

    public void Commit(RequestPlan plan, Destination destination)
    {
        var target = (plan.Session, destination);
        if (plan.IsBack && _history.Count > 1 && _history[^2] == target)
        {
            _future.Add(_history[^1]);
            if (_future.Count > HistoryLimit) _future.RemoveAt(0);
            _history.RemoveAt(_history.Count - 1);
        }
        else
        {
            if (plan.IsForward && _future.Count > 0 && _future[^1] == target) _future.RemoveAt(_future.Count - 1);
            else if (!plan.IsBack) _future.Clear();
            if (_history.Count == 0 || _history[^1] != target)
            {
                _history.Add(target);
                if (_history.Count > HistoryLimit) _history.RemoveAt(0);
            }
        }
        if (destination.PageId is null) plan.Session.Current = destination;
    }

    public void CollectRetainedLocations(ModuleSession session, HashSet<string> locations)
    {
        foreach (var entry in _history)
            if (ReferenceEquals(entry.Session, session) && entry.Destination.Location is { } location)
                locations.Add(location);
        foreach (var entry in _future)
            if (ReferenceEquals(entry.Session, session) && entry.Destination.Location is { } location)
                locations.Add(location);
    }
}

internal sealed class ShellPageSession(IDesktopPage page)
{
    internal IDesktopPage Page { get; } = page;
    internal ContentControl Host { get; } = new() { Visibility = Visibility.Collapsed,
        HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    internal string? SearchDraft { get; set; }
}

internal static class ShellTasks
{
    internal static async Task ObserveAsync(Task task)
    {
        try { await task.ConfigureAwait(false); }
        catch (OperationCanceledException) { }
        catch (Exception error) { DebugLog.Warn(DebugCategories.UiNav, "shell", "operation.failed", error: error); }
    }
}
