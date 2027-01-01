using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

public sealed record NovelSwitchGroupOption(string Key, string Label)
{
    public override string ToString() => Label;
}

public sealed class NovelSwitchCandidateItem : INotifyPropertyChanged
{
    private NovelBook book;
    private string sourceName;
    private bool isCurrent;
    private double respondTime;
    private NovelAppearance appearance;

    public NovelBook Book => book;
    public string SourceName => sourceName;
    public bool IsCurrent => isCurrent;
    public string BookSummary
    {
        get
        {
            var parts = new[] { book.LatestChapterTitle, book.Author }.Where(s => !string.IsNullOrWhiteSpace(s)).ToArray();
            return parts.Length > 0 ? string.Join(" · ", parts) : book.Name;
        }
    }

    public string BadgeText
    {
        get
        {
            if (isCurrent) return "当前";
            if (respondTime is > 0 and < 180000) return $"{respondTime:0}ms";
            return "";
        }
    }

    public Visibility BadgeVisibility => BadgeText.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    public Brush CardBackground { get; private set; }
    public Brush CardBorderBrush { get; private set; }
    public Thickness CardBorderThickness { get; private set; }
    public Brush NameForeground { get; private set; }
    public Brush SummaryForeground { get; private set; }
    public Brush BadgeBackground { get; private set; }
    public Brush BadgeForeground { get; private set; }

    public event PropertyChangedEventHandler? PropertyChanged;

    public NovelSwitchCandidateItem(NovelBook book, string sourceName, bool isCurrent, double respondTime, NovelAppearance appearance)
    {
        this.book = book;
        this.sourceName = sourceName;
        this.isCurrent = isCurrent;
        this.respondTime = respondTime;
        this.appearance = appearance;
        var selectedCardBg = NovelTextStyle.IsDark(appearance)
            ? Windows.UI.Color.FromArgb(255, 0x36, 0x3A, 0x40)
            : Windows.UI.Color.FromArgb(255, 0xFF, 0xFA, 0xEE);
        var fgColor = NovelTextStyle.PanelForeground(appearance);
        var mutedColor = NovelTextStyle.PanelMutedForeground(appearance);
        var cellColor = NovelTextStyle.PanelCellColor(appearance);
        var borderColor = NovelTextStyle.PanelBorderColor(appearance);
        CardBackground = new SolidColorBrush(isCurrent ? selectedCardBg : cellColor);
        CardBorderBrush = new SolidColorBrush(isCurrent ? borderColor : Windows.UI.Color.FromArgb(0, 0, 0, 0));
        CardBorderThickness = new Thickness(isCurrent ? 1 : 0);
        NameForeground = new SolidColorBrush(fgColor);
        SummaryForeground = new SolidColorBrush(mutedColor);
        BadgeBackground = new SolidColorBrush(isCurrent ? cellColor : borderColor);
        BadgeForeground = new SolidColorBrush(isCurrent ? fgColor : mutedColor);
    }

    internal void Update(NovelBook nextBook, string nextSourceName, bool nextIsCurrent, double nextRespondTime, NovelAppearance nextAppearance)
    {
        bool bookChanged = !book.ContentEquals(nextBook);
        bool sourceChanged = sourceName != nextSourceName;
        bool currentChanged = isCurrent != nextIsCurrent;
        bool speedChanged = Math.Abs(respondTime - nextRespondTime) > 0.5;
        bool themeChanged = !Equals(appearance, nextAppearance);
        if (!bookChanged && !sourceChanged && !currentChanged && !speedChanged && !themeChanged) return;

        book = nextBook;
        sourceName = nextSourceName;
        isCurrent = nextIsCurrent;
        respondTime = nextRespondTime;

        appearance = nextAppearance;

        if (currentChanged || themeChanged)
        {
            var selectedCardBg = NovelTextStyle.IsDark(appearance)
                ? Windows.UI.Color.FromArgb(255, 0x36, 0x3A, 0x40)
                : Windows.UI.Color.FromArgb(255, 0xFF, 0xFA, 0xEE);
            var fgColor = NovelTextStyle.PanelForeground(appearance);
            var mutedColor = NovelTextStyle.PanelMutedForeground(appearance);
            var cellColor = NovelTextStyle.PanelCellColor(appearance);
            var borderColor = NovelTextStyle.PanelBorderColor(appearance);
            CardBackground = new SolidColorBrush(isCurrent ? selectedCardBg : cellColor);
            CardBorderBrush = new SolidColorBrush(isCurrent ? borderColor : Windows.UI.Color.FromArgb(0, 0, 0, 0));
            CardBorderThickness = new Thickness(isCurrent ? 1 : 0);
            NameForeground = new SolidColorBrush(fgColor);
            SummaryForeground = new SolidColorBrush(mutedColor);
            BadgeBackground = new SolidColorBrush(isCurrent ? cellColor : borderColor);
            BadgeForeground = new SolidColorBrush(isCurrent ? fgColor : mutedColor);
            Raise(nameof(CardBackground));
            Raise(nameof(CardBorderBrush));
            Raise(nameof(CardBorderThickness));
            Raise(nameof(NameForeground));
            Raise(nameof(SummaryForeground));
            Raise(nameof(BadgeBackground));
            Raise(nameof(BadgeForeground));
        }
        if (sourceChanged) Raise(nameof(SourceName));
        if (bookChanged) Raise(nameof(BookSummary));
        if (currentChanged || speedChanged)
        {
            Raise(nameof(BadgeText));
            Raise(nameof(BadgeVisibility));
        }
    }

    internal void ApplyTheme(NovelAppearance nextAppearance)
    {
        Update(book, sourceName, isCurrent, respondTime, nextAppearance);
    }

    private void Raise(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}

public sealed partial class NovelSwitchSourceDialogView : UserControl
{
    private readonly NovelCapability module;
    private readonly FrameworkElement owner;
    private readonly NovelBookSession session;
    private readonly NovelSearchConsumer consumer;
    private readonly CancellationToken dialogToken;
    private readonly CancellationToken outerToken;
    private readonly ObservableCollection<NovelSwitchCandidateItem> candidates = [];
    private readonly Dictionary<string, NovelSwitchCandidateItem> candidateLookup = new(StringComparer.Ordinal);
    private IReadOnlyList<NovelBook>? cachedCandidates;
    private (NovelSource Source, NovelBook Book)[] allMatched = [];
    private int lastCandidateCount = -1;
    private string? lastMatchedTargetKey;
    private NovelSearch? lastMatchedSession;
    private Task activeSearch = Task.CompletedTask;
    private Task activeRefresh = Task.CompletedTask;
    private Task? activeSwitch;
    private string selectedGroupKey = "";
    private bool updatingGroups;
    private bool loadingMore;
    private bool IsSwitching, switched;
    private CancellationTokenSource? switchCts;
    internal Action? RequestClose { get; set; }
    private bool closing;
    private bool subscribed;

    private NovelSwitchSourceDialogView(
        FrameworkElement owner,
        NovelCapability module,
        NovelBookSession session,
        NovelSearchConsumer consumer,
        CancellationToken dialogToken,
        CancellationToken outerToken)
    {
        this.owner = owner;
        this.module = module;
        this.session = session;
        this.consumer = consumer;
        this.dialogToken = dialogToken;
        this.outerToken = outerToken;
        InitializeComponent();

        CandidateList.ItemsSource = candidates;
        UpdateGroupOptions([]);
        ApplyTheme();

        consumer.Changed += Search_Changed;
        KeyDown += Dialog_KeyDown;
        Loaded += Dialog_Loaded;
        Unloaded += Dialog_Unloaded;
    }

    internal static async Task<bool> ShowInSheetAsync(
        FrameworkElement dialogOwner,
        NovelCapability module,
        NovelBookSession session,
        CancellationToken token,
        Func<FrameworkElement, Action, Func<bool>, Task> presentSheetAsync,
        Action? onOpened = null)
    {
        token.ThrowIfCancellationRequested();
        var consumer = await module.AcquireSearchAsync(session.Book.Name, token);
        using var cancel = CancellationTokenSource.CreateLinkedTokenSource(token);
        var dialog = new NovelSwitchSourceDialogView(dialogOwner, module, session, consumer, cancel.Token, token);
        try
        {
            await presentSheetAsync(
                dialog,
                () =>
                {
                    consumer.SetActive(true);
                    dialog.CandidateList.Focus(FocusState.Programmatic);
                    dialog.BeginOpenWork();
                    onOpened?.Invoke();
                },
                () => !dialog.IsSwitching);
            return dialog.switched && !token.IsCancellationRequested;
        }
        finally
        {
            dialog.closing = true;
            consumer.Changed -= dialog.Search_Changed;
            consumer.SetActive(false);
            cancel.Cancel();
            try { await Task.WhenAll(dialog.activeSearch, dialog.activeRefresh); }
            catch { }
            if (dialog.activeSwitch is { } running)
            {
                try { await running; }
                catch (OperationCanceledException) { }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "switch_source", "switch.drain_error", error: error); }
            }
            consumer.Dispose();
        }
    }

    internal static async Task<bool> ShowAsync(
        FrameworkElement owner,
        NovelCapability module,
        NovelBookSession session,
        CancellationToken token,
        Action? onOpened = null)
    {
        token.ThrowIfCancellationRequested();
        var consumer = await module.AcquireSearchAsync(session.Book.Name, token);
        using var cancel = CancellationTokenSource.CreateLinkedTokenSource(token);
        var dialog = new NovelSwitchSourceDialogView(owner, module, session, consumer, cancel.Token, token);
        try
        {
            await DesktopModalHost.ShowSurfaceAsync(
                owner,
                dialog,
                dismissOnOutside: true,
                onOpened: () =>
                {
                    consumer.SetActive(true);
                    dialog.CandidateList.Focus(FocusState.Programmatic);
                    dialog.BeginOpenWork();
                    onOpened?.Invoke();
                },
                cancellationToken: cancel.Token,
                onCloseRequested: () => { if (!dialog.IsSwitching) DesktopModalHost.CloseFor(owner, dialog); },
                showScrim: false,
                horizontalAlignment: HorizontalAlignment.Center,
                verticalAlignment: VerticalAlignment.Bottom);
            return dialog.switched && !token.IsCancellationRequested;
        }
        finally
        {
            dialog.closing = true;
            consumer.Changed -= dialog.Search_Changed;
            consumer.SetActive(false);
            cancel.Cancel();
            try { await Task.WhenAll(dialog.activeSearch, dialog.activeRefresh); }
            catch { }
            if (dialog.activeSwitch is { } running)
            {
                try { await running; }
                catch (OperationCanceledException) { }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "switch_source", "switch.drain_error", error: error); }
            }
            consumer.Dispose();
        }
    }

    private void Dialog_Loaded(object sender, RoutedEventArgs e)
    {
        if (!subscribed)
        {
            subscribed = true;
            module.Library.Changed += Library_Changed;
        }
        ApplyTheme();
    }

    private void Dialog_Unloaded(object sender, RoutedEventArgs e)
    {
        consumer.Changed -= Search_Changed;
        if (!subscribed) return;
        subscribed = false;
        module.Library.Changed -= Library_Changed;
    }

    private void Library_Changed(object? sender, EventArgs e)
    {
        if (e is NovelLibraryChangeEventArgs { Appearance: false }) return;
        if (DispatcherQueue.HasThreadAccess) ApplyTheme();
        else _ = DispatcherQueue.TryEnqueue(ApplyTheme);
    }

    private void ApplyTheme()
    {
        var a = module.Library.ReadingAppearance;
        RequestedTheme = NovelTextStyle.IsDark(a) ? ElementTheme.Dark : ElementTheme.Light;
        RootCard.Background = new SolidColorBrush(NovelTextStyle.PanelColor(a));
        RootCard.BorderBrush = new SolidColorBrush(NovelTextStyle.PanelBorderColor(a));
        GrabHandle.Background = new SolidColorBrush(NovelTextStyle.PanelBorderColor(a));
        TitleText.Foreground = new SolidColorBrush(NovelTextStyle.PanelForeground(a));
        StatusText.Foreground = new SolidColorBrush(NovelTextStyle.PanelMutedForeground(a));

        var cellBg = new SolidColorBrush(NovelTextStyle.PanelCellColor(a));
        var fgBrush = new SolidColorBrush(NovelTextStyle.PanelForeground(a));
        GroupBox.Background = cellBg;
        GroupBox.Foreground = fgBrush;
        GroupBox.BorderBrush = new SolidColorBrush(NovelTextStyle.PanelBorderColor(a));
        RefreshButton.Background = cellBg;
        RefreshButton.Foreground = fgBrush;
        LoadMoreButton.Background = cellBg;
        LoadMoreButton.Foreground = fgBrush;
        UpdateActions();

        foreach (var item in candidates)
            item.ApplyTheme(a);
    }

    private void UpdateGroupOptions(IReadOnlyList<(NovelSource Source, NovelBook Book)> allMatched)
    {
        var counts = new Dictionary<string, int>(StringComparer.CurrentCulture);
        foreach (var (source, _) in allMatched)
        {
            foreach (string group in NovelGroups.Split(source.Group))
                counts[group] = counts.TryGetValue(group, out int c) ? c + 1 : 1;
        }
        var options = new List<NovelSwitchGroupOption>
        {
            new("", $"全部分组 ({allMatched.Count})")
        };
        foreach (var pair in counts.OrderBy(p => p.Key, StringComparer.CurrentCulture))
            options.Add(new(pair.Key, $"{pair.Key} ({pair.Value})"));

        updatingGroups = true;
        try
        {
            GroupBox.ItemsSource = options;
            int idx = options.FindIndex(o => o.Key == selectedGroupKey);
            if (idx < 0)
            {
                selectedGroupKey = "";
                idx = 0;
            }
            GroupBox.SelectedIndex = idx;
        }
        finally
        {
            updatingGroups = false;
        }
    }

    private void BeginOpenWork()
    {
        RefreshCandidates();
        RunSearchOperation(consumer.StartAsync);
    }

    private void RunSearchOperation(Func<CancellationToken, Task> operation, bool isLoadMore = false)
    {
        if (closing || dialogToken.IsCancellationRequested || !consumer.IsActive) return;
        activeSearch = ExecuteSearchAsync(activeSearch, operation, isLoadMore);
    }

    private async Task ExecuteSearchAsync(Task previous, Func<CancellationToken, Task> operation, bool isLoadMore)
    {
        try { await previous; }
        catch { }
        if (closing || dialogToken.IsCancellationRequested || !consumer.IsActive) return;
        loadingMore = isLoadMore;
        if (DispatcherQueue.HasThreadAccess) UpdateActions();
        try
        {
            await operation(dialogToken);
        }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) when (closing || dialogToken.IsCancellationRequested) { }
        catch (MeowFilm.Core.Runtime.BridgeException b) when (closing || dialogToken.IsCancellationRequested || b.Code is "CANCELLED" or "CLOSED") { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Novel, "switch_source", "search.error", error: error);
            if (!closing && !dialogToken.IsCancellationRequested && consumer.IsActive)
                NoticeOutlet.Post(this, "搜索可用书源失败，请重试");
        }
        finally
        {
            if (isLoadMore) loadingMore = false;
            if (!closing && !dialogToken.IsCancellationRequested && DispatcherQueue.HasThreadAccess)
                UpdateActions();
        }
    }

    private void Search_Changed(object? sender, EventArgs e)
    {
        if (closing || dialogToken.IsCancellationRequested) return;
        if (DispatcherQueue.HasThreadAccess) HandleSearchChanged();
        else _ = DispatcherQueue.TryEnqueue(HandleSearchChanged);
    }

    private void HandleSearchChanged()
    {
        if (closing || dialogToken.IsCancellationRequested || !consumer.IsActive) return;
        var snapshot = consumer.Snapshot;
        string targetKey = $"{session.Book.SourceIdentity}|{session.Book.Revision}";
        bool needsMatch = lastCandidateCount < 0
            || !ReferenceEquals(lastMatchedSession, consumer.Session)
            || lastMatchedTargetKey != targetKey
            || snapshot.Candidates.Count > lastCandidateCount;
        if (needsMatch)
        {
            RefreshCandidates();
        }
        else
        {
            string? filterGroup = selectedGroupKey.Length > 0 ? selectedGroupKey : null;
            UpdateStatusText(snapshot.Loading, filterGroup);
            UpdateActions();
        }
    }

    private void GroupBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (updatingGroups) return;
        selectedGroupKey = GroupBox.SelectedItem is NovelSwitchGroupOption { Key.Length: > 0 } opt ? opt.Key : "";
        ApplyFilteredCandidates(consumer.Snapshot.Loading);
    }

    private void RefreshCandidates()
    {
        if (closing || dialogToken.IsCancellationRequested || !consumer.IsActive) return;
        activeRefresh = RunRefreshCandidatesAsync(activeRefresh);
    }

    private async Task RunRefreshCandidatesAsync(Task previous)
    {
        try { await previous; }
        catch { }
        if (closing || dialogToken.IsCancellationRequested || !consumer.IsActive) return;
        try
        {
            await RefreshCandidatesAsync(dialogToken);
        }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) when (closing || dialogToken.IsCancellationRequested) { }
        catch (MeowFilm.Core.Runtime.BridgeException b) when (closing || dialogToken.IsCancellationRequested || b.Code is "CANCELLED" or "CLOSED") { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Novel, "switch_source", "candidates.refresh_error", error: error);
            if (!closing && !dialogToken.IsCancellationRequested && consumer.IsActive)
                NoticeOutlet.Post(this, "小说候选来源刷新失败");
        }
    }

    private async Task RefreshCandidatesAsync(CancellationToken ct)
    {
        var currentSession = consumer.Session;
        var snapshot = consumer.Snapshot;
        var targetBook = session.Book;
        string targetKey = $"{targetBook.SourceIdentity}|{targetBook.Revision}";
        if (cachedCandidates is null || lastMatchedTargetKey != targetKey)
            cachedCandidates = await module.Library.ReadCandidateCacheAsync(session.Entry.IdentityKey, module.Sources.Sources, ct, targetBook.InstallationId);
        var candidateInput = new[] { targetBook }.Concat(snapshot.Candidates).Concat(cachedCandidates).DistinctBy(book => book.SourceIdentity).ToArray();
        var match = await module.Rules.SourceCandidatesAsync(candidateInput, targetBook, ct);
        var matchedKeys = match.Candidates.Where(candidate => candidate.SameBook)
            .Select(candidate => candidate.InstallationId + "\n" + candidate.BookUrl).ToHashSet(StringComparer.Ordinal);
        var sourceById = module.Sources.Sources.ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        var matched = candidateInput
            .Where(book => sourceById.TryGetValue(book.InstallationId, out var source) && (book.SourceIdentity == targetBook.SourceIdentity ? source.Enabled :
                source.CanSearch && source.Revision == book.Revision && matchedKeys.Contains(book.SourceIdentity)))
            .Select(book => (Source: sourceById[book.InstallationId], Book: book))
            .OrderByDescending(item => item.Book.InstallationId == session.Book.InstallationId).ThenBy(item => item.Source.Order).ToArray();

        if (!consumer.IsActive || !ReferenceEquals(currentSession, consumer.Session) ||
            session.Book.SourceIdentity != targetBook.SourceIdentity || session.Book.Revision != targetBook.Revision ||
            consumer.Snapshot.Candidates.Count != snapshot.Candidates.Count)
            return;

        allMatched = matched;
        lastCandidateCount = snapshot.Candidates.Count;
        lastMatchedSession = currentSession;
        lastMatchedTargetKey = targetKey;

        UpdateGroupOptions(allMatched);
        ApplyFilteredCandidates(consumer.Snapshot.Loading);
    }

    private void ApplyFilteredCandidates(bool loading)
    {
        string? filterGroup = selectedGroupKey.Length > 0 ? selectedGroupKey : null;
        var list = allMatched
            .Where(item => filterGroup is null || NovelGroups.Split(item.Source.Group).Contains(filterGroup))
            .ToArray();

        string currentSourceId = session.Book.InstallationId;
        var appearance = module.Library.ReadingAppearance;
        NovelPresentation.SyncKeyed(
            candidates,
            candidateLookup,
            list,
            entry => entry.Book.SourceIdentity,
            item => item.Book.SourceIdentity,
            entry => new NovelSwitchCandidateItem(entry.Book, entry.Source.Name, entry.Book.InstallationId == currentSourceId, entry.Source.RespondTime, appearance),
            (item, entry) => item.Update(entry.Book, entry.Source.Name, entry.Book.InstallationId == currentSourceId, entry.Source.RespondTime, appearance));

        TitleText.Text = $"来源({candidates.Count})";
        UpdateStatusText(loading, filterGroup);
        UpdateActions();
    }

    private void UpdateStatusText(bool loading, string? filterGroup)
    {
        if (candidates.Count == 0)
        {
            StatusText.Visibility = Visibility.Visible;
            StatusText.Text = loading
                ? "正在搜索可用来源…"
                : filterGroup is not null
                    ? "当前分组没有可切换来源"
                    : "没有搜索到可切换来源";
        }
        else
        {
            StatusText.Visibility = Visibility.Collapsed;
        }
    }

    private void UpdateActions()
    {
        var a = module.Library.ReadingAppearance;
        bool loading = consumer.Snapshot.Loading;
        bool refreshing = loading && !loadingMore;
        RefreshButton.Content = refreshing ? "正在加载" : "刷新";
        RefreshButton.Foreground = new SolidColorBrush(refreshing ? NovelTextStyle.PanelMutedForeground(a) : NovelTextStyle.PanelForeground(a));
        RefreshButton.IsEnabled = !IsSwitching && !loading;

        bool showLoadMore = consumer.CanLoadMore || loadingMore;
        LoadMoreButton.Visibility = showLoadMore ? Visibility.Visible : Visibility.Collapsed;
        LoadMoreButton.Content = loadingMore ? "正在加载" : "加载更多";
        LoadMoreButton.Foreground = new SolidColorBrush(loadingMore ? NovelTextStyle.PanelMutedForeground(a) : NovelTextStyle.PanelForeground(a));
        LoadMoreButton.IsEnabled = !IsSwitching && !loading && consumer.CanLoadMore;
        GroupBox.IsEnabled = !IsSwitching;
    }

    private void Refresh_Click(object sender, RoutedEventArgs e) =>
        RunSearchOperation(consumer.RefreshAsync);

    private void LoadMore_Click(object sender, RoutedEventArgs e) =>
        RunSearchOperation(consumer.LoadMoreAsync, isLoadMore: true);

    private void Dialog_KeyDown(object sender, Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        if (e.Key == Windows.System.VirtualKey.Escape && switchCts is not null) { switchCts.Cancel(); e.Handled = true; }
    }

    private async void CandidateList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (IsSwitching || e.ClickedItem is not NovelSwitchCandidateItem item || item.IsCurrent) return;
        var task = SwitchCoreAsync(item);
        activeSwitch = task;
        (RequestClose ?? (() => DesktopModalHost.CloseFor(owner, this)))();
        await task;
    }

    private async Task SwitchCoreAsync(NovelSwitchCandidateItem item)
    {
        IsSwitching = true;
        UpdateActions();
        switchCts = CancellationTokenSource.CreateLinkedTokenSource(outerToken);
        async Task<bool> Confirm(NovelBook current, NovelBook candidate, CancellationToken ct)
        {
            var confirm = new DesktopDialogRequest
            {
                Title = "确认换源",
                Message = $"切换至《{candidate.Name}》 · {(candidate.Author.Length == 0 ? "作者未知" : candidate.Author)}？",
                PrimaryButtonText = "切换",
                CloseButtonText = "取消",
                DefaultButton = DesktopDialogDefaultButton.Primary
            };
            return await DesktopModalHost.ShowDialogAsync(owner, confirm, ct, stack: true) == DesktopDialogResult.Primary;
        }
        try
        {
            await session.SwitchSourceAsync(item.Book, switchCts.Token, confirmUnknown: Confirm);
            switched = true;
            (RequestClose ?? (() => DesktopModalHost.CloseFor(owner, this)))();
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            NoticeOutlet.Post(owner, error is InvalidDataException ? error.Message : "切换书源失败，请重试");
        }
        finally
        {
            switchCts.Dispose();
            switchCts = null;
            IsSwitching = false;
            UpdateActions();
        }
    }
}
