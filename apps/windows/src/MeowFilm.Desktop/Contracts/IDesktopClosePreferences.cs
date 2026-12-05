using System.ComponentModel;

namespace MeowFilm.Desktop;

public enum WindowCloseBehavior { Ask, MinimizeToTray, Exit }

public interface IDesktopClosePreferences : INotifyPropertyChanged
{
    WindowCloseBehavior Behavior { get; }
    bool CanEdit { get; }
    bool HasLoadError { get; }
    Task LoadAsync();
    Task SaveAsync(WindowCloseBehavior behavior);
}
