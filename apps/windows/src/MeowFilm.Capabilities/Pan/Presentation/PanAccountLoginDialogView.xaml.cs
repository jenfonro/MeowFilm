using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Automation;

namespace MeowFilm.Capabilities;

public sealed partial class PanAccountLoginDialogView : UserControl
{
    public PanAccounts Accounts { get; }
    private readonly List<Control> inputs = [];
    private PanAccountRow? row;
    internal PanAccountLoginDialogView(PanAccounts accounts)
    {
        Accounts = accounts;
        InitializeComponent();
        Accounts.PropertyChanged += OwnerChanged;
        UpdateFields();
    }
    private void OwnerChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(PanAccounts.LoginRow)) UpdateFields();
        else if (e.PropertyName == nameof(PanAccounts.LoginCredentials)) FillEmptyInputs();
    }
    private void UpdateFields()
    {
        if (ReferenceEquals(row, Accounts.LoginRow)) return;
        ClearInputs(); Fields.Children.Clear(); inputs.Clear();
        row = Accounts.LoginRow;
        if (row is null) return;
        foreach (var field in row.CredentialFields.Where(field => field.IsUserEditable))
        {
            Control input = new TextBox { Style = (Style)DesktopVisual.Resource(this, "Settings.TextBox") };
            input.CornerRadius = new CornerRadius(10); input.Height = 34; input.MinHeight = 34;
            input.Background = (Microsoft.UI.Xaml.Media.Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Surface");
            input.BorderBrush = (Microsoft.UI.Xaml.Media.Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Border");
            input.BorderThickness = new Thickness(1);
            DesktopCursor.SetShape(input, DesktopCursorShape.IBeam);
            AutomationProperties.SetName(input, field.Label);
            Fields.Children.Add(new TextBlock { Text = field.Label, Style = (Style)DesktopVisual.Resource(this, "Settings.Text") });
            input.Tag = field;
            inputs.Add(input); Fields.Children.Add(input);
        }
        FillEmptyInputs();
    }
    private void FillEmptyInputs()
    {
        foreach (var input in inputs)
        {
            var field = (PanCredentialField)input.Tag;
            if (input is TextBox text && text.Text.Length == 0 && Accounts.LoginCredentials.TryGetValue(field.Id, out var value)) text.Text = value;
        }
    }
    private void ClearInputs()
    { foreach (var input in inputs) ((TextBox)input).Text = ""; }
    internal void Detach() { Accounts.PropertyChanged -= OwnerChanged; ClearInputs(); }
    private bool ManualMode(bool qr) => !qr;
    private void CloseLogin_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, this);
    private void DialogChrome_CloseRequested(object? sender, EventArgs e) => DesktopModalHost.CloseFor(this, this);
    private async void Qr_Click(object sender, RoutedEventArgs e) => await Accounts.SwitchMethodAsync(true);
    private async void Manual_Click(object sender, RoutedEventArgs e) => await Accounts.SwitchMethodAsync(false);
    private async void Retry_Click(object sender, RoutedEventArgs e) => await Accounts.RetryQrAsync();
    private async void Save_Click(object sender, RoutedEventArgs e)
    {
        var draft = inputs.ToDictionary(input => ((PanCredentialField)input.Tag).Id,
            input => ((TextBox)input).Text);
        var save = Accounts.SaveAsync(draft);
        draft.Clear();
        await save;
    }
}
