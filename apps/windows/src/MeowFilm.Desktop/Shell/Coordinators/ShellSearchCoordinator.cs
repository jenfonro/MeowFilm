using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace MeowFilm.Desktop;

public sealed class SearchHistoryRow : INotifyPropertyChanged
{
    private readonly Brush highlightBrush;
    private bool isHighlighted;

    internal SearchHistoryRow(string query, Brush highlightBrush)
    {
        Query = query;
        this.highlightBrush = highlightBrush;
    }

    public string Query { get; }
    public bool IsHighlighted
    {
        get => isHighlighted;
        set
        {
            if (isHighlighted == value) return;
            isHighlighted = value;
            PropertyChanged?.Invoke(this, new(nameof(IsHighlighted)));
            PropertyChanged?.Invoke(this, new(nameof(RowBackground)));
        }
    }
    public Brush RowBackground => isHighlighted ? highlightBrush : DesktopVisual.TransparentBrush;
    public string RemoveAccessibleName => "删除搜索历史 " + Query;
    public event PropertyChangedEventHandler? PropertyChanged;
}

internal sealed class ShellSearchCoordinator : IDisposable
{
    private readonly ShellWindow shell;
    private readonly TextBox searchBox;
    private readonly ShellSearchScope picker;
    private readonly Grid searchInput;
    private readonly Border searchDivider;
    private readonly Border historySurface;
    private readonly ScrollViewer historyScroll;
    private readonly FrameworkElement presentationSurface;
    private readonly IDesktopSearchHistory? history;
    private readonly Func<ShellPageSession?> getCurrentPage;
    private readonly Func<RequestPlan?> getActiveRequest;
    private ModuleSession? _searchOwnerSession;
    private IDesktopSearchPage? _searchPage;
    private ModuleSession? _searchSession;
    private string? _searchPresentationKey;
    private string? _searchContext;
    private bool _suppressSearch;
    private bool _searchComposing;
    private bool layoutRefreshQueued;
    private int highlightIndex = -1;
    private Brush? highlightBrush;

    public ShellSearchCoordinator(ShellWindow shell, TextBox searchBox, ShellSearchScope picker, Grid searchInput,
        Border searchDivider, Border historySurface, ScrollViewer historyScroll, FrameworkElement presentationSurface,
        IDesktopSearchHistory? history,
        Func<ShellPageSession?> getCurrentPage, Func<RequestPlan?> getActiveRequest)
    {
        this.shell = shell;
        this.searchBox = searchBox;
        this.picker = picker;
        this.searchInput = searchInput;
        this.searchDivider = searchDivider;
        this.historySurface = historySurface;
        this.historyScroll = historyScroll;
        this.presentationSurface = presentationSurface;
        this.history = history;
        this.getCurrentPage = getCurrentPage;
        this.getActiveRequest = getActiveRequest;
        if (history is not null) history.Changed += OnHistoryChanged;
        Reconcile();
    }

    public ModuleSession? OwnerSession => _searchOwnerSession;
    public IDesktopSearchPage? SearchPage => _searchPage;
    public bool IsComposing => _searchComposing;
    public ObservableCollection<SearchHistoryRow> HistoryRows { get; } = [];
    public bool IsHistoryOpen => historySurface.Visibility == Visibility.Visible;
    public string? HighlightedQuery => IsHistoryOpen && highlightIndex >= 0 && highlightIndex < HistoryRows.Count
        ? HistoryRows[highlightIndex].Query
        : null;

    public static string SearchKey(Destination? destination) => destination switch
    {
        { IsSearch: true } => "search",
        { Value.Length: > 0 } value => "route/" + value.Value,
        _ => "default"
    };

    public void Initialize(IEnumerable<ShellPageSession> pages)
    {
        picker.SearchField = searchInput;
        picker.SurfaceSource = searchBox;
        _searchPage = pages.Select(item => item.Page).OfType<IDesktopSearchPage>().SingleOrDefault();
        if (_searchPage is { } searchPage)
        {
            picker.ItemsSource = searchPage.Targets;
            picker.Visibility = Visibility.Visible;
            searchDivider.Visibility = Visibility.Visible;
            searchBox.Padding = new(100, 0, 12, 0);
        }
    }

    public void SetBoxText(string text)
    {
        if (string.Equals(searchBox.Text, text, StringComparison.Ordinal)) return;
        _suppressSearch = true;
        try { searchBox.Text = text; searchBox.SelectionStart = text.Length; searchBox.SelectionLength = 0; }
        finally { _suppressSearch = false; }
    }

    public void OnCompositionStarted() => _searchComposing = true;
    public void OnCompositionEnded() => _searchComposing = false;

    public void OnTextChanged()
    {
        if (_suppressSearch) return;
        SetHighlight(-1);
        if (getCurrentPage() is { Page: IDesktopSearchPage } page) page.SearchDraft = searchBox.Text;
        else if (_searchSession is { } owner)
            owner.SearchDrafts[owner.ActiveSearchKey] = searchBox.Text;
    }

    public void ApplySearchDraft(ModuleSession session, Destination? destination = null, bool force = false)
    {
        var key = SearchKey(destination ?? session.Current);
        if (!force && ReferenceEquals(_searchSession, session) &&
            string.Equals(_searchPresentationKey, key, StringComparison.Ordinal)) return;
        _searchSession = session;
        _searchPresentationKey = key;
        session.ActiveSearchKey = key;
        SetBoxText(session.SearchDrafts.GetValueOrDefault(key) ?? "");
    }

    public void ApplyPresentation(bool force = false)
    {
        if (getCurrentPage()?.Page is IDesktopSearchPage || _searchOwnerSession is not { } owner) return;
        var activeRequest = getActiveRequest();
        var destination = activeRequest is not null && ReferenceEquals(activeRequest.Session, owner)
            ? activeRequest.Destination
            : owner.Current;
        ApplySearchDraft(owner, destination, force);
    }

    public void PrepareDestination(ModuleSession session, Destination target)
    {
        if (target.IsSearch) session.SearchDrafts[SearchKey(target)] = target.Value;
        if (ReferenceEquals(session, _searchOwnerSession))
            ApplySearchDraft(session, target, force: true);
    }

    public void CommitSearchDestination(ModuleSession session, Destination destination)
    {
        if (!destination.IsSearch) return;
        session.ActiveSearchKey = SearchKey(destination);
        session.SearchDrafts[session.ActiveSearchKey] = destination.Value;
        if (ReferenceEquals(session, _searchOwnerSession))
            SetBoxText(destination.Value);
    }

    public void ApplyHeaderContext(ModuleSession current, DesktopHeaderContribution contribution)
    {
        var previousSearchOwner = _searchOwnerSession;
        var currentPage = getCurrentPage();
        if (_searchPage is { } searchPage && !current.IsSettingsOpen)
        {
            string? target = contribution.SearchTargetId;
            string context = currentPage is not null
                ? "page/" + currentPage.Page.Id + "/" + contribution.SearchContextId + "/" + target
                : "module/" + current.Module.Id + "/" + current.Module.CaptureNavigationLocation() + "/" + contribution.SearchContextId + "/" + target;
            bool contextChanged = context != _searchContext;
            _searchContext = context;
            if (contextChanged && target is not null && searchPage.Targets.Any(item => item.Id == target))
                picker.SelectedValue = target;
        }
        if (currentPage is null && !current.IsSettingsOpen && current.Mounted &&
            contribution.SearchVisible && contribution.SearchEnabled)
            _searchOwnerSession = current;
        if (!ReferenceEquals(previousSearchOwner, _searchOwnerSession))
            ApplyPresentation(force: true);

        var searchAvailable = !current.IsSettingsOpen && _searchOwnerSession is not null;
        searchInput.Visibility = searchAvailable ? Visibility.Visible : Visibility.Collapsed;
        searchBox.IsEnabled = picker.IsEnabled = searchAvailable;
        if (!searchAvailable) CloseHistory();
    }

    public void OpenHistory()
    {
        if (searchInput.Visibility != Visibility.Visible || !searchBox.IsEnabled || searchInput.ActualWidth <= 0 ||
            HistoryRows.Count == 0 || shell.Modules.CurrentSession is { IsSettingsOpen: true } ||
            shell.IsAnyModalOpen || !shell.IsContentVisible) return;
        if (picker.IsDropDownOpen) picker.Close();
        PositionHistory();
        SyncSurfaceBrush();
        historySurface.Visibility = Visibility.Visible;
        presentationSurface.UpdateLayout();
        DropdownPlacement.NotifySearchHistoryOpened(searchBox, historySurface, () => HistoryRows.Select(row => row.Query).ToArray());
        shell.RefreshCaptionImmediate();
    }

    public void CloseHistory()
    {
        if (!IsHistoryOpen) return;
        historySurface.Visibility = Visibility.Collapsed;
        SetHighlight(-1);
        DropdownPlacement.NotifySearchHistoryClosed(historySurface);
        shell.RefreshCaptionImmediate();
    }

    public bool MoveHighlight(int delta)
    {
        if (HistoryRows.Count == 0) return false;
        if (!IsHistoryOpen) OpenHistory();
        if (!IsHistoryOpen) return false;
        int count = HistoryRows.Count;
        int next = highlightIndex < 0 ? (delta > 0 ? 0 : count - 1) : ((highlightIndex + delta) % count + count) % count;
        SetHighlight(next);
        return true;
    }

    public void SelectHistory(string query)
    {
        SetBoxText(query);
        CloseHistory();
        shell.RunUiAction(shell.Input.SearchAsync);
    }

    public void RecordHistory(string query)
    {
        if (history is null) return;
        _ = ShellTasks.ObserveAsync(history.RecordAsync(query));
    }

    public async Task RemoveHistoryAsync(string query)
    {
        if (history is null) return;
        await history.RemoveAsync(query);
        ApplyHistory();
    }

    public async Task ClearHistoryAsync()
    {
        if (history is null) return;
        await history.ClearAsync();
        ApplyHistory();
    }

    public void RefreshLayout()
    {
        if (!IsHistoryOpen) return;
        if (layoutRefreshQueued) return;
        layoutRefreshQueued = shell.DispatcherQueue.TryEnqueue(() =>
        {
            layoutRefreshQueued = false;
            if (!IsHistoryOpen) return;
            PositionHistory();
            shell.Caption?.Refresh();
        });
    }

    public void RefreshAppearance()
    {
        if (!IsHistoryOpen) return;
        SyncSurfaceBrush();
    }

    private void OnHistoryChanged(object? sender, EventArgs args) =>
        _ = ShellTasks.ObserveAsync(shell.Dispatcher.EnqueueAsync(ApplyHistory));

    private void ApplyHistory()
    {
        int previous = HistoryRows.Count;
        Reconcile();
        if (HistoryRows.Count == 0) { CloseHistory(); return; }
        if (IsHistoryOpen && HistoryRows.Count != previous)
        {
            PositionHistory();
            presentationSurface.UpdateLayout();
            shell.RefreshCaptionImmediate();
        }
    }

    private void Reconcile()
    {
        IReadOnlyList<DesktopSearchHistoryItem> next = history?.Items ?? [];
        var keys = next.Select(item => item.Query).ToHashSet(StringComparer.Ordinal);
        for (int index = HistoryRows.Count - 1; index >= 0; index--)
            if (!keys.Contains(HistoryRows[index].Query)) HistoryRows.RemoveAt(index);
        for (int index = 0; index < next.Count; index++)
        {
            int found = index;
            while (found < HistoryRows.Count && !string.Equals(HistoryRows[found].Query, next[index].Query, StringComparison.Ordinal)) found++;
            if (found == HistoryRows.Count) HistoryRows.Insert(index, new SearchHistoryRow(next[index].Query, ResolveHighlightBrush()));
            else if (found != index) HistoryRows.Move(found, index);
        }
        while (HistoryRows.Count > next.Count) HistoryRows.RemoveAt(HistoryRows.Count - 1);
        if (highlightIndex >= HistoryRows.Count) SetHighlight(-1);
    }

    private Brush ResolveHighlightBrush() => highlightBrush ??= (Brush)DesktopVisual.Resource(searchBox, "MeowFilm.Brush.ItemSelected");

    private void SetHighlight(int index)
    {
        if (index == highlightIndex) return;
        if (highlightIndex >= 0 && highlightIndex < HistoryRows.Count) HistoryRows[highlightIndex].IsHighlighted = false;
        highlightIndex = index;
        if (highlightIndex >= 0 && highlightIndex < HistoryRows.Count) HistoryRows[highlightIndex].IsHighlighted = true;
    }

    private void PositionHistory()
    {
        var origin = searchInput.TransformToVisual(presentationSurface).TransformPoint(new Point(0, 0));
        double top = origin.Y + searchInput.ActualHeight + 4;
        historyScroll.MaxHeight = Math.Max(80, Math.Min(264, presentationSurface.ActualHeight - top - 48));
        historySurface.Width = searchInput.ActualWidth;
        historySurface.Margin = new Thickness(origin.X, top, 0, 0);
    }

    private void SyncSurfaceBrush()
    {
        bool highContrast = SystemAppearance.IsHighContrast;
        historySurface.Background = highContrast
            ? DesktopVisual.Resource(searchBox, "MeowFilm.Brush.FloatingSurface") as Brush
            : searchBox.Background;
        historySurface.BorderBrush = highContrast
            ? DesktopVisual.Resource(searchBox, "MeowFilm.Brush.Border") as Brush
            : searchBox.BorderBrush;
    }

    public void Dispose()
    {
        if (history is not null) history.Changed -= OnHistoryChanged;
    }
}
