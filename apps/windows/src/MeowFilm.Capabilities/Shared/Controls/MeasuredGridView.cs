using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public sealed class MeasuredGridView : GridView
{
    internal ScrollViewer? ScrollHost { get; private set; }
    internal Action<double>? BeforeMeasureWidth { get; set; }
    internal static (int Columns, double ItemWidth, double SideMargin) MeasureColumns(double width, double minimumWidth, double maximumWidth, double gap)
    {
        int columns = Math.Max(1, (int)Math.Floor((width + gap) / (minimumWidth + gap)));
        double itemWidth = Math.Min(maximumWidth, (width - (columns - 1) * gap) / columns);
        double sideMargin = Math.Max(0, (width - (columns * itemWidth + (columns - 1) * gap)) / 2);
        return (columns, itemWidth, sideMargin);
    }
    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        ScrollHost = (ScrollViewer)GetTemplateChild("ScrollViewer");
    }
    protected override Size MeasureOverride(Size availableSize)
    {
        bool valid = double.IsFinite(availableSize.Width) && availableSize.Width > 0;
        bool hadPanel = ItemsPanelRoot is not null;
        if (valid && hadPanel) BeforeMeasureWidth?.Invoke(availableSize.Width);
        var measured = base.MeasureOverride(availableSize);
        if (valid && !hadPanel && ItemsPanelRoot is not null)
        {
            BeforeMeasureWidth?.Invoke(availableSize.Width);
            measured = base.MeasureOverride(availableSize);
        }
        return measured;
    }
}
