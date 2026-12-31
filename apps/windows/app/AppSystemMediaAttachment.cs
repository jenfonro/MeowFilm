using System.ComponentModel;
using MeowFilm.Audio;
using MeowFilm.Threading;
using MeowFilm.Capabilities;
using MeowFilm.Desktop;
using MeowFilm.Media;
using MeowFilm.SystemMedia;

// The App's typed projection retains the real Film owner, including external output.
internal sealed class AppSystemMediaAttachment : IAsyncDisposable
{
    private readonly AppSystemPlayback source;
    private readonly SystemMediaWindowAttachment session;

    internal AppSystemMediaAttachment(DesktopWindow window, NativeAudioPlayback music, MusicPlaybackCoordinator musicPlayback, FilmPlayback video, FilmCapability film,
        AppPlaybackCoordinator coordinator, SystemPlaybackOwner[] owners, OwnerDispatcher dispatcher, Func<Task> stopMusic, bool enabled = true)
    {
        var backend = new WindowsSystemMediaBackend(window);
        source = new(new AudioSource(music, musicPlayback, stopMusic), video, film, coordinator);
        try { source.Attach(); }
        catch { source.Dispose(); backend.Dispose(); throw; }
        try { session = new(window, source, backend, owners, dispatcher, enabled); }
        catch { source.Dispose(); backend.Dispose(); throw; }
    }

    public void SetEnabled(bool enabled) => session.SetEnabled(enabled);

    public async ValueTask DisposeAsync()
    {
        try { await session.DisposeAsync(); }
        finally { source.Dispose(); }
    }

    private sealed class AppSystemPlayback(ISystemPlayback music, FilmPlayback video, FilmCapability film,
        AppPlaybackCoordinator coordinator) : ISystemPlayback, IDisposable
    {
        private bool FilmSelected => coordinator.ActiveOwner == "film";
        public SystemPlaybackState State
        {
            get
            {
                if (!FilmSelected) return music.State;
                var media = film.PlaybackSession.PlaybackMedia;
                double rate = video.HasOutput ? video.Rate : 1.0;
                return video.Identity == media.Identity
                    ? new("film", media.Identity, media.Title, media.HasMedia, media.IsPlaying,
                        media.Position, media.Duration, Kind: SystemPlaybackKind.Video,
                        CanSeek: media.HasMedia && video.CanSeek, PlaybackRate: rate)
                    : new("film", video.Identity, "", video.HasOutput,
                        video.HasOutput && !video.IsPaused, video.PositionSeconds, video.DurationSeconds,
                        Kind: SystemPlaybackKind.Video, CanSeek: video.HasOutput && video.CanSeek, PlaybackRate: rate);
            }
        }
        public event PropertyChangedEventHandler? PropertyChanged;
        internal void Attach()
        {
            music.PropertyChanged += Changed;
            video.StateChanged += VideoStateChanged;
            film.PlaybackSession.PropertyChanged += FilmChanged;
            coordinator.ActiveOwnerChanged += OwnerChanged;
        }
        private void Changed(object? sender, PropertyChangedEventArgs args) => PropertyChanged?.Invoke(this, args);
        private void VideoStateChanged(object? sender, EventArgs args) => PropertyChanged?.Invoke(this, new(nameof(State)));
        private void OwnerChanged(object? sender, EventArgs args) => PropertyChanged?.Invoke(this, new(nameof(State)));
        private void FilmChanged(object? sender, PropertyChangedEventArgs args)
        {
            if (args.PropertyName == nameof(FilmPlaybackSession.PlaybackMedia)) Changed(sender, args);
        }
        public Task PlayAsync() => FilmSelected ? film.PlaybackSession.ResumePlaybackAsync() : music.PlayAsync();
        public Task PauseAsync() => FilmSelected ? film.PlaybackSession.PausePlaybackAsync() : music.PauseAsync();
        public Task StopAsync() => FilmSelected ? film.PlaybackSession.StopPlaybackAsync() : music.StopAsync();
        public Task SeekAsync(double seconds) => FilmSelected ? film.PlaybackSession.SeekPlaybackAsync(seconds) : music.SeekAsync(seconds);
        public void Dispose()
        {
            music.PropertyChanged -= Changed;
            video.StateChanged -= VideoStateChanged;
            film.PlaybackSession.PropertyChanged -= FilmChanged;
            coordinator.ActiveOwnerChanged -= OwnerChanged;
            if (music is IDisposable disposable) disposable.Dispose();
        }
    }

    private sealed class AudioSource : ISystemPlayback, IDisposable
    {
        private readonly NativeAudioPlayback native;
        private readonly MusicPlaybackCoordinator playback;
        private readonly Func<Task> stopMusic;

        internal AudioSource(NativeAudioPlayback native, MusicPlaybackCoordinator playback, Func<Task> stopMusic)
        {
            this.native = native;
            this.playback = playback;
            this.stopMusic = stopMusic;
            native.StateChanged += OnNativeStateChanged;
            playback.PropertyChanged += ArtworkChanged;
        }

        public SystemPlaybackState State => new(native.HasMedia ? "music" : null,
            native.Identity, native.Title,
            native.HasMedia, native.IsPlaying, native.PositionSeconds, native.DurationSeconds,
            CanSeek: native.CanSeek, PlaybackRate: native.Rate, Artwork: playback.SystemArtwork);
        public event PropertyChangedEventHandler? PropertyChanged;

        private void OnNativeStateChanged(object? sender, EventArgs args) =>
            PropertyChanged?.Invoke(this, new(nameof(State)));

        public Task PlayAsync() => playback.ResumePlaybackAsync();
        public Task PauseAsync() => playback.PausePlaybackAsync();
        public Task StopAsync() => stopMusic();
        public Task SeekAsync(double seconds) => native.SeekAsync(seconds);
        private void ArtworkChanged(object? sender, PropertyChangedEventArgs args)
        {
            if (args.PropertyName is nameof(MusicPlaybackCoordinator.SystemArtwork) or nameof(MusicPlaybackCoordinator.CurrentArtwork))
                PropertyChanged?.Invoke(this, new(nameof(State)));
        }
        public void Dispose()
        {
            native.StateChanged -= OnNativeStateChanged;
            playback.PropertyChanged -= ArtworkChanged;
        }
    }
}
