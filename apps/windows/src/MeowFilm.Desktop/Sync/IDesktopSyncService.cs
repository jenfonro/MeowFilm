using System.ComponentModel;
using MeowFilm.Core.Runtime;
using Microsoft.UI.Xaml;

namespace MeowFilm.Desktop;

/// <summary>
/// Neutral eligibility contract implemented by music & search pages for cross-device 5-page music handoff.
/// </summary>
public interface IMusicHandoffEligibleSurface
{
    bool IsMusicHandoffEligible { get; }
}

/// <summary>Candidate peer-device music playback prompt returned by handoff probing.</summary>
public sealed record MusicHandoffPromptInfo(
    string PeerPlatform,
    string PeerDisplayName,
    string TrackTitle,
    string TrackArtist,
    int TrackCount,
    long UpdatedAtMs,
    string HandoffKey = "");

/// <summary>
/// Neutral desktop abstraction for multi-backend sync & multi-user sharing.
/// Implemented by apps/windows/app/SyncCoordinator.cs without reversing project dependencies.
/// </summary>
public interface IDesktopSyncService : INotifyPropertyChanged
{
    SyncProfileSnapshot? Profile { get; }
    bool IsBusy { get; }
    bool IsServerStandardUser { get; }
    bool IsServerAdmin { get; }
    string StatusText { get; }

    event EventHandler<SyncProfileSnapshot>? ProfileChanged;

    Task<SyncProfileSnapshot> LoadProfileAsync(CancellationToken token = default);
    Task<SyncProfileSaveResult> SaveProfileAsync(SyncProfileSaveRequest request, CancellationToken token = default);
    Task<SyncServerSetupResult> SetupServerAsync(string mode, string? username = null, string? password = null, CancellationToken token = default);
    Task<SyncResolveInitialResult> ResolveInitialAsync(string strategy, CancellationToken token = default);
    Task<SyncProfileSnapshot> CancelPendingConnectAsync(CancellationToken token = default);
    Task<bool> ChangePasswordAsync(string oldPassword, string newPassword, CancellationToken token = default);
    Task<IReadOnlyList<SyncServerUser>> ListUsersAsync(CancellationToken token = default);
    Task<SyncServerUser> CreateUserAsync(string username, string password, string role = "user", CancellationToken token = default);
    Task<SyncServerUser> UpdateUserAsync(string username, string? password = null, string? role = null, CancellationToken token = default);
    Task<bool> DeleteUserAsync(string username, CancellationToken token = default);
    Task<SyncPackageExportResult> ExportPackageAsync(string username, string? password, SyncPackagePresets presets, CancellationToken token = default);
    Task<SyncPackageImportResult> ImportPackageAsync(string text, bool applyDraft = true, CancellationToken token = default);
    Task<SyncSubdirMigrateResult> MigrateSubdirAsync(string newBasePath, CancellationToken token = default);
    Task<SyncTriggerResult> TriggerSyncAsync(bool includeShared = true, bool includeCookies = true, CancellationToken token = default);
    Task<SyncProfileSnapshot> DisconnectAsync(CancellationToken token = default);
    Task NotifyAppForegroundAsync(bool foreground, CancellationToken token = default);

    /// <summary>
    /// Probes peer device music playback and returns prompt info if active within 10 minutes and not yet consumed.
    /// When consume is true, marks the handoff fingerprint consumed immediately before returning.
    /// </summary>
    Task<MusicHandoffPromptInfo?> ProbeMusicHandoffAsync(bool consume = true, CancellationToken token = default);

    /// <summary>Atomically consumes a probed handoff prompt right before displaying it on an eligible visible surface.</summary>
    bool TryConsumeMusicHandoff(MusicHandoffPromptInfo prompt);

    /// <summary>Accepts peer music handoff by fetching full remote queue and taking over local playback.</summary>
    Task<bool> AcceptMusicHandoffAsync(CancellationToken token = default);

    /// <summary>Reads current shared VIP music cookie pool snapshot (for debug inspection).</summary>
    Task<SyncSharedMusicCookiesResult> GetSharedMusicCookiesAsync(CancellationToken token = default);
}
