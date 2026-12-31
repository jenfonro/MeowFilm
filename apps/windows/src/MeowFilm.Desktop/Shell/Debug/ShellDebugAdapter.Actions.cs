using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Desktop;

// Debug action handlers for multi-backend sync & multi-user sharing live here.
internal sealed partial class ShellDebugAdapter
{
    private async Task<object> HandleSyncDebugActionAsync(string action, JsonElement? parameters, CancellationToken cancellationToken)
    {
        var sync = shell.SyncService ?? throw DebugApiException.InvalidState("Sync service is not attached.");
        try
        {
            return action switch
            {
                "sync.profile.get" => new { profile = await sync.LoadProfileAsync(cancellationToken) },
                "sync.profile.save" => await sync.SaveProfileAsync(new SyncProfileSaveRequest
                {
                    ProviderKind = DebugParams.GetString(parameters, "providerKind"),
                    Mode = DebugParams.GetString(parameters, "mode"),
                    Endpoint = DebugParams.GetString(parameters, "endpoint"),
                    BasePath = DebugParams.GetString(parameters, "basePath"),
                    Username = DebugParams.GetString(parameters, "username"),
                    Password = DebugParams.GetString(parameters, "password"),
                    ServerUsername = DebugParams.GetString(parameters, "serverUsername"),
                    ServerPassword = DebugParams.GetString(parameters, "serverPassword"),
                    CredentialsHidden = DebugParams.GetBool(parameters, "credentialsHidden"),
                    MusicSyncMode = DebugParams.GetString(parameters, "musicSyncMode"),
                    NovelFollowServer = DebugParams.GetBool(parameters, "novelFollowServer"),
                    Reconnect = DebugParams.GetBool(parameters, "reconnect")
                }, cancellationToken),
                "sync.server.setup" => await sync.SetupServerAsync(
                    DebugParams.GetString(parameters, "mode") ?? "server",
                    DebugParams.GetString(parameters, "username"),
                    DebugParams.GetString(parameters, "password"),
                    cancellationToken),
                "sync.connect.resolve" => await sync.ResolveInitialAsync(
                    DebugParams.GetString(parameters, "strategy") ?? throw DebugApiException.InvalidArgument("Missing 'strategy'."),
                    cancellationToken),
                "sync.connect.cancel" => new { profile = await sync.CancelPendingConnectAsync(cancellationToken) },
                "sync.trigger" => await sync.TriggerSyncAsync(
                    DebugParams.GetBool(parameters, "includeShared") ?? true,
                    DebugParams.GetBool(parameters, "includeCookies") ?? true,
                    cancellationToken),
                "sync.disconnect" => new { profile = await sync.DisconnectAsync(cancellationToken) },
                "sync.password.change" => new
                {
                    updated = await sync.ChangePasswordAsync(
                        DebugParams.GetString(parameters, "oldPassword") ?? throw DebugApiException.InvalidArgument("Missing 'oldPassword'."),
                        DebugParams.GetString(parameters, "newPassword") ?? throw DebugApiException.InvalidArgument("Missing 'newPassword'."),
                        cancellationToken)
                },
                "sync.users.list" => new { users = await sync.ListUsersAsync(cancellationToken) },
                "sync.users.create" => new
                {
                    user = await sync.CreateUserAsync(
                        DebugParams.GetString(parameters, "username") ?? throw DebugApiException.InvalidArgument("Missing 'username'."),
                        DebugParams.GetString(parameters, "password") ?? throw DebugApiException.InvalidArgument("Missing 'password'."),
                        DebugParams.GetString(parameters, "role") ?? "user",
                        cancellationToken)
                },
                "sync.users.update" => new
                {
                    user = await sync.UpdateUserAsync(
                        DebugParams.GetString(parameters, "username") ?? throw DebugApiException.InvalidArgument("Missing 'username'."),
                        DebugParams.GetString(parameters, "password"),
                        DebugParams.GetString(parameters, "role"),
                        cancellationToken)
                },
                "sync.users.delete" => new
                {
                    deleted = await sync.DeleteUserAsync(
                        DebugParams.GetString(parameters, "username") ?? throw DebugApiException.InvalidArgument("Missing 'username'."),
                        cancellationToken)
                },
                "sync.package.export" => await sync.ExportPackageAsync(
                    DebugParams.GetString(parameters, "username") ?? throw DebugApiException.InvalidArgument("Missing 'username'."),
                    DebugParams.GetString(parameters, "password"),
                    new SyncPackagePresets(
                        DebugParams.GetString(parameters, "musicSyncMode") ?? "server",
                        DebugParams.GetBool(parameters, "novelFollowServer") ?? true),
                    cancellationToken),
                "sync.package.import" => await sync.ImportPackageAsync(
                    DebugParams.GetString(parameters, "text") ?? throw DebugApiException.InvalidArgument("Missing 'text'."),
                    DebugParams.GetBool(parameters, "applyDraft") ?? true,
                    cancellationToken),
                "sync.subdir.migrate" => await sync.MigrateSubdirAsync(
                    DebugParams.GetString(parameters, "newBasePath") ?? throw DebugApiException.InvalidArgument("Missing 'newBasePath'."),
                    cancellationToken),
                "sync.handoff.probe" => await HandleSyncHandoffProbeDebugAsync(sync, cancellationToken),
                "sync.music_cookies.get" => await sync.GetSharedMusicCookiesAsync(cancellationToken),
                _ => throw DebugApiException.InvalidArgument($"Unsupported sync debug action '{action}'.")
            };
        }
        catch (BridgeException error)
        {
            throw DebugApiException.InvalidState($"Sync RPC failed: {error.Code}");
        }
    }

    private async Task<object> HandleSyncHandoffProbeDebugAsync(IDesktopSyncService sync, CancellationToken cancellationToken)
    {
        bool eligible = shell.IsMusicHandoffSurfaceEligible();
        if (!eligible)
            return new { eligibleSurface = false, prompt = (MusicHandoffPromptInfo?)null };

        // Consume-once: probe and consume only when on an eligible visible 5-page surface.
        var prompt = await sync.ProbeMusicHandoffAsync(consume: true, cancellationToken);
        return new { eligibleSurface = true, prompt };
    }
}
