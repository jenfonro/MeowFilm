using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using MeowFilm.Capabilities.Library;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Playback and navigation intents implemented by the composition root.</summary>
internal interface IMusicContentActions
{
    MusicCatalogPlaybackState CatalogPlayback { get; }
    Task PlayAsync(IReadOnlyList<MusicSongRecord> songs, int index, MusicPlayContextRecord? context = null,
        MusicQueueSourceRecord? source = null, bool searchDirect = false);
    /// <summary>Append songs to the queue tail unless next requests insertion after the selected occurrence.</summary>
    Task AppendAsync(IReadOnlyList<MusicSongRecord> songs, MusicPlayContextRecord? context = null, bool next = true);
    /// <summary>Restore queue occurrences, contexts and traversal state, stop owned playback and reveal the queue.</summary>
    Task RestoreQueueAsync(MusicHistoryPlaylistRecord archive);
    /// <summary>Select and grant local audio files; an ordinary user cancellation returns an empty list.</summary>
    Task<IReadOnlyList<MusicSongRecord>> SelectLocalSongsAsync();
    Task RecommendAsync(CatalogTarget target, MusicCatalogCard? card = null);
    Task OpenAsync(CatalogTarget target);
    Task NavigateAsync(string route);
    Task SearchAsync(string query, string tab = "overview");
}

/// <summary>Account-owned VIP reads and confirmed sign operation, adapted at composition.</summary>
internal interface IMusicVipActions
{
    Task<MusicVipPageSnapshot> ReadAsync();
    Task<MusicVipPageSnapshot> SignAsync(MusicVipPageSnapshot snapshot);
}

/// <summary>Owner-thread presentation state; short reads belong to their semantic flight until settled.</summary>
public abstract class MusicContentController : INotifyPropertyChanged, IAsyncDisposable
{
    protected readonly OwnerDispatcher Dispatcher;
    private readonly HashSet<Task> work = [];
    private bool closed;
    public bool IsActive { get; private set; }
    public string Status { get; private set; } = "";
    public bool CanEdit => !closed;
    public event PropertyChangedEventHandler? PropertyChanged;

    protected MusicContentController(OwnerDispatcher dispatcher) => Dispatcher = dispatcher;
    protected void Changed([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new(name));
    protected void NotifyAll() => Changed("");
    private static readonly ConditionalWeakTable<Exception, object> ReportedErrors = new();
    public void ReportUiError(Exception error)
    {
        if (error is OperationCanceledException || !ReportedErrors.TryAdd(error, new object())) return;
        Status = MusicErrors.ErrorText(error);
        Changed(nameof(Status));
    }
    protected void ReportUiError(Exception error, string context)
    {
        if (error is OperationCanceledException) return;
        Status = context + MusicErrors.ErrorText(error);
        Changed(nameof(Status));
    }
    protected void ClearStatus() { if (Status.Length == 0) return; Status = ""; Changed(nameof(Status)); }
    public virtual void Activate() { IsActive = true; Changed(nameof(IsActive)); }
    public virtual void Deactivate() { IsActive = false; Changed(nameof(IsActive)); }
    protected async Task TrackAsync(Func<Task> action, Func<bool>? ownsError = null)
    {
        ObjectDisposedException.ThrowIf(closed, this);
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        work.Add(completion.Task);
        try { await action(); }
        catch (Exception error) { if (ownsError?.Invoke() != false) ReportUiError(error); throw; }
        finally { work.Remove(completion.Task); completion.SetResult(); }
    }
    public virtual async ValueTask DisposeAsync()
    {
        Deactivate(); closed = true;
        await Task.WhenAll(work.ToArray());
    }

    internal static void Reconcile<T, TKey>(ObservableCollection<T> target, IReadOnlyList<T> next,
        Func<T, TKey> key) where TKey : notnull
    {
        var keys = next.Select(key).ToHashSet();
        for (int index = target.Count - 1; index >= 0; index--)
            if (!keys.Contains(key(target[index]))) target.RemoveAt(index);
        for (int index = 0; index < next.Count; index++)
        {
            int found = index;
            while (found < target.Count && !EqualityComparer<TKey>.Default.Equals(key(target[found]), key(next[index]))) found++;
            if (found == target.Count) target.Insert(index, next[index]);
            else
            {
                if (found != index) target.Move(found, index);
                if (!EqualityComparer<T>.Default.Equals(target[index], next[index])) target[index] = next[index];
            }
        }
        while (target.Count > next.Count) target.RemoveAt(target.Count - 1);
    }

    internal static bool SameCard(MusicCatalogCard left, MusicCatalogCard right) =>
        left.Key == right.Key && left.Kind == right.Kind && left.ActionId == right.ActionId && left.Platform == right.Platform &&
        left.MemberId == right.MemberId && left.CoverRef == right.CoverRef && left.UsesSongDisplay == right.UsesSongDisplay && left.Title == right.Title && left.Subtitle == right.Subtitle && left.Cover == right.Cover &&
        left.ContextText == right.ContextText && left.Label == right.Label && left.CoverLabel == right.CoverLabel &&
        left.Decoration == right.Decoration && left.DayOfMonth == right.DayOfMonth && left.Count == right.Count &&
        left.Available == right.Available && left.ErrorCode == right.ErrorCode && left.Display == right.Display &&
        left.RequiresAccount == right.RequiresAccount && left.DirectPlay == right.DirectPlay && left.Presentation == right.Presentation &&
        left.PlayCount == right.PlayCount && left.Placement == right.Placement && left.UpdateFrequency == right.UpdateFrequency &&
        left.RankText == right.RankText && left.SalesText == right.SalesText && left.IsManagedPlaylist == right.IsManagedPlaylist &&
        left.IsCloudFavorites == right.IsCloudFavorites && left.PageCode == right.PageCode && left.ChannelKind == right.ChannelKind &&
        left.Action?.GetRawText() == right.Action?.GetRawText() && left.Locator?.GetRawText() == right.Locator?.GetRawText() &&
        left.PlaybackSource?.GetRawText() == right.PlaybackSource?.GetRawText() &&
        (left.Song is null && right.Song is null || left.Song is { } song && right.Song is { } other && song.Record.ContentEquals(other.Record)) &&
        left.PreviewSongs.SequenceEqual(right.PreviewSongs);

    internal static void ReconcileSections(ObservableCollection<MusicCatalogSection> target, IReadOnlyList<MusicCatalogSection> next)
    {
        var retained = target.ToDictionary(section => section.Id, StringComparer.Ordinal);
        var projected = next.Select(section =>
        {
            if (!retained.TryGetValue(section.Id, out var previous)) return section;
            var cards = previous.Items.Concat(previous.Tabs?.SelectMany(tab => tab.Items) ?? []).DistinctBy(card => card.Key).ToDictionary(card => card.Key, StringComparer.Ordinal);
            MusicCatalogCard Retain(MusicCatalogCard card) => cards.TryGetValue(card.Key, out var old) && SameCard(old, card) ? old : card;
            var tabs = section.Tabs?.Select(tab => new MusicCatalogTab(tab.Id, tab.Title, tab.Items.Select(Retain).ToArray())).ToArray();
            var selected = tabs?.FirstOrDefault(tab => tab.Id == previous.SelectedTab);
            var items = selected?.Items ?? section.Items.Select(Retain).ToArray();
            return section.WithItems(items, tabs, selected?.Id ?? section.SelectedTab, section.Action, previous.HorizontalOffset);
        }).ToArray();
        Reconcile(target, projected, section => section.Id);
    }
}
