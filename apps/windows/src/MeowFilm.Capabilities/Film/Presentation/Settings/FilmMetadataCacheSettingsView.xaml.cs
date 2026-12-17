using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public partial class FilmMetadataCacheSettingsView : UserControl
{
    private readonly FilmMetadataService service;
    public FilmMetadataCacheSettingsView(FilmMetadataService service)
    {
        this.service = service;
        InitializeComponent();
    }
    private async void Clear_Click(object sender, RoutedEventArgs e)
    {
        if (!IsLoaded || !MeowFilm.Desktop.DesktopVisual.IsVisible(this) || !Actions.IsEnabled || sender is not Button { Tag: string provider }) return;
        Actions.IsEnabled = false;
        try
        {
            await Task.WhenAll((provider == "both" ? new[] { "douban", "tmdb" } : [provider])
                .Select(value => service.ClearCacheAsync(value)));
            MeowFilm.Desktop.NoticeOutlet.Post(this, "缓存已清空");
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            MeowFilm.Core.Debug.DebugLog.Warn(MeowFilm.Core.Debug.DebugCategories.FilmCatalog, "metadata.cache", "clear.failed", error: error);
            MeowFilm.Desktop.NoticeOutlet.Post(this, "清理元数据缓存失败");
        }
        finally { Actions.IsEnabled = true; }
    }
}
