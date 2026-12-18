using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;

namespace MeowFilm.Desktop;

/// <summary>
/// Windows UI boundary. Publish collections and view changes on the UI dispatcher.
/// Views remain capability-owned; cancellation must fence late business/view mutations.
/// The App shutdown callback owns disposal, not ShellWindow.
/// </summary>
public interface IDesktopModule : INotifyPropertyChanged, IAsyncDisposable
{
    string Id { get; }
    string Title { get; }
    string Version { get; }
    ObservableCollection<NavigationItem> Navigation { get; }
    FrameworkElement View { get; }
    FrameworkElement SettingsView { get; }
    FrameworkElement? PlayerView { get; }
    Task InitializeAsync(CancellationToken cancellationToken);
    Task NavigateAsync(string route, CancellationToken cancellationToken);
    Task SearchAsync(string query, CancellationToken cancellationToken);
    // Capture the successful operation's opaque location, including owner-specific search origin.
    string CaptureNavigationLocation();
    // Only the owner interprets locations and validates stale/retired state.
    Task RestoreNavigationAsync(string location, CancellationToken cancellationToken);
    // Called when shell navigation genuinely leaves this module's content (another module or public page),
    // never for temporary settings overlays or window minimization.
    Task LeaveNavigationAsync() => Task.CompletedTask;
    // Only fixed, user-facing business errors; never return the raw exception message.
    string OperationErrorText(Exception error) => "暂时无法完成操作";
    // Normal process shutdown drains module durability while shared stores remain open.
    Task PrepareShutdownAsync() => Task.CompletedTask;
}

/// <summary>UI-dispatcher snapshot of opaque locations still reachable through shell navigation.
/// The owner also retains its currently selected resource and decides how to release unreachable state.</summary>
public interface IDesktopNavigationRetention
{
    void RetainNavigationLocations(IReadOnlySet<string> locations);
}
