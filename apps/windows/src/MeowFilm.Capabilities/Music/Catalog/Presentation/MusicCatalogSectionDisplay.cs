using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;

namespace MeowFilm.Capabilities;

// Immutable catalog receipts remain the business/cache snapshots. A stable display
// slot changes its receipt without replacing the mounted section and its cards.
internal sealed class MusicCatalogSectionDisplay : INotifyPropertyChanged, IDisposable
{
    internal MusicCatalogSectionDisplay(MusicCatalogSection section, MusicCatalogContext? context)
    { Section = section; Context = context; Observe(section); ReconcileCards(); }
    public MusicCatalogSection Section { get; private set; }
    internal MusicCatalogContext? Context { get; private set; }
    public ObservableCollection<MusicCatalogCard> Items { get; } = [];
    public ObservableCollection<MusicCatalogCardView> Cards { get; } = [];
    private readonly Dictionary<string, MusicCatalogCardView> retainedCards = [];
    public event PropertyChangedEventHandler? PropertyChanged;
    private void Observe(MusicCatalogSection section) => section.PropertyChanged += SectionChanged;
    private void SectionChanged(object? sender, PropertyChangedEventArgs args)
    { if (args.PropertyName == nameof(MusicCatalogSection.Items)) ReconcileCards(); }
    internal void Update(MusicCatalogSection value)
    {
        if (ReferenceEquals(Section, value)) return;
        Section.PropertyChanged -= SectionChanged; Section = value; Observe(value); ReconcileCards();
        PropertyChanged?.Invoke(this, new(nameof(Section)));
    }
    internal void UpdateContext(MusicCatalogContext? value)
    {
        if (ReferenceEquals(Context, value)) return;
        Context = value; foreach (var card in retainedCards.Values) card.AttachContext(value);
        PropertyChanged?.Invoke(this, new(nameof(Context)));
    }
    private static bool UsesRepeater(MusicCatalogSection section)
    {
        bool twoColumn = section.Layout == "ranking" || section.Layout == "songs" || section.Id == "search-songs" || section.Layout == "song-list" || section.Layout == "vip-songs";
        bool albumList = section.Layout == "album" || section.IsAlbumChart || section.Layout == "album-list";
        return twoColumn || albumList || section.IsGridSection || section.IsArtistSection || section.IsArtistUpdatesSection;
    }
    private void ReconcileCards()
    {
        var incoming = Section.Items;
        var keys = incoming.Select(card => card.Key).ToHashSet(StringComparer.Ordinal);
        for (int index = Items.Count - 1; index >= 0; index--)
            if (!keys.Contains(Items[index].Key)) Items.RemoveAt(index);
        for (int index = 0; index < incoming.Count; index++)
        {
            var card = incoming[index];
            int found = index;
            while (found < Items.Count && Items[found].Key != card.Key) found++;
            if (found == Items.Count) Items.Insert(index, card);
            else
            {
                if (found != index) Items.Move(found, index);
                if (!MusicContentController.SameCard(Items[index], card)) Items[index] = card;
            }
        }
        if (UsesRepeater(Section) && Context?.PlaylistListView != true)
        {
            if (Cards.Count > 0) Cards.Clear();
            if (retainedCards.Count > 0)
            {
                foreach (var view in retainedCards.Values) view.AttachContext(null);
                retainedCards.Clear();
            }
            return;
        }
        var identities = incoming.Concat(Section.Tabs?.SelectMany(tab => tab.Items) ?? []).Select(card => card.Key).ToHashSet(StringComparer.Ordinal);
        foreach (var key in retainedCards.Keys.Where(key => !identities.Contains(key)).ToArray()) { retainedCards[key].AttachContext(null); retainedCards.Remove(key); }
        for (int index = Cards.Count - 1; index >= 0; index--)
            if (Cards[index].Card is not { } card || !keys.Contains(card.Key)) Cards.RemoveAt(index);
        for (int index = 0; index < incoming.Count; index++)
        {
            var card = incoming[index];
            int found = index;
            while (found < Cards.Count && Cards[found].Card?.Key != card.Key) found++;
            if (found == Cards.Count)
            {
                if (!retainedCards.TryGetValue(card.Key, out var view)) retainedCards[card.Key] = view = new MusicCatalogCardView();
                view.AttachContext(Context); view.UpdateCard(card); Cards.Insert(index, view);
            }
            else { if (found != index) Cards.Move(found, index); if (Cards[index].Card is not { } previous || !MusicContentController.SameCard(previous, card)) Cards[index].UpdateCard(card); }
        }
    }
    public void Dispose() { Section.PropertyChanged -= SectionChanged; foreach (var card in retainedCards.Values) card.AttachContext(null); retainedCards.Clear(); Items.Clear(); Cards.Clear(); }
}

internal sealed class MusicCatalogSectionDisplayCollection : IDisposable
{
    internal ObservableCollection<MusicCatalogSectionDisplay> Items { get; } = [];
    private ObservableCollection<MusicCatalogSection>? source;
    private MusicCatalogContext? context;

    internal void SetContext(MusicCatalogContext? value)
    {
        if (ReferenceEquals(context, value)) return;
        context = value;
        foreach (var item in Items) item.UpdateContext(value);
    }

    internal void Observe(ObservableCollection<MusicCatalogSection>? value)
    {
        if (ReferenceEquals(source, value)) return;
        if (source is not null) source.CollectionChanged -= Changed;
        source = value;
        if (source is not null) source.CollectionChanged += Changed;
        Reconcile();
    }

    private void Changed(object? sender, NotifyCollectionChangedEventArgs e) => Reconcile();

    private static bool SameSection(MusicCatalogSection left, MusicCatalogSection right) =>
        ReferenceEquals(left, right) || (left.Id.Length > 0 || right.Id.Length > 0
            ? left.Id == right.Id : left.Title == right.Title && left.Type == right.Type && left.Layout == right.Layout);

    private void Reconcile()
    {
        int count = source?.Count ?? 0;
        for (int index = Items.Count - 1; index >= 0; index--)
            if (source?.Any(section => SameSection(Items[index].Section, section)) != true) { Items[index].Dispose(); Items.RemoveAt(index); }
        for (int index = 0; index < count; index++)
        {
            var section = source![index];
            int existing = index;
            while (existing < Items.Count && !SameSection(Items[existing].Section, section)) existing++;
            if (existing == Items.Count) Items.Insert(index, new(section, context));
            else
            {
                if (existing != index) Items.Move(existing, index);
                Items[index].Update(section);
                Items[index].UpdateContext(context);
            }
        }
        while (Items.Count > count) { Items[^1].Dispose(); Items.RemoveAt(Items.Count - 1); }
    }

    public void Dispose() { if (source is not null) source.CollectionChanged -= Changed; source = null; foreach (var item in Items) item.Dispose(); }
}
