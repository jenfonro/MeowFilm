using Microsoft.UI.Xaml;

namespace MeowFilm.Desktop;

/// <summary>Effective visibility supplied explicitly by the owning presentation host.</summary>
public static class DesktopPresentation
{
    public static readonly DependencyProperty IsVisibleProperty = DependencyProperty.RegisterAttached(
        "IsVisible", typeof(bool), typeof(DesktopPresentation), new PropertyMetadata(false));

    public static bool GetIsVisible(DependencyObject element) => (bool)element.GetValue(IsVisibleProperty);
    public static void SetIsVisible(DependencyObject element, bool value) => element.SetValue(IsVisibleProperty, value);
}
