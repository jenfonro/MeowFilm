using System.Diagnostics;
using System.Globalization;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;

namespace MeowFilm.Platform.Debug;

public sealed class DebugDiagnostics : IDisposable
{
    private const int ExceptionRingCapacity = 512;
    [ThreadStatic] private static bool inExceptionHandler;

    private readonly DebugSession session;
    private readonly object exceptionGate = new();
    private readonly Queue<CapturedException> exceptionRing = new(ExceptionRingCapacity);
    private readonly SemaphoreSlim dumpGate = new(1, 1);
    private long exceptionCounter;
    private int dumpCounter;
    private volatile bool firstChanceEnabled;
    private int disposed;

    public DebugDiagnostics(DebugSession session)
    {
        this.session = session;
        firstChanceEnabled = session.FirstChanceExceptions;
        session.FirstChanceChanged += OnFirstChanceChanged;
        if (firstChanceEnabled) AppDomain.CurrentDomain.FirstChanceException += OnFirstChanceException;
        AppDomain.CurrentDomain.UnhandledException += OnUnhandledException;
        TaskScheduler.UnobservedTaskException += OnUnobservedTaskException;
    }

    public void RecordException(string kind, Exception exception, string? source = null)
    {
        if (Volatile.Read(ref disposed) != 0 || inExceptionHandler) return;
        inExceptionHandler = true;
        try
        {
            var corr = DebugLog.Correlation;
            var item = new CapturedException(
                Seq: Interlocked.Increment(ref exceptionCounter),
                Ts: DateTimeOffset.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture),
                Kind: kind,
                Source: source ?? "app",
                ThreadId: Environment.CurrentManagedThreadId,
                Type: exception.GetType().FullName ?? exception.GetType().Name,
                Message: exception.Message,
                Stack: exception.StackTrace ?? Environment.StackTrace,
                OpId: corr?.OpId,
                TraceId: corr?.TraceId);
            lock (exceptionGate)
            {
                if (exceptionRing.Count >= ExceptionRingCapacity) exceptionRing.Dequeue();
                exceptionRing.Enqueue(item);
            }
            var level = kind == "first_chance" ? "debug" : "error";
            session.Write(level, DebugCategories.Diagnostics, "exception." + kind, "exception.captured",
                new { kind, source = item.Source, threadId = item.ThreadId, exceptionSeq = item.Seq },
                opId: item.OpId, traceId: item.TraceId, error: exception);
        }
        catch (Exception diagnosticError) { Console.Error.WriteLine($"Debug diagnostics failed: {diagnosticError}"); }
        finally { inExceptionHandler = false; }
    }

    public object GetExceptions(int limit, string kind)
    {
        limit = Math.Clamp(limit, 1, ExceptionRingCapacity);
        var normalizedKind = string.IsNullOrWhiteSpace(kind) ? "all" : kind.Trim().ToLowerInvariant();
        if (normalizedKind is not ("all" or "first_chance" or "unhandled" or "unobserved" or "handled_api"))
            throw DebugApiException.InvalidArgument($"Invalid exception kind: '{kind}' (expected all|first_chance|unhandled|unobserved).");
        CapturedException[] snapshot;
        lock (exceptionGate) snapshot = exceptionRing.ToArray();
        IEnumerable<CapturedException> filtered = normalizedKind == "all"
            ? snapshot
            : snapshot.Where(e => string.Equals(e.Kind, normalizedKind, StringComparison.OrdinalIgnoreCase));
        var items = filtered.TakeLast(limit).Select(e => new
        {
            seq = e.Seq,
            ts = e.Ts,
            kind = e.Kind,
            source = e.Source,
            threadId = e.ThreadId,
            type = e.Type,
            message = e.Message,
            stack = e.Stack,
            opId = e.OpId,
            traceId = e.TraceId
        }).ToArray();
        return new
        {
            firstChanceEnabled,
            totalCaptured = Interlocked.Read(ref exceptionCounter),
            count = items.Length,
            items
        };
    }

    public async Task<object> GetSummaryAsync(IDebugRuntimeHost? runtime, CancellationToken cancellationToken)
    {
        var nativeSnapshot = CaptureNativeMemorySnapshot();
        var leases = DebugLeaseRegistry.Snapshot();
        var caches = await DebugCacheRegistry.SnapshotAsync(cancellationToken).ConfigureAwait(false);
        var nodeSummary = await ForwardNodeOrUnavailableAsync(runtime, HttpMethod.Get, "/v1/debug/diagnostics",
            null, 10, cancellationToken).ConfigureAwait(false);

        var result = new
        {
            platform = "windows",
            pid = Environment.ProcessId,
            uptimeMs = Math.Round(session.UptimeMs, 3),
            native = nativeSnapshot,
            leases,
            caches,
            exceptionsCaptured = Interlocked.Read(ref exceptionCounter),
            firstChanceEnabled,
            node = nodeSummary
        };
        DebugLog.Info(DebugCategories.Diagnostics, "summary", "diag.summary", nativeSnapshot);
        return result;
    }

    public async Task<object> GetThreadsAsync(IDebugShellHost? shell, IDebugRuntimeHost? runtime, CancellationToken cancellationToken)
    {
        using var proc = Process.GetCurrentProcess();
        proc.Refresh();
        var osThreads = new List<object>();
        foreach (ProcessThread thread in proc.Threads)
        {
            using (thread)
            {
                try
                {
                    var waitReason = ReadThreadValue(() => thread.ThreadState == System.Diagnostics.ThreadState.Wait ? thread.WaitReason.ToString() : null);
                    var userMs = ReadThreadValue(() => Math.Round(thread.UserProcessorTime.TotalMilliseconds, 2));
                    var totalMs = ReadThreadValue(() => Math.Round(thread.TotalProcessorTime.TotalMilliseconds, 2));
                    osThreads.Add(new
                    {
                        id = thread.Id, state = thread.ThreadState.ToString(), waitReason,
                        basePriority = thread.BasePriority, currentPriority = thread.CurrentPriority,
                        userProcessorTimeMs = userMs, totalProcessorTimeMs = totalMs
                    });
                }
                catch (Exception diagnosticError) { Console.Error.WriteLine($"Debug diagnostics failed: {diagnosticError}"); }
            }
        }

        ThreadPool.GetAvailableThreads(out int availWorkers, out int availIo);
        ThreadPool.GetMaxThreads(out int maxWorkers, out int maxIo);
        ThreadPool.GetMinThreads(out int minWorkers, out int minIo);

        object? uiProbe = null;
        if (shell is not null)
        {
            try
            {
                using var probeTimeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                probeTimeout.CancelAfter(TimeSpan.FromSeconds(5));
                uiProbe = await shell.ProbeUiThreadAsync(probeTimeout.Token).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                uiProbe = new { responsive = false, error = ex.GetType().Name, message = ex.Message };
            }
        }

        var nodeInfo = await ForwardNodeOrUnavailableAsync(runtime, HttpMethod.Get, "/v1/debug/diagnostics",
            null, 5, cancellationToken).ConfigureAwait(false);

        return new
        {
            pid = Environment.ProcessId,
            osThreadCount = osThreads.Count,
            osThreads,
            threadPool = new
            {
                threadCount = ThreadPool.ThreadCount,
                pendingWorkItemCount = ThreadPool.PendingWorkItemCount,
                completedWorkItemCount = ThreadPool.CompletedWorkItemCount,
                activeWorkers = maxWorkers - availWorkers,
                maxWorkers,
                minWorkers,
                activeIo = maxIo - availIo,
                maxIo,
                minIo
            },
            uiThread = uiProbe,
            diagnosticThreadStack = Environment.StackTrace,
            node = nodeInfo
        };
    }

    public async Task<object> RunGcAsync(IDebugRuntimeHost? runtime, CancellationToken cancellationToken)
    {
        var before = CaptureNativeMemorySnapshot();
        var started = Stopwatch.GetTimestamp();
        var clearedMemoryCaches = DebugCacheRegistry.ClearMemoryCaches();
        GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true, compacting: true);
        GC.WaitForPendingFinalizers();
        GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true, compacting: true);
        var elapsedMs = Stopwatch.GetElapsedTime(started).TotalMilliseconds;
        var after = CaptureNativeMemorySnapshot();

        var nodeGc = await ForwardNodeOrUnavailableAsync(runtime, HttpMethod.Post, "/v1/debug/gc",
            new { }, 15, cancellationToken).ConfigureAwait(false);

        var result = new
        {
            native = new
            {
                durationMs = Math.Round(elapsedMs, 3),
                clearedMemoryCaches,
                before,
                after
            },
            node = nodeGc
        };
        DebugLog.Info(DebugCategories.Diagnostics, "gc", "diag.gc", result, durationMs: elapsedMs);
        return result;
    }

    private static T? ReadThreadValue<T>(Func<T> read)
    {
        try { return read(); }
        catch (Exception diagnosticError) { Console.Error.WriteLine($"Debug diagnostics failed: {diagnosticError}"); return default; }
    }

    private static async Task<object> ForwardNodeOrUnavailableAsync(IDebugRuntimeHost? runtime, HttpMethod method,
        string path, object? body, int timeoutSeconds, CancellationToken cancellationToken)
    {
        if (runtime is null || !runtime.IsConnected) return new { available = false, reason = "RUNTIME_UNAVAILABLE" };
        var forward = await runtime.SendNodeDebugRequestAsync(method, path, body,
            TimeSpan.FromSeconds(timeoutSeconds), cancellationToken).ConfigureAwait(false);
        return forward.ToDiagnosticSection();
    }

    public async Task<object> WriteMinidumpAsync(string mode, CancellationToken cancellationToken)
    {
        var normalized = string.IsNullOrWhiteSpace(mode) ? "mini" : mode.Trim().ToLowerInvariant();
        if (normalized is not ("mini" or "heap"))
            throw DebugApiException.InvalidArgument($"Invalid dump mode: '{mode}' (expected 'mini' or 'heap').");

        if (Volatile.Read(ref disposed) != 0)
            throw new ObjectDisposedException(nameof(DebugDiagnostics));
        await dumpGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        bool releaseOnThread = false;
        try
        {
            if (Volatile.Read(ref disposed) != 0)
                throw new ObjectDisposedException(nameof(DebugDiagnostics));
            Directory.CreateDirectory(session.DumpsDir);
            var seqNum = Interlocked.Increment(ref dumpCounter);
            var fileName = $"{DateTimeOffset.UtcNow:yyyyMMdd'T'HHmmssfff'Z'}-{seqNum:D3}-{normalized}.dmp";
            var fullPath = Path.Combine(session.DumpsDir, fileName);
            var relativePath = "dumps/" + fileName;
            var started = Stopwatch.GetTimestamp();

            // Self-minidump runs on a dedicated OS thread so thread stacks are clean and non-deadlocking.
            // Keep dumpGate held until MiniDumpWriteDump actually finishes, even if the caller cancels.
            var tcs = new TaskCompletionSource<long>(TaskCreationOptions.RunContinuationsAsynchronously);
            var dumpThread = new Thread(() =>
            {
                try
                {
                    uint flags = normalized == "heap"
                        ? (MiniDumpWithFullMemory | MiniDumpWithHandleData | MiniDumpWithThreadInfo | MiniDumpWithUnloadedModules)
                        : (MiniDumpNormal | MiniDumpWithDataSegs | MiniDumpWithHandleData | MiniDumpWithThreadInfo | MiniDumpWithUnloadedModules);
                    using var fs = new FileStream(fullPath, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                    using var proc = Process.GetCurrentProcess();
                    bool ok = MiniDumpWriteDump(proc.Handle, (uint)proc.Id, fs.SafeFileHandle, flags, 0, 0, 0);
                    if (!ok)
                    {
                        int err = Marshal.GetLastWin32Error();
                        throw new InvalidOperationException($"MiniDumpWriteDump failed with Win32 error {err}.");
                    }
                    fs.Flush(true);
                    tcs.TrySetResult(fs.Length);
                }
                catch (Exception ex)
                {
                    try { if (File.Exists(fullPath)) File.Delete(fullPath); } catch (Exception diagnosticError) { Console.Error.WriteLine($"Debug diagnostics failed: {diagnosticError}"); }
                    tcs.TrySetException(ex);
                }
                finally
                {
                    ReleaseDumpGate();
                }
            }) { IsBackground = true, Name = "meowfilm-debug-minidump" };
            releaseOnThread = true;
            try { dumpThread.Start(); }
            catch
            {
                releaseOnThread = false;
                throw;
            }

            var bytes = await tcs.Task.WaitAsync(cancellationToken).ConfigureAwait(false);
            var elapsedMs = Stopwatch.GetElapsedTime(started).TotalMilliseconds;
            var result = new
            {
                mode = normalized,
                file = relativePath,
                fullPath,
                bytes,
                durationMs = Math.Round(elapsedMs, 3)
            };
            DebugLog.Info(DebugCategories.Diagnostics, "dump", "diag.dump", result, durationMs: elapsedMs);
            return result;
        }
        finally
        {
            if (!releaseOnThread) ReleaseDumpGate();
        }
    }

    private void ReleaseDumpGate() => dumpGate.Release();

    private static object CaptureNativeMemorySnapshot()
    {
        using var proc = Process.GetCurrentProcess();
        proc.Refresh();
        var gcInfo = GC.GetGCMemoryInfo();
        long gcLohSizeBytes = gcInfo.GenerationInfo.Length > 3 ? gcInfo.GenerationInfo[3].SizeAfterBytes : 0;
        return new
        {
            workingSetBytes = proc.WorkingSet64,
            privateMemoryBytes = proc.PrivateMemorySize64,
            virtualMemoryBytes = proc.VirtualMemorySize64,
            pagedMemoryBytes = proc.PagedMemorySize64,
            managedHeapBytes = GC.GetTotalMemory(forceFullCollection: false),
            gcHeapSizeBytes = gcInfo.HeapSizeBytes,
            gcFragmentedBytes = gcInfo.FragmentedBytes,
            gcTotalCommittedBytes = gcInfo.TotalCommittedBytes,
            gcGen0Count = GC.CollectionCount(0),
            gcGen1Count = GC.CollectionCount(1),
            gcGen2Count = GC.CollectionCount(2),
            gcTotalPauseDurationMs = Math.Round(GC.GetTotalPauseDuration().TotalMilliseconds, 3),
            gcTotalAllocatedBytes = GC.GetTotalAllocatedBytes(precise: false),
            gcLohSizeBytes,
            threadCount = proc.Threads.Count,
            handleCount = proc.HandleCount
        };
    }

    private void OnFirstChanceChanged(bool enabled) => firstChanceEnabled = enabled;

    private void OnFirstChanceException(object? sender, FirstChanceExceptionEventArgs e)
    {
        if (!firstChanceEnabled || e.Exception is null) return;
        RecordException("first_chance", e.Exception, "AppDomain.FirstChance");
    }

    private void OnUnhandledException(object sender, UnhandledExceptionEventArgs e)
    {
        if (e.ExceptionObject is Exception ex)
            RecordException("unhandled", ex, e.IsTerminating ? "AppDomain.Unhandled(terminating)" : "AppDomain.Unhandled");
    }

    private void OnUnobservedTaskException(object? sender, UnobservedTaskExceptionEventArgs e)
    {
        RecordException("unobserved", e.Exception, "TaskScheduler.Unobserved");
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        session.FirstChanceChanged -= OnFirstChanceChanged;
        AppDomain.CurrentDomain.FirstChanceException -= OnFirstChanceException;
        AppDomain.CurrentDomain.UnhandledException -= OnUnhandledException;
        TaskScheduler.UnobservedTaskException -= OnUnobservedTaskException;
        // The managed-only semaphore stays valid for admitted callers and the dump thread
        // to release it after shutdown; no AvailableWaitHandle is created.
    }

    private const uint MiniDumpNormal = 0x00000000;
    private const uint MiniDumpWithDataSegs = 0x00000001;
    private const uint MiniDumpWithFullMemory = 0x00000002;
    private const uint MiniDumpWithHandleData = 0x00000004;
    private const uint MiniDumpWithUnloadedModules = 0x00000020;
    private const uint MiniDumpWithThreadInfo = 0x00001000;

    [DllImport("dbghelp.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool MiniDumpWriteDump(
        nint hProcess,
        uint processId,
        SafeHandle hFile,
        uint dumpType,
        nint exceptionParam,
        nint userStreamParam,
        nint callbackParam);

    private sealed record CapturedException(
        long Seq,
        string Ts,
        string Kind,
        string Source,
        int ThreadId,
        string Type,
        string Message,
        string Stack,
        string? OpId,
        string? TraceId);
}
