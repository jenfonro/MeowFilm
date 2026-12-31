using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public sealed class AccountTableMeasurePanel : Panel
{
    public double ViewportWidth { get; set; }
    protected override Size MeasureOverride(Size availableSize)
    {
        var width = double.IsInfinity(availableSize.Width) ? Math.Max(720, ViewportWidth) : Math.Max(720, availableSize.Width);
        var desired = new Size(width, availableSize.Height);
        foreach (var child in Children) child.Measure(desired);
        return new Size(width, Children.Count == 0 ? 0 : Children.Max(c => c.DesiredSize.Height));
    }
    protected override Size ArrangeOverride(Size finalSize)
    {
        foreach (var child in Children) child.Arrange(new Rect(0, 0, finalSize.Width, finalSize.Height));
        return finalSize;
    }
}

public sealed partial class MusicAccountsView : UserControl
{
    public MusicAccountsController Accounts { get; private set; } = null!;
    public ObservableCollection<MusicAccountTableRow> AccountTableRows { get; } = [];
    private readonly MusicAccountTableRow[] publicCatalogs = [new("kw", "酷我音乐"), new("mg", "咪咕音乐")];
    private readonly HashSet<Grid> mountedRows = [];
    private bool isCompact;
    private double viewportWidth;
    public MusicAccountsView()
    {
        InitializeComponent();
        Loaded += (_, _) => AttachStatusSubscriptions();
        Unloaded += (_, _) => { if (IsLoaded) return; DetachStatusSubscriptions(); };
    }
    public void Bind(MusicAccountsController accounts)
    {
        if (Accounts is not null)
        {
            Accounts.PlatformSettings.CollectionChanged -= PlatformSettingsChanged;
            DetachStatusSubscriptions();
        }
        Accounts = accounts;
        Accounts.PlatformSettings.CollectionChanged += PlatformSettingsChanged;
        UpdateTableRows();
        AttachStatusSubscriptions();
        Bindings.Update();
        UpdateColumns(AccountTableHeader);
    }
    private void PlatformSettingsChanged(object? sender, NotifyCollectionChangedEventArgs e) { UpdateTableRows(); AttachStatusSubscriptions(); }
    private void AttachStatusSubscriptions() { if (!IsLoaded || Accounts is null) return; Accounts.LibrarySync.PropertyChanged -= LibrarySyncChanged; Accounts.LibrarySync.PropertyChanged += LibrarySyncChanged; foreach (var row in Accounts.PlatformSettings) { row.PropertyChanged -= AccountRowChanged; row.PropertyChanged += AccountRowChanged; } }
    private void DetachStatusSubscriptions() { if (Accounts is null) return; Accounts.LibrarySync.PropertyChanged -= LibrarySyncChanged; foreach (var row in Accounts.PlatformSettings) row.PropertyChanged -= AccountRowChanged; }
    private void LibrarySyncChanged(object? sender, PropertyChangedEventArgs e) { if (e.PropertyName != nameof(MusicLibrarySyncViewModel.Status)) return; string status = Accounts.LibrarySync.Status; var root = XamlRoot?.Content as UIElement; if (status.Length == 0) NoticeOutlet.Clear(root, "accounts.sync.status"); else NoticeOutlet.Post(this, status, "accounts.sync.status"); }
    private void AccountRowChanged(object? sender, PropertyChangedEventArgs e) { if (sender is not MusicPlatformSettingsRow row || e.PropertyName != nameof(MusicPlatformSettingsRow.DetailsStatus)) return; string key = "accounts.details." + row.Platform; var root = XamlRoot?.Content as UIElement; if (row.DetailsStatus.Length == 0) NoticeOutlet.Clear(root, key); else NoticeOutlet.Post(this, row.DetailsStatus, key); }
    private void UpdateTableRows()
    {
        var rows = Accounts.PlatformSettings.Select(source =>
            AccountTableRows.FirstOrDefault(item => ReferenceEquals(item.Source, source)) ?? new MusicAccountTableRow(source));
        MusicSettingsPageController.Reconcile(AccountTableRows, rows.Concat(publicCatalogs).ToArray(), row => row.Platform);
    }
    private void AccountTableScroll_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (Math.Abs(viewportWidth - e.NewSize.Width) >= 0.5) { viewportWidth = e.NewSize.Width; AccountTable.ViewportWidth = viewportWidth; AccountTable.InvalidateMeasure(); }
        bool compact = e.NewSize.Width < 760;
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
            0 => new(isCompact ? 132 : 168), 2 => new(1, GridUnitType.Star), 12 => new(isCompact ? 168 : 184),
            4 or 6 or 8 or 10 => new(isCompact ? 64 : 84), _ => new(isCompact ? 6 : 8)
        };
    }
    private async Task RunAsync(string key, Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await work(); NoticeOutlet.Clear(windowRoot, key); }
        catch (OperationCanceledException) { }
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
    private async void DownloadPlaylists_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicPlatformSettingsRow row }) return;
        await RunAsync("accounts.playlists", async () =>
        {
            var result = await Accounts.DownloadPlatformPlaylistsAsync(row.Platform);
            if (!result.Ok) throw new MusicOperationException(result.Code);
            NoticeOutlet.Post(this, $"已下载{row.Name}歌单", "accounts.playlists.downloaded");
        });
    }
    private async void Feedback_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { Tag: MusicPlatformSettingsRow row } box) return;
        await RunAsync("accounts.feedback." + row.Platform, () => Accounts.SetPlatformFeedbackAsync(row, box.IsChecked == true));
        box.IsChecked = row.FeedbackEnabled;
    }
    private async void Share_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { Tag: MusicPlatformSettingsRow row } box) return;
        await RunAsync("accounts.share." + row.Platform, () => Accounts.SetPlatformShareAsync(row, box.IsChecked == true));
        box.IsChecked = row.ShareEnabled;
    }
    private async void FavoritesSync_Click(object sender, RoutedEventArgs e) => await SetSync(sender, "favorites");
    private async void PlaylistsSync_Click(object sender, RoutedEventArgs e) => await SetSync(sender, "playlists");
    private async Task SetSync(object sender, string kind)
    {
        if (sender is not CheckBox { Tag: MusicPlatformSettingsRow row } box) return;
        bool enabled = box.IsChecked == true;
        box.IsChecked = kind == "favorites" ? row.FavoritesSyncEnabled : row.PlaylistsSyncEnabled;
        await RunAsync("accounts.sync." + row.Platform, () => Accounts.SetPlatformSyncAsync(row, kind, enabled));
    }
    private async void ConfirmSync_Click(object sender, RoutedEventArgs e) => await RunAsync("accounts.sync", Accounts.ConfirmPlatformSyncAsync);
    private async void ResetSyncAccount_Click(object sender, RoutedEventArgs e) => await RunAsync("accounts.sync", () => Accounts.ResetPlatformSyncAccountAsync(Accounts.LibrarySync.RebindPlatform));
}
