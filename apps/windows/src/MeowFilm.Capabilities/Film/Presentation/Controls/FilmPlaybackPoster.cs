using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop.Artwork;

namespace MeowFilm.Capabilities;

/// <summary>Catalog artwork wrapper retaining the shared artwork lifecycle.</summary>
public sealed class FilmPlaybackPoster : Grid
{
    public static readonly DependencyProperty AddressProperty = DependencyProperty.Register(
        nameof(Address), typeof(string), typeof(FilmPlaybackPoster),
        new PropertyMetadata("", (value, _) => ((FilmPlaybackPoster)value).UpdateAddress()));

    public static readonly DependencyProperty DisplayIdentityProperty = DependencyProperty.Register(
        nameof(DisplayIdentity), typeof(string), typeof(FilmPlaybackPoster),
        new PropertyMetadata("", (value, _) => ((FilmPlaybackPoster)value).UpdateDisplayIdentity()));

    private readonly ArtworkImage artwork = new() { ShowRetry = false };

    public string Address
    {
        get => (string)GetValue(AddressProperty);
        set => SetValue(AddressProperty, value);
    }

    public string DisplayIdentity
    {
        get => (string)GetValue(DisplayIdentityProperty);
        set => SetValue(DisplayIdentityProperty, value);
    }

    public FilmPlaybackPoster()
    {
        Children.Add(artwork);
    }

    internal static IEnumerable<ArtworkItemResource> ArtworkResources(string? address, string displayIdentity = "") =>
        string.IsNullOrEmpty(address) ? [] : [new("cover", address, displayIdentity ?? "")];

    private void UpdateAddress()
    {
        artwork.Address = Address ?? "";
    }

    private void UpdateDisplayIdentity()
    {
        artwork.DisplayIdentity = DisplayIdentity ?? "";
    }
}
