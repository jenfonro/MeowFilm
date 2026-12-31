using System.Collections.ObjectModel;
using System.Text.Json;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

/// <summary>One Node search's display snapshot and borrowed runtime epoch.</summary>
public sealed class FilmSearchSession
{
    internal FilmSearchSession(FilmSearchService service, string query) { Service = service; Query = query; }
    public string Id { get; private set; } = "";
    internal string AttachmentId { get; private set; } = "";
    public string Query { get; }
    public long Sequence { get; private set; } = -1;
    public int Round { get; private set; }
    public int SitesCompleted { get; private set; }
    public int SitesTotal { get; private set; }
    public string MetadataError { get; private set; } = "";
    public FilmSearchChannelState SitesState { get; private set; } = FilmSearchChannelState.Loading;
    public FilmSearchChannelState MetadataState { get; private set; } = FilmSearchChannelState.Loading;
    public bool Loading { get; private set; } = true;
    public bool HasMore { get; private set; }
    public bool SourcesPending { get; private set; }
    public string SourcesFingerprint { get; private set; } = "";
    public bool CanLoadMore => !Loading && !Stopped && !Commanding && Error.Length == 0 && HasMore;
    public string Error { get; private set; } = "";
    public IReadOnlyList<JsonElement> Items { get; private set; } = [];
    public IReadOnlyList<JsonElement> RawItems { get; private set; } = [];
    public JsonElement Snapshot { get; private set; }
    public event EventHandler? Changed;
    internal FilmSearchService Service { get; }
    internal FilmSearchDisplay? Display { get; private set; }
    internal ObservableCollection<FilmSearchCardItem> CardItems { get; } = [];
    internal ObservableCollection<FilmSearchCardItem> RawCardItems { get; } = [];
    public bool RawListActive { get; private set; }
    public void SetRawListActive(bool active)
    {
        if (RawListActive == active) return;
        RawListActive = active;
        if (active && Display is { } display && !ReferenceEquals(display.RawCards.Items, RawItems))
            display.RawCards.Apply(RawCardItems);
        Notify();
    }
    internal RuntimeConnection? Connection { get; set; }
    internal FilmPlaybackSession.Transport? Client { get; set; }
    internal CancellationTokenSource? Observation { get; set; }
    internal CancellationTokenSource Execution { get; private set; } = new();
    internal Task Observing { get; set; } = Task.CompletedTask;
    internal Task Work { get; set; } = Task.CompletedTask;
    internal SemaphoreSlim Control { get; } = new(1, 1);
    internal bool Stopped { get; set; }
    internal bool Commanding { get; set; }
    internal bool Resuming { get; set; }
    internal bool Rebinding { get; private set; }
    private const int MaxConsecutiveStaleReopens = 6;
    private int consecutiveStaleReopens;
    internal bool TryAdvanceStaleReopen()
    {
        if (consecutiveStaleReopens >= MaxConsecutiveStaleReopens) return false;
        consecutiveStaleReopens++;
        return true;
    }
    internal void ResetStaleReopens() => consecutiveStaleReopens = 0;
    internal bool Retired { get; set; }
    internal Task? Releasing { get; set; }
    internal Task? Stopping { get; set; }

    private string? queryKey;

    internal void CheckIdentity(string id, string key)
    {
        if (Id.Length > 0 && Id != id || queryKey is not null && queryKey != key)
            throw new FilmPlaybackException("INVALID_RESPONSE");
    }

    internal bool Apply(FilmSearchPreparedSnapshot snapshot, bool refresh = false, string? attachmentId = null)
    {
        CheckIdentity(snapshot.Id, snapshot.QueryKey);
        long sequence = snapshot.Sequence;
        if (sequence < Sequence || sequence == Sequence && !refresh) return false;
        bool unavailable = snapshot.SitesState is FilmSearchChannelState.Error or FilmSearchChannelState.Unavailable &&
            snapshot.MetadataState is FilmSearchChannelState.Error or FilmSearchChannelState.Unavailable;
        var next = Rebinding && (snapshot.Loading || snapshot.SourcesPending || unavailable) && Display is not null
            ? Display
            : snapshot.Display!;
        if (!ReferenceEquals(Display, next))
        {
            if (!ReferenceEquals(Display?.Cards, next.Cards)) next.Cards.Apply(CardItems);
            if (!ReferenceEquals(Display?.RawCards, next.RawCards)) next.RawCards.Apply(RawCardItems);
            Display = next;
        }
        Sequence = sequence; Round = snapshot.Round; SitesCompleted = snapshot.SitesCompleted; SitesTotal = snapshot.SitesTotal; MetadataError = snapshot.MetadataError;
        SourcesPending = snapshot.SourcesPending;
        SourcesFingerprint = snapshot.SourcesFingerprint;
        bool pendingNoSources = snapshot.NoSources && snapshot.SourcesPending;
        if (!snapshot.Loading && !snapshot.SourcesPending && !unavailable) Rebinding = false;
        SitesState = pendingNoSources
            ? FilmSearchChannelState.Loading
            : snapshot.NoSources && !snapshot.SourcesPending && snapshot.SitesState == FilmSearchChannelState.Completed
                ? FilmSearchChannelState.NoSources
                : snapshot.SitesState;
        MetadataState = snapshot.MetadataState; Loading = snapshot.Loading || pendingNoSources; HasMore = snapshot.HasMore;
        Items = next.Cards.Items; RawItems = next.RawCards.Items; Snapshot = snapshot.Snapshot; Error = "";
        if (attachmentId is not null)
        {
            Id = snapshot.Id;
            queryKey = snapshot.QueryKey;
            AttachmentId = attachmentId;
            ResetStaleReopens();
        }
        else Notify();
        return true;
    }

    internal void ApplyStopped(FilmSearchPreparedSnapshot snapshot)
    {
        CheckIdentity(snapshot.Id, snapshot.QueryKey);
        long sequence = snapshot.Sequence;
        if (sequence < Sequence) return;
        Sequence = sequence;
        Loading = snapshot.Loading; HasMore = snapshot.HasMore;
        SitesState = snapshot.SitesState; MetadataState = snapshot.MetadataState;
        Notify();
    }

    internal void CancelUnopened()
    {
        Loading = false; HasMore = false; Commanding = false;
        if (SitesState == FilmSearchChannelState.Loading) SitesState = FilmSearchChannelState.Cancelled;
        if (MetadataState == FilmSearchChannelState.Loading) MetadataState = FilmSearchChannelState.Cancelled;
        Notify();
    }

    internal void ResetBinding(bool reopen = false)
    {
        Id = ""; AttachmentId = ""; Sequence = -1;
        Connection = null; Client = null;
        Observation?.Dispose(); Observation = null; Observing = Task.CompletedTask;
        Execution.Dispose(); Execution = new();
        Rebinding = true;
        if (reopen)
        {
            Error = "";
            Stopped = false;
            Loading = true;
            HasMore = false;
            SitesState = FilmSearchChannelState.Loading;
            MetadataState = FilmSearchChannelState.Loading;
            Notify();
        }
    }

    internal void ResetForRetry()
    {
        ResetStaleReopens();
        Error = "";
        Stopped = false;
        Loading = true;
        HasMore = false;
        SitesState = FilmSearchChannelState.Loading;
        MetadataState = FilmSearchChannelState.Loading;
        Execution.Dispose();
        Execution = new();
        Notify();
    }

    internal void Fail(Exception error)
    {
        Error = FilmPlaybackError.Code(error) is { Length: > 0 } code ? code : "FAILED";
        Loading = false; Stopped = true;
        SitesState = FilmSearchChannelState.Error;
        if (MetadataState == FilmSearchChannelState.Loading) MetadataState = FilmSearchChannelState.Cancelled;
        Notify();
    }

    internal void Notify() => Changed?.Invoke(this, EventArgs.Empty);
}
