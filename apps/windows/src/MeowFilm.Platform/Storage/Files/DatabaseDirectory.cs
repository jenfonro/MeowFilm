using System;
using System.IO;
using System.Buffers.Binary;
using Microsoft.Win32.SafeHandles;

namespace MeowFilm.Platform.Storage;

/// <summary>Holds the database directory root and file open handle while SQLite owns WAL/SHM/journal cleanup.</summary>
public sealed class DatabaseDirectory : IDisposable
{
    private SafeFileHandle? database;
    public string DatabasePath { get; }
    public bool Created { get; private set; }

    public DatabaseDirectory(string databaseRoot, string fileName)
    {
        if (!OperatingSystem.IsWindows()) throw new StorageException(StorageError.Unavailable);
        if (fileName is not (NativeDatabase.DataFileName or NativeDatabase.CacheFileName))
            throw new StorageException(StorageError.InvalidRequest);
        DatabasePath = Path.Combine(WindowsStorageFiles.EnsureDirectory(databaseRoot), fileName);
    }

    // The coordinator holds role-specific initialize lock before checking or creating this name.
    public void OpenDatabase()
    {
        try
        {
            database = WindowsStorageFiles.OpenHandle(DatabasePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, allowMissing: true);
            Created = database is null;
            if (Created)
            {
                foreach (string suffix in new[] { "-wal", "-shm", "-journal" })
                {
                    if (File.Exists(DatabasePath + suffix))
                        throw new StorageException(StorageError.Corrupt);
                }
                database = WindowsStorageFiles.OpenHandle(DatabasePath, FileMode.CreateNew, FileAccess.ReadWrite,
                    FileShare.ReadWrite, options: FileOptions.WriteThrough)!;
            }
            else if (WindowsStorageFiles.FileLength(database!) == 0)
            {
                throw new StorageException(StorageError.Corrupt);
            }
            else CheckWal(DatabasePath + "-wal");
        }
        catch { Dispose(); throw; }
    }

    private static void CheckWal(string path)
    {
        if (!File.Exists(path) || new FileInfo(path).Length == 0) return;
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        Span<byte> header = stackalloc byte[32];
        if (stream.Read(header) != header.Length) throw new StorageException(StorageError.Corrupt);
        uint magic = BinaryPrimitives.ReadUInt32BigEndian(header);
        bool little = magic == 0x377F0682;
        if (!little && magic != 0x377F0683) throw new StorageException(StorageError.Corrupt);
        uint pageSize = BinaryPrimitives.ReadUInt32BigEndian(header.Slice(8, 4));
        if (BinaryPrimitives.ReadUInt32BigEndian(header.Slice(4, 4)) != 3007000 || pageSize < 512 || pageSize > 65536 || (pageSize & (pageSize - 1)) != 0)
            throw new StorageException(StorageError.Corrupt);
        uint s1 = 0, s2 = 0;
        for (int i = 0; i < 24; i += 8) { s1 += ReadWord(header, i, little) + s2; s2 += ReadWord(header, i + 4, little) + s1; }
        if (s1 != BinaryPrimitives.ReadUInt32BigEndian(header.Slice(24, 4)) || s2 != BinaryPrimitives.ReadUInt32BigEndian(header.Slice(28, 4)))
            throw new StorageException(StorageError.Corrupt);
    }

    private static uint ReadWord(ReadOnlySpan<byte> bytes, int offset, bool little) => little
        ? BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(offset, 4))
        : BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset, 4));

    public void Check()
    {
        if (database is null) throw new StorageException(StorageError.Closed);
    }

    public void DeleteFailedCreation()
    {
        if (!Created) return;
        database?.Dispose();
        database = null;
        foreach (string suffix in new[] { "", "-wal", "-shm", "-journal" })
        {
            try
            {
                string path = DatabasePath + suffix;
                if (File.Exists(path)) File.Delete(path);
            }
            catch { }
        }
    }

    public void Dispose()
    {
        database?.Dispose(); database = null;
    }
}
