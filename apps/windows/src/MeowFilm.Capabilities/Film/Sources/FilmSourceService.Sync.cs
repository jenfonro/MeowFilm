namespace MeowFilm.Capabilities;

// Synchronization entry point kept in a separate partial to isolate runner reconciliation.
public sealed partial class FilmSourceService
{
    internal Task SynchronizeStateAsync(CancellationToken token = default) => SynchronizeAsync(token);
}
