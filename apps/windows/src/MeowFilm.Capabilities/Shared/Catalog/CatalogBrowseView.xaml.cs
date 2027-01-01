using System.ComponentModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public sealed partial class CatalogBrowseView : UserControl
{
    private readonly ICatalogBrowseController controller;
    private CatalogDataSection? renderedDataSection;
    private TextBlock? filterLabelMeasure;

    public ICatalogBrowseController Controller => controller;
    internal ScrollViewer HomeScrollHost => HomeScroll;
    internal ScrollViewer DataScrollHost => DataScroll;

    public CatalogBrowseView(ICatalogBrowseController controller)
    {
        this.controller = controller ?? throw new ArgumentNullException(nameof(controller));
        InitializeComponent();
        DataItems.BeforeMeasureWidth = ApplyDataCardMetrics;
        renderedDataSection = controller.BrowseActiveData;
        ActualThemeChanged += (_, _) => UpdateFilterLabelColumnWidth();
        Loaded += (_, _) =>
        {
            controller.PropertyChanged -= OnControllerPropertyChanged;
            controller.PropertyChanged += OnControllerPropertyChanged;
            SyncDataScrollReset();
            UpdateFilterLabelColumnWidth();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            controller.PropertyChanged -= OnControllerPropertyChanged;
        };
    }

    internal void ResetHomeScroll() => HomeScroll.ChangeView(null, 0, null, true);
    internal void ResetDataScroll() => DataScroll.ChangeView(null, 0, null, true);

    internal Shelf? FindHomeShelf(CatalogHomeSection section)
    {
        var container = HomeSections.ContainerFromItem(section);
        if (container is null)
        {
            HomeSections.UpdateLayout();
            container = HomeSections.ContainerFromItem(section);
        }
        var sectionView = container as CatalogSectionView;
        if (container is ContentPresenter presenter && VisualTreeHelper.GetChildrenCount(presenter) > 0)
            sectionView = VisualTreeHelper.GetChild(presenter, 0) as CatalogSectionView;
        return (sectionView?.Body as CatalogShelf)?.ShelfControl;
    }

    private void OnControllerPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(ICatalogBrowseController.BrowseActiveData))
        {
            SyncDataScrollReset();
            UpdateFilterLabelColumnWidth();
        }
        if (string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(ICatalogBrowseController.CardMetrics))
            ApplyDataCardMetrics(DataItems.ActualWidth);
    }

    private void UpdateFilterLabelColumnWidth()
    {
        var rows = controller.BrowseActiveData.FilterRows;
        if (rows.Count == 0) return;
        filterLabelMeasure ??= new TextBlock { Style = (Style)DesktopVisual.Resource(this, "MeowFilm.FilterLabel") };
        double maxWidth = 0;
        foreach (var row in rows)
        {
            filterLabelMeasure.Text = row.Label;
            filterLabelMeasure.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            maxWidth = Math.Max(maxWidth, filterLabelMeasure.DesiredSize.Width);
        }
        double columnWidth = Math.Clamp(Math.Ceiling(maxWidth) + 16d, 52d, 160d);
        foreach (var row in rows) row.SetLabelColumnWidth(columnWidth);
    }

    private void CatalogShelf_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is CatalogShelf shelf) ApplyCardMetrics(shelf);
    }

    private void DataPanel_Loaded(object sender, RoutedEventArgs e) => ApplyDataCardMetrics(DataItems.ActualWidth);

    private void ApplyCardMetrics(CatalogShelf shelf) => shelf.CardMetrics = controller.CardMetrics;

    private void ApplyDataCardMetrics(double width)
    {
        if (DataItems.ItemsPanelRoot is not ItemsWrapGrid panel || !double.IsFinite(width) || width <= 0) return;
        var metrics = controller.CardMetrics;
        var (_, cardWidth, sideMargin) = MeasuredGridView.MeasureColumns(width, metrics.MinimumCardWidth, metrics.MaximumCardWidth, metrics.CardGap);
        var padding = new Microsoft.UI.Xaml.Thickness(sideMargin, 0, sideMargin, 0);
        double itemHeight = CatalogCard.MeasureHeight(cardWidth, true) + metrics.RowGap;
        if (DataItems.Padding != padding) DataItems.Padding = padding;
        if (panel.ItemWidth != cardWidth) panel.ItemWidth = cardWidth;
        if (panel.ItemHeight != itemHeight) panel.ItemHeight = itemHeight;
        if (panel.MaximumRowsOrColumns != int.MaxValue) panel.MaximumRowsOrColumns = int.MaxValue;
    }

    private void SyncDataScrollReset()
    {
        var active = controller.BrowseActiveData;
        if (ReferenceEquals(renderedDataSection, active)) return;
        renderedDataSection = active;
        DataScroll.ChangeView(null, 0, null, true);
    }

    private async void More_Click(object sender, RoutedEventArgs e)
    {
        if (sender is CatalogSectionView { Tag: CatalogHomeSection section })
            await RunGuardedAsync(() => controller.OpenSectionAsync(section));
    }

    private async void Shelf_ItemActivated(object? sender, CatalogCardActivatedEventArgs e)
    {
        if (sender is CatalogShelf)
            await RunGuardedAsync(() => controller.ActivateCardAsync(e.Item));
    }

    private async void Shelf_RetryRequested(object? sender, EventArgs e)
    {
        if (sender is CatalogShelf { Section: { } section })
            await RunGuardedAsync(() => controller.RetrySectionAsync(section));
    }

    private async void HomeRefresh_Click(object sender, RoutedEventArgs e)
    {
        if (sender is CatalogSectionView { Tag: CatalogHomeSection section })
            await RunGuardedAsync(() => controller.RefreshSectionAsync(section));
    }

    private async void HomeAction_Click(object sender, RoutedEventArgs e)
    {
        if (sender is CatalogSectionView { Tag: CatalogHomeSection section })
            await RunGuardedAsync(() => controller.InvokeSectionActionAsync(section, this));
    }

    private async void HomeRetry_Click(object sender, RoutedEventArgs e) =>
        await RunGuardedAsync(controller.RetryHomeAsync);

    private async void HomeEmptyAction_Click(object sender, RoutedEventArgs e) =>
        await RunGuardedAsync(() => controller.InvokeHomeActionAsync(this));

    private async void DataRefresh_Click(object sender, RoutedEventArgs e) =>
        await RunGuardedAsync(controller.RefreshDataAsync);

    private async void DataAction_Click(object sender, RoutedEventArgs e) =>
        await RunGuardedAsync(() => controller.InvokeDataActionAsync(this));

    private async void DataRetry_Click(object sender, RoutedEventArgs e) =>
        await RunGuardedAsync(controller.RetryDataAsync);

    private async void DataPageAction_Click(object sender, RoutedEventArgs e) =>
        await RunGuardedAsync(controller.LoadMoreDataAsync);

    private async void DataCard_Activated(object? sender, CatalogCardActivatedEventArgs e)
    {
        if (sender is CatalogCard)
            await RunGuardedAsync(() => controller.ActivateCardAsync(e.Item));
    }

    private async void Filter_Click(object sender, RoutedEventArgs e)
    {
        if (sender is ToggleButton { Tag: CatalogFilterOption option })
        {
            try
            {
                await controller.SelectDataFilterAsync(option);
                DataScroll.ChangeView(null, 0, null, true);
            }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
            catch (Exception error) { controller.ReportBrowseError(controller.OperationErrorText(error)); }
        }
    }

    private async Task RunGuardedAsync(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) { }
        catch (Exception error) { controller.ReportBrowseError(controller.OperationErrorText(error)); }
    }
}
