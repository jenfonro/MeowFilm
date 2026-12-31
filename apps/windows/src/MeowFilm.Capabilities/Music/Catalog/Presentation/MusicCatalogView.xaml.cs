using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;

namespace MeowFilm.Capabilities;

/// <summary>Retained home and channel surfaces. Search results use their own view and controller.</summary>
public partial class MusicCatalogView : UserControl
{
    public MusicHomeController? Home { get; private set; }
    public MusicExploreController? Explore { get; private set; }
    private readonly MusicCatalogSectionDisplayCollection homeDisplay = new();
    private readonly Dictionary<ObservableCollection<MusicCatalogSection>, (MusicCatalogSectionDisplayCollection Display, ItemsControl View)> channels = [];
    private MusicCatalogContext? homeContext, exploreContext;
    private bool showHome = true;
    private ItemsControl? activeChannel;
    public ObservableCollection<MusicCatalogCard> PrimaryChannels { get; } = [];
    public ObservableCollection<MusicCatalogCard> MoreChannels { get; } = [];
    internal ScrollViewer ActiveScroll => showHome ? HomeScroll : CatalogScroll;
    internal Shelf? FindSectionShelf(MusicCatalogSection target)
    {
        var items = showHome ? HomeItems : activeChannel;
        if (items is null) return null;
        for (int index = 0; index < items.Items.Count; index++)
        {
            var container = items.ContainerFromIndex(index);
            var view = container as MusicCatalogSectionView;
            if (container is ContentPresenter presenter && VisualTreeHelper.GetChildrenCount(presenter) > 0)
                view = VisualTreeHelper.GetChild(presenter, 0) as MusicCatalogSectionView;
            if (view is not null && ReferenceEquals(view.BoundSection, target)) return view.ShelfControl;
        }
        return null;
    }
    public MusicCatalogView()
    {
        InitializeComponent(); HomeItems.ItemsSource = homeDisplay.Items;
        Loaded += (_, _) => Attach();
        Unloaded += (_, _) => { if (!IsLoaded) Detach(); };
    }
    internal void Bind(MusicHomeController home, MusicExploreController explore, MusicLibraryController library,
        MusicNativeCatalogOwner catalog, MusicCatalogOptionalReadService optionalReads, bool playlistListView = false,
        Action<FrameworkElement>? animateQueueAdd = null)
    {
        Detach(); Home = home; Explore = explore;
        bool initialListView = playlistListView || home.PlaylistListView;
        home.PlaylistListViewChanged -= PlaylistListViewChanged;
        home.PlaylistListViewChanged += PlaylistListViewChanged;
        homeContext = new(library, home.OpenCardAsync, home.PlayCardAsync,
            card => MusicCatalogActions.PlayAsync(catalog, optionalReads.Actions, card, append: true), home.ReportUiError,
            home.SelectSectionTab, Visible: optionalReads.UpdateVisibleSlot, PlaylistListView: initialListView, PlaybackState: home.CatalogPlayback, AnimateQueueAdd: animateQueueAdd);
        exploreContext = new(library, explore.OpenCardAsync, explore.PlayCardAsync,
            card => MusicCatalogActions.PlayAsync(catalog, optionalReads.Actions, card, append: true), explore.ReportUiError,
            explore.SelectSectionTab, Visible: optionalReads.UpdateVisibleSlot, PlaylistListView: initialListView, PlaybackState: explore.CatalogPlayback, AnimateQueueAdd: animateQueueAdd);
        homeDisplay.SetContext(homeContext); homeDisplay.Observe(home.HomeSections);
        Bindings.Update(); if (IsLoaded) Attach(); Refresh();
    }
    private void Attach()
    {
        if (Home is not null)
        {
            Home.PropertyChanged -= Changed; Home.PropertyChanged += Changed;
            Home.PlaylistListViewChanged -= PlaylistListViewChanged; Home.PlaylistListViewChanged += PlaylistListViewChanged;
        }
        if (Explore is not null) { Explore.PropertyChanged -= Changed; Explore.PropertyChanged += Changed; }
        Refresh();
    }
    private void Detach()
    { if (Home is not null) { Home.PropertyChanged -= Changed; Home.PlaylistListViewChanged -= PlaylistListViewChanged; } if (Explore is not null) Explore.PropertyChanged -= Changed; }
    private void PlaylistListViewChanged(bool value)
    {
        if (Home is not null) homeContext = homeContext! with { PlaylistListView = value };
        if (Explore is not null) exploreContext = exploreContext! with { PlaylistListView = value };
        homeDisplay.SetContext(homeContext);
        foreach (var page in channels.Values) page.Display.SetContext(exploreContext);
    }
    private void Changed(object? sender, PropertyChangedEventArgs args) { if (args.PropertyName is null or "" || args.PropertyName is nameof(MusicExploreController.ChannelTabs) or nameof(MusicExploreController.ChannelSections) or nameof(MusicExploreController.CurrentChannelKey) or nameof(MusicExploreController.HasChannelTabs) or nameof(MusicExploreController.HasCatalogTags) or nameof(MusicExploreController.HasVipCards) or nameof(MusicHomeController.IsLoading) or nameof(MusicExploreController.IsLoading)) Refresh(); if (sender == Explore && args.PropertyName == nameof(MusicExploreController.VipSign)) Bindings.Update(); }
    internal void ClearChannelPages()
    {
        foreach (var page in channels.Values)
        {
            page.Display.Observe([]);
            page.View.ItemsSource = null;
            ChannelPages.Children.Remove(page.View);
        }
        channels.Clear(); activeChannel = null;
    }
    internal void ShowHome(bool value) { showHome = value; Refresh(); }
    private void Refresh()
    {
        HomeScroll.Visibility = showHome ? Visibility.Visible : Visibility.Collapsed;
        CatalogScroll.Visibility = showHome ? Visibility.Collapsed : Visibility.Visible;
        if (Explore is not { } explore) return;
        foreach (var stale in channels.Keys.Where(sections => !explore.OwnsChannelSections(sections)).ToArray())
        {
            var page = channels[stale];
            page.Display.Observe([]);
            page.View.ItemsSource = null;
            ChannelPages.Children.Remove(page.View);
            channels.Remove(stale);
            if (ReferenceEquals(activeChannel, page.View)) activeChannel = null;
        }
        bool loading = showHome ? Home?.IsLoading == true : explore.IsLoading;
        CatalogLoading.Visibility = loading ? Visibility.Visible : Visibility.Collapsed;
        CatalogLoading.IsActive = loading;
        ChannelHeader.Visibility = !showHome && explore.HasChannelTabs == true ? Visibility.Visible : Visibility.Collapsed;
        ChannelFilters.Visibility = !showHome && explore.HasCatalogTags == true ? Visibility.Visible : Visibility.Collapsed;
        VipCards.Visibility = !showHome && explore.HasVipCards ? Visibility.Visible : Visibility.Collapsed;
        MusicContentController.Reconcile(PrimaryChannels, explore.ChannelTabs.Where(card => card.Placement != "more").ToArray(), card => card.Key);
        MusicContentController.Reconcile(MoreChannels, explore.ChannelTabs.Where(card => card.Placement == "more").ToArray(), card => card.Key);
        ChannelMoreButton.Visibility = MoreChannels.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var tab in explore.ChannelTabs) tab.IsSelected = tab.ActionId == explore.CurrentChannelKey;
        ChannelMoreButton.IsChecked = MoreChannels.Any(tab => tab.IsSelected);
        if (!channels.TryGetValue(explore.ChannelSections, out var presentation))
        {
            var display = new MusicCatalogSectionDisplayCollection(); display.SetContext(exploreContext); display.Observe(explore.ChannelSections);
            var view = new ItemsControl { ItemsSource = display.Items, ItemTemplate = (DataTemplate)Resources["Section"], Visibility = Visibility.Collapsed };
            channels.Add(explore.ChannelSections, presentation = (display, view)); ChannelPages.Children.Add(view);
        }
        if (activeChannel != presentation.View)
        { if (activeChannel is not null) activeChannel.Visibility = Visibility.Collapsed; activeChannel = presentation.View; activeChannel.Visibility = Visibility.Visible; }
    }
    private async void Run(Func<Task> action)
    { try { await action(); } catch (Exception error) { (showHome ? (MusicContentController?)Home : Explore)?.ReportUiError(error); } }
    private void VipSign_Click(object sender, RoutedEventArgs args) { if (Explore is { } explore) Run(explore.SignVipAsync); }
    private void VipBanner_Click(object sender, RoutedEventArgs args) { if (Explore is { } explore) Run(explore.OpenVipBannerAsync); }
    private void Channel_Click(object sender, RoutedEventArgs args) { ChannelMorePopup.Hide(); if (Explore is { } explore && sender is FrameworkElement { Tag: MusicCatalogCard card }) Run(() => explore.SelectChannelAsync(card)); }
    private void ChannelMore_Click(object sender, RoutedEventArgs args)
    { ChannelMoreButton.IsChecked = MoreChannels.Any(tab => tab.IsSelected); ChannelMorePopup.ShowAt(ChannelMoreButton); }
    private void ChannelMore_Opened(object sender, object args)
    {
        ChannelMoreChevron.Angle = 180;
        double available = Math.Max(280, ActualWidth - 80);
        ChannelMoreContent.Width = Math.Min(480, available);
    }
    private void ChannelMore_Closed(object sender, object args) { ChannelMoreChevron.Angle = 0; }
    private static SolidColorBrush? signDayAccentBrush, signDaySignedBackgroundBrush;
    private void SignDay_Loaded(object sender, RoutedEventArgs args) => UpdateSignDay(sender);
    private void UpdateSignDay(object sender)
    {
        if (sender is not Grid grid || grid.DataContext is not MusicVipSignDay day || grid.Children.Count < 2) return;
        var ellipse = (Ellipse)grid.Children[0]; var text = (TextBlock)grid.Children[1];
        ellipse.Stroke = day.Today || day.Signed ? signDayAccentBrush ??= DesktopVisual.Brush("#FF3B4D") : DesktopVisual.Brush("#FFC9A88C");
        text.Foreground = ellipse.Stroke;
        ellipse.Fill = day.Signed ? signDaySignedBackgroundBrush ??= DesktopVisual.Brush("#18FF3B4D") : DesktopVisual.TransparentBrush;
    }
    private void Tag_Click(object sender, RoutedEventArgs args) { if (Explore is { } explore && sender is FrameworkElement { Tag: MusicCatalogTag tag }) Run(() => explore.SelectTagAsync(tag)); }

}
