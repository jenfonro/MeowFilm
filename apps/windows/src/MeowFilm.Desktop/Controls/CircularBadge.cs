using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
namespace MeowFilm.Desktop;
[ContentProperty(Name = nameof(Content))]
public sealed class CircularBadge : ContentControl
{
    public static readonly DependencyProperty TextProperty = DependencyProperty.Register(nameof(Text), typeof(string), typeof(CircularBadge), new PropertyMetadata("", OnTextChanged));
    private readonly TextBlock label = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    public string Text { get => (string)GetValue(TextProperty); set => SetValue(TextProperty, value); }
    public CircularBadge()
    {
        Width = Height = 26;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        var border = new Border { Child = label };
        Content = border;
        SizeChanged += (_, _) => border.CornerRadius = new CornerRadius(Math.Min(ActualWidth, ActualHeight) / 2);
        RegisterPropertyChangedCallback(BackgroundProperty, (_, _) => border.Background = Background);
        RegisterPropertyChangedCallback(BorderBrushProperty, (_, _) => border.BorderBrush = BorderBrush);
        RegisterPropertyChangedCallback(BorderThicknessProperty, (_, _) => border.BorderThickness = BorderThickness);
        RegisterPropertyChangedCallback(PaddingProperty, (_, _) => border.Padding = Padding);
        RegisterPropertyChangedCallback(ForegroundProperty, (_, _) => label.Foreground = Foreground);
        label.Foreground = Foreground;
    }
    private static void OnTextChanged(DependencyObject d, DependencyPropertyChangedEventArgs e) { var b=(CircularBadge)d; b.label.Text=(string)e.NewValue; b.Visibility=string.IsNullOrEmpty(b.Text)?Visibility.Collapsed:Visibility.Visible; }
}
