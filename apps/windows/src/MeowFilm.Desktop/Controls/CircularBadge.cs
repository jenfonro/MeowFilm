using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
namespace MeowFilm.Desktop;
public sealed class CircularBadge : Border
{
    public static readonly DependencyProperty TextProperty = DependencyProperty.Register(nameof(Text), typeof(string), typeof(CircularBadge), new PropertyMetadata("", OnTextChanged));
    private readonly TextBlock label = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    public string Text { get => (string)GetValue(TextProperty); set => SetValue(TextProperty, value); }
    public CircularBadge() { Width = Height = 26; CornerRadius = new CornerRadius(13); Child = label; }
    private static void OnTextChanged(DependencyObject d, DependencyPropertyChangedEventArgs e) { var b=(CircularBadge)d; b.label.Text=(string)e.NewValue; b.Visibility=string.IsNullOrEmpty(b.Text)?Visibility.Collapsed:Visibility.Visible; }
}
