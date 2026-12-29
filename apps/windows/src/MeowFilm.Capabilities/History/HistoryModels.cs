using System.ComponentModel;

namespace MeowFilm.Capabilities;

public sealed class HistoryTab : INotifyPropertyChanged
{
    public HistoryTab(string id, string label, bool selected)
    {
        Id = id;
        Label = label;
        Selected = selected;
    }

    public string Id { get; }
    public string Label { get; }
    public string AccessibleName => Label;
    public bool Selected { get; private set; }
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void Select(bool value)
    {
        if (Selected == value) return;
        Selected = value;
        PropertyChanged?.Invoke(this, new(nameof(Selected)));
    }
}

internal sealed record HistoryNovelCardItem(
    NovelEntry Entry,
    long SourceRevision,
    string BadgeText,
    string SubtitleText) : ICatalogCardDisplay
{
    public string Id => Entry.BookId;
    public string Title => Entry.Book.Name;
    public string Poster => NovelSourceService.BuildCoverAddress(Entry.Book.InstallationId, SourceRevision, Entry.Book.CoverUrl, Entry.Book.BookUrl);
    public IEnumerable<MeowFilm.Desktop.Artwork.ArtworkItemResource> ArtworkResources =>
        MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(Poster, Id);
    public string Score => "";
    public bool HasScore => false;
    public string TextBadge => BadgeText;
    public bool HasTextBadge => BadgeText.Length > 0;
    public string Subtitle => SubtitleText;
    public bool HasSubtitle => SubtitleText.Length > 0;
    public bool ShowPlayMark => false;

    public bool HasSameDisplay(ICatalogCardDisplay other) =>
        other is HistoryNovelCardItem card &&
        Entry.BookId == card.Entry.BookId &&
        SourceRevision == card.SourceRevision &&
        BadgeText == card.BadgeText &&
        SubtitleText == card.SubtitleText &&
        Entry.Book.ContentEquals(card.Entry.Book);
}

public sealed class HistoryHomeSection : CatalogHomeSection
{
    private readonly string actionText;

    internal HistoryHomeSection(string key, string title, string emptyText, string actionText = "")
        : base(key, title, defaultFailedText: "加载失败", emptyText: emptyText)
    {
        this.actionText = actionText;
    }

    public override bool ShowRefresh => false;
    public override string ActionText => actionText;
    public override bool ShowAction => actionText.Length > 0 && HasItems;
    public override bool CanAction => ShowAction && State != CatalogSectionState.Loading;

    internal void PresentItems(IReadOnlyList<ICatalogCardDisplay> items) => CompleteItems(items);
}

public sealed class HistoryDataSection : CatalogDataSection
{
    private readonly string actionText;

    internal HistoryDataSection(string key, string title, string emptyText, string actionText = "")
        : base(key, title, [], defaultFailedText: "加载失败", emptyText: emptyText)
    {
        this.actionText = actionText;
    }

    public override bool ShowRefresh => false;
    public override string ActionText => actionText;
    public override bool ShowAction => actionText.Length > 0 && HasItems;
    public override bool CanAction => ShowAction && State != CatalogSectionState.Loading;

    internal void PresentItems(IReadOnlyList<ICatalogCardDisplay> items, bool more) =>
        ReplaceAllItems(items, more);

    internal void AppendPageItems(IReadOnlyList<ICatalogCardDisplay> items, bool more) =>
        AppendUniqueItems(items, _ => more);
}

internal interface IHistoryDomainProvider : ICatalogBrowseController
{
    string Domain { get; }
    IReadOnlyList<HistoryHomeSection> Sections { get; }
    HistoryHomeSection HistorySection { get; }
    HistoryDataSection ActiveData { get; }
    bool IsLoading { get; }
    Task ReloadAsync(CancellationToken cancellationToken);
    Task RefreshFavoritesOnlyAsync(CancellationToken cancellationToken);
    Task RefreshHistoryOnlyAsync(CancellationToken cancellationToken);
    Task ClearHistoryDirectAsync(CancellationToken cancellationToken);
    bool TryExitData();
    void OpenDataSection(string key);
}
