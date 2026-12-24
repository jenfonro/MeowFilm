using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Windows.System;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSourcePickerDialogView : UserControl
{
    private readonly Action closeRequested;
    private MenuFlyout? contextMenu;
    private bool switching;
    private double lastScrollOffset;
    private readonly PointerEventHandler wheelHandler;

    public MusicPlaybackCoordinator Playback { get; }

    public MusicSourcePickerDialogView(MusicPlaybackCoordinator playback, Action closeRequested)
    {
        Playback = playback;
        this.closeRequested = closeRequested;
        InitializeComponent();
        wheelHandler = SourceChoicesScroll_PointerWheelChanged;
        SourceChoicesScroll.AddHandler(UIElement.PointerWheelChangedEvent, wheelHandler, handledEventsToo: true);
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            contextMenu?.Hide();
            SourceChoicesScroll.RemoveHandler(UIElement.PointerWheelChangedEvent, wheelHandler);
        };
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        double targetHeight = double.IsFinite(availableSize.Height) ? availableSize.Height * 0.72 : availableSize.Height;
        var desired = base.MeasureOverride(new Size(availableSize.Width, targetHeight));
        return double.IsFinite(targetHeight) ? new Size(desired.Width, targetHeight) : desired;
    }

    private void UpdateListEnabled()
    {
        SourceChoicesList.IsHitTestVisible = !switching;
        SourceChoicesList.Opacity = switching ? 0.6 : 1;
    }

    private void SourceChoice_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not ButtonBase { Tag: MusicSourceChoice choice } button) return;
        AutomationProperties.SetItemStatus(button, choice.Current ? "当前" : "");
        DesktopCursor.SetShape(button, DesktopCursorShape.Hand);
    }

    private async void SourceChoice_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not ButtonBase { Tag: MusicSourceChoice choice } || switching || choice.Current) return;
        switching = true; UpdateListEnabled();
        try { await RunAsync(() => Playback.SelectSourceChoiceAsync(choice)); }
        finally { switching = false; UpdateListEnabled(); }
    }

    private void SourceChoice_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        if (sender is not FrameworkElement { Tag: MusicSourceChoice { CanExclude: true } choice } anchor) return;
        e.Handled = true;
        contextMenu?.Hide();
        var flyout = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        var excludeItem = new MenuFlyoutItem { Text = "不是这首歌（排除当前音源）" };
        excludeItem.Click += async (_, _) => await RunAsync(() => Playback.ExcludeSourceChoiceRecordingAsync(choice));
        flyout.Items.Add(excludeItem);
        MusicContentMenus.ApplyStyles(anchor, flyout);
        flyout.Closed += (_, _) => { if (ReferenceEquals(contextMenu, flyout)) contextMenu = null; };
        contextMenu = flyout;
        flyout.ShowAt(anchor, new FlyoutShowOptions { Position = e.GetPosition(anchor) });
    }

    private void TryLoadMore()
    {
        if (Playback.CanLoadMoreSources) _ = RunAsync(Playback.LoadMoreSourcesAsync);
    }

    private void SourceChoicesScroll_ViewChanged(object sender, ScrollViewerViewChangedEventArgs e)
    {
        double offset = SourceChoicesScroll.VerticalOffset;
        if (SourceChoicesScroll.ScrollableHeight > 0 && offset >= SourceChoicesScroll.ScrollableHeight - 32 && offset > lastScrollOffset) TryLoadMore();
        lastScrollOffset = offset;
    }

    private void SourceChoicesScroll_PointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        if (e.GetCurrentPoint(SourceChoicesScroll).Properties.MouseWheelDelta < 0 &&
            SourceChoicesScroll.VerticalOffset >= SourceChoicesScroll.ScrollableHeight - 32) TryLoadMore();
    }

    private void SourceChoicesScroll_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is VirtualKey.End or VirtualKey.PageDown or VirtualKey.Down &&
            SourceChoicesScroll.VerticalOffset >= SourceChoicesScroll.ScrollableHeight - 32) TryLoadMore();
    }

    private async void LoadMoreSources_Click(object sender, RoutedEventArgs e)
    {
        if (!Playback.CanLoadMoreSources) return;
        await RunAsync(Playback.LoadMoreSourcesAsync);
    }

    private async Task RunAsync(Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as FrameworkElement;
        try { await work(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(windowRoot ?? this, MusicErrors.ErrorText(error), Playback); }
    }

    private void CloseSources_Click(object sender, RoutedEventArgs e) => closeRequested();
}
