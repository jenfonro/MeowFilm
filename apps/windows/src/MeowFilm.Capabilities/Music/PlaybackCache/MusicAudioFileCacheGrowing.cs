using System.IO;
using Microsoft.Win32.SafeHandles;
using MeowFilm.Core.Media;

namespace MeowFilm.Capabilities.PlaybackCache;

internal sealed partial class MusicAudioFileCache
{
    internal sealed partial class PreparedFile
    {
        private const long RangeAheadThreshold = 256 * 1024;
        private readonly object bytesGate = new();
        private readonly TaskCompletionSource<(string Path, long Length)?> Available =
            new(TaskCreationOptions.RunContinuationsAsynchronously);
        private TaskCompletionSource changed = NewSignal();
        private readonly ManualResetEventSlim dataSignal = new(false);
        private readonly List<(long Start, long End)> intervals = [];
        private string? path;
        private string? publishedName;
        private string? leasedFinalName;
        private long length, received, visiblePrefix;
        private int readers;
        private bool bodyComplete, committing, published, workFinished, supportsRanges;
        private bool resourcesDisposed;
        private volatile bool detached;
        private SafeFileHandle? partHandle;
        private Uri? rangeUri;
        private IReadOnlyDictionary<string, string>? rangeHeaders;
        private CancellationTokenSource? rangeCancellation;
        private Task? rangeTask;
        private long rangePosition = -1;
        private long rangeFrontier = -1;
        private readonly HashSet<Task> activeRangeTasks = [];
        private readonly HashSet<CancellationTokenSource> activeRangeCancellations = [];
        internal bool Detached { get => detached; set => detached = value; }
        internal bool IsCommitting { get { lock (bytesGate) return committing || published; } }
        internal bool HasReaders { get { lock (bytesGate) return readers > 0; } }
        internal long TotalLength { get { lock (bytesGate) return length; } }
        internal bool SupportsRanges { get { lock (bytesGate) return supportsRanges; } }
        internal bool IsComplete
        {
            get
            {
                lock (bytesGate)
                    return length > 0 && intervals.Count == 1 && intervals[0].Start == 0 && intervals[0].End == length;
            }
        }
        private bool transferStarted;
        internal bool KeepsFile { get { lock (bytesGate) return bodyComplete && ((disposed == 0 && !detached) || readers > 0); } }
        private Exception? failure;
        internal double BufferedFraction
        {
            get
            {
                lock (bytesGate)
                {
                    if (published) return 1;
                    if (workFinished) return 0;
                    if (bodyComplete) return 0.99;
                    return length > 0 ? Math.Clamp((double)visiblePrefix / length, 0, 0.99) : 0;
                }
            }
        }
        internal event Action? ProgressChanged;
        private static TaskCompletionSource NewSignal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

        internal void BeginTransfer() { lock (bytesGate) transferStarted = true; }

        internal void BeginFile(string file, SafeFileHandle handle, Uri uri, IReadOnlyDictionary<string, string> headers,
            NativeHttpStreamMetadata metadata)
        {
            lock (bytesGate)
            {
                path = file;
                partHandle = handle;
                rangeUri = uri;
                rangeHeaders = headers;
                length = metadata.TotalLength ?? 0;
                supportsRanges = metadata.AcceptRangesBytes;
                if (metadata.TotalLength is { } known) Available.TrySetResult((file, known));
            }
            Pulse();
        }
        internal void ReceivedBytes(long count)
        {
            lock (bytesGate)
            {
                received = count;
                AddIntervalLocked(0, count);
                RecomputePrefixLocked();
            }
            Pulse();
        }
        internal void CompleteBody(long count)
        {
            lock (bytesGate)
            {
                AddIntervalLocked(0, count);
                visiblePrefix = received = length = count; bodyComplete = true;
                partHandle = null;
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
                if (releaseRequested || detached || owner.closed) disposed = 1;
                if (transferStarted && !bodyComplete && !SourceToken.IsCancellationRequested)
                    failure ??= new IOException(PlaybackError.HttpTruncated);
                Available.TrySetResult(null);
            }
            Pulse();
            CleanupRetiredFile();
        }
        internal bool TryClaimUnpublishedPath(out string? claimedPath)
        {
            lock (bytesGate)
            {
                if (published || readers > 0 || path is null)
                {
                    claimedPath = null;
                    return false;
                }
                claimedPath = path;
                path = null;
                return true;
            }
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
                bool canCleanup = workFinished && readers == 0 && disposed != 0;
                if (canCleanup && !resourcesDisposed)
                {
                    resourcesDisposed = true;
                    Cancellation.Dispose();
                    dataSignal.Dispose();
                }
                remove = workFinished && !published && readers == 0 ? path : null;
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
        private void AddIntervalLocked(long start, long end)
        {
            if (end <= start) return;
            int index = 0;
            while (index < intervals.Count && intervals[index].End < start) index++;
            long mergedStart = start, mergedEnd = end;
            int remove = 0;
            while (index + remove < intervals.Count && intervals[index + remove].Start <= mergedEnd)
            {
                mergedStart = Math.Min(mergedStart, intervals[index + remove].Start);
                mergedEnd = Math.Max(mergedEnd, intervals[index + remove].End);
                remove++;
            }
            intervals.RemoveRange(index, remove);
            intervals.Insert(index, (mergedStart, mergedEnd));
        }
        private void RecomputePrefixLocked()
        {
            long prefix = intervals.Count > 0 && intervals[0].Start == 0 ? intervals[0].End : 0;
            visiblePrefix = length > 0 ? Math.Min(prefix, length) : prefix;
        }
        private long AvailableFromLocked(long position)
        {
            foreach (var (start, end) in intervals)
            {
                if (position < start) return 0;
                if (position < end) return end - position;
            }
            return 0;
        }
        private void TryStartRange(long position)
        {
            CancellationTokenSource? previousCancellation = null;
            lock (bytesGate)
            {
                if (!supportsRanges || length <= 0 || bodyComplete || published || disposed != 0) return;
                if (position < 0 || position >= length) return;
                if (AvailableFromLocked(position) > 0) return;
                if (position - received <= RangeAheadThreshold) return;
                if (partHandle is null || rangeUri is null || rangeHeaders is null || SourceToken.IsCancellationRequested) return;
                if (rangeTask is { IsCompleted: false } && position >= rangePosition && position - rangeFrontier <= RangeAheadThreshold) return;
                activeRangeTasks.RemoveWhere(task => task.IsCompleted);
                previousCancellation = rangeCancellation;
                var cancellation = CancellationTokenSource.CreateLinkedTokenSource(SourceToken);
                rangeCancellation = cancellation;
                rangePosition = position;
                rangeFrontier = position;
                activeRangeCancellations.Add(cancellation);
                var task = RunRangeAsync(position, cancellation);
                rangeTask = task;
                activeRangeTasks.Add(task);
            }
            if (previousCancellation is not null)
            {
                try { previousCancellation.Cancel(); } catch (ObjectDisposedException) { }
            }
        }
        private async Task RunRangeAsync(long position, CancellationTokenSource cancellation)
        {
            await Task.Yield();
            try
            {
                await FetchRangeAsync(position, cancellation).ConfigureAwait(false);
            }
            finally
            {
                lock (bytesGate)
                {
                    activeRangeCancellations.Remove(cancellation);
                    activeRangeTasks.RemoveWhere(task => task.IsCompleted);
                    if (ReferenceEquals(rangeCancellation, cancellation))
                    {
                        rangeCancellation = null;
                        rangeTask = null;
                        rangePosition = -1;
                        rangeFrontier = -1;
                    }
                }
                cancellation.Dispose();
            }
        }
        private async Task FetchRangeAsync(long position, CancellationTokenSource cancellation)
        {
            var token = cancellation.Token;
            try
            {
                token.ThrowIfCancellationRequested();
                await using var response = await NativeHttpMediaTransfer.OpenRangeStreamAsync(rangeUri!, rangeHeaders!, position, token)
                    .ConfigureAwait(false);
                if (response.StatusCode != 206 || response.RangeStart != position ||
                    response.TotalLength is not { } total || total != length)
                {
                    lock (bytesGate) supportsRanges = false;
                    return;
                }
                var buffer = new byte[NativeAvioHttpTransport.BufferCapacity];
                long offset = position;
                while (offset < length)
                {
                    token.ThrowIfCancellationRequested();
                    int limit = (int)Math.Min(buffer.Length, length - offset);
                    int read = await response.Content.ReadAsync(buffer.AsMemory(0, limit), token).ConfigureAwait(false);
                    if (read == 0) break;
                    SafeFileHandle handle;
                    lock (bytesGate)
                    {
                        if (partHandle is null || bodyComplete || published || disposed != 0) return;
                        handle = partHandle!;
                    }
                    await RandomAccess.WriteAsync(handle, buffer.AsMemory(0, read), offset, token).ConfigureAwait(false);
                    lock (bytesGate)
                    {
                        AddIntervalLocked(offset, offset + read);
                        RecomputePrefixLocked();
                        if (ReferenceEquals(rangeCancellation, cancellation))
                            rangeFrontier = offset + read;
                    }
                    offset += read;
                    Pulse();
                }
                if (offset < length) lock (bytesGate) supportsRanges = false;
            }
            catch (OperationCanceledException) { }
            catch (Exception) { lock (bytesGate) supportsRanges = false; }
        }
        internal async Task StopRangesAsync()
        {
            while (true)
            {
                CancellationTokenSource[] cancellations;
                Task[] running;
                lock (bytesGate)
                {
                    supportsRanges = false;
                    partHandle = null;
                    rangeCancellation = null;
                    rangeTask = null;
                    rangePosition = -1;
                    rangeFrontier = -1;
                    activeRangeTasks.RemoveWhere(task => task.IsCompleted);
                    if (activeRangeTasks.Count == 0) return;
                    cancellations = activeRangeCancellations.ToArray();
                    running = activeRangeTasks.ToArray();
                }
                foreach (var cts in cancellations)
                {
                    try { cts.Cancel(); } catch (ObjectDisposedException) { }
                }
                await Task.WhenAll(running).ConfigureAwait(false);
            }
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
                        available = owner.AvailableFromLocked(position);
                        if (available <= 0) owner.dataSignal.Reset();
                    }
                    if (available > 0) return ReadAvailable(destination, available, cancellationToken);
                    owner.TryStartRange(position);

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
                    lock (owner.bytesGate)
                    {
                        available = owner.AvailableFromLocked(position);
                        signal = owner.changed.Task;
                    }
                    if (available > 0) return ReadAvailable(buffer.Span, available, cancellationToken);
                    owner.TryStartRange(position);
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
