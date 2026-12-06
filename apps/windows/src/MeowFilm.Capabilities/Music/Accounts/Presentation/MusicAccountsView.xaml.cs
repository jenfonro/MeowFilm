using System.Collections.ObjectModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicAccountsView : UserControl
{
    public MusicAccountsController Accounts { get; private set; } = null!;
    public ObservableCollection<MusicAccountTableRow> AccountTableRows { get; } = [];
    private void Notice(string message) => NoticeOutlet.Post(this, message);
    public MusicAccountsView()
    {
        InitializeComponent();
        Unloaded += async (_, _) => { if (!IsLoaded && Accounts is not null) await Accounts.DeactivateAsync(); };
    }
    public void Bind(MusicAccountsController accounts)
    {
        if (Accounts is not null) Accounts.Notice -= Notice;
        Accounts = accounts; Accounts.Notice += Notice;
        for (int i = 0; i < accounts.PlatformSettings.Count; i++)
        {
            var row = accounts.PlatformSettings[i];
            if (i >= AccountTableRows.Count) AccountTableRows.Add(new(row));
            else if (!ReferenceEquals(AccountTableRows[i].Source, row)) AccountTableRows[i] = new(row);
        }
        Bindings.Update();
    }
    private async Task RunAsync(string key, Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await work(); NoticeOutlet.Clear(windowRoot, key); }
        catch (Exception error)
        {
            if (!IsLoaded || !DesktopVisual.IsVisible(this) || MusicErrors.ErrorCode(error) == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), key);
            else NoticeOutlet.Post(this, MusicErrors.ErrorText(error), key);
        }
    }
    private async void Login_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicPlatformSettingsRow row }) return;
        await RunAsync("accounts.login", async () =>
        {
            await Accounts.OpenPlatformLoginAsync(row);
            var view = new MusicAccountLoginDialogView(Accounts);
            try { await DesktopModalHost.ShowSurfaceAsync(this, view); }
            finally { await Accounts.CancelAccountAsync(); }
        });
    }
    private async void Logout_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: MusicPlatformSettingsRow row }) await RunAsync("accounts.logout", () => Accounts.LogoutAccountAsync(row.Account, true));
    }
    private async void RefreshDetails_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: MusicPlatformSettingsRow row }) await RunAsync("accounts.details", row.RefreshDetailsAsync);
    }
    private async void Feedback_Click(object sender, RoutedEventArgs e)
    {
        if (sender is CheckBox { Tag: MusicPlatformSettingsRow row } box) await RunAsync("accounts.feedback." + row.Platform, () => Accounts.SetPlatformFeedbackAsync(row, box.IsChecked == true));
    }
    private async void FavoritesSync_Click(object sender, RoutedEventArgs e) => await SetSync(sender, "favorites");
    private async void PlaylistsSync_Click(object sender, RoutedEventArgs e) => await SetSync(sender, "playlists");
    private async Task SetSync(object sender, string kind)
    {
        if (sender is CheckBox { Tag: MusicPlatformSettingsRow row } box) await RunAsync("accounts.sync." + row.Platform, () => Accounts.SetPlatformSyncAsync(row, kind, box.IsChecked == true));
    }
    private async void ConfirmSync_Click(object sender, RoutedEventArgs e) => await RunAsync("accounts.sync", Accounts.ConfirmPlatformSyncAsync);
    private async void ResetSyncAccount_Click(object sender, RoutedEventArgs e) => await RunAsync("accounts.sync", () => Accounts.ResetPlatformSyncAccountAsync(Accounts.LibrarySync.RebindPlatform));
}
