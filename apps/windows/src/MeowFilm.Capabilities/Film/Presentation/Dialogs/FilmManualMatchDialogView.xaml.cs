using System.Globalization;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed partial class FilmManualMatchDialogView : UserControl
{
    private readonly JsonElement storedValue;
    private readonly string existingId;
    private readonly FilmPlaybackSettings service;
    private FilmLibraryMetadata metadata = new(new Dictionary<string, string>(), [], new Dictionary<string, FilmTargetMeta>());
    private FilmSiteSearchCandidate? siteSelection;
    public IReadOnlyList<FilmOrderOption> ProviderOptions { get; } =
        [new("baidu", "百度网盘"), new("quark", "夸克网盘"), new("uc", "UC网盘"), new("tianyi", "天翼云盘"), new("yidong", "移动云盘")];

    internal FilmManualMatchDialogView(JsonElement? stored, string defaultTargetId, FilmPlaybackSettings service)
    {
        storedValue = stored ?? default;
        existingId = FilmJson.Text(storedValue, "id");
        this.service = service;
        InitializeComponent();
        ProviderBox.ItemsSource = ProviderOptions;
        DetailTypeBox.SelectedIndex = FilmJson.Member(storedValue, "detailId").ValueKind == JsonValueKind.Number ? 1 : 0;
        var share = FilmJson.Member(storedValue, "share");
        UrlBox.Text = FilmJson.Text(share, "url");
        PasswordBox.Text = FilmJson.Text(share, "password");
        var storedProvider = FilmJson.Text(storedValue, "provider");
        ProviderBox.SelectedValue = storedProvider.Length > 0 ? storedProvider : "quark";
        DetailBox.Text = FilmJson.Text(storedValue, "detailId");
        SeasonBox.Text = FilmJson.Text(storedValue, "seasonHint");
        NameBox.Text = FilmJson.Text(storedValue, "name");
        EnabledCheck.IsChecked = stored is null || FilmJson.Bool(storedValue, "enabled");
        AutoDisableCheck.IsChecked = FilmJson.Bool(storedValue, "autoDisable");
        KindBox.SelectedIndex = FilmJson.Text(storedValue, "kind") == "share" ? 1 : 0;
        TargetBox.Text = FilmJson.Text(storedValue, "targetId").Length > 0 ? FilmJson.Text(storedValue, "targetId") : defaultTargetId;
        TitleBox.Text = FilmJson.Text(storedValue, "title");
        SiteQuery.Text = TitleBox.Text;
    }

    internal async Task PrepareAsync()
    {
        var library = await service.ReadLibraryAsync(CancellationToken.None);
        metadata = FilmSettingsLogic.ParseLibraryMetadata(library);
        SourceBox.ItemsSource = metadata.AvailableSources.Where(source => source.Enabled).ToArray();
        string sourceKey = FilmJson.Text(storedValue, "sourceKey");
        SourceBox.SelectedValue = metadata.AvailableSources.FirstOrDefault(source => source.SourceKey == sourceKey)?.SourceKey ??
            metadata.AvailableSources.FirstOrDefault(source => source.Enabled)?.SourceKey;
        var local = FilmJson.Array(library, "historyTargets").Select(item => new FilmTmdbCandidate(
            FilmJson.Text(item, "targetId"), FilmJson.Text(item, "title"), "", "", null, 0)).ToArray();
        LocalTargets.ItemsSource = local;
        var targetId = TargetBox.Text;
        if (metadata.Targets.TryGetValue(targetId, out var target))
        {
            TitleBox.Text = target.Title;
            TargetResults.SelectedItem = ToCandidate(target);
            SelectedTargetText.Text = target.Title;
        }
        else if (local.FirstOrDefault(item => item.TargetId == targetId) is { } localMatch)
        {
            LocalTargets.SelectedItem = localMatch;
            ApplyTarget(localMatch);
        }
        Kind_Changed(this, null!);
    }

    private static FilmTmdbCandidate ToCandidate(FilmTargetMeta target) =>
        new(target.TargetId, target.Title, target.Poster, target.Kind ?? "", target.Year, target.TmdbId ?? 0);

    private async void TargetSearch_Click(object sender, RoutedEventArgs e)
    {
        try
        {
        var response = await service.SearchTmdbTargetsAsync(TargetQuery.Text, CancellationToken.None);
        var value = FilmJson.Member(response, "value");
        var results = FilmJson.Array(value, "results");
        var candidates = new List<FilmTmdbCandidate>();
        foreach (var row in results)
        {
            var card = FilmJson.Member(row, "card");
            string id = FilmJson.Text(card, "targetId");
            if (id.Length == 0) continue;
            candidates.Add(new(id, FilmJson.Text(card, "title"), FilmJson.Text(card, "poster"),
                FilmJson.Text(card, "kind"), FilmJson.Integer(card, "year"), FilmJson.Integer(FilmJson.Member(card, "tmdb"), "id") ?? 0));
        }
        TargetResults.ItemsSource = candidates;

        }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, error.Message, level: "error"); }
    }

    private void UseQuery_Click(object sender, RoutedEventArgs e)
    {
        string title = TargetQuery.Text.Trim();
        if (title.Length == 0) return;
        string target = "work:" + title.Trim();
        ApplyTarget(new FilmTmdbCandidate(target, title, "", "", null, 0));
    }
    private void Target_Changed(object sender, SelectionChangedEventArgs e)
    { if (TargetResults.SelectedItem is FilmTmdbCandidate candidate) ApplyTarget(candidate); }
    private void LocalTarget_Changed(object sender, SelectionChangedEventArgs e)
    { if (LocalTargets.SelectedItem is FilmTmdbCandidate candidate) ApplyTarget(candidate); }
    private void ApplyTarget(FilmTmdbCandidate target)
    {
        TargetBox.Text = target.TargetId;
        TitleBox.Text = target.Title;
        SiteQuery.Text = target.Title;
        SelectedTargetText.Text = target.Title;
        if (NameBox.Text.Length == 0) NameBox.Text = target.Title;
    }
    private async void SiteSearch_Click(object sender, RoutedEventArgs e)
    {
        try
        {
        if (SourceBox.SelectedItem is not FilmAvailableSourceItem source) return;
        var response = await service.SearchSiteDetailsAsync(source.SourceKey, SiteQuery.Text, 1, CancellationToken.None);
        var items = FilmJson.Array(response, "items").Select(item => new FilmSiteSearchCandidate(
            FilmJson.Member(item, "detailId").Clone(), FilmJson.Text(item, "title"), FilmJson.Text(item, "remark"), FilmJson.Text(item, "poster"))).ToArray();
        SiteResults.ItemsSource = items;
        siteSelection = null;

        }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, error.Message, level: "error"); }
    }

    private void SiteResult_Changed(object sender, SelectionChangedEventArgs e)
    {
        siteSelection = SiteResults.SelectedItem as FilmSiteSearchCandidate;
        if (siteSelection is null) return;
        DetailBox.Text = siteSelection.DetailId;
        DetailTypeBox.SelectedIndex = siteSelection.DetailIdValue.ValueKind == JsonValueKind.Number ? 1 : 0;
        if (NameBox.Text.Length == 0) NameBox.Text = siteSelection.Title;
    }
    private void Kind_Changed(object sender, SelectionChangedEventArgs e)
    {
        bool share = (KindBox.SelectedItem as ComboBoxItem)?.Tag as string == "share";
        SitePanel.Visibility = share ? Visibility.Collapsed : Visibility.Visible;
        SharePanel.Visibility = share ? Visibility.Visible : Visibility.Collapsed;
    }
    private void ShareLink_Changed(object sender, TextChangedEventArgs e)
    {
        if (FilmShareLinkParser.TryParse(UrlBox.Text, "", out var share) && share is not null)
        {
            ProviderBox.SelectedValue = share.Provider;
            PasswordBox.Text = share.Password.Length > 0 ? share.Password : PasswordBox.Text;
            if (UrlBox.Text != share.Url) UrlBox.Text = share.Url;
        }
    }

    internal bool TryBuildPayload(out JsonElement payload, out string? errorMessage)
    {
        string kind = (KindBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "site";
        string sourceKey = (SourceBox.SelectedItem as FilmAvailableSourceItem)?.SourceKey ?? "";
        string? provider = ProviderBox.SelectedValue as string;
        if (kind == "share" && !FilmShareLinkParser.TryParse(UrlBox.Text, PasswordBox.Text, out var parsed))
        { payload = default; errorMessage = "分享链接无效"; return false; }
        else if (kind == "share" && FilmShareLinkParser.TryParse(UrlBox.Text, PasswordBox.Text, out var share))
        { provider = share!.Provider; UrlBox.Text = share.Url; PasswordBox.Text = share.Password; }
        return FilmManualMatchPayload.TryBuild(new(existingId, TargetBox.Text, TitleBox.Text, NameBox.Text, kind,
            sourceKey, DetailBox.Text, DetailTypeBox.SelectedIndex == 1, provider, UrlBox.Text, PasswordBox.Text,
            SeasonBox.Text, EnabledCheck.IsChecked == true, AutoDisableCheck.IsChecked == true), storedValue, out payload, out errorMessage);
    }

    internal void ClearSensitiveInputs() { UrlBox.Text = ""; PasswordBox.Text = ""; }
}
