using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed class FilmListView : ListView
{
    internal ScrollViewer? ScrollHost { get; private set; }
    internal event EventHandler? ScrollHostChanged;

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        ScrollHost = (ScrollViewer)GetTemplateChild("ScrollViewer");
        ScrollHostChanged?.Invoke(this, EventArgs.Empty);
    }
}

public sealed class FilmGridView : GridView
{
    internal ScrollViewer? ScrollHost { get; private set; }

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        ScrollHost = (ScrollViewer)GetTemplateChild("ScrollViewer");
    }
}
