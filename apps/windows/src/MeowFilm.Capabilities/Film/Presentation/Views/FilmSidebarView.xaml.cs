using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed partial class FilmSidebarView : UserControl
{
    private readonly FilmCapability module;
    internal ObservableCollection<CapabilitySidebarSourceItem> Items { get; } = [];
    private readonly Dictionary<CapabilitySidebarSourceItem, FilmSourceKey> keys = [];
    internal FilmSidebarView(FilmCapability module)
    {
        this.module = module;
        InitializeComponent();
    }

    internal void Present()
    {
        var desired = module.Sources.Videos.Where(video => video.Options.Enabled && video.Options.HomeVisible)
            .OrderBy(video => video.Order).ToArray();
        var current = Items.Select(item => item.Name).ToArray();
        var next = desired.Select(video => video.Name).ToArray();
        var selected = desired.Select(video => video.Key == module.Catalog.SelectedSourceKey).ToArray();
        if (current.SequenceEqual(next) && Items.Select((item, i) => item.SelectedVisibility == (selected[i] ? Visibility.Visible : Visibility.Collapsed)).All(v => v))
            return;
        Items.Clear();
        keys.Clear();
        for (int i = 0; i < desired.Length; i++)
        {
            var item = new CapabilitySidebarSourceItem(desired[i].Name, true, selected[i] ? Visibility.Visible : Visibility.Collapsed);
            Items.Add(item);
            keys[item] = desired[i].Key;
        }
    }

    private void Manage_Click(object sender, RoutedEventArgs e) => module.RequestSettings();

    private async void Source_Click(object sender, CapabilitySidebarSourceItemEventArgs e)
    {
        var item = Items.FirstOrDefault(value => ReferenceEquals(value, e.Item));
        if (item is null || !keys.TryGetValue(item, out var key)) return;
        try
        {
            await module.Catalog.SelectSourceAsync(key);
            if (module.Route != FilmCapability.HomeRoute) module.RequestHome();
            Present();
        }
        catch (Exception error) when (error is not OperationCanceledException)
        { NoticeOutlet.Post(this, module.OperationErrorText(error)); }
    }
}
