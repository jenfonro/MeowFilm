using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

/// <summary>Native virtualized song list exposing its declared template scroll host.</summary>
public sealed class MusicSongListView : ListView
{
    public ScrollViewer? ScrollHost { get; private set; }
    public MusicSongListView() => Resources.MergedDictionaries.Add(new SharedSongRowResources());

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        ScrollHost = GetTemplateChild("ScrollViewer") as ScrollViewer;
    }
}
