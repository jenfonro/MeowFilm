using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Desktop;

public sealed class ShellNavigationEntry : INotifyPropertyChanged
{
    internal ShellNavigationEntry(ModuleSession owner, NavigationItem item)
    {
        Owner = owner;
        Item = item;
    }

    internal ModuleSession Owner { get; }
    public NavigationItem Item { get; private set; }
    public string Route => Item.Route;
    public string Title => Item.Title;
    public string Glyph => Item.Glyph;
    public string? IconData => Item.IconData;
    public string? Group => Item.Group;
    public DesktopNavigationGroupAction? GroupAction => Item.GroupAction;
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void Apply(NavigationItem next)
    {
        var previous = Item; Item = next;
        if (previous.Title != next.Title) Changed(nameof(Title));
        if (previous.Glyph != next.Glyph) Changed(nameof(Glyph));
        if (previous.IconData != next.IconData) Changed(nameof(IconData));
        if (previous.Group != next.Group) Changed(nameof(Group));
        if (!ReferenceEquals(previous.GroupAction, next.GroupAction)) Changed(nameof(GroupAction));
    }

    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
}

public sealed class ShellNavigationGroup : INotifyPropertyChanged
{
    internal ShellNavigationGroup(ModuleSession owner, string name)
    {
        Owner = owner;
        Name = name;
    }

    internal ModuleSession Owner { get; }
    public string Name { get; }
    public ObservableCollection<ShellNavigationEntry> Items { get; } = [];
    public DesktopNavigationGroupAction? Action { get; private set; }
    public bool HasAction => Action is not null;
    public string ActionAutomationName => Action?.AutomationName ?? "";
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void RefreshAction()
    {
        var next = Items.FirstOrDefault()?.GroupAction;
        if (ReferenceEquals(Action, next)) return;
        Action = next;
        PropertyChanged?.Invoke(this, new(nameof(Action)));
        PropertyChanged?.Invoke(this, new(nameof(HasAction)));
        PropertyChanged?.Invoke(this, new(nameof(ActionAutomationName)));
    }
}

internal sealed class ShellSidebarCoordinator(ShellWindow shell) : IDisposable
{
    private readonly List<ShellNavigationEntry> _sidebar = [];
    private readonly CollectionViewSource _collectionNavigation = new()
    {
        IsSourceGrouped = true,
        ItemsPath = new PropertyPath(nameof(ShellNavigationGroup.Items))
    };
    private readonly ObservableCollection<ShellNavigationEntry> _contentNavigation = [];
    private readonly ObservableCollection<ShellNavigationGroup> _navigationGroups = [];
    private ModuleSession? _sidebarOwner;
    private bool _suppressSelection;

    public bool SuppressSelection => _suppressSelection;

    public void Initialize(IReadOnlyList<IDesktopPage> pages)
    {
        _suppressSelection = true;
        try
        {
            shell.NavigationList.ItemsSource = _contentNavigation;
            shell.NavigationList.ContextRequested += OnContextRequested;
            shell.CollectionNavigationList.ContextRequested += OnContextRequested;
            _collectionNavigation.Source = _navigationGroups;
            shell.CollectionNavigationList.ItemsSource = _collectionNavigation.View;
            _sidebarOwner = shell.Modules.Sessions[0];
            foreach (var session in shell.Modules.Sessions) BindNavigation(session);
            shell.ModuleNavigationList.ItemsSource = shell.Modules.Sessions;
            shell.PublicNavigationList.ItemsSource = pages.Where(page => page.ShowInSidebar).ToArray();
            shell.PublicNavigationList.Visibility = !pages.Any(page => page.ShowInSidebar) ? Visibility.Collapsed : Visibility.Visible;
        }
        finally { _suppressSelection = false; }
    }

    public void BindNavigation(ModuleSession session)
    {
        var navigation = session.Module.Navigation ?? throw new InvalidOperationException();
        if (ReferenceEquals(session.Navigation, navigation)) return;
        if (session.Navigation is not null) session.Navigation.CollectionChanged -= OnNavigationChanged;
        session.Navigation = navigation;
        navigation.CollectionChanged += OnNavigationChanged;
        SynchronizeNavigation(session);
    }

    public void ApplyOwner(ModuleSession current)
    {
        if (ReferenceEquals(_sidebarOwner, current)) return;
        var suppressed = _suppressSelection;
        _suppressSelection = true;
        try
        {
            _sidebarOwner = current;
            RefreshNavigation();
        }
        finally { _suppressSelection = suppressed; }
    }

    public void ApplySidebarContribution(ModuleSession current)
    {
        var sidebar = (current.Module as IDesktopSidebarSource)?.SidebarView;
        if (ReferenceEquals(shell.SidebarContributionHost.Content, sidebar)) return;
        shell.SidebarContributionHost.Content = null;
        if (sidebar is not null) ShellModuleCoordinator.ValidateView(sidebar, shell.SidebarContributionHost);
        shell.SidebarContributionHost.Content = sidebar;
    }

    public void RestoreSelection()
    {
        if (shell.Modules.CurrentSession is not { } current) return;
        var route = shell.Modules.CurrentPage is null && !current.IsSettingsOpen && current.Current is { IsSearch: false } destination ? destination.Value : null;
        _suppressSelection = true;
        try
        {
            var selected = _sidebar.FirstOrDefault(item => ReferenceEquals(item.Owner, current) && string.Equals(item.Route, route, StringComparison.Ordinal));
            shell.ModuleNavigationList.SelectedItem = route is not null && route == current.Module.Navigation.FirstOrDefault()?.Route
                ? current : null;
            if (shell.ModuleNavigationList.SelectedItem is not null) selected = null;
            shell.NavigationList.SelectedItem = selected?.Group is null ? selected : null;
            shell.CollectionNavigationList.SelectedItem = selected?.Group is not null ? selected : null;
            shell.PublicNavigationList.SelectedItem = shell.Modules.CurrentPage is { Page: { ShowInSidebar: true } page } ? page : null;
        }
        finally { _suppressSelection = false; }
    }

    public void ClearPublicPageSelection()
    {
        _suppressSelection = true;
        try { shell.PublicNavigationList.SelectedItem = null; }
        finally { _suppressSelection = false; }
    }

    public void OnModuleItemClick(object sender, ItemClickEventArgs args)
    {
        if (shell.IsClosing || !ReferenceEquals(sender, shell.ModuleNavigationList) ||
            args.ClickedItem is not ModuleSession session) return;
        shell.RunUiAction(() => session.Module.Navigation.FirstOrDefault() is { } home
            ? shell.Modules.NavigateFromUiAsync(session, home.Route)
            : shell.Modules.ActivateAsync(session));
    }

    public void OnNavigationItemClick(object sender, ItemClickEventArgs args)
    {
        if (shell.IsClosing ||
            (!ReferenceEquals(sender, shell.NavigationList) && !ReferenceEquals(sender, shell.CollectionNavigationList)) ||
            shell.Modules.CurrentSession is null) return;
        if (args.ClickedItem is not ShellNavigationEntry item) return;
        shell.RunUiAction(() => shell.Modules.NavigateFromUiAsync(item.Owner, item.Route));
    }

    public void OnContainerContentChanging(ContainerContentChangingEventArgs args)
    {
        args.ItemContainer.ClearValue(AutomationProperties.NameProperty);
        if (args.InRecycleQueue) return;
        string? name = args.Item switch
        {
            ModuleSession session => session.ModuleTitle,
            ShellNavigationEntry entry => entry.Title,
            IDesktopPage page => page.Title,
            _ => null
        };
        if (!string.IsNullOrEmpty(name))
            AutomationProperties.SetName(args.ItemContainer, name);
    }

    public void Dispose()
    {
        shell.NavigationList.ContextRequested -= OnContextRequested;
        shell.CollectionNavigationList.ContextRequested -= OnContextRequested;
        shell.ModuleNavigationList.ItemsSource = null;
        foreach (var session in shell.Modules.Sessions)
            if (session.Navigation is not null) session.Navigation.CollectionChanged -= OnNavigationChanged;
        shell.SidebarContributionHost.Content = null;
    }

    private void OnContextRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        if (!args.TryGetPosition(sender, out var point)) return;
        var entry = (args.OriginalSource as FrameworkElement)?.DataContext as ShellNavigationEntry;
        if (entry is null || entry.Item.ContextActions.Count == 0) return;
        var menu = new MenuFlyout();
        foreach (var action in entry.Item.ContextActions)
            menu.Items.Add(new MenuFlyoutItem { Text = action.AutomationName, Command = action });
        menu.ShowAt(sender, point);
        args.Handled = true;
    }

    private void OnNavigationChanged(object? sender, NotifyCollectionChangedEventArgs e) => shell.QueueUi(() =>
    {
        foreach (var session in shell.Modules.Sessions.Where(session => ReferenceEquals(session.Navigation, sender)))
            SynchronizeNavigation(session);
    });

    private void SynchronizeNavigation(ModuleSession session)
    {
        var suppressed = _suppressSelection;
        _suppressSelection = true;
        try
        {
            var next = new List<ShellNavigationEntry>();
            foreach (var item in session.Navigation!.Where(item => item.ShowInSidebar))
            {
                var entry = _sidebar.FirstOrDefault(entry => ReferenceEquals(entry.Owner, session) && entry.Route == item.Route)
                    ?? new ShellNavigationEntry(session, item);
                entry.Apply(item);
                if (shell.NavigationList.ContainerFromItem(entry) is DependencyObject navContainer)
                    AutomationProperties.SetName(navContainer, entry.Title);
                if (shell.CollectionNavigationList.ContainerFromItem(entry) is DependencyObject colContainer)
                    AutomationProperties.SetName(colContainer, entry.Title);
                next.Add(entry);
            }
            _sidebar.RemoveAll(entry => ReferenceEquals(entry.Owner, session));
            _sidebar.AddRange(next);
            if (ReferenceEquals(_sidebarOwner, session)) RefreshNavigation();
        }
        finally { _suppressSelection = suppressed; }
        if (ReferenceEquals(shell.Modules.CurrentSession, session)) RestoreSelection();
    }

    private void RefreshNavigation()
    {
        var homeRoute = _sidebarOwner?.Module.Navigation.FirstOrDefault()?.Route;
        ReconcileNavigation(_contentNavigation, _sidebar.Where(item => IsCurrentNavigation(item, false, homeRoute)).ToArray());
        var groups = _sidebar.Where(item => IsCurrentNavigation(item, true, homeRoute)).GroupBy(item => item.Group!);
        var next = new List<ShellNavigationGroup>();
        foreach (var group in groups)
        {
            var retained = _navigationGroups.FirstOrDefault(item => ReferenceEquals(item.Owner, _sidebarOwner) && item.Name == group.Key)
                ?? new ShellNavigationGroup(_sidebarOwner!, group.Key);
            ReconcileNavigation(retained.Items, group.ToArray());
            retained.RefreshAction();
            next.Add(retained);
        }
        ReconcileNavigation(_navigationGroups, next);
    }

    private bool IsCurrentNavigation(ShellNavigationEntry entry, bool grouped, string? homeRoute) =>
        ReferenceEquals(entry.Owner, _sidebarOwner) && (entry.Group is not null) == grouped &&
        entry.Route != homeRoute;

    private static void ReconcileNavigation<T>(ObservableCollection<T> target, IReadOnlyList<T> next) where T : class
    {
        var members = next.ToHashSet(ReferenceEqualityComparer.Instance);
        for (int index = target.Count - 1; index >= 0; index--)
            if (!members.Contains(target[index])) target.RemoveAt(index);
        for (int index = 0; index < next.Count; index++)
        {
            if (index < target.Count && ReferenceEquals(target[index], next[index])) continue;
            int old = target.IndexOf(next[index]);
            if (old >= 0) target.Move(old, index); else target.Insert(index, next[index]);
        }
    }
}
