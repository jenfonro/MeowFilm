using System.Collections.ObjectModel;
using System.Collections.Specialized;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicAccountsView : UserControl
{
    public MusicAccountsController Accounts { get; private set; } = null!;
    public ObservableCollection<MusicAccountTableRow> AccountTableRows { get; } = [];
    private readonly MusicAccountTableRow[] publicCatalogs = [new("kw", "酷我音乐"), new("mg", "咪咕音乐")];
    private readonly HashSet<Grid> mountedRows = [];
    private bool isCompact;
    private void Notice(string message) => NoticeOutlet.Post(this, message);
    public MusicAccountsView()
    {
        InitializeComponent();
        Unloaded += async (_, _) => { if (!IsLoaded && Accounts is not null) await Accounts.DeactivateAsync(); };
    }
    public void Bind(MusicAccountsController accounts)
    {
        if (Accounts is not null)
        {
            Accounts.Notice -= Notice;
            Accounts.PlatformSettings.CollectionChanged -= PlatformSettingsChanged;
        }
        Accounts = accounts;
        Accounts.Notice += Notice;
        Accounts.PlatformSettings.CollectionChanged += PlatformSettingsChanged;
        UpdateTableRows();
        Bindings.Update();
        UpdateColumns(AccountTableHeader);
    }
    private void PlatformSettingsChanged(object? sender, NotifyCollectionChangedEventArgs e) => UpdateTableRows();
    private void UpdateTableRows()
    {
        var rows = Accounts.PlatformSettings.Select(source =>
            AccountTableRows.FirstOrDefault(item => ReferenceEquals(item.Source, source)) ?? new MusicAccountTableRow(source));
        MusicSettingsPageController.Reconcile(AccountTableRows, rows.Concat(publicCatalogs).ToArray(), row => row.Platform);
    }
    private void AccountTableScroll_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        AccountTable.Width = Math.Max(640, e.NewSize.Width);
        bool compact = e.NewSize.Width < 850;
        if (isCompact == compact) return;
        isCompact = compact; UpdateColumns(AccountTableHeader);
        foreach (var cells in mountedRows) UpdateColumns(cells);
    }
    private void AccountCells_Loaded(object sender, RoutedEventArgs e)
    {
        var cells = (Grid)sender; mountedRows.Add(cells); cells.Unloaded -= AccountCells_Unloaded; cells.Unloaded += AccountCells_Unloaded;
        UpdateColumns(cells);
        if (cells.Parent is Border row) row.BorderThickness = new(0, ReferenceEquals(cells.DataContext, AccountTableRows.FirstOrDefault()) ? 0 : 1, 0, 0);
    }
    private void AccountCells_Unloaded(object sender, RoutedEventArgs e) { if (sender is Grid cells && !cells.IsLoaded) mountedRows.Remove(cells); }
    private void UpdateColumns(Grid cells)
    {
        for (int index = 0; index < cells.ColumnDefinitions.Count; index++) cells.ColumnDefinitions[index].Width = index switch
        {
            0 => new(isCompact ? 132 : 196), 2 => new(1, GridUnitType.Star), 10 => new(isCompact ? 144 : 146),
            4 or 6 or 8 => new(isCompact ? 72 : 112), _ => new(isCompact ? 6 : 8)
        };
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
        if (sender is not Button { Tag: MusicPlatformSettingsRow row }) return;
        var account = row.Account;
        await RunAsync("accounts.logout", async () =>
        {
            var result = await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
            {
                Title = "退出账号", Message = "退出此账号？", PrimaryButtonText = "确定", CloseButtonText = "取消",
                DefaultButton = DesktopDialogDefaultButton.Close
            });
            if (result == DesktopDialogResult.Primary && row.Account.Generation == account.Generation)
                await Accounts.LogoutAccountAsync(account, true);
        });
    }
    private async void RefreshDetails_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: MusicPlatformSettingsRow row }) await RunAsync("accounts.details", row.RefreshDetailsAsync);
    }
    private async void Feedback_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { Tag: MusicPlatformSettingsRow row } box) return;
        await RunAsync("accounts.feedback." + row.Platform, () => Accounts.SetPlatformFeedbackAsync(row, box.IsChecked == true));
        box.IsChecked = row.FeedbackEnabled;
    }
    private async void FavoritesSync_Click(object sender, RoutedEventArgs e) => await SetSync(sender, "favorites");
    private async void PlaylistsSync_Click(object sender, RoutedEventArgs e) => await SetSync(sender, "playlists");
    private async Task SetSync(object sender, string kind)
    {
        if (sender is not CheckBox { Tag: MusicPlatformSettingsRow row } box) return;
        await RunAsync("accounts.sync." + row.Platform, () => Accounts.SetPlatformSyncAsync(row, kind, box.IsChecked == true));
        box.IsChecked = kind == "favorites" ? row.FavoritesSyncEnabled : row.PlaylistsSyncEnabled;
    }
    private async void ConfirmSync_Click(object sender, RoutedEventArgs e) => await RunAsync("accounts.sync", Accounts.ConfirmPlatformSyncAsync);
    private async void ResetSyncAccount_Click(object sender, RoutedEventArgs e) => await RunAsync("accounts.sync", () => Accounts.ResetPlatformSyncAccountAsync(Accounts.LibrarySync.RebindPlatform));
}
