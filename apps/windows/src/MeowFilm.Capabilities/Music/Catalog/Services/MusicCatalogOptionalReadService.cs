using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Accounts;
using System.Text.Json;
using Microsoft.UI.Xaml;

namespace MeowFilm.Capabilities;

/// <summary>First-visible optional card resources. Flights retain results across recycling and page deactivation.</summary>
internal sealed class MusicCatalogOptionalReadService(MusicNativeCatalogOwner catalog, MusicAccountOwner accounts, IMusicContentActions actions) : IAsyncDisposable
{
    private sealed record OptionalResult(string Name, string Cover, long? PlayCount, MusicRankPreview[] Songs);
    private readonly Dictionary<string, Task<OptionalResult>> flights = [];
    private readonly Dictionary<string, OptionalResult> cache = [];
    private readonly HashSet<Task> subscriptions = [];
    internal IMusicContentActions Actions => actions;
    private readonly Dictionary<FrameworkElement, MusicCatalogCard> visibleSlots = [];
    private bool isActive;
    internal bool IsActive
    {
        get => isActive;
        set
        {
            if (isActive == value) return;
            isActive = value;
            if (value)
                foreach (var card in visibleSlots.Values.Where(card => card.NeedsOptionalRead).Distinct().ToArray()) Admit(card);
        }
    }
    internal void UpdateVisibleSlot(FrameworkElement slot, MusicCatalogCard? card)
    {
        if (card is { NeedsOptionalRead: true })
        {
            visibleSlots[slot] = card;
            if (IsActive) Admit(card);
        }
        else visibleSlots.Remove(slot);
    }
    internal void Admit(MusicCatalogCard card)
    {
        var admission = AdmitAsync(card); subscriptions.Add(admission); _ = Settle();
        async Task Settle() { try { await admission; } catch (Exception error) { Error?.Invoke(error); } finally { subscriptions.Remove(admission); } }
    }
    private async Task AdmitAsync(MusicCatalogCard card)
    {
        if (!IsActive || !card.NeedsOptionalRead) return;
        var session = card.Platform is "wy" or "tx" or "kg" ? await accounts.AcquireAsync(card.Platform) : null;
        if (!IsActive || session is not null && !accounts.IsCurrent(session)) return;
        string key = (session is null ? "public" : session.Scope + "/" + session.UserId) + "/" + card.Platform + "/" + MusicCatalogDispatcher.PreviewReadKey(card) + "/" + MusicCatalogDispatcher.CollectionReadKey(card);
        if (!cache.TryGetValue(key, out var result))
        {
            if (!flights.TryGetValue(key, out var flight)) flights[key] = flight = ReadAsync(card);
            try
            {
                result = await flight;
                cache[key] = result;
                var accountKey = key[..key.IndexOf('/')];
                var accountEntries = cache.Keys.Where(entry => entry.StartsWith(accountKey + "/", StringComparison.Ordinal)).ToArray();
                foreach (var stale in accountEntries.Take(Math.Max(0, accountEntries.Length - 64))) cache.Remove(stale);
            }
            finally
            {
                if (flights.TryGetValue(key, out var current) && ReferenceEquals(current, flight)) flights.Remove(key);
            }
        }
        var work = Apply(); subscriptions.Add(work);
        _ = Complete();
        async Task Apply()
        {
            try
            {
                if (session is not null && !accounts.IsCurrent(session)) return;
                card.FillCollectionMetadata(result.Name, result.Cover, result.PlayCount);
                if (card.CanRequestPreview) card.InitializePreview(result.Songs);
            }
            catch (Exception error) { Error?.Invoke(error); }
        }
        async Task Complete() { try { await work; } finally { subscriptions.Remove(work); } }
    }
    internal event Action<Exception>? Error;
    private async Task<OptionalResult> ReadAsync(MusicCatalogCard card)
    {
        JsonElement reply;
        if (!card.CanRequestPreview && !card.CanRequestFMArtwork && card.CoverRef is { Kind: "playlist" } reference)
        {
            var metadata = await catalog.PlaylistsAsync(card.Platform, [reference.Id]);
            reply = MusicCatalogDto.Rows(MusicCatalogDto.Field(metadata, "items")).First();
        }
        else reply = await MusicCatalogDispatcher.InvokeCardReadAsync(catalog, card, true, CancellationToken.None);
        var songs = MusicCatalogDto.Rows(MusicCatalogDto.Field(reply, "items")).Take(3).Select((song, index) =>
        {
            var row = SongRow.Read(song);
            return new MusicRankPreview(row.Title, row.Artist, row.Cover, index + 1, null, row);
        }).ToArray();
        string cover = MusicCatalogDto.Text(reply, "cover");
        if (cover.Length == 0 && card.CanRequestFMArtwork) cover = songs.FirstOrDefault()?.Cover ?? "";
        return new(MusicCatalogDto.Text(reply, "name"), cover, MusicCatalogDto.LongNumber(reply, "playCount"), songs);
    }
    public async ValueTask DisposeAsync()
    { IsActive = false; visibleSlots.Clear(); await Task.WhenAll(flights.Values.Cast<Task>().Concat(subscriptions).ToArray()); }
}
