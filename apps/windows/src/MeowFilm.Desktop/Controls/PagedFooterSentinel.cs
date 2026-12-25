using Microsoft.UI.Xaml;
namespace MeowFilm.Desktop;
public sealed class PagedFooterSentinel : FrameworkElement
{
    private bool reached;
    public event EventHandler? Reached;
    public PagedFooterSentinel() { Height = 1; EffectiveViewportChanged += OnEffectiveViewportChanged; }
    private void OnEffectiveViewportChanged(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        bool visible = args.BringIntoViewDistanceY <= 120 && args.EffectiveViewport.Width > 0 && args.EffectiveViewport.Height > 0;
        if (visible && !reached) { reached = true; Reached?.Invoke(this, EventArgs.Empty); }
        else if (!visible) reached = false;
    }
    public void Reset() => reached = false;
}
