using System.Text.Json;

namespace MeowFilm.Core.Runtime;

public interface IRuntimeClient
{
    /// <summary>Returns the validated complete {ok, contract, value|code} HTTP envelope.</summary>
    Task<JsonElement> CallAsync(string method, object? parameters = null, CancellationToken cancellationToken = default);
    /// <summary>Adapter-confirmed read of a mixed-action endpoint. Only the App client
    /// can reissue it once after a disconnected physical session.</summary>
    Task<JsonElement> CallReadAsync(string method, object parameters, CancellationToken token,
        TimeSpan? timeout = null, CancellationToken admission = default) =>
        timeout is { } deadline ? CallAsync(method, parameters, deadline, token) : CallAsync(method, parameters, token);
    /// <summary>Overrides the deadline for one HTTP call; does not change the host default.</summary>
    Task<JsonElement> CallAsync(string method, object? parameters, TimeSpan timeout,
        CancellationToken cancellationToken = default) => throw new BridgeException("METHOD_UNAVAILABLE");
    /// <summary>Borrows source until the returned task settles, including cancellation;
    /// returns the validated complete HTTP envelope.</summary>
    Task<JsonElement> UploadSourceAsync(string module, string installationId, long sourceRevision,
        ReadOnlyMemory<byte> source, string? basename = null, CancellationToken cancellationToken = default);
    /// <summary>Observes current snapshots only. Disposing the enumerator releases its HTTP
    /// subscription, never the App runtime or the business session.</summary>
    IAsyncEnumerable<JsonElement> EventsAsync(string module, Guid sessionId, long after = 0,
        CancellationToken cancellationToken = default) => throw new BridgeException("METHOD_UNAVAILABLE");
}

/// <summary>Read-only observation of final App runtime shutdown; does not grant disposal.</summary>
public interface IRuntimeLifetime
{
    /// <summary>Null until final shutdown begins, then the same physical-drain task with any failure retained.
    /// Closed state or epoch revocation alone is not a successful shutdown receipt.</summary>
    Task? ShutdownCompletion { get; }
}

/// <summary>A runtime factory's awaited cleanup failed before session ownership could transfer.
/// The factory retains cleanup ownership; retirement must preserve failure without disposing again.</summary>
public sealed class RuntimeStartupCleanupException : Exception
{
    public RuntimeStartupCleanupException() : base("INTERNAL") { }
}

/// <summary>An App-owned script connection; callers never own its lifetime.</summary>
public interface IRuntimeSession : IRuntimeClient, IRuntimeImageClient, IRuntimeConnectionSource, IAsyncDisposable
{
    bool IsConnected { get; }
    int ProcessId { get; }
    string BaseUrl { get; }
    Task<MeowFilm.Core.Debug.DebugNodeInvokeResult> InvokeDebugRawAsync(string path, JsonElement? input,
        TimeSpan timeout, CancellationToken cancellationToken);
    Task<MeowFilm.Core.Debug.DebugNodeForwardResult> SendNodeDebugRequestAsync(HttpMethod method, string path,
        object? body, TimeSpan timeout, CancellationToken cancellationToken);
}

/// <summary>
/// Borrowed from one verified App runtime epoch. Client never reconnects; the
/// process/epoch owner revokes this capability, not the capturing view.
/// </summary>
public sealed record RuntimeConnection(IRuntimeClient Client, Uri BusinessOrigin, CancellationToken Revoked);

public interface IRuntimeConnectionSource
{
    Task<RuntimeConnection> CaptureConnectionAsync(CancellationToken cancellationToken = default);
}

public sealed record RuntimeModule(string Id, string Version);

/// <summary>Image bytes from a validated runtime-relative reference, without HTTP access credentials.
/// Completion includes physical response disposal, including cancellation.</summary>
public interface IRuntimeImageClient
{
    /// <summary>Reads the complete image; cache admission belongs to the consumer.</summary>
    Task<byte[]> ReadImageAsync(string reference, CancellationToken cancellationToken = default);
}
