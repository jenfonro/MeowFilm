namespace MeowFilm.Desktop;

// Settings-specific coordination is kept in a partial to isolate on-demand view mounting.
internal sealed partial class ShellModuleCoordinator
{
    private void MountSettingsView(ModuleSession session)
    {
        if (!session.IsSettingsOpen || IsGeneralSettingsOpen) return;
        RefreshSuppliedViews(session);
    }
}
