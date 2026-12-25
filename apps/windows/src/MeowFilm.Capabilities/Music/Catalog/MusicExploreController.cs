using System.Collections.ObjectModel;
using System.Text.Json;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Official channel directory, category selection and retained paginated channel receipts.</summary>
public sealed class MusicExploreController : MusicContentController
{
    private sealed record ChannelKey(string Platform, string Account, string Id, string PageCode, string Tag);
    private sealed class ChannelPage
    {
        internal ObservableCollection<MusicCatalogSection> Sections { get; } = [];
        internal ObservableCollection<MusicCatalogTag> Tags { get; } = [];
        internal JsonElement? Continuation;
        internal bool More, Loaded;
        internal MusicCatalogSection[] Receipts = [];
        internal MusicCatalogTag[] TagReceipts = [];
        internal IReadOnlyList<MusicCatalogTagGroup> TagGroups = [];
    }
    private readonly MusicPreferencesService preferences;
    private readonly MusicNativeCatalogOwner catalog;
    private readonly MusicAccountOwner accounts;
    private readonly IMusicContentActions actions;
    private readonly IMusicVipActions vipActions;
    private Task? vipRead;
    public MusicVipPageSnapshot? Vip { get; private set; }
    public bool IsVipChannel => ChannelTabs.Any(card => card.ActionId == CurrentChannelKey && card.ChannelKind == "vip");
    public bool CanSignVip => IsActive && IsVipChannel && Vip is { SignedToday: false, Sign: not null } && vipRead is not { IsCompleted: false };
    public bool HasChannelTabs => ChannelTabs.Count > 0;
    public bool HasCatalogTags => CatalogTagGroups.Count > 0;
    public MusicVipAccountSummary? VipAccount => Vip?.Account;
    public MusicVipSignCardData? VipSign => Vip?.Sign;
    public MusicVipBannerData? VipBanner => Vip?.Banner;
    public bool ShowVipAccount => IsVipChannel && VipAccount is not null;
    public bool ShowVipSign => IsVipChannel && VipSign is not null;
    public bool ShowVipBanner => IsVipChannel && VipBanner is not null && VipBanner.ImageUrl.Length > 0;
    public bool HasVipCards => ShowVipAccount || ShowVipSign || ShowVipBanner;
    public string VipSignButtonText => Vip?.SignedToday == true ? "已打卡" : VipSign?.ButtonText is { Length: > 0 } text ? text : "打卡";
    public bool ShowVipSignButton => ShowVipSign && (CanSignVip || Vip?.SignedToday == true);
    public bool CanOpenVipBanner => IsActive && ShowVipBanner && VipBanner!.ResourceType is "SONG" or "PLAYLIST" && VipBanner.ResourceId.Length > 0;
    private readonly Dictionary<ChannelKey, ChannelPage> pages = [];
    private readonly Dictionary<(ChannelKey Key, string Cursor), Task> flights = [];
    private ChannelKey? active;
    private (string Id, string PageCode, string Tag) selection;
    private (string Platform, string Id, string PageCode)? lastChannel;
    public IReadOnlyList<MusicCatalogTagGroup> CatalogTagGroups => active is { } key ? pages[key].TagGroups : empty.TagGroups;
    private readonly ChannelPage empty = new();
    public ObservableCollection<MusicCatalogCard> ChannelTabs { get; } = [];
    public ObservableCollection<MusicCatalogSection> ChannelSections => active is { } key ? pages[key].Sections : empty.Sections;
    internal bool OwnsChannelSections(ObservableCollection<MusicCatalogSection> sections) => ReferenceEquals(sections, empty.Sections) || pages.Values.Any(page => ReferenceEquals(page.Sections, sections));
    public ObservableCollection<MusicCatalogTag> CatalogTags => active is { } key ? pages[key].Tags : empty.Tags;
    public string CurrentChannelKey => active?.Id ?? "";
    public string Platform => active?.Platform ?? "";
    internal MusicCatalogPlaybackState CatalogPlayback => actions.CatalogPlayback;
    public bool IsLoading => active is { } key && flights.Keys.Any(flight => flight.Key == key);
    public bool CanLoadMore => IsActive && !IsLoading && active is { } key && pages[key].More;

    internal MusicExploreController(MusicPreferencesService preferences, MusicNativeCatalogOwner catalog,
        MusicAccountOwner accounts, IMusicContentActions actions, IMusicVipActions vipActions, OwnerDispatcher dispatcher) : base(dispatcher)
    {
        (this.preferences, this.catalog, this.accounts, this.actions, this.vipActions) = (preferences, catalog, accounts, actions, vipActions);
        preferences.CatalogSourceChanged += SourceChanged; accounts.SessionChanged += SessionChanged;
    }
    public async Task ActivateAsync(string id = "", string pageCode = "", string tag = "")
    {
        Activate();
        selection = (id, pageCode, tag);
        var source = await preferences.GetCatalogSourceAsync();
        if (id.Length == 0 && lastChannel is { } remembered && remembered.Platform == source.Platform)
        { (id, pageCode) = (remembered.Id, remembered.PageCode); selection = (id, pageCode, tag); }
        var session = source.Platform is "wy" or "tx" or "kg" ? await accounts.AcquireAsync(source.Platform) : null;
        if (!IsActive || selection != (id, pageCode, tag) ||
            (await preferences.GetCatalogSourceAsync()).Platform != source.Platform || session is not null && !accounts.IsCurrent(session)) return;
        var account = session is null ? "" : session.Scope + "/" + session.UserId;
        if (id.Length == 0)
        {
            var directory = new ChannelKey(source.Platform, account, "", "", "");
            active = directory;
            if (!pages.TryGetValue(directory, out var index)) pages[directory] = index = new();
            if (!index.Loaded) await LoadAsync(directory, false, false);
            if (!IsActive || selection != (id, pageCode, tag)) return;
            Reconcile(ChannelTabs, index.Receipts.SelectMany(section => section.Items).ToArray(), card => card.Key);
            if (ChannelTabs.FirstOrDefault(card => card.CanOpen && card.ActionId.Length > 0) is { } first)
            { id = first.ActionId; pageCode = first.PageCode; selection = (id, pageCode, tag); lastChannel = (source.Platform, id, pageCode); }
        }
        var key = new ChannelKey(source.Platform, account, id, pageCode, tag);
        if (id.Length > 0) lastChannel = (source.Platform, id, pageCode);
        var previousActive = active;
        active = key;
        if (!pages.TryGetValue(key, out var page))
        {
            pages[key] = page = new();
            if (previousActive is { } prev && prev.Platform == key.Platform && prev.Account == key.Account &&
                prev.Id == key.Id && prev.PageCode == key.PageCode &&
                pages.TryGetValue(prev, out var prevPage) && prevPage.TagGroups.Count > 0)
                page.TagGroups = prevPage.TagGroups.Select(group => new MusicCatalogTagGroup(group.Id,
                    group.Items.Select(tag => new MusicCatalogTag(tag.Id, tag.Name, tag.Group, tag.Id == key.Tag)).ToArray())).ToArray();
        }
        NotifyAll();
        if (!page.Loaded) await LoadAsync(key, false, false);
        else Publish(page);
        if (!IsActive || active != key) return;
        if (id.Length > 0)
        {
            var directory = key with { Id = "", PageCode = "", Tag = "" };
            if (!pages.TryGetValue(directory, out var index)) pages[directory] = index = new();
            if (!index.Loaded) await LoadAsync(directory, false, false);
            if (active == key && IsActive) Reconcile(ChannelTabs, index.Receipts.SelectMany(section => section.Items).ToArray(), card => card.Key);
        }
        if (IsVipChannel) await RefreshVipAsync();
    }
    public Task SelectChannelAsync(MusicCatalogCard card) => card.CanOpen ? ActivateAsync(card.ActionId, card.PageCode) : Task.CompletedTask;
    public Task SelectTagAsync(MusicCatalogTag tag) => active is { } key ? ActivateAsync(key.Id, key.PageCode, tag.Id) : Task.CompletedTask;
    public Task RefreshAsync() => active is { } key ? LoadAsync(key, true, false) : Task.CompletedTask;
    public Task LoadMoreAsync() => CanLoadMore && active is { } key ? LoadAsync(key, false, true) : Task.CompletedTask;
    private Task LoadAsync(ChannelKey key, bool refresh, bool append)
    {
        var page = pages[key];
        var cursor = append ? page.Continuation : null;
        var identity = (key, cursor?.GetRawText() ?? "");
        if (flights.TryGetValue(identity, out var pending)) return pending;
        Task flight = null!;
        flight = TrackAsync(async () =>
        {
            await Task.Yield();
            Changed(nameof(IsLoading)); Changed(nameof(CanLoadMore));
            try
            {
                var operation = key.Id.Length == 0 ? "channels" : "channel";
                var reply = await MusicCatalogDispatcher.InvokeOperationAsync(catalog, operation, key.Platform, null,
                    key.Id, key.Tag, key.PageCode, 1, cursor, refresh, CancellationToken.None);
                var sections = MusicCatalogDto.Read(reply, key.Platform, operation, "频道").Select(section => section.DisplayableCards(key.Account.Length > 0)).ToArray();
                page.Receipts = append ? MusicCatalogDispatcher.MergeSections(page.Receipts, sections) : sections;
                page.TagReceipts = MusicCatalogDto.Tags(reply).Select(tag => new MusicCatalogTag(tag.Id, tag.Name, tag.Group, tag.Id == key.Tag || tag.Selected)).ToArray();
                page.More = MusicCatalogDto.Boolean(reply, "more", false);
                page.Continuation = MusicCatalogDto.Field(reply, "continuation") is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) } next ? next.Clone() : null;
                page.Loaded = true;
                if (active == key && IsActive)
                {
                    if (operation == "channels") Reconcile(ChannelTabs, sections.SelectMany(section => section.Items).ToArray(), card => card.Key);
                    Publish(page);
                }
            }
            catch (Exception error)
            {
                ReportUiError(error, "音乐频道加载失败："); throw;
            }
            finally { if (flights.TryGetValue(identity, out var current) && ReferenceEquals(current, flight)) flights.Remove(identity); Changed(nameof(IsLoading)); Changed(nameof(CanLoadMore)); }
        }, () => IsActive && active == key);
        flights[identity] = flight;
        return flight;
    }
    private void Publish(ChannelPage page)
    { ReconcileSections(page.Sections, page.Receipts); Reconcile(page.Tags, page.TagReceipts, tag => (tag.Group, tag.Id)); page.TagGroups = page.TagReceipts.GroupBy(tag => tag.Group).Select(group => new MusicCatalogTagGroup(group.Key, group.ToArray())).ToArray(); NotifyAll(); }
    private void SourceChanged(MusicCatalogSourceRecord source) => _ = Dispatcher.EnqueueAsync(async () =>
    { active = null; lastChannel = null; Vip = null; Reconcile(ChannelTabs, [], card => card.Key); NotifyAll(); if (IsActive) await ActivateAsync(); });
    private void SessionChanged(string platform) => _ = Dispatcher.EnqueueAsync(async () =>
    {
        foreach (var identity in flights.Keys.Where(identity => identity.Key.Platform == platform).ToArray()) flights.Remove(identity);
        foreach (var cached in pages.Keys.Where(cached => cached.Platform == platform).ToArray()) pages.Remove(cached);
        if (active is not { } key || key.Platform != platform) { NotifyAll(); return; }
        active = null; Vip = null; Reconcile(ChannelTabs, [], card => card.Key); NotifyAll(); if (IsActive) await ActivateAsync(key.Id, key.PageCode, key.Tag);
    });
    public Task RefreshVipAsync()
    {
        if (!IsActive || !IsVipChannel) return Task.CompletedTask;
        if (vipRead is { IsCompleted: false }) return vipRead;
        var key = active;
        return vipRead = TrackAsync(async () =>
        {
            await Task.Yield(); NotifyAll();
            try { var value = await vipActions.ReadAsync(); if (IsActive && active == key) { Vip = value; NotifyAll(); } }
            finally { vipRead = null; NotifyAll(); }
        });
    }
    public Task SignVipAsync() => !CanSignVip || Vip is not { } snapshot ? Task.CompletedTask : TrackAsync(async () =>
    {
        var key = active;
        var value = await vipActions.SignAsync(snapshot);
        if (IsActive && active == key) { Vip = value; NotifyAll(); }
    });
    public Task OpenVipBannerAsync() => Vip?.Banner is not { } banner ? Task.CompletedTask : TrackAsync(async () =>
    {
        if (banner.ResourceType == "SONG") await actions.PlayAsync([await catalog.SongAsync("wy", banner.ResourceId)], 0);
        else if (banner.ResourceType == "PLAYLIST") await actions.OpenAsync(MusicCatalogDispatcher.Target("playlist", "wy", "歌单", new(Id: banner.ResourceId)) with { Artwork = banner.ImageUrl });
    });
    public void SelectSectionTab(MusicCatalogTab tab)
    { foreach (var section in ChannelSections.Where(section => section.Tabs?.Contains(tab) == true)) section.SelectTab(tab); }
    public Task OpenCardAsync(MusicCatalogCard card) => card.Kind == "channel" ? SelectChannelAsync(card)
        : TrackAsync(() => CatalogPlayback.OpenCardAsync(card, () => MusicCatalogActions.PlaySongFromSectionsAsync(catalog, actions, ChannelSections, card, true)));
    public Task PlayCardAsync(MusicCatalogCard card) => TrackAsync(() => CatalogPlayback.PlayCardAsync(card, () => MusicCatalogActions.PlaySongFromSectionsAsync(catalog, actions, ChannelSections, card, false)));
    public override async ValueTask DisposeAsync()
    { preferences.CatalogSourceChanged -= SourceChanged; accounts.SessionChanged -= SessionChanged; await base.DisposeAsync(); }
}
