using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public sealed class MeasuredGridView : GridView
{
    internal ScrollViewer? ScrollHost { get; private set; }
    internal Action<double>? BeforeMeasureWidth { get; set; }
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
