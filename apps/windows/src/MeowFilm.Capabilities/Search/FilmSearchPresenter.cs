namespace MeowFilm.Capabilities;

/// <summary>Film-specific projection facade used by the search router.</summary>
internal sealed class FilmSearchPresenter
{
    private readonly FilmSearchSession session;
    internal FilmSearchPresenter(FilmSearchSession session) => this.session = session;
    internal bool RawListMode { get; private set; }
    internal IReadOnlyList<FilmSearchCardItem> Cards => RawListMode ? session.RawCardItems : session.CardItems;
    internal void SetRawListMode(bool value)
    {
        if (RawListMode == value) return;
        RawListMode = value;
        session.SetRawListActive(value);
    }
}
