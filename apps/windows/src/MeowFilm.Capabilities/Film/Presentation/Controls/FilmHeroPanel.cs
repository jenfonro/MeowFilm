using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public sealed class FilmHeroPanel : Panel
{
    private static (double PlayerWidth, double MetadataWidth, double Height) Metrics(double width)
    {
        double playerWidth = width >= 840 ? (width - 24) * 1.85 / 2.85 : width;
        return (playerWidth, width >= 840 ? width - playerWidth - 24 : width, playerWidth * 9 / 16);
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        if (Children.Count == 0) return new Size(0, 0);
        double width = double.IsFinite(availableSize.Width) && availableSize.Width > 0 ? availableSize.Width : 0;
        var (playerWidth, metadataWidth, height) = Metrics(width);
        Children[0].Measure(new Size(playerWidth, height));
        if (Children.Count == 1) return new Size(width, height);
        double metadataHeight = width >= 840 ? height : Math.Max(300, height);
        Children[1].Measure(new Size(metadataWidth, metadataHeight));
        return new Size(width, width >= 840 ? height : height + 16 + metadataHeight);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        if (Children.Count == 0) return new Size(0, 0);
        double width = double.IsFinite(finalSize.Width) && finalSize.Width > 0 ? finalSize.Width : 0;
        var (playerWidth, metadataWidth, height) = Metrics(width);
        Children[0].Arrange(new Rect(0, 0, playerWidth, height));
        if (Children.Count > 1)
            Children[1].Arrange(width >= 840
                ? new Rect(playerWidth + 24, 0, metadataWidth, height)
                : new Rect(0, height + 16, metadataWidth, Math.Max(300, height)));
        return new Size(width, finalSize.Height);
    }
}
