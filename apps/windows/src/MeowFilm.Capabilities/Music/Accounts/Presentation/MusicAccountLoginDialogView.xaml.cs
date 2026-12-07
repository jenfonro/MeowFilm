using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicAccountLoginDialogView : UserControl
{
    public MusicAccountsController Accounts { get; }
    public MusicAccountLoginDialogView(MusicAccountsController accounts)
    {
        Accounts = accounts;
        InitializeComponent();
    }
    private void ShowNotice(string message) => NoticeOutlet.Post(this, message);
    private async Task RunAsync(Func<Task> action)
    {
        try { await action(); }
        catch (Exception error) { ShowNotice(MusicErrors.ErrorText(error)); }
    }
    private async void Refresh_Click(object sender, RoutedEventArgs e) => await RunAsync(Accounts.BeginAccountQrAsync);
    private async void Sms_Toggled(object sender, RoutedEventArgs e)
    {
        await RunAsync(Accounts.CancelAccountAsync);
        SmsFields.Visibility = SmsMode.IsOn ? Visibility.Visible : Visibility.Collapsed;
        QrImage.Visibility = RefreshQr.Visibility = SmsMode.IsOn ? Visibility.Collapsed : Visibility.Visible;
        if (!SmsMode.IsOn) await RunAsync(Accounts.BeginAccountQrAsync);
    }
    private async void Send_Click(object sender, RoutedEventArgs e) => await RunAsync(() => Accounts.SendAccountSmsAsync(Phone.Text, Country.Text));
    private async void Login_Click(object sender, RoutedEventArgs e) => await RunAsync(() => Accounts.LoginAccountSmsAsync(Phone.Text, Country.Text, Captcha.Text));
    private async void Close_Click(object sender, RoutedEventArgs e)
    {
        await RunAsync(Accounts.CancelAccountAsync);
        DesktopModalHost.Find(this)?.Close(this);
    }
}
