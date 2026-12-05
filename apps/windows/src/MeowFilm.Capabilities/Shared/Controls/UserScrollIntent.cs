using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Capabilities;

internal sealed class UserScrollIntent
{
    private ScrollViewer? attachedScroll;
    private bool trackingGesture;
    private bool gestureMoved;

    public bool Active { get; private set; }

    public bool Accepts(FrameworkElement owner, bool intermediate)
    {
        bool accepts = Active && owner.IsLoaded && owner.Visibility == Visibility.Visible;
        if (!intermediate) Clear();
        return accepts;
    }

    public void Attach(ScrollViewer scroll)
    {
        if (ReferenceEquals(attachedScroll, scroll)) return;
        attachedScroll = scroll;
        scroll.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            bool scrollbar = e.OriginalSource is ScrollBar || e.OriginalSource is FrameworkElement { TemplatedParent: ScrollBar };
            if (!scrollbar && e.Pointer.PointerDeviceType == Microsoft.UI.Input.PointerDeviceType.Mouse) return;
            gestureMoved = false;
            trackingGesture = true;
            Active = false;
        }), true);
        scroll.ViewChanging += (_, e) =>
        {
            if (!trackingGesture || e.NextView.VerticalOffset == scroll.VerticalOffset) return;
            gestureMoved = true;
            Active = e.NextView.VerticalOffset > scroll.VerticalOffset;
        };
        scroll.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) =>
        {
            if (trackingGesture && !gestureMoved) Clear();
        }), true);
        scroll.PointerCanceled += (_, _) => Clear();
        scroll.Unloaded += (_, _) => Clear();
    }

    public void Set(bool active) { trackingGesture = false; Active = active; }
    public void Clear() { trackingGesture = false; gestureMoved = false; Active = false; }
}
