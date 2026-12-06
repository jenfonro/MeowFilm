namespace MeowFilm.Capabilities.Library;

public sealed partial class MusicLibraryOwner
{
    internal async Task<IReadOnlySet<string>> ReadMatchingSongIdsAsync(IEnumerable<string> ids, CancellationToken cancellationToken)
    {
        await EnterAsync(cancellationToken).ConfigureAwait(ConfigureAwaitOptions.ForceYielding);
        try
        {
            MusicRules.Require(!closed && !preparing, "CLOSED");
            await LoadAsync(cancellationToken).ConfigureAwait(false);
            cancellationToken.ThrowIfCancellationRequested();
            return await store.ReadCollectedSongIdsAsync(ids.Distinct(StringComparer.Ordinal).ToArray(), cancellationToken)
                .ConfigureAwait(false);
        }
        finally { gate.Release(); }
    }
}
