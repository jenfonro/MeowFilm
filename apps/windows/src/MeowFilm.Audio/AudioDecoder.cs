using System.Collections.Frozen;
using System.Globalization;
using System.Runtime.InteropServices;
using FFmpeg.AutoGen;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

// The playback owner serializes Read/Seek/Reconfigure/Dispose. Cancel has a separate,
// lock-free path so an owner can abort a blocked AVIO callback before joining it.
internal unsafe sealed class AudioDecoder : IDisposable
{
    private const string Demuxers = "aac,ac3,eac3,aiff,amr,ape,asf,dsf,iff,flac,matroska,mov,mp3,ogg,wav,wv";
    private const string Decoders = "aac,aac_latm,ac3,alac,amrnb,amrwb,ape,dca," +
        "dsd_lsbf,dsd_msbf,dsd_lsbf_planar,dsd_msbf_planar,eac3,flac,mp1float,mp2float,mp3float," +
        "opus,vorbis,wavpack,wmav1,wmav2,wmapro,wmalossless,wmavoice," +
        "pcm_alaw,pcm_mulaw,pcm_u8,pcm_s8,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be," +
        "pcm_s32le,pcm_s32be,pcm_s64le,pcm_s64be,pcm_f32le,pcm_f32be,pcm_f64le,pcm_f64be," +
        "pcm_u16le,pcm_u16be,pcm_u24le,pcm_u24be,pcm_u32le,pcm_u32be," +
        "pcm_s16le_planar,pcm_s24le_planar,pcm_s32le_planar";
    private static readonly FrozenSet<string> DecoderSet = Decoders.Split(',').ToFrozenSet(StringComparer.Ordinal);
    private static readonly AVRational SampleTimeBase = new() { num = 1, den = 48000 };

    private readonly AudioDecoderInput _input;
    private readonly avio_alloc_context_read_packet _read;
    private readonly avio_alloc_context_seek _seek;
    private readonly AVIOInterruptCB_callback _interrupt;
    private readonly AVFormatContext_io_open _rejectOpen;
    private AVIOContext* _avio;
    private AVFormatContext* _format;
    private AVCodecContext* _codec;
    private AVPacket* _packet;
    private AVFrame* _decoded;
    private AVFrame* _converted;
    private AVFrame* _filtered;
    private SwrContext* _resampler;
    private AVFilterGraph* _graph;
    private AVFilterContext* _source;
    private AVFilterContext* _sink;
    private AVChannelLayout _inputLayout;
    private AVRational _streamTimeBase;
    private AVSampleFormat _inputFormat;
    private int _streamIndex, _inputSampleRate;
    private long _startTimestamp, _dropBefore, _convertedPosition, _decodedSourceFrames;
    private bool _positionKnown, _requireTimestamp, _drainSent, _decoderEnded, _resamplerEnded, _filterClosed, _ended;
    private bool _convertedReady, _hasValidFrame;
    private double _lastDecodedEndSeconds = double.NaN;
    private AVFrame* _activeFrame;
    private int _activeFrameOffset, _activeFrameCount, _disposed;
    private string? _error;

    internal int SampleRate => 48000;
    internal int Channels => 2;
    internal double DurationSeconds { get; private set; }
    internal AudioStreamInfo StreamInfo { get; private set; } = AudioStreamInfo.Empty;
    internal double Rate { get; private set; } = 1;
    internal bool CanSeek => _input.CanSeek;
    internal string InputKind => _input.InputKind;
    internal CancellationToken Revoked => _input.Revoked;
    internal string? LastErrorCode => _input.LastErrorCode ?? Volatile.Read(ref _error);

    private AudioDecoder(AudioDecoderInput input)
    {
        _input = input;
        _read = ReadPacket;
        _seek = SeekInput;
        _interrupt = _ => _input.Interrupted ? 1 : 0;
        _rejectOpen = (_, _, _, _, _) =>
        {
            _input.Fail(PlaybackError.ReadFormatUnsupported);
            return -13;
        };
    }

    internal static Dictionary<string, string> ValidateRequest(Uri uri, IEnumerable<KeyValuePair<string, string>>? headers)
    {
        if (uri is null || !uri.IsAbsoluteUri || uri.Scheme is not ("file" or "http" or "https"))
            throw new PlaybackException(PlaybackError.UnsupportedUri);
        if (uri.IsFile)
        {
            if (headers is not null && headers.Any())
                throw new PlaybackException(PlaybackError.UnsupportedHeaders);
            if (uri.Query.Length != 0 || uri.Fragment.Length != 0)
                throw new PlaybackException(PlaybackError.UnsupportedUri);
            return new Dictionary<string, string>();
        }
        return NativeHttpMediaPolicy.ValidateRequest(uri, headers, allowAdaptive: false);
    }

    internal static Task<AudioDecoder> OpenAsync(Uri uri, IEnumerable<KeyValuePair<string, string>>? headers,
        CancellationToken token, bool prime = true) =>
        OpenValidatedAsync(uri, ValidateRequest(uri, headers), token, prime);

    internal static Task<AudioDecoder> OpenValidatedAsync(Uri uri, Dictionary<string, string> validatedHeaders,
        CancellationToken token, bool prime = true)
    {
        return Task.Factory.StartNew(() =>
        {
            token.ThrowIfCancellationRequested();
            AudioDecoderInput input;
            if (uri.IsFile)
            {
                try { input = new AudioDecoderInput(new AudioDecoderFileLease(uri.LocalPath), token); }
                catch (Exception error) when (error is not PlaybackException and not OperationCanceledException)
                { throw new PlaybackException(PlaybackError.OpenFailed); }
            }
            else
            {
                input = new AudioDecoderInput(uri, validatedHeaders, token);
            }
            return OpenOwned(input, token, prime);
        }, CancellationToken.None, uri.IsFile ? TaskCreationOptions.None : TaskCreationOptions.LongRunning, TaskScheduler.Default);
    }

    internal static Task<AudioDecoder> OpenReadAsync(INativeMediaReadLease lease, CancellationToken token)
    {
        if (lease is null)
            return Task.FromException<AudioDecoder>(new PlaybackException(PlaybackError.InvalidReadLease));
        var input = new AudioDecoderInput(lease, token);
        return Task.Factory.StartNew(() => OpenOwned(input, token, prime: true),
            CancellationToken.None, TaskCreationOptions.None, TaskScheduler.Default);
    }

    private static AudioDecoder OpenOwned(AudioDecoderInput input, CancellationToken token, bool prime)
    {
        var decoder = new AudioDecoder(input);
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        using var abort = deadline.Token.Register(decoder.Cancel);
        try
        {
            input.CheckAvailable();
            AudioNativeLibrary.EnsureLoaded();
            input.Open();
            decoder.Initialize();
            if (prime) decoder.Prime();
            abort.Dispose();
            input.CheckAvailable();
            return decoder;
        }
        catch (Exception error)
        {
            string? code = decoder.LastErrorCode;
            decoder.Dispose();
            if (code is not null) throw new PlaybackException(code);
            if (token.IsCancellationRequested) throw new OperationCanceledException(token);
            if (deadline.IsCancellationRequested) throw new PlaybackException(PlaybackError.HttpDeadline);
            if (error is PlaybackException) throw;
            throw new PlaybackException(error is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException
                ? PlaybackError.NativeUnavailable : PlaybackError.OpenFailed);
        }
    }

    private void Initialize()
    {
        _format = ffmpeg.avformat_alloc_context();
        if (_format == null) throw new PlaybackException(PlaybackError.NativeUnavailable);
        byte* buffer = (byte*)ffmpeg.av_malloc(NativeAvioHttpTransport.BufferCapacity);
        if (buffer == null) throw new PlaybackException(PlaybackError.NativeUnavailable);
        _avio = ffmpeg.avio_alloc_context(buffer, NativeAvioHttpTransport.BufferCapacity, 0, null,
            _read, default, _seek);
        if (_avio == null)
        {
            ffmpeg.av_free(buffer);
            throw new PlaybackException(PlaybackError.NativeUnavailable);
        }
        _avio->seekable = _input.CanSeek ? ffmpeg.AVIO_SEEKABLE_NORMAL : 0;
        _format->pb = _avio;
        _format->flags |= ffmpeg.AVFMT_FLAG_CUSTOM_IO;
        _format->interrupt_callback = new() { callback = _interrupt };
        _format->io_open = _rejectOpen;
        _format->probesize = 4 * 1024 * 1024;
        _format->max_analyze_duration = 5 * ffmpeg.AV_TIME_BASE;
        _format->error_recognition = ffmpeg.AV_EF_CRCCHECK | ffmpeg.AV_EF_BITSTREAM |
            ffmpeg.AV_EF_BUFFER | ffmpeg.AV_EF_EXPLODE;
        Check(ffmpeg.av_opt_set(_format, "format_whitelist", Demuxers, 0));
        Check(ffmpeg.av_opt_set(_format, "codec_whitelist", Decoders, 0));
        Check(ffmpeg.av_opt_set(_format, "protocol_whitelist", "none", 0));
        var format = _format;
        int result = ffmpeg.avformat_open_input(&format, "", null, null);
        _format = format;
        Check(result, PlaybackError.ReadFormatUnsupported);
        Check(ffmpeg.avformat_find_stream_info(_format, null), PlaybackError.ReadFormatUnsupported);
        _streamIndex = ffmpeg.av_find_best_stream(_format, AVMediaType.AVMEDIA_TYPE_AUDIO, -1, -1, null, 0);
        Check(_streamIndex, PlaybackError.ReadFormatUnsupported);
        AVStream* stream = _format->streams[_streamIndex];
        AVCodec* codec = ffmpeg.avcodec_find_decoder(stream->codecpar->codec_id);
        if (codec == null || !DecoderSet.Contains(Marshal.PtrToStringUTF8((IntPtr)codec->name) ?? ""))
            throw new PlaybackException(PlaybackError.ReadFormatUnsupported);
        _codec = ffmpeg.avcodec_alloc_context3(codec);
        if (_codec == null) throw new PlaybackException(PlaybackError.NativeUnavailable);
        Check(ffmpeg.avcodec_parameters_to_context(_codec, stream->codecpar));
        _codec->pkt_timebase = stream->time_base;
        _codec->thread_count = 1;
        _codec->err_recognition = _format->error_recognition;
        Check(ffmpeg.avcodec_open2(_codec, codec, null), PlaybackError.ReadFormatUnsupported);
        string codecName = Marshal.PtrToStringUTF8((IntPtr)codec->name) ?? "";
        bool lossless = codecName is "flac" or "alac" or "ape" or "wavpack" or "wmalossless" ||
            codecName.StartsWith("pcm_", StringComparison.Ordinal) || codecName.StartsWith("dsd_", StringComparison.Ordinal);
        int sampleRate = stream->codecpar->sample_rate > 0 ? stream->codecpar->sample_rate : _codec->sample_rate;
        int channels = stream->codecpar->ch_layout.nb_channels > 0 ? stream->codecpar->ch_layout.nb_channels : _codec->ch_layout.nb_channels;
        int bitDepth = stream->codecpar->bits_per_raw_sample > 0 ? stream->codecpar->bits_per_raw_sample : stream->codecpar->bits_per_coded_sample;
        if (bitDepth <= 0 && lossless)
            bitDepth = ffmpeg.av_get_bits_per_sample(stream->codecpar->codec_id);
        if (bitDepth <= 0 && lossless)
            bitDepth = ffmpeg.av_get_bytes_per_sample(_codec->sample_fmt) * 8;
        long bitrate = stream->codecpar->bit_rate > 0 ? stream->codecpar->bit_rate : _format->bit_rate > 0 ? _format->bit_rate : 0;
        StreamInfo = new AudioStreamInfo(codecName, lossless, sampleRate, bitDepth, channels, bitrate);
        _streamTimeBase = stream->time_base;
        if (_streamTimeBase.num <= 0 || _streamTimeBase.den <= 0)
            throw new PlaybackException(PlaybackError.ReadFailed);
        _startTimestamp = stream->start_time != ffmpeg.AV_NOPTS_VALUE ? stream->start_time :
            _format->start_time != ffmpeg.AV_NOPTS_VALUE
                ? ffmpeg.av_rescale_q(_format->start_time, new() { num = 1, den = ffmpeg.AV_TIME_BASE }, _streamTimeBase) : 0;
        double duration = stream->duration != ffmpeg.AV_NOPTS_VALUE && stream->duration > 0
            ? stream->duration * (double)_streamTimeBase.num / _streamTimeBase.den
            : _format->duration > 0 && _format->duration != ffmpeg.AV_NOPTS_VALUE
                ? _format->duration / (double)ffmpeg.AV_TIME_BASE : 0;
        DurationSeconds = double.IsFinite(duration) && duration > 0 ? duration : 0;
        for (uint i = 0; i < _format->nb_streams; i++)
            if (i != _streamIndex) _format->streams[i]->discard = AVDiscard.AVDISCARD_ALL;
        _packet = ffmpeg.av_packet_alloc();
        _decoded = ffmpeg.av_frame_alloc();
        _converted = ffmpeg.av_frame_alloc();
        _filtered = ffmpeg.av_frame_alloc();
        if (_packet == null || _decoded == null || _converted == null || _filtered == null)
            throw new PlaybackException(PlaybackError.NativeUnavailable);
        EnsureFilter();
    }

    internal int Read(Span<float> destination, CancellationToken token = default)
    {
        _input.OperationToken = token;
        try
        {
            CheckAvailable();
            if (!_ended && _avio != null && _avio->error == ffmpeg.AVERROR_EXIT)
            {
                _avio->error = 0;
                _avio->eof_reached = 0;
            }
            int copied = 0;
            while (copied < destination.Length)
            {
                if (_activeFrameCount == 0 && !FillActiveFrame()) break;
                int take = Math.Min(_activeFrameCount, destination.Length - copied);
                var src = new ReadOnlySpan<float>((float*)_activeFrame->data[0] + _activeFrameOffset, take);
                src.CopyTo(destination.Slice(copied, take));
                _activeFrameOffset += take;
                _activeFrameCount -= take;
                copied += take;
                if (_activeFrameCount == 0)
                {
                    ffmpeg.av_frame_unref(_activeFrame);
                    _activeFrame = null;
                }
            }
            CheckAvailable();
            return copied;
        }
        catch (PlaybackException error) { RecordError(error.Code); throw; }
        finally { _input.OperationToken = default; }
    }

    private bool FillActiveFrame()
    {
        if (_graph == null)
        {
            if (_convertedReady)
            {
                _convertedReady = false;
                if (_converted->nb_samples > 0)
                {
                    BindActiveFrame(_converted);
                    return true;
                }
                ffmpeg.av_frame_unref(_converted);
            }
            while (!_ended)
            {
                CheckAvailable();
                if (!_decoderEnded && DecodeFrame())
                {
                    try { ConvertFrame(_decoded, submit: false); }
                    finally { ffmpeg.av_frame_unref(_decoded); }
                    if (_converted->nb_samples > 0)
                    {
                        BindActiveFrame(_converted);
                        return true;
                    }
                    ffmpeg.av_frame_unref(_converted);
                    continue;
                }
                if (!_resamplerEnded)
                {
                    if (_resampler != null && ConvertFrame(null, submit: false) > 0)
                    {
                        if (_converted->nb_samples > 0)
                        {
                            BindActiveFrame(_converted);
                            return true;
                        }
                        ffmpeg.av_frame_unref(_converted);
                        continue;
                    }
                    _resamplerEnded = true;
                }
                _ended = true;
                return false;
            }
            return false;
        }

        if (_convertedReady)
        {
            PushConverted();
            _convertedReady = false;
        }
        while (!_ended)
        {
            CheckAvailable();
            int result = ffmpeg.av_buffersink_get_frame(_sink, _filtered);
            if (result >= 0)
            {
                if (_filtered->nb_samples == 0)
                {
                    ffmpeg.av_frame_unref(_filtered);
                    continue;
                }
                BindActiveFrame(_filtered);
                return true;
            }
            if (result == ffmpeg.AVERROR_EOF) { _ended = true; return false; }
            if (result != ffmpeg.AVERROR(ffmpeg.EAGAIN)) Check(result);
            if (!_decoderEnded && DecodeFrame())
            {
                try { ConvertFrame(_decoded); }
                finally { ffmpeg.av_frame_unref(_decoded); }
                continue;
            }
            if (!_resamplerEnded)
            {
                if (_resampler != null && ConvertFrame(null) > 0) continue;
                _resamplerEnded = true;
            }
            if (_filterClosed) throw new PlaybackException(PlaybackError.ReadFailed);
            Check(ffmpeg.av_buffersrc_add_frame_flags(_source, null, 0));
            _filterClosed = true;
        }
        return false;
    }

    private void BindActiveFrame(AVFrame* frame)
    {
        if (frame->format != (int)AVSampleFormat.AV_SAMPLE_FMT_FLT ||
            frame->sample_rate != SampleRate || frame->ch_layout.nb_channels != Channels)
        {
            ffmpeg.av_frame_unref(frame);
            throw new PlaybackException(PlaybackError.ReadFailed);
        }
        _activeFrame = frame;
        _activeFrameOffset = 0;
        _activeFrameCount = checked(frame->nb_samples * Channels);
    }

    private void Prime()
    {
        while (true)
        {
            if (!_decoderEnded && DecodeFrame())
            {
                try { ConvertFrame(_decoded, submit: false); }
                finally { ffmpeg.av_frame_unref(_decoded); }
            }
            else
            {
                if (_resampler == null) throw new PlaybackException(PlaybackError.ReadFailed);
                int flushed = ConvertFrame(null, submit: false);
                if (flushed == 0) _resamplerEnded = true;
            }
            if (_converted->nb_samples > 0)
            {
                RefreshStreamInfoFromCodec();
                _convertedReady = true;
                return;
            }
            if (_decoderEnded && _resamplerEnded) throw new PlaybackException(PlaybackError.ReadFailed);
        }
    }

    private void RefreshStreamInfoFromCodec()
    {
        if (StreamInfo.SampleRate > 0 && StreamInfo.Channels > 0 && (!StreamInfo.Lossless || StreamInfo.BitDepth > 0)) return;
        int rate = StreamInfo.SampleRate > 0 ? StreamInfo.SampleRate : _codec->sample_rate;
        int channels = StreamInfo.Channels > 0 ? StreamInfo.Channels : _codec->ch_layout.nb_channels;
        int bits = StreamInfo.BitDepth;
        if (bits <= 0 && StreamInfo.Lossless)
            bits = _codec->bits_per_raw_sample > 0 ? _codec->bits_per_raw_sample : ffmpeg.av_get_bytes_per_sample(_codec->sample_fmt) * 8;
        StreamInfo = StreamInfo with { SampleRate = rate, Channels = channels, BitDepth = bits };
    }

    private double PrimeAfterSeek(double requestedSeconds)
    {
        while (true)
        {
            if (!_decoderEnded && DecodeFrame())
            {
                try { ConvertFrame(_decoded, submit: false); }
                finally { ffmpeg.av_frame_unref(_decoded); }
            }
            else if (_resampler != null)
            {
                int flushed = ConvertFrame(null, submit: false);
                if (flushed == 0) _resamplerEnded = true;
            }
            else
            {
                _resamplerEnded = true;
            }
            if (_converted->nb_samples > 0)
            {
                _convertedReady = true;
                double actual = _converted->pts / (double)SampleRate;
                return double.IsFinite(actual) && actual >= 0 ? actual : requestedSeconds;
            }
            if (_decoderEnded && _resamplerEnded)
            {
                _filterClosed = true;
                _ended = true;
                return DurationSeconds > 0 ? Math.Min(requestedSeconds, DurationSeconds) : requestedSeconds;
            }
        }
    }

    private bool DecodeFrame()
    {
        while (true)
        {
            CheckAvailable();
            int result = ffmpeg.avcodec_receive_frame(_codec, _decoded);
            if (result >= 0)
            {
                if ((_decoded->flags & ffmpeg.AV_FRAME_FLAG_CORRUPT) != 0 || _decoded->decode_error_flags != 0)
                {
                    ffmpeg.av_frame_unref(_decoded);
                    if (TryTolerateTailEof("corrupt_frame"))
                    {
                        if (EnterTailEofDrain()) continue;
                        return false;
                    }
                    throw new PlaybackException(PlaybackError.ReadFailed);
                }
                RecordValidFrame(_decoded);
                return true;
            }
            if (result == ffmpeg.AVERROR_EOF) { _decoderEnded = true; return false; }
            if (result == ffmpeg.AVERROR_INVALIDDATA)
            {
                ffmpeg.av_frame_unref(_decoded);
                if (TryTolerateTailEof("receive_invaliddata"))
                {
                    if (EnterTailEofDrain()) continue;
                    return false;
                }
            }
            if (result != ffmpeg.AVERROR(ffmpeg.EAGAIN)) Check(result);
            if (_drainSent) throw new PlaybackException(PlaybackError.ReadFailed);
            bool tailTolerated = false;
            do
            {
                ffmpeg.av_packet_unref(_packet);
                result = ffmpeg.av_read_frame(_format, _packet);
                _input.CheckAvailable();
                if (result == ffmpeg.AVERROR_EOF)
                {
                    if (_avio->error < 0 && _avio->error != ffmpeg.AVERROR_EOF) Check(_avio->error);
                    Check(ffmpeg.avcodec_send_packet(_codec, null));
                    _drainSent = true;
                    break;
                }
                if (result == ffmpeg.AVERROR_INVALIDDATA)
                {
                    ffmpeg.av_packet_unref(_packet);
                    if (TryTolerateTailEof("read_invaliddata"))
                    {
                        tailTolerated = true;
                        break;
                    }
                }
                Check(result);
            } while (_packet->stream_index != _streamIndex);
            if (tailTolerated)
            {
                if (EnterTailEofDrain()) continue;
                return false;
            }
            if (_drainSent) continue;
            int sendResult;
            try
            {
                sendResult = ffmpeg.avcodec_send_packet(_codec, _packet);
            }
            finally { ffmpeg.av_packet_unref(_packet); }
            if (sendResult == ffmpeg.AVERROR_INVALIDDATA && TryTolerateTailEof("send_invaliddata"))
            {
                if (EnterTailEofDrain()) continue;
                return false;
            }
            Check(sendResult);
        }
    }

    private void RecordValidFrame(AVFrame* frame)
    {
        if (frame->nb_samples <= 0 || frame->sample_rate <= 0) return;
        long ts = frame->best_effort_timestamp != ffmpeg.AV_NOPTS_VALUE
            ? frame->best_effort_timestamp
            : frame->pts;
        double end;
        if (ts != ffmpeg.AV_NOPTS_VALUE)
        {
            end = (double)(ts - _startTimestamp) * _streamTimeBase.num / _streamTimeBase.den +
                (double)frame->nb_samples / frame->sample_rate;
        }
        else
        {
            int rate = StreamInfo.SampleRate > 0 ? StreamInfo.SampleRate : frame->sample_rate;
            end = rate > 0 ? (double)(_decodedSourceFrames + frame->nb_samples) / rate : double.NaN;
        }
        if (_decodedSourceFrames <= long.MaxValue - frame->nb_samples)
            _decodedSourceFrames += frame->nb_samples;
        _hasValidFrame = true;
        if (double.IsFinite(end))
            _lastDecodedEndSeconds = end;
    }

    private bool HasNoIoOrCancelError() =>
        Volatile.Read(ref _disposed) == 0 &&
        !_input.Interrupted &&
        !_input.Revoked.IsCancellationRequested &&
        _input.LastErrorCode is null &&
        Volatile.Read(ref _error) is null &&
        _avio != null &&
        (_avio->error == 0 || _avio->error == ffmpeg.AVERROR_EOF);

    private bool TryTolerateTailEof(string reason)
    {
        if (!HasNoIoOrCancelError()) return false;
        if (!_hasValidFrame) return false;

        long total = ffmpeg.avio_size(_avio);
        long pos = ffmpeg.avio_seek(_avio, 0, 1);

        if (double.IsFinite(DurationSeconds) && DurationSeconds > 0)
        {
            double tol = DurationSeconds <= 10.0
                ? Math.Min(1.0, DurationSeconds * 0.10)
                : Math.Min(3.0, Math.Max(2.0, DurationSeconds * 0.02));
            if (!double.IsFinite(_lastDecodedEndSeconds) || _lastDecodedEndSeconds < DurationSeconds - tol)
                return false;
        }
        else
        {
            if (total <= 0 || pos < 0) return false;
            long maxRemaining = Math.Max(65536L, total / 100);
            if (total - pos > maxRemaining) return false;
        }

        const int MaxTailPackets = 16;
        const long MaxTailBytes = 262144;
        if (total > 0 && (pos < 0 || total - pos > MaxTailBytes)) return false;

        long tailBytes = 0;
        for (int i = 0; i < MaxTailPackets; i++)
        {
            if (!HasNoIoOrCancelError()) return false;
            ffmpeg.av_packet_unref(_packet);
            int rc = ffmpeg.av_read_frame(_format, _packet);
            if (!HasNoIoOrCancelError())
            {
                ffmpeg.av_packet_unref(_packet);
                return false;
            }
            if (rc == ffmpeg.AVERROR_EOF)
            {
                ffmpeg.av_packet_unref(_packet);
                if (DebugLog.IsEnabled)
                    DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "decoder.tail_eof_tolerated",
                        new
                        {
                            reason,
                            codec = StreamInfo.Codec,
                            lastDecodedEndSeconds = double.IsFinite(_lastDecodedEndSeconds) ? Math.Round(_lastDecodedEndSeconds, 3) : (double?)null,
                            durationSeconds = Math.Round(DurationSeconds, 3),
                            tailPackets = i,
                            tailBytes
                        });
                return true;
            }
            if (rc < 0)
            {
                ffmpeg.av_packet_unref(_packet);
                if (rc == ffmpeg.AVERROR_INVALIDDATA) continue;
                return false;
            }
            if (_packet->size > 0) tailBytes += _packet->size;
            ffmpeg.av_packet_unref(_packet);
            if (tailBytes > MaxTailBytes) return false;
        }
        return false;
    }

    private bool EnterTailEofDrain()
    {
        if (!_drainSent)
        {
            _drainSent = true;
            if (ffmpeg.avcodec_send_packet(_codec, null) >= 0)
                return true;
        }
        _decoderEnded = true;
        return false;
    }

    private int ConvertFrame(AVFrame* frame, bool submit = true)
    {
        if (frame != null)
        {
            if (frame->sample_rate <= 0 || frame->nb_samples <= 0 ||
                ffmpeg.av_channel_layout_check(&frame->ch_layout) != 1)
                throw new PlaybackException(PlaybackError.ReadFailed);
            if (_resampler == null)
            {
                AVChannelLayout layout = default, stereo = default;
                Check(ffmpeg.av_channel_layout_copy(&layout, &frame->ch_layout));
                _inputLayout = layout;
                _inputSampleRate = frame->sample_rate;
                _inputFormat = (AVSampleFormat)frame->format;
                ffmpeg.av_channel_layout_default(&stereo, Channels);
                SwrContext* resampler = null;
                int result = ffmpeg.swr_alloc_set_opts2(&resampler, &stereo, AVSampleFormat.AV_SAMPLE_FMT_FLT,
                    SampleRate, &layout, _inputFormat, _inputSampleRate, 0, null);
                _resampler = resampler;
                ffmpeg.av_channel_layout_uninit(&stereo);
                Check(result);
                Check(ffmpeg.swr_init(_resampler));
            }
            var expectedLayout = _inputLayout;
            if (frame->sample_rate != _inputSampleRate || frame->format != (int)_inputFormat ||
                ffmpeg.av_channel_layout_compare(&expectedLayout, &frame->ch_layout) != 0)
                throw new PlaybackException(PlaybackError.ReadFormatUnsupported);
            long timestamp = frame->best_effort_timestamp != ffmpeg.AV_NOPTS_VALUE
                ? frame->best_effort_timestamp : frame->pts;
            if (timestamp != ffmpeg.AV_NOPTS_VALUE)
            {
                _convertedPosition = ffmpeg.av_rescale_q(timestamp - _startTimestamp,
                    _streamTimeBase, SampleTimeBase) - ffmpeg.swr_get_delay(_resampler, SampleRate);
                _positionKnown = true;
            }
            else if (!_positionKnown)
            {
                if (_requireTimestamp) throw new PlaybackException(PlaybackError.ReadSeekFailed);
                _convertedPosition = 0;
                _positionKnown = true;
            }
        }
        ffmpeg.av_frame_unref(_converted);
        _converted->format = (int)AVSampleFormat.AV_SAMPLE_FMT_FLT;
        _converted->sample_rate = SampleRate;
        ffmpeg.av_channel_layout_default(&_converted->ch_layout, Channels);
        int capacity = ffmpeg.swr_get_out_samples(_resampler, frame == null ? 0 : frame->nb_samples);
        Check(capacity);
        _converted->nb_samples = Math.Max(1, capacity);
        Check(ffmpeg.av_frame_get_buffer(_converted, 0));
        int samples = ffmpeg.swr_convert(_resampler, _converted->extended_data, capacity,
            frame == null ? null : frame->extended_data, frame == null ? 0 : frame->nb_samples);
        Check(samples);
        _converted->nb_samples = samples;
        _converted->pts = _convertedPosition;
        _convertedPosition += samples;
        int skip = (int)Math.Clamp(_dropBefore - _converted->pts, 0, samples);
        int remaining = samples - skip;
        if (skip > 0 && remaining > 0)
        {
            long byteOffset = (long)skip * Channels * sizeof(float);
            long byteCount = (long)remaining * Channels * sizeof(float);
            Buffer.MemoryCopy(_converted->data[0] + byteOffset, _converted->data[0], byteCount, byteCount);
        }
        _converted->nb_samples = remaining;
        _converted->pts += skip;
        if (submit && _converted->nb_samples > 0) PushConverted();
        return samples;
    }

    private void PushConverted() =>
        Check(ffmpeg.av_buffersrc_add_frame_flags(_source, _converted, (int)AvBuffersrcFlag.AV_BUFFERSRC_FLAG_KEEP_REF));

    private void EnsureFilter()
    {
        if (Rate == 1) return;
        _graph = ffmpeg.avfilter_graph_alloc();
        if (_graph == null) throw new PlaybackException(PlaybackError.NativeUnavailable);
        _graph->nb_threads = 1;
        _source = AddFilter("abuffer", "input", "time_base=1/48000:sample_rate=48000:sample_fmt=flt:channel_layout=stereo");
        string tempo = Math.Sqrt(Rate).ToString("R", CultureInfo.InvariantCulture);
        AVFilterContext* tempo1 = AddFilter("atempo", "tempo1", "tempo=" + tempo);
        AVFilterContext* tempo2 = AddFilter("atempo", "tempo2", "tempo=" + tempo);
        AVFilterContext* format = AddFilter("aformat", "format",
            "sample_fmts=flt:sample_rates=48000:channel_layouts=stereo");
        _sink = AddFilter("abuffersink", "output", "");
        Check(ffmpeg.avfilter_link(_source, 0, tempo1, 0));
        Check(ffmpeg.avfilter_link(tempo1, 0, tempo2, 0));
        Check(ffmpeg.avfilter_link(tempo2, 0, format, 0));
        Check(ffmpeg.avfilter_link(format, 0, _sink, 0));
        Check(ffmpeg.avfilter_graph_config(_graph, null));
    }

    private AVFilterContext* AddFilter(string type, string name, string arguments)
    {
        AVFilter* filter = ffmpeg.avfilter_get_by_name(type);
        if (filter == null) throw new PlaybackException(PlaybackError.NativeUnavailable);
        AVFilterContext* context = null;
        Check(ffmpeg.avfilter_graph_create_filter(&context, filter, name, arguments, null, _graph));
        return context;
    }

    internal double Reconfigure(double rate, double? seekSeconds, CancellationToken token = default)
    {
        CheckAvailable();
        if (!double.IsFinite(rate) || rate < .5 || rate > 3)
            throw new PlaybackException(PlaybackError.InvalidRate);
        if (seekSeconds is { } target)
        {
            if (!double.IsFinite(target) || target < 0 || target >= long.MaxValue / (double)SampleRate)
                throw new PlaybackException(PlaybackError.InvalidSeek);
            if (!_input.CanSeek) throw new PlaybackException(PlaybackError.NotSeekable);
            double previousRate = Rate;
            Rate = rate;
            try { return Seek(target, token); }
            catch { Rate = previousRate; throw; }
        }
        if (rate != Rate)
        {
            try
            {
                Rate = rate;
                FreeFilter();
                EnsureFilter();
                ClearActiveFrame();
                _filterClosed = _ended = false;
            }
            catch (PlaybackException error) { RecordError(error.Code); throw; }
        }
        return 0;
    }

    internal double Seek(double seconds, CancellationToken token = default)
    {
        if (!double.IsFinite(seconds) || seconds < 0 || seconds >= long.MaxValue / (double)SampleRate)
            throw new PlaybackException(PlaybackError.InvalidSeek);
        if (!_input.CanSeek) throw new PlaybackException(PlaybackError.NotSeekable);
        _input.OperationToken = token;
        try
        {
            CheckAvailable();
            long sample = (long)Math.Ceiling(seconds * SampleRate);
            long timestamp = checked(_startTimestamp + ffmpeg.av_rescale_q(sample, SampleTimeBase, _streamTimeBase));
            _avio->error = 0;
            _avio->eof_reached = 0;
            Check(ffmpeg.av_seek_frame(_format, _streamIndex, timestamp, ffmpeg.AVSEEK_FLAG_BACKWARD),
                PlaybackError.NotSeekable);
            ffmpeg.avcodec_flush_buffers(_codec);
            ffmpeg.av_packet_unref(_packet);
            ffmpeg.av_frame_unref(_decoded);
            ffmpeg.av_frame_unref(_converted);
            ffmpeg.av_frame_unref(_filtered);
            FreeResampler();
            FreeFilter();
            ClearActiveFrame();
            _convertedReady = false;
            _dropBefore = sample;
            _positionKnown = false;
            _requireTimestamp = sample > 0;
            _hasValidFrame = false;
            _lastDecodedEndSeconds = double.NaN;
            _decodedSourceFrames = 0;
            _drainSent = _decoderEnded = _resamplerEnded = _filterClosed = _ended = false;
            EnsureFilter();
            double actual = PrimeAfterSeek(seconds);
            CheckAvailable();
            return actual;
        }
        catch (PlaybackException error) { RecordError(error.Code); throw; }
        finally { _input.OperationToken = default; }
    }

    private void ClearActiveFrame()
    {
        if (_activeFrame != null)
        {
            ffmpeg.av_frame_unref(_activeFrame);
            _activeFrame = null;
        }
        _activeFrameOffset = 0;
        _activeFrameCount = 0;
    }

    private int ReadPacket(void* opaque, byte* buffer, int count)
    {
        try
        {
            int read = _input.Read((IntPtr)buffer, count);
            return read == 0 ? ffmpeg.AVERROR_EOF : read;
        }
        catch { return _input.Interrupted ? ffmpeg.AVERROR_EXIT : -5; }
    }

    private long SeekInput(void* opaque, long offset, int whence)
    {
        try
        {
            _input.CheckAvailable();
            if ((whence & ffmpeg.AVSEEK_SIZE) != 0) return _input.Length >= 0 ? _input.Length : -38;
            if (!_input.CanSeek) return -38;
            return _input.Seek(offset, whence & ~ffmpeg.AVSEEK_FORCE);
        }
        catch { return _input.Interrupted ? ffmpeg.AVERROR_EXIT : -5; }
    }

    private void Check(int result, string code = PlaybackError.ReadFailed)
    {
        _input.CheckAvailable();
        if (result < 0) throw new PlaybackException(code);
    }

    internal void CheckAuthorization()
    {
        if (Volatile.Read(ref _disposed) != 0) throw new PlaybackException(PlaybackError.Disposed);
        if (LastErrorCode is { } code) throw new PlaybackException(code);
        _input.CheckAuthorization();
    }

    internal void CheckAvailable()
    {
        if (Volatile.Read(ref _disposed) != 0) throw new PlaybackException(PlaybackError.Disposed);
        if (LastErrorCode is { } code) throw new PlaybackException(code);
        _input.CheckAvailable();
    }

    private void RecordError(string code) => Interlocked.CompareExchange(ref _error, code, null);
    internal void Cancel() => _input.Cancel();

    private void FreeResampler()
    {
        if (_resampler != null)
        {
            var resampler = _resampler;
            ffmpeg.swr_free(&resampler);
            _resampler = null;
        }
        if (_inputLayout.nb_channels != 0)
        {
            var layout = _inputLayout;
            ffmpeg.av_channel_layout_uninit(&layout);
            _inputLayout = default;
        }
    }

    private void FreeFilter()
    {
        if (_graph != null)
        {
            var graph = _graph;
            ffmpeg.avfilter_graph_free(&graph);
            _graph = null;
        }
        _source = _sink = null;
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Cancel();
        try
        {
            ClearActiveFrame();
            FreeFilter();
            FreeResampler();
            var packet = _packet;
            if (packet != null) ffmpeg.av_packet_free(&packet);
            _packet = null;
            var frame = _decoded;
            if (frame != null) ffmpeg.av_frame_free(&frame);
            _decoded = null;
            frame = _converted;
            if (frame != null) ffmpeg.av_frame_free(&frame);
            _converted = null;
            frame = _filtered;
            if (frame != null) ffmpeg.av_frame_free(&frame);
            _filtered = null;
            var codec = _codec;
            if (codec != null) ffmpeg.avcodec_free_context(&codec);
            _codec = null;
            var format = _format;
            if (format != null) ffmpeg.avformat_close_input(&format);
            _format = null;
            if (_avio != null)
            {
                ffmpeg.av_free(_avio->buffer);
                _avio->buffer = null;
                var avio = _avio;
                ffmpeg.avio_context_free(&avio);
                _avio = null;
            }
        }
        finally
        {
            GC.KeepAlive(_read);
            GC.KeepAlive(_seek);
            GC.KeepAlive(_interrupt);
            GC.KeepAlive(_rejectOpen);
            _input.Dispose();
        }
    }
}
