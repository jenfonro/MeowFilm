// SPDX-License-Identifier: GPL-3.0-only
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities.Accounts;

public sealed partial class MusicAccountOwner
{
    // Only the discovery-specific session adapter opts into physical settlement.
    internal async ValueTask<MusicPlatformSession?> AcquireSettledAsync(string platform,
        CancellationToken cancellationToken = default)
    {
        try { return await AcquireCoreAsync(platform, cancellationToken, awaitPhysical: true).ConfigureAwait(false); }
        catch (Exception) when (cancellationToken.IsCancellationRequested)
        {
            // DiskAsync intentionally normalizes internal storage cancellation to an
            // account error. Once it has settled, preserve token cancellation for
            // this typed native port without exposing the original storage error.
            throw new OperationCanceledException(cancellationToken);
        }
    }
}
