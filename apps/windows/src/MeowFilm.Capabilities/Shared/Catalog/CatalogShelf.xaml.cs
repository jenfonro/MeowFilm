using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public partial class CatalogShelf : UserControl
{
    private object? boundContext;
    private CatalogCardMetrics cardMetrics = CatalogCardMetrics.Default;
    public CatalogHomeSection? Section => DataContext as CatalogHomeSection;
    internal Shelf ShelfControl => Cards;
    public CatalogCardMetrics CardMetrics
    {
        get => cardMetrics;
        set
        {
            cardMetrics = value;
            Cards.MinimumCardWidth = value.MinimumCardWidth;
            Cards.MaximumCardWidth = value.MaximumCardWidth;
            Cards.CardGap = value.CardGap;
            InvalidateMeasure();
        }
    }

    public event EventHandler<CatalogCardActivatedEventArgs>? ItemActivated;
    public event EventHandler? RetryRequested;

    public CatalogShelf()
    {
        InitializeComponent();
        Cards.MinimumCardWidth = cardMetrics.MinimumCardWidth;
        Cards.MaximumCardWidth = cardMetrics.MaximumCardWidth;
        Cards.CardGap = cardMetrics.CardGap;
        DataContextChanged += (_, _) => SyncBindings();
        Loaded += (_, _) => SyncBindings();
        Cards.SetArtworkItemKeySelector(item => ((ICatalogCardDisplay)item).Id);
        Cards.SetArtworkItemResourcesSelector(item => ((ICatalogCardDisplay)item).ArtworkResources);
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        var measured = base.MeasureOverride(availableSize);
        if (!double.IsFinite(availableSize.Width) || availableSize.Width <= 0) return measured;
        double scale = XamlRoot?.RasterizationScale ?? 1d;
        double Round(double value) => UseLayoutRounding ? Math.Floor(value * scale + 0.5) / scale : value;
        var (target, gap) = Cards.LayoutMetrics();
        var (_, pitch) = Shelf.MeasureCards(Math.Max(0, availableSize.Width - Cards.Margin.Left - Cards.Margin.Right), target, cardMetrics.MaximumCardWidth, gap);
        double cardWidth = Round(Math.Clamp(Round(Math.Max(1, pitch)) - Round(gap), 0, cardMetrics.MaximumCardWidth));
        return new(measured.Width, Math.Max(measured.Height,
            CatalogCard.MeasureHeight(cardWidth, includeSubtitle: false, scale, UseLayoutRounding)));
    }

    private void SyncBindings()
    {
        if (!ReferenceEquals(boundContext, DataContext))
        {
            boundContext = DataContext;
            Bindings.Update();
        }
    }


    private void Card_Activated(object? sender, CatalogCardActivatedEventArgs e) =>
        ItemActivated?.Invoke(this, e);

    private void Retry_Click(object sender, RoutedEventArgs e) =>
        RetryRequested?.Invoke(this, EventArgs.Empty);
}
