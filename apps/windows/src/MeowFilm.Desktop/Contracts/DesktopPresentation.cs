using Microsoft.UI.Xaml;

namespace MeowFilm.Desktop;

/// <summary>Effective visibility supplied explicitly by the owning presentation host.</summary>
public static class DesktopPresentation
{
    public static readonly DependencyProperty IsVisibleProperty = DependencyProperty.RegisterAttached(
        "IsVisible", typeof(bool), typeof(DesktopPresentation), new PropertyMetadata(false));

    public static bool GetIsVisible(DependencyObject element) => (bool)element.GetValue(IsVisibleProperty);
    public static void SetIsVisible(DependencyObject element, bool value) => element.SetValue(IsVisibleProperty, value);

    public static readonly DependencyProperty IsHostVisibleProperty = DependencyProperty.RegisterAttached(
        "IsHostVisible", typeof(bool), typeof(DesktopPresentation), new PropertyMetadata(false));

    public static bool GetIsHostVisible(DependencyObject element) => (bool)element.GetValue(IsHostVisibleProperty);
    public static void SetIsHostVisible(DependencyObject element, bool value) => element.SetValue(IsHostVisibleProperty, value);

    public static readonly DependencyProperty IsHiddenToTrayProperty = DependencyProperty.RegisterAttached(
        "IsHiddenToTray", typeof(bool), typeof(DesktopPresentation), new PropertyMetadata(false));

    public static bool GetIsHiddenToTray(DependencyObject element) => (bool)element.GetValue(IsHiddenToTrayProperty);
    public static void SetIsHiddenToTray(DependencyObject element, bool value) => element.SetValue(IsHiddenToTrayProperty, value);
}
