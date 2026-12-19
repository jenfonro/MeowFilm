using System.Runtime.CompilerServices;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Desktop;

public enum DesktopCursorShape { Default, Hand, IBeam }

/// <summary>Native pointer cursor selection through UIElement.ProtectedCursor; disabled controls keep the default arrow.</summary>
public static class DesktopCursor
{
    public static readonly DependencyProperty ShapeProperty = DependencyProperty.RegisterAttached(
        "Shape", typeof(DesktopCursorShape), typeof(DesktopCursor),
        new PropertyMetadata(DesktopCursorShape.Default, OnShapeChanged));

    public static DesktopCursorShape GetShape(DependencyObject element) => (DesktopCursorShape)element.GetValue(ShapeProperty);
    public static void SetShape(DependencyObject element, DesktopCursorShape value) => element.SetValue(ShapeProperty, value);

    [ThreadStatic] private static InputSystemCursor? arrow;
    [ThreadStatic] private static InputSystemCursor? hand;
    [ThreadStatic] private static InputSystemCursor? iBeam;

    private sealed class ControlState
    {
        public long EnabledCallback;
        public bool Hooked;
    }

    private static readonly ConditionalWeakTable<Control, ControlState> States = new();

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_ProtectedCursor")]
    private static extern void SetProtectedCursor(UIElement element, InputCursor? cursor);

    private static InputSystemCursor Resolve(DesktopCursorShape shape) => shape switch
    {
        DesktopCursorShape.Hand => hand ??= InputSystemCursor.Create(InputSystemCursorShape.Hand),
        DesktopCursorShape.IBeam => iBeam ??= InputSystemCursor.Create(InputSystemCursorShape.IBeam),
        _ => arrow ??= InputSystemCursor.Create(InputSystemCursorShape.Arrow)
    };

    private static void OnShapeChanged(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        if (owner is not UIElement element) return;
        if (owner is Control control)
        {
            var state = States.GetValue(control, static _ => new ControlState());
            if (!state.Hooked)
            {
                state.Hooked = true;
                control.Loaded += OnControlLoaded;
                control.Unloaded += OnControlUnloaded;
            }
            if (control.IsLoaded) HookEnabled(control, state);
        }
        Apply(owner, element);
    }

    private static void OnControlLoaded(object sender, RoutedEventArgs args)
    {
        if (sender is not Control control || !States.TryGetValue(control, out var state)) return;
        HookEnabled(control, state);
        Apply(control, control);
    }

    private static void OnControlUnloaded(object sender, RoutedEventArgs args)
    {
        if (sender is not Control control || !States.TryGetValue(control, out var state) || state.EnabledCallback == 0) return;
        control.UnregisterPropertyChangedCallback(Control.IsEnabledProperty, state.EnabledCallback);
        state.EnabledCallback = 0;
    }

    private static void HookEnabled(Control control, ControlState state)
    {
        if (state.EnabledCallback != 0) return;
        state.EnabledCallback = control.RegisterPropertyChangedCallback(Control.IsEnabledProperty, (_, _) => Apply(control, control));
    }

    private static void Apply(DependencyObject owner, UIElement element)
    {
        var shape = owner is Control { IsEnabled: false } ? DesktopCursorShape.Default : GetShape(owner);
        SetProtectedCursor(element, Resolve(shape));
    }
}
