using System.Collections.ObjectModel;
using System.ComponentModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed class FilmSourceInlineLine : INotifyPropertyChanged
{
    private bool isSelected;
    private bool isCommitting;
    private bool canClick = true;

    public FilmSourceInlineLine(string sourceId, string id, string label, string? provider,
        bool isPan, bool requiresPanExpand, int? episodeCount)
    {
        SourceId = sourceId;
        Id = id;
        Label = label;
        Provider = provider;
        IsPan = isPan;
        RequiresPanExpand = requiresPanExpand;
        EpisodeCount = episodeCount;
    }

    public string SourceId { get; }
    public string Id { get; }
    public string Label { get; }
    public string? Provider { get; }
    public bool IsPan { get; }
    public bool RequiresPanExpand { get; }
    public int? EpisodeCount { get; }

    public bool IsSelected
    {
        get => isSelected;
        internal set
        {
            if (isSelected == value) return;
            isSelected = value;
            Changed(nameof(IsSelected));
            Changed(nameof(IsNotSelected));
            Changed(nameof(CurrentStatus));
        }
    }

    public bool IsNotSelected => !isSelected;

    public bool IsCommitting
    {
        get => isCommitting;
        internal set
        {
            if (isCommitting == value) return;
            isCommitting = value;
            Changed(nameof(IsCommitting));
        }
    }

    public bool CanClick
    {
        get => canClick;
        internal set
        {
            if (canClick == value) return;
            canClick = value;
            Changed(nameof(CanClick));
        }
    }

    public string CurrentStatus => isSelected ? "当前" : "";
    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
}

public sealed class FilmSourcePickerRow : INotifyPropertyChanged
{
    private FilmSelection selection;
    private string subtitle;
    private bool isSelected;
    private bool isBusy;
    private bool isExpanded;

    public FilmSourcePickerRow(FilmSelection selection)
    {
        this.selection = selection;
        subtitle = FilmPlaybackError.FormatSourceSubtitle(selection.Subtitle, selection.State, selection.Error);
    }

    public string Id => selection.Id;
    public FilmSelection Selection => selection;
    public string Label => selection.Label;
    public string Subtitle => subtitle;
    public bool HasSubtitle => subtitle.Length > 0;
    public bool IsErrorState => string.Equals(selection.State, "error", StringComparison.Ordinal);
    public bool IsNormalSubtitle => HasSubtitle && !IsErrorState;
    public bool IsErrorSubtitle => HasSubtitle && IsErrorState;
    public bool IsSelected => isSelected;
    public bool IsBusy => isBusy;
    public bool ShowSelectedMark => isSelected && !isBusy;
    public bool IsExpanded => isExpanded;
    public ObservableCollection<FilmSourceInlineLine> Lines { get; } = [];
    public string AccessibleName => HasSubtitle ? $"{Label} {Subtitle}" : Label;
    public string CurrentStatus => isSelected ? "当前" : "";

    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));

    internal void UpdateSelection(FilmSelection next)
    {
        string previousLabel = selection.Label;
        string previousSubtitle = subtitle;
        bool previousError = IsErrorState;
        selection = next;
        subtitle = FilmPlaybackError.FormatSourceSubtitle(next.Subtitle, next.State, next.Error);
        if (previousLabel != next.Label)
        {
            Changed(nameof(Label));
            Changed(nameof(AccessibleName));
        }
        if (previousSubtitle != subtitle || previousError != IsErrorState)
        {
            Changed(nameof(Subtitle));
            Changed(nameof(HasSubtitle));
            Changed(nameof(IsErrorState));
            Changed(nameof(IsNormalSubtitle));
            Changed(nameof(IsErrorSubtitle));
            Changed(nameof(AccessibleName));
        }
    }

    internal void SetState(bool selected, bool busy, bool expanded)
    {
        bool markBefore = ShowSelectedMark;
        if (isSelected != selected)
        {
            isSelected = selected;
            Changed(nameof(IsSelected));
            Changed(nameof(CurrentStatus));
        }
        if (isBusy != busy)
        {
            isBusy = busy;
            Changed(nameof(IsBusy));
        }
        if (ShowSelectedMark != markBefore) Changed(nameof(ShowSelectedMark));
        if (isExpanded != expanded)
        {
            isExpanded = expanded;
            Changed(nameof(IsExpanded));
        }
    }

    internal void SetLines(IReadOnlyList<FilmSourceInspectLine> nextLines, string? selectedLineId,
        string? committingLineId, bool canClickLines)
    {
        bool sameIds = Lines.Count == nextLines.Count;
        for (int index = 0; sameIds && index < nextLines.Count; index++)
        {
            if (!string.Equals(Lines[index].Id, nextLines[index].Id, StringComparison.Ordinal) ||
                !string.Equals(Lines[index].Label, nextLines[index].Label, StringComparison.Ordinal))
                sameIds = false;
        }
        if (!sameIds)
        {
            Lines.Clear();
            foreach (var line in nextLines)
            {
                Lines.Add(new FilmSourceInlineLine(
                    Id, line.Id, line.Label, line.Provider,
                    line.IsPan, line.RequiresPanExpand, line.EpisodeCount));
            }
        }
        UpdateLineStates(selectedLineId, committingLineId, canClickLines);
    }

    internal void UpdateLineStates(string? selectedLineId, string? committingLineId, bool canClickLines)
    {
        foreach (var line in Lines)
        {
            line.IsSelected = isSelected && string.Equals(line.Id, selectedLineId, StringComparison.Ordinal);
            line.IsCommitting = string.Equals(line.Id, committingLineId, StringComparison.Ordinal);
            line.CanClick = canClickLines;
        }
    }

    internal void ClearLines()
    {
        if (Lines.Count > 0) Lines.Clear();
        if (isExpanded)
        {
            isExpanded = false;
            Changed(nameof(IsExpanded));
        }
    }
}

public sealed partial class FilmSourcePicker : UserControl, INotifyPropertyChanged
{
    private FilmPlaybackPage? page;
    private Guid? boundSessionId;
    private bool listening;
    private bool previousCanSearchMore;
    private bool previousDirectoryRefreshing;
    private CancellationTokenSource? pickerOperationCts;
    private string? probingSourceId;
    private string? committingSourceId;
    private string? expandedSourceId;
    private string? committingLineSourceId;
    private string? committingLineId;
    private readonly Dictionary<string, FilmSourceInspectResult> inspectCacheBySourceId = new(StringComparer.Ordinal);

    public FilmSourcePicker()
    {
        InitializeComponent();
        Loaded += (_, _) => Listen(true);
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            Listen(false);
            ResetTransientState(clearCache: true);
        };
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));

    public FilmPlaybackPage? Page => page;
    public ObservableCollection<FilmSourcePickerRow> Rows { get; } = [];
    public bool CanBrowse => page?.CanBrowseSources == true;
    public string TriggerLabel => page?.SelectedSource?.TriggerLabel is { Length: > 0 } trigger ? trigger
        : page?.SelectedSource?.Label is { Length: > 0 } label ? label
        : page?.SourcePlaceholder ?? "加载中…";
    public IReadOnlyList<FilmSelection> Options => page?.Sources ?? [];
    private bool HasVideoSiteRows => Rows.Any(row => row.Selection.Kind is "site" or "manual");
    public bool ShowPendingSources => !HasVideoSiteRows && page?.SourcesPending == true;
    public bool ShowLoadMore => !ShowPendingSources && page?.HasMoreCandidates == true;
    public bool IsLoadingMore => page?.SearchingMore == true;
    internal bool IsOpen => OptionsFlyout?.IsOpen == true;

    internal void Bind(FilmPlaybackPage? value)
    {
        if (ReferenceEquals(page, value)) return;
        if (listening && page is not null) page.PropertyChanged -= PageChanged;
        page = value;
        boundSessionId = value?.Snapshot?.SessionId;
        previousCanSearchMore = value?.CanSearchMore == true;
        previousDirectoryRefreshing = value?.Snapshot?.Directory.Refreshing == true;
        listening = false;
        ResetTransientState(clearCache: true);
        if (IsLoaded) Listen(true);
        Refresh();
    }

    private void Listen(bool attach)
    {
        if (attach == listening) return;
        if (page is not null)
        {
            if (attach) page.PropertyChanged += PageChanged;
            else page.PropertyChanged -= PageChanged;
        }
        listening = attach;
    }

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (page is not { } current || !ReferenceEquals(sender, current)) return;
        if (e.PropertyName is nameof(FilmPlaybackPage.Sources) or nameof(FilmPlaybackPage.SelectedSource)
            or nameof(FilmPlaybackPage.SelectedLine)
            or nameof(FilmPlaybackPage.CanBrowseSources) or nameof(FilmPlaybackPage.HasMoreCandidates)
            or nameof(FilmPlaybackPage.SearchingMore) or nameof(FilmPlaybackPage.CanSearchMore)
            or nameof(FilmPlaybackPage.SourcePlaceholder) or nameof(FilmPlaybackPage.SourcesPending)
            or nameof(FilmPlaybackPage.NoSources) or "")
        {
            Refresh();
            bool canSearchMoreNow = current.CanSearchMore;
            if (!previousCanSearchMore && canSearchMoreNow && IsOpen &&
                (!HasVideoSiteRows || IsOptionListNearBottom()))
            {
                _ = AutoSearchMoreAsync(current);
            }
            previousCanSearchMore = canSearchMoreNow;
        }
    }

    private void Refresh()
    {
        SyncRows();
        Changed(nameof(Page));
        Changed(nameof(CanBrowse));
        Changed(nameof(TriggerLabel));
        Changed(nameof(Options));
        Changed(nameof(ShowPendingSources));
        Changed(nameof(ShowLoadMore));
        Changed(nameof(IsLoadingMore));
    }

    private void SyncRows()
    {
        Guid? sessionId = page?.Snapshot?.SessionId;
        bool refreshing = page?.Snapshot?.Directory.Refreshing == true;
        if (boundSessionId != sessionId)
        {
            boundSessionId = sessionId;
            ResetTransientState(clearCache: true);
        }
        else if (!previousDirectoryRefreshing && refreshing)
        {
            inspectCacheBySourceId.Clear();
        }
        previousDirectoryRefreshing = refreshing;

        var currentOptions = page?.Sources ?? [];
        var optionById = new Dictionary<string, FilmSelection>(currentOptions.Count, StringComparer.Ordinal);
        foreach (var option in currentOptions) optionById[option.Id] = option;

        foreach (string cachedId in inspectCacheBySourceId.Keys.ToArray())
        {
            if (!optionById.TryGetValue(cachedId, out var option) ||
                option.State is "error" or "loading")
            {
                inspectCacheBySourceId.Remove(cachedId);
            }
        }
        if (expandedSourceId is not null && !optionById.ContainsKey(expandedSourceId))
        {
            expandedSourceId = null;
        }

        for (int index = Rows.Count - 1; index >= 0; index--)
        {
            if (!optionById.ContainsKey(Rows[index].Id)) Rows.RemoveAt(index);
        }
        for (int index = 0; index < currentOptions.Count; index++)
        {
            var option = currentOptions[index];
            int existing = index;
            while (existing < Rows.Count && !string.Equals(Rows[existing].Id, option.Id, StringComparison.Ordinal))
                existing++;
            if (existing == Rows.Count)
            {
                Rows.Insert(index, new FilmSourcePickerRow(option));
            }
            else
            {
                if (existing != index) Rows.Move(existing, index);
                Rows[index].UpdateSelection(option);
            }
        }
        UpdateRowStates();
    }

    private void UpdateRowStates()
    {
        string? selectedSourceId = page?.SourceId;
        string? selectedLineId = page?.LineId;
        bool canClickLines = committingLineId is null && committingSourceId is null;
        foreach (var row in Rows)
        {
            bool selected = string.Equals(row.Id, selectedSourceId, StringComparison.Ordinal);
            bool busy = string.Equals(row.Id, probingSourceId, StringComparison.Ordinal) ||
                string.Equals(row.Id, committingSourceId, StringComparison.Ordinal);
            bool expanded = string.Equals(row.Id, expandedSourceId, StringComparison.Ordinal) && row.Lines.Count > 0;
            row.SetState(selected, busy, expanded);
            if (expanded)
            {
                string? rowCommittingLine = string.Equals(row.Id, committingLineSourceId, StringComparison.Ordinal)
                    ? committingLineId
                    : null;
                row.UpdateLineStates(selectedLineId, rowCommittingLine, canClickLines);
            }
            else if (row.Lines.Count > 0 && !string.Equals(row.Id, expandedSourceId, StringComparison.Ordinal))
            {
                row.ClearLines();
            }
        }
    }

    private CancellationTokenSource BeginPickerOperation()
    {
        CancelPickerOperation();
        var next = new CancellationTokenSource();
        pickerOperationCts = next;
        return next;
    }

    private void CancelPickerOperation()
    {
        var existing = pickerOperationCts;
        pickerOperationCts = null;
        if (existing is null) return;
        try { existing.Cancel(); }
        finally { existing.Dispose(); }
    }

    private void CollapseExpandedRow()
    {
        if (expandedSourceId is null) return;
        string previous = expandedSourceId;
        expandedSourceId = null;
        if (Rows.FirstOrDefault(r => string.Equals(r.Id, previous, StringComparison.Ordinal)) is { } row)
            row.ClearLines();
    }

    private void ExpandRow(string sourceId, IReadOnlyList<FilmSourceInspectLine> lines)
    {
        CollapseExpandedRow();
        if (Rows.FirstOrDefault(r => string.Equals(r.Id, sourceId, StringComparison.Ordinal)) is not { } row) return;
        expandedSourceId = sourceId;
        bool selected = string.Equals(row.Id, page?.SourceId, StringComparison.Ordinal);
        row.SetState(selected, busy: false, expanded: lines.Count > 0);
        row.SetLines(lines, page?.LineId, committingLineId: null, canClickLines: true);
    }

    private void ResetTransientState(bool clearCache)
    {
        CancelPickerOperation();
        probingSourceId = null;
        committingSourceId = null;
        committingLineSourceId = null;
        committingLineId = null;
        CollapseExpandedRow();
        if (clearCache) inspectCacheBySourceId.Clear();
        UpdateRowStates();
    }

    private bool IsOptionListNearBottom()
    {
        if (OptionList.ScrollHost is not { } scroll) return false;
        return scroll.ScrollableHeight <= 1 ||
            scroll.VerticalOffset + scroll.ViewportHeight >= scroll.ExtentHeight - 80;
    }

    private async Task AutoSearchMoreAsync(FilmPlaybackPage current)
    {
        if (!current.CanSearchMore) return;
        try { await current.SearchMoreSourcesAsync(manual: false); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (ReferenceEquals(page, current) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "搜索失败，请重试"));
        }
    }

    private void Flyout_Opened(object? sender, object e)
    {
        OptionsPanel.MinWidth = Math.Max(240, TriggerButton.ActualWidth);
        previousCanSearchMore = page?.CanSearchMore == true;
        SyncRows();
        Changed(nameof(IsOpen));
    }

    private void Flyout_Closed(object? sender, object e)
    {
        ResetTransientState(clearCache: true);
        Changed(nameof(IsOpen));
    }

    internal object BuildDebugState() => new
    {
        open = IsOpen,
        isOpen = IsOpen,
        triggerLabel = TriggerLabel,
        canBrowse = CanBrowse,
        optionCount = Options.Count,
        selectedId = page?.SelectedSource?.Id,
        selectedLineId = page?.LineId,
        sourcesPending = page?.SourcesPending == true,
        showPendingSources = ShowPendingSources,
        canLoadMore = ShowLoadMore,
        loadingMore = IsLoadingMore,
        probingSourceId,
        expandedSourceId,
        committingSourceId,
        committingLineSourceId,
        committingLineId,
        cachedSourceIds = inspectCacheBySourceId.Keys.OrderBy(id => id, StringComparer.Ordinal).ToArray(),
        rows = Rows.Select((row, index) => new
        {
            index,
            id = row.Id,
            label = row.Label,
            kind = row.Selection.Kind,
            state = row.Selection.State,
            error = row.Selection.Error,
            subtitle = row.Subtitle,
            isSelected = row.IsSelected,
            isProbing = string.Equals(row.Id, probingSourceId, StringComparison.Ordinal),
            isBusy = row.IsBusy,
            isExpanded = row.IsExpanded,
            inlineLines = (row.IsExpanded
                    ? (IEnumerable<FilmSourceInlineLine>)row.Lines
                    : Array.Empty<FilmSourceInlineLine>())
                .Select((line, lineIndex) => new
                {
                    index = lineIndex,
                    id = line.Id,
                    label = line.Label,
                    provider = line.Provider,
                    isPan = line.IsPan,
                    requiresPanExpand = line.RequiresPanExpand,
                    episodeCount = line.EpisodeCount,
                    isActive = line.IsSelected,
                    isSelected = line.IsSelected,
                    isCommitting = line.IsCommitting
                }).ToArray()
        }).ToArray()
    };

    internal bool SetDebugOpen(bool open)
    {
        if (open)
        {
            if (!CanBrowse) throw new InvalidOperationException("Film source picker is not currently browsable.");
            if (!IsOpen)
            {
                OptionsFlyout.ShowAt(TriggerButton);
                SyncRows();
            }
            return IsOpen;
        }
        if (IsOpen) OptionsFlyout.Hide();
        return IsOpen;
    }

    internal async Task<object> DebugClickRowAsync(string? sourceId, int? index, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!IsOpen) throw new InvalidOperationException("Source picker flyout is not open.");
        SyncRows();
        FilmSourcePickerRow? row = null;
        if (!string.IsNullOrWhiteSpace(sourceId))
        {
            string target = sourceId.Trim();
            row = Rows.FirstOrDefault(r => string.Equals(r.Id, target, StringComparison.Ordinal))
                ?? Rows.FirstOrDefault(r => string.Equals(r.Id, target, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(r.Label, target, StringComparison.OrdinalIgnoreCase));
            if (row is null) throw new KeyNotFoundException($"Source picker row not found: '{target}'.");
        }
        else if (index is int rowIndex)
        {
            if (rowIndex < 0 || rowIndex >= Rows.Count)
                throw new ArgumentOutOfRangeException(nameof(index), $"Source picker row index {rowIndex} is out of range (0..{Rows.Count - 1}).");
            row = Rows[rowIndex];
        }
        else
        {
            throw new ArgumentException("Specify 'sourceId', 'id', or 'index' to click a source picker row.");
        }
        await HandleRowHeaderClickAsync(row);
        return BuildDebugState();
    }

    internal async Task<object> DebugClickInlineLineAsync(string? sourceId, string? lineId, int? index, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!IsOpen) throw new InvalidOperationException("Source picker flyout is not open.");
        FilmSourcePickerRow? row;
        if (!string.IsNullOrWhiteSpace(sourceId))
        {
            string target = sourceId.Trim();
            row = Rows.FirstOrDefault(r => string.Equals(r.Id, target, StringComparison.Ordinal))
                ?? Rows.FirstOrDefault(r => string.Equals(r.Id, target, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(r.Label, target, StringComparison.OrdinalIgnoreCase));
            if (row is null) throw new KeyNotFoundException($"Source picker row not found: '{target}'.");
        }
        else
        {
            row = expandedSourceId is { Length: > 0 } expandedId
                ? Rows.FirstOrDefault(r => string.Equals(r.Id, expandedId, StringComparison.Ordinal))
                : null;
        }
        if (row is not { IsExpanded: true, Lines.Count: > 0 })
            throw new InvalidOperationException("No expanded source row with inline lines.");

        FilmSourceInlineLine? line = null;
        if (!string.IsNullOrWhiteSpace(lineId))
        {
            string target = lineId.Trim();
            line = row.Lines.FirstOrDefault(l => string.Equals(l.Id, target, StringComparison.Ordinal))
                ?? row.Lines.FirstOrDefault(l => string.Equals(l.Id, target, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(l.Label, target, StringComparison.OrdinalIgnoreCase));
            if (line is null) throw new KeyNotFoundException($"Inline line not found: '{target}'.");
        }
        else if (index is int lineIndex)
        {
            if (lineIndex < 0 || lineIndex >= row.Lines.Count)
                throw new ArgumentOutOfRangeException(nameof(index), $"Inline line index {lineIndex} is out of range (0..{row.Lines.Count - 1}).");
            line = row.Lines[lineIndex];
        }
        else
        {
            throw new ArgumentException("Specify 'lineId', 'id', or 'index' to click an inline line.");
        }
        await HandleLinePillClickAsync(line);
        return BuildDebugState();
    }

    private async void RowHeader_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: FilmSourcePickerRow row }) return;
        await HandleRowHeaderClickAsync(row);
    }

    private async Task HandleRowHeaderClickAsync(FilmSourcePickerRow row)
    {
        if (page is not { } current) return;
        var selection = row.Selection;
        bool isSiteOrManual = selection.Kind is "site" or "manual";

        if (!isSiteOrManual)
        {
            var cts = BeginPickerOperation();
            CollapseExpandedRow();
            probingSourceId = null;
            committingLineSourceId = null;
            committingLineId = null;
            committingSourceId = selection.Id;
            UpdateRowStates();
            try
            {
                await current.BrowseSourceAsync(selection, lineId: null, token: cts.Token);
                if (!cts.IsCancellationRequested && ReferenceEquals(page, current) && IsOpen)
                    OptionsFlyout.Hide();
            }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                if (!cts.IsCancellationRequested && ReferenceEquals(page, current) && !FilmPlaybackError.IsCancelled(error))
                    NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "来源加载失败"));
            }
            finally
            {
                if (ReferenceEquals(pickerOperationCts, cts))
                {
                    committingSourceId = null;
                    UpdateRowStates();
                }
            }
            return;
        }

        if (string.Equals(expandedSourceId, selection.Id, StringComparison.Ordinal))
        {
            if (committingLineId is not null || committingSourceId is not null) return;
            CancelPickerOperation();
            CollapseExpandedRow();
            UpdateRowStates();
            return;
        }

        CancelPickerOperation();
        CollapseExpandedRow();
        probingSourceId = null;
        committingSourceId = null;
        committingLineSourceId = null;
        committingLineId = null;

        if (inspectCacheBySourceId.TryGetValue(selection.Id, out var cached) &&
            cached.AutoSelectLineId is null && cached.Lines.Count > 0)
        {
            ExpandRow(selection.Id, cached.Lines);
            UpdateRowStates();
            return;
        }

        var inspectCts = BeginPickerOperation();
        probingSourceId = selection.Id;
        UpdateRowStates();
        try
        {
            var result = await current.InspectSourceAsync(selection, refresh: false, token: inspectCts.Token);
            if (inspectCts.IsCancellationRequested || !ReferenceEquals(page, current) || !IsOpen) return;
            probingSourceId = null;

            if (result.Lines.Count == 0)
            {
                UpdateRowStates();
                NoticeOutlet.Post(this, "该站点暂无可用线路");
                return;
            }

            if (result.AutoSelectLineId is { Length: > 0 } autoLineId)
            {
                committingSourceId = selection.Id;
                UpdateRowStates();
                await current.BrowseSourceAsync(selection, lineId: autoLineId, token: inspectCts.Token);
                if (!inspectCts.IsCancellationRequested && ReferenceEquals(page, current) && IsOpen)
                    OptionsFlyout.Hide();
                return;
            }

            inspectCacheBySourceId[selection.Id] = result;
            ExpandRow(selection.Id, result.Lines);
            UpdateRowStates();
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (!inspectCts.IsCancellationRequested && ReferenceEquals(page, current) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "来源加载失败"));
        }
        finally
        {
            if (ReferenceEquals(pickerOperationCts, inspectCts))
            {
                probingSourceId = null;
                committingSourceId = null;
                UpdateRowStates();
            }
        }
    }

    private async void LinePill_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: FilmSourceInlineLine line }) return;
        await HandleLinePillClickAsync(line);
    }

    private async Task HandleLinePillClickAsync(FilmSourceInlineLine line)
    {
        if (page is not { } current) return;
        if (committingLineId is not null || committingSourceId is not null) return;
        var row = Rows.FirstOrDefault(r => string.Equals(r.Id, line.SourceId, StringComparison.Ordinal));
        if (row is null) return;

        var cts = BeginPickerOperation();
        probingSourceId = null;
        committingSourceId = null;
        committingLineSourceId = line.SourceId;
        committingLineId = line.Id;
        UpdateRowStates();
        try
        {
            await current.BrowseSourceAsync(row.Selection, lineId: line.Id, token: cts.Token);
            if (!cts.IsCancellationRequested && ReferenceEquals(page, current) && IsOpen)
                OptionsFlyout.Hide();
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (!cts.IsCancellationRequested && ReferenceEquals(page, current) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "线路加载失败"));
        }
        finally
        {
            if (ReferenceEquals(pickerOperationCts, cts))
            {
                committingLineSourceId = null;
                committingLineId = null;
                UpdateRowStates();
            }
        }
    }

    private async void LoadMore_Click(object sender, RoutedEventArgs e)
    {
        if (page is not { } current || !current.CanSearchMore) return;
        try { await current.SearchMoreSourcesAsync(); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (ReferenceEquals(page, current) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "搜索失败，请重试"));
        }
    }
}
