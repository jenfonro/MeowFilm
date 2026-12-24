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
        CardBackground = new SolidColorBrush(isCurrent ? NovelTextStyle.AccentSoftColor(appearance) : NovelTextStyle.PanelCellColor(appearance));
        CardBorderBrush = new SolidColorBrush(isCurrent ? NovelTextStyle.AccentColor(appearance) : Windows.UI.Color.FromArgb(0, 0, 0, 0));
        CardBorderThickness = new Thickness(isCurrent ? 1 : 0);
        TitleForeground = new SolidColorBrush(isCurrent ? NovelTextStyle.AccentColor(appearance) : NovelTextStyle.PanelForeground(appearance));
    }

    internal void ApplyTheme(NovelAppearance appearance, bool isCurrent)
    {
        IsCurrent = isCurrent;
        CardBackground = new SolidColorBrush(isCurrent ? NovelTextStyle.AccentSoftColor(appearance) : NovelTextStyle.PanelCellColor(appearance));
        CardBorderBrush = new SolidColorBrush(isCurrent ? NovelTextStyle.AccentColor(appearance) : Windows.UI.Color.FromArgb(0, 0, 0, 0));
        CardBorderThickness = new Thickness(isCurrent ? 1 : 0);
        TitleForeground = new SolidColorBrush(isCurrent ? NovelTextStyle.AccentColor(appearance) : NovelTextStyle.PanelForeground(appearance));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CardBackground)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CardBorderBrush)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CardBorderThickness)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(TitleForeground)));
    }
}

public sealed partial class NovelCatalogDialogView : UserControl
{
    private readonly NovelCapability module;
    private readonly Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh;
    private NovelCatalogChapterItem[] ascending;
    private NovelCatalogChapterItem[] descending;
    private NovelCatalogChapterItem? selectedItem;
    private NovelCatalogChapterItem? currentItem;
    private ItemsWrapGrid? wrapGrid;
    private CancellationToken lifetimeToken;
    private bool accepted;
    private bool refreshing;
    private bool isDescending;
    private bool subscribed;
    private int currentIndex;

    private NovelCatalogDialogView(
        NovelCapability module,
        IReadOnlyList<NovelChapter> chapters,
        int currentIndex,
        Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh)
    {
        this.module = module;
        this.refresh = refresh;
        this.currentIndex = currentIndex;
        InitializeComponent();

        var appearance = module.Library.ReadingAppearance;
        ascending = chapters.Select(c => new NovelCatalogChapterItem(c, c.Index == currentIndex, appearance)).ToArray();
        descending = ascending.Reverse().ToArray();
        currentItem = ascending.FirstOrDefault(c => c.Index == currentIndex);
        CountText.Text = $"({ascending.Length})";
        RefreshButton.Visibility = refresh is null ? Visibility.Collapsed : Visibility.Visible;
        ChapterList.ItemsSource = ascending;
        ApplyTheme();

        Loaded += Dialog_Loaded;
        Unloaded += Dialog_Unloaded;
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
                dialog.UpdateItemWidth();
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
        UpdateItemWidth();
        if (currentItem is not null)
            ChapterList.ScrollIntoView(currentItem, ScrollIntoViewAlignment.Leading);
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
        GrabHandle.Background = new SolidColorBrush(NovelTextStyle.PanelBorderColor(a));
        HeadingText.Foreground = new SolidColorBrush(NovelTextStyle.PanelForeground(a));
        CountText.Foreground = new SolidColorBrush(NovelTextStyle.PanelMutedForeground(a));

        var cellBg = new SolidColorBrush(NovelTextStyle.PanelCellColor(a));
        var accentFg = new SolidColorBrush(NovelTextStyle.AccentColor(a));
        foreach (var btn in new[] { SortToggleButton, TopButton, BottomButton, RefreshButton })
        {
            btn.Background = cellBg;
            btn.Foreground = accentFg;
        }

        foreach (var item in ascending)
            item.ApplyTheme(a, item.Index == currentIndex);
    }

    private void WrapGrid_Loaded(object sender, RoutedEventArgs e)
    {
        wrapGrid = sender as ItemsWrapGrid;
        UpdateItemWidth();
    }

    private void ChapterList_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateItemWidth();

    private void UpdateItemWidth()
    {
        if (wrapGrid is null) return;
        double width = ChapterList.ActualWidth;
        if (width <= 0) return;
        wrapGrid.ItemWidth = Math.Max(140, Math.Floor((width - 8) / 2));
    }

    private async void Refresh_Click(object sender, RoutedEventArgs e)
    {
        if (refresh is null || refreshing) return;
        refreshing = true;
        RefreshButton.IsEnabled = false;
        RefreshButton.Content = "正在加载";
        try
        {
            var updated = await refresh(lifetimeToken);
            var a = module.Library.ReadingAppearance;
            ascending = updated.Select(c => new NovelCatalogChapterItem(c, c.Index == currentIndex, a)).ToArray();
            descending = ascending.Reverse().ToArray();
            currentItem = ascending.FirstOrDefault(c => c.Index == currentIndex);
            CountText.Text = $"({ascending.Length})";
            ChapterList.ItemsSource = isDescending ? descending : ascending;
            if (currentItem is not null)
                ChapterList.ScrollIntoView(currentItem, ScrollIntoViewAlignment.Leading);
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            NoticeOutlet.Post(this, $"刷新目录失败：{error.Message}");
        }
        finally
        {
            refreshing = false;
            RefreshButton.Content = "刷新";
            RefreshButton.IsEnabled = true;
        }
    }

    private void SortToggle_Click(object sender, RoutedEventArgs e)
    {
        isDescending = !isDescending;
        SortToggleButton.Content = isDescending ? "顺序" : "倒序";
        ChapterList.ItemsSource = isDescending ? descending : ascending;
        if (currentItem is not null)
            ChapterList.ScrollIntoView(currentItem, ScrollIntoViewAlignment.Leading);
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
        DesktopModalHost.CloseFor(this, this);
    }
}
