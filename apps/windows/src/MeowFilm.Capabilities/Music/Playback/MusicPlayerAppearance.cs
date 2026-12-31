using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

/// <summary>Uses the App artwork service, whose decoded pixels already contain off-thread palettes.</summary>
internal sealed class MusicPlayerAppearance(ArtworkService artwork) : IDisposable
{
    private IArtworkLease? lease;
    private string address = "";
    internal ArtworkService Artwork => artwork;
    internal event Action<Brush>? PaletteChanged;
    internal Brush Background { get; private set; } = MusicPlayerArtwork.Backdrop(MeowFilm.Desktop.DesktopVisual.Brush("#504D4C"));
    internal Brush Progress { get; private set; } = MusicPlayerArtwork.Progress(MeowFilm.Desktop.DesktopVisual.Brush("#504D4C"));
    internal void AcceptPalette(Brush palette)
    {
        var background = MusicPlayerArtwork.Backdrop(palette);
        var progress = MusicPlayerArtwork.Progress(palette);
        Background = background; Progress = progress;
    }
    internal async Task LoadAsync(string next)
    {
        if (address == next && lease is not null) return;
        address = next;
        if (next.Length == 0) { lease?.Dispose(); lease = null; return; }
        var acquired = await artwork.AcquireAsync(next);
        if (address != next) { acquired.Dispose(); return; }
        lease?.Dispose(); lease = acquired;
        PaletteChanged?.Invoke(new SolidColorBrush(acquired.Image.PaletteColor));
    }
    public void Dispose() { address = ""; lease?.Dispose(); lease = null; }
}
