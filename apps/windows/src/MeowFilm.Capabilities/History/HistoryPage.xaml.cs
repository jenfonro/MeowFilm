using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class HistoryPageView : UserControl
{
    public HistoryPage Page { get; }

    public HistoryPageView(HistoryPage page)
    {
        Page = page ?? throw new ArgumentNullException(nameof(page));
        InitializeComponent();
        FilmBrowseHost.Content = new CatalogBrowseView(page.FilmController);
        page.PropertyChanged += PageChanged;
    }

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName != nameof(HistoryPage.SelectedTab)) return;
        if (Page.IsNovelSelected && NovelBrowseHost.Content is null)
            NovelBrowseHost.Content = new CatalogBrowseView(Page.NovelController);
    }

    internal void PostNotice(string message) => MeowFilm.Desktop.NoticeOutlet.Post(this, message);

    private async void Tab_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (sender is RadioButton { Tag: string tabId }) await Page.SelectTabAsync(tabId);
        }
        catch (OperationCanceledException) { }
        catch (Exception) { PostNotice("历史加载失败"); }
    }
}
