using System.IO;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

/// <summary>
/// On-demand silent local-file validation. No system media session, network input, audible output
/// or persistent player. Decodes raw frames to EOF with zero intermediate PCM buffer allocation.
/// </summary>
public static class NativeAudioCacheProbe
{
    public static async Task<AudioProbeResult> ValidateAsync(string file, double expectedDuration, CancellationToken token)
    {
        if (!double.IsFinite(expectedDuration) || expectedDuration < 0)
            throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(10));
        var decoder = await AudioDecoder.OpenAsync(
            new Uri(Path.GetFullPath(file)),
            new Dictionary<string, string>(),
            deadline.Token,
            prime: false).ConfigureAwait(false);
        return await Task.Run(() =>
        {
            using (decoder)
            {
                double duration = decoder.DurationSeconds;
                if (!double.IsFinite(duration) || duration <= 0 ||
                    (expectedDuration > 0 && Math.Abs(duration - expectedDuration) > 10))
                    throw new PlaybackException(PlaybackError.ReadFailed);
                decoder.SeekRawForProbe(Math.Max(0, duration - 0.5), deadline.Token);
                long decodedFrames = decoder.DecodeRawFramesToEof(deadline.Token);
                deadline.Token.ThrowIfCancellationRequested();
                if (decodedFrames <= 0) throw new PlaybackException(PlaybackError.ReadFailed);
                return new AudioProbeResult(duration, decoder.StreamInfo);
            }
        }, deadline.Token).ConfigureAwait(false);
    }
}
