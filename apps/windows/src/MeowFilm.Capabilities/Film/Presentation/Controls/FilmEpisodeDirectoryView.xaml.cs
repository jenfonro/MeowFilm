using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Capabilities;

public sealed partial class FilmEpisodeDirectoryView : UserControl
{
    public FilmPlaybackPage Page { get; private set; }
    public FilmEpisodeDirectory Directory { get; }
    internal FilmListView EpisodeListControl => EpisodeList;

    internal event Action<FilmEpisodeItem>? EpisodeActivated;
    internal event Action<FilmCandidateItem>? CandidateActivated;
    internal event Action? ToggleCurrentPlaybackRequested;
    internal event Action<int?>? VisibleEpisodeNumberChanged;
    private ScrollViewer? episodeScrollHost;
    private ScrollViewer? attachedShelfScrollHost;
    private FilmEpisodeRange? programmaticTargetRange;
    private int? lastReportedVisibleEpisodeNumber;
    private string activeScope = "";
    private string activeEpisodeIdentity = "";
    private string activeEpisodeSlot = "";

    internal FilmEpisodeDirectoryView(FilmPlaybackPage page, FilmEpisodeDirectory directory)
    {
        Page = page;
        Directory = directory;
        InitializeComponent();
        EpisodeList.ScrollHostChanged += OnEpisodeScrollHostChanged;
        object EpisodeKey(object item) => (directory, ((FilmEpisodeItem)item).SlotId);
        EpisodeShelf.SetArtworkItemKeySelector(EpisodeKey);
        EpisodeShelf.SetArtworkItemResourcesSelector(item =>
        {
            var episode = (FilmEpisodeItem)item;
            return ArtworkItemResource.Cover(episode.ImageCandidates, episode.ArtworkIdentity);
        });
        ArtworkItemsScope.SetItemKeySelector(EpisodeList, EpisodeKey);
        ArtworkItemsScope.SetItemResourcesSelector(EpisodeList, item =>
        {
            var episode = (FilmEpisodeItem)item;
            return ArtworkItemResource.Cover(episode.ImageCandidates, episode.ArtworkIdentity);
        });
        Directory.PropertyChanged += Directory_PropertyChanged;
        EpisodeList.RegisterPropertyChangedCallback(VisibilityProperty, (_, _) =>
        {
            SyncShelfScrollHostAttachment();
            SyncActiveEpisode(force: true);
            ReportCurrentVisibleEpisode();
        });
        EpisodeShelf.RegisterPropertyChangedCallback(VisibilityProperty, (_, _) =>
        {
            SyncShelfScrollHostAttachment();
            SyncActiveEpisode(force: true);
            ReportCurrentVisibleEpisode();
        });
        EpisodeShelf.SizeChanged += OnEpisodeViewSizeChanged;
        EpisodeList.SizeChanged += OnEpisodeViewSizeChanged;
        EpisodeShelf.HorizontalOffsetCommitted += OnShelfHorizontalOffsetCommitted;
        EpisodeShelf.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => programmaticTargetRange = null), true);
        EpisodeShelf.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler((_, _) => programmaticTargetRange = null), true);
        EpisodeList.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => programmaticTargetRange = null), true);
        EpisodeList.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler((_, _) => programmaticTargetRange = null), true);
        LayoutUpdated += (_, _) => SyncShelfScrollHostAttachment();
        Loaded += (_, _) =>
        {
            SyncShelfScrollHostAttachment();
            SyncActiveEpisode();
            ReportCurrentVisibleEpisode();
        };
        Unloaded += (_, _) =>
        {
            if (!IsLoaded) DetachShelfScrollHost();
        };
        SyncShelfScrollHostAttachment();
        SyncActiveEpisode();
    }

    private void SyncShelfScrollHostAttachment()
    {
        var host = IsLoaded ? EpisodeShelf.ScrollHost : null;
        if (ReferenceEquals(attachedShelfScrollHost, host)) return;
        if (attachedShelfScrollHost is not null)
            attachedShelfScrollHost.ViewChanged -= ShelfScroll_ViewChanged;
        attachedShelfScrollHost = host;
        if (attachedShelfScrollHost is not null)
            attachedShelfScrollHost.ViewChanged += ShelfScroll_ViewChanged;
    }

    private void DetachShelfScrollHost()
    {
        if (attachedShelfScrollHost is null) return;
        attachedShelfScrollHost.ViewChanged -= ShelfScroll_ViewChanged;
        attachedShelfScrollHost = null;
    }

    private void OnEpisodeViewSizeChanged(object sender, SizeChangedEventArgs e)
    {
        SyncShelfScrollHostAttachment();
        if (e.PreviousSize.Width != e.NewSize.Width && e.NewSize.Width > 0)
        {
            SyncActiveEpisode(force: true);
            ReportCurrentVisibleEpisode();
        }
    }

    private void Directory_PropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(FilmEpisodeDirectory.Episodes) or "")
        {
            lastReportedVisibleEpisodeNumber = null;
            programmaticTargetRange = null;
            SyncShelfScrollHostAttachment();
            SyncActiveEpisode();
            ReportCurrentVisibleEpisode();
        }
    }

    private void OnEpisodeScrollHostChanged(object? sender, EventArgs e)
    {
        var scroll = EpisodeList.ScrollHost;
        if (ReferenceEquals(episodeScrollHost, scroll)) return;
        if (episodeScrollHost is not null) episodeScrollHost.ViewChanged -= EpisodeScroll_ViewChanged;
        episodeScrollHost = scroll;
        if (scroll is null) return;
        scroll.ViewChanged += EpisodeScroll_ViewChanged;
        if (scroll.IsLoaded)
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                if (ReferenceEquals(episodeScrollHost, scroll))
                {
                    scroll.ChangeView(null, Directory.VerticalOffset, null, true);
                    SyncActiveEpisode(force: true);
                }
            });
        }
        else
        {
            RoutedEventHandler? onLoaded = null;
            onLoaded = (_, _) =>
            {
                scroll.Loaded -= onLoaded;
                if (ReferenceEquals(episodeScrollHost, scroll))
                {
                    scroll.ChangeView(null, Directory.VerticalOffset, null, true);
                    SyncActiveEpisode(force: true);
                }
            };
            scroll.Loaded += onLoaded;
        }
    }

    private void EpisodeScroll_ViewChanged(object? s, ScrollViewerViewChangedEventArgs e)
    {
        if (s is ScrollViewer sv)
        {
            Directory.VerticalOffset = sv.VerticalOffset;
        }
        if (!DesktopVisual.IsVisible(EpisodeList) || Directory.Episodes.Count == 0) return;
        if (!e.IsIntermediate) programmaticTargetRange = null;
        ReportListVisibleEpisode();
    }

    private void ShelfScroll_ViewChanged(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        if (!DesktopVisual.IsVisible(EpisodeShelf) || Directory.Episodes.Count == 0) return;
        if (!e.IsIntermediate) programmaticTargetRange = null;
        ReportShelfVisibleEpisode(sender is ScrollViewer sv ? sv.HorizontalOffset : EpisodeShelf.PresentedOffset);
    }

    private void OnShelfHorizontalOffsetCommitted(object? sender, double offset)
    {
        SyncShelfScrollHostAttachment();
        programmaticTargetRange = null;
        if (!DesktopVisual.IsVisible(EpisodeShelf) || Directory.Episodes.Count == 0) return;
        ReportShelfVisibleEpisode(offset);
    }

    private void ReportCurrentVisibleEpisode()
    {
        if (Directory.Episodes.Count == 0) return;
        if (DesktopVisual.IsVisible(EpisodeShelf))
            ReportShelfVisibleEpisode(attachedShelfScrollHost?.HorizontalOffset ?? EpisodeShelf.PresentedOffset);
        else if (DesktopVisual.IsVisible(EpisodeList))
            ReportListVisibleEpisode();
    }

    private void ReportShelfVisibleEpisode(double offset)
    {
        int count = Directory.Episodes.Count;
        if (count == 0) return;
        double cardWidth = EpisodeShelf.CardWidth;
        if (cardWidth <= 0) return;
        int anchorIndex = Math.Clamp((int)Math.Floor((offset + cardWidth * 0.35) / cardWidth), 0, count - 1);
        ReportVisibleEpisodeIndex(anchorIndex);
    }

    private void ReportListVisibleEpisode()
    {
        int count = Directory.Episodes.Count;
        if (count == 0) return;
        if (EpisodeList.ItemsPanelRoot is ItemsStackPanel panel && panel.FirstVisibleIndex >= 0)
        {
            int index = Math.Clamp(panel.FirstVisibleIndex, 0, count - 1);
            ReportVisibleEpisodeIndex(index);
        }
    }

    private void ReportVisibleEpisodeIndex(int index)
    {
        int count = Directory.Episodes.Count;
        if (index < 0 || index >= count) return;
        int? number = Directory.Episodes[index].Number;
        if (number is null)
        {
            for (int i = index; i < count; i++)
            {
                if (Directory.Episodes[i].Number is int next) { number = next; break; }
            }
        }
        if (number is not int episodeNumber) return;
        if (programmaticTargetRange is { } target)
        {
            if (episodeNumber >= target.Start && episodeNumber <= target.End)
                programmaticTargetRange = null;
            else
                return;
        }
        if (lastReportedVisibleEpisodeNumber == episodeNumber) return;
        lastReportedVisibleEpisodeNumber = episodeNumber;
        VisibleEpisodeNumberChanged?.Invoke(episodeNumber);
    }

    internal void BindPage(FilmPlaybackPage page)
    {
        if (ReferenceEquals(Page, page)) return;
        Page = page;
        activeScope = "";
        activeEpisodeIdentity = "";
        lastReportedVisibleEpisodeNumber = null;
        programmaticTargetRange = null;
        Bindings.Update();
        SyncShelfScrollHostAttachment();
        SyncActiveEpisode();
    }

    internal void SyncActiveEpisode(bool force = false)
    {
        string scope = Page.NavigationIdentity;
        var selected = Directory.Episodes.FirstOrDefault(item => item.IsSelected);
        string identity = selected?.Identity ?? "";
        string slot = selected is null ? "" : selected.SlotId.ToString("N");
        if (!force && scope == activeScope && identity == activeEpisodeIdentity && slot == activeEpisodeSlot) return;
        bool shelfReady = DesktopVisual.IsVisible(EpisodeShelf) && EpisodeShelf.ActualWidth > 0;
        bool listReady = DesktopVisual.IsVisible(EpisodeList) && EpisodeList.ActualWidth > 0;
        if (selected is not null && !shelfReady && !listReady) return;
        string previousScope = activeScope;
        activeScope = scope;
        activeEpisodeIdentity = identity;
        activeEpisodeSlot = slot;
        if (selected is null) return;
        int index = Directory.Episodes.ToList().IndexOf(selected);
        if (index < 0) return;
        if (shelfReady) EpisodeShelf.ScrollToItemPage(index, animate: previousScope.Length > 0 && scope == previousScope);
        if (listReady) EpisodeList.ScrollIntoView(selected, ScrollIntoViewAlignment.Leading);
    }

    internal void ScrollToEpisodeRange(FilmEpisodeRange range)
    {
        programmaticTargetRange = range;
        lastReportedVisibleEpisodeNumber = null;
        ScrollToEpisodeIndex(range.TargetIndex);
    }

    internal object BuildDebugScrollState()
    {
        SyncShelfScrollHostAttachment();
        bool listMode = DesktopVisual.IsVisible(EpisodeList);
        bool shelfMode = DesktopVisual.IsVisible(EpisodeShelf);
        int? firstVisibleIndex = listMode && EpisodeList.ItemsPanelRoot is ItemsStackPanel panel && panel.FirstVisibleIndex >= 0
            ? panel.FirstVisibleIndex
            : null;
        return new
        {
            layout = listMode ? "list" : shelfMode ? "horizontal" : "none",
            horizontalOffset = Math.Round(attachedShelfScrollHost?.HorizontalOffset ?? EpisodeShelf.PresentedOffset, 2),
            maximumHorizontalOffset = Math.Round(EpisodeShelf.MaximumOffset, 2),
            cardWidth = Math.Round(EpisodeShelf.CardWidth, 2),
            shelfScrollHostAttached = attachedShelfScrollHost is not null,
            verticalOffset = Math.Round(episodeScrollHost?.VerticalOffset ?? Directory.VerticalOffset, 2),
            firstVisibleIndex,
            lastReportedVisibleEpisodeNumber
        };
    }

    internal async Task<object> DebugScrollToAsync(int? episodeNumber, int? index, double? offset,
        bool? disableAnimation, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        SyncShelfScrollHostAttachment();
        int count = Directory.Episodes.Count;
        if (count == 0) throw new InvalidOperationException("Episode directory has no episodes.");

        int? targetIndex = null;
        if (episodeNumber is int epNum)
        {
            for (int i = 0; i < count; i++)
            {
                if (Directory.Episodes[i].Number == epNum)
                {
                    targetIndex = i;
                    break;
                }
            }
            if (targetIndex is null)
                throw new KeyNotFoundException($"Episode number {epNum} not found in current directory.");
        }
        else if (index is int idx)
        {
            if (idx < 0 || idx >= count)
                throw new ArgumentOutOfRangeException(nameof(index), $"Episode index {idx} is out of range (0..{count - 1}).");
            targetIndex = idx;
        }
        else if (offset is null)
        {
            throw new ArgumentException("Specify 'episodeNumber', 'index', or 'offset' to scroll episodes.");
        }

        programmaticTargetRange = null;
        bool instant = disableAnimation ?? true;

        if (DesktopVisual.IsVisible(EpisodeShelf))
        {
            var host = attachedShelfScrollHost ?? EpisodeShelf.ScrollHost
                ?? throw new InvalidOperationException("Episode shelf scroll host is not ready.");
            double maxScroll = Math.Max(0, host.ScrollableWidth);
            double pitch = EpisodeShelf.CardWidth > 0 ? EpisodeShelf.CardWidth : 204;
            double targetOffset = offset is double explicitOffset
                ? Math.Clamp(explicitOffset, 0, maxScroll)
                : Math.Clamp((targetIndex ?? 0) * pitch, 0, maxScroll);
            if (Math.Abs(host.HorizontalOffset - targetOffset) >= 0.5)
            {
                await WaitForScrollViewChangeAsync(host,
                    () => host.ChangeView(targetOffset, null, null, instant),
                    cancellationToken);
            }
            return BuildDebugScrollState();
        }

        if (DesktopVisual.IsVisible(EpisodeList))
        {
            var host = episodeScrollHost ?? EpisodeList.ScrollHost
                ?? throw new InvalidOperationException("Episode list scroll host is not ready.");
            if (offset is double explicitOffset)
            {
                double targetOffset = Math.Clamp(explicitOffset, 0, Math.Max(0, host.ScrollableHeight));
                if (Math.Abs(host.VerticalOffset - targetOffset) >= 0.5)
                {
                    await WaitForScrollViewChangeAsync(host,
                        () => host.ChangeView(null, targetOffset, null, instant),
                        cancellationToken);
                }
            }
            else if (targetIndex is int idx)
            {
                await WaitForScrollViewChangeAsync(host,
                    () => EpisodeList.ScrollIntoView(Directory.Episodes[idx], ScrollIntoViewAlignment.Leading),
                    cancellationToken);
            }
            return BuildDebugScrollState();
        }

        throw new InvalidOperationException("Episode directory is not currently visible.");
    }

    private static async Task WaitForScrollViewChangeAsync(ScrollViewer host, Action scrollAction,
        CancellationToken cancellationToken)
    {
        var settled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        void OnViewChanged(object? sender, ScrollViewerViewChangedEventArgs e)
        {
            if (!e.IsIntermediate) settled.TrySetResult();
        }
        host.ViewChanged += OnViewChanged;
        try
        {
            scrollAction();
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeout.CancelAfter(1200);
            using var reg = timeout.Token.Register(() => settled.TrySetResult());
            await settled.Task;
            cancellationToken.ThrowIfCancellationRequested();
        }
        finally
        {
            host.ViewChanged -= OnViewChanged;
        }
    }

    internal void ScrollToEpisodeIndex(int index)
    {
        if (index < 0 || index >= Directory.Episodes.Count) return;
        EpisodeShelf.ScrollToItemPage(index);
        EpisodeList.ScrollIntoView(Directory.Episodes[index], ScrollIntoViewAlignment.Leading);
    }

    private void Episode_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: FilmEpisodeItem episode }) return;
        if (episode.IsSelected)
        {
            ToggleCurrentPlaybackRequested?.Invoke();
            return;
        }
        EpisodeActivated?.Invoke(episode);
    }

    private void Candidate_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: FilmCandidateItem candidate })
            CandidateActivated?.Invoke(candidate);
    }
}
