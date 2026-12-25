using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Markup;

namespace MeowFilm.Desktop;

[ContentProperty(Name = nameof(BodyContent))]
public sealed partial class ModalDialogChrome : UserControl
{
    public static readonly DependencyProperty TitleProperty = DependencyProperty.Register(nameof(Title), typeof(string), typeof(ModalDialogChrome), new PropertyMetadata("", OnPropertyChanged));
    public static readonly DependencyProperty HeaderActionsProperty = DependencyProperty.Register(nameof(HeaderActions), typeof(object), typeof(ModalDialogChrome), new PropertyMetadata(null, OnPropertyChanged));
    public static readonly DependencyProperty BodyContentProperty = DependencyProperty.Register(nameof(BodyContent), typeof(object), typeof(ModalDialogChrome), new PropertyMetadata(null, OnPropertyChanged));
    public static readonly DependencyProperty ErrorContentProperty = DependencyProperty.Register(nameof(ErrorContent), typeof(object), typeof(ModalDialogChrome), new PropertyMetadata(null, OnPropertyChanged));
    public static readonly DependencyProperty FooterContentProperty = DependencyProperty.Register(nameof(FooterContent), typeof(object), typeof(ModalDialogChrome), new PropertyMetadata(null, OnPropertyChanged));
    public static readonly DependencyProperty ShowCloseButtonProperty = DependencyProperty.Register(nameof(ShowCloseButton), typeof(bool), typeof(ModalDialogChrome), new PropertyMetadata(true, OnPropertyChanged));
    public string Title { get => (string)GetValue(TitleProperty); set => SetValue(TitleProperty, value); }
    public object? HeaderActions { get => GetValue(HeaderActionsProperty); set => SetValue(HeaderActionsProperty, value); }
    public object? BodyContent { get => GetValue(BodyContentProperty); set => SetValue(BodyContentProperty, value); }
    public object? ErrorContent { get => GetValue(ErrorContentProperty); set => SetValue(ErrorContentProperty, value); }
    public object? FooterContent { get => GetValue(FooterContentProperty); set => SetValue(FooterContentProperty, value); }
    public bool ShowCloseButton { get => (bool)GetValue(ShowCloseButtonProperty); set => SetValue(ShowCloseButtonProperty, value); }
    public event EventHandler? CloseRequested;
    public ModalDialogChrome() { InitializeComponent(); AutomationProperties.SetName(this, "弹窗"); UpdateVisuals(); }
    private static void OnPropertyChanged(DependencyObject d, DependencyPropertyChangedEventArgs e) => ((ModalDialogChrome)d).UpdateVisuals();
    private void UpdateVisuals()
    {
        if (CloseButton is not null) CloseButton.Visibility = ShowCloseButton ? Visibility.Visible : Visibility.Collapsed;
        if (Error is not null) Error.Visibility = HasContent(ErrorContent) ? Visibility.Visible : Visibility.Collapsed;
        if (Footer is not null) Footer.Visibility = HasContent(FooterContent) ? Visibility.Visible : Visibility.Collapsed;
    }
    private static bool HasContent(object? value) => value is not null && (value is not string text || !string.IsNullOrWhiteSpace(text));
    private void OnCloseClick(object sender, RoutedEventArgs e) => CloseRequested?.Invoke(this, EventArgs.Empty);
}
