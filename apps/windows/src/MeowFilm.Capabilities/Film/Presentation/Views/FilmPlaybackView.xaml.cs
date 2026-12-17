using MeowFilm.Core.Media;
using System.ComponentModel;
using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using MeowFilm.Media;
using Microsoft.UI.Windowing;
using Microsoft.UI;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public partial class FilmPlaybackView : UserControl
{
    private FilmPlaybackPage? boundPage, seekingPage;
    private FilmBufferedSlider? seekingSlider;
    private string? seekingIdentity;
    private FilmEpisodeDirectory? shownDirectory;
    private FilmListView? episodeList;
    private ScrollViewer? relatedScrollHost;
    private bool restoringPage, shownList;
    private FilmDirectoryDialogView? directory;
    private CancellationTokenSource? blockConfirmLifetime;
    private DesktopWindow? playerWindow;
    private bool pip, selectingControl, projectingSources, controlsSynced;
    private FilmVideoSurface? mediaSurface;
    private string? controlsIdentity;

    public FilmPlaybackPage? Page => boundPage;
    public event EventHandler<FilmCardActivatedEventArgs>? RecommendationRequested;
    internal bool IsPipActive => playerWindow is not null && pip;
    internal bool IsFullscreenActive => playerWindow is not null && !pip;
    internal UIElement? DebugPlayerWindowRoot => playerWindow is { IsVisible: true } w ? w.Root : null;
    internal void ClosePlayerWindow() => playerWindow?.Close();

    internal bool TrySetPip(bool enabled)
    {
        if (enabled)
        {
            if (IsPipActive) return true;
            if (boundPage is not { CanPlay: true, Session.HasOutput: true }) return false;
            OpenPlayerWindow(pictureInPicture: true);
            return IsPipActive;
        }
        if (IsPipActive) playerWindow?.Close();
        return !IsPipActive;
    }

    internal bool TrySetFullscreen(bool enabled)
    {
        if (enabled)
        {
            if (IsFullscreenActive) return true;
            if (boundPage is not { CanPlay: true }) return false;
            OpenPlayerWindow(pictureInPicture: false);
            return IsFullscreenActive;
        }
        if (IsFullscreenActive) playerWindow?.Close();
        return !IsFullscreenActive;
    }

    internal async Task<byte[]?> CapturePlayerWindowPngAsync(CancellationToken cancellationToken)
    {
        if (playerWindow is not { } window || !window.IsVisible) return null;
        return await DesktopWindowCapture.CaptureWindowHandlePngAsync(window.Handle, cancellationToken);
    }

    public FilmPlaybackView()
    {
        InitializeComponent();
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemKeySelector(RelatedItems, item => ((FilmCardItem)item).Id);
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemResourcesSelector(RelatedItems,
            item => MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(((FilmCardItem)item).Poster, ((FilmCardItem)item).Id));
        DataContextChanged += (_, _) =>
        {
            RememberPagePosition();
            MediaInfoPanel.Visibility = Visibility.Collapsed;
            CancelPlayerInput();
            if (boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; }
            directory?.Hide(); directory = null;
            blockConfirmLifetime?.Cancel();
            playerWindow?.Close();
            var nextPage = DataContext as FilmPlaybackPage;
            if (!ReferenceEquals(VideoHost.Content, nextPage?.Session.MediaView))
            {
                DetachControls();
                VideoHost.Content = null;
            }
            boundPage = nextPage;
            if (boundPage is not null && (IsLoaded || pip)) { boundPage.PropertyChanged += PageChanged; boundPage.Session.PropertyChanged += SessionChanged; }
            Bindings.Update();
            UpdateSourceSelections();
            if (boundPage is null) DetachMainInput(); else if (IsLoaded) AttachMainInput();
            controlsIdentity = null;
            controlsSynced = false;
            RestorePagePosition();
            RestoreDirectory();
            UpdateMedia();
        };
        Loaded += (_, _) =>
        {
            AttachMainInput();
            if (boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; boundPage.PropertyChanged += PageChanged; boundPage.Session.PropertyChanged += SessionChanged; }
            Bindings.Update(); UpdateSourceSelections(); UpdateLayoutMode(); UpdateMedia();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            DetachMainInput();
            MediaInfoPanel.Visibility = Visibility.Collapsed;
            RememberPagePosition();
            if (!pip)
            {
                if (boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; }
                blockConfirmLifetime?.Cancel();
                playerWindow?.Close();
                CancelPlayerInput(); DetachControls(); VideoHost.Content = null;
            }
        };
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) =>
        {
            if (Visibility != Visibility.Visible) { RememberPagePosition(); MediaInfoPanel.Visibility = Visibility.Collapsed; }
            else { RestorePagePosition(); UpdateMedia(); }
        });
        PageScroll.SizeChanged += (_, _) => UpdateDirectoryHeight();
        HeroActions.SizeChanged += (_, _) => UpdateMetadataHeight();
        RelatedItems.SizeChanged += (_, _) => UpdateRailButtons();
        RelatedItems.ScrollHostChanged += RelatedScrollHostChanged;
        PageScroll.ViewChanged += (_, _) =>
        {
            if (!restoringPage && DesktopVisual.IsVisible(this) && boundPage is { } page)
                page.PageOffset = PageScroll.VerticalOffset;
        };
        MetadataScroll.ViewChanged += (_, _) =>
        {
            if (!restoringPage && DesktopVisual.IsVisible(this) && boundPage is { } page)
                page.MetadataOffset = MetadataScroll.VerticalOffset;
        };
        InitializePlayerControls();
    }

    private void RememberPagePosition()
    {
        if (restoringPage || boundPage is not { } page) return;
        page.PageOffset = PageScroll.VerticalOffset;
        page.MetadataOffset = MetadataScroll.VerticalOffset;
        page.RecommendationOffset = RelatedScroll?.HorizontalOffset ?? 0;
    }

    private void RestorePagePosition()
    {
        restoringPage = true;
        var page = boundPage;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!ReferenceEquals(page, boundPage)) return;
            PageScroll.ChangeView(null, page?.PageOffset ?? 0, null, true);
            MetadataScroll.ChangeView(null, page?.MetadataOffset ?? 0, null, true);
            RelatedScroll?.ChangeView(page?.RecommendationOffset ?? 0, null, null, true);
            restoringPage = false;
        });
    }

    private void OnSizeChanged(object sender, SizeChangedEventArgs e) => UpdateLayoutMode();

    private void UpdateLayoutMode()
    {
        bool stacked = ActualWidth < 840;
        PageContent.Margin = new(stacked ? 24 : 32, 12, stacked ? 24 : 32, 32);
        PlayerColumn.Width = new(1.85, GridUnitType.Star);
        HeroGutter.Width = new(stacked ? 0 : 24);
        MetadataColumn.Width = stacked ? new(0) : new(1, GridUnitType.Star);
        HeroRowGutter.Height = new(stacked ? 20 : 0);
        Grid.SetColumn(MetadataPanel, stacked ? 0 : 2);
        Grid.SetRow(MetadataPanel, stacked ? 2 : 0);
        UpdateMetadataHeight();
        UpdateRailButtons();
    }

    private void Player_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateMetadataHeight();
    }

    private void UpdateMetadataHeight()
    {
        if (MetadataPanel is not null)
        {
            MetadataPanel.Height = ActualWidth < 840 ? double.NaN : PlayerSlot.ActualHeight;
            MetadataOverlay.MinHeight = ActualWidth < 840 ? 300 : PlayerSlot.ActualHeight;
            bool wrapped = ActualWidth >= 840 && HeroActions.ActualHeight > 44;
            MetadataContent.Margin = new(20, wrapped ? 12 : 22, 20, wrapped ? 12 : 22);
            HeroActions.Margin = new(0, wrapped ? 8 : 14, 0, wrapped ? 8 : 16);
        }
    }

    private void HorizontalLayout_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage page) return;
        page.SetListLayout(false);
        HorizontalLayout.IsChecked = page.IsHorizontalLayout;
    }

    private void SessionChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!ReferenceEquals(sender, boundPage?.Session)) return;
        if (e.PropertyName is nameof(FilmPlaybackSession.Position) or nameof(FilmPlaybackSession.Duration) or nameof(FilmPlaybackSession.BufferedFraction)) UpdatePlayerProgress();
        else if (string.IsNullOrEmpty(e.PropertyName)) { UpdateControlSelections(); UpdateMedia(); }
    }

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!ReferenceEquals(sender, boundPage)) return;
        if (e.PropertyName == nameof(FilmPlaybackPage.ReportFailed) && boundPage?.ReportFailed == true)
            NoticeOutlet.Post(this, "观看上报失败", boundPage);
        UpdateSourceSelections();
        if (directory is { } dialog && boundPage is { } page)
        {
            if (dialog.IsCurrent(page)) dialog.RefreshCurrent();
            else { dialog.Hide(); directory = null; }
        }
        RestoreDirectory(); UpdateMedia(); UpdateMediaInfo();
    }

    private void RestoreDirectory()
    {
        bool showingList = boundPage?.ShowEpisodeList == true;
        bool changedLayout = showingList && !shownList;
        shownList = showingList;
        bool changedDirectory = !ReferenceEquals(shownDirectory, boundPage?.EpisodeDirectory);
        if (!changedLayout && !changedDirectory) return;
        if (changedDirectory)
        {
            shownDirectory = boundPage?.EpisodeDirectory;
            DirectoryHost.Children.Clear();
            episodeList = null;
            if (shownDirectory is { } selected && boundPage is { } page)
            {
                if (page.DirectoryView is not { } view)
                {
                    view = new FilmEpisodeDirectoryView(page, selected);
                    view.EpisodeActivated += async episode =>
                    {
                        if (boundPage is { } current)
                            await ExecuteAsync(current, () => current.SelectEpisodeAsync(episode));
                    };
                    view.CandidateActivated += async candidate =>
                    {
                        if (boundPage is { } current)
                            await ExecuteAsync(current, () => current.SelectCandidateAsync(candidate.Id), "候选播放失败");
                    };
                    view.LoadMoreRequested += async () =>
                    {
                        if (boundPage is { } current)
                            await ExecuteAsync(current, current.LoadMoreEpisodesAsync, "加载更多选集失败");
                    };
                    page.DirectoryView = view;
                }
                else
                {
                    view.BindPage(page);
                }
                DirectoryHost.Children.Add(view);
                episodeList = view.EpisodeListControl;
            }
        }
        UpdateDirectoryHeight();
    }

    private void UpdateDirectoryHeight()
    {
        if (episodeList is { } list) list.MaxHeight = PageScroll.ActualHeight;
    }

    private void UpdateMedia()
    {
        if (boundPage is not { } page)
        {
            if (!controlsSynced) { controlsSynced = true; UpdateControlSelections(); }
            return;
        }
        if (!controlsSynced || controlsIdentity != page.Session.MediaIdentity)
        {
            controlsSynced = true;
            controlsIdentity = page.Session.MediaIdentity;
            ClosePlayerMenus();
            CancelSeek();
            UpdateControlSelections();
        }
        // Mount the stable composition surface before the first committed frame.
        // In PiP mode, keep the floating window open while a transition (e.g. Next/Switch/Retry) is actively loading.
        if (pip ? !page.Session.OwnsNativeMedia && !page.PlayerBusy : !IsLoaded)
        {
            DetachControls();
            VideoHost.Content = null;
            if (pip || !page.CanPlay) playerWindow?.Close();
        }
        else if (page.Session.MediaView is FilmVideoSurface surface)
        {
            if (!ReferenceEquals(mediaSurface, surface))
            {
                DetachControls();
                VideoPicture.Children.Remove(PlayerOverlay);
                mediaSurface = surface;
                surface.Content = PlayerOverlay;
            }
            if (!ReferenceEquals(VideoHost.Content, surface)) VideoHost.Content = surface;
        }
        else
        {
            DetachControls();
            if (!ReferenceEquals(VideoHost.Content, page.Session.MediaView)) VideoHost.Content = page.Session.MediaView;
        }
        UpdatePlayerState();
        UpdateMediaInfo();
    }
    private void UpdateControlSelections()
    {
        selectingControl = true;
        try
        {
            double rate = boundPage?.Session.PlaybackRate ?? 1;
            foreach (var button in RateBox.Children.OfType<Button>())
            {
                bool selected = button.Tag is string value && double.Parse(value, CultureInfo.InvariantCulture) == rate;
                SetPlayerButtonActive(button, selected);
                AutomationProperties.SetItemStatus(button, selected ? "已选中" : "");
            }
            foreach (var button in AspectBox.Children.OfType<Button>())
            {
                string? value = button.Tag as string;
                bool selected = string.Equals(value, boundPage?.Session.PlaybackAspect ?? "default", StringComparison.Ordinal);
                SetPlayerButtonActive(button, selected);
                AutomationProperties.SetItemStatus(button, selected ? "已选中" : "");
            }
            ShortVideoRateButton.Content = rate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
        }
        finally { selectingControl = false; }
    }

    private async Task ExecuteAsync(FilmPlaybackPage page, Func<Task> operation, string failure = "操作失败，请重试")
    {
        try { await operation(); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (ReferenceEquals(boundPage, page)) NoticeOutlet.Post(this, FilmPlaybackError.Message(error, failure));
        }
    }

    private Task ActAsync(string action, object? parameters = null, string failure = "操作失败，请重试") =>
        DataContext is FilmPlaybackPage page ? ExecuteAsync(page, () => page.Session.CommandAsync(action, parameters), failure) : Task.CompletedTask;
    private async void Play_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, () => page.Session.PlayAsync(page), "播放操作失败");
    }
    private async void PauseOrResume_Click(object sender, RoutedEventArgs e)
    {

        ShowPlayerControls();
        if (DataContext is FilmPlaybackPage { Session.HasOutput: true } page) await ExecuteAsync(page, page.Session.PauseAsync, "播放操作失败");
    }
    private async void Previous_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, () => page.Session.StepAsync(page, false), "操作失败，请重试");
    }
    private async void Next_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, () => page.Session.StepAsync(page, true), "操作失败，请重试");
    }
    private async void Switch_Click(object sender, RoutedEventArgs e)
    {

        if (boundPage is { } page && !page.PlayerActionPending("switch"))
            await ExecuteAsync(page, () => page.Session.SwitchSourceAsync(page), "操作失败，请重试");
    }
    private async void RetryMedia_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page)
            await ExecuteAsync(page, () => page.Session.RetryAsync(page), "取址失败");
    }

    private async void RetryLoading_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page)
            await ExecuteAsync(page, () => page.Session.CommandAsync("browse.refresh"), "加载失败");
    }
    private async void Block_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanBlockAttempt: true } page || blockConfirmLifetime is not null) return;
        string? occurrenceId = page.Session.BlockOccurrenceId;
        if (string.IsNullOrEmpty(occurrenceId)) return;
        using var cts = new CancellationTokenSource();
        blockConfirmLifetime = cts;
        var request = new DesktopDialogRequest
        {
            Title = "片源错误",
            Message = string.IsNullOrEmpty(page.Title)
                ? "屏蔽当前片源并尝试切换其他片源？"
                : $"屏蔽《{page.Title}》当前片源并尝试切换其他片源？",
            PrimaryButtonText = "屏蔽并换源",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close
        };
        bool confirmed;
        try
        {
            confirmed = await DesktopModalHost.ShowDialogAsync(PlayerOverlay, request, cts.Token) == DesktopDialogResult.Primary;
        }
        catch (OperationCanceledException) { return; }
        finally { if (ReferenceEquals(blockConfirmLifetime, cts)) blockConfirmLifetime = null; }
        if (!confirmed || !ReferenceEquals(boundPage, page)) return;
        await ExecuteAsync(page, () => page.Session.BlockSourceAsync(page, occurrenceId, false), "片源屏蔽保存失败");
    }
    private void Pan_Click(object sender, RoutedEventArgs e)
    {

        if (boundPage is { } page && sender is Button button)
            ShowMenu(button, page.PlayerPanOptions, "pan");
    }
    private void Quality_Click(object sender, RoutedEventArgs e)
    {

        if (boundPage is { } page && sender is Button button)
            ShowMenu(button, page.PlayerQualityOptions, "quality");
    }
    private void ShowMenu(Button button, IReadOnlyList<FilmPlayerOption> options, string action)
    {
        if (boundPage is not { } page || options.Count == 0) return;
        bool opening = extraMenuAnchor != button || ExtraMenuPanel.Visibility != Visibility.Visible;
        ClosePlayerMenus();
        MediaInfoPanel.Visibility = Visibility.Collapsed;
        if (!opening) { ShowPlayerControls(); return; }
        extraMenuAnchor = button;
        foreach (var choice in options)
        {
            var item = new Button
            {
                Content = choice.Label,
                Tag = choice,
                Style = (Style)Application.Current.Resources["Film.PlayerMenuOption"],
                Margin = new Thickness(0)
            };
            SetPlayerButtonActive(item, choice.IsSelected);
            AutomationProperties.SetName(item, choice.Label);
            AutomationProperties.SetItemStatus(item, choice.IsSelected ? "已选中" : "");
            item.Click += async (_, _) =>
            {
                ClosePlayerMenus();
                if (ReferenceEquals(boundPage, page) && !choice.IsSelected && !page.PlayerActionPending(action, choice.Value))
                    await ExecuteAsync(page, () => action == "pan"
                        ? page.Session.ChangePanAsync(page, choice.Value) : page.Session.ChangeQualityAsync(page, choice.Value));
            };
            ExtraMenuItems.Children.Add(item);
        }
        ExtraMenuPanel.Visibility = Visibility.Visible;
        SetPlayerButtonActive(button, true);
        AutomationProperties.SetItemStatus(button, "已展开");
        PositionPlayerMenus();
        ShowPlayerControls();
    }
    private async void SearchMoreSources_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanSearchMore: true } page) return;
        await ExecuteAsync(page, page.SearchMoreSourcesAsync, "搜索失败，请重试");
    }
    private async void Reconnect_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, page.Session.ReconnectAsync, "重连失败");
    }
    private async void Favorite_Changed(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanFavorite: true } page) return;
        await ExecuteAsync(page, page.ToggleFavoriteAsync, "收藏保存失败");
    }
    private async void Preview_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox box) return;
        try { await ActAsync("preview", new { enabled = box.IsChecked == true }, "点映设置保存失败"); }
        finally { if (boundPage is { } page) box.IsChecked = page.PreviewEpisodes; }
    }
    private async void ShortVideo_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not ToggleButton box || Page?.HasExecution != true) return;
        try { await ActAsync("shortvideo", new { enabled = box.IsChecked == true }); }
        finally { if (boundPage is { } page) box.IsChecked = page.ShortVideo; }
    }
    private void Volume_Changed(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (boundPage is not { Session.HasOutput: true } page) return;
        int next = (int)Math.Round(e.NewValue);
        if (page.Session.Volume != next) page.Session.Volume = next;
    }
    private void UpdateSourceSelections()
    {
        projectingSources = true;
        try
        {
            if (!ReferenceEquals(SourcePicker.ItemsSource, boundPage?.Sources)) SourcePicker.ItemsSource = boundPage?.Sources;
            if (!ReferenceEquals(LinePicker.ItemsSource, boundPage?.Lines)) LinePicker.ItemsSource = boundPage?.Lines;
            SourcePicker.SelectedItem = boundPage?.SelectedSource;
            LinePicker.SelectedItem = boundPage?.SelectedLine;
        }
        finally { projectingSources = false; }
    }
    private async void Source_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!projectingSources && DataContext is FilmPlaybackPage { Applying: false } page &&
            SourcePicker.SelectedItem is FilmSelection value && value != page.SelectedSource)
        {
            try { await ExecuteAsync(page, () => page.BrowseSourceAsync(value), "来源加载失败"); }
            finally { UpdateSourceSelections(); }
        }
    }
    private async void Line_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!projectingSources && DataContext is FilmPlaybackPage { Applying: false } page &&
            LinePicker.SelectedItem is FilmSelection value && value != page.SelectedLine)
        {
            try { await ExecuteAsync(page, () => page.BrowseLineAsync(value), "线路加载失败"); }
            finally { UpdateSourceSelections(); }
        }
    }
    private async void Season_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page && sender is Button { Tag: FilmSelection value } &&
            value.Season != page.SelectedSeason?.Season)
            await ExecuteAsync(page, () => page.BrowseSeasonAsync(value), "季度加载失败");
    }
    private async void MetadataMapping_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page && sender is Button { Tag: FilmSelection value })
            await ExecuteAsync(page, () => page.BrowseMetadataMappingAsync(value), "分季映射加载失败");
    }
    private async void Directory_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanBrowseRaw: true } page || directory is not null) return;
        FilmDirectoryDialogView? dialog = null;
        try
        {
            dialog = new FilmDirectoryDialogView(this, page);
            directory = dialog;
            await dialog.ShowAsync();
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (ReferenceEquals(boundPage, page)) NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "原始目录打开失败"));
        }
        finally { if (dialog is not null && ReferenceEquals(directory, dialog)) directory = null; }
    }
    private void Seek_Begin(object? sender, EventArgs e) => BeginSeek((FilmBufferedSlider)sender!);
    private void BeginSeek(FilmBufferedSlider slider)
    {
        if (boundPage is not { Session.CanSeek: true } page) return;
        seekingPage = page; seekingIdentity = page.Session.MediaIdentity; seekingSlider = slider;
        ShowPlayerControls(); PreviewSeek(page, slider.Value);
    }
    private async void Seek_End(object? sender, EventArgs e) => await CommitSeekAsync(sender!);
    private async Task CommitSeekAsync(object sender)
    {
        if (seekingPage is not { } page || seekingSlider is not { } slider || !ReferenceEquals(sender, slider)) return;
        double target = slider.Value;
        bool current = ReferenceEquals(page, boundPage) && page.Session.MediaIdentity == seekingIdentity;
        seekingPage = null; seekingSlider = null; seekingIdentity = null;
        if (current) await ExecuteAsync(page, () => page.Session.SeekAsync(target), "跳转失败");
        UpdatePlayerProgress(); ShowPlayerControls();
    }
    private void Seek_Cancelled(object? sender, EventArgs e) { if (ReferenceEquals(sender, seekingSlider)) CancelSeek(); }
    private void Seek_LostFocus(object sender, RoutedEventArgs e) { if (ReferenceEquals(sender, seekingSlider)) CancelSeek(); }
    private void CancelSeek() { seekingPage = null; seekingSlider = null; seekingIdentity = null; UpdatePlayerProgress(); }
    private void Seek_Preview(object sender, RangeBaseValueChangedEventArgs e)
    { if (seekingPage is { } page && ReferenceEquals(sender, seekingSlider)) PreviewSeek(page, e.NewValue); }
    private void PreviewSeek(FilmPlaybackPage page, double position) => PlayerTime.Text = $"{FilmJson.Time(position)} / {FilmJson.Time(page.Session.Duration)}";
    private static bool IsSeekKey(VirtualKey key) => key is VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down or VirtualKey.PageUp or VirtualKey.PageDown or VirtualKey.Home or VirtualKey.End;
    private void Seek_KeyDown(object sender, KeyRoutedEventArgs e)
    { if (IsSeekKey(e.Key) && !e.KeyStatus.WasKeyDown) BeginSeek((FilmBufferedSlider)sender!); }
    private async void Seek_KeyUp(object sender, KeyRoutedEventArgs e)
    { if (!IsSeekKey(e.Key)) return; e.Handled = true; await CommitSeekAsync(sender); }
    private async void RateOption_Click(object sender, RoutedEventArgs e)
    {
        if (selectingControl || DataContext is not FilmPlaybackPage { Session.HasOutput: true } page ||
            sender is not Button { Tag: string text }) return;
        string? identity = page.Session.MediaIdentity;
        try
        {
            await page.Session.RateAsync(double.Parse(text, CultureInfo.InvariantCulture));
            if (ReferenceEquals(page, boundPage) && identity == page.Session.MediaIdentity)
                UpdateControlSelections();
        }
        catch (Exception error)
        {
            if (!ReferenceEquals(page, boundPage) || identity != page.Session.MediaIdentity) return;
            if (error is not OperationCanceledException) NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "倍速设置失败"));
        }
    }
    private async void AspectOption_Click(object sender, RoutedEventArgs e)
    {
        if (selectingControl || DataContext is not FilmPlaybackPage { Session.HasOutput: true } page ||
            sender is not Button { Tag: string tag }) return;
        string? value = tag == "default" ? null : tag;
        string? identity = page.Session.MediaIdentity;
        try
        {
            await page.Session.AspectAsync(value);
            if (ReferenceEquals(page, boundPage) && identity == page.Session.MediaIdentity)
                UpdateControlSelections();
        }
        catch (Exception error)
        {
            if (!ReferenceEquals(page, boundPage) || identity != page.Session.MediaIdentity) return;
            if (error is not OperationCanceledException) NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "比例设置失败"));
        }
    }
    private void Fullscreen_Click(object sender, RoutedEventArgs e) {  ToggleFullscreen(); }
    private void Pip_Click(object sender, RoutedEventArgs e)
    {

        if (playerWindow is not null && pip) playerWindow.Close(); else OpenPlayerWindow(true);
    }
    private void ToggleFullscreen()
    {
        if (playerWindow is not null && !pip) playerWindow.Close(); else OpenPlayerWindow(false);
    }
    private void OpenPlayerWindow(bool pictureInPicture)
    {
        if (boundPage is not { CanPlay: true } page || pictureInPicture && !page.Session.HasOutput) return;
        ClosePlayerMenus(); playerWindow?.Close();
        Grid? host = null;
        FilmPlayerWindow? dialog = null;
        DesktopModalHost? modalHost = null;
        bool restored = false;
        void Restore()
        {
            if (restored) return;
            restored = true; ClosePlayerMenus(); CancelPlayerInput();
            modalHost?.CloseAll(restoreFocus: false);
            if (host is not null) host.PreviewKeyDown -= PlayerWindow_KeyDown;
            host?.Children.Remove(PlayerFrame);
            VideoHost.IsTabStop = false;
            if (!ReferenceEquals(PlayerSlot.Child, PlayerFrame)) PlayerSlot.Child = PlayerFrame;
            page.Session.RetainOwner(page, null);
            if (dialog is not null && ReferenceEquals(playerWindow, dialog)) { playerWindow = null; pip = false; }
            if (!IsLoaded && boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; }
            if (IsLoaded && boundPage is not null) AttachMainInput();
            UpdatePlayerWindowState(); UpdateLayoutMode(); UpdateMedia(); ShowPlayerControls();
        }
        try
        {
            PlayerSlot.Child = null;
            host = new Grid { Background = new SolidColorBrush(Colors.Black), DataContext = page };
            host.Children.Add(PlayerFrame);
            dialog = new FilmPlayerWindow(host) { Title = page.Title, MinWidth = 380, MinHeight = 214 };
            modalHost = new DesktopModalHost { Style = DesktopVisual.TryAppStyle("MeowFilm.DialogHost") };
            host.Children.Add(modalHost);
            modalHost.Attach(dialog);
            host.PreviewKeyDown += PlayerWindow_KeyDown;
            dialog.Resize(640, 360);
            dialog.AppWindow.SetPresenter(pictureInPicture ? AppWindowPresenterKind.CompactOverlay : AppWindowPresenterKind.FullScreen);
            playerWindow = dialog; pip = pictureInPicture;
            UpdatePlayerWindowState();
            dialog.Closing += (_, _) => Restore();
            dialog.Closed += async (_, _) =>
            {
                Restore(); await ExecuteAsync(page, () => page.Session.EndRetainedOwnerAsync(page), "停止画中画失败");
            };
            dialog.Activate();
            VideoHost.IsTabStop = true; VideoHost.UseSystemFocusVisuals = false; VideoHost.Focus(FocusState.Programmatic);
            if (pictureInPicture) page.Session.RetainOwner(page, dialog);
            ShowPlayerControls();
        }
        catch { Restore(); dialog?.Close(); NoticeOutlet.Post(this, "播放器窗口打开失败"); }
    }
    private sealed class FilmPlayerWindow : DesktopWindow
    {
        internal FilmPlayerWindow(Grid root) { Content = root; AttachRoot(); }
    }
    private void ShortVideo_Tapped(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = true;
        SchedulePictureClick();
    }
    private async void Swipe_Completed(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        e.Handled = true; await SwipeAsync(e.Cumulative.Translation.Y);
    }
    private async void ShortVideo_Wheel(object sender, PointerRoutedEventArgs e)
    {
        e.Handled = true;
        if (DataContext is FilmPlaybackPage { ShortVideo: true })
            await SwipeAsync(e.GetCurrentPoint(ShortVideoGesture).Properties.MouseWheelDelta > 0 ? -80 : 80);
    }

    private Task SwipeAsync(double distance)
    {
        if (DataContext is not FilmPlaybackPage { ShortVideo: true } page || Math.Abs(distance) < 48) return Task.CompletedTask;
        return ExecuteAsync(page, () => page.Session.CommandAsync(distance < 0 ? "next" : "previous"));
    }

    private void ListLayout_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page)
        {
            page.SetListLayout(true);
            ListLayout.IsChecked = page.IsListLayout;
        }
    }

    private void Overview_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page) page.ToggleOverview();
    }

    private void Recommendation_Click(object sender, RoutedEventArgs e)
    {

        if (sender is Button { Tag: FilmCardItem item })
            RecommendationRequested?.Invoke(this, new(item));
    }

    private void RelatedPrevious_Click(object sender, RoutedEventArgs e) => PageRail(RelatedScroll, -1);
    private void RelatedNext_Click(object sender, RoutedEventArgs e) => PageRail(RelatedScroll, 1);

    private ScrollViewer? RelatedScroll => RelatedItems.ScrollHost;

    private static void PageRail(ScrollViewer? rail, int direction)
    {
        if (rail is null) return;
        rail.ChangeView(rail.HorizontalOffset + direction * rail.ViewportWidth * .85, null, null);
    }

    private void RelatedScrollHostChanged(object? sender, EventArgs e)
    {
        var scroll = RelatedScroll;
        if (ReferenceEquals(relatedScrollHost, scroll)) return;
        if (relatedScrollHost is not null) { relatedScrollHost.ViewChanged -= Rail_ScrollChanged; relatedScrollHost.SizeChanged -= Rail_SizeChanged; }
        relatedScrollHost = scroll;
        if (scroll is not null)
        {
            scroll.ViewChanged += Rail_ScrollChanged;
            scroll.SizeChanged += Rail_SizeChanged;
            if (scroll.IsLoaded)
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (ReferenceEquals(relatedScrollHost, scroll))
                    {
                        scroll.ChangeView(boundPage?.RecommendationOffset ?? 0, null, null, true);
                        UpdateRailButtons();
                    }
                });
            }
            else
            {
                RoutedEventHandler? onLoaded = null;
                onLoaded = (_, _) =>
                {
                    scroll.Loaded -= onLoaded;
                    if (ReferenceEquals(relatedScrollHost, scroll))
                    {
                        scroll.ChangeView(boundPage?.RecommendationOffset ?? 0, null, null, true);
                        UpdateRailButtons();
                    }
                };
                scroll.Loaded += onLoaded;
            }
        }
        UpdateRailButtons();
    }

    private void Rail_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateRailButtons();

    private void Rail_ScrollChanged(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        if (!restoringPage && DesktopVisual.IsVisible(this) && boundPage is { } page && sender is ScrollViewer scroll)
            page.RecommendationOffset = scroll.HorizontalOffset;
        UpdateRailButtons();
    }

    private void UpdateRailButtons()
    {
        if (RelatedNext is null) return;
        RelatedPrevious.IsEnabled = (RelatedScroll?.HorizontalOffset ?? 0) > .5;
        RelatedNext.IsEnabled = RelatedScroll is { } scroll && scroll.ScrollableWidth > .5 && scroll.ScrollableWidth - scroll.HorizontalOffset > .5;
    }


    internal bool DebugControlsVisible => PlayerChrome is not null && PlayerChrome.Visibility == Visibility.Visible && PlayerChrome.Opacity > 0.01 && (!shortVideoMode || ShortVideoChrome.Visibility == Visibility.Visible);
    internal string DebugActivePlayerPanel => SettingsPanel.Visibility == Visibility.Visible ? "settings" : ExtraMenuPanel.Visibility == Visibility.Visible && ReferenceEquals(extraMenuAnchor, PanButton) ? "pan" : ExtraMenuPanel.Visibility == Visibility.Visible && ReferenceEquals(extraMenuAnchor, QualityButton) ? "quality" : "none";

    internal void DebugSetPlayerPanel(string panel, bool? open)
    {
        if (boundPage is null) throw new InvalidOperationException("NO_ACTIVE_FILM_PAGE");
        bool wantOpen = panel != "none" && (open ?? (DebugActivePlayerPanel != panel));
        if (!wantOpen) { ClosePlayerMenus(); ShowPlayerControls(); return; }
        if (panel == "settings")
        {
            ClosePlayerMenus(); SettingsPanel.Visibility = Visibility.Visible;
            SetPlayerButtonActive(SettingsButton, true);
            AutomationProperties.SetItemStatus(SettingsButton, "已展开");
            PositionPlayerMenus(); ShowPlayerControls(); return;
        }
        var options = panel == "pan" ? boundPage.PlayerPanOptions : boundPage.PlayerQualityOptions;
        if (options.Count == 0) throw new InvalidOperationException("NO_PLAYER_PANEL_OPTIONS");
        if (DebugActivePlayerPanel != panel) ShowMenu(panel == "pan" ? PanButton : QualityButton, options, panel);
        else { PositionPlayerMenus(); ShowPlayerControls(); }
    }

    private readonly DispatcherTimer controlsTimer = new() { Interval = TimeSpan.FromMilliseconds(2200) };
    private Button? extraMenuAnchor;
    private readonly Dictionary<Button, (INotifyPropertyChanged Model, PropertyChangedEventHandler Handler)> optionSubscriptions = [];
    private Storyboard? volumeAnimation;
    private bool volumeExpanded, sizingControls, controlsHovered;
    private bool projectedPan, projectedQuality, projectedActions, shortVideoMode;
    private readonly SolidColorBrush playerNormal = DesktopVisual.Brush("#0FFFFFFF");
    private readonly SolidColorBrush playerBorder = DesktopVisual.Brush("#1FFFFFFF");
    private readonly SolidColorBrush playerIconBorder = DesktopVisual.Brush("#14FFFFFF");
    private readonly SolidColorBrush playerMenuBorder = DesktopVisual.Brush("#1AFFFFFF");
    private readonly SolidColorBrush playerForeground = DesktopVisual.Brush("#EBFFFFFF");
    private readonly SolidColorBrush playerActive = DesktopVisual.Brush("#2E22C55E");
    private readonly SolidColorBrush playerActiveBorder = DesktopVisual.Brush("#8C22C55E");
    private readonly SolidColorBrush playerActiveForeground = DesktopVisual.Brush("#FF4ADE80");
    private LinearGradientBrush? stageGradient, errorGradient;
    private double stageFraction;

    private bool playerInputInitialized, keyboardControls, wasPlaying, wasBusy, wasBuffering;
    private int audibleVolume = 80;
    private bool? playingGlyph;
    private Button[]? collapsibleButtons;
    private Geometry? playGlyphGeometry, pauseGlyphGeometry, fullscreenGlyphGeometry, exitFullscreenGlyphGeometry;
    private Button[]? iconButtons;
    private Viewbox[]? playerIcons;


    private void InitializePlayerInput()
    {
        if (playerInputInitialized) return;
        playerInputInitialized = true;
        controlsTimer.Tick += (_, _) =>
        {
            controlsTimer.Stop();
            if (CanHidePlayerControls()) SetPlayerControls(false);
        };
    }

    private void DetachControls()
    {
        if (mediaSurface is { } surface)
        {
            ClosePlayerMenus(); surface.Content = null; mediaSurface = null;
        }
        if (!VideoPicture.Children.Contains(PlayerOverlay)) VideoPicture.Children.Add(PlayerOverlay);
    }
    private void Overlay_Loaded(object sender, RoutedEventArgs e) { InitializePlayerInput(); ShowPlayerControls(); }
    private void Overlay_Unloaded(object sender, RoutedEventArgs e)
    {
        if (PlayerOverlay.IsLoaded) return;
        MediaInfoPanel.Visibility = Visibility.Collapsed;
        CancelPlayerInput();
    }
    private void Overlay_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateControlLayout();
        PositionPlayerMenus();
        PlayerStatusStack.MaxWidth = Math.Max(0, Math.Min(520, PlayerOverlay.ActualWidth - 48));
        MediaInfoPanel.MaxWidth = Math.Max(0, Math.Min(520, PlayerOverlay.ActualWidth - 24));
    }
    private bool CanHidePlayerControls() => boundPage is { Session.IsPlaying: true, PlayerBusy: false, PlayerBuffering: false } &&
        !controlsHovered && !HasPlayerMenu && seekingPage is null && !(keyboardControls &&
            DesktopVisual.ContainsFocus(ControlBar));
    private bool HasPlayerMenu => ExtraMenuPanel.Visibility == Visibility.Visible || SettingsPanel.Visibility == Visibility.Visible;
    private void ShowPlayerControls()
    {
        if (PlayerChrome is null) return;
        InitializePlayerInput(); controlsTimer.Stop(); SetPlayerControls(true);
        if (CanHidePlayerControls()) controlsTimer.Start();
    }
    private void SetPlayerControls(bool visible)
    {
        bool becomingVisible = visible && PlayerChrome.Opacity == 0;
        PlayerChrome.IsHitTestVisible = visible;
        // Keep the measured control tree; opacity is composed with the picture, never in another window.
        PlayerChrome.Opacity = visible ? 1 : 0;
        if (becomingVisible) UpdateControlLayout();
    }
    private void Player_MouseEnter(object sender, PointerRoutedEventArgs e) => ShowPlayerControls();
    private void Player_MouseMove(object sender, PointerRoutedEventArgs e) { keyboardControls = false; ShowPlayerControls(); }
    private void Player_MouseLeave(object sender, PointerRoutedEventArgs e)
    {
        controlsTimer.Stop(); if (CanHidePlayerControls()) SetPlayerControls(false);
    }
    private void Controls_MouseDown(object sender, PointerRoutedEventArgs e) => ShowPlayerControls();
    private void SettingsPanel_Tapped(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = true;
        ShowPlayerControls();
    }

    private void Controls_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e) => e.Handled = true;

    private async void Track_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.HasOutput: true } page || sender is not Button { Tag: FilmTrackOption { IsSelected: false } option }) return;
        await ExecuteAsync(page, () => option.Kind switch
        {
            FilmTrackKind.Video => page.Session.SelectVideoTrackAsync(option.TrackIndex!.Value),
            FilmTrackKind.Audio => page.Session.SelectAudioTrackAsync(option.TrackIndex!.Value),
            _ => page.Session.SelectSubtitleTrackAsync(option.TrackIndex)
        }, "切换轨道失败");
    }

    private async void Chapter_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.CanSeek: true } page ||
            sender is not Button { Tag: FilmChapterOption chapter }) return;
        await ExecuteAsync(page, () => page.Session.SelectChapterAsync(chapter), "章节跳转失败");
    }

    private async void SkipIntro_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.HasOutput: true, Session.SkipIntroVisible: true } page) return;
        await ExecuteAsync(page, page.Session.SkipIntroAsync, "跳过片头失败");
    }

    private async void SkipOutro_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.HasOutput: true, Session.SkipOutroVisible: true } page) return;
        await ExecuteAsync(page, page.Session.SkipOutroAsync, "跳过片尾失败");
    }

    private bool IsPlayerControl(DependencyObject? target)
    {
        for (var node = target; node is not null && !ReferenceEquals(node, PlayerOverlay); node = VisualTreeHelper.GetParent(node))
        {
            if (node is ButtonBase or Slider or Selector or TextBox or RichEditBox or PasswordBox or MenuFlyoutItemBase ||
                ReferenceEquals(node, MediaInfoPanel)) return true;
        }
        return false;
    }
    private void Picture_Tapped(object sender, TappedRoutedEventArgs e)
    {
        if (IsPlayerControl(e.OriginalSource as DependencyObject) || boundPage?.ShortVideo == true) return;
        e.Handled = true;
        if (HasPlayerMenu) { ClosePlayerMenus(); return; }
        if (MediaInfoPanel.Visibility == Visibility.Visible) { MediaInfoPanel.Visibility = Visibility.Collapsed; return; }
        SchedulePictureClick();
    }
    private void Picture_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (IsPlayerControl(e.OriginalSource as DependencyObject)) return;
        e.Handled = true;
        ToggleFullscreen();
    }
    private void SchedulePictureClick()
    {
        if (boundPage is { Session.HasOutput: true } page) _ = ExecuteAsync(page, page.Session.PauseAsync);
        ShowPlayerControls();
    }
    private DesktopWindow? mainInputWindow;
    private UIElement? mainInputRoot;

    private void AttachMainInput()
    {
        DetachMainInput();
        mainInputWindow = DesktopWindow.GetWindow(this);
        if (mainInputWindow is not { } window) return;
        mainInputRoot = window.Root;
        mainInputRoot.PreviewKeyDown += MainPlayer_KeyDown;
        window.Closed += MainInput_Closed;
    }
    private void DetachMainInput()
    {
        if (mainInputRoot is not null) mainInputRoot.PreviewKeyDown -= MainPlayer_KeyDown;
        if (mainInputWindow is not null) mainInputWindow.Closed -= MainInput_Closed;
        mainInputRoot = null; mainInputWindow = null;
    }
    private void MainInput_Closed(object sender, WindowEventArgs e) => DetachMainInput();
    private void MainPlayer_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (playerWindow is not null || !IsLoaded || !DesktopVisual.IsVisible(this) ||
            DesktopModalHost.Find(this)?.IsOpen == true || IsTextInputFocused(this)) return;
        Player_KeyDown(sender, e);
    }
    private void PlayerWindow_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (sender is not FrameworkElement root) return;
        if (DesktopModalHost.Find(root) is { IsOpen: true } modalHost)
        {
            modalHost.HandleEscape(e);
            if (e.Key is VirtualKey.Space or VirtualKey.Left or VirtualKey.Right) e.Handled = true;
            return;
        }
        if (!IsTextInputFocused(root)) Player_KeyDown(sender, e);
    }
    private static bool IsTextInputFocused(FrameworkElement root) =>
        DesktopVisual.Focused(root) is TextBox or RichEditBox or PasswordBox;

    private void Player_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        if (IsPlayerControl(e.OriginalSource as DependencyObject)) return;
        e.Handled = true;
        var details = new ToggleMenuFlyoutItem { Text = "详细信息", IsChecked = MediaInfoPanel.Visibility == Visibility.Visible };
        details.Click += (_, _) =>
        {
            UpdateMediaInfo();
            MediaInfoPanel.Visibility = details.IsChecked ? Visibility.Visible : Visibility.Collapsed;
        };
        var menu = new MenuFlyout();
menu.MenuFlyoutPresenterStyle = (Style)DesktopVisual.Resource(PlayerOverlay, "MeowFilm.ContextMenu");
        menu.Items.Add(details);
        details.FontFamily = DesktopTypography.AutoFontFamily;
        details.FontWeight = Microsoft.UI.Text.FontWeights.Normal;
        menu.ShowAt(PlayerOverlay, e.GetPosition(PlayerOverlay));
    }
    private void MediaInfo_Close(object sender, RoutedEventArgs e) => MediaInfoPanel.Visibility = Visibility.Collapsed;
    private void UpdateMediaInfo()
    {
        var page = boundPage;
        var current = page?.Session.SnapshotFor(page)?.Player.Current;
        SetMediaInfoRow(MediaInfoTitleRow, MediaInfoTitle, !string.IsNullOrEmpty(page?.Title) ? page.Title : current?.Title);
        SetMediaInfoRow(MediaInfoSiteRow, MediaInfoSite, current?.SiteLabel);
        SetMediaInfoRow(MediaInfoLineRow, MediaInfoLine, current?.LineLabel);
        SetMediaInfoRow(MediaInfoPathRow, MediaInfoPath, current?.Path);
        SetMediaInfoRow(MediaInfoFileRow, MediaInfoFile, current?.FileName);
    }
    private static void SetMediaInfoRow(Grid row, TextBlock text, string? value)
    {
        text.Text = value ?? "";
        row.Visibility = string.IsNullOrEmpty(value) ? Visibility.Collapsed : Visibility.Visible;
    }
    private async void Player_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Handled) return;
        if (!TryHandlePlayerKey(e.Key, e.KeyStatus.WasKeyDown, DesktopVisual.Modifiers, e.OriginalSource as DependencyObject, out var work))
            return;
        e.Handled = true;
        if (work is not null)
        {
            try { await work; }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
        }
    }
    private bool TryHandlePlayerKey(VirtualKey key, bool repeat, VirtualKeyModifiers modifiers,
        DependencyObject? source, out Task? work)
    {
        work = null;
        if (modifiers != VirtualKeyModifiers.None || boundPage is not { } page) return false;
        keyboardControls = true; ShowPlayerControls();
        if (key == VirtualKey.Escape && playerWindow is { } window)
        {
            window.Close();
            return true;
        }
        if (IsPlayerControl(source)) return false;
        switch (key)
        {
            case VirtualKey.Space:
                if (repeat) return false;
                if (page.Session.HasOutput) work = ExecuteAsync(page, page.Session.PauseAsync);
                return true;
            case VirtualKey.Left when page.Session.CanSeek:
            case VirtualKey.Right when page.Session.CanSeek:
                double target = Math.Clamp(page.Session.Position + (key == VirtualKey.Left ? -5 : 5), 0, page.Session.Duration);
                work = ExecuteAsync(page, () => page.Session.SeekAsync(target), "跳转失败");
                return true;
            default: return false;
        }
    }
    private void CancelPlayerInput()
    {
        controlsTimer.Stop();
        controlsHovered = false; volumeAnimation?.Stop(); volumeExpanded = false; VolumeSlider.Width = 0; VolumeSlider.Margin = new Thickness(0);
        ClosePlayerMenus(); CancelSeek(); ShortVideoGesture.ReleasePointerCaptures();
        BufferSpinner.Visibility = Visibility.Collapsed; BufferSpinner.IsActive = false; wasBuffering = false;
    }
    private void Settings_Click(object sender, RoutedEventArgs e)
    {
        bool opening = SettingsPanel.Visibility != Visibility.Visible; ClosePlayerMenus();
        MediaInfoPanel.Visibility = Visibility.Collapsed;
        SettingsPanel.Visibility = opening ? Visibility.Visible : Visibility.Collapsed;
        SetPlayerButtonActive(SettingsButton, opening);
        AutomationProperties.SetItemStatus(SettingsButton, opening ? "已展开" : "已收起");
        PositionPlayerMenus(); ShowPlayerControls();
    }
    private void ClosePlayerMenus()
    {
        if (extraMenuAnchor is { } button)
        {
            SetPlayerButtonActive(button, false);
            AutomationProperties.SetItemStatus(button, "已收起");
        }
        extraMenuAnchor = null;
        ExtraMenuPanel.Visibility = Visibility.Collapsed;
        ExtraMenuItems.Children.Clear();
        SettingsPanel.Visibility = Visibility.Collapsed;
        SetPlayerButtonActive(SettingsButton, false);
        SetPlayerButtonActive(ShortVideoRateButton, false);
        AutomationProperties.SetItemStatus(SettingsButton, "已收起");
    }
    private bool volumeHovered;
    private void Volume_Enter(object sender, PointerRoutedEventArgs e) { volumeHovered = true; SetVolumeExpanded(true); }
    private void Volume_LostFocus(object sender, RoutedEventArgs e)
    {
        if (!volumeHovered) SetVolumeExpanded(false);
    }
    private void Volume_Leave(object sender, PointerRoutedEventArgs e)
    {
        volumeHovered = false;
        if (!DesktopVisual.ContainsFocus(VolumeSlider)) SetVolumeExpanded(false);
    }
    private void SetVolumeExpanded(bool expanded)
    {
        if (volumeExpanded == expanded) return;
        volumeExpanded = expanded;
        VolumeSlider.Margin = new Thickness(expanded ? 8 : 0, 0, 0, 0);
        double currentWidth = VolumeSlider.ActualWidth;
        volumeAnimation?.Stop();
        VolumeSlider.Width = currentWidth;
        var animation = new DoubleAnimation { From = currentWidth, To = expanded ? 86 : 0, Duration = TimeSpan.FromMilliseconds(160), EnableDependentAnimation = true };
        Storyboard.SetTarget(animation, VolumeSlider); Storyboard.SetTargetProperty(animation, "Width");
        volumeAnimation = new Storyboard(); volumeAnimation.Children.Add(animation); volumeAnimation.Begin();
        ShowPlayerControls();
    }
    private void Volume_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateControlLayout();
    private void Mute_Click(object sender, RoutedEventArgs e)
    {
        if (boundPage is not { Session.HasOutput: true } page) return;
        if (page.Session.Volume > 0) { audibleVolume = page.Session.Volume; page.Session.Volume = 0; } else page.Session.Volume = audibleVolume;
        ShowPlayerControls();
    }
    private void UpdatePlayerWindowState()
    {
        bool full = playerWindow is not null && !pip;
        string fullscreenName = full ? "退出全屏" : "全屏";
        string pipName = playerWindow is not null && pip ? "退出画中画" : "画中画";
        AutomationProperties.SetName(FullscreenButton, fullscreenName);
        AutomationProperties.SetName(PipButton, pipName);
        AutomationProperties.SetItemStatus(PipButton, pip ? "已开启" : "已关闭");
        FullscreenIcon.Data = full
            ? exitFullscreenGlyphGeometry ??= DesktopVisual.Geometry("M5,16 H8 V19 H10 V14 H5 Z M5,10 H10 V5 H8 V8 H5 Z M19,16 V14 H14 V19 H16 V16 Z M14,5 V10 H19 V8 H16 V5 Z")
            : fullscreenGlyphGeometry ??= DesktopVisual.Geometry("M7,7 H10 V5 H5 V10 H7 Z M17,7 V10 H19 V5 H14 V7 Z M10,19 H7 V16 H5 V21 H10 Z M19,16 H17 V19 H14 V21 H19 Z");
        SetPlayerButtonActive(PipButton, pip);
        PipFrameIcon.Fill = PipInnerIcon.Fill = PipButton.Foreground;
        PipInnerIcon.Data = DesktopVisual.Geometry(pip ? "M14,10 H10 V14 H14 Z" : "M13,11 H19 V15 H13 Z");
        SetPlayerButtonActive(FullscreenButton, full);
        FullscreenIcon.Fill = FullscreenButton.Foreground;
        PipFrameIcon.Fill = PipInnerIcon.Fill = PipButton.Foreground;
        CardClip.SetRadius(PlayerFrame, playerWindow is null ? 12 : 0);
        UpdateControlLayout();
    }
    private void UpdatePlayerProgress()
    {
        if (boundPage is not { } page) return;
        SkipIntroButton.Visibility = page.Session.SkipIntroVisible ? Visibility.Visible : Visibility.Collapsed;
        SkipOutroButton.Visibility = page.Session.SkipOutroVisible ? Visibility.Visible : Visibility.Collapsed;
        SeekSlider.BufferedFraction = ShortVideoSeek.BufferedFraction = page.Session.BufferedFraction;

        if (seekingPage is not null) return;
        int previousLength = PlayerTime.Text.Length;
        PlayerTime.Text = page.Session.ProgressLabel;
        SeekSlider.Maximum = ShortVideoSeek.Maximum = Math.Max(0, page.Session.Duration);
        SeekSlider.Value = ShortVideoSeek.Value = page.Session.Position;
        if (PlayerTime.Text.Length != previousLength) UpdateControlLayout();
    }

    private void UpdatePlayerState()
    {
        if (boundPage is not { } page) return;
        UpdatePlayerProgress();
        PlayerStatusPanel.Visibility = PlayerStatusShade.Visibility = page.PlayerStatusVisible ? Visibility.Visible : Visibility.Collapsed;
        PlayerRecoveryActions.Visibility = page.PlayerRecoveryActionsVisible ? Visibility.Visible : Visibility.Collapsed;
        PlayerStatus.Text = page.PlayerStatusText;
        projectedPan = page.PlayerPanVisible; projectedQuality = page.PlayerQualityVisible;
        projectedActions = page.ShowPlayerSwitchActions;
        PanButton.IsEnabled = page.CanPlay && page.PlayerPanOptions.Count > 0;
        QualityButton.IsEnabled = page.CanPlay && page.PlayerQualityOptions.Count > 0;
        shortVideoMode = page.ShortVideo;
        ControlBar.Visibility = page.ShortVideo ? Visibility.Collapsed : Visibility.Visible;
        ShortVideoChrome.Visibility = page.ShortVideo ? Visibility.Visible : Visibility.Collapsed;
        ShortVideoResume.Visibility = page.ShortVideo && page.Session.HasOutput && !page.Session.IsPlaying && !page.PlayerBusy && !page.PlayerBuffering ? Visibility.Visible : Visibility.Collapsed;
        ShortVideoRateButton.Content = page.Session.PlaybackRate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
        UpdateStageProgress(page);
        if (wasPlaying != page.Session.IsPlaying || wasBusy != page.PlayerBusy || wasBuffering != page.PlayerBuffering || !page.Session.IsPlaying)
        {
            wasPlaying = page.Session.IsPlaying; wasBusy = page.PlayerBusy; ShowPlayerControls();
        }
        wasBuffering = page.PlayerBuffering;
        BufferSpinner.IsActive = wasBuffering;
        BufferSpinner.Visibility = wasBuffering ? Visibility.Visible : Visibility.Collapsed;
        if (page.Session.Volume > 0) audibleVolume = page.Session.Volume;
        string muteLabel = page.Session.Volume == 0 ? "取消静音" : "静音";
        AutomationProperties.SetName(MuteButton, muteLabel);
        VolumeIcon.Data = DesktopVisual.Geometry(page.Session.Volume == 0
            ? "M3,10 V14 H7 L12,19 V5 L7,10 Z M16.59,12 L19.29,14.7 L17.88,16.11 L15.18,13.41 L12.48,16.11 L11.07,14.7 L13.77,12 L11.07,9.3 L12.48,7.89 L15.18,10.59 L17.88,7.89 L19.29,9.3 Z"
            : "M3,10 V14 H7 L12,19 V5 L7,10 Z M16.5,12 C16.5,10.23 15.48,8.71 14,7.97 V16.03 A4.5,4.5 0 0 0 16.5,12 Z");
        if (playingGlyph != page.Session.IsPlaying)
        {
            playingGlyph = page.Session.IsPlaying;
            PlayIcon.Data = page.Session.IsPlaying
                ? pauseGlyphGeometry ??= DesktopVisual.Geometry("M6,5 H10 V19 H6 Z M14,5 H18 V19 H14 Z")
                : playGlyphGeometry ??= DesktopVisual.Geometry("M8,5 V19 L19,12 Z");
        }
        if (seekingPage is null)
        {
            PlayerTime.Text = page.Session.ProgressLabel;
            SeekSlider.Maximum = ShortVideoSeek.Maximum = Math.Max(0, page.Session.Duration); SeekSlider.Value = ShortVideoSeek.Value = page.Session.Position;
        }
        RetryMediaRecoveryButton.Visibility = page.Session.NoOutput && page.CanRetryMedia ? Visibility.Visible : Visibility.Collapsed;
        OverviewToggle.Content = page.OverviewExpanded ? "收起简介" : "简介";
        AutomationProperties.SetName(OverviewToggle, page.OverviewExpanded ? "收起简介" : "展开简介");
        AutomationProperties.SetItemStatus(OverviewToggle, page.OverviewExpanded ? "已展开" : "已收起");
        OverviewToggle.Opacity = page.HasOverview ? 1 : 0;
        OverviewToggle.IsHitTestVisible = page.HasOverview;
        OverviewToggle.IsTabStop = page.HasOverview;
        DirectorLabel.Opacity = page.HasDirectors ? 1 : 0;
        DirectorNames.Opacity = page.HasDirectors ? 1 : 0;
        CastLabel.Opacity = page.HasCast ? 1 : 0;
        CastNames.Opacity = page.HasCast ? 1 : 0;
        AutomationProperties.SetName(FavoriteButton, (page.IsFavorite ? "取消收藏 " : "收藏 ") + page.Title);
        UpdateControlLayout();
    }
    private void InitializePlayerControls()
    {
        iconButtons = [PlayButton, PreviousButton, NextButton, MuteButton, PipButton, SettingsButton, FullscreenButton];
        playerIcons = [PlayIconBox, PreviousIconBox, NextIconBox, VolumeIconBox, SettingsIconBox, FullscreenIconBox, PipIconBox, ExitShortVideoIconBox];
        collapsibleButtons = [PanButton, QualityButton, SwitchButton, BlockButton, PipButton];
        ControlBar.PointerEntered += (_, _) => { controlsHovered = true; controlsTimer.Stop(); SetPlayerControls(true); };
        ControlBar.PointerExited += (_, _) => { controlsHovered = false; ShowPlayerControls(); };
    }

    private void SetPlayerButtonActive(Button button, bool active)
    {
        if (ReferenceEquals(button, ShortVideoRateButton))
        {
            button.Background = active ? playerActive : DesktopVisual.Brush("#EB121212");
            button.BorderBrush = active ? playerActiveBorder : DesktopVisual.Brush("#1FFFFFFF");
            button.Foreground = active ? playerActiveForeground : playerForeground;
            return;
        }
        button.Background = active ? playerActive : playerNormal;
        button.BorderBrush = active ? playerActiveBorder : NormalPlayerButtonBorder(button);
        button.Foreground = active ? playerActiveForeground : playerForeground;
        if (button.Content is Viewbox { Child: Canvas canvas } && canvas.Children.OfType<Microsoft.UI.Xaml.Shapes.Path>().FirstOrDefault() is { } icon)
            icon.Fill = button.Foreground;
        if (button == PlayButton) PlayIcon.Fill = button.Foreground;
        if (button == PreviousButton) PreviousIcon.Fill = button.Foreground;
        if (button == NextButton) NextIcon.Fill = button.Foreground;
        if (button == MuteButton) VolumeIcon.Fill = button.Foreground;
        if (button == SettingsButton) SettingsIcon.Fill = button.Foreground;
        if (button == PipButton) PipFrameIcon.Fill = PipInnerIcon.Fill = button.Foreground;
        if (button == FullscreenButton) FullscreenIcon.Fill = button.Foreground;
    }

    private Microsoft.UI.Xaml.Media.Brush NormalPlayerButtonBorder(Button button)
    {
        var resources = Application.Current.Resources;
        if (ReferenceEquals(button.Style, resources["Film.PlayerMenuOption"]) ||
            ReferenceEquals(button.Style, resources["Film.PlayerOption"])) return playerMenuBorder;
        if (ReferenceEquals(button.Style, resources["Film.PlayerButton"])) return playerIconBorder;
        return playerBorder;
    }

    private void PlayerOption_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: INotifyPropertyChanged model } button) return;
        PlayerOption_Unloaded(button, e);
        void Update() => SetPlayerButtonActive(button, model is FilmTrackOption { IsSelected: true } or FilmChapterOption { IsCurrent: true });
        PropertyChangedEventHandler handler = (_, _) => Update();
        optionSubscriptions.Add(button, (model, handler)); model.PropertyChanged += handler; Update();
    }
    private void PlayerOption_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is Button button && optionSubscriptions.Remove(button, out var subscription))
            subscription.Model.PropertyChanged -= subscription.Handler;
    }

    private void PositionPlayerMenus()
    {
        if (PlayerOverlay.ActualHeight <= 0) return;
        double bottom = shortVideoMode ? ShortVideoBottom.ActualHeight + 10 : (ControlBar.ActualHeight > 0 ? ControlBar.ActualHeight + 10 : 90);
        SettingsPanel.Margin = new Thickness(12, 12, 12, bottom);
        SettingsPanel.MaxHeight = Math.Max(0, PlayerOverlay.ActualHeight - bottom - 12);
        ExtraMenuPanel.MaxHeight = Math.Max(0, PlayerOverlay.ActualHeight - bottom - 12);
        if (extraMenuAnchor is { Visibility: Visibility.Visible } anchor && ExtraMenuPanel.Visibility == Visibility.Visible)
        {
            double x = anchor.TransformToVisual(PlayerChrome).TransformPoint(new Point()).X;
            ExtraMenuPanel.Measure(new Size(Math.Max(0, PlayerOverlay.ActualWidth - 24), double.PositiveInfinity));
            double left = Math.Clamp(x, 12, Math.Max(12, PlayerOverlay.ActualWidth - ExtraMenuPanel.DesiredSize.Width - 12));
            ExtraMenuPanel.Margin = new Thickness(left, 12, 12, bottom);
        }
        SkipChapterBar.Margin = new Thickness(12, 0, 12, bottom);
    }

    private void StageProgress_SizeChanged(object sender, SizeChangedEventArgs e) => StageProgressFill.Width = StageProgressTrack.ActualWidth * stageFraction;
    private void UpdateStageProgress(FilmPlaybackPage page)
    {
        bool failed = page.ConnectionFailed || page.ExecutionFailed || page.CurrentStage is "error" or "unavailable";
        stageFraction = failed ? 1 : Math.Clamp(page.PlayerStageProgress, 0, 1);
        StageProgressFill.Width = StageProgressTrack.ActualWidth * stageFraction;
        stageGradient ??= new LinearGradientBrush
        {
            StartPoint = new Point(0, .5), EndPoint = new Point(1, .5),
            GradientStops = [new GradientStop { Color = DesktopVisual.Brush("#FF0EA5E9").Color }, new GradientStop { Color = DesktopVisual.Brush("#FF22C55E").Color, Offset = .5 }, new GradientStop { Color = DesktopVisual.Brush("#FF6366F1").Color, Offset = 1 }]
        };
        errorGradient ??= new LinearGradientBrush
        {
            StartPoint = new Point(0, .5), EndPoint = new Point(1, .5),
            GradientStops = [new GradientStop { Color = DesktopVisual.Brush("#FFF87171").Color }, new GradientStop { Color = DesktopVisual.Brush("#FFFB923C").Color, Offset = 1 }]
        };
        StageProgressFill.Background = failed ? errorGradient : stageGradient;
        PlayerStatus.Foreground = DesktopVisual.Brush(failed ? "#FAFEE2E2" : "#F5F8FAFC");
        StatusSpinner.IsActive = page.PlayerBusy;
    }

    private async void ExitShortVideo_Click(object sender, RoutedEventArgs e) => await ActAsync("shortvideo", new { enabled = false });
    private void ShortVideoRate_Click(object sender, RoutedEventArgs e)
    {
        Settings_Click(sender, e); SetPlayerButtonActive(ShortVideoRateButton, SettingsPanel.Visibility == Visibility.Visible);
    }

    private void ControlBar_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateControlLayout();
    private void UpdateControlLayout()
    {
        if (sizingControls || ControlsRow is null || PlayerOverlay.ActualWidth <= 0) return;
        sizingControls = true;
        try
        {
            bool full = playerWindow is not null && !pip;
            double pillHeight = full ? Math.Clamp(PlayerOverlay.ActualWidth * .0195, 42, 50) : 50;
            double buttonSize = full ? pillHeight - 10 : 34;
            double iconSize = full ? buttonSize * .52 : 18;
            LeftPill.Padding = RightPill.Padding = new Thickness(10, full ? 5 : 8, 10, full ? 5 : 8);
            LeftPill.CornerRadius = RightPill.CornerRadius = new CornerRadius(pillHeight / 2);
            LeftPill.MinHeight = RightPill.MinHeight = pillHeight;
            if (iconButtons is not null) foreach (var button in iconButtons)
            { button.Width = button.Height = buttonSize; button.CornerRadius = new CornerRadius(buttonSize / 2); }
            if (playerIcons is not null) foreach (var icon in playerIcons) icon.Width = icon.Height = iconSize;
            foreach (var button in new[] { PanButton, QualityButton, SwitchButton, BlockButton })
            { button.Height = buttonSize; button.CornerRadius = new CornerRadius(buttonSize / 2); }
            PlayerTime.FontSize = full ? Math.Clamp(pillHeight * .28, 12, 14) : 12;
            PanButton.Visibility = projectedPan ? Visibility.Visible : Visibility.Collapsed;
            QualityButton.Visibility = projectedQuality ? Visibility.Visible : Visibility.Collapsed;
            SwitchButton.Visibility = BlockButton.Visibility = projectedActions ? Visibility.Visible : Visibility.Collapsed;
            PipButton.Visibility = Visibility.Visible;
            LeftPill.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            RightPill.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            double available = Math.Max(0, PlayerOverlay.ActualWidth - 24);
            double requiredWidth = LeftPill.DesiredSize.Width + RightPill.DesiredSize.Width + 12;
            if (collapsibleButtons is not null) foreach (var button in collapsibleButtons)
            {
                if (requiredWidth <= available) break;
                if (button.Visibility != Visibility.Visible) continue;
                requiredWidth -= button.DesiredSize.Width;
                button.Visibility = Visibility.Collapsed;
                if (ReferenceEquals(extraMenuAnchor, button)) ClosePlayerMenus();
            }
            Grid.SetRow(RightPill, 0);
            PositionPlayerMenus();
        }
        finally { sizingControls = false; }
    }
}
