using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
namespace MeowFilm.Capabilities;
public sealed partial class MusicAppearanceView : UserControl
{
    public MusicSettingsPageController Settings { get; }
    public MusicAppearanceView(MusicSettingsPageController settings)
    {
        Settings = settings; InitializeComponent();
        PaletteSelection.Presets = MusicAppearancePalette.Options.Select(p => new ColorPreset(p.Key, p.Name, p.Color)).ToArray();
        Loaded += async (_, _) => await SaveAsync("music.appearance.load", Settings.ReadPreferencesAsync);
    }
    private async Task SaveAsync(string key, Func<Task> action)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await action(); NoticeOutlet.Clear(windowRoot, key); }
        catch (Exception error) { NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), key); }
    }
    private async void Choice_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (IsLoaded && Settings.CanEdit && sender is ComboBox { Tag: string key, SelectedValue: string value } &&
            value != (key == "colorMode" ? Settings.AppearanceColorMode : Settings.AppearancePlaylistView))
            await SaveAsync("music." + key, () => Settings.SetAppearanceAsync(key, value));
    }
    private async void Palette_Committed(object? sender, ColorSelectionEventArgs e) => await SaveAsync("music.colorPalette", () => Settings.SetAppearanceAsync("colorPalette", e.Value));
}
