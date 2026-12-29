using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed partial class MusicCollectionService
{

    internal static string NetworkPlaylistId(string platform, string remoteId)
    {
        MusicRules.Require(NativeMusicSong.Platforms.Contains(platform) && remoteId.Length > 0, "INVALID_PLAYLIST_ID");
        return "network:" + platform + ":" + remoteId;
    }

    internal static MusicNetworkPlaylistRecord NewNetworkPlaylist(
        MusicLibraryAreaRecord library, string platform, string remoteId, string name, string cover, long count) =>
        new(
            NetworkPlaylistId(platform, remoteId),
            platform,
            remoteId,
            name,
            NativeMusicSong.PublicUrl(cover),
            count,
            checked(library.LibraryRevision + 1),
            true,
            null, null, null, null, null, null, null);

    public Task<MusicNetworkPlaylistMutationResult> SaveNetworkPlaylistAsync(string platform, string id, string name,
        string? cover = null, long? count = null, CancellationToken cancellationToken = default) =>
        MutateNetworkPlaylistAsync(platform, doc =>
        {
            MusicRules.Require(platform.Length > 0 && id.Length > 0 && name.Length > 0);
            if (count is { } c) MusicRules.Require(c is >= 0 and <= int.MaxValue);
            var library = LibraryState(doc);
            var references = library.NetworkPlaylists.ToList();
            string key = NetworkPlaylistId(platform, id);
            int existingIndex = references.FindIndex(r => r.PlaylistId == key);
            var before = existingIndex >= 0 ? references[existingIndex] : null;
            bool added = before is null;
            string cleanCover = cover is not null ? NativeMusicSong.PublicUrl(cover) : "";
            var selected = before is null
                ? NewNetworkPlaylist(library, platform, id, name, cleanCover, count ?? 0)
                : before with
                {
                    Present = true,
                    Name = name,
                    Cover = cover is not null ? cleanCover : before.Cover,
                    SongCount = count ?? before.SongCount
                };
            return ApplyNetworkPlaylistMutation(doc, library, references, existingIndex, before, selected, added, platform);
        }, cancellationToken);

    public Task<MusicNetworkPlaylistMutationResult> RemoveNetworkPlaylistAsync(string platform, string id,
        CancellationToken cancellationToken = default) => MutateNetworkPlaylistAsync(platform, doc =>
    {
        var library = LibraryState(doc);
        var references = library.NetworkPlaylists.ToList();
        string key = NetworkPlaylistId(platform, id);
        int existingIndex = references.FindIndex(r => r.PlaylistId == key);
        var before = existingIndex >= 0 ? references[existingIndex] : null;
        MusicRules.Require(before is not null, "NOT_FOUND");
        var selected = before! with { Present = false };
        return ApplyNetworkPlaylistMutation(doc, library, references, existingIndex, before, selected, false, platform);
    }, cancellationToken);

    private static (MusicNetworkPlaylistRecord Result, bool Mutate) ApplyNetworkPlaylistMutation(
        DatabaseSession doc,
        MusicLibraryAreaRecord library,
        List<MusicNetworkPlaylistRecord> references,
        int existingIndex,
        MusicNetworkPlaylistRecord? before,
        MusicNetworkPlaylistRecord selected,
        bool added,
        string platform)
    {
        var syncState = LibrarySync(doc);
        string? intentAccount = null;
        if (SyncPlatforms.Contains(platform))
        {
            if (selected.Present && selected.SubPresent != true && library.Accounts.GetValueOrDefault(platform) is { Length: > 0 } account)
                intentAccount = account;
            if (!selected.Present && selected.SubPresent == true && selected.SubAccountId is { Length: > 0 } subscribed)
                intentAccount = subscribed;
        }
        selected = selected with { IntentAccountId = intentAccount, IntentPresent = intentAccount is null ? null : selected.Present };

        bool changed = before != selected;
        if (changed)
        {
            if (!added) selected = selected with { Revision = checked(selected.Revision + 1) };
            bool fenced = syncState.Pending is { } fence && fence.CollectionId == selected.PlaylistId;
            bool hasIntent = selected.IntentAccountId is not null;
            if (!selected.Present && !hasIntent && !fenced)
            {
                if (existingIndex >= 0) references.RemoveAt(existingIndex);
            }
            else if (existingIndex >= 0)
            {
                references[existingIndex] = selected;
            }
            else
            {
                references.Add(selected);
            }

            long nextRev = checked(library.LibraryRevision + 1);
            SaveLibrary(doc, library, library with
            {
                StateRevision = nextRev,
                LibraryRevision = nextRev,
                NetworkPlaylists = references.ToArray()
            });
        }
        return (selected, changed);
    }

    private async Task<MusicNetworkPlaylistMutationResult> MutateNetworkPlaylistAsync(
        string platform,
        Func<DatabaseSession, (MusicNetworkPlaylistRecord Result, bool Mutate)> write,
        CancellationToken token)
    {
        var selected = await WriteAsync(write, token,
            new MusicSyncTriggerScope.SubscriptionsOnly(SyncPlatforms.Contains(platform) ? [platform] : [])).ConfigureAwait(false);
        var sync = new MusicNetworkPlaylistSyncStatus(true, State: "local-only");
        return new MusicNetworkPlaylistMutationResult(
            MusicCollectionSummaryRecord.FromNetworkPlaylist(selected),
            selected.Present,
            LocalSaved: selected.Present,
            sync);
    }
}
