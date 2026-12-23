using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Hosting;

namespace MeowFilm.Capabilities;

// A native geometry clip on the existing visual; no offscreen capture or second surface.
public static class CardClip
{
    public static readonly DependencyProperty RadiusProperty = DependencyProperty.RegisterAttached("Radius", typeof(double), typeof(CardClip), new PropertyMetadata(0d, Changed));
    private static readonly DependencyProperty ClipGeometryProperty = DependencyProperty.RegisterAttached("ClipGeometry", typeof(CompositionRoundedRectangleGeometry), typeof(CardClip), new PropertyMetadata(null));

    public static double GetRadius(DependencyObject element) => (double)element.GetValue(RadiusProperty);
    public static void SetRadius(DependencyObject element, double radius) => element.SetValue(RadiusProperty, radius);

    private static void Changed(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        if (owner is not FrameworkElement element) return;
        element.Clip = null;
        if (element.GetValue(ClipGeometryProperty) is not CompositionRoundedRectangleGeometry)
        {
            var visual = ElementCompositionPreview.GetElementVisual(element);
            var geometry = visual.Compositor.CreateRoundedRectangleGeometry();
            element.SetValue(ClipGeometryProperty, geometry);
            visual.Clip = visual.Compositor.CreateGeometricClip(geometry);
            element.SizeChanged += (_, _) => Refresh(element);
        }
        Refresh(element);
    }

    private static void Refresh(FrameworkElement element)
    {
        if (element.GetValue(ClipGeometryProperty) is not CompositionRoundedRectangleGeometry geometry) return;
        geometry.Size = new Vector2((float)Math.Max(0, element.ActualWidth), (float)Math.Max(0, element.ActualHeight));
        float radius = (float)Math.Max(0, Math.Min(GetRadius(element), Math.Min(element.ActualWidth, element.ActualHeight) / 2));
        geometry.CornerRadius = new Vector2(radius);
    }
}
