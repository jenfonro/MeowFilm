using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

public partial class FilmSettingsView
{
    private bool siteCleanBusy;
    public bool SiteCleanIdle => !siteCleanBusy;
    private FilmPreferences? siteCleanPreferences;
    private async Task PresentSiteCleanAsync()
    {
        if (businessSettings is null || !Active) return;
        if (siteCleanPreferences is null)
        {
            siteCleanBusy = true; Changed(nameof(SiteCleanIdle));
            try
            {
                siteCleanPreferences = await businessSettings.ReadPreferencesAsync(CancellationToken.None);
                SiteCleanKeywords.Text = string.Join(",", siteCleanPreferences.SiteCleanKeywords);
            }
            finally { siteCleanBusy = false; Changed(nameof(SiteCleanIdle)); }
        }
    }
    private async void SiteCleanSave_Click(object sender, RoutedEventArgs e)
    {
        if (businessSettings is null || siteCleanPreferences is null || siteCleanBusy) return;
        siteCleanBusy = true; Changed(nameof(SiteCleanIdle));
        try
        {
            var next = siteCleanPreferences with { SiteCleanKeywords = FilmSettingsLogic.ParseKeywords(SiteCleanKeywords.Text) };
            siteCleanPreferences = await businessSettings.SavePreferencesAsync(next, "siteCleanKeywords");
            SiteCleanKeywords.Text = string.Join(",", siteCleanPreferences.SiteCleanKeywords);
            Notify("设置已保存");
        }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "film.settings", "site-clean.error", error: error);
            if (!FilmPlaybackError.IsCancelled(error))
                Notify(FilmPlaybackError.Message(error, "保存失败"));
        }
        finally { siteCleanBusy = false; Changed(nameof(SiteCleanIdle)); }
    }

        private FilmDoubanSettings? savedDouban;
        private bool metadataLoaded, metadataBusy, metadataFailed;
        private bool isServerStandardUser;
        private string? metadataProvider;
        public bool HasMetadataSettings => metadata is not null && !isServerStandardUser;
        internal void SetServerStandardUser(bool value)
        {
            if (isServerStandardUser == value) return;
            isServerStandardUser = value;
            Changed(nameof(HasMetadataSettings));
            if (value && section == "metadata")
            {
                section = "rules";
                var rulesTab = SettingsNavigation.Children.OfType<RadioButton>()
                    .FirstOrDefault(r => string.Equals(r.Tag as string, "rules", StringComparison.OrdinalIgnoreCase));
                if (rulesTab is not null) rulesTab.IsChecked = true;
                ApplySectionVisibility("rules");
            }
        }
        public bool MetadataLoaded => metadataLoaded;
        public bool MetadataBusy => metadataBusy;
        public bool MetadataIdle => !metadataBusy;
        public bool MetadataFailed => metadataFailed;
        public bool TmdbSaving => metadataBusy && metadataProvider == "tmdb";
        public bool DoubanSaving => metadataBusy && metadataProvider == "douban";
        public sealed record MetadataRoute(string Id, string Label, string Base, string Proxy = "");
        public IReadOnlyList<MetadataRoute> DoubanDataRoutes => FilmSettingsLogic.DoubanDataRoutes;
        public IReadOnlyList<MetadataRoute> DoubanImageRoutes => FilmSettingsLogic.DoubanImageRoutes;
        private void MetadataStateChanged()
        {
            foreach (string name in new[] { nameof(MetadataLoaded), nameof(MetadataBusy), nameof(MetadataIdle),
                nameof(MetadataFailed), nameof(TmdbSaving), nameof(DoubanSaving) }) Changed(name);
        }
        private void ReplaceMetadata(FilmMetadataSettings value)
        {
            EnsureSectionMaterialized("metadata");
            if (MetadataApiBase is null || MetadataImageBase is null || MetadataApiToken is null || MetadataLanguage is null || MetadataRegion is null || MetadataIncludeAdult is null) return;
            MetadataApiBase.Text = value.ApiBase == FilmMetadataSettingsStore.TmdbDefaults.ApiBase ? "" : value.ApiBase;
            MetadataImageBase.Text = value.ImageBase == FilmMetadataSettingsStore.TmdbDefaults.ImageBase ? "" : value.ImageBase;
            MetadataApiToken.Text = value.ApiToken;
            MetadataLanguage.Text = value.Language;
            MetadataRegion.Text = value.Region;
            MetadataIncludeAdult.IsChecked = value.IncludeAdult;
        }
        private void ReplaceDouban(FilmDoubanSettings value)
        {
            EnsureSectionMaterialized("metadata");
            if (DoubanDataProxy is null || DoubanImageProxy is null || DoubanDataAddress is null || DoubanImageAddress is null || DoubanCookie is null) return;
            savedDouban = value;
            DoubanDataProxy.SelectedValue = FilmSettingsLogic.ResolveDoubanDataRouteId(value);
            DoubanImageProxy.SelectedValue = FilmSettingsLogic.ResolveDoubanImageRouteId(value);
            DoubanDataAddress.Text = value.ApiProxy;
            DoubanImageAddress.Text = value.ImageProxy;
            DoubanCookie.Text = value.Cookie;
        }
        private void DoubanRoute_Changed(object sender, SelectionChangedEventArgs e)
        {
            if (DoubanDataAddressField is null || DoubanImageAddressField is null) return;
            DoubanDataAddressField.Visibility = Equals(DoubanDataProxy.SelectedValue, "custom") ? Visibility.Visible : Visibility.Collapsed;
            DoubanImageAddressField.Visibility = Equals(DoubanImageProxy.SelectedValue, "custom") ? Visibility.Visible : Visibility.Collapsed;
        }
        private Task LoadMetadataAsync() => RunMetadataAsync(null);
        private async Task RunMetadataAsync(string? provider)
        {
            if (!Active || metadata is null || MetadataBusy || provider is not null && !MetadataLoaded) return;
            EnsureSectionMaterialized("metadata");
            if (MetadataApiBase is null || MetadataImageBase is null || MetadataApiToken is null || MetadataLanguage is null || MetadataRegion is null || MetadataIncludeAdult is null || DoubanDataProxy is null || DoubanDataAddress is null || DoubanImageProxy is null || DoubanImageAddress is null || DoubanCookie is null) return;
            using var operation = new CancellationTokenSource();
            metadataBusy = true; metadataProvider = provider; metadataFailed = false;
            MetadataStateChanged();
            try
            {
                if (provider == "tmdb")
                {
                    var patch = FilmSettingsLogic.BuildTmdbPatch(
                        MetadataApiBase.Text, MetadataImageBase.Text, MetadataApiToken.Text,
                        MetadataLanguage.Text, MetadataRegion.Text, MetadataIncludeAdult.IsChecked == true);
                    var saved = await metadata.SaveSettingsAsync(patch, operation.Token);
                    if (Active) ReplaceMetadata(saved);
                    else metadataLoaded = false;
                }
                else if (provider == "douban")
                {
                    var patch = FilmSettingsLogic.BuildDoubanPatch(
                        savedDouban,
                        DoubanDataProxy.SelectedItem as MetadataRoute, DoubanDataAddress.Text,
                        DoubanImageProxy.SelectedItem as MetadataRoute, DoubanImageAddress.Text,
                        DoubanCookie.Text);
                    var saved = await metadata.SaveDoubanSettingsAsync(patch, operation.Token);
                    if (Active) ReplaceDouban(saved);
                    else metadataLoaded = false;
                }
                else
                {
                    var tmdbRead = metadata.GetSettingsAsync(operation.Token);
                    var doubanRead = metadata.GetDoubanSettingsAsync(operation.Token);
                    await Task.WhenAll(tmdbRead, doubanRead);
                    if (Active)
                    {
                        ReplaceMetadata(await tmdbRead); ReplaceDouban(await doubanRead);
                        metadataLoaded = true;
                    }
                }
                if (Active && provider is not null) Notify("设置已保存");
            }
            catch (OperationCanceledException) when (operation.IsCancellationRequested) { }
            catch (Exception error)
            {
                if (Active)
                {
                    metadataFailed = !metadataLoaded;
                    if (!FilmPlaybackError.IsCancelled(error))
                    {
                        string message = FilmPlaybackError.Code(error) == "NOT_CONFIGURED"
                            ? "尚未完成数据源配置"
                            : FilmPlaybackError.Message(error, "数据源设置操作失败");
                        Notify(message);
                    }
                }
            }
            finally
            {
                metadataBusy = false; metadataProvider = null; MetadataStateChanged();
            }
        }
        private async void MetadataSave_Click(object sender, RoutedEventArgs e)
        { if (sender is Button { Tag: string provider }) await RunMetadataAsync(provider); }
        private async void MetadataRetry_Click(object sender, RoutedEventArgs e) => await LoadMetadataAsync();
}
