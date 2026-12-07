using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Accounts;
using System.Text.Json;

namespace MeowFilm.Capabilities;

/// <summary>First-visible optional card resources. Flights retain results across recycling and page deactivation.</summary>
internal sealed class MusicCatalogOptionalReadService(MusicNativeCatalogOwner catalog, MusicAccountOwner accounts, IMusicContentActions actions) : IAsyncDisposable
{
    private sealed record OptionalResult(string Name, string Cover, long? PlayCount, MusicRankPreview[] Songs);
    private readonly Dictionary<string, Task<OptionalResult>> flights = [];
    private readonly HashSet<Task> subscriptions = [];
    internal IMusicContentActions Actions => actions;
    internal bool IsActive { get; set; }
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
        if (!flights.TryGetValue(key, out var flight)) flights[key] = flight = ReadAsync(card);
        var work = Apply(); subscriptions.Add(work);
        _ = Complete();
        async Task Apply()
        {
            try
            {
                var result = await flight;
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
    { IsActive = false; await Task.WhenAll(flights.Values.Cast<Task>().Concat(subscriptions).ToArray()); }
}
