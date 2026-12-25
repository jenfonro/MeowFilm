namespace MeowFilm.Capabilities;

internal sealed class NovelHistoryProvider : HistoryProviderBase
{
    internal NovelHistoryProvider(
        FilmCapability film,
        NovelCapability novel,
        Func<FilmCardItem, Task> openFilmAsync,
        Func<NovelEntry, Task> openNovelAsync,
        Action<string> reportError,
        Action onModeChanged)
        : base("novel", film, novel, openFilmAsync, openNovelAsync, reportError, onModeChanged) { }
}

