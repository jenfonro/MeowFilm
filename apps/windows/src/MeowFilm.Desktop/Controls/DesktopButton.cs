using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;

namespace MeowFilm.Desktop;

/// <summary>Button busy state keeps the command surface non-interactive while its template presents the busy indicator.</summary>
public static class DesktopButton
{
    public static readonly DependencyProperty IsBusyProperty = DependencyProperty.RegisterAttached(
        "IsBusy", typeof(bool), typeof(DesktopButton), new PropertyMetadata(false, OnIsBusyChanged));

    public static bool GetIsBusy(DependencyObject element) => (bool)element.GetValue(IsBusyProperty);
    public static void SetIsBusy(DependencyObject element, bool value) => element.SetValue(IsBusyProperty, value);

    private sealed class InteractionState
    {
        public bool PriorHitTestVisible;
        public bool PriorIsTabStop;
    }

    private static readonly ConditionalWeakTable<Control, InteractionState> InteractionStates = new();

    private static void OnIsBusyChanged(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        if (owner is not Control control) return;
        bool busy = (bool)args.NewValue;
        if (busy)
        {
            var state = InteractionStates.GetValue(control, static target => new InteractionState
            {
                PriorHitTestVisible = target.IsHitTestVisible,
                PriorIsTabStop = target.IsTabStop
            });
            control.IsHitTestVisible = false;
            control.IsTabStop = false;
            return;
        }
        if (!InteractionStates.TryGetValue(control, out var prior)) return;
        InteractionStates.Remove(control);
        control.IsHitTestVisible = prior.PriorHitTestVisible;
        control.IsTabStop = prior.PriorIsTabStop;
    }
}

public sealed class BusyOpacityConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, string language) => value is true ? 0d : 1d;
    public object ConvertBack(object value, Type targetType, object parameter, string language) => throw new NotSupportedException();
}

public sealed class BusyVisibilityConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, string language)
    {
        bool visible = value is true;
        if (parameter as string == "Not") visible = !visible;
        return visible ? Visibility.Visible : Visibility.Collapsed;
    }

    public object ConvertBack(object value, Type targetType, object parameter, string language) => throw new NotSupportedException();
}
