using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Capabilities.Recommendations;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Owns catalog card playback busy/playing projection and click play/pause routing.</summary>
internal sealed class MusicCatalogPlaybackState : IDisposable
{
    private readonly MusicPlaybackCoordinator playback;
    private readonly MusicRecommendationCoordinator recommendations;
    private readonly OwnerDispatcher dispatcher;
    private MusicRecommendationSnapshot? recommendation;
    private string? preparingKey;
    private Task? preparingFlight;
    private bool disposed;
    private CancellationTokenSource? activeCollectionPlayIntent;

    internal CancellationTokenSource BeginAsyncCollectionPlay()
    {
        CancelPendingCollectionPlay();
        return activeCollectionPlayIntent = new();
    }

    internal bool TryConsumeCollectionPlay(CancellationTokenSource intent)
    {
        if (!ReferenceEquals(activeCollectionPlayIntent, intent)) return false;
        activeCollectionPlayIntent = null;
        return !intent.IsCancellationRequested;
    }

    internal void CancelPendingCollectionPlay()
    {
        var pending = activeCollectionPlayIntent;
        activeCollectionPlayIntent = null;
        pending?.Cancel();
    }

    internal event Action? Changed;

    internal MusicCatalogPlaybackState(MusicPlaybackCoordinator playback, MusicRecommendationCoordinator recommendations, OwnerDispatcher dispatcher)
    {
        this.playback = playback;
        this.recommendations = recommendations;
        this.dispatcher = dispatcher;
        var initial = recommendations.GetAsync();
        if (initial.IsCompletedSuccessfully) recommendation = initial.Result;
        playback.PropertyChanged += OnPlaybackChanged;
        recommendations.Changed += OnRecommendationChanged;
    }

    internal static string PlaybackKey(MusicCatalogCard card)
    {
        if (card.Song is { Id.Length: > 0 } song)
            return "song:" + song.Id;
        return card.Kind switch
        {
            "daily" => $"daily:{card.Platform}:{(MusicCatalogDispatcher.CardDailyBranch(card) == "style" ? "daily:style" : "daily")}",
            "playlist" or "album" or "artist" => $"{card.Kind}:{card.Platform}:{card.ActionId}",
            "fm" => BuildFmKey(card),
            "similar" => BuildSimilarKey(card),
            "heartbeat" => BuildHeartbeatKey(card),
            _ => card.Key
        };
    }

    internal bool IsBusy(MusicCatalogCard card)
    {
        if (disposed || !card.CanPlay) return false;
        string key = PlaybackKey(card);
        if (key.Length > 0 && preparingKey == key) return true;
        return MatchesActivePlayback(card) && playback.IsPlaybackBusy;
    }

    internal bool IsPlaying(MusicCatalogCard card)
    {
        if (disposed || !card.CanPlay || IsBusy(card)) return false;
        return MatchesActivePlayback(card) && playback.IsPlaying;
    }

    internal Task PlayCardAsync(MusicCatalogCard card, Func<Task> start)
    {
        if (disposed) return Task.CompletedTask;
        if (IsBusy(card)) return Task.CompletedTask;
        CancelPendingCollectionPlay();
        if (MatchesActivePlayback(card) && playback.HasCurrent)
            return playback.TogglePlaybackAsync();
        string key = PlaybackKey(card);
        if (key.Length == 0) return start();
        var currentFlight = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        preparingKey = key;
        preparingFlight = currentFlight.Task;
        NotifyChanged();
        return RunStartAsync(currentFlight, start);
    }

    internal Task OpenCardAsync(MusicCatalogCard card, Func<Task> open) =>
        card.Song is not null || card.Kind is "fm" or "similar" or "heartbeat"
            ? PlayCardAsync(card, open)
            : open();

    private async Task RunStartAsync(TaskCompletionSource currentFlight, Func<Task> start)
    {
        try
        {
            if (!ReferenceEquals(preparingFlight, currentFlight.Task)) return;
            await start();
        }
        finally
        {
            currentFlight.TrySetResult();
            if (ReferenceEquals(preparingFlight, currentFlight.Task))
            {
                preparingKey = null;
                preparingFlight = null;
                NotifyChanged();
            }
        }
    }

    private bool MatchesActivePlayback(MusicCatalogCard card)
    {
        if (card.Song is { Id.Length: > 0 } song)
            return playback.CurrentSongId == song.Id;
        if (card.Kind is "fm" or "similar" or "heartbeat")
            return recommendation is { Active: true } snap && MatchesRecommendation(card, snap);
        if (playback.CurrentQueueSource is not { } source) return false;
        return card.Kind switch
        {
            "daily" => source.Kind == "daily" && source.Platform == card.Platform &&
                source.Id == (MusicCatalogDispatcher.CardDailyBranch(card) == "style" ? "daily:style" : "daily"),
            "playlist" or "album" or "artist" => source.Kind == card.Kind && source.Platform == card.Platform && source.Id == card.ActionId,
            _ => false
        };
    }

    private bool MatchesRecommendation(MusicCatalogCard card, MusicRecommendationSnapshot snap)
    {
        if (!snap.Active || snap.Kind != card.Kind || snap.Platform != card.Platform) return false;
        if (playback.CurrentQueueSource is not { } source || source.Id != snap.Id || source.Kind != snap.Kind)
            return false;
        if (!string.IsNullOrEmpty(snap.OriginKey))
            return snap.OriginKey == PlaybackKey(card);
        return card.Kind switch
        {
            "fm" => MatchesRestoredFm(card, snap),
            "similar" => MatchesRestoredSimilar(card, snap),
            "heartbeat" => MatchesRestoredHeartbeat(card, snap),
            _ => false
        };
    }

    private static bool MatchesRestoredFm(MusicCatalogCard card, MusicRecommendationSnapshot snap)
    {
        string cardMode = card.Action is { } a ? MusicCatalogDto.Text(a, "mode") : "";
        string cardSubmode = card.Action is { } b ? MusicCatalogDto.Text(b, "submode") : "";
        string cardRuleId = card.Action is { } c ? MusicCatalogDto.Text(c, "ruleId") : "";
        string cardTabTagId = card.Action is { } d ? MusicCatalogDto.Text(d, "tabTagId") : "";
        if (cardRuleId.Length > 0 || cardTabTagId.Length > 0)
            return snap.RuleId == cardRuleId && snap.TabTagId == cardTabTagId;
        if (cardMode.Length > 0 && cardMode != "default")
            return snap.Mode == cardMode && snap.Submode == cardSubmode && snap.RuleId.Length == 0 && snap.TabTagId.Length == 0;
        return snap.RuleId.Length == 0 && snap.TabTagId.Length == 0 && snap.Submode.Length == 0 &&
            snap.Mode is "" or "default" or "familiar" or "explore" or "puzzle";
    }

    private static bool MatchesRestoredSimilar(MusicCatalogCard card, MusicRecommendationSnapshot snap)
    {
        string sourceType = card.Action is { } a ? MusicCatalogDto.Text(a, "sourceType") : "";
        string songId = card.Action is { } b ? MusicCatalogDto.Text(b, "songId") : "";
        return (sourceType.Length == 0 || snap.SourceType == sourceType) &&
            (songId.Length == 0 || snap.SeedSongId == songId);
    }

    private static bool MatchesRestoredHeartbeat(MusicCatalogCard card, MusicRecommendationSnapshot snap)
    {
        string playlistId = card.Action is { } a ? MusicCatalogDto.Text(a, "playlistId") : "";
        if (playlistId.Length == 0 && card.IsCloudFavorites) playlistId = card.ActionId;
        string songId = card.Action is { } b ? MusicCatalogDto.Text(b, "songId") : "";
        if (playlistId.Length > 0 && snap.HeartbeatPlaylistId.Length > 0)
            return snap.HeartbeatPlaylistId == playlistId;
        if (songId.Length > 0 && snap.SeedSongId.Length > 0)
            return snap.SeedSongId == songId;
        string entry = card.Action is { } c ? MusicCatalogDto.Text(c, "entry") : "";
        if (entry.Length == 0 && card.IsCloudFavorites) entry = "favorites";
        return entry == "favorites";
    }

    private static string BuildFmKey(MusicCatalogCard card)
    {
        string mode = card.Action is { } a ? MusicCatalogDto.Text(a, "mode") : "";
        string submode = card.Action is { } b ? MusicCatalogDto.Text(b, "submode") : "";
        string ruleId = card.Action is { } c ? MusicCatalogDto.Text(c, "ruleId") : "";
        string tabTagId = card.Action is { } d ? MusicCatalogDto.Text(d, "tabTagId") : "";
        if (mode.Length == 0 && ruleId.Length == 0 && tabTagId.Length == 0) mode = "default";
        return $"fm:{card.Platform}:{mode}:{submode}:{ruleId}:{tabTagId}";
    }

    private static string BuildSimilarKey(MusicCatalogCard card)
    {
        string sourceType = card.Action is { } a ? MusicCatalogDto.Text(a, "sourceType") : "";
        string[] sourceIds = card.Action is { } b
            ? MusicCatalogDto.Rows(MusicCatalogDto.Field(b, "sourceIds"))
                .Select(item => item.ValueKind == JsonValueKind.String ? item.GetString() ?? "" : "")
                .Where(id => id.Length > 0).ToArray()
            : [];
        string songId = card.Action is { } c ? MusicCatalogDto.Text(c, "songId") : "";
        string ids = sourceIds.Length > 0 ? string.Join(',', sourceIds) : songId;
        return $"similar:{card.Platform}:{sourceType}:{ids}";
    }

    private static string BuildHeartbeatKey(MusicCatalogCard card)
    {
        string entry = card.Action is { } a ? MusicCatalogDto.Text(a, "entry") : "";
        if (entry.Length == 0 && card.IsCloudFavorites) entry = "favorites";
        string playlistId = card.Action is { } b ? MusicCatalogDto.Text(b, "playlistId") : "";
        if (playlistId.Length == 0 && card.IsCloudFavorites) playlistId = card.ActionId;
        string songId = card.Action is { } c ? MusicCatalogDto.Text(c, "songId") : "";
        return $"heartbeat:{card.Platform}:{entry}:{playlistId}:{songId}";
    }

    private void OnPlaybackChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (disposed) return;
        if (!string.IsNullOrEmpty(args.PropertyName) && args.PropertyName is not
            (nameof(MusicPlaybackCoordinator.CurrentSongId) or nameof(MusicPlaybackCoordinator.CurrentQueueSource) or
             nameof(MusicPlaybackCoordinator.IsPlaying) or nameof(MusicPlaybackCoordinator.IsBuffering) or
             nameof(MusicPlaybackCoordinator.IsOpening) or nameof(MusicPlaybackCoordinator.IsPlaybackBusy) or
             nameof(MusicPlaybackCoordinator.HasCurrent) or nameof(MusicPlaybackCoordinator.OwnsCurrent) or
             nameof(MusicPlaybackCoordinator.PlaybackPresentationKey)))
            return;
        DispatchChanged();
    }

    private void OnRecommendationChanged(MusicRecommendationSnapshot snapshot)
    {
        if (disposed || dispatcher.IsClosing) return;
        dispatcher.Queue.TryEnqueue(() =>
        {
            if (disposed) return;
            recommendation = snapshot;
            Changed?.Invoke();
        });
    }

    private void DispatchChanged()
    {
        if (disposed || dispatcher.IsClosing) return;
        if (dispatcher.Queue.HasThreadAccess) NotifyChanged();
        else dispatcher.Queue.TryEnqueue(NotifyChanged);
    }

    private void NotifyChanged()
    {
        if (!disposed) Changed?.Invoke();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        CancelPendingCollectionPlay();
        playback.PropertyChanged -= OnPlaybackChanged;
        recommendations.Changed -= OnRecommendationChanged;
        preparingKey = null;
        preparingFlight = null;
        Changed = null;
    }
}
