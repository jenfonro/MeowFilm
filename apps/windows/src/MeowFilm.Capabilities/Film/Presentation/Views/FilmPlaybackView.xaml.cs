using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Windows.Foundation;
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

namespace MeowFilm.Capabilities;

public partial class FilmPlaybackView : UserControl
{
    private readonly ConditionalWeakTable<FilmEpisodeDirectory, FilmEpisodeDirectoryView> directoryViews = [];
    private FilmPlaybackPage? boundPage, seekingPage;
    private FilmEpisodeDirectory? shownDirectory;
    private ItemsControl? episodeList;
    private bool restoringDirectory, restoringPage, shownList;
    private FilmDirectoryDialogView? directory;
    private CancellationTokenSource? blockConfirmLifetime;
    private DesktopWindow? playerWindow;
    private bool pip, selectingControl, projectingSources, controlsSynced;
    private FilmVideoSurface? mediaSurface;
    private Point? swipeStart;
    private long lastSwipe;
    private long rateGeneration, aspectGeneration;
    private string? seekingIdentity;
    private Slider? seekingSlider;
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
            if (boundPage is not { CanPlay: true, HasOutput: true }) return false;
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
        DataContextChanged += (_, _) =>
        {
            RememberPagePosition();
            CancelPlayerInput();
            if (boundPage is not null) boundPage.PropertyChanged -= PageChanged;
            directory?.Hide(); directory = null;
            blockConfirmLifetime?.Cancel();
            playerWindow?.Close();
            var nextPage = DataContext as FilmPlaybackPage;
            if (!ReferenceEquals(VideoHost.Content, nextPage?.MediaView))
            {
                DetachControls();
                VideoHost.Content = null;
            }
            boundPage = nextPage;
            if (boundPage is not null && (IsLoaded || pip)) boundPage.PropertyChanged += PageChanged;
            Bindings.Update();
            UpdateSourceSelections();
            seekingPage = null;
            rateGeneration++; aspectGeneration++;
            controlsIdentity = null;
            controlsSynced = false;
            RestorePagePosition();
            RestoreDirectory();
            UpdateMedia();
        };
        Loaded += (_, _) =>
        {
            if (boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.PropertyChanged += PageChanged; }
            Bindings.Update(); UpdateSourceSelections(); UpdateLayoutMode(); UpdateMedia();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            RememberPagePosition();
            if (!pip)
            {
                if (boundPage is not null) boundPage.PropertyChanged -= PageChanged;
                blockConfirmLifetime?.Cancel();
                playerWindow?.Close();
                CancelPlayerInput(); DetachControls(); VideoHost.Content = null;
            }
        };
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) =>
        {
            if (Visibility != Visibility.Visible) RememberPagePosition();
            else { RestorePagePosition(); UpdateMedia(); }
        });
        PageScroll.SizeChanged += (_, _) => UpdateDirectoryHeight();
        HeroActions.SizeChanged += (_, _) => UpdateMetadataHeight();
        RelatedItems.SizeChanged += (_, _) => UpdateRailButtons();
        RelatedScroll.SizeChanged += (_, _) => UpdateRailButtons();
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
        RelatedScroll.ViewChanged += (_, _) =>
        {
            if (!restoringPage && DesktopVisual.IsVisible(this) && boundPage is { } page)
                page.RecommendationOffset = RelatedScroll.HorizontalOffset;
        };
        foreach (var slider in new Slider[] { SeekSlider, ShortVideoSeek })
        {
            slider.AddHandler(PointerPressedEvent, new PointerEventHandler(Seek_Begin), true);
            slider.AddHandler(PointerReleasedEvent, new PointerEventHandler(Seek_End), true);
            slider.AddHandler(PointerCaptureLostEvent, new PointerEventHandler(Seek_CaptureLost), true);
        }
        InitializePlayerControls();
    }

    private void RememberPagePosition()
    {
        if (restoringPage || boundPage is not { } page) return;
        page.PageOffset = PageScroll.VerticalOffset;
        page.MetadataOffset = MetadataScroll.VerticalOffset;
        page.RecommendationOffset = RelatedScroll.HorizontalOffset;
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
            RelatedScroll.ChangeView(page?.RecommendationOffset ?? 0, null, null, true);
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

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!DispatcherQueue.HasThreadAccess)
        {
            DispatcherQueue.TryEnqueue(() => PageChanged(sender, e));
            return;
        }
        if (!ReferenceEquals(sender, boundPage)) return;
        if (e.PropertyName is nameof(FilmPlaybackPage.Position) or nameof(FilmPlaybackPage.Duration) or nameof(FilmPlaybackPage.BufferedFraction))
        {
            UpdatePlayerProgress();
            return;
        }
        if (e.PropertyName == nameof(FilmPlaybackPage.ReportFailed) && boundPage?.ReportFailed == true)
            NoticeOutlet.Post(this, "观看上报失败", boundPage);
        if (e.PropertyName is nameof(FilmPlaybackPage.PlaybackRate) or nameof(FilmPlaybackPage.PlaybackAspect)) UpdateControlSelections();
        if (e.PropertyName is nameof(FilmPlaybackPage.Sources) or nameof(FilmPlaybackPage.Lines) or
            nameof(FilmPlaybackPage.SelectedSource) or nameof(FilmPlaybackPage.SelectedLine) || string.IsNullOrEmpty(e.PropertyName))
            UpdateSourceSelections();
        if (e.PropertyName is nameof(FilmPlaybackPage.ActiveItemId) or nameof(FilmPlaybackPage.CanBrowseRaw) or
            nameof(FilmPlaybackPage.EpisodeDirectory) || string.IsNullOrEmpty(e.PropertyName))
        {
            if (directory is { } dialog && boundPage is { } page)
            {
                if (dialog.IsCurrent(page)) dialog.RefreshCurrent();
                else { dialog.Hide(); directory = null; }
            }
        }
        if (e.PropertyName is nameof(FilmPlaybackPage.EpisodeDirectory) or nameof(FilmPlaybackPage.Episodes) or
            nameof(FilmPlaybackPage.ShowEpisodeList) || string.IsNullOrEmpty(e.PropertyName))
            RestoreDirectory();
        if (e.PropertyName is nameof(FilmPlaybackPage.MediaView) or nameof(FilmPlaybackPage.MediaIdentity) or
            nameof(FilmPlaybackPage.OwnsNativeMedia) || string.IsNullOrEmpty(e.PropertyName)) UpdateMedia();
        else if (e.PropertyName is nameof(FilmPlaybackPage.IsPlaying) or nameof(FilmPlaybackPage.PlayerBusy) or
            nameof(FilmPlaybackPage.PlayerBuffering) or nameof(FilmPlaybackPage.ShortVideo) or
            nameof(FilmPlaybackPage.PlayerStageProgress) or nameof(FilmPlaybackPage.PlayerStatusVisible) or
            nameof(FilmPlaybackPage.PlayerStatusText) or nameof(FilmPlaybackPage.PlayerRecoveryActionsVisible) or nameof(FilmPlaybackPage.ExecutionFailed) or nameof(FilmPlaybackPage.ConnectionFailed) or
            nameof(FilmPlaybackPage.SkipIntroVisible) or nameof(FilmPlaybackPage.SkipOutroVisible) or
            nameof(FilmPlaybackPage.Volume) or nameof(FilmPlaybackPage.CanRetryMedia) or nameof(FilmPlaybackPage.NoOutput) or
            nameof(FilmPlaybackPage.PlayerPanLabel) or nameof(FilmPlaybackPage.PlayerQualityLabel) or
            nameof(FilmPlaybackPage.OverviewExpanded) or nameof(FilmPlaybackPage.IsFavorite) or
            nameof(FilmPlaybackPage.Overview) or nameof(FilmPlaybackPage.HasOverview) or
            nameof(FilmPlaybackPage.HasDirectors) or nameof(FilmPlaybackPage.HasCast) or
            nameof(FilmPlaybackPage.HasOutput) or nameof(FilmPlaybackPage.PlayerPanOptions) or nameof(FilmPlaybackPage.PlayerQualityOptions) or
            nameof(FilmPlaybackPage.ShowPlayerSwitchActions) or nameof(FilmPlaybackPage.CanBlockAttempt))
            UpdatePlayerState();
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
                if (!directoryViews.TryGetValue(selected, out var view))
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
                    directoryViews.Add(selected, view);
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
        restoringDirectory = true;
        var directory = shownDirectory;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!ReferenceEquals(directory, shownDirectory)) return;
            if (episodeList is { } list && DesktopVisual.Descendant<ScrollViewer>(list) is { } scroll)
            {
                scroll.ViewChanged -= EpisodeList_ViewChanged;
                scroll.ViewChanged += EpisodeList_ViewChanged;
                scroll.ChangeView(null, directory?.VerticalOffset ?? 0, null, true);
                scroll.UpdateLayout();
            }
            restoringDirectory = false;
        });
    }

    private void UpdateDirectoryHeight()
    {
        if (episodeList is { } list) list.MaxHeight = PageScroll.ActualHeight;
    }

    private void EpisodeList_ViewChanged(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        if (!restoringDirectory && episodeList?.Visibility == Visibility.Visible &&
            ReferenceEquals(shownDirectory, boundPage?.EpisodeDirectory) && shownDirectory is { } selected && sender is ScrollViewer scroll)
            selected.VerticalOffset = scroll.VerticalOffset;
    }

    private void UpdateMedia()
    {
        if (boundPage is not { } page)
        {
            if (!controlsSynced) { controlsSynced = true; UpdateControlSelections(); }
            return;
        }
        if (!controlsSynced || controlsIdentity != page.MediaIdentity)
        {
            controlsSynced = true;
            controlsIdentity = page.MediaIdentity;
            ClosePlayerMenus();
            CancelSeek();
            rateGeneration++; aspectGeneration++;
            UpdateControlSelections();
        }
        // Mount the stable composition surface before the first committed frame.
        // In PiP mode, keep the floating window open while a transition (e.g. Next/Switch/Retry) is actively loading.
        if (pip ? !page.OwnsNativeMedia && !page.PlayerBusy : !IsLoaded)
        {
            DetachControls();
            VideoHost.Content = null;
            if (pip || !page.CanPlay) playerWindow?.Close();
        }
        else if (page.MediaView is FilmVideoSurface surface)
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
            if (!ReferenceEquals(VideoHost.Content, page.MediaView)) VideoHost.Content = page.MediaView;
        }
        UpdatePlayerState();
    }
    private void UpdateControlSelections()
    {
        selectingControl = true;
        try
        {
            double rate = boundPage?.PlaybackRate ?? 1;
            foreach (var button in RateBox.Children.OfType<Button>())
            {
                bool selected = button.Tag is string value && double.Parse(value, CultureInfo.InvariantCulture) == rate;
                SetPlayerButtonActive(button, selected);
                AutomationProperties.SetItemStatus(button, selected ? "已选中" : "");
            }
            foreach (var button in AspectBox.Children.OfType<Button>())
            {
                string? value = button.Tag as string;
                bool selected = string.Equals(value, boundPage?.PlaybackAspect ?? "default", StringComparison.Ordinal);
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
        DataContext is FilmPlaybackPage page ? ExecuteAsync(page, () => page.CommandAsync(action, parameters), failure) : Task.CompletedTask;
    private async void Play_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, page.PlayAsync, "播放操作失败");
    }
    private async void PauseOrResume_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, page.PauseOrResumeAsync, "播放操作失败");
    }
    private async void Previous_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, () => page.StepAsync(false), "操作失败，请重试");
    }
    private async void Next_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, () => page.StepAsync(true), "操作失败，请重试");
    }
    private async void Switch_Click(object sender, RoutedEventArgs e)
    {

        if (boundPage is { } page && !page.PlayerActionPending("switch"))
            await ExecuteAsync(page, page.SwitchSourceAsync, "操作失败，请重试");
    }
    private async void RetryMedia_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page)
            await ExecuteAsync(page, page.RetryMediaAsync, "取址失败");
    }

    private async void RetryLoading_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page)
            await ExecuteAsync(page, page.RetryLoadingAsync, "加载失败");
    }
    private async void Block_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanBlockAttempt: true } page || blockConfirmLifetime is not null) return;
        string? occurrenceId = page.BlockOccurrenceId;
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
            confirmed = await DesktopModalHost.ShowDialogAsync(this, request, cts.Token) == DesktopDialogResult.Primary;
        }
        catch (OperationCanceledException) { return; }
        finally { if (ReferenceEquals(blockConfirmLifetime, cts)) blockConfirmLifetime = null; }
        if (!confirmed || !ReferenceEquals(boundPage, page)) return;
        await ExecuteAsync(page, () => page.BlockCurrentSourceAsync(occurrenceId), "片源屏蔽保存失败");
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
                        ? page.ChangePanAsync(choice.Value) : page.ChangeQualityAsync(choice.Value));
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
        SourcePicker.IsDropDownOpen = false;
        await ExecuteAsync(page, page.SearchMoreSourcesAsync, "搜索失败，请重试");
    }
    private async void Reconnect_Click(object sender, RoutedEventArgs e)
    {

        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, page.ReconnectAsync, "重连失败");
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
        if (sender is not ToggleButton box) return;
        try { await ActAsync("shortvideo", new { enabled = box.IsChecked == true }); }
        finally { if (boundPage is { } page) box.IsChecked = page.ShortVideo; }
    }
    private void Volume_Changed(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (boundPage is not { HasOutput: true } page) return;
        int next = (int)Math.Round(e.NewValue);
        if (page.Volume != next) page.Volume = next;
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
            await ExecuteAsync(page, () => page.BrowseSourceAsync(value), "来源加载失败");
    }
    private async void Line_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!projectingSources && DataContext is FilmPlaybackPage { Applying: false } page &&
            LinePicker.SelectedItem is FilmSelection value && value != page.SelectedLine)
            await ExecuteAsync(page, () => page.BrowseLineAsync(value), "线路加载失败");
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
    private void Seek_Begin(object sender, PointerRoutedEventArgs e)
    {
        if (boundPage is not { CanSeek: true }) return;
        seekingPage = boundPage; seekingIdentity = boundPage.MediaIdentity; seekingSlider = sender as Slider;
        ShowPlayerControls();
    }
    private async void Seek_End(object sender, PointerRoutedEventArgs e) => await CommitSeekAsync();
    private async Task CommitSeekAsync()
    {
        var page = seekingPage; seekingPage = null;
        var identity = seekingIdentity; seekingIdentity = null;
        var slider = seekingSlider; seekingSlider = null;
        if (page is not null && slider is not null && ReferenceEquals(page, boundPage) && page.MediaIdentity == identity)
            await ExecuteAsync(page, () => page.SeekAsync(slider.Value), "跳转失败");
        CancelSeek(); ShowPlayerControls();
    }
    private void Seek_CaptureLost(object sender, PointerRoutedEventArgs e)
    {
        // PointerReleased is handled before capture loss; cancellation never seeks.
        CancelSeek();
    }
    private void Seek_LostFocus(object sender, RoutedEventArgs e) => CancelSeek();
    private void CancelSeek()
    {
        seekingPage = null; seekingIdentity = null; seekingSlider = null;
        if (boundPage is { } page)
        {
            SeekSlider.Value = ShortVideoSeek.Value = page.Position; PlayerTime.Text = page.ProgressLabel;
        }
    }
    private void Seek_Preview(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (seekingPage is not null && boundPage is { } page)
            PlayerTime.Text = $"{FilmJson.Time(seekingSlider?.Value ?? e.NewValue)} / {FilmJson.Time(page.Duration)}";
    }
    private static bool IsSeekKey(VirtualKey key) => key is VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or
        VirtualKey.Down or VirtualKey.PageUp or VirtualKey.PageDown or VirtualKey.Home or VirtualKey.End;
    private void Seek_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (IsSeekKey(e.Key)) { seekingSlider = sender as Slider; BeginKeyboardSeek(e.KeyStatus.WasKeyDown); }
    }
    internal void BeginKeyboardSeek(bool repeat)
    {
        if (boundPage is not { CanSeek: true } || repeat && seekingPage is null) return;
        seekingPage = boundPage; seekingIdentity = boundPage.MediaIdentity; seekingSlider ??= boundPage.ShortVideo ? ShortVideoSeek : SeekSlider; ShowPlayerControls();
    }
    private async void Seek_KeyUp(object sender, KeyRoutedEventArgs e)
    {
        if (!IsSeekKey(e.Key)) return;
        e.Handled = true; await CommitSeekAsync();
    }
    private async void RateOption_Click(object sender, RoutedEventArgs e)
    {
        if (selectingControl || DataContext is not FilmPlaybackPage { HasOutput: true } page ||
            sender is not Button { Tag: string text }) return;
        long ticket = ++rateGeneration; string? identity = page.MediaIdentity;
        try
        {
            await page.RateAsync(double.Parse(text, CultureInfo.InvariantCulture));
            if (ticket == rateGeneration && ReferenceEquals(page, boundPage) && identity == page.MediaIdentity)
                UpdateControlSelections();
        }
        catch (Exception error)
        {
            if (ticket != rateGeneration || !ReferenceEquals(page, boundPage) || identity != page.MediaIdentity) return;
            if (error is not OperationCanceledException) NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "倍速设置失败"));
        }
    }
    private async void AspectOption_Click(object sender, RoutedEventArgs e)
    {
        if (selectingControl || DataContext is not FilmPlaybackPage { HasOutput: true } page ||
            sender is not Button { Tag: string tag }) return;
        string? value = tag == "default" ? null : tag;
        long ticket = ++aspectGeneration; string? identity = page.MediaIdentity;
        try
        {
            await page.AspectAsync(value);
            if (ticket == aspectGeneration && ReferenceEquals(page, boundPage) && identity == page.MediaIdentity)
                UpdateControlSelections();
        }
        catch (Exception error)
        {
            if (ticket != aspectGeneration || !ReferenceEquals(page, boundPage) || identity != page.MediaIdentity) return;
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
        pictureClickTimer.Stop(); clickPage = null; clickIdentity = null;
        if (playerWindow is not null && !pip) playerWindow.Close(); else OpenPlayerWindow(false);
    }
    private void OpenPlayerWindow(bool pictureInPicture)
    {
        if (boundPage is not { CanPlay: true } page || pictureInPicture && !page.HasOutput) return;
        ClosePlayerMenus(); playerWindow?.Close();
        Grid? host = null;
        FilmPlayerWindow? dialog = null;
        bool restored = false;
        void Restore()
        {
            if (restored) return;
            restored = true; ClosePlayerMenus(); CancelPlayerInput();
            host?.Children.Remove(PlayerFrame);
            if (!ReferenceEquals(PlayerSlot.Child, PlayerFrame)) PlayerSlot.Child = PlayerFrame;
            page.RetainOwner(null);
            if (dialog is not null && ReferenceEquals(playerWindow, dialog)) { playerWindow = null; pip = false; }
            if (!IsLoaded && boundPage is not null) boundPage.PropertyChanged -= PageChanged;
            UpdatePlayerWindowState(); UpdateLayoutMode(); UpdateMedia(); ShowPlayerControls();
        }
        try
        {
            PlayerSlot.Child = null;
            host = new Grid { Background = new SolidColorBrush(Colors.Black), DataContext = page };
            host.Children.Add(PlayerFrame);
            dialog = new FilmPlayerWindow(host) { Title = page.Title, MinWidth = 380, MinHeight = 214 };
            dialog.Resize(640, 360);
            dialog.AppWindow.SetPresenter(pictureInPicture ? AppWindowPresenterKind.CompactOverlay : AppWindowPresenterKind.FullScreen);
            playerWindow = dialog; pip = pictureInPicture;
            UpdatePlayerWindowState();
            dialog.Closing += (_, _) => Restore();
            dialog.Closed += async (_, _) =>
            {
                Restore(); await ExecuteAsync(page, page.EndRetainedOwnerAsync, "停止画中画失败");
            };
            dialog.Activate();
            if (pictureInPicture) page.RetainOwner(dialog);
            ShowPlayerControls();
        }
        catch { Restore(); dialog?.Close(); NoticeOutlet.Post(this, "播放器窗口打开失败"); }
    }
    private sealed class FilmPlayerWindow : DesktopWindow
    {
        internal FilmPlayerWindow(Grid root) { Content = root; AttachRoot(); }
    }
    private void Swipe_Begin(object sender, PointerRoutedEventArgs e)
    {
        if (!e.GetCurrentPoint(ShortVideoGesture).Properties.IsLeftButtonPressed) return;
        e.Handled = true; swipeStart = e.GetCurrentPoint(ShortVideoGesture).Position;
        ShortVideoGesture.CapturePointer(e.Pointer);
    }
    private async void Swipe_End(object sender, PointerRoutedEventArgs e)
    {
        e.Handled = true;
        var start = swipeStart; swipeStart = null; ShortVideoGesture.ReleasePointerCapture(e.Pointer);
        if (start is { } point)
        {
            double distance = e.GetCurrentPoint(ShortVideoGesture).Position.Y - point.Y;
            if (Math.Abs(distance) < 48) SchedulePictureClick(); else await SwipeAsync(distance);
        }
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
        long now = Environment.TickCount64;
        if (now - lastSwipe < 250) return Task.CompletedTask;
        lastSwipe = now;
        return ExecuteAsync(page, () => page.CommandAsync(distance < 0 ? "next" : "previous"));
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

    private static void PageRail(ScrollViewer rail, int direction)
    {
        rail.ChangeView(rail.HorizontalOffset + direction * rail.ViewportWidth * .85, null, null);
    }

    private void Rail_ScrollChanged(object sender, ScrollViewerViewChangedEventArgs e) => UpdateRailButtons();

    private void UpdateRailButtons()
    {
        if (RelatedNext is null) return;
        RelatedPrevious.IsEnabled = RelatedScroll.HorizontalOffset > .5;
        RelatedNext.IsEnabled = RelatedScroll.ScrollableWidth - RelatedScroll.HorizontalOffset > .5;
    }

}
