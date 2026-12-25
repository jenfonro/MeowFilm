using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

public sealed partial class AccountQrBox : UserControl
{
    public static readonly DependencyProperty ImageProperty = DependencyProperty.Register(
        nameof(Image), typeof(ImageSource), typeof(AccountQrBox), new PropertyMetadata(null, Changed));
    public static readonly DependencyProperty IsLoadingProperty = DependencyProperty.Register(
        nameof(IsLoading), typeof(bool), typeof(AccountQrBox), new PropertyMetadata(false, Changed));
    public static readonly DependencyProperty IsRefreshPromptVisibleProperty = DependencyProperty.Register(
        nameof(IsRefreshPromptVisible), typeof(bool), typeof(AccountQrBox), new PropertyMetadata(false, Changed));

    public ImageSource? Image { get => (ImageSource?)GetValue(ImageProperty); set => SetValue(ImageProperty, value); }
    public bool IsLoading { get => (bool)GetValue(IsLoadingProperty); set => SetValue(IsLoadingProperty, value); }
    public bool IsRefreshPromptVisible { get => (bool)GetValue(IsRefreshPromptVisibleProperty); set => SetValue(IsRefreshPromptVisibleProperty, value); }
    public bool CanRefresh => !IsLoading;
    public event RoutedEventHandler? RefreshRequested;

    public AccountQrBox()
    {
        InitializeComponent();
        PointerEntered += (_, _) => RefreshState("PointerOver");
        PointerExited += (_, _) => RefreshState(IsRefreshPromptVisible ? "Prompt" : "Normal");
        RefreshButton.GotFocus += (_, _) => RefreshState("Focused");
        RefreshButton.LostFocus += (_, _) => RefreshState(IsRefreshPromptVisible ? "Prompt" : "Normal");
        RefreshButton.PointerPressed += (_, _) => RefreshState("Pressed");
        RefreshButton.PointerReleased += (_, _) => RefreshState("PointerOver");
        RefreshState("Normal");
    }

    private static void Changed(DependencyObject owner, DependencyPropertyChangedEventArgs args)
    {
        var box = (AccountQrBox)owner;
        box.Bindings.Update();
        box.RefreshState(null);
    }

    private void RefreshState(string? state)
    {
        string next = IsLoading ? "Loading" : state ?? (IsRefreshPromptVisible ? "Prompt" : "Normal");
        VisualStateManager.GoToState(RefreshLayer, next, false);
    }

    private void Refresh_Click(object sender, RoutedEventArgs e) => RefreshRequested?.Invoke(this, e);
}
