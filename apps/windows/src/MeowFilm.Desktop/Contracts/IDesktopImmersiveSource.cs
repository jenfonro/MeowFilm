using Microsoft.UI.Xaml;

namespace MeowFilm.Desktop;

/// <summary>The current native reading surface requests ordinary navigation and transport chrome to recede.</summary>
public interface IDesktopImmersiveSource
{
    bool IsImmersive { get; }
    bool IsImmersiveDark => false;
    IReadOnlyList<FrameworkElement> ImmersiveCaptionRegions => [];
}
