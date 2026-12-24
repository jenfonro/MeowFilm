using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed class NovelSwitchCandidateItem : INotifyPropertyChanged
{
    private NovelBook book;
    private string sourceName;
    private bool isCurrent;

    public NovelBook Book => book;
    public string SourceName => sourceName;
    public Visibility CurrentBadgeVisibility => isCurrent ? Visibility.Visible : Visibility.Collapsed;
    public string BookSummary => string.Join(" · ", new[] { book.Name, book.Author, book.LatestChapterTitle }.Where(s => s.Length > 0));

    public event PropertyChangedEventHandler? PropertyChanged;

    public NovelSwitchCandidateItem(NovelBook book, string sourceName, bool isCurrent)
    {
        this.book = book;
        this.sourceName = sourceName;
        this.isCurrent = isCurrent;
    }

    internal void Update(NovelBook nextBook, string nextSourceName, bool nextIsCurrent)
    {
        bool bookChanged = !book.ContentEquals(nextBook);
        bool sourceChanged = sourceName != nextSourceName;
        bool currentChanged = isCurrent != nextIsCurrent;
        if (!bookChanged && !sourceChanged && !currentChanged) return;
        book = nextBook;
        sourceName = nextSourceName;
        isCurrent = nextIsCurrent;
        if (sourceChanged) PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(SourceName)));
        if (currentChanged) PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CurrentBadgeVisibility)));
        if (bookChanged) PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(BookSummary)));
    }
}

public sealed partial class NovelSwitchSourceDialogView : UserControl
{
    private readonly NovelCapability module;
    private readonly NovelBookSession session;
    private readonly NovelSearchConsumer consumer;
    private readonly CancellationToken dialogToken;
    private readonly ObservableCollection<NovelSwitchCandidateItem> candidates = [];
    private readonly Dictionary<string, NovelSwitchCandidateItem> candidateLookup = new(StringComparer.Ordinal);
    private Task? activeSwitch;
    private bool switching, switched;

    private NovelSwitchSourceDialogView(
        NovelCapability module,
        NovelBookSession session,
        NovelSearchConsumer consumer,
        CancellationToken dialogToken)
    {
        this.module = module;
        this.session = session;
        this.consumer = consumer;
        this.dialogToken = dialogToken;
        InitializeComponent();

        GroupBox.ItemsSource = module.Sources.Sources
            .SelectMany(s => NovelGroups.Split(s.Group))
            .Distinct(StringComparer.CurrentCulture)
            .Order(StringComparer.CurrentCulture)
            .Prepend("全部分组")
            .ToArray();
        GroupBox.SelectedIndex = 0;
        CandidateList.ItemsSource = candidates;
        consumer.Changed += Search_Changed;
        Unloaded += (_, _) => { if (!IsLoaded) consumer.Changed -= Search_Changed; };
    }

    internal static async Task<bool> ShowAsync(
        FrameworkElement owner,
        NovelCapability module,
        NovelBookSession session,
        CancellationToken token, Action? onOpened = null)
    {
        token.ThrowIfCancellationRequested();
        var consumer = await module.AcquireSearchAsync(session.Book.Name, token);
        using var cancel = CancellationTokenSource.CreateLinkedTokenSource(token);
        var dialog = new NovelSwitchSourceDialogView(module, session, consumer, cancel.Token);
        try
        {
            await DesktopModalHost.ShowSurfaceAsync(
                owner,
                dialog,
                dismissOnOutside: true,
                onOpened: () => { consumer.SetActive(true); dialog.CandidateList.Focus(FocusState.Programmatic); dialog.RefreshCandidates(); onOpened?.Invoke(); },
                cancellationToken: cancel.Token,
                onCloseRequested: () => { if (!dialog.switching) DesktopModalHost.CloseFor(owner, dialog); });
            return dialog.switched && !token.IsCancellationRequested;
        }
        finally
        {
            consumer.SetActive(false);
            consumer.Dispose();
            cancel.Cancel();
            if (dialog.activeSwitch is { } running)
            {
                try { await running; }
                catch (OperationCanceledException) { }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "switch_source", "switch.drain_error", error: error); }
            }

        }
    }

    private void Search_Changed(object? sender, EventArgs e) => RefreshCandidates();

    private void GroupBox_SelectionChanged(object sender, SelectionChangedEventArgs e) => RefreshCandidates();

    private void RefreshCandidates() => module.RunUi(_ => RefreshCandidatesAsync(dialogToken));

    private async Task RefreshCandidatesAsync(CancellationToken ct)
    {
        var snapshot = consumer.Snapshot;
        var targetBook = session.Book;
        var cached = await module.Library.ReadCandidateCacheAsync(session.Entry.IdentityKey, module.Sources.Sources, ct);
        var candidateInput = snapshot.Candidates.Concat(cached).DistinctBy(book => book.SourceIdentity).ToArray();
        var match = await module.Rules.SourceCandidatesAsync(candidateInput, targetBook, ct);
        var matchedKeys = match.Candidates.Where(candidate => candidate.SameBook)
            .Select(candidate => candidate.InstallationId + "\n" + candidate.BookUrl).ToHashSet(StringComparer.Ordinal);
        string? filterGroup = GroupBox.SelectedIndex > 0 ? GroupBox.SelectedItem as string : null;
        var selectedIdentity = (CandidateList.SelectedItem as NovelSwitchCandidateItem)?.Book.SourceIdentity;
        var sourceById = module.Sources.Sources.ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        var list = candidateInput
            .Where(book => sourceById.TryGetValue(book.InstallationId, out var source) && source.Enabled && matchedKeys.Contains(book.SourceIdentity) &&
                (filterGroup is null || NovelGroups.Split(source.Group).Contains(filterGroup)))
            .Select(book => (Source: sourceById[book.InstallationId], Book: book))
            .OrderBy(item => item.Source.Order).ToArray();

        if (!ReferenceEquals(snapshot, consumer.Snapshot) || !consumer.IsActive || session.Book.SourceIdentity != targetBook.SourceIdentity || session.Book.Revision != targetBook.Revision ||
            filterGroup != (GroupBox.SelectedIndex > 0 ? GroupBox.SelectedItem as string : null)) return;
        string currentSourceId = session.Book.InstallationId;
        NovelPresentation.SyncKeyed(
            candidates,
            candidateLookup,
            list,
            entry => entry.Book.SourceIdentity,
            item => item.Book.SourceIdentity,
            entry => new NovelSwitchCandidateItem(entry.Book, entry.Source.Name, entry.Book.InstallationId == currentSourceId),
            (item, entry) => item.Update(entry.Book, entry.Source.Name, entry.Book.InstallationId == currentSourceId));

        if (selectedIdentity is not null && candidateLookup.TryGetValue(selectedIdentity, out var restore) &&
            !ReferenceEquals(CandidateList.SelectedItem, restore))
            CandidateList.SelectedItem = restore;
        UpdateActions();
    }

    private void CandidateList_SelectionChanged(object sender, SelectionChangedEventArgs e) => UpdateActions();

    private void UpdateActions()
    {
        SwitchButton.IsEnabled = !switching && CandidateList.SelectedItem is NovelSwitchCandidateItem;
        CancelButton.IsEnabled = !switching;
        CloseButton.IsEnabled = !switching;
        RefreshButton.IsEnabled = !switching;
        LoadMoreButton.IsEnabled = !switching && consumer.CanLoadMore;
        GroupBox.IsEnabled = !switching;
    }

    private void Refresh_Click(object sender, RoutedEventArgs e) =>
        module.RunUi(consumer.RefreshAsync);

    private void LoadMore_Click(object sender, RoutedEventArgs e) =>
        module.RunUi(consumer.LoadMoreAsync);

    private async void Switch_Click(object sender, RoutedEventArgs e)
    {
        if (switching || CandidateList.SelectedItem is not NovelSwitchCandidateItem item) return;
        var task = SwitchCoreAsync(item);
        activeSwitch = task;
        await task;
    }

    private async Task SwitchCoreAsync(NovelSwitchCandidateItem item)
    {
        switching = true;
        UpdateActions();
        var previousConfirm = session.ConfirmUnknownSourceAsync;
        session.ConfirmUnknownSourceAsync = async (current, candidate, ct) =>
        {
            var confirm = new DesktopDialogRequest
            {
                Title = "确认换源",
                Message = $"切换至《{candidate.Name}》 · {(candidate.Author.Length == 0 ? "作者未知" : candidate.Author)}？",
                PrimaryButtonText = "切换",
                CloseButtonText = "取消",
                DefaultButton = DesktopDialogDefaultButton.Primary
            };
            return await DesktopModalHost.ShowDialogAsync(this, confirm, ct, stack: true) == DesktopDialogResult.Primary;
        };
        try
        {
            await session.SwitchSourceAsync(item.Book, dialogToken);
            switched = true;
            DesktopModalHost.CloseFor(this, this);
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            MeowFilm.Desktop.NoticeOutlet.Post(this, error is InvalidDataException ? error.Message : "切换书源失败，请重试");
        }
        finally
        {
            session.ConfirmUnknownSourceAsync = previousConfirm;
            switching = false;
            UpdateActions();
        }
    }

    private void Cancel_Click(object sender, RoutedEventArgs e)
    {
        if (!switching) DesktopModalHost.CloseFor(this, this);
    }
}
