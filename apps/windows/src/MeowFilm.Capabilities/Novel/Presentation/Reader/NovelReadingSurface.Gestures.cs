using Microsoft.UI.Xaml.Input;
namespace MeowFilm.Capabilities;

public sealed partial class NovelReadingSurface
{
    internal event EventHandler? InteractionStarted;
    internal event EventHandler? DragStarted;
    internal void ForwardStagePointerPressed(PointerRoutedEventArgs e) { InteractionStarted?.Invoke(this, EventArgs.Empty); Pressed(this, e); }
    internal void ForwardStagePointerMoved(PointerRoutedEventArgs e) => Moved(this, e);
    internal void ForwardStagePointerReleased(PointerRoutedEventArgs e) => Released(this, e);
}
