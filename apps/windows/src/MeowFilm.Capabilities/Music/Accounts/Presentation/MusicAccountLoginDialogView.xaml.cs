using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicAccountLoginDialogView : UserControl
{
    public MusicAccountsController Accounts { get; }
    private readonly string? targetPlatform;
    public MusicAccountLoginDialogView(MusicAccountsController accounts)
    {
        Accounts = accounts;
        targetPlatform = accounts.SelectedAccount?.Platform;
        InitializeComponent();
        Loaded += (_, _) => Accounts.LoginSucceeded += OnLoginSucceeded;
        Unloaded += (_, _) => Accounts.LoginSucceeded -= OnLoginSucceeded;
    }
    private void OnLoginSucceeded(string platform)
    {
        if (string.Equals(platform, targetPlatform, StringComparison.Ordinal))
            DesktopModalHost.Find(this)?.Close(this);
    }
    private void CloseLogin_Click(object sender, RoutedEventArgs e) => DesktopModalHost.Find(this)?.Close(this);
    private async Task RunAsync(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error)); }
    }
    private async void RefreshQr_Click(object sender, RoutedEventArgs e) => await RunAsync(Accounts.BeginAccountQrAsync);
    private async void SaveQr_Click(object sender, RoutedEventArgs e) => await RunAsync(Accounts.SaveAccountQrAsync);
    private async void QrMode_Click(object sender, RoutedEventArgs e)
    {
        if (QrPanel.Visibility == Visibility.Visible) return;
        SmsPanel.Visibility = Visibility.Collapsed;
        QrPanel.Visibility = Visibility.Visible;
        await RunAsync(Accounts.ResumeAccountQrAsync);
    }
    private async void SmsMode_Click(object sender, RoutedEventArgs e)
    {
        if (SmsPanel.Visibility == Visibility.Visible) return;
        QrPanel.Visibility = Visibility.Collapsed;
        SmsPanel.Visibility = Visibility.Visible;
        SmsPhoneInput.Focus(FocusState.Programmatic);
        await RunAsync(Accounts.BeginAccountSmsAsync);
    }
    private async void SmsSend_Click(object sender, RoutedEventArgs e)
    {
        SmsCodeInput.Password = "";
        await RunAsync(() => Accounts.SendAccountSmsAsync(SmsPhoneInput.Text, Country.Text.TrimStart('+')));
    }
    private async void SmsLogin_Click(object sender, RoutedEventArgs e)
    {
        string code = SmsCodeInput.Password;
        SmsCodeInput.Password = "";
        await RunAsync(() => Accounts.LoginAccountSmsAsync(SmsPhoneInput.Text, Country.Text.TrimStart('+'), code));
    }
}
