using Microsoft.UI.Xaml;

namespace MeowFilm.Capabilities;

/// <summary>Card presentation ports; views borrow actions without observing unrelated controller state.</summary>
internal sealed record MusicCatalogContext(
    MusicLibraryController Library,
    Func<MusicCatalogCard, Task> Open,
    Func<MusicCatalogCard, Task> Play,
    Func<MusicCatalogCard, Task> Append,
    Action<Exception> ReportError,
    Action<MusicCatalogTab> SelectTab,
    Func<MusicCatalogSection, Task>? More = null,
    Action<FrameworkElement, MusicCatalogCard?>? Visible = null,
    bool PlaylistListView = false,
    MusicCatalogPlaybackState? PlaybackState = null,
    Func<Task>? AppendSongs = null,
    Action<FrameworkElement>? AnimateQueueAdd = null)
{
    internal void UpdateVisibleSlot(FrameworkElement slot, MusicCatalogCard? card) => Visible?.Invoke(slot, card);
}
