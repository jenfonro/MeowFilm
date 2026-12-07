// SPDX-License-Identifier: GPL-3.0-only
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace MeowFilm.Capabilities.Accounts;

/// <summary>Explicit user-file capability. Ordinary DTO serialization never exposes the file bytes.</summary>
[DebuggerDisplay("MusicAccountTransferFile (redacted)")]
public sealed class MusicAccountTransferFile : IDisposable
{
    [DebuggerBrowsable(DebuggerBrowsableState.Never)] private byte[]? bytes;
    internal MusicAccountTransferFile(byte[] bytes) { this.bytes = bytes; }
    public static async Task<MusicAccountTransferFile> ReadAsync(Stream source, CancellationToken token = default)
    {
        using var buffer = new MemoryStream();
        byte[] chunk = new byte[16384];
        try
        {
            while (true)
            {
                int count = await source.ReadAsync(chunk, token).ConfigureAwait(false);
                if (count == 0) break;
                buffer.Write(chunk, 0, count);
            }
            return new(buffer.ToArray());
        }
        catch (OperationCanceledException) { throw; }
        catch { throw new MusicAccountException("TRANSFER_FILE"); }
    }
    public async Task WriteAsync(Stream destination, CancellationToken token = default)
    {
        ObjectDisposedException.ThrowIf(bytes is null, this);
        try
        {
            await destination.WriteAsync(bytes, token).ConfigureAwait(false);
            await destination.FlushAsync(token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { throw; }
        catch { throw new MusicAccountException("TRANSFER_FILE"); }
    }
    internal List<MusicAccountTransferEntry> Decode()
    {
        ObjectDisposedException.ThrowIf(bytes is null, this);
        try
        {
            // UTF-8 BOM is a file encoding marker, not part of the JSON root.
            int offset = bytes.AsSpan().StartsWith(new byte[] { 0xef, 0xbb, 0xbf }) ? 3 : 0;
            using var document = JsonDocument.Parse(bytes.AsMemory(offset));
            var root = document.RootElement;
            AccountRules.Required(root, ["format", "version", "accounts"], "TRANSFER_FORMAT");
            AccountRules.Require(root.GetProperty("format").ValueKind == JsonValueKind.String &&
                root.GetProperty("format").GetString() == "meowfilm.music-accounts" &&
                root.GetProperty("version").ValueKind == JsonValueKind.Number &&
                root.GetProperty("version").TryGetDouble(out var version) && version == 1, "TRANSFER_FORMAT");
            return MusicAccountTransfer.Decode(root.GetProperty("accounts")).ToList();
        }
        catch (MusicAccountException) { throw; }
        catch { throw new MusicAccountException("TRANSFER_FORMAT"); }
    }
    internal static MusicAccountTransferFile Encode(IReadOnlyList<MusicAccountTransferEntry> entries)
    {
        var root = new System.Text.Json.Nodes.JsonObject
        {
            ["format"] = "meowfilm.music-accounts", ["version"] = 1,
            ["accounts"] = MusicAccountTransfer.Encode(entries)
        };
        return new(System.Text.Encoding.UTF8.GetBytes(root.ToJsonString()));
    }
    public void Dispose()
    {
        bytes = null;
    }
    public override string ToString() => "MusicAccountTransferFile (redacted)";
}

[DebuggerDisplay("MusicAccountTransferEntry (redacted)")]
public sealed class MusicAccountTransferEntry(string platform, string userId, Dictionary<string, string> fields)
{
    public string Platform { get; } = platform;
    public string UserId { get; } = userId;
    [JsonIgnore, DebuggerBrowsable(DebuggerBrowsableState.Never)] public IReadOnlyDictionary<string, string> Credentials => Fields;
    [DebuggerBrowsable(DebuggerBrowsableState.Never)] internal Dictionary<string, string> Fields { get; } = fields;
    public override string ToString() => "MusicAccountTransferEntry (redacted)";
}

public enum MusicAccountTransferPolicy { Skip, Overwrite, Cancel }
public sealed record MusicAccountTransferConflict(string Platform);
public sealed record MusicAccountTransferItem(string Platform, string Status, string? Code = null);
public sealed record MusicAccountTransferSummary(IReadOnlyList<MusicAccountTransferItem> Items);

/// <summary>One owner, one preparation baseline, one policy choice. Holds no public credentials.</summary>
[DebuggerDisplay("MusicAccountTransferPlan (redacted)")]
public sealed class MusicAccountTransferPlan : IDisposable
{
    [DebuggerBrowsable(DebuggerBrowsableState.Never)] internal List<MusicAccountTransferEntry> Entries { get; }
    [DebuggerBrowsable(DebuggerBrowsableState.Never)] internal Dictionary<string, (StoredAccount Account, object Identity)> Baselines { get; }
    internal MusicAccountOwner Owner { get; }
    internal bool Consumed;
    [JsonIgnore] public IReadOnlyList<MusicAccountTransferConflict> Conflicts { get; }
    internal MusicAccountTransferPlan(MusicAccountOwner owner, List<MusicAccountTransferEntry> entries,
        Dictionary<string, (StoredAccount, object)> baselines, IReadOnlyList<MusicAccountTransferConflict> conflicts)
    { Owner = owner; Entries = entries; Baselines = baselines; Conflicts = conflicts; }
    public void Dispose()
    {
        lock (this)
        {
            Consumed = true;
            foreach (var entry in Entries) entry.Fields.Clear();
            Entries.Clear(); Baselines.Clear();
        }
    }
    public override string ToString() => "MusicAccountTransferPlan (redacted)";
}
