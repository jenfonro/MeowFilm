using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed class FilmListView : ListView
{
    public ScrollViewer? ScrollHost { get; private set; }
    public event EventHandler? ScrollHostChanged;

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        var scrollHost = (ScrollViewer?)GetTemplateChild("ScrollViewer");
        if (ReferenceEquals(ScrollHost, scrollHost)) return;
        ScrollHost = scrollHost;
        ScrollHostChanged?.Invoke(this, EventArgs.Empty);
    }
}
