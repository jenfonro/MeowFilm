using System.ComponentModel;
using Microsoft.UI.Xaml;
using MeowFilm.Core;

namespace MeowFilm.Desktop;

/// <summary>App-owned persisted background; the view only edits a draft until confirmation.</summary>
public interface IDesktopAppearance : INotifyPropertyChanged
{
    string ThemeColor { get; }
    bool CanEdit { get; }
    bool HasLoadError { get; }
    Task LoadAsync();
    Task SaveAsync(string color);
}

/// <summary>Capability-owned controls for the three General settings areas, without activating module settings.</summary>
public interface IDesktopGeneralSettingsSource
{
    FrameworkElement? AppearanceSettingsView => null;
    FrameworkElement? CacheSettingsView => null;
}

/// <summary>App-owned plaintext settings import/export coordinator for General → Data Management.</summary>
public readonly record struct SettingsExportOptions(bool IncludePersonalData = true, bool IncludeMusicAccounts = false);

public interface IDesktopDataManagement
{
    bool IsBusy { get; }
    Task<bool> ExportAsync(FrameworkElement owner, SettingsExportOptions options);
    Task<SettingsTransferReceipt?> ImportAsync(FrameworkElement owner);
    Task ExportToFileAsync(string path, SettingsExportOptions options, CancellationToken cancellationToken = default);
    Task<SettingsTransferReceipt> ImportFromFileAsync(string path, CancellationToken cancellationToken = default);
    Task<SettingsTransferReceipt> ImportFromUrlAsync(string url, CancellationToken cancellationToken = default);
}
