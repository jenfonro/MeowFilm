using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Desktop;

public sealed partial class NetworkSourceDialogView : UserControl
{
    public event EventHandler? InputChanged;

    public string SourceName
    {
        get => NameBox.Text.Trim();
        set => NameBox.Text = value ?? "";
    }

    public string SourceAddress
    {
        get => SourceBox.Text.Trim();
        set => SourceBox.Text = value ?? "";
    }

    public NetworkSourceDialogView() => InitializeComponent();

    public void FocusInput() => SourceBox.Focus(FocusState.Programmatic);

    private void OnFieldTextChanged(object sender, TextChangedEventArgs e) =>
        InputChanged?.Invoke(this, EventArgs.Empty);

    public static async Task<bool> ShowAsync(
        FrameworkElement owner,
        string title,
        string? initialName,
        string? initialAddress,
        string primaryButtonText,
        Func<string, string, Task> onSubmitAsync,
        CancellationToken cancellationToken = default)
    {
        var view = new NetworkSourceDialogView
        {
            SourceName = initialName ?? "",
            SourceAddress = initialAddress ?? ""
        };
        var request = new DesktopDialogRequest
        {
            Title = title,
            Content = view,
            PrimaryButtonText = primaryButtonText,
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            MinWidth = 380,
            MaxWidth = 520,
            IsPrimaryEnabled = !string.IsNullOrWhiteSpace(view.SourceAddress),
            OnOpened = view.FocusInput,
            OnPrimaryAsync = async () =>
            {
                await onSubmitAsync(view.SourceName, view.SourceAddress);
                return true;
            }
        };
        void OnChanged(object? sender, EventArgs e) =>
            request.IsPrimaryEnabled = !string.IsNullOrWhiteSpace(view.SourceAddress);
        view.InputChanged += OnChanged;
        try
        {
            return await DesktopModalHost.ShowDialogAsync(owner, request, cancellationToken) == DesktopDialogResult.Primary;
        }
        finally
        {
            view.InputChanged -= OnChanged;
        }
    }
}
