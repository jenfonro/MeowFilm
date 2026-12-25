using System.Buffers.Binary;
using System.Text;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

/// <summary>Bounded header-only probe over a single HTTP range slice. No decoder, no output.</summary>
public sealed record AudioHeaderProbeResult(AudioStreamInfo Stream, long? TotalBytes, double? DurationSeconds, bool DurationEstimated);

/// <summary>
/// Pure managed container-header parsing (ID3v2 / FLAC / MP3 / WAV / MP4 / OGG / ADTS). The probe reads at most
/// two bounded range slices (128 KiB each) so a resolved candidate can confirm its real quality before playback.
/// </summary>
public static class NativeAudioHeaderProbe
{
    private const int SliceBytes = 131072;
    private static readonly TimeSpan ProbeTimeout = TimeSpan.FromSeconds(5);
    private static readonly int[] Mpeg1Layer1Bitrates = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0];
    private static readonly int[] Mpeg1Layer2Bitrates = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0];
    private static readonly int[] Mpeg1Layer3Bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0];
    private static readonly int[] Mpeg2Layer1Bitrates = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0];
    private static readonly int[] Mpeg2Layer23Bitrates = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0];
    private static readonly int[] Mpeg1SampleRates = [44100, 48000, 32000];
    private static readonly int[] Mpeg2SampleRates = [22050, 24000, 16000];
    private static readonly int[] Mpeg25SampleRates = [11025, 12000, 8000];
    private static readonly int[] AdtsSampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];

    private readonly record struct Parsed(AudioStreamInfo Stream, long? TotalBytes, double? DurationSeconds, bool DurationEstimated, long? NextOffset = null, bool ExpectMp4Moov = false);
    private readonly record struct Mp3Frame(int Version, int Layer, int Bitrate, int SampleRate, int Channels, int FrameLength, int SamplesPerFrame, int SideInfoSize);
    private readonly record struct Mp4Audio(string Codec, bool Lossless, int SampleRate, int BitDepth, int Channels, long Bitrate);

    public static async Task<AudioHeaderProbeResult> ProbeAsync(Uri uri, IReadOnlyDictionary<string, string>? headers, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (IsPlaylist(uri)) return new(AudioStreamInfo.Empty, null, null, false);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(ProbeTimeout);
        var first = await NativeHttpMediaTransfer.ReadRangeSliceAsync(uri, headers, 0, SliceBytes, ProbeTimeout, deadline.Token).ConfigureAwait(false);
        var parsed = Parse(first.Bytes, first.TotalLength, 0);
        if (parsed.NextOffset is { } nextOffset)
        {
            deadline.Token.ThrowIfCancellationRequested();
            var second = await NativeHttpMediaTransfer.ReadRangeSliceAsync(uri, headers, nextOffset, SliceBytes, ProbeTimeout, deadline.Token).ConfigureAwait(false);
            parsed = parsed.ExpectMp4Moov
                ? ParseMp4(second.Bytes, second.TotalLength ?? first.TotalLength, nextOffset)
                : Parse(second.Bytes, second.TotalLength ?? first.TotalLength, nextOffset);
        }
        return new(parsed.Stream, parsed.TotalBytes, parsed.DurationSeconds, parsed.DurationEstimated);
    }

    private static bool IsPlaylist(Uri uri)
    {
        string path = uri.AbsolutePath;
        return path.EndsWith(".m3u", StringComparison.OrdinalIgnoreCase) || path.EndsWith(".m3u8", StringComparison.OrdinalIgnoreCase);
    }

    private static Parsed Parse(byte[] bytes, long? totalLength, long baseOffset)
    {
        var span = bytes.AsSpan();
        int offset = 0;
        for (int tag = 0; tag < 8; tag++)
        {
            if (!TryReadId3v2(span, offset, out int tagEnd)) break;
            if (tagEnd <= 0 || tagEnd > span.Length) return new(AudioStreamInfo.Empty, totalLength, null, false, baseOffset + Math.Max(tagEnd, 0));
            offset = tagEnd;
        }
        var payload = span[offset..];
        if (payload.Length == 0) return Empty(totalLength);
        if (payload.StartsWith("fLaC"u8)) return ParseFlac(payload, totalLength);
        if (payload.Length >= 12 && payload.StartsWith("RIFF"u8) && payload.Slice(8, 4).SequenceEqual("WAVE"u8)) return ParseWav(payload, totalLength);
        if (payload.Length >= 12 && payload.Slice(4, 4).SequenceEqual("ftyp"u8)) return ParseMp4(payload, totalLength, baseOffset + offset);
        if (payload.StartsWith("OggS"u8)) return ParseOgg(payload, totalLength);
        if (LooksLikeAdts(payload) && ParseAdts(payload, totalLength) is { } adts) return adts;
        if (ParseMp3(payload, totalLength) is { } mp3) return mp3;
        return Empty(totalLength);
    }

    private static long EstimateBitrate(long bytes, double seconds)
    {
        double value = Math.Round(bytes * 8.0 / seconds);
        return double.IsFinite(value) && value > 0 && value < long.MaxValue ? (long)value : 0;
    }

    private static Parsed Empty(long? totalLength) => new(AudioStreamInfo.Empty, totalLength, null, false);

    private static bool TryReadId3v2(ReadOnlySpan<byte> data, int offset, out int end)
    {
        end = 0;
        if (data.Length - offset < 10 || !data.Slice(offset, 3).SequenceEqual("ID3"u8)) return false;
        int flags = data[offset + 5];
        int size = (data[offset + 6] & 0x7F) << 21 | (data[offset + 7] & 0x7F) << 14 | (data[offset + 8] & 0x7F) << 7 | (data[offset + 9] & 0x7F);
        long total = 10L + size + ((flags & 0x10) != 0 ? 10 : 0);
        if (total > int.MaxValue - offset) return false;
        end = offset + (int)total;
        return true;
    }

    private static Parsed ParseFlac(ReadOnlySpan<byte> data, long? totalLength)
    {
        int pos = 4;
        while (pos + 4 <= data.Length)
        {
            byte header = data[pos];
            bool last = (header & 0x80) != 0;
            int type = header & 0x7F;
            int length = (data[pos + 1] << 16) | (data[pos + 2] << 8) | data[pos + 3];
            pos += 4;
            if (length < 0 || pos + length > data.Length) break;
            if (type == 0 && length >= 34)
            {
                var p = data.Slice(pos, 34);
                int sampleRate = (p[10] << 12) | (p[11] << 4) | (p[12] >> 4);
                int channels = ((p[12] >> 1) & 7) + 1;
                int bitDepth = (((p[12] & 1) << 4) | (p[13] >> 4)) + 1;
                long totalSamples = ((long)(p[13] & 0x0F) << 32) | ((long)p[14] << 24) | ((long)p[15] << 16) | ((long)p[16] << 8) | p[17];
                double? duration = sampleRate > 0 && totalSamples > 0 ? (double)totalSamples / sampleRate : null;
                long bitrate = totalLength is > 0 && duration is > 0 ? EstimateBitrate(totalLength.Value, duration.Value) : 0;
                var stream = new AudioStreamInfo("flac", true, sampleRate, bitDepth, channels, bitrate);
                return new(stream, totalLength, duration, false);
            }
            if (last) break;
            pos += length;
        }
        return Empty(totalLength);
    }

    private static Parsed ParseWav(ReadOnlySpan<byte> data, long? totalLength)
    {
        int pos = 12;
        int format = 0, channels = 0, sampleRate = 0, byteRate = 0, bitDepth = 0;
        long dataBytes = -1;
        while (pos + 8 <= data.Length)
        {
            var id = data.Slice(pos, 4);
            uint size = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos + 4, 4));
            int body = pos + 8;
            if (id.SequenceEqual("fmt "u8) && size >= 16 && body + 16 <= data.Length)
            {
                format = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(body, 2));
                channels = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(body + 2, 2));
                sampleRate = BinaryPrimitives.ReadInt32LittleEndian(data.Slice(body + 4, 4));
                byteRate = BinaryPrimitives.ReadInt32LittleEndian(data.Slice(body + 8, 4));
                bitDepth = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(body + 14, 2));
                if (format == 0xFFFE && size >= 40 && body + 40 <= data.Length)
                {
                    bitDepth = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(body + 18, 2));
                    format = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(body + 24, 2));
                }
            }
            else if (id.SequenceEqual("data"u8))
            {
                dataBytes = size;
                break;
            }
            long next = (long)body + size + (size & 1);
            if (next > data.Length) break;
            pos = (int)next;
        }
        if (sampleRate <= 0 || channels <= 0) return Empty(totalLength);
        double? duration = dataBytes > 0 && byteRate > 0 ? (double)dataBytes / byteRate : null;
        long bitrate = byteRate > 0 ? byteRate * 8L : totalLength is > 0 && duration is > 0 ? EstimateBitrate(totalLength.Value, duration.Value) : 0;
        string codec = format == 3 ? "pcm_float" : "pcm";
        var stream = new AudioStreamInfo(codec, true, sampleRate, bitDepth > 0 ? bitDepth : 16, channels, bitrate);
        return new(stream, totalLength, duration, false);
    }

    private static Parsed ParseMp4(ReadOnlySpan<byte> data, long? totalLength, long absoluteOffset)
    {
        long position = 0;
        int index = 0;
        while (index + 8 <= data.Length)
        {
            long size = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(index, 4));
            var type = Encoding.ASCII.GetString(data.Slice(index + 4, 4));
            int header = 8;
            if (size == 1)
            {
                if (index + 16 > data.Length) break;
                ulong extendedSize = BinaryPrimitives.ReadUInt64BigEndian(data.Slice(index + 8, 8));
                if (extendedSize > long.MaxValue) return Empty(totalLength);
                size = (long)extendedSize;
                header = 16;
            }
            else if (size == 0) size = data.Length - index;
            if (size < header) break;
            if (type == "moov")
            {
                int length = (int)Math.Min(size - header, data.Length - index - header);
                if (TryParseMoov(data.Slice(index + header, length), totalLength, out var result)) return result;
                return Empty(totalLength);
            }
            if (type == "mdat" && position + size > data.Length)
                return new(AudioStreamInfo.Empty, totalLength, null, false, checked(absoluteOffset + position + size), ExpectMp4Moov: true);
            if (position + size > data.Length) break;
            index += (int)size; position += size;
        }
        return Empty(totalLength);
    }

    private static bool TryParseMoov(ReadOnlySpan<byte> moov, long? totalLength, out Parsed result)
    {
        result = default;
        int index = 0;
        while (TryNextBox(moov, ref index, out var type, out int start, out int length))
        {
            if (type != "trak") continue;
            if (!TryParseTrak(moov.Slice(start, length), out var audio, out double? seconds)) continue;
            long bitrate = audio.Bitrate > 0 ? audio.Bitrate
                : totalLength is > 0 && seconds is > 0 ? EstimateBitrate(totalLength.Value, seconds.Value) : 0;
            var stream = new AudioStreamInfo(audio.Codec, audio.Lossless, audio.SampleRate, audio.BitDepth, audio.Channels, bitrate);
            result = new(stream, totalLength, seconds, false);
            return true;
        }
        return false;
    }

    private static bool TryParseTrak(ReadOnlySpan<byte> trak, out Mp4Audio audio, out double? seconds)
    {
        audio = default; seconds = null;
        if (!TryGetChild(trak, "mdia", out var mdia)) return false;
        if (!TryGetChild(mdia, "hdlr", out var hdlr) || hdlr.Length < 12 || !hdlr.Slice(8, 4).SequenceEqual("soun"u8)) return false;
        if (!TryGetChild(mdia, "mdhd", out var mdhd)) return false;
        TryReadMdhd(mdhd, out uint timescale, out ulong duration);
        if (timescale <= 0 || duration <= 0) return false;
        if (!TryGetChild(mdia, "minf", out var minf) || !TryGetChild(minf, "stbl", out var stbl) ||
            !TryGetChild(stbl, "stsd", out var stsd)) return false;
        if (!TryReadStsd(stsd, out string codec, out bool lossless, out int sampleRate, out int channels, out int bitDepth, out long bitrate)) return false;
        seconds = (double)duration / timescale;
        audio = new Mp4Audio(codec, lossless, sampleRate, bitDepth, channels, bitrate);
        return true;
    }

    private static void TryReadMdhd(ReadOnlySpan<byte> mdhd, out uint timescale, out ulong duration)
    {
        timescale = 0; duration = 0;
        if (mdhd.Length < 20) return;
        int version = mdhd[0];
        if (version == 1)
        {
            if (mdhd.Length < 32) return;
            timescale = BinaryPrimitives.ReadUInt32BigEndian(mdhd.Slice(20, 4));
            duration = BinaryPrimitives.ReadUInt64BigEndian(mdhd.Slice(24, 8));
        }
        else
        {
            timescale = BinaryPrimitives.ReadUInt32BigEndian(mdhd.Slice(12, 4));
            duration = BinaryPrimitives.ReadUInt32BigEndian(mdhd.Slice(16, 4));
        }
    }

    private static bool TryReadStsd(ReadOnlySpan<byte> stsd, out string codec, out bool lossless,
        out int sampleRate, out int channels, out int bitDepth, out long bitrate)
    {
        codec = ""; lossless = false; sampleRate = 0; channels = 0; bitDepth = 0; bitrate = 0;
        if (stsd.Length < 8) return false;
        int index = 8;
        if (!TryNextBox(stsd, ref index, out var format, out int start, out int length)) return false;
        var body = stsd.Slice(start, length);
        if (body.Length < 28) return false;
        channels = BinaryPrimitives.ReadUInt16BigEndian(body.Slice(16, 2));
        bitDepth = BinaryPrimitives.ReadUInt16BigEndian(body.Slice(18, 2));
        sampleRate = (int)(BinaryPrimitives.ReadUInt32BigEndian(body.Slice(24, 4)) >> 16);
        string normalized = format switch { "mp4a" => "aac", "alac" => "alac", "fLaC" => "flac", "ac-3" => "ac3", "ec-3" => "eac3", "Opus" => "opus", _ => format.ToLowerInvariant() };
        bool alac = format == "alac";
        bool flac = format == "fLaC";
        int child = 28;
        while (TryNextBox(body, ref child, out var type, out int cstart, out int clength))
        {
            var childBody = body.Slice(cstart, clength);
            if (type == "btrt" && childBody.Length >= 12)
                bitrate = BinaryPrimitives.ReadUInt32BigEndian(childBody.Slice(8, 4));
            else if (type == "alac" && childBody.Length >= 28)
            {
                alac = true;
                bitDepth = childBody[9];
                channels = childBody[13];
                long alacBitrate = BinaryPrimitives.ReadUInt32BigEndian(childBody.Slice(20, 4));
                if (alacBitrate > 0) bitrate = alacBitrate;
                uint alacRate = BinaryPrimitives.ReadUInt32BigEndian(childBody.Slice(24, 4));
                if (alacRate > int.MaxValue) return false;
                if (alacRate > 0) sampleRate = (int)alacRate;
            }
            else if (type == "esds")
            {
                if (TryReadEsds(childBody, out long esdsBitrate, out int esdsChannels))
                {
                    if (esdsBitrate > 0) bitrate = esdsBitrate;
                    if (esdsChannels > 0 && channels == 0) channels = esdsChannels;
                }
            }
            else if (type == "wave")
            {
                int nested = 0;
                while (TryNextBox(childBody, ref nested, out var ntype, out int nstart, out int nlength))
                {
                    if (ntype != "esds") continue;
                    if (TryReadEsds(childBody.Slice(nstart, nlength), out long esdsBitrate, out int esdsChannels))
                    {
                        if (esdsBitrate > 0) bitrate = esdsBitrate;
                        if (esdsChannels > 0 && channels == 0) channels = esdsChannels;
                    }
                }
            }
        }
        codec = normalized;
        lossless = alac || flac;
        if (bitDepth <= 0 && !lossless) bitDepth = 16;
        return sampleRate > 0;
    }

    private static bool TryReadEsds(ReadOnlySpan<byte> esds, out long bitrate, out int channels)
    {
        bitrate = 0; channels = 0;
        if (esds.Length < 5) return false;
        int p = 4;
        while (p < esds.Length)
        {
            int tag = esds[p++];
            int length = ReadDescriptorLength(esds, ref p);
            if (p + length > esds.Length) length = esds.Length - p;
            if (tag == 0x03)
            {
                if (p + 3 > esds.Length) break;
                int flags = esds[p + 2];
                int skip = 3;
                if ((flags & 0x80) != 0) skip += 2;
                if ((flags & 0x40) != 0 && p + skip < esds.Length) skip += 1 + esds[p + skip];
                if ((flags & 0x20) != 0) skip += 2;
                p += Math.Min(skip, length);
                continue;
            }
            if (tag == 0x04)
            {
                if (length >= 13)
                    bitrate = BinaryPrimitives.ReadUInt32BigEndian(esds.Slice(p + 9, 4));
                p += length;
                continue;
            }
            if (tag == 0x05)
            {
                if (length >= 2) channels = ((esds[p] & 1) << 2) | ((esds[p + 1] >> 6) & 3);
                p += length;
                continue;
            }
            p += length;
        }
        return bitrate > 0 || channels > 0;
    }

    private static int ReadDescriptorLength(ReadOnlySpan<byte> data, ref int p)
    {
        int length = 0;
        for (int i = 0; i < 4 && p < data.Length; i++)
        {
            int b = data[p++];
            length = (length << 7) | (b & 0x7F);
            if ((b & 0x80) == 0) break;
        }
        return length;
    }

    private static Parsed ParseOgg(ReadOnlySpan<byte> data, long? totalLength)
    {
        if (data.Length < 28) return Empty(totalLength);
        int header = 27 + data[26];
        if (header + 8 > data.Length) return Empty(totalLength);
        var packet = data[header..];
        if (packet.Length >= 30 && packet[0] == 0x01 && packet.Slice(1, 6).SequenceEqual("vorbis"u8))
        {
            int channels = packet[11];
            int sampleRate = BinaryPrimitives.ReadInt32LittleEndian(packet.Slice(12, 4));
            int nominal = BinaryPrimitives.ReadInt32LittleEndian(packet.Slice(20, 4));
            double? duration = nominal > 0 && totalLength is > 0 ? totalLength.Value * 8.0 / nominal : null;
            var stream = new AudioStreamInfo("vorbis", false, sampleRate, 0, channels, Math.Max(nominal, 0));
            return new(stream, totalLength, duration, true);
        }
        if (packet.Length >= 19 && packet.StartsWith("OpusHead"u8))
        {
            int channels = packet[9];
            var stream = new AudioStreamInfo("opus", false, 48000, 0, channels, 0);
            return new(stream, totalLength, null, false);
        }
        return Empty(totalLength);
    }

    private static bool LooksLikeAdts(ReadOnlySpan<byte> data) =>
        data.Length >= 7 && data[0] == 0xFF && (data[1] & 0xF6) == 0xF0;

    private static Parsed? ParseAdts(ReadOnlySpan<byte> data, long? totalLength)
    {
        int sampleRateIndex = (data[2] >> 2) & 0x0F;
        if (sampleRateIndex >= AdtsSampleRates.Length) return null;
        int sampleRate = AdtsSampleRates[sampleRateIndex];
        int channels = ((data[2] & 1) << 2) | ((data[3] >> 6) & 3);
        int frameLength = ((data[3] & 3) << 11) | (data[4] << 3) | (data[5] >> 5);
        int blocks = (data[6] & 3) + 1;
        if (frameLength < 7) return null;
        long bitrate = (long)Math.Round(frameLength * 8.0 * sampleRate / (1024.0 * blocks));
        if (bitrate <= 0) return null;
        double? duration = totalLength is > 0 ? totalLength.Value * 8.0 / bitrate : null;
        var stream = new AudioStreamInfo("aac", false, sampleRate, 0, channels, bitrate);
        return new(stream, totalLength, duration, true);
    }

    private static Parsed? ParseMp3(ReadOnlySpan<byte> data, long? totalLength)
    {
        int scan = Math.Min(data.Length, 8192);
        for (int i = 0; i + 4 <= scan; i++)
        {
            if (!TryReadMp3Frame(data[i..], out var frame)) continue;
            if (frame.FrameLength <= 0 || i + frame.FrameLength > data.Length) continue;
            if (!Mp3FrameChainMatches(data, i, frame)) continue;
            return BuildMp3(data, i, frame, totalLength);
        }
        return null;
    }

    private static bool Mp3FrameChainMatches(ReadOnlySpan<byte> data, int index, Mp3Frame frame)
    {
        int next = index + frame.FrameLength;
        if (next + 4 > data.Length) return true;
        return TryReadMp3Frame(data[next..], out var following) &&
            following.Version == frame.Version && following.Layer == frame.Layer && following.SampleRate == frame.SampleRate;
    }

    private static bool TryReadMp3Frame(ReadOnlySpan<byte> data, out Mp3Frame frame)
    {
        frame = default;
        if (data.Length < 4) return false;
        if (data[0] != 0xFF || (data[1] & 0xE0) != 0xE0) return false;
        int versionBits = (data[1] >> 3) & 3;
        int layerBits = (data[1] >> 1) & 3;
        if (versionBits == 1 || layerBits == 0) return false;
        int version = versionBits == 3 ? 1 : versionBits == 2 ? 2 : 25;
        int layer = 4 - layerBits;
        int bitrateIndex = (data[2] >> 4) & 0x0F;
        int sampleRateIndex = (data[2] >> 2) & 3;
        int padding = (data[2] >> 1) & 1;
        if (bitrateIndex is 0 or 15 || sampleRateIndex == 3) return false;
        int[] rates = version == 1 ? Mpeg1SampleRates : version == 2 ? Mpeg2SampleRates : Mpeg25SampleRates;
        int sampleRate = rates[sampleRateIndex];
        int[] table = version == 1
            ? layer == 1 ? Mpeg1Layer1Bitrates : layer == 2 ? Mpeg1Layer2Bitrates : Mpeg1Layer3Bitrates
            : layer == 1 ? Mpeg2Layer1Bitrates : Mpeg2Layer23Bitrates;
        int bitrate = table[bitrateIndex] * 1000;
        if (bitrate <= 0) return false;
        int samplesPerFrame = layer == 1 ? 384 : layer == 2 ? 1152 : version == 1 ? 1152 : 576;
        int frameLength = layer == 1
            ? ((12 * bitrate / sampleRate) + padding) * 4
            : (version == 1 ? 144 : layer == 2 ? 144 : 72) * bitrate / sampleRate + padding;
        if (frameLength < 4) return false;
        int channelMode = (data[3] >> 6) & 3;
        int channels = channelMode == 3 ? 1 : 2;
        int sideInfo = version == 1 ? (channels == 1 ? 17 : 32) : channels == 1 ? 9 : 17;
        frame = new Mp3Frame(version, layer, bitrate, sampleRate, channels, frameLength, samplesPerFrame, sideInfo);
        return true;
    }

    private static Parsed BuildMp3(ReadOnlySpan<byte> data, int index, Mp3Frame frame, long? totalLength)
    {
        long bitrate = frame.Bitrate;
        double? duration = null;
        bool estimated = true;
        int xing = index + 4 + frame.SideInfoSize;
        if (xing + 8 <= data.Length && (data.Slice(xing, 4).SequenceEqual("Xing"u8) || data.Slice(xing, 4).SequenceEqual("Info"u8)))
        {
            uint flags = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(xing + 4, 4));
            int p = xing + 8;
            uint frames = 0;
            long bytes = 0;
            if ((flags & 1) != 0 && p + 4 <= data.Length) { frames = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(p, 4)); p += 4; }
            if ((flags & 2) != 0 && p + 4 <= data.Length) { bytes = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(p, 4)); p += 4; }
            if (frames > 0)
            {
                duration = frames * (double)frame.SamplesPerFrame / frame.SampleRate;
                if (bytes > 0 && duration > 0) bitrate = (long)Math.Round(bytes * 8.0 / duration.Value);
                estimated = false;
            }
        }
        int vbri = index + 36;
        if (duration is null && vbri + 26 <= data.Length && data.Slice(vbri, 4).SequenceEqual("VBRI"u8))
        {
            long bytes = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(vbri + 10, 4));
            uint frames = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(vbri + 14, 4));
            if (frames > 0)
            {
                duration = frames * (double)frame.SamplesPerFrame / frame.SampleRate;
                if (bytes > 0 && duration > 0) bitrate = (long)Math.Round(bytes * 8.0 / duration.Value);
                estimated = false;
            }
        }
        if (duration is null)
        {
            int pos = index;
            int count = 0;
            long sum = 0;
            bool constant = true;
            int first = frame.Bitrate;
            while (pos + 4 <= data.Length && count < 64)
            {
                if (!TryReadMp3Frame(data[pos..], out var current) || current.FrameLength <= 0 || pos + current.FrameLength > data.Length) break;
                if (current.Bitrate != first) constant = false;
                sum += current.Bitrate;
                pos += current.FrameLength;
                count++;
            }
            if (count >= 3)
            {
                double average = (double)sum / count;
                bitrate = constant ? first : (long)Math.Round(average);
                duration = totalLength is > 0 && average > 0
                    ? totalLength.Value * 8.0 / average
                    : count * (double)frame.SamplesPerFrame / frame.SampleRate;
            }
            else if (totalLength is > 0 && bitrate > 0)
                duration = totalLength.Value * 8.0 / bitrate;
            estimated = true;
        }
        var stream = new AudioStreamInfo("mp3", false, frame.SampleRate, 0, frame.Channels, bitrate);
        return new(stream, totalLength, duration, estimated);
    }

    private static bool TryNextBox(ReadOnlySpan<byte> data, ref int index, out string type, out int payloadStart, out int payloadLength)
    {
        type = ""; payloadStart = 0; payloadLength = 0;
        if (index + 8 > data.Length) return false;
        long size = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(index, 4));
        type = Encoding.ASCII.GetString(data.Slice(index + 4, 4));
        int header = 8;
        if (size == 1)
        {
            if (index + 16 > data.Length) { index = data.Length; return false; }
            ulong extendedSize = BinaryPrimitives.ReadUInt64BigEndian(data.Slice(index + 8, 8));
            if (extendedSize > long.MaxValue) { index = data.Length; return false; }
            size = (long)extendedSize;
            header = 16;
        }
        else if (size == 0) size = data.Length - index;
        if (size < header || index + size > data.Length) { index = data.Length; return false; }
        payloadStart = index + header;
        payloadLength = (int)(size - header);
        index += (int)size;
        return true;
    }

    private static bool TryGetChild(ReadOnlySpan<byte> container, string wanted, out ReadOnlySpan<byte> payload)
    {
        int index = 0;
        while (TryNextBox(container, ref index, out var type, out int start, out int length))
        {
            if (type != wanted) continue;
            payload = container.Slice(start, length);
            return true;
        }
        payload = default;
        return false;
    }
}
