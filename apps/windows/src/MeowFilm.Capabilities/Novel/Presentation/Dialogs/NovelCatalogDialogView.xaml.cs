using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Capabilities;

public sealed class NovelCatalogChapterItem(NovelChapter chapter)
{
    public NovelChapter Chapter { get; } = chapter;
    public int Index => Chapter.Index;
    public string DisplayTitle => Chapter.Name;
    public Visibility PaidBadgeVisibility => Chapter.IsVip && !Chapter.IsPay ? Visibility.Visible : Visibility.Collapsed;
    public Visibility IsCurrentVisibility { get; set; } = Visibility.Collapsed;
}

public sealed partial class NovelCatalogDialogView : UserControl
{
    private NovelCatalogChapterItem[] ascending;
    private readonly Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh;
    private NovelCatalogChapterItem[] descending;
    private NovelCatalogChapterItem? selectedItem;
    private bool accepted;
    private CancellationToken lifetimeToken;
    private bool refreshing;
    private NovelCatalogChapterItem? currentItem;

    private NovelCatalogDialogView(IReadOnlyList<NovelChapter> chapters, int currentIndex, Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh = null)
    {
        this.refresh = refresh;
        InitializeComponent();
        ascending = chapters.Select(c => new NovelCatalogChapterItem(c)).ToArray();
        currentItem = ascending.Length == 0 ? null : ascending[Math.Clamp(currentIndex, 0, ascending.Length - 1)];
        CountText.Text = $"{ascending.Length} 章";
        descending = ascending.Reverse().ToArray();
        ChapterList.ItemsSource = ascending;
        if (ascending.Length > 0)
        {
            int idx = Array.IndexOf(ascending, currentItem);
            ChapterList.SelectedIndex = idx;
            selectedItem = ascending[idx];
            Loaded += (_, _) =>
            {
                if (ChapterList.SelectedItem is not null)
                    ChapterList.ScrollIntoView(ChapterList.SelectedItem);
            };
        }
        OpenButton.IsEnabled = ChapterList.SelectedItem is not null;
    }

    internal static async Task<int?> ShowAsync(
        FrameworkElement owner,
        IReadOnlyList<NovelChapter> chapters,
        int currentIndex,
        CancellationToken token, Func<CancellationToken, Task<IReadOnlyList<NovelChapter>>>? refresh = null, Action? onOpened = null)
    {
        token.ThrowIfCancellationRequested();
        var dialog = new NovelCatalogDialogView(chapters, currentIndex, refresh) { lifetimeToken = token };
        foreach (var item in dialog.ascending) item.IsCurrentVisibility = item.Index == currentIndex ? Visibility.Visible : Visibility.Collapsed;
        await DesktopModalHost.ShowSurfaceAsync(
            owner,
            dialog,
            dismissOnOutside: true,
            onOpened: () => { dialog.ChapterList.Focus(FocusState.Programmatic); onOpened?.Invoke(); },
            cancellationToken: token);
        return dialog.accepted && !token.IsCancellationRequested ? dialog.selectedItem?.Index : null;
    }

    private async void Refresh_Click(object sender, RoutedEventArgs e)
    {
        if (refresh is null || refreshing) return;
        refreshing = true; ((Button)sender).IsEnabled = false;
        try
        {
            var updated = await refresh(lifetimeToken);
            int current = selectedItem?.Index ?? currentItem?.Index ?? 0;
            ascending = updated.Select(c => new NovelCatalogChapterItem(c) { IsCurrentVisibility = c.Index == current ? Visibility.Visible : Visibility.Collapsed }).ToArray();
            descending = ascending.Reverse().ToArray();
            currentItem = ascending.FirstOrDefault(c => c.Index == current);
            CountText.Text = $"{ascending.Length} 章"; ChapterList.ItemsSource = ascending;
            if (currentItem is not null) ChapterList.SelectedItem = currentItem;
        }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, $"刷新目录失败：{error.Message}"); }
        finally { refreshing = false; if (sender is Button button) button.IsEnabled = true; }
    }

    private void ChapterList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not NovelCatalogChapterItem item) return;
        selectedItem = item; accepted = true; DesktopModalHost.CloseFor(this, this);
    }

    private void Ascending_Click(object sender, RoutedEventArgs e)
    {
        var current = ChapterList.SelectedItem as NovelCatalogChapterItem;
        ChapterList.ItemsSource = ascending;
        if (current is not null) ChapterList.SelectedItem = current;
    }

    private void Descending_Click(object sender, RoutedEventArgs e)
    {
        var current = ChapterList.SelectedItem as NovelCatalogChapterItem;
        ChapterList.ItemsSource = descending;
        if (current is not null) ChapterList.SelectedItem = current;
    }

    private void ScrollTop_Click(object sender, RoutedEventArgs e)
    {
        if (ChapterList.Items.Count > 0) ChapterList.ScrollIntoView(ChapterList.Items[0]);
    }

    private void ScrollBottom_Click(object sender, RoutedEventArgs e)
    {
        if (ChapterList.Items.Count > 0) ChapterList.ScrollIntoView(ChapterList.Items[^1]);
    }

    private void ScrollCurrent_Click(object sender, RoutedEventArgs e)
    {
        if (currentItem is not null) ChapterList.ScrollIntoView(currentItem);
    }

    private void ChapterList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        selectedItem = ChapterList.SelectedItem as NovelCatalogChapterItem;
        OpenButton.IsEnabled = selectedItem is not null;
    }

    private void ChapterList_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (ChapterList.SelectedItem is NovelCatalogChapterItem item)
        {
            selectedItem = item;
            accepted = true;
            DesktopModalHost.CloseFor(this, this);
        }
    }

    private void Open_Click(object sender, RoutedEventArgs e)
    {
        if (ChapterList.SelectedItem is not NovelCatalogChapterItem item) return;
        selectedItem = item;
        accepted = true;
        DesktopModalHost.CloseFor(this, this);
    }

    private void Cancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, this);
}
