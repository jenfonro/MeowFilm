using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Desktop;

internal sealed class ModuleSession(IDesktopModule module)
{
    public IDesktopModule Module { get; } = module;
    public string ModuleTitle => Module.Title;
    public string? HomeIconData => Module.Navigation.FirstOrDefault()?.IconData;
    public string HomeGlyph => Module.Navigation.FirstOrDefault()?.Glyph ?? "";
    public bool Initialized { get; set; }
    public bool Mounted { get; set; }
    public bool IsSettingsOpen { get; set; }
    public string ActiveSearchKey { get; set; } = "default";
    public Dictionary<string, string> SearchDrafts { get; } = new(StringComparer.Ordinal);
    public Destination? Current { get; set; }
    public DependencyObject? ContentFocus { get; set; }
    public ObservableCollection<NavigationItem>? Navigation { get; set; }
    public Grid Surface { get; } = new() { Visibility = Visibility.Collapsed, DataContext = module };
    public ContentControl MainHost { get; } = CreateHost(module);
    public ContentControl SettingsHost { get; } = CreateHost(module);

    private static ContentControl CreateHost(IDesktopModule owner) => new()
    {
        DataContext = owner,
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch,
        IsTabStop = false
    };
}

internal sealed record Destination(string Value, bool IsSearch = false, string? Location = null, string? PageId = null);
internal sealed record RequestPlan(ModuleSession Session, Destination? Destination = null, bool IsBack = false, bool IsForward = false);
