using System.IO;
using MeowFilm.Core.Media;

namespace MeowFilm.Capabilities.PlaybackCache;

internal sealed partial class MusicAudioFileCache
{
    internal sealed partial class PreparedFile
    {
        private readonly object bytesGate = new();
        private readonly TaskCompletionSource<(string Path, long Length)?> Available =
            new(TaskCreationOptions.RunContinuationsAsynchronously);
        private TaskCompletionSource changed = NewSignal();
        private readonly ManualResetEventSlim dataSignal = new(false);
        private string? path;
        private string? publishedName;
        private string? leasedFinalName;
        private long length, received, visiblePrefix;
        private int readers;
        private bool bodyComplete, published, workFinished;
        private volatile bool detached;
        internal bool Detached { get => detached; set => detached = value; }
        internal long TotalLength { get { lock (bytesGate) return length; } }
        private bool transferStarted;
        internal bool KeepsFile { get { lock (bytesGate) return bodyComplete && ((disposed == 0 && !detached) || readers > 0); } }
        private Exception? failure;
        internal double BufferedFraction
        {
            get { lock (bytesGate) return published || bodyComplete ? 1 : length > 0 ? Math.Clamp((double)visiblePrefix / length, 0, 1) : 0; }
        }
        internal event Action? ProgressChanged;
        private static TaskCompletionSource NewSignal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

        internal void BeginTransfer() { lock (bytesGate) transferStarted = true; }

        internal void BeginFile(string file, long? total)
        {
            lock (bytesGate)
            {
                path = file;
                length = total ?? 0;
                if (total is { } known) Available.TrySetResult((file, known));
            }
            Pulse();
        }
        internal void ReceivedBytes(long count)
        {
            lock (bytesGate)
            {
                received = count;
                if (length > 0 && count < length) visiblePrefix = count;
            }
            Pulse();
        }
        internal void CompleteBody(long count)
        {
            lock (bytesGate)
            {
                visiblePrefix = received = length = count; bodyComplete = true;
                Available.TrySetResult((path!, count));
            }
            Pulse();
        }
        internal void Published(string committedPath, string committedName)
        {
            owner.AcquireReadLease(committedName);
            bool keepLease = false;
            lock (bytesGate)
            {
                path = committedPath;
                publishedName = committedName;
                published = true;
                if (readers > 0 && leasedFinalName is null)
                {
                    leasedFinalName = committedName;
                    keepLease = true;
                }
            }
            if (!keepLease) owner.ReleaseReadLease(committedName);
            Pulse();
        }
        internal void SourceFailed(Exception error)
        {
            lock (bytesGate)
                if (!bodyComplete) failure ??= error;
            Pulse();
        }
        internal void FinishWork()
        {
            lock (bytesGate)
            {
                workFinished = true;
                if (transferStarted && !bodyComplete && !SourceToken.IsCancellationRequested)
                    failure ??= new IOException(PlaybackError.HttpTruncated);
                Available.TrySetResult(null); Ready.TrySetResult(null);
                if (disposed != 0) Cancellation.Dispose();
            }
            Pulse();
            CleanupRetiredFile();
        }
        private void CleanupRetiredFile()
        {
            string? remove;
            string? releaseLease = null;
            lock (bytesGate)
            {
                if (readers == 0 && leasedFinalName is not null)
                {
                    releaseLease = leasedFinalName;
                    leasedFinalName = null;
                }
                remove = workFinished && !published && readers == 0 && (disposed != 0 || detached) ? path : null;
                if (remove is not null) path = null;
            }
            if (releaseLease is not null)
                owner.ReleaseReadLease(releaseLease);
            if (remove is not null)
            {
                owner.UnregisterTemporary(Path.GetFileName(remove));
                owner.ReleaseReservation(this);
                try { if (File.Exists(remove)) File.Delete(remove); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
            }
        }
        private void CheckSource()
        {
            SourceToken.ThrowIfCancellationRequested();
            lock (bytesGate)
                if (failure is { } error)
                    throw error is PlaybackException known ? known : new IOException(PlaybackError.ReadFailed, error);
        }
        internal void Pulse()
        {
            TaskCompletionSource previous;
            lock (bytesGate) { previous = changed; changed = NewSignal(); }
            previous.TrySetResult();
            dataSignal.Set();
            ProgressChanged?.Invoke();
        }

        private sealed class GrowingReadLease(PreparedFile owner, FileStream file, long length,
            CancellationToken revoked) : INativeMediaReadLease
        {
            private int released;
            public Stream Content { get; } = new GrowingStream(owner, file, length, revoked);
            public long Length => length;
            public CancellationToken Revoked => revoked;
            public async ValueTask DisposeAsync()
            {
                if (Interlocked.Exchange(ref released, 1) != 0) return;
                await Content.DisposeAsync().ConfigureAwait(false);
                lock (owner.bytesGate) owner.readers--;
                owner.CleanupRetiredFile();
            }
        }
        private sealed class GrowingStream(PreparedFile owner, FileStream file, long length,
            CancellationToken revoked) : Stream, ICancellableMediaReadStream
        {
            private long position;
            private bool disposed;
            public override bool CanRead => !disposed;
            public override bool CanSeek => !disposed;
            public override bool CanWrite => false;
            public override long Length => length;
            public override long Position { get => position; set => Seek(value, SeekOrigin.Begin); }
            public override long Seek(long offset, SeekOrigin origin)
            {
                ObjectDisposedException.ThrowIf(disposed, this);
                revoked.ThrowIfCancellationRequested(); owner.CheckSource();
                long next = checked((origin switch { SeekOrigin.Begin => 0, SeekOrigin.Current => position,
                    SeekOrigin.End => length, _ => throw new ArgumentOutOfRangeException(nameof(origin)) }) + offset);
                if (next < 0 || next > length) throw new IOException("CACHE_READ_SEEK");
                position = next;
                return position;
            }
            private int ReadAvailable(Span<byte> buffer, long available, CancellationToken cancellationToken)
            {
                int count = (int)Math.Min(buffer.Length, Math.Min(available, length - position));
                int read = RandomAccess.Read(file.SafeFileHandle, buffer[..count], position);
                cancellationToken.ThrowIfCancellationRequested();
                revoked.ThrowIfCancellationRequested();
                owner.CheckSource();
                if (read <= 0) throw new IOException(PlaybackError.ReadTruncated);
                position += read;
                return read;
            }
            public int Read(Span<byte> destination, CancellationToken cancellationToken)
            {
                ObjectDisposedException.ThrowIf(disposed, this);
                cancellationToken.ThrowIfCancellationRequested();
                revoked.ThrowIfCancellationRequested();
                owner.CheckSource();
                if (destination.Length == 0 || position == length) return 0;

                while (true)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    revoked.ThrowIfCancellationRequested();
                    owner.CheckSource();
                    long available;
                    lock (owner.bytesGate)
                    {
                        available = owner.received - position;
                        if (available <= 0) owner.dataSignal.Reset();
                    }
                    if (available > 0) return ReadAvailable(destination, available, cancellationToken);

                    WaitHandle[] handles = cancellationToken.CanBeCanceled
                        ? [owner.dataSignal.WaitHandle, cancellationToken.WaitHandle, revoked.WaitHandle, owner.SourceToken.WaitHandle]
                        : [owner.dataSignal.WaitHandle, revoked.WaitHandle, owner.SourceToken.WaitHandle];
                    WaitHandle.WaitAny(handles);
                }
            }
            public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
            {
                ObjectDisposedException.ThrowIf(disposed, this);
                cancellationToken.ThrowIfCancellationRequested();
                revoked.ThrowIfCancellationRequested();
                owner.CheckSource();
                if (buffer.Length == 0 || position == length) return 0;
                while (true)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    revoked.ThrowIfCancellationRequested();
                    owner.CheckSource();
                    long available;
                    Task signal;
                    lock (owner.bytesGate) { available = owner.received - position; signal = owner.changed.Task; }
                    if (available > 0) return ReadAvailable(buffer.Span, available, cancellationToken);
                    using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, revoked, owner.SourceToken);
                    await signal.WaitAsync(linked.Token).ConfigureAwait(false);
                }
            }
            public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
                ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
            public override int Read(byte[] buffer, int offset, int count) =>
                Read(buffer.AsSpan(offset, count), CancellationToken.None);
            public override void Flush() { }
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
            protected override void Dispose(bool disposing)
            {
                disposed = true;
                if (disposing) file.Dispose();
                base.Dispose(disposing);
            }
            public override async ValueTask DisposeAsync()
            {
                disposed = true;
                await file.DisposeAsync().ConfigureAwait(false);
                GC.SuppressFinalize(this);
            }
        }
    }
}
