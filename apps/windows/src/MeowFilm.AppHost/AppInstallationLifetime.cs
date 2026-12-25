using System.Security.Cryptography;
using System.Text;
using System.IO.Pipes;

namespace MeowFilm.AppHost;

/// <summary>Coordinates only installer admission and the lifetime of this user's App processes.</summary>
public static class AppInstallationLifetime
{
    // Keep this handle until process termination, including real startup/close cleanup.
    private static Mutex? running;
    private static string? wakeName;
    private static Action? wakePrimary;
    private static CancellationTokenSource? pipeLifetime;

    public static bool TryEnter(string userDataPath, Action? wake = null)
    {
        string normalized = Path.TrimEndingDirectorySeparator(Path.GetFullPath(userDataPath));
        string prefix = @"Local\meowfilm-" + Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(normalized.ToUpperInvariant())));
        using var admission = new Mutex(false, prefix + "-Maintenance");
        try
        {
            if (!admission.WaitOne(0)) return false;
        }
        catch (AbandonedMutexException) { } // The abandoned mutex has been acquired.
        try
        {
            if (running is not null) return true;
            var candidate = new Mutex(true, prefix + "-Running", out bool acquired);
            if (!acquired)
            {
                candidate.Dispose();
                using var client = new NamedPipeClientStream(".", prefix[6..] + "-Wake", PipeDirection.Out, PipeOptions.CurrentUserOnly);
                client.Connect(1500);
                return false;
            }
            running = candidate;
            wakeName = prefix[6..] + "-Wake";
            wakePrimary = wake;
            pipeLifetime = new CancellationTokenSource();
            _ = ListenAsync(wakeName, pipeLifetime.Token);
            return true;
        }
        finally { admission.ReleaseMutex(); }
    }

    public static void SetWakeHandler(Action wake) => wakePrimary = wake;

    private static async Task ListenAsync(string name, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            await using var server = new NamedPipeServerStream(name, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            await server.WaitForConnectionAsync(token);
            wakePrimary?.Invoke();
        }
    }
}
