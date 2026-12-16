using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
namespace MeowFilm.Capabilities;
public sealed partial class MusicCacheSettingsView : UserControl
{
    public MusicSettingsPageController Settings { get; }
    public MusicCacheSettingsView(MusicSettingsPageController settings) { Settings = settings; InitializeComponent(); }
    private async void ClearPlaybackCache_Click(object sender, RoutedEventArgs e)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await Settings.ClearPlaybackCacheAsync(); NoticeOutlet.Clear(windowRoot, "music.cache"); NoticeOutlet.Post(this, "播放缓存已清空"); }
        catch (Exception error) { NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), "music.cache"); }
    }
}
