using System.Runtime.CompilerServices;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities.Accounts;

internal interface IMusicAudioCredentials
{
    ValueTask<MusicPlatformSession?> AcquireOfficialAsync(string platform, bool allowGuest, CancellationToken token);
    bool IsOfficialCurrent(MusicPlatformSession session);
}

public sealed partial class MusicAccountOwner : IMusicAudioCredentials
{
    ValueTask<MusicPlatformSession?> IMusicAudioCredentials.AcquireOfficialAsync(string platform, bool allowGuest, CancellationToken token) =>
        AcquireOfficialAsync(platform, allowGuest, token);
    bool IMusicAudioCredentials.IsOfficialCurrent(MusicPlatformSession session) => IsOfficialCurrent(session);

    // An anonymous playback lease is NOT an authenticated account session. It is
    // deliberately rejected by the public IsCurrent/AcquireAsync account ports.
    private readonly ConditionalWeakTable<MusicPlatformSession, Lease> officialGuests = new();

    internal async ValueTask<MusicPlatformSession?> AcquireOfficialAsync(string platform, bool allowGuest,
        CancellationToken token)
    {
        var session = await AcquireSettledAsync(platform, token).ConfigureAwait(false);
        if (session is not null || platform is not ("wy" or "tx" or "kg") || !allowGuest) return session;
        lock (gate)
        {
            var state = states[platform];
            if (closed || state.Revoked || state.Active is not null ||
                state.Current is not { Cookie: null }) return null;
            session = new(platform, "public:" + platform, state.Current.Generation, "0", platform == "wy" ? "__remember_me=true" : "");
            officialGuests.Add(session, new(state.Identity));
            return session;
        }
    }

    internal bool IsOfficialCurrent(MusicPlatformSession session)
    {
        if (!officialGuests.TryGetValue(session, out var lease)) return IsCurrent(session);
        lock (gate)
            return !closed && states.TryGetValue(session.Platform, out var state) && !state.Revoked && state.Active is null &&
                state.Identity == lease.Identity && state.Current is { Cookie: null } &&
                session.Generation == state.Current.Generation;
    }
}
