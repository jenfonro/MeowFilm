using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class NovelSidebarView : UserControl
{
    private readonly NovelCapability module;
    internal ObservableCollection<CapabilitySidebarSourceItem> Items { get; } = [];
    private readonly Dictionary<CapabilitySidebarSourceItem, NovelSource> sources = [];
    internal NovelSidebarView(NovelCapability module) { this.module = module; InitializeComponent(); }
    internal void Present()
    {
        var desired = module.Sources.Sources.Where(source => source.Enabled).ToArray();
        var selected = module.Discovery.ExploreSource?.InstallationId;
        if (Items.Count == desired.Length && Items.Select(item => item.Name).SequenceEqual(desired.Select(source => source.Name)) && Items.Select((item, index) => item.SelectedVisibility == (desired[index].InstallationId == selected ? Visibility.Visible : Visibility.Collapsed)).All(value => value)) return;
        Items.Clear(); sources.Clear();
        foreach (var source in desired)
        {
            var item = new CapabilitySidebarSourceItem(source.Name, NovelDiscoveryController.CanExplore(source), source.InstallationId == selected ? Visibility.Visible : Visibility.Collapsed);
            Items.Add(item); sources[item] = source;
        }
    }
    private void Manage_Click(object sender, RoutedEventArgs e) => module.RequestSettings();
    private async void Source_Click(object sender, CapabilitySidebarSourceItemEventArgs e)
    {
        if (!sources.TryGetValue(e.Item, out var source)) return;
        if (module.Route == NovelCapability.HomeRoute) module.RunUi(ct => module.Discovery.SwitchExploreSourceAsync(source, ct));
        else { module.Discovery.SelectExploreSource(source); module.Request(NovelCapability.HomeRoute); }
        Present();
    }
}
