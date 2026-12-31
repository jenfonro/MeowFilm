using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Core.Collections;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

/// <summary>Search cards own their display entry and the runtime selection identity.</summary>
public sealed class FilmSearchCardItem : IFilmCardDisplay, INotifyPropertyChanged
{
    private FilmEntry entry;
    internal FilmSearchCardItem(FilmSearchSession session, JsonElement json)
    {
        Id = FilmSearchJson.Text(json, "selectionId");
        entry = FilmEntry.Read(json);
        SearchContext = new(session, Id, entry);
    }
    public string Id { get; }
    public string Title => entry.Title;
    public string Poster => entry.Poster;
    public IReadOnlyList<string> PosterCandidates => entry.PosterCandidates;
    public string Score => entry.Score;
    public string TextBadge => entry.TextBadge;
    public string Subtitle => entry.SiteLabel.Length > 0 ? entry.SiteLabel : entry.Subtitle;
    public bool HasScore => Score.Length > 0;
    public bool HasTextBadge => TextBadge.Length > 0;
    public bool HasSubtitle => Subtitle.Length > 0;
    public bool ShowTruncatedTitleToolTip => true;
    public bool ShowPlayMark => true;
    public FilmSearchContext SearchContext { get; }
    public event PropertyChangedEventHandler? PropertyChanged;
    public bool HasSameDisplay(ICatalogCardDisplay other) => ReferenceEquals(this, other);
    public FilmCardItem ToCard() => new(Id, Title, Poster, Score)
    {
        TextBadge = TextBadge, Subtitle = Subtitle, SearchContext = SearchContext, Entry = entry
    };
    internal void Apply(FilmSearchCardItem next)
    {
        if (entry.SameContent(next.entry)) return;
        var previous = (Title, Poster, PosterCandidates, Score, TextBadge, Subtitle);
        entry = next.entry;
        SearchContext.Update(Id, entry);
        if (previous.Title != Title) Changed(nameof(Title));
        if (previous.Poster != Poster) Changed(nameof(Poster));
        if (!(previous.Poster == Poster && Poster.Length > 0) && !previous.PosterCandidates.SequenceEqual(PosterCandidates, StringComparer.Ordinal)) Changed(nameof(PosterCandidates));
        if (previous.Score != Score) { Changed(nameof(Score)); Changed(nameof(HasScore)); }
        if (previous.TextBadge != TextBadge) { Changed(nameof(TextBadge)); Changed(nameof(HasTextBadge)); }
        if (previous.Subtitle != Subtitle) { Changed(nameof(Subtitle)); Changed(nameof(HasSubtitle)); }
    }
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
}

internal sealed class FilmSearchCardProjection(JsonElement json, IReadOnlyList<JsonElement> items, IReadOnlyList<FilmSearchCardItem> cards)
{
    internal JsonElement Json { get; } = json;
    internal IReadOnlyList<JsonElement> Items { get; } = items;
    private IReadOnlyList<FilmSearchCardItem> Cards { get; } = cards;
    internal static FilmSearchCardProjection Read(FilmSearchSession session, JsonElement json, FilmSearchCardProjection? previous)
    {
        if (previous is not null && JsonElement.DeepEquals(previous.Json, json)) return previous;
        if (json.ValueKind != JsonValueKind.Array) throw new FilmPlaybackException("INVALID_RESPONSE");
        var items = json.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.Object && FilmSearchJson.Text(item, "selectionId").Length > 0).ToArray();
        if (json.GetArrayLength() > 0 && items.Length == 0) throw new FilmPlaybackException("INVALID_RESPONSE");
        var parsed = new List<FilmSearchCardItem>();
        foreach (var item in items)
        {
            try { parsed.Add(new FilmSearchCardItem(session, item)); }
            catch (FilmPlaybackException error)
            { DebugLog.Warn(DebugCategories.Search, "film.search", "card.invalid", error: error); }
        }
        var cards = parsed.ToArray();
        if (items.Length > 0 && cards.Length == 0) throw new FilmPlaybackException("INVALID_RESPONSE");
        if (cards.Select(card => card.Id).Distinct(StringComparer.Ordinal).Count() != cards.Length) throw new FilmPlaybackException("INVALID_RESPONSE");
        return new(json, items, cards);
    }
    internal void Apply(ObservableCollection<FilmSearchCardItem> items)
    {
        var wantedIds = Cards.Select(card => card.Id).ToHashSet(StringComparer.Ordinal);
        for (int index = items.Count - 1; index >= 0; index--)
            if (!wantedIds.Contains(items[index].Id)) items.RemoveAt(index);
        for (int index = 0; index < Cards.Count; index++)
        {
            var wanted = Cards[index];
            int found = -1;
            for (int current = index; current < items.Count; current++)
                if (items[current].Id == wanted.Id) { found = current; break; }
            if (found < 0) items.Insert(index, wanted);
            else
            {
                if (found != index) items.Move(found, index);
                items[index].Apply(wanted);
            }
        }
    }
}

internal sealed class FilmSearchDisplay
{
    private FilmSearchDisplay() { }
    internal FilmSearchCardProjection Cards { get; private init; } = null!;
    internal FilmSearchCardProjection RawCards { get; private init; } = null!;

    internal static FilmSearchDisplay Read(FilmSearchSession session, JsonElement snapshot, FilmSearchDisplay? previous)
    {
        var cards = FilmSearchCardProjection.Read(session, snapshot.GetProperty("cards"), previous?.Cards);
        var rawCards = FilmSearchCardProjection.Read(session, snapshot.GetProperty("rawCards"), previous?.RawCards);
        if (ReferenceEquals(cards, previous?.Cards) && ReferenceEquals(rawCards, previous?.RawCards)) return previous!;
        return new() { Cards = cards, RawCards = rawCards };
    }
}

internal sealed class FilmSearchPreparedSnapshot
{
    internal FilmSearchPreparedSnapshot(FilmSearchSession session, JsonElement snapshot, FilmSearchDisplay? previous, bool readDisplay = true)
    {
        Snapshot = snapshot;
        (Id, QueryKey) = ReadIdentity(snapshot);
        Sequence = snapshot.GetProperty("sequence").GetInt64();
        Invalidated = FilmJson.Bool(snapshot, "invalidated");
        if (Invalidated) return;
        SitesState = State(FilmJson.Text(snapshot, "siteState"));
        MetadataState = State(FilmJson.Text(snapshot, "metadataState"));
        Round = FilmJson.Integer(snapshot, "round") ?? 0;
        SitesCompleted = FilmJson.Integer(snapshot, "sitesCompleted") ?? 0;
        SitesTotal = FilmJson.Integer(snapshot, "sitesTotal") ?? 0;
        MetadataError = FilmJson.Text(snapshot, "metadataError");
        Loading = snapshot.GetProperty("loading").GetBoolean();
        HasMore = snapshot.GetProperty("hasMore").GetBoolean();
        NoSources = FilmJson.Bool(snapshot, "noSources");
        SourcesPending = FilmJson.Bool(snapshot, "sourcesPending");
        SourcesFingerprint = FilmJson.Text(snapshot, "sourcesFingerprint");
        if (readDisplay) Display = FilmSearchDisplay.Read(session, snapshot, previous);
    }

    internal JsonElement Snapshot { get; }
    internal string Id { get; }
    internal string QueryKey { get; }
    internal long Sequence { get; }
    internal bool Invalidated { get; }
    internal int Round { get; }
    internal int SitesCompleted { get; }
    internal int SitesTotal { get; }
    internal string MetadataError { get; } = "";
    internal bool Loading { get; }
    internal bool HasMore { get; }
    internal bool NoSources { get; }
    internal bool SourcesPending { get; }
    internal string SourcesFingerprint { get; } = "";
    internal FilmSearchChannelState SitesState { get; }
    internal FilmSearchChannelState MetadataState { get; }
    internal FilmSearchDisplay? Display { get; }

    internal static (string Id, string QueryKey) ReadIdentity(JsonElement snapshot)
    {
        string id = FilmJson.RequiredText(snapshot, "sessionId");
        if (!Guid.TryParse(id, out _)) throw new FilmPlaybackException("INVALID_RESPONSE");
        return (id, FilmJson.RequiredText(snapshot, "queryKey"));
    }

    private static FilmSearchChannelState State(string state) => state switch
    {
        "idle" => FilmSearchChannelState.Idle, "loading" => FilmSearchChannelState.Loading,
        "completed" => FilmSearchChannelState.Completed, "unavailable" => FilmSearchChannelState.Unavailable,
        "failed" => FilmSearchChannelState.Error, "cancelled" => FilmSearchChannelState.Cancelled,
        _ => FilmSearchChannelState.Unknown
    };
}

public enum FilmSearchChannelState { Idle, Loading, Completed, NoSources, Unavailable, Error, Cancelled, Unknown }

public sealed class FilmSearchContext
{
    internal FilmSearchContext(FilmSearchSession session, string selectionId, FilmEntry entry)
    {
        Session = session;
        SelectionId = selectionId;
        Entry = entry;
    }

    public FilmSearchSession Session { get; }
    public string Query => Session.Query;
    public string SessionId => Session.Id;
    public string SelectionId { get; private set; }
    public FilmEntry Entry { get; private set; }

    internal void Update(string selectionId, FilmEntry entry)
    {
        if (selectionId.Length > 0) SelectionId = selectionId;
        Entry = entry;
    }

    internal object? Reference => Session.Retired || SessionId.Length == 0
        ? null
        : new { sessionId = SessionId, selectionId = SelectionId };
}

internal static class FilmSearchJson
{
    internal static string Text(JsonElement value, string key) => value.ValueKind == JsonValueKind.Object &&
        value.TryGetProperty(key, out var field) ? DisplayText(field) : "";

    internal static string DisplayText(JsonElement field)
    {
        if (field.ValueKind == JsonValueKind.String) return field.GetString()!;
        if (field.ValueKind != JsonValueKind.Array) return "";
        var units = new char[field.GetArrayLength()];
        int index = 0;
        foreach (var unit in field.EnumerateArray())
        {
            if (unit.ValueKind != JsonValueKind.Number || !unit.TryGetUInt16(out ushort value)) return "";
            units[index++] = (char)value;
        }
        // WinUI text is a projection only; the original JSON remains the transport identity.
        return System.Text.Encoding.Unicode.GetString(System.Text.Encoding.Unicode.GetBytes(units));
    }
}
