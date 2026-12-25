using MeowFilm.Desktop;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

internal sealed class NovelReaderWindow : DesktopWindow
{
    private readonly Grid host;
    private readonly FrameworkElement titleBar;
    private readonly Action<bool> dock;
    private readonly DesktopModalHost modalHost;
    private readonly NoticeStack notices;
    private readonly HashSet<object> noticeIdentities = [];
    private readonly NativeCaption caption;
    private readonly TaskCompletionSource closedTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private bool pin;

    internal NovelView ReaderView { get; }
    internal bool IsClosed { get; private set; }
    internal Task ClosedTask => closedTcs.Task;

    internal NovelReaderWindow(NovelView readerView, Action<bool> dock)
    {
        ReaderView = readerView;
        this.dock = dock;
        DesktopPresentation.SetIsVisible(readerView, true);
        DesktopPresentation.SetIsHostVisible(readerView, true);
        MinWidth = 360;
        MinHeight = 480;
        host = new Grid();
        host.RowDefinitions.Add(new RowDefinition { Height = new GridLength(40) });
        host.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        var bar = new Grid();
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var title = new TextBlock { Text = "小说阅读", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(16, 0, 0, 0) };
        bar.Children.Add(title);
        var actions = new StackPanel { Orientation = Orientation.Horizontal };
        var pinButton = new Button { Content = "置顶", Padding = new Thickness(10, 0, 10, 0) };
        pinButton.Click += (_, _) =>
        {
            if (IsClosed || IsWindowClosingOrClosed) return;
            pin = !pin;
            if (AppWindow.Presenter is OverlappedPresenter p) p.IsAlwaysOnTop = pin;
            pinButton.Content = pin ? "取消置顶" : "置顶";
        };
        var dockButton = new Button { Content = "收回主窗口", Padding = new Thickness(10, 0, 10, 0) };
        dockButton.Click += (_, _) => { if (!IsClosed && !IsWindowClosingOrClosed) this.dock(true); };
        var closeButton = new Button { Content = "关闭", Padding = new Thickness(10, 0, 10, 0) };
        closeButton.Click += (_, _) => { if (!IsClosed && !IsWindowClosingOrClosed) Close(); };
        actions.Children.Add(pinButton); actions.Children.Add(dockButton); actions.Children.Add(closeButton);
        Grid.SetColumn(actions, 1); bar.Children.Add(actions);
        titleBar = bar;
        Grid.SetRow(bar, 0); host.Children.Add(bar);
        Grid.SetRow(readerView, 1); host.Children.Add(readerView);
        modalHost = new DesktopModalHost { Style = (Microsoft.UI.Xaml.Style)DesktopVisual.Resource(host, "MeowFilm.DialogHost") };
        Grid.SetRowSpan(modalHost, 2);
        host.Children.Add(modalHost);
        notices = new NoticeStack();
        notices.NoticesChanged += (_, _) =>
        {
            if (notices.ActiveNotices.Count == 0) noticeIdentities.Clear();
        };
        var noticeLayer = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Top, MaxWidth = 460, Margin = new Thickness(24, 16, 24, 16) };
        noticeLayer.Children.Add(notices);
        Grid.SetRowSpan(noticeLayer, 2);
        host.Children.Add(noticeLayer);
        Content = host;
        AttachRoot();
        modalHost.Attach(this);
        NoticeOutlet.SetReceiver(Root, notice =>
        {
            noticeIdentities.Add(notice.Identity);
            notices.Show(notice.Identity, notice.Message, notice.Persistent, notice.Level);
        });
        NoticeOutlet.SetClearReceiver(Root, identity =>
        {
            noticeIdentities.Remove(identity);
            notices.Clear(identity);
        });
        caption = AttachCustomCaption(bar, isModalOpen: () => modalHost.IsOpen, headerControls: [actions]);
        Title = "小说阅读";
        Resize(520, 740);
        if (AppWindow.Presenter is OverlappedPresenter presenter) presenter.IsResizable = true;
    }

    protected override void OnClosed(EventArgs args)
    {
        IsClosed = true;
        noticeIdentities.Clear();
        caption.Dispose();
        ReaderView.Dispose();
        closedTcs.TrySetResult();
        base.OnClosed(args);
    }

    internal void PrepareClose()
    {
        if (!IsClosed)
        {
            modalHost.CloseAll(restoreFocus: false);
            var identities = noticeIdentities.ToArray();
            noticeIdentities.Clear();
            foreach (var identity in identities) notices.Clear(identity);
            NoticeOutlet.SetReceiver(Root, null);
            NoticeOutlet.SetClearReceiver(Root, null);
        }
        caption.Dispose();
    }

    internal Task<byte[]> CaptureReaderWindowPngAsync(CancellationToken cancellationToken) =>
        DesktopWindowCapture.CaptureWindowHandlePngAsync(Handle, cancellationToken);

    internal object BoundsState => IsClosed || IsWindowClosingOrClosed
        ? new { visible = false, state = DesktopWindowState.Normal.ToString(), width = 0d, height = 0d, alwaysOnTop = pin }
        : new { visible = IsVisible, state = WindowState.ToString(), width = host.ActualWidth, height = host.ActualHeight, alwaysOnTop = pin };
}
