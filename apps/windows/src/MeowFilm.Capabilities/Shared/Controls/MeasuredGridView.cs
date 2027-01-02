using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public sealed class MeasuredGridView : GridView
{
    internal readonly record struct GridRowMetrics(int Columns, double Pitch, double CardWidth);
    internal readonly record struct CenteredGridLayout(int Columns, double Pitch, double CardWidth, double LeftPadding, double RightPadding);

    internal ScrollViewer? ScrollHost { get; private set; }
    internal Action<double>? BeforeMeasureWidth { get; set; }

    internal static GridRowMetrics MeasureRow(double contentWidth, double maxCardWidth, double gap, double scale)
    {
        double span = Math.Max(0d, contentWidth) + gap;
        int columns = Math.Max(1, (int)Math.Ceiling(span / (maxCardWidth + gap)));
        double pitch = Math.Floor((span / columns) * scale) / scale;
        return new(columns, pitch, Math.Max(0d, pitch - gap));
    }

    internal static CenteredGridLayout MeasureCentered(
        double availableWidth, double maxContentWidth, double minHorizontalPadding, double maxCardWidth, double gap, double scale)
    {
        double contentWidth = Math.Min(maxContentWidth, Math.Max(0d, availableWidth - minHorizontalPadding * 2d));
        var row = MeasureRow(contentWidth, maxCardWidth, gap, scale);
        double leftPadding = Math.Max(minHorizontalPadding,
            Math.Floor(((availableWidth - contentWidth) / 2d) * scale) / scale);
        double rightPadding = Math.Max(0d, (Math.Floor((leftPadding - gap) * scale) - 1d) / scale);
        return new(row.Columns, row.Pitch, row.CardWidth, leftPadding, rightPadding);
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
