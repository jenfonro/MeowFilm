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
    { if (e.PropertyName == nameof(PanAccounts.LoginRow)) UpdateFields(); }
    private void UpdateFields()
    {
        if (ReferenceEquals(row, Accounts.LoginRow)) return;
        ClearInputs(); Fields.Children.Clear(); inputs.Clear();
        row = Accounts.LoginRow;
        if (row is null) return;
        foreach (var field in row.CredentialFields)
        {
            Control input = field.IsSecret
                ? new PasswordBox { PasswordRevealMode = PasswordRevealMode.Peek }
                : new TextBox { Style = (Style)DesktopVisual.Resource(this, "Settings.TextBox") };
            input.CornerRadius = new CornerRadius(10); input.Height = 40;
            AutomationProperties.SetName(input, field.Label);
            Fields.Children.Add(new TextBlock { Text = field.Label, Style = (Style)DesktopVisual.Resource(this, "Settings.Text") });
            input.Tag = field;
            inputs.Add(input); Fields.Children.Add(input);
        }
    }
    private void ClearInputs()
    { foreach (var input in inputs) if (input is PasswordBox secret) secret.Password = ""; else ((TextBox)input).Text = ""; }
    internal void Detach() { Accounts.PropertyChanged -= OwnerChanged; ClearInputs(); }
    private static bool ManualMode(bool qr) => !qr;
    private void CloseLogin_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, this);
    private async void Qr_Click(object sender, RoutedEventArgs e) { ClearInputs(); await Accounts.SwitchMethodAsync(true); }
    private async void Manual_Click(object sender, RoutedEventArgs e) => await Accounts.SwitchMethodAsync(false);
    private async void Retry_Click(object sender, RoutedEventArgs e) => await Accounts.RetryQrAsync();
    private async void Save_Click(object sender, RoutedEventArgs e)
    {
        var draft = inputs.ToDictionary(input => ((PanCredentialField)input.Tag).Id,
            input => input is PasswordBox secret ? secret.Password : ((TextBox)input).Text);
        var save = Accounts.SaveAsync(draft);
        draft.Clear(); ClearInputs();
        await save;
    }
}
