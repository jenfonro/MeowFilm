using System.ComponentModel;

namespace MeowFilm.Desktop;

public interface IDesktopCachePreferences : INotifyPropertyChanged
{
    int ImageCacheLimitMb { get; }
    bool CanEdit { get; }
    bool HasLoadError { get; }
    Task LoadAsync();
    Task SaveImageCacheLimitAsync(int limitMb);
    Task ClearImageCacheAsync(CancellationToken cancellationToken = default);
}
