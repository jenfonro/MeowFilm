using System.ComponentModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class FilmSourcePicker : UserControl, INotifyPropertyChanged
{
    private FilmPlaybackPage? page;
    private bool listening;

    public FilmSourcePicker()
    {
        InitializeComponent();
        Loaded += (_, _) => Listen(true);
        Unloaded += (_, _) => { if (!IsLoaded) Listen(false); };
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));

    public FilmPlaybackPage? Page => page;
    public bool CanBrowse => page?.CanBrowseSources == true;
    public string TriggerLabel => page?.SelectedSource?.TriggerLabel is { Length: > 0 } trigger ? trigger
        : page?.SelectedSource?.Label is { Length: > 0 } label ? label
        : page?.SourcePlaceholder ?? "加载中…";
    public IReadOnlyList<FilmSelection> Options => page?.Sources ?? [];
    public bool ShowLoadMore => page?.HasMoreCandidates == true;
    public bool IsLoadingMore => page?.SearchingMore == true;
    internal bool IsOpen => OptionsFlyout?.IsOpen == true;

    internal void Bind(FilmPlaybackPage? value)
    {
        if (ReferenceEquals(page, value)) return;
        if (listening && page is not null) page.PropertyChanged -= PageChanged;
        page = value;
        listening = false;
        if (IsLoaded) Listen(true);
        Refresh();
    }

    private void Listen(bool attach)
    {
        if (attach == listening) return;
        if (page is not null)
        {
            if (attach) page.PropertyChanged += PageChanged;
            else page.PropertyChanged -= PageChanged;
        }
        listening = attach;
    }

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!ReferenceEquals(sender, page)) return;
        if (e.PropertyName is nameof(FilmPlaybackPage.Sources) or nameof(FilmPlaybackPage.SelectedSource)
            or nameof(FilmPlaybackPage.CanBrowseSources) or nameof(FilmPlaybackPage.HasMoreCandidates)
            or nameof(FilmPlaybackPage.SearchingMore) or nameof(FilmPlaybackPage.CanSearchMore)
            or nameof(FilmPlaybackPage.SourcePlaceholder) or "") Refresh();
    }

    private void Refresh()
    {
        Changed(nameof(Page));
        Changed(nameof(CanBrowse));
        Changed(nameof(TriggerLabel));
        Changed(nameof(Options));
        Changed(nameof(ShowLoadMore));
        Changed(nameof(IsLoadingMore));
    }

    private void Flyout_Opened(object? sender, object e)
    {
        OptionsPanel.MinWidth = Math.Max(180, TriggerButton.ActualWidth);
        Changed(nameof(IsOpen));
    }

    private void Flyout_Closed(object? sender, object e) => Changed(nameof(IsOpen));

    private async void Option_Click(object sender, ItemClickEventArgs e)
    {
        if (page is not { } current || e.ClickedItem is not FilmSelection selection) return;
        OptionsFlyout.Hide();
        if (selection == current.SelectedSource) return;
        try { await current.BrowseSourceAsync(selection); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (ReferenceEquals(page, current) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "来源加载失败"));
        }
    }

    private async void LoadMore_Click(object sender, RoutedEventArgs e)
    {
        if (page is not { } current || !current.CanSearchMore) return;
        try { await current.SearchMoreSourcesAsync(); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (ReferenceEquals(page, current) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "搜索失败，请重试"));
        }
    }
}
