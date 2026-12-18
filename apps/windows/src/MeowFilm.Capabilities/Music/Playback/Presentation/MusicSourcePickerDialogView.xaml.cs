using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSourcePickerDialogView : UserControl
{
    private readonly Action closeRequested;
    private MenuFlyout? contextMenu;

    public MusicPlaybackCoordinator Playback { get; }

    public MusicSourcePickerDialogView(MusicPlaybackCoordinator playback, Action closeRequested)
    {
        Playback = playback;
        this.closeRequested = closeRequested;
        InitializeComponent();
        Unloaded += (_, _) => { if (!IsLoaded) contextMenu?.Hide(); };
    }

    private void SourceChoice_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not ButtonBase { Tag: MusicSourceChoice choice } button) return;
        button.Visibility = choice.Key == "auto" ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetItemStatus(button, choice.Current ? "当前" : "");
    }

    private async void SourceChoice_Click(object sender, RoutedEventArgs e)
    {
        if (sender is ButtonBase { Tag: MusicSourceChoice choice })
        {
            var windowRoot = XamlRoot?.Content as FrameworkElement;
            try { await Playback.SelectSourceChoiceAsync(choice); closeRequested(); }
            catch (OperationCanceledException) { }
            catch (Exception error) { NoticeOutlet.Post(windowRoot ?? this, MusicErrors.ErrorText(error), Playback); }
        }
    }

    private void SourceChoice_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        if (sender is not FrameworkElement { Tag: MusicSourceChoice { CanExclude: true } choice } anchor) return;
        e.Handled = true;
        contextMenu?.Hide();
        var flyout = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        var excludeItem = new MenuFlyoutItem { Text = "不是这首歌（排除此录音）" };
        excludeItem.Click += async (_, _) => await RunAsync(() => Playback.ExcludeSourceChoiceRecordingAsync(choice));
        flyout.Items.Add(excludeItem);
        MusicContentMenus.ApplyStyles(anchor, flyout);
        flyout.Closed += (_, _) => { if (ReferenceEquals(contextMenu, flyout)) contextMenu = null; };
        contextMenu = flyout;
        flyout.ShowAt(anchor, new FlyoutShowOptions { Position = e.GetPosition(anchor) });
    }

    private async void LoadMoreSources_Click(object sender, RoutedEventArgs e) =>
        await RunAsync(Playback.LoadMoreSourcesAsync);

    private async Task RunAsync(Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as FrameworkElement;
        try { await work(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(windowRoot ?? this, MusicErrors.ErrorText(error), Playback); }
    }

    private void CloseSources_Click(object sender, RoutedEventArgs e) => closeRequested();
}
