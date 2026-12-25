using MeowFilm.Desktop;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

internal sealed class NovelReaderWindow : DesktopWindow
{
    private readonly Grid host;
    private readonly FrameworkElement titleBar;
    private readonly Action dock;
    private readonly DesktopModalHost modalHost;
    private readonly NoticeStack notices;
    private readonly NativeCaption caption;
    private bool pin;

    internal NovelReaderWindow(UIElement reader, Action dock)
    {
        this.dock = dock;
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
        pinButton.Click += (_, _) => { pin = !pin; if (AppWindow.Presenter is OverlappedPresenter p) p.IsAlwaysOnTop = pin; pinButton.Content = pin ? "取消置顶" : "置顶"; };
        var dockButton = new Button { Content = "收回主窗口", Padding = new Thickness(10, 0, 10, 0) };
        dockButton.Click += (_, _) => this.dock();
        var closeButton = new Button { Content = "关闭", Padding = new Thickness(10, 0, 10, 0) };
        closeButton.Click += (_, _) => Close();
        actions.Children.Add(pinButton); actions.Children.Add(dockButton); actions.Children.Add(closeButton);
        Grid.SetColumn(actions, 1); bar.Children.Add(actions);
        titleBar = bar;
        Grid.SetRow(bar, 0); host.Children.Add(bar);
        Grid.SetRow(reader, 1); host.Children.Add(reader);
        modalHost = new DesktopModalHost { Style = (Microsoft.UI.Xaml.Style)DesktopVisual.Resource(host, "MeowFilm.DialogHost") };
        Grid.SetRowSpan(modalHost, 2);
        host.Children.Add(modalHost);
        notices = new NoticeStack();
        var noticeLayer = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Top, MaxWidth = 460, Margin = new Thickness(24, 16, 24, 16) };
        noticeLayer.Children.Add(notices);
        Grid.SetRowSpan(noticeLayer, 2);
        host.Children.Add(noticeLayer);
        Content = host;
        AttachRoot();
        modalHost.Attach(this);
        NoticeOutlet.SetReceiver(Root, notice => notices.Show(notice.Identity, notice.Message, notice.Persistent, notice.Level));
        NoticeOutlet.SetClearReceiver(Root, notices.Clear);
        caption = AttachCustomCaption(bar, isModalOpen: () => modalHost.IsOpen, headerControls: [actions]);
        Title = "小说阅读";
        Resize(520, 740);
        if (AppWindow.Presenter is OverlappedPresenter presenter) presenter.IsResizable = true;
    }

    internal Task<byte[]> CaptureReaderWindowPngAsync(CancellationToken cancellationToken) =>
        DesktopWindowCapture.CaptureWindowHandlePngAsync(Handle, cancellationToken);

    internal object BoundsState => new { visible = IsVisible, state = WindowState.ToString(), width = host.ActualWidth, height = host.ActualHeight, alwaysOnTop = pin };
}
