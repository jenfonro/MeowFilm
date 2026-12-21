using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed class FilmSidebarItem : INotifyPropertyChanged
{
    private string name;
    private bool selected;
    internal FilmSidebarItem(FilmSourceKey key, string name, bool selected) { Key = key; this.name = name; this.selected = selected; }
    public FilmSourceKey Key { get; }
    public string Name => name;
    public Visibility SelectedVisibility => selected ? Visibility.Visible : Visibility.Collapsed;
    public event PropertyChangedEventHandler? PropertyChanged;
    internal void Update(string nextName, bool nextSelected)
    {
        if (name != nextName) { name = nextName; PropertyChanged?.Invoke(this, new(nameof(Name))); }
        if (selected != nextSelected) { selected = nextSelected; PropertyChanged?.Invoke(this, new(nameof(SelectedVisibility))); }
    }
}

public sealed partial class FilmSidebarView : UserControl
{
    private readonly FilmCapability module;
    private FilmSourceKey[]? dragStart;
    internal ObservableCollection<FilmSidebarItem> Items { get; } = [];
    internal FilmSidebarView(FilmCapability module)
    {
        this.module = module;
        InitializeComponent();
        SourceRows.ItemsSource = Items;
    }
    internal void Present()
    {
        var desired = module.Sources.Videos.Where(video => video.Options.Enabled && video.Options.HomeVisible)
            .OrderBy(video => video.Order).ToArray();
        var keys = desired.Select(video => video.Key).ToHashSet();
        for (int i = Items.Count - 1; i >= 0; i--) if (!keys.Contains(Items[i].Key)) Items.RemoveAt(i);
        for (int i = 0; i < desired.Length; i++)
        {
            var video = desired[i];
            int old = -1;
            for (int j = i; j < Items.Count; j++) if (Items[j].Key == video.Key) { old = j; break; }
            if (old < 0) Items.Insert(i, new(video.Key, video.Name, video.Key == module.Catalog.SelectedSourceKey));
            else { if (old != i) Items.Move(old, i); Items[i].Update(video.Name, video.Key == module.Catalog.SelectedSourceKey); }
        }
    }
    private void Manage_Click(object sender, RoutedEventArgs e) => module.RequestSettings();
    private async void Source_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not FilmSidebarItem item) return;
        try
        {
            await module.Catalog.SelectSourceAsync(item.Key);
            if (module.Route != FilmCapability.HomeRoute) module.RequestHome();
            Present();
        }
        catch (Exception error) when (error is not OperationCanceledException)
        { NoticeOutlet.Post(this, module.OperationErrorText(error)); }
    }
    private void List_DragItemsStarting(object sender, DragItemsStartingEventArgs e) => dragStart = Items.Select(item => item.Key).ToArray();
    private async void List_DragItemsCompleted(ListViewBase sender, DragItemsCompletedEventArgs e)
    {
        var before = dragStart; dragStart = null;
        if (before is null || e.DropResult != DataPackageOperation.Move) return;
        var next = Items.Select(item => item.Key).ToArray();
        if (before.SequenceEqual(next)) return;
        try { await module.Sources.ReorderHomeVideosAsync(next); }
        catch (Exception error) when (error is not OperationCanceledException)
        { Present(); NoticeOutlet.Post(this, module.OperationErrorText(error)); }
    }
}
