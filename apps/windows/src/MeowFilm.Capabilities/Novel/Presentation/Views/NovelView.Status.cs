using System.Globalization;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;

namespace MeowFilm.Capabilities;

public sealed partial class NovelView
{
    private readonly DispatcherTimer readerClockTimer = new();

    private void UpdateReaderStatusVisibility()
    {
        bool show = ReaderSurface.Visibility == Visibility.Visible && module.Session is { IntroStage: false };
        ReaderBottomStatusBar.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        ReaderTopStatusBar.Visibility = show && ReaderControls.Visibility != Visibility.Visible && activeReaderSheet is null
            ? Visibility.Visible : Visibility.Collapsed;
        SyncReaderClock();
        NotifyCaptionRegionsChanged();
    }

    private void SyncReaderClock()
    {
        bool visible = !disposed && IsLoaded && ReaderBottomStatusBar.Visibility == Visibility.Visible &&
            attachedWindow is { IsVisible: true, WindowState: not DesktopWindowState.Minimized } &&
            (isPopoutHost || (hostVisible && DesktopPresentation.GetIsVisible(this)));
        if (!visible) readerClockTimer.Stop();
        else if (!readerClockTimer.IsEnabled) RefreshReaderClock();
    }

    private void ReaderClockTimer_Tick(object? sender, object e) => RefreshReaderClock();

    private void RefreshReaderClock()
    {
        readerClockTimer.Stop();
        var now = DateTime.Now;
        ReaderTimeText.Text = now.ToString("HH:mm", CultureInfo.InvariantCulture);
        readerClockTimer.Interval = TimeSpan.FromTicks(TimeSpan.TicksPerMinute - now.Ticks % TimeSpan.TicksPerMinute);
        readerClockTimer.Start();
    }
}
