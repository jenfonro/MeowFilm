using System.Collections.ObjectModel;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Search;
using MeowFilm.Desktop;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

public sealed record MusicDiscoveryKeyword(string Text)
{
    public string Text { get; } = Text;
}
public sealed record MusicDiscoverySong(SongRow Song, string ChartId)
{
    public SongRow Song { get; } = Song;
    public string ChartId { get; } = ChartId;

    public string Title => Song.Title;
    public string Artist => Song.Artist;
}
public sealed record MusicDiscoveryChart(string Id, string Name, string Creator, string Cover, MusicDiscoverySong[] Songs)
{
    public string Id { get; } = Id;
    public string Name { get; } = Name;
    public string Creator { get; } = Creator;
    public string Cover { get; } = Cover;
    public MusicDiscoverySong[] Songs { get; } = Songs;
 public string CountText => $"{Songs.Length} 首"; }
public sealed record MusicDiscoveryFailure(string Stage, string? ChartId, string Code)
{
    public string Stage { get; } = Stage;
    public string? ChartId { get; } = ChartId;
    public string Code { get; } = Code;
 public string Text => MusicCatalogDto.ErrorText(Code); }

/// <summary>Hot words, search history and charts; page visibility only controls new admissions.</summary>
public sealed class MusicDiscoveryController : MusicContentController
{
    private readonly NativeMusicSearchDiscovery discovery;
    private readonly MusicAccountOwner accounts;
    private readonly IMusicContentActions actions;
    private IDesktopSearchHistory? searchHistory;
    private Task? read;
    private bool loading;
    private MusicSearchDiscoverySnapshot? snapshot;
    public ObservableCollection<string> HotKeywords { get; } = [];
    public ObservableCollection<string> HistoryKeywords { get; } = [];
    public ObservableCollection<MusicDiscoveryKeyword> DiscoveryHot { get; } = [];
    public ObservableCollection<MusicDiscoveryKeyword> DiscoveryRecommended { get; } = [];
    public ObservableCollection<MusicDiscoveryChart> DiscoveryCharts { get; } = [];
    public ObservableCollection<MusicDiscoveryFailure> DiscoveryFailures { get; } = [];
    public bool CanUseDiscovery => IsActive;
    public bool CanRotateDiscovery => IsActive && snapshot is not null;
    public bool IsLoading => loading;
    public string DiscoveryStatus => Status;
    internal MusicDiscoveryController(NativeMusicSearchDiscovery discovery,
        MusicAccountOwner accounts, IMusicContentActions actions, OwnerDispatcher dispatcher) : base(dispatcher)
    {
        (this.discovery, this.accounts, this.actions) = (discovery, accounts, actions);
        accounts.SessionChanged += AccountChanged;
    }
    public void AttachSearchHistory(IDesktopSearchHistory history)
    {
        searchHistory = history;
        history.Changed += HistoryChanged;
    }
    public async Task ActivateAsync()
    {
        Activate();
        ApplyHistory();
        if (snapshot is not null) Publish(snapshot);
        else await LoadAsync(false);
    }
    public Task RefreshDiscoveryAsync() => LoadAsync(true);
    private Task LoadAsync(bool refresh)
    {
        if (read is { IsCompleted: false }) return read;
        return read = TrackAsync(async () =>
        {
            await Task.Yield(); loading = true; NotifyAll();
            try
            {
                var session = await accounts.AcquireAsync("wy");
                var value = await discovery.ReadAsync(refresh);
                if (session is not null && !accounts.IsCurrent(session)) return;
                snapshot = value;
                if (IsActive) Publish(value);
            }
            finally { loading = false; NotifyAll(); }
        });
    }
    private void Publish(MusicSearchDiscoverySnapshot value)
    {
        Reconcile(HotKeywords, value.Hot.Select(word => word.Keyword).ToArray(), word => word);
        Reconcile(DiscoveryHot, value.Hot.Select(word => new MusicDiscoveryKeyword(word.Keyword)).ToArray(), word => word.Text);
        Reconcile(DiscoveryRecommended, value.Recommended.Select(word => new MusicDiscoveryKeyword(word)).ToArray(), word => word.Text);
        var charts = value.Charts.Select(chart => new MusicDiscoveryChart(chart.Id, chart.Name, chart.Creator, chart.Cover,
            chart.Songs.Select(song => new MusicDiscoverySong(SongRow.Read(song), chart.Id)).ToArray())).ToArray();
        Reconcile(DiscoveryCharts, charts, chart => chart.Id);
        Reconcile(DiscoveryFailures, value.Failures.Select(failure => new MusicDiscoveryFailure(failure.Stage, failure.ChartId, failure.Code)).ToArray(), failure => (failure.Stage, failure.ChartId));
        NotifyAll();
    }
    private void ApplyHistory()
    {
        IReadOnlyList<DesktopSearchHistoryItem> historyItems = searchHistory?.Items ?? [];
        Reconcile(HistoryKeywords, historyItems.Select(item => item.Query).Distinct(StringComparer.Ordinal).ToArray(), word => word);
    }
    private void HistoryChanged(object? sender, EventArgs args) => _ = Dispatcher.EnqueueAsync(ApplyHistory);
    private void AccountChanged(string platform) => _ = Dispatcher.EnqueueAsync(async () =>
    {
        if (platform != "wy") return;
        snapshot = null;
        discovery.Invalidate(platform);
        if (IsActive) await LoadAsync(true);
    });
    public Task RotateDiscoveryAsync()
    { if (CanRotateDiscovery) { snapshot = discovery.Rotate(); Publish(snapshot); } return Task.CompletedTask; }
    public Task SearchKeywordAsync(string word) => actions.SearchAsync(word);
    public Task SearchDiscoveryKeywordAsync(MusicDiscoveryKeyword word) => actions.SearchAsync(word.Text);
    public Task OpenDiscoveryChartAsync(MusicDiscoveryChart chart) => actions.OpenAsync(MusicCatalogDispatcher.Target("playlist", "wy", chart.Name, new(Id: chart.Id))
        with { Artwork = chart.Cover, Subtitle = chart.Creator });
    public Task UseDiscoverySongAsync(MusicDiscoverySong song, bool play) => TrackAsync(() =>
    {
        var chart = DiscoveryCharts.First(chart => chart.Id == song.ChartId);
        var context = MusicPlayContextRecord.Empty with { SourcePlatform = "wy", SourceId = chart.Id, SourceType = "playlist", SourceTitle = chart.Name };
        return play ? actions.PlayAsync(chart.Songs.Select(row => row.Song.Record).ToArray(), Array.IndexOf(chart.Songs, song), context)
            : actions.AppendAsync([song.Song.Record], context);
    });
    internal void PublishDiscoveryError(Exception error) => ReportUiError(error);
    public override async ValueTask DisposeAsync()
    { searchHistory?.Changed -= HistoryChanged; accounts.SessionChanged -= AccountChanged; await base.DisposeAsync(); }
}
