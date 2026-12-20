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
        if (double.IsFinite(availableSize.Width) && availableSize.Width > 0)
            BeforeMeasureWidth?.Invoke(availableSize.Width);
        return base.MeasureOverride(availableSize);
    }
}
