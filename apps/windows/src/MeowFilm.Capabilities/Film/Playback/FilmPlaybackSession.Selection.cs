namespace MeowFilm.Capabilities;

// Selection operations are exposed from this partial so episode/source switching remains isolated from playback orchestration.
public sealed partial class FilmPlaybackSession
{
    internal Task SelectSourceAsync(FilmPlaybackPage page, FilmSelection source) => page.BrowseSourceAsync(source);
    internal Task SelectLineAsync(FilmPlaybackPage page, FilmSelection line) => page.BrowseLineAsync(line);
    internal Task SelectEpisodeAsync(FilmPlaybackPage page, FilmEpisodeItem episode) => page.SelectEpisodeAsync(episode);
}
