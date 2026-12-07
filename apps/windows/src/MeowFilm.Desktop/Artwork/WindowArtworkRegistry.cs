using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;

namespace MeowFilm.Desktop.Artwork;

internal static class WindowArtworkRegistry
{
    private static readonly ConditionalWeakTable<XamlRoot, ArtworkService> Loaders = new();

    internal static void Register(XamlRoot root, ArtworkService loader)
    {
        Loaders.Remove(root);
        Loaders.Add(root, loader);
    }

    internal static ArtworkService? TryResolve(XamlRoot? root) =>
        root is not null && Loaders.TryGetValue(root, out var loader) ? loader : null;
}
