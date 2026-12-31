using System.ComponentModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

public sealed class NovelCatalogChapterItem : INotifyPropertyChanged
{
    public NovelChapter Chapter { get; }
    public int Index => Chapter.Index;
    public bool IsCurrent { get; private set; }
    public Brush CardBackground { get; private set; }
    public Brush CardBorderBrush { get; private set; }
    public Thickness CardBorderThickness { get; private set; }
    public Brush TitleForeground { get; private set; }

    public string DisplayTitle
    {
        get
        {
            if (Chapter.IsVip)
                return (Chapter.IsPay ? "🔓 " : "🔒 ") + Chapter.Name;
            return Chapter.Name;
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public NovelCatalogChapterItem(NovelChapter chapter, bool isCurrent, NovelAppearance appearance)
    {
        Chapter = chapter;
        IsCurrent = isCurrent;
        var selectedCardBg = NovelTextStyle.IsDark(appearance)
            ? Windows.UI.Color.FromArgb(255, 0x36, 0x3A, 0x40)
            : Windows.UI.Color.FromArgb(255, 0xFF, 0xFA, 0xEE);
        CardBackground = new SolidColorBrush(isCurrent ? selectedCardBg : NovelTextStyle.PanelCellColor(appearance));
        CardBorderBrush = new SolidColorBrush(isCurrent ? NovelTextStyle.PanelBorderColor(appearance) : Windows.UI.Color.FromArgb(0, 0, 0, 0));
        CardBorderThickness = new Thickness(isCurrent ? 1 : 0);
        TitleForeground = new SolidColorBrush(NovelTextStyle.PanelForeground(appearance));
    }

    internal void ApplyTheme(NovelAppearance appearance, bool isCurrent)
    {
        IsCurrent = isCurrent;
        var selectedCardBg = NovelTextStyle.IsDark(appearance)
            ? Windows.UI.Color.FromArgb(255, 0x36, 0x3A, 0x40)
            : Windows.UI.Color.FromArgb(255, 0xFF, 0xFA, 0xEE);
        CardBackground = new SolidColorBrush(isCurrent ? selectedCardBg : NovelTextStyle.PanelCellColor(appearance));
        CardBorderBrush = new SolidColorBrush(isCurrent ? NovelTextStyle.PanelBorderColor(appearance) : Windows.UI.Color.FromArgb(0, 0, 0, 0));
        CardBorderThickness = new Thickness(isCurrent ? 1 : 0);
        TitleForeground = new SolidColorBrush(NovelTextStyle.PanelForeground(appearance));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CardBackground)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CardBorderBrush)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CardBorderThickness)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(TitleForeground)));
    }
}

public sealed partial class NovelCatalogDialogView : UserControl
{
    private readonly NovelCapability module;
    private readonly bool isReaderDrawer;
    private readonly Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh;
    private NovelCatalogChapterItem[] ascending;
    private NovelCatalogChapterItem[] descending;
    private NovelCatalogChapterItem? selectedItem;
    private NovelCatalogChapterItem? currentItem;
    private CancellationToken lifetimeToken;
    private Action? requestClose;
    private bool accepted;
    private bool refreshing;
    private bool isDescending;
    private bool subscribed;
    private int currentIndex;

    private NovelCatalogDialogView(
        NovelCapability module,
        IReadOnlyList<NovelChapter> chapters,
        int currentIndex,
        Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh,
        bool isReaderDrawer = false)
    {
        this.module = module;
        this.refresh = refresh;
        this.isReaderDrawer = isReaderDrawer;
        this.currentIndex = currentIndex;
        InitializeComponent();
        if (isReaderDrawer)
        {
            Margin = new Thickness(0);
            MaxWidth = double.PositiveInfinity;
            RootCard.CornerRadius = new CornerRadius(0);
            RootCard.Padding = new Thickness(0);
            RootContent.Padding = new Thickness(20, 10, 20, 18);
            ReaderDrawerHairline.Visibility = Visibility.Visible;
            RootCard.BorderThickness = new Thickness(0);
            RootCard.Translation = System.Numerics.Vector3.Zero;
            RootCard.Shadow = null;
        }
        else
            RootCard.BorderThickness = new Thickness(1);

        var appearance = module.Library.ReadingAppearance;
        ascending = chapters.Select(c => new NovelCatalogChapterItem(c, c.Index == currentIndex, appearance)).ToArray();
        descending = ascending.Reverse().ToArray();
        currentItem = ascending.FirstOrDefault(c => c.Index == currentIndex);
        CountText.Text = ascending.Length == 0 ? "" : $"({ascending.Length})";
            UpdateEmptyActions();
        RefreshButton.Visibility = refresh is null ? Visibility.Collapsed : Visibility.Visible;
        ChapterList.ItemsSource = ascending;
        ApplyTheme();

        Loaded += Dialog_Loaded;
        Unloaded += Dialog_Unloaded;
    }

    internal int? AcceptedIndex => accepted && !lifetimeToken.IsCancellationRequested ? selectedItem?.Index : null;

    internal static NovelCatalogDialogView CreateSheet(
        NovelCapability module,
        IReadOnlyList<NovelChapter> chapters,
        int currentIndex,
        CancellationToken token,
        Action requestClose,
        Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh = null)
    {
        token.ThrowIfCancellationRequested();
        return new NovelCatalogDialogView(module, chapters, currentIndex, refresh, isReaderDrawer: true)
        {
            lifetimeToken = token,
            requestClose = requestClose
        };
    }

    internal void OnSheetOpened()
    {
        if (currentItem is not null)
            ChapterList.ScrollIntoView(currentItem, ScrollIntoViewAlignment.Leading);
        ChapterList.Focus(FocusState.Programmatic);
    }

    internal static async Task<int?> ShowAsync(
        FrameworkElement owner,
        NovelCapability module,
        IReadOnlyList<NovelChapter> chapters,
        int currentIndex,
        CancellationToken token,
        Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh = null,
        Action? onOpened = null)
    {
        token.ThrowIfCancellationRequested();
        var dialog = new NovelCatalogDialogView(module, chapters, currentIndex, refresh) { lifetimeToken = token };
        await DesktopModalHost.ShowSurfaceAsync(
            owner,
            dialog,
            dismissOnOutside: true,
            onOpened: () =>
            {
                if (dialog.currentItem is not null)
                    dialog.ChapterList.ScrollIntoView(dialog.currentItem, ScrollIntoViewAlignment.Leading);
                dialog.ChapterList.Focus(FocusState.Programmatic);
                onOpened?.Invoke();
            },
            cancellationToken: token,
            showScrim: false,
            horizontalAlignment: HorizontalAlignment.Center,
            verticalAlignment: VerticalAlignment.Bottom);
        return dialog.accepted && !token.IsCancellationRequested ? dialog.selectedItem?.Index : null;
    }

    private void Dialog_Loaded(object sender, RoutedEventArgs e)
    {
        if (!subscribed)
        {
            subscribed = true;
            module.Library.Changed += Library_Changed;
        }
        ApplyTheme();
    }

    private void Dialog_Unloaded(object sender, RoutedEventArgs e)
    {
        if (!subscribed) return;
        subscribed = false;
        module.Library.Changed -= Library_Changed;
    }

    private void Library_Changed(object? sender, EventArgs e)
    {
        if (e is NovelLibraryChangeEventArgs { Appearance: false }) return;
        if (DispatcherQueue.HasThreadAccess) ApplyTheme();
        else _ = DispatcherQueue.TryEnqueue(ApplyTheme);
    }

    private void ApplyTheme()
    {
        var a = module.Library.ReadingAppearance;
        RequestedTheme = NovelTextStyle.IsDark(a) ? ElementTheme.Dark : ElementTheme.Light;
        RootCard.Background = new SolidColorBrush(NovelTextStyle.PanelColor(a));
        RootCard.BorderBrush = new SolidColorBrush(NovelTextStyle.PanelBorderColor(a));
        if (isReaderDrawer)
            ReaderDrawerHairline.Background = new SolidColorBrush(DesktopTheme.GetIsHighContrast(this)
                ? SystemAppearance.GetElementColor(Windows.UI.ViewManagement.UIElementType.WindowText)
                : NovelTextStyle.HairlineColor(a));
        GrabHandle.Background = new SolidColorBrush(NovelTextStyle.PanelBorderColor(a));
        HeadingText.Foreground = new SolidColorBrush(NovelTextStyle.PanelForeground(a));
        CountText.Foreground = new SolidColorBrush(NovelTextStyle.PanelMutedForeground(a));

        var cellBg = new SolidColorBrush(NovelTextStyle.PanelCellColor(a));
        var fgBrush = new SolidColorBrush(NovelTextStyle.PanelForeground(a));
        var mutedBrush = new SolidColorBrush(NovelTextStyle.PanelMutedForeground(a));
        foreach (var btn in new[] { SortToggleButton, TopButton, BottomButton, RefreshButton })
        {
            btn.Background = cellBg;
            btn.Foreground = btn == RefreshButton && refreshing ? mutedBrush : fgBrush;
        }

        foreach (var item in ascending)
            item.ApplyTheme(a, item.Index == currentIndex);
    }

    private async void Refresh_Click(object sender, RoutedEventArgs e)
    {
        if (refresh is null || refreshing) return;
        refreshing = true;
        RefreshButton.IsEnabled = false;
        RefreshButton.Content = "正在加载";
        RefreshButton.Foreground = new SolidColorBrush(NovelTextStyle.PanelMutedForeground(module.Library.ReadingAppearance));
        try
        {
            var updated = await refresh(lifetimeToken);
            var a = module.Library.ReadingAppearance;
            ascending = updated.Select(c => new NovelCatalogChapterItem(c, c.Index == currentIndex, a)).ToArray();
            descending = ascending.Reverse().ToArray();
            currentItem = ascending.FirstOrDefault(c => c.Index == currentIndex);
            CountText.Text = ascending.Length == 0 ? "" : $"({ascending.Length})";
            UpdateEmptyActions();
            ChapterList.ItemsSource = isDescending ? descending : ascending;
            if (currentItem is not null)
                ChapterList.ScrollIntoView(currentItem, ScrollIntoViewAlignment.Leading);
        }
        catch (OperationCanceledException) { }
        catch (Exception)
        {
            NoticeOutlet.Post(this, "刷新目录失败，请重试");
        }
        finally
        {
            refreshing = false;
            RefreshButton.Content = "刷新";
            RefreshButton.Foreground = new SolidColorBrush(NovelTextStyle.PanelForeground(module.Library.ReadingAppearance));
            RefreshButton.IsEnabled = true;
        }
    }

    private void SortToggle_Click(object sender, RoutedEventArgs e)
    {
        isDescending = !isDescending;
        SortToggleButton.Content = isDescending ? "顺序" : "倒序";
        ChapterList.ItemsSource = isDescending ? descending : ascending;
    }

    private void UpdateEmptyActions()
    {
        var visibility = ascending.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        SortToggleButton.Visibility = visibility; TopButton.Visibility = visibility; BottomButton.Visibility = visibility;
    }

    private void ScrollTop_Click(object sender, RoutedEventArgs e)
    {
        if (ChapterList.Items.Count > 0)
            ChapterList.ScrollIntoView(ChapterList.Items[0]);
    }

    private void ScrollBottom_Click(object sender, RoutedEventArgs e)
    {
        if (ChapterList.Items.Count > 0)
            ChapterList.ScrollIntoView(ChapterList.Items[^1]);
    }

    private void ChapterList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not NovelCatalogChapterItem item) return;
        selectedItem = item;
        accepted = true;
        (requestClose ?? (() => DesktopModalHost.CloseFor(this, this)))();
    }
}
