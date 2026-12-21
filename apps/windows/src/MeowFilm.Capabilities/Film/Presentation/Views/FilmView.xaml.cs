using System.ComponentModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public partial class FilmView : UserControl, IDesktopHeaderSource
{
    private readonly FilmCapability module;
    private readonly CatalogBrowseView browseView;
    internal FilmSidebarView SidebarView { get; }
    internal CatalogBrowseView BrowseViewControl => browseView;
    private bool hostVisible;
    public FilmCapability Module => module;
    internal FilmPlaybackView PlaybackViewControl => PlaybackView;

    public FilmView(FilmCapability module)
    {
        this.module = module ?? throw new ArgumentNullException(nameof(module));
        SidebarView = new FilmSidebarView(module);
        browseView = new CatalogBrowseView(module.Catalog);
        InitializeComponent();
        BrowseHost.Content = browseView;
        RegisterPropertyChangedCallback(DesktopPresentation.IsHiddenToTrayProperty, (_, _) =>
        {
            if (DesktopPresentation.GetIsHiddenToTray(this)) module.SuspendPresentation(hiddenToTray: true);
        });
        RegisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, (_, _) => SyncHostVisible());
        Loaded += (_, _) =>
        {
            module.PropertyChanged -= OnModulePropertyChanged;
            module.PropertyChanged += OnModulePropertyChanged;
            module.OperationFailed -= OnModuleOperationFailed;
            module.OperationFailed += OnModuleOperationFailed;
            module.Sources.Changed -= OnSourcesChanged;
            module.Sources.Changed += OnSourcesChanged;
            module.Catalog.PropertyChanged -= OnCatalogPropertyChanged;
            module.Catalog.PropertyChanged += OnCatalogPropertyChanged;
            SidebarView.Present();
            SyncHostVisible();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            module.PropertyChanged -= OnModulePropertyChanged;
            module.OperationFailed -= OnModuleOperationFailed;
            module.Sources.Changed -= OnSourcesChanged;
            module.Catalog.PropertyChanged -= OnCatalogPropertyChanged;
            hostVisible = false;
            module.SuspendPresentation(hiddenToTray: DesktopPresentation.GetIsHiddenToTray(this));
        };
    }

    private void SyncHostVisible()
    {
        bool next = IsLoaded && DesktopPresentation.GetIsHostVisible(this);
        if (next == hostVisible) return;
        hostVisible = next;
        if (next) module.ResumePresentation();
    }

    private void OnModuleOperationFailed(object? sender, string message) => NoticeOutlet.Post(this, message, module);
    private void OnSourcesChanged(object? sender, EventArgs e) => PresentSidebar();
    private void OnCatalogPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(FilmCatalogController.SelectedSourceKey)) PresentSidebar();
    }
    private void PresentSidebar()
    {
        if (DispatcherQueue.HasThreadAccess) SidebarView.Present();
        else DispatcherQueue.TryEnqueue(SidebarView.Present);
    }
    public DesktopHeaderContribution Header =>
        new(module.Heading) { SearchTargetId = "film" };

    public event EventHandler? HeaderChanged;

    private void OnModulePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(e.PropertyName) ||
            e.PropertyName is nameof(FilmCapability.Heading) or nameof(FilmCapability.IsHome))
            HeaderChanged?.Invoke(this, EventArgs.Empty);
    }

    private async void Playback_RecommendationRequested(object? sender, FilmCardActivatedEventArgs e)
    {
        try { await module.OpenRecommendationAsync(e.Item); }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) { }
        catch (Exception error) { NoticeOutlet.Post(this, module.OperationErrorText(error)); }
    }
}
