using System.IO;

namespace MeowFilm.Platform.Storage;

/// <summary>Local resource file directory with UUID naming and atomic staged writes.</summary>
public sealed class RawResourceDirectory
{
    private readonly string directory;

    public RawResourceDirectory(string productRoot, string name)
    {
        if (name.Length is < 1 or > 64 || name.Any(c => !char.IsAsciiLetterOrDigit(c) && c != '-'))
            throw new StorageException(StorageError.InvalidRequest);
        directory = Path.Combine(Path.GetFullPath(productRoot), "resources-v1", name);
        Directory.CreateDirectory(directory);
    }

    private static bool IsValidId(string id) =>
        id.Length == 32 && id.AsSpan().IndexOfAnyExcept("0123456789abcdef") < 0;

    private string PathFor(string id) => Path.Combine(directory, id + ".resource");

    /// <summary>Reads a committed resource file. Missing, invalid, empty, or size-mismatched files self-heal and return null.</summary>
    public byte[]? Read(string id, int expectedBytes)
    {
        if (expectedBytes <= 0 || !IsValidId(id)) return null;
        var path = PathFor(id);
        if (!File.Exists(path)) return null;
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            if (stream.Length <= 0 || stream.Length != expectedBytes)
            {
                stream.Dispose();
                TryDeletePath(path);
                return null;
            }
            var data = new byte[expectedBytes];
            stream.ReadExactly(data);
            return data;
        }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
        catch (IOException)
        {
            TryDeletePath(path);
            return null;
        }
    }

    /// <summary>Atomically stages and commits rebuildable cache bytes without flushing to disk.</summary>
    public async ValueTask<string> WriteAsync(ReadOnlyMemory<byte> bytes, CancellationToken cancellationToken = default)
    {
        if (bytes.IsEmpty) throw new StorageException(StorageError.InvalidRequest);
        Directory.CreateDirectory(directory);
        var id = Guid.NewGuid().ToString("N");
        var target = PathFor(id);
        var stage = Path.Combine(directory, $".{id}.stage");
        try
        {
            await using (var stream = new FileStream(stage, FileMode.CreateNew, FileAccess.Write, FileShare.None, 4096, FileOptions.Asynchronous))
            {
                await stream.WriteAsync(bytes, cancellationToken).ConfigureAwait(false);
            }
            File.Move(stage, target, overwrite: true);
            stage = null!;
            return id;
        }
        finally
        {
            if (stage is not null) TryDeletePath(stage);
        }
    }

    public void Delete(string id)
    {
        if (IsValidId(id))
            TryDeletePath(PathFor(id));
    }

    /// <summary>Deletes unreferenced resource files and any stray or interrupted stage files.</summary>
    public void RemoveUnreferenced(IReadOnlySet<string> ids, bool throwOnError = false)
    {
        if (!Directory.Exists(directory)) return;
        foreach (var entry in Directory.EnumerateFileSystemEntries(directory))
        {
            var name = Path.GetFileName(entry);
            if (IsValidResourceName(name))
            {
                var id = name[..32];
                if (!ids.Contains(id))
                {
                    if (throwOnError) DeletePathStrict(entry);
                    else TryDeletePath(entry);
                }
                continue;
            }
            if (throwOnError) DeleteEntryStrict(entry);
            else TryDeleteEntry(entry);
        }
    }

    private static bool IsValidResourceName(string name) =>
        name.Length == 41 &&
        name.EndsWith(".resource", StringComparison.Ordinal) &&
        name.AsSpan(0, 32).IndexOfAnyExcept("0123456789abcdef") < 0;

    private static void DeletePathStrict(string path)
    {
        if (File.Exists(path)) File.Delete(path);
    }

    private static void DeleteEntryStrict(string path)
    {
        if (Directory.Exists(path)) Directory.Delete(path, recursive: true);
        else if (File.Exists(path)) File.Delete(path);
    }

    private static void TryDeletePath(string path)
    {
        try { File.Delete(path); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static void TryDeleteEntry(string path)
    {
        try
        {
            if (Directory.Exists(path)) Directory.Delete(path, recursive: true);
            else File.Delete(path);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}
