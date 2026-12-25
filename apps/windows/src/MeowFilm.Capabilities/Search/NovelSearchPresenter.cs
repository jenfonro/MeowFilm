namespace MeowFilm.Capabilities;

/// <summary>Novel projection ownership facade; coalescing remains on the page lifecycle.</summary>
internal sealed class NovelSearchPresenter
{
    internal bool RawListMode { get; private set; }
    internal void SetRawListMode(bool value) => RawListMode = value;
}
