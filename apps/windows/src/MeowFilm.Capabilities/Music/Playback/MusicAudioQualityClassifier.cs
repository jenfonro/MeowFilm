using MeowFilm.Audio;
using MeowFilm.Capabilities.PlaybackCache;

namespace MeowFilm.Capabilities;

internal static class MusicAudioQualityClassifier
{
    internal static AudioFileInfoRecord ApplyMeasured(AudioFileInfoRecord receipt, AudioStreamInfo? stream, long? totalBytes, double durationSeconds, string evidence)
    {
        stream ??= AudioStreamInfo.Empty;
        long bitrate = stream.Bitrate > 0 && stream.Bitrate <= int.MaxValue
            ? stream.Bitrate
            : totalBytes is > 0 && double.IsFinite(durationSeconds) && durationSeconds > 0
                ? (long)Math.Clamp(Math.Round(totalBytes.Value * 8.0 / durationSeconds), 0, long.MaxValue)
                : 0;
        var updated = receipt with
        {
            Codec = string.IsNullOrEmpty(stream.Codec) ? receipt.Codec : stream.Codec,
            SampleRate = stream.SampleRate > 0 ? stream.SampleRate : receipt.SampleRate,
            BitDepth = stream.BitDepth > 0 ? stream.BitDepth : receipt.BitDepth,
            Channels = stream.Channels > 0 ? stream.Channels : receipt.Channels,
            Bitrate = bitrate > 0 ? bitrate : receipt.Bitrate
        };
        if (receipt.QualityVerified == true && !string.IsNullOrEmpty(receipt.ActualQuality))
            return updated with
            {
                ActualQuality = receipt.ActualQuality,
                QualityVerified = true,
                QualityEvidence = string.IsNullOrEmpty(receipt.QualityEvidence) ? "official_response" : receipt.QualityEvidence
            };
        if (stream.Lossless && stream.SampleRate is >= 8_000 and <= 384_000 && stream.Channels >= 1)
            return updated with
            {
                ActualQuality = stream.BitDepth > 16 || stream.SampleRate > 48_000 ? "flac24bit" : "flac",
                QualityVerified = true,
                QualityEvidence = evidence
            };
        if (!stream.Lossless && !string.IsNullOrEmpty(stream.Codec) && bitrate > 0)
            return updated with
            {
                ActualQuality = bitrate >= 256_000 ? "320k" : bitrate >= 160_000 ? "192k" : "128k",
                QualityVerified = true,
                QualityEvidence = evidence
            };
        return updated with { QualityVerified = false };
    }
}
