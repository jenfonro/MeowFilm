using System.Collections;
using System.Collections.ObjectModel;
using System.Text.Json;
using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

public enum NovelDiscoveryState { Idle, Loading, Ready, Empty, Failed, Cancelled, Unavailable }

internal readonly record struct NovelKind(string Title, string Url);

internal sealed record NovelKindOption(string Id, string Title, string Url);

internal sealed record NovelSectionDefinition(string Key, string Title, IReadOnlyList<NovelKindOption> Options);

internal sealed record NovelCardItem(NovelSourceService Sources, NovelBook Book) : ICatalogCardDisplay
{
    public string Id => Book.SourceIdentity;
    public string Title => Book.Name;
    public string Poster => NovelSourceService.BuildCoverAddress(Book.InstallationId, Book.Revision, Book.CoverUrl, Book.BookUrl);
    public string Score => "";
    public bool HasScore => false;
    public string TextBadge => "";
    public bool HasTextBadge => false;
    public string Subtitle => "";
    public bool HasSubtitle => false;
    public bool ShowPlayMark => false;
    public IEnumerable<MeowFilm.Desktop.Artwork.ArtworkItemResource> ArtworkResources =>
        MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(Poster, Id);

    public bool HasSameDisplay(ICatalogCardDisplay other) =>
        other is NovelCardItem card &&
        ReferenceEquals(Sources, card.Sources) &&
        Book.ContentEquals(card.Book);
}

public sealed class NovelHomeSection : CatalogHomeSection
{
    internal NovelHomeSection(NovelSectionDefinition definition)
        : base(definition.Key, definition.Title, defaultFailedText: "栏目加载失败", emptyText: "暂无书籍")
    {
        Definition = definition ?? throw new ArgumentNullException(nameof(definition));
    }

    internal NovelSectionDefinition Definition { get; }
    internal NovelKindOption DefaultOption => Definition.Options[0];

    internal void Complete(NovelSourceService sources, IReadOnlyList<NovelBook> books)
    {
        ArgumentNullException.ThrowIfNull(sources);
        ArgumentNullException.ThrowIfNull(books);
        var cards = new List<ICatalogCardDisplay>(books.Count);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var book in books)
        {
            if (seen.Add(book.SourceIdentity))
                cards.Add(new NovelCardItem(sources, book));
        }
        CompleteItems(cards);
    }
}

public sealed class NovelDataSection : CatalogDataSection
{
    internal NovelDataSection(NovelSectionDefinition definition)
        : base(definition.Key, definition.Title, CreateFilterRows(definition), defaultFailedText: "书籍加载失败", emptyText: "暂无书籍")
    {
        Definition = definition ?? throw new ArgumentNullException(nameof(definition));
    }

    internal NovelSectionDefinition Definition { get; }
    internal int Page { get; private set; }

    internal NovelKindOption SelectedOption
    {
        get
        {
            if (FilterRows.Count == 0) return Definition.Options[0];
            string selectedId = FilterRows[0].SelectedValue;
            return Definition.Options.FirstOrDefault(o => o.Id == selectedId) ?? Definition.Options[0];
        }
    }

    internal bool CanSeedFromHome =>
        Page == 0 && Items.Count == 0 && SelectedOption.Id == Definition.Options[0].Id;

    internal bool SelectFilter(CatalogFilterOption option)
    {
        if (!SelectFilterOption(option)) return false;
        Page = 0;
        return true;
    }

    internal void SeedFromHome(IEnumerable<ICatalogCardDisplay> items, bool hasAny)
    {
        SeedUniqueItems(items, markReady: true, more: hasAny);
        Page = 1;
    }

    internal void CompletePage(NovelSourceService sources, IReadOnlyList<NovelBook> books, int page, bool replace)
    {
        ArgumentNullException.ThrowIfNull(sources);
        ArgumentNullException.ThrowIfNull(books);
        var cards = new List<ICatalogCardDisplay>(books.Count);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var book in books)
        {
            if (seen.Add(book.SourceIdentity))
                cards.Add(new NovelCardItem(sources, book));
        }
        if (replace)
        {
            ReplaceAllItems(cards, more: cards.Count > 0);
        }
        else
        {
            AppendUniqueItems(cards, added => added > 0);
        }
        Page = page;
    }

    private static IReadOnlyList<CatalogFilterRow> CreateFilterRows(NovelSectionDefinition definition)
    {
        ArgumentNullException.ThrowIfNull(definition);
        if (definition.Options.Count <= 1) return [];
        return
        [
            new CatalogFilterRow(new CatalogFilterRowDefinition(
                "category",
                "分类",
                definition.Options[0].Id,
                definition.Options.Select(o => new CatalogFilterOptionDefinition(o.Title, o.Id)).ToArray()))
        ];
    }
}
