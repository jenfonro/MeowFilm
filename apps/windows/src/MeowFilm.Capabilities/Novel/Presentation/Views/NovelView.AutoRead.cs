using Microsoft.UI.Xaml;

namespace MeowFilm.Capabilities;

public sealed partial class NovelView
{
    internal string AutoReadToggleLabel => automatic ? "退出自动" : "自动阅读";

    private bool InterceptAutoReadPanelTap()
    {
        if (!automatic) return false;
        SetAutoReadPanelOpen(!IsAutoReadPanelOpen);
        return true;
    }

    private void SetAutoReadPanelOpen(bool open)
    {
        AutoReadPanel.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        AutoReadStatusEntryButton.Visibility = automatic && !open ? Visibility.Visible : Visibility.Collapsed;
    }

    private void AutoReadStatusEntry_Click(object sender, RoutedEventArgs e) => SetAutoReadPanelOpen(true);
}
