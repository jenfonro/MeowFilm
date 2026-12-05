using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

internal sealed class UserScrollIntent
{
    private readonly HashSet<ScrollViewer> attachedScrolls = [];
    private readonly HashSet<ScrollBar> attachedBars = [];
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
        if (!attachedScrolls.Add(scroll)) return;

        void TryHookScrollBar()
        {
            if (VisualTreeHelper.GetChildrenCount(scroll) > 0 &&
                (VisualTreeHelper.GetChild(scroll, 0) as FrameworkElement)?.FindName("VerticalScrollBar") is ScrollBar bar &&
                attachedBars.Add(bar))
            {
                bar.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) =>
                {
                    gestureMoved = false;
                    trackingGesture = true;
                    Active = false;
                }), true);
            }
        }

        TryHookScrollBar();
        scroll.Loaded += (_, _) => TryHookScrollBar();
        scroll.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            if (e.OriginalSource is not ScrollBar && e.Pointer.PointerDeviceType == Microsoft.UI.Input.PointerDeviceType.Mouse) return;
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
