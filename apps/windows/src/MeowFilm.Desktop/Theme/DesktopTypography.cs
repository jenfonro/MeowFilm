using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

public static class DesktopTypography
{
    private static readonly Uri Source = new("ms-appx:///MeowFilm.Desktop/Theme/Theme.xaml");
    private static FontFamily? autoFontFamily;

    public static FontFamily AutoFontFamily => autoFontFamily ??= new("XamlAutoFontFamily");

    public static void Install(Application application)
    {
        ArgumentNullException.ThrowIfNull(application);
        if (!application.Resources.MergedDictionaries.OfType<XamlControlsResources>().Any())
            application.Resources.MergedDictionaries.Insert(0, new XamlControlsResources());
        EnsureInstalled(application.Resources);
    }
    internal static void EnsureInstalled(ResourceDictionary resources)
    {
        if (!resources.MergedDictionaries.Any(dictionary => dictionary.Source == Source))
            resources.MergedDictionaries.Add(new ResourceDictionary { Source = Source });
    }
    internal static void Apply(FrameworkElement root)
    {
        if (Application.Current is { } app) Install(app);
        if (root is Control control)
        {
            control.FontFamily = AutoFontFamily;
            control.FontSize = 14;
            control.FontWeight = Microsoft.UI.Text.FontWeights.Normal;
        }
        else if (root is TextBlock textBlock)
        {
            textBlock.FontFamily = AutoFontFamily;
            textBlock.FontSize = 14;
            textBlock.FontWeight = Microsoft.UI.Text.FontWeights.Normal;
        }
        else if (root is RichTextBlock richTextBlock)
        {
            richTextBlock.FontFamily = AutoFontFamily;
            richTextBlock.FontSize = 14;
            richTextBlock.FontWeight = Microsoft.UI.Text.FontWeights.Normal;
        }
        else if (root is ContentPresenter contentPresenter)
        {
            contentPresenter.FontFamily = AutoFontFamily;
            contentPresenter.FontSize = 14;
            contentPresenter.FontWeight = Microsoft.UI.Text.FontWeights.Normal;
        }
    }
}
