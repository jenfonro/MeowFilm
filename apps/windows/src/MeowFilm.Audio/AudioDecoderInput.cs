using System.IO;
using System.Runtime.InteropServices;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

// Owns either one HTTP representation or one transferred read lease. In particular,
// no filename derived from a lease is ever given to FFmpeg or opened a second time.
internal unsafe sealed class AudioDecoderInput : IDisposable
{
    private readonly INativeMediaReadLease? _lease;
    private readonly NativeAvioHttpTransport? _http;
    private readonly CancellationTokenSource _lifetime;
    private readonly byte[]? _buffer;
    private CancellationTokenRegistration _abort, _revocation;
    private CancellationToken _cachedOpToken;
    private CancellationTokenSource? _cachedLinkedCts;
    private Stream? _stream;
    private long _position;
    private int _cancelled, _disposed;
    private string? _error;

    internal long Length { get; private set; } = -1;
    internal bool CanSeek { get; private set; }
    internal string InputKind => _http is not null ? "http" : "read-lease";
    internal CancellationToken Revoked { get; private set; }
    internal CancellationToken Token => _lifetime.Token;
    internal CancellationToken OperationToken { get; set; }
    internal bool Interrupted => Token.IsCancellationRequested || OperationToken.IsCancellationRequested;
    internal string? LastErrorCode => _http?.LastErrorCode ?? Volatile.Read(ref _error);

    internal AudioDecoderInput(INativeMediaReadLease lease, CancellationToken token)
    {
        _lease = lease;
        _buffer = lease.Content is ICancellableMediaReadStream or FileStream ? null : new byte[NativeAvioHttpTransport.BufferCapacity];
        _lifetime = CancellationTokenSource.CreateLinkedTokenSource(token);
        _abort = _lifetime.Token.Register(Abort);
    }

    internal AudioDecoderInput(Uri uri, IEnumerable<KeyValuePair<string, string>> validatedHeaders, CancellationToken token)
    {
        _lifetime = CancellationTokenSource.CreateLinkedTokenSource(token);
        try
        {
            _http = new NativeAvioHttpTransport(uri, validatedHeaders, new NativeHttpMediaOptions(), _lifetime.Token);
            _abort = _lifetime.Token.Register(Abort);
        }
        catch { _lifetime.Dispose(); throw; }
    }

    internal void Open()
    {
        if (_http is not null)
        {
            _http.Open(out long length, out bool canSeek);
            CheckAvailable();
            Length = length;
            CanSeek = canSeek;
            return;
        }
        try
        {
            Revoked = _lease!.Revoked;
            _revocation = Revoked.Register(() =>
            {
                if (!_lifetime.IsCancellationRequested) Fail(PlaybackError.ReadRevoked);
            });
            CheckAvailable();
            _stream = _lease.Content;
            Length = _lease.Length;
            if (_stream is null || !_stream.CanRead || !_stream.CanSeek || _stream.CanWrite ||
                Length < 0 || _stream.Length != Length)
                throw new PlaybackException(PlaybackError.InvalidReadLease);
            CanSeek = true;
            Seek(0, 0);
        }
        catch (PlaybackException) { throw; }
        catch (OperationCanceledException) { CheckAvailable(); throw; }
        catch { throw new PlaybackException(PlaybackError.InvalidReadLease); }
    }

    internal void CheckAuthorization()
    {
        if (LastErrorCode is { } code) throw new PlaybackException(code);
        if (Revoked.IsCancellationRequested && !_lifetime.IsCancellationRequested)
            throw new PlaybackException(PlaybackError.ReadRevoked);
        _lifetime.Token.ThrowIfCancellationRequested();
    }

    internal void CheckAvailable()
    {
        CheckAuthorization();
        OperationToken.ThrowIfCancellationRequested();
    }

    private CancellationToken ActiveReadToken()
    {
        var op = OperationToken;
        if (!op.CanBeCanceled || op == _lifetime.Token) return _lifetime.Token;
        if (_cachedLinkedCts is null || _cachedOpToken != op)
        {
            _cachedLinkedCts?.Dispose();
            _cachedOpToken = op;
            _cachedLinkedCts = CancellationTokenSource.CreateLinkedTokenSource(_lifetime.Token, op);
        }
        return _cachedLinkedCts.Token;
    }

    internal int Read(IntPtr destination, int count)
    {
        try
        {
            CheckAvailable();
            if (_http is not null)
            {
                int read = _http.Read(destination, count, OperationToken);
                CheckAvailable();
                if (read < 0) throw new PlaybackException(PlaybackError.ReadFailed);
                return read;
            }

            count = (int)Math.Min(count, Length - _position);
            if (count == 0) return 0;

            int copied;
            if (_stream is ICancellableMediaReadStream cancellable)
            {
                copied = cancellable.Read(new Span<byte>((void*)destination, count), ActiveReadToken());
            }
            else if (_stream is FileStream fileStream)
            {
                copied = fileStream.Read(new Span<byte>((void*)destination, count));
            }
            else
            {
                var buffer = _buffer!;
                count = Math.Min(count, buffer.Length);
                var readTask = _stream!.ReadAsync(buffer.AsMemory(0, count), ActiveReadToken());
                copied = readTask.IsCompletedSuccessfully ? readTask.Result : readTask.AsTask().GetAwaiter().GetResult();
                if (copied > 0) Marshal.Copy(buffer, 0, destination, copied);
            }

            CheckAvailable();
            if (copied <= 0 || copied > count) throw new PlaybackException(PlaybackError.ReadTruncated);
            _position += copied;
            return copied;
        }
        catch (Exception error)
        {
            CallbackFailure(error, PlaybackError.ReadFailed);
            throw;
        }
    }

    internal long Seek(long offset, int whence)
    {
        try
        {
            CheckAvailable();
            if (_http is not null)
            {
                long result = _http.Seek(offset, whence, OperationToken);
                CheckAvailable();
                if (result < 0) throw new PlaybackException(PlaybackError.ReadSeekFailed);
                return result;
            }
            long target = whence switch
            {
                0 => offset,
                1 => checked(_position + offset),
                2 => checked(Length + offset),
                _ => throw new PlaybackException(PlaybackError.ReadSeekFailed)
            };
            if (target < 0 || target > Length || _stream!.Seek(target, SeekOrigin.Begin) != target)
                throw new PlaybackException(PlaybackError.ReadSeekFailed);
            _position = target;
            return target;
        }
        catch (Exception error)
        {
            CallbackFailure(error, PlaybackError.ReadSeekFailed);
            throw;
        }
    }

    private void CallbackFailure(Exception error, string fallback)
    {
        if (!Interrupted)
            Fail(Revoked.IsCancellationRequested ? PlaybackError.ReadRevoked :
                error is PlaybackException known ? known.Code : fallback);
    }

    internal void Fail(string code)
    {
        Interlocked.CompareExchange(ref _error, code, null);
        Cancel();
    }

    internal void Cancel()
    {
        if (Interlocked.Exchange(ref _cancelled, 1) != 0) return;
        try { _lifetime.Cancel(); }
        catch (ObjectDisposedException) { }
        catch (AggregateException) { }
        Abort();
    }

    private void Abort() => _http?.Cancel();

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Cancel();
        try
        {
            if (_lease is not null) _lease.DisposeAsync().AsTask().GetAwaiter().GetResult();
            _http?.Dispose();
        }
        catch { throw new PlaybackException(PlaybackError.ReleaseFailed); }
        finally
        {
            _revocation.Dispose();
            _abort.Dispose();
            _cachedLinkedCts?.Dispose();
            _cachedLinkedCts = null;
            _stream = null;
            _lifetime.Dispose();
        }
    }
}

internal sealed class AudioDecoderFileLease : INativeMediaReadLease
{
    private readonly FileStream _stream;
    public Stream Content => _stream;
    public long Length { get; }
    public CancellationToken Revoked => CancellationToken.None;

    internal AudioDecoderFileLease(string file)
    {
        _stream = new(file, FileMode.Open, FileAccess.Read, FileShare.Read,
            NativeAvioHttpTransport.BufferCapacity, FileOptions.RandomAccess);
        try { Length = _stream.Length; }
        catch { _stream.Dispose(); throw; }
    }

    public ValueTask DisposeAsync() => _stream.DisposeAsync();
}
