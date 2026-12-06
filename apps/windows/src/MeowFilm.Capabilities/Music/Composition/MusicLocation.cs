namespace MeowFilm.Capabilities;

internal sealed record MusicLocation(string Route, string Query = "", int Offset = 0,
    string? Date = null, string? Selected = null, double Scroll = 0)
{
    public string Key => Route == "search" ? "search/" + Query : Route;
}


internal sealed record MusicNavigationLocation(string Route, MusicLocation? Library, CatalogTarget? Detail, double Scroll);
