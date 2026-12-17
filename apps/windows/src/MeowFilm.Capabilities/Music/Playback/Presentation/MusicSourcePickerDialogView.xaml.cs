using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSourcePickerDialogView : UserControl
{
    private readonly Action closeRequested;

    public MusicPlaybackCoordinator Playback { get; }

    public MusicSourcePickerDialogView(MusicPlaybackCoordinator playback, Action closeRequested)
    {
        Playback = playback;
        this.closeRequested = closeRequested;
        InitializeComponent();
    }

    private void SourceChoice_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not ButtonBase { Tag: MusicSourceChoice choice } button) return;
        button.Visibility = choice.Key == "auto" ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetItemStatus(button, choice.Current ? "当前" : choice.State);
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

    private async void LoadMoreSources_Click(object sender, RoutedEventArgs e) =>
        await RunAsync(Playback.LoadMoreSourcesAsync);

    private async Task RunAsync(Func<Task> work)
    { try { await work(); } catch (OperationCanceledException) { } catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error), Playback); } }

    private void CloseSources_Click(object sender, RoutedEventArgs e) => closeRequested();
}
