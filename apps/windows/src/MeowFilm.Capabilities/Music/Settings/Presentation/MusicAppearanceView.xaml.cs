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
        Loaded += async (_, _) =>
        {
            if (Settings.CanEdit) PaletteSelection.Value = Settings.AppearanceColorPalette;
            else await SaveAsync("music.appearance.load", Settings.ReadPreferencesAsync);
        };
    }
    private async Task SaveAsync(string key, Func<Task> action, Action? restore = null)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await action(); NoticeOutlet.Clear(windowRoot, key); }
        catch (OperationCanceledException) { }
        catch (Exception error) { restore?.Invoke(); if (!IsLoaded || !DesktopVisual.IsVisible(this) || MusicErrors.ErrorCode(error) == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), key); else NoticeOutlet.Post(this, MusicErrors.ErrorText(error), key, level: "error"); }
    }
    private async void Choice_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (IsLoaded && Settings.CanEdit && sender is ComboBox { Tag: string key, SelectedValue: string value } box &&
            value != (key == "colorMode" ? Settings.AppearanceColorMode : Settings.AppearancePlaylistView))
            await SaveAsync("music." + key, () => Settings.SetAppearanceAsync(key, value),
                () => box.SelectedValue = key == "colorMode" ? Settings.AppearanceColorMode : Settings.AppearancePlaylistView);
    }
    private async void Palette_Committed(object? sender, ColorSelectionEventArgs e) => await SaveAsync("music.colorPalette", () => Settings.SetAppearanceAsync("colorPalette", e.Value), PaletteSelection.RestoreSelection);
}
