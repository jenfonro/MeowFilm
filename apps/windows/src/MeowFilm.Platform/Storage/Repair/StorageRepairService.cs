using System.Buffers.Binary;
using System.Globalization;
using Microsoft.Data.Sqlite;

namespace MeowFilm.Platform.Storage;

/// <summary>
/// Builds isolated schema-driven repair candidates for both data and cache databases,
/// reconciles resource index boundaries, and scans unknown layout paths for cleanup on commit.
/// </summary>
public sealed class StorageRepairService(string dataRoot)
{
    private static readonly HashSet<string> TopLevelKnownDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        "storage-v1",
        "resources-v1",
        "tmp",
        "music",
        "cat"
    };

    private static readonly HashSet<string> StorageKnownDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        "repair-archive"
    };

    private static readonly HashSet<string> StorageKnownFiles = new(StringComparer.OrdinalIgnoreCase)
    {
        NativeDatabase.DataFileName,
        NativeDatabase.DataFileName + "-wal",
        NativeDatabase.DataFileName + "-shm",
        NativeDatabase.DataFileName + "-journal",
        NativeDatabase.CacheFileName,
        NativeDatabase.CacheFileName + "-wal",
        NativeDatabase.CacheFileName + "-shm",
        NativeDatabase.CacheFileName + "-journal",
        "data-initialize.lock",
        "data-maintenance.lock",
        "cache-initialize.lock",
        "cache-maintenance.lock"
    };

    private static readonly HashSet<string> ResourceKnownDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        "artwork",
        "music-audio",
        "film-video"
    };

    private static readonly HashSet<string> MusicKnownDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        "sources"
    };

    private static readonly HashSet<string> CatKnownDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        "sources",
        "volumes"
    };

    private static readonly HashSet<string> MusicKeywords = new(StringComparer.Ordinal)
    {
        "music", "song", "songs", "track", "tracks", "playlist", "playlists",
        "lyric", "lyrics", "audio", "chorus", "singer", "artist", "album",
        "netease", "kugou", "kuwo", "qqmusic", "migu", "lx", "fm"
    };

    private static readonly HashSet<string> FilmKeywords = new(StringComparer.Ordinal)
    {
        "film", "video", "videos", "movie", "movies", "tv", "drama", "episode", "episodes",
        "cat", "catvod", "tmdb", "douban", "danmaku", "pan", "quark", "uc",
        "aliyun", "aliyundrive", "baidu", "pikpak", "vod", "cinema", "subtitle",
        "mpv", "ksplayer", "aether"
    };

    private static readonly HashSet<string> NovelKeywords = new(StringComparer.Ordinal)
    {
        "novel", "book", "books", "bookshelf", "chapter", "chapters",
        "reader", "legado", "booksource", "toc", "purify"
    };

    private static readonly HashSet<string> CommonKeywords = new(StringComparer.Ordinal)
    {
        "app", "setting", "settings", "config", "preference", "preferences",
        "theme", "appearance", "window", "shortcut", "shortcuts", "hotkey",
        "sync", "search", "volume", "cache", "image", "images", "artwork",
        "cover", "storage", "sqlite", "meowfilm"
    };

    private static readonly HashSet<string> CommonExactTables = new(StringComparer.Ordinal)
    {
        "storage_identity",
        "owner_revisions",
        "playback_volume",
        "images",
        "search_history",
        "file_grants"
    };

    private static readonly HashSet<string> CacheResourceIndexTables = new(StringComparer.OrdinalIgnoreCase)
    {
        "cached_images",
        "windows_music_audio_files",
        "film_video_cache_entities",
        "film_video_cache_blocks",
        "film_video_episode_entities"
    };

    private static readonly string[] CompanionSuffixes = ["", "-wal", "-shm", "-journal"];

    private enum PathEntryKind
    {
        Absent,
        RegularFile,
        RegularDirectory,
        FileReparsePoint,
        DirectoryReparsePoint
    }

    private sealed class CleanupPlan
    {
        public List<string> OrphanResourceDirectories { get; } = [];
        public List<string> OrphanResourceFiles { get; } = [];
        public List<string> TransientCleanupPaths { get; } = [];
        public List<string> UnknownCleanupPaths { get; } = [];
    }

    private sealed record PreparedRepairPlan(
        StorageRepairPreview Preview,
        IReadOnlyList<string> OrphanResourceDirectories,
        IReadOnlyList<string> OrphanResourceFiles,
        IReadOnlyList<string> TransientCleanupPaths,
        IReadOnlyList<string> UnknownCleanupPaths);

    private readonly object gate = new();
    private readonly Dictionary<string, PreparedRepairPlan> previews = new(StringComparer.Ordinal);
    private readonly string root = Path.GetFullPath(dataRoot).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
    private readonly string storage = Path.Combine(Path.GetFullPath(dataRoot), "storage-v1");
    private readonly string resources = Path.Combine(Path.GetFullPath(dataRoot), "resources-v1");
    private string StageRoot => Path.Combine(root, "tmp", "storage-repair");

    public async Task<StorageRepairPreview> PreparePreviewAsync(StorageStartupDiagnosis diagnosis, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        Directory.CreateDirectory(StageRoot);
        if (IsRegularDirectory(StageRoot))
        {
            foreach (var old in Directory.EnumerateFileSystemEntries(StageRoot))
                DeleteEntryWithoutFollowingReparsePoints(old);
        }
        lock (gate) previews.Clear();

        string id = Guid.NewGuid().ToString("N");
        string stage = Path.Combine(StageRoot, id);
        Directory.CreateDirectory(stage);

        var items = new List<StorageRepairUnrecognizedItem>();
        var cleanup = new CleanupPlan();

        try
        {
            string dataAction = await PrepareDatabaseCandidateAsync(
                DatabaseRole.Data,
                diagnosis.Data,
                stage,
                items,
                cleanup,
                token).ConfigureAwait(false);

            string cacheAction = await PrepareDatabaseCandidateAsync(
                DatabaseRole.Cache,
                diagnosis.Cache,
                stage,
                items,
                cleanup,
                token).ConfigureAwait(false);

            ScanUnknownFilesystemEntries(cacheAction, items, cleanup, token);

            var categories = GroupByCategory(items);
            int total = categories.Sum(group => group.Count);
            var preview = new StorageRepairPreview(
                id,
                dataAction,
                cacheAction,
                dataAction == "keep_healthy" ? null : "storage-v1/repair-archive",
                categories,
                total);

            var plan = new PreparedRepairPlan(
                preview,
                cleanup.OrphanResourceDirectories.Distinct(StringComparer.OrdinalIgnoreCase).ToArray(),
                cleanup.OrphanResourceFiles.Distinct(StringComparer.OrdinalIgnoreCase).ToArray(),
                cleanup.TransientCleanupPaths.Distinct(StringComparer.OrdinalIgnoreCase).ToArray(),
                cleanup.UnknownCleanupPaths.Distinct(StringComparer.OrdinalIgnoreCase).ToArray());

            lock (gate) previews[id] = plan;
            return preview;
        }
        catch
        {
            TryDeleteStageDirectory(stage);
            throw;
        }
    }

    public async Task CommitPreparedRepairAsync(string repairId, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (repairId.Length != 32 || !IsLowerHex(repairId))
            throw new StorageException(StorageError.InvalidRequest);
        string stage = Path.Combine(StageRoot, repairId);
        PreparedRepairPlan plan;
        lock (gate)
        {
            if (!Directory.Exists(stage) || !previews.TryGetValue(repairId, out var existing))
                throw new StorageException(StorageError.InvalidRequest);
            plan = existing;
        }

        string candidateData = Path.Combine(stage, "candidate-data.sqlite3");
        string candidateCache = Path.Combine(stage, "candidate-cache.sqlite3");
        string liveData = Path.Combine(storage, NativeDatabase.DataFileName);
        string liveCache = Path.Combine(storage, NativeDatabase.CacheFileName);

        bool installData = plan.Preview.DataAction != "keep_healthy";
        bool installCache = plan.Preview.CacheAction != "keep_healthy";

        try
        {
            if (installData)
            {
                if (!File.Exists(candidateData)) throw new StorageException(StorageError.Corrupt);
                await VerifyCandidateAsync(DatabaseRole.Data, candidateData, token).ConfigureAwait(false);
            }
            if (installCache)
            {
                if (!File.Exists(candidateCache)) throw new StorageException(StorageError.Corrupt);
                await VerifyCandidateAsync(DatabaseRole.Cache, candidateCache, token).ConfigureAwait(false);
            }
        }
        catch
        {
            CleanupStageAndRemove(repairId, stage);
            throw;
        }

        string? dataArchiveDir = null;
        var archivedDataFiles = new List<string>();
        bool dataInstalled = false;

        string? cacheBackupDir = null;
        var backedUpCacheFiles = new List<string>();
        bool cacheInstalled = false;

        try
        {
            if (installData || installCache)
                EnsureLiveDirectory(storage);

            if (installData)
            {
                string archiveRoot = Path.Combine(storage, "repair-archive");
                EnsureLiveDirectory(archiveRoot);
                dataArchiveDir = Path.Combine(
                    archiveRoot,
                    DateTime.UtcNow.ToString("yyyyMMddTHHmmssZ") + "-" + repairId[..8]);
                Directory.CreateDirectory(dataArchiveDir);
                foreach (var suffix in CompanionSuffixes)
                {
                    string src = liveData + suffix;
                    switch (GetEntryKind(src))
                    {
                        case PathEntryKind.Absent:
                            continue;
                        case PathEntryKind.RegularFile:
                        {
                            string name = Path.GetFileName(src);
                            File.Move(src, Path.Combine(dataArchiveDir, name));
                            archivedDataFiles.Add(name);
                            break;
                        }
                        case PathEntryKind.FileReparsePoint:
                        case PathEntryKind.DirectoryReparsePoint:
                        case PathEntryKind.RegularDirectory:
                            DeleteEntryWithoutFollowingReparsePoints(src);
                            break;
                    }
                }
                File.Move(candidateData, liveData);
                dataInstalled = true;
            }

            if (installCache)
            {
                cacheBackupDir = Path.Combine(stage, "old-cache-backup");
                Directory.CreateDirectory(cacheBackupDir);
                foreach (var suffix in CompanionSuffixes)
                {
                    string src = liveCache + suffix;
                    switch (GetEntryKind(src))
                    {
                        case PathEntryKind.Absent:
                            continue;
                        case PathEntryKind.RegularFile:
                        {
                            string name = Path.GetFileName(src);
                            File.Move(src, Path.Combine(cacheBackupDir, name));
                            backedUpCacheFiles.Add(name);
                            break;
                        }
                        case PathEntryKind.FileReparsePoint:
                        case PathEntryKind.DirectoryReparsePoint:
                        case PathEntryKind.RegularDirectory:
                            DeleteEntryWithoutFollowingReparsePoints(src);
                            break;
                    }
                }
                File.Move(candidateCache, liveCache);
                cacheInstalled = true;
            }
        }
        catch
        {
            if (cacheInstalled)
            {
                try
                {
                    if (GetEntryKind(liveCache) == PathEntryKind.RegularFile)
                        File.Move(liveCache, candidateCache, overwrite: true);
                }
                catch { }
            }
            if (cacheBackupDir is not null)
            {
                for (int i = backedUpCacheFiles.Count - 1; i >= 0; i--)
                {
                    string name = backedUpCacheFiles[i];
                    string backupFile = Path.Combine(cacheBackupDir, name);
                    if (GetEntryKind(backupFile) == PathEntryKind.RegularFile)
                    {
                        try { File.Move(backupFile, Path.Combine(storage, name), overwrite: false); }
                        catch { }
                    }
                }
            }
            if (dataInstalled)
            {
                try
                {
                    if (GetEntryKind(liveData) == PathEntryKind.RegularFile)
                        File.Move(liveData, candidateData, overwrite: true);
                }
                catch { }
            }
            if (dataArchiveDir is not null)
            {
                for (int i = archivedDataFiles.Count - 1; i >= 0; i--)
                {
                    string name = archivedDataFiles[i];
                    string archivedFile = Path.Combine(dataArchiveDir, name);
                    if (GetEntryKind(archivedFile) == PathEntryKind.RegularFile)
                    {
                        try { File.Move(archivedFile, Path.Combine(storage, name), overwrite: false); }
                        catch { }
                    }
                }
                try
                {
                    if (IsRegularDirectory(dataArchiveDir) && !Directory.EnumerateFileSystemEntries(dataArchiveDir).Any())
                        Directory.Delete(dataArchiveDir, recursive: false);
                }
                catch { }
            }
            CleanupStageAndRemove(repairId, stage);
            throw;
        }

        try
        {
            foreach (var dir in plan.OrphanResourceDirectories)
                EmptyResourceDirectorySafe(dir);
            foreach (var file in plan.OrphanResourceFiles)
                DeletePathSafe(file);
            foreach (var file in plan.TransientCleanupPaths)
                DeletePathSafe(file);
            foreach (var path in plan.UnknownCleanupPaths)
                DeleteUnknownPathSafe(path);
        }
        finally
        {
            CleanupStageAndRemove(repairId, stage);
        }
    }

    public void CancelPreparedRepair(string repairId)
    {
        if (repairId.Length != 32 || !IsLowerHex(repairId)) return;
        string stage = Path.Combine(StageRoot, repairId);
        CleanupStageAndRemove(repairId, stage);
    }

    private void CleanupStageAndRemove(string repairId, string stage)
    {
        lock (gate) previews.Remove(repairId);
        TryDeleteStageDirectory(stage);
    }

    private async Task<string> PrepareDatabaseCandidateAsync(
        DatabaseRole role,
        StorageStartupFault fault,
        string stage,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup,
        CancellationToken token)
    {
        if (fault.ErrorCode is null) return "keep_healthy";

        string scope = role == DatabaseRole.Cache ? "cache" : "data";
        string fileName = role == DatabaseRole.Cache ? NativeDatabase.CacheFileName : NativeDatabase.DataFileName;
        string dbTarget = "storage-v1/" + fileName;
        string sourcePath = Path.Combine(storage, fileName);
        string sourceCopy = Path.Combine(stage, role == DatabaseRole.Cache ? "source-cache.sqlite3" : "source-data.sqlite3");
        string candidatePath = Path.Combine(stage, role == DatabaseRole.Cache ? "candidate-cache.sqlite3" : "candidate-data.sqlite3");

        if (IsRegularFile(sourcePath) && new FileInfo(sourcePath).Length > 0)
        {
            File.Copy(sourcePath, sourceCopy);
            string walPath = sourcePath + "-wal";
            bool walUnreadable = false;
            if (IsRegularFile(walPath) && new FileInfo(walPath).Length > 0)
            {
                if (IsWalHeaderValid(walPath)) File.Copy(walPath, sourceCopy + "-wal");
                else walUnreadable = true;
            }

            var attemptItems = new List<StorageRepairUnrecognizedItem>();
            var attemptCleanup = new CleanupPlan();
            try
            {
                try
                {
                    await ImportRecognizedRowsAsync(role, sourceCopy, candidatePath, attemptItems, attemptCleanup, token).ConfigureAwait(false);
                }
                catch (SourceUnreadableException) when (File.Exists(sourceCopy + "-wal"))
                {
                    DeleteDatabaseAndCompanions(candidatePath);
                    File.Delete(sourceCopy + "-wal");
                    if (File.Exists(sourceCopy + "-shm")) File.Delete(sourceCopy + "-shm");
                    attemptItems.Clear();
                    attemptCleanup = new CleanupPlan();
                    walUnreadable = true;
                    await ImportRecognizedRowsAsync(role, sourceCopy, candidatePath, attemptItems, attemptCleanup, token).ConfigureAwait(false);
                }

                if (walUnreadable)
                    items.Add(CreateItem(scope, StorageRepairItemKinds.WalUnreadable, dbTarget, null));
                items.AddRange(attemptItems);
                MergeCleanup(cleanup, attemptCleanup);
                return "restore_schema_known";
            }
            catch (SourceUnreadableException)
            {
                DeleteDatabaseAndCompanions(candidatePath);
                items.Add(CreateItem(scope, StorageRepairItemKinds.SourceUnreadable, dbTarget, null));
                await CreateEmptyCandidateAsync(role, candidatePath, token).ConfigureAwait(false);
                if (role == DatabaseRole.Cache)
                    MarkAllCacheResourcesOrphan(items, cleanup);
                return "fresh_empty";
            }
        }

        items.Add(CreateItem(scope, StorageRepairItemKinds.SourceUnreadable, dbTarget, null));
        await CreateEmptyCandidateAsync(role, candidatePath, token).ConfigureAwait(false);
        if (role == DatabaseRole.Cache)
            MarkAllCacheResourcesOrphan(items, cleanup);
        return "fresh_empty";
    }

    private static async Task CreateEmptyCandidateAsync(DatabaseRole role, string path, CancellationToken token)
    {
        var schema = StorageSchema.Read(role);
        int appId = role == DatabaseRole.Cache ? NativeDatabase.CacheApplicationId : NativeDatabase.DataApplicationId;
        string syncMode = role == DatabaseRole.Cache ? "NORMAL" : "FULL";

        await using var connection = Open(path, SqliteOpenMode.ReadWriteCreate);
        await connection.OpenAsync(token).ConfigureAwait(false);
        using (var pragmas = connection.CreateCommand())
        {
            pragmas.CommandText = $"PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF; PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA synchronous={syncMode};";
            await pragmas.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }
        await using var transaction = connection.BeginTransaction();
        using (var command = connection.CreateCommand())
        {
            command.Transaction = transaction;
            command.CommandText = schema.Sql +
                $"INSERT INTO storage_identity(singleton,schema_hash) VALUES(1,$hash); PRAGMA application_id={appId}; PRAGMA user_version={NativeDatabase.FormatVersion};";
            command.Parameters.AddWithValue("$hash", schema.Hash);
            await command.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }
        using (var check = connection.CreateCommand())
        {
            check.Transaction = transaction;
            check.CommandText = "PRAGMA integrity_check";
            if ((string?)await check.ExecuteScalarAsync(token).ConfigureAwait(false) != "ok")
                throw new StorageException(StorageError.Corrupt);
        }
        await transaction.CommitAsync(token).ConfigureAwait(false);
        using var seal = connection.CreateCommand();
        seal.CommandText = "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;";
        await seal.ExecuteNonQueryAsync(token).ConfigureAwait(false);
    }

    private static async Task VerifyCandidateAsync(DatabaseRole role, string path, CancellationToken token)
    {
        if (File.Exists(path + "-wal") || File.Exists(path + "-shm") || File.Exists(path + "-journal"))
            throw new StorageException(StorageError.Corrupt);
        int expectedAppId = role == DatabaseRole.Cache ? NativeDatabase.CacheApplicationId : NativeDatabase.DataApplicationId;
        string expectedHash = StorageSchema.Read(role).Hash;

        await using var connection = Open(path, SqliteOpenMode.ReadOnly);
        await connection.OpenAsync(token).ConfigureAwait(false);
        using (var queryOnly = connection.CreateCommand())
        {
            queryOnly.CommandText = "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;";
            await queryOnly.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }
        using var command = connection.CreateCommand();
        command.CommandText = "PRAGMA application_id;";
        if (Convert.ToInt64(await command.ExecuteScalarAsync(token).ConfigureAwait(false)) != expectedAppId)
            throw new StorageException(StorageError.UnsupportedVersion);
        command.CommandText = "PRAGMA user_version;";
        if (Convert.ToInt64(await command.ExecuteScalarAsync(token).ConfigureAwait(false)) != NativeDatabase.FormatVersion)
            throw new StorageException(StorageError.UnsupportedVersion);
        command.CommandText = "SELECT schema_hash FROM storage_identity WHERE singleton=1";
        if ((string?)await command.ExecuteScalarAsync(token).ConfigureAwait(false) != expectedHash)
            throw new StorageException(StorageError.UnsupportedVersion);
        command.CommandText = "PRAGMA quick_check";
        if ((string?)await command.ExecuteScalarAsync(token).ConfigureAwait(false) != "ok")
            throw new StorageException(StorageError.Corrupt);
        command.CommandText = "PRAGMA foreign_key_check";
        await using var rows = await command.ExecuteReaderAsync(token).ConfigureAwait(false);
        if (await rows.ReadAsync(token).ConfigureAwait(false))
            throw new StorageException(StorageError.Corrupt);
    }

    private async Task ImportRecognizedRowsAsync(
        DatabaseRole role,
        string source,
        string candidate,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup,
        CancellationToken token)
    {
        string scope = role == DatabaseRole.Cache ? "cache" : "data";
        var schema = StorageSchema.Read(role);
        int appId = role == DatabaseRole.Cache ? NativeDatabase.CacheApplicationId : NativeDatabase.DataApplicationId;
        string syncMode = role == DatabaseRole.Cache ? "NORMAL" : "FULL";

        await using var dst = Open(candidate, SqliteOpenMode.ReadWriteCreate);
        await dst.OpenAsync(token).ConfigureAwait(false);
        using (var pragmas = dst.CreateCommand())
        {
            pragmas.CommandText = $"PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF; PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA synchronous={syncMode};";
            await pragmas.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }

        await using var tx = dst.BeginTransaction();
        using (var setup = dst.CreateCommand())
        {
            setup.Transaction = tx;
            setup.CommandText = schema.Sql +
                $"INSERT INTO storage_identity(singleton,schema_hash) VALUES(1,$hash); PRAGMA application_id={appId}; PRAGMA user_version={NativeDatabase.FormatVersion};";
            setup.Parameters.AddWithValue("$hash", schema.Hash);
            await setup.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }

        await using var src = Open(source, SqliteOpenMode.ReadOnly);
        var tables = await ReadTableOrder(dst, tx, token).ConfigureAwait(false);
        HashSet<string> sourceTables;
        try
        {
            await src.OpenAsync(token).ConfigureAwait(false);
            using (var pragma = src.CreateCommand())
            {
                pragma.CommandText = "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;";
                await pragma.ExecuteNonQueryAsync(token).ConfigureAwait(false);
            }
            sourceTables = await ReadTables(src, token).ConfigureAwait(false);
        }
        catch (SqliteException error)
        {
            throw new SourceUnreadableException(error);
        }

        foreach (var unknown in sourceTables.Except(tables, StringComparer.Ordinal))
        {
            long? rowCount = await TryCountRowsForReport(src, unknown, token).ConfigureAwait(false);
            items.Add(CreateItem(scope, StorageRepairItemKinds.UnrecognizedTable, unknown, rowCount));
        }

        var lostIndexTables = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (string table in tables)
        {
            token.ThrowIfCancellationRequested();

            // 1. Skip storage_identity and internal transient safety boundary tables first.
            if (table == "storage_identity") continue;
            if (!sourceTables.Contains(table))
            {
                if (role == DatabaseRole.Cache && CacheResourceIndexTables.Contains(table))
                    lostIndexTables.Add(table);
                continue;
            }
            if (role == DatabaseRole.Data &&
                table is "windows_music_feedback_outbox" or "windows_music_sync_pending_items" or "sync_outbox_events")
            {
                continue;
            }

            var targetInfo = await ReadColumnInfo(dst, table, tx, token).ConfigureAwait(false);
            var targetCols = targetInfo.Select(column => column.Name).ToHashSet(StringComparer.Ordinal);

            HashSet<string> sourceCols;
            try
            {
                sourceCols = await ReadColumns(src, table, token).ConfigureAwait(false);
            }
            catch (SqliteException error) when (IsSourceCorruption(error))
            {
                items.Add(CreateItem(scope, StorageRepairItemKinds.TableScanTruncated, table, null));
                lostIndexTables.Add(table);
                continue;
            }
            catch (SqliteException error)
            {
                throw new SourceUnreadableException(error);
            }

            // 2. Detect and report UNRECOGNIZED_COLUMN before checking common/required columns.
            foreach (string unknownCol in sourceCols.Except(targetCols, StringComparer.Ordinal))
                items.Add(CreateItem(scope, StorageRepairItemKinds.UnrecognizedColumn, table + "." + unknownCol, null));

            // 3. Merge commonCols.Length == 0 into MISSING_REQUIRED_COLUMN so full-column renames
            //    are reported and trigger lost-index resource directory cleanup.
            var commonCols = targetInfo.Select(column => column.Name).Where(sourceCols.Contains).ToArray();
            bool missingRequired = commonCols.Length == 0 ||
                targetInfo.Any(column => column.NotNull && column.DefaultValue is null && !sourceCols.Contains(column.Name));
            if (missingRequired)
            {
                long? rowCount = await TryCountRowsForReport(src, table, token).ConfigureAwait(false);
                items.Add(CreateItem(scope, StorageRepairItemKinds.MissingRequiredColumn, table, rowCount));
                lostIndexTables.Add(table);
                continue;
            }

            long seedRows = await CountRows(dst, table, token, tx).ConfigureAwait(false);
            string insertVerb = seedRows > 0 ? "INSERT OR REPLACE" : "INSERT";
            string columnSql = string.Join(',', commonCols.Select(Quote));
            string order = commonCols.Contains("node_id", StringComparer.Ordinal) ? " ORDER BY node_id ASC" : "";

            await using var read = src.CreateCommand();
            read.CommandText = $"SELECT {columnSql} FROM {Quote(table)}{order}";
            SqliteDataReader reader;
            try
            {
                reader = await read.ExecuteReaderAsync(token).ConfigureAwait(false);
            }
            catch (SqliteException error) when (IsSourceCorruption(error))
            {
                items.Add(CreateItem(scope, StorageRepairItemKinds.TableScanTruncated, table, null));
                lostIndexTables.Add(table);
                continue;
            }
            catch (SqliteException error)
            {
                throw new SourceUnreadableException(error);
            }

            await using (reader)
            {
                long copied = 0, dropped = 0;
                bool truncated = false;
                bool batchOpen = false;
                try
                {
                    var batchRows = new List<object?[]>(256);
                    while (true)
                    {
                        try
                        {
                            while (batchRows.Count < 256 && await reader.ReadAsync(token).ConfigureAwait(false))
                            {
                                var values = new object?[commonCols.Length];
                                for (int i = 0; i < commonCols.Length; i++)
                                    values[i] = reader.IsDBNull(i) ? DBNull.Value : reader.GetValue(i);
                                batchRows.Add(values);
                            }
                        }
                        catch (SqliteException error) when (IsSourceCorruption(error))
                        {
                            truncated = true;
                        }
                        catch (SqliteException error)
                        {
                            throw new SourceUnreadableException(error);
                        }

                        if (batchRows.Count == 0) break;

                        using (var batch = dst.CreateCommand())
                        {
                            batch.Transaction = tx;
                            batch.CommandText = "SAVEPOINT sp_batch";
                            await batch.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                        }
                        batchOpen = true;
                        bool batchFailed = false;
                        long batchCopied = 0;
                        foreach (var values in batchRows)
                        {
                            try
                            {
                                batchCopied += await InsertRow(dst, tx, table, insertVerb, commonCols, values, token).ConfigureAwait(false);
                            }
                            catch (SqliteException error) when (IsInvalidRow(error))
                            {
                                batchFailed = true;
                                break;
                            }
                        }
                        if (!batchFailed)
                        {
                            copied += batchCopied;
                            using var releaseBatch = dst.CreateCommand();
                            releaseBatch.Transaction = tx;
                            releaseBatch.CommandText = "RELEASE sp_batch";
                            await releaseBatch.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                            batchOpen = false;
                        }
                        else
                        {
                            using (var rollbackBatch = dst.CreateCommand())
                            {
                                rollbackBatch.Transaction = tx;
                                rollbackBatch.CommandText = "ROLLBACK TO sp_batch";
                                await rollbackBatch.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                            }
                            using (var releaseBatch = dst.CreateCommand())
                            {
                                releaseBatch.Transaction = tx;
                                releaseBatch.CommandText = "RELEASE sp_batch";
                                await releaseBatch.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                            }
                            batchOpen = false;
                            foreach (var values in batchRows)
                            {
                                using (var rowSave = dst.CreateCommand())
                                {
                                    rowSave.Transaction = tx;
                                    rowSave.CommandText = "SAVEPOINT sp_row";
                                    await rowSave.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                                }
                                try
                                {
                                    copied += await InsertRow(dst, tx, table, insertVerb, commonCols, values, token).ConfigureAwait(false);
                                    using var releaseRow = dst.CreateCommand();
                                    releaseRow.Transaction = tx;
                                    releaseRow.CommandText = "RELEASE sp_row";
                                    await releaseRow.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                                }
                                catch (SqliteException error) when (IsInvalidRow(error))
                                {
                                    using var rollbackRow = dst.CreateCommand();
                                    rollbackRow.Transaction = tx;
                                    rollbackRow.CommandText = "ROLLBACK TO sp_row; RELEASE sp_row";
                                    await rollbackRow.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                                    dropped++;
                                }
                            }
                        }
                        batchRows.Clear();
                        if (truncated) break;
                        if (reader.IsClosed) break;
                    }
                }
                catch
                {
                    if (batchOpen)
                    {
                        using (var rollback = dst.CreateCommand())
                        {
                            rollback.Transaction = tx;
                            rollback.CommandText = "ROLLBACK TO sp_batch";
                            await rollback.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                        }
                        using var cleanupSave = dst.CreateCommand();
                        cleanupSave.Transaction = tx;
                        cleanupSave.CommandText = "RELEASE sp_batch";
                        await cleanupSave.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                    }
                    throw;
                }

                if (truncated)
                {
                    if (copied == 0 && role == DatabaseRole.Cache && CacheResourceIndexTables.Contains(table))
                        lostIndexTables.Add(table);
                    items.Add(CreateItem(scope, StorageRepairItemKinds.TableScanTruncated, table, copied > 0 ? copied : null));
                }
                if (dropped > 0)
                    items.Add(CreateItem(scope, StorageRepairItemKinds.InvalidRows, table, dropped));
            }
        }

        if (role == DatabaseRole.Data)
            await ResetCloudOverwriteState(dst, tx, token).ConfigureAwait(false);
        else
            await ReconcileCacheResourcesAsync(dst, tx, lostIndexTables, items, cleanup, token).ConfigureAwait(false);

        using (var fkCheck = dst.CreateCommand())
        {
            fkCheck.Transaction = tx;
            fkCheck.CommandText = "PRAGMA foreign_key_check";
            await using var rows = await fkCheck.ExecuteReaderAsync(token).ConfigureAwait(false);
            if (await rows.ReadAsync(token).ConfigureAwait(false))
                throw new StorageException(StorageError.Corrupt);
        }
        using (var integrity = dst.CreateCommand())
        {
            integrity.Transaction = tx;
            integrity.CommandText = "PRAGMA integrity_check";
            if ((string?)await integrity.ExecuteScalarAsync(token).ConfigureAwait(false) != "ok")
                throw new StorageException(StorageError.Corrupt);
        }

        await tx.CommitAsync(token).ConfigureAwait(false);
        using (var seal = dst.CreateCommand())
        {
            seal.CommandText = "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;";
            await seal.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }
    }

    private async Task ReconcileCacheResourcesAsync(
        SqliteConnection dst,
        SqliteTransaction tx,
        HashSet<string> lostIndexTables,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup,
        CancellationToken token)
    {
        await ReconcileSingleKeyResourceNamespaceAsync(
            dst,
            tx,
            namespaceName: "artwork",
            tableName: "cached_images",
            pkColumn: "resource_key",
            fileColumn: "filename",
            toDiskName: static filename => filename + ".resource",
            isCommitted: IsValidArtworkCommitted,
            isTransient: IsValidArtworkTransient,
            isLostIndex: lostIndexTables.Contains("cached_images"),
            items,
            cleanup,
            token).ConfigureAwait(false);

        await ReconcileSingleKeyResourceNamespaceAsync(
            dst,
            tx,
            namespaceName: "music-audio",
            tableName: "windows_music_audio_files",
            pkColumn: "resource_key",
            fileColumn: "file_name",
            toDiskName: static filename => filename,
            isCommitted: IsValidMusicAudioCommitted,
            isTransient: IsValidMusicAudioTransient,
            isLostIndex: lostIndexTables.Contains("windows_music_audio_files"),
            items,
            cleanup,
            token).ConfigureAwait(false);

        await ReconcileFilmVideoNamespaceAsync(
            dst,
            tx,
            isLostIndex: lostIndexTables.Contains("film_video_cache_entities") || lostIndexTables.Contains("film_video_cache_blocks") || lostIndexTables.Contains("film_video_episode_entities"),
            items,
            cleanup,
            token).ConfigureAwait(false);
    }

    private async Task ReconcileSingleKeyResourceNamespaceAsync(
        SqliteConnection dst,
        SqliteTransaction tx,
        string namespaceName,
        string tableName,
        string pkColumn,
        string fileColumn,
        Func<string, string> toDiskName,
        Func<string, bool> isCommitted,
        Func<string, bool> isTransient,
        bool isLostIndex,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup,
        CancellationToken token)
    {
        string nsDir = Path.Combine(resources, namespaceName);
        if (isLostIndex)
        {
            MarkResourceDirectoryOrphan(namespaceName, nsDir, items, cleanup);
            return;
        }

        var rows = new List<(string Pk, string FileValue)>();
        using (var select = dst.CreateCommand())
        {
            select.Transaction = tx;
            select.CommandText = $"SELECT {Quote(pkColumn)}, {Quote(fileColumn)} FROM {Quote(tableName)}";
            await using var reader = await select.ExecuteReaderAsync(token).ConfigureAwait(false);
            while (await reader.ReadAsync(token).ConfigureAwait(false))
                rows.Add((reader.GetString(0), reader.GetString(1)));
        }

        bool dirExists = IsRegularDirectory(nsDir);
        var referencedDiskNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var danglingPks = new List<string>();

        foreach (var (pk, fileValue) in rows)
        {
            string diskName = toDiskName(fileValue);
            // Validate committed filename format before combining paths to prevent traversal.
            if (!isCommitted(diskName) || !dirExists || !IsRegularFile(Path.Combine(nsDir, diskName)))
                danglingPks.Add(pk);
            else
                referencedDiskNames.Add(diskName);
        }

        if (danglingPks.Count > 0)
        {
            using var delete = dst.CreateCommand();
            delete.Transaction = tx;
            delete.CommandText = $"DELETE FROM {Quote(tableName)} WHERE {Quote(pkColumn)} = $pk";
            var pkParam = delete.Parameters.Add("$pk", SqliteType.Text);
            foreach (var pk in danglingPks)
            {
                pkParam.Value = pk;
                await delete.ExecuteNonQueryAsync(token).ConfigureAwait(false);
            }
        }

        if (dirExists)
            ScanResourceDirectoryEntries(namespaceName, nsDir, referencedDiskNames, isCommitted, isTransient, items, cleanup, token);
    }

    private async Task ReconcileFilmVideoNamespaceAsync(
        SqliteConnection dst,
        SqliteTransaction tx,
        bool isLostIndex,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup,
        CancellationToken token)
    {
        const string namespaceName = "film-video";
        string nsDir = Path.Combine(resources, namespaceName);

        if (isLostIndex)
        {
            using (var clear = dst.CreateCommand())
            {
                clear.Transaction = tx;
                clear.CommandText = "DELETE FROM film_video_route_entities; DELETE FROM film_video_cache_blocks; DELETE FROM film_video_episode_entities; DELETE FROM film_video_cache_entities;";
                await clear.ExecuteNonQueryAsync(token).ConfigureAwait(false);
            }
            MarkResourceDirectoryOrphan(namespaceName, nsDir, items, cleanup);
            return;
        }

        var blocks = new List<(string EntityId, long BlockIndex, string Filename)>();
        using (var select = dst.CreateCommand())
        {
            select.Transaction = tx;
            select.CommandText = "SELECT entity_id, block_index, filename FROM film_video_cache_blocks";
            await using var reader = await select.ExecuteReaderAsync(token).ConfigureAwait(false);
            while (await reader.ReadAsync(token).ConfigureAwait(false))
                blocks.Add((reader.GetString(0), reader.GetInt64(1), reader.GetString(2)));
        }

        bool dirExists = IsRegularDirectory(nsDir);
        var referencedDiskNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var danglingBlocks = new List<(string EntityId, long BlockIndex)>();

        foreach (var (entityId, blockIndex, filename) in blocks)
        {
            // Validate committed filename format before touching the filesystem.
            if (!IsValidFilmBlockCommitted(filename) || !dirExists || !IsRegularFile(Path.Combine(nsDir, filename)))
                danglingBlocks.Add((entityId, blockIndex));
            else
                referencedDiskNames.Add(filename);
        }

        if (danglingBlocks.Count > 0)
        {
            using var delete = dst.CreateCommand();
            delete.Transaction = tx;
            delete.CommandText = "DELETE FROM film_video_cache_blocks WHERE entity_id = $eid AND block_index = $idx";
            var eidParam = delete.Parameters.Add("$eid", SqliteType.Text);
            var idxParam = delete.Parameters.Add("$idx", SqliteType.Integer);
            foreach (var (entityId, blockIndex) in danglingBlocks)
            {
                eidParam.Value = entityId;
                idxParam.Value = blockIndex;
                await delete.ExecuteNonQueryAsync(token).ConfigureAwait(false);
            }
        }

        using (var reconcileEntities = dst.CreateCommand())
        {
            reconcileEntities.Transaction = tx;
            reconcileEntities.CommandText =
                "UPDATE film_video_cache_entities SET stored_bytes = COALESCE((SELECT SUM(byte_length) FROM film_video_cache_blocks WHERE film_video_cache_blocks.entity_id = film_video_cache_entities.entity_id), 0); " +
                "DELETE FROM film_video_cache_entities WHERE NOT EXISTS (SELECT 1 FROM film_video_cache_blocks b WHERE b.entity_id = film_video_cache_entities.entity_id);";
            await reconcileEntities.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }

        if (dirExists)
            ScanResourceDirectoryEntries(namespaceName, nsDir, referencedDiskNames, IsValidFilmBlockCommitted, IsValidFilmBlockTransient, items, cleanup, token);
    }

    private void MarkAllCacheResourcesOrphan(List<StorageRepairUnrecognizedItem> items, CleanupPlan cleanup)
    {
        MarkResourceDirectoryOrphan("artwork", Path.Combine(resources, "artwork"), items, cleanup);
        MarkResourceDirectoryOrphan("music-audio", Path.Combine(resources, "music-audio"), items, cleanup);
        MarkResourceDirectoryOrphan("film-video", Path.Combine(resources, "film-video"), items, cleanup);
    }

    private static void MarkResourceDirectoryOrphan(
        string namespaceName,
        string nsDir,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup)
    {
        if (!IsRegularDirectory(nsDir)) return;
        long count = 0;
        foreach (var _ in Directory.EnumerateFileSystemEntries(nsDir)) count++;
        if (count <= 0) return;
        cleanup.OrphanResourceDirectories.Add(nsDir);
        items.Add(CreateItem("filesystem", StorageRepairItemKinds.OrphanResourceDirectory, "resources-v1/" + namespaceName, count));
    }

    private static void ScanResourceDirectoryEntries(
        string namespaceName,
        string nsDir,
        HashSet<string>? referencedDiskNames,
        Func<string, bool> isCommitted,
        Func<string, bool> isTransient,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup,
        CancellationToken token)
    {
        if (!IsRegularDirectory(nsDir)) return;
        foreach (var entryPath in Directory.EnumerateFileSystemEntries(nsDir))
        {
            token.ThrowIfCancellationRequested();
            string name = Path.GetFileName(entryPath);
            var attrs = File.GetAttributes(entryPath);
            bool isReparse = (attrs & FileAttributes.ReparsePoint) != 0;
            bool isDir = (attrs & FileAttributes.Directory) != 0;

            if (isReparse || isDir)
            {
                cleanup.UnknownCleanupPaths.Add(entryPath);
                string kind = isDir ? StorageRepairItemKinds.UnknownDirectory : StorageRepairItemKinds.UnknownFile;
                items.Add(CreateItem("filesystem", kind, $"resources-v1/{namespaceName}/{name}", null));
                continue;
            }

            if (isCommitted(name))
            {
                if (referencedDiskNames is not null && !referencedDiskNames.Contains(name))
                    cleanup.OrphanResourceFiles.Add(entryPath);
                continue;
            }

            if (isTransient(name))
            {
                if (referencedDiskNames is not null)
                    cleanup.TransientCleanupPaths.Add(entryPath);
                continue;
            }

            cleanup.UnknownCleanupPaths.Add(entryPath);
            items.Add(CreateItem("filesystem", StorageRepairItemKinds.UnknownFile, $"resources-v1/{namespaceName}/{name}", null));
        }
    }

    private void ScanUnknownFilesystemEntries(
        string cacheAction,
        List<StorageRepairUnrecognizedItem> items,
        CleanupPlan cleanup,
        CancellationToken token)
    {
        if (IsRegularDirectory(root))
        {
            foreach (var entryPath in Directory.EnumerateFileSystemEntries(root))
            {
                token.ThrowIfCancellationRequested();
                string name = Path.GetFileName(entryPath);
                var attrs = File.GetAttributes(entryPath);
                bool isReparse = (attrs & FileAttributes.ReparsePoint) != 0;
                bool isDir = (attrs & FileAttributes.Directory) != 0;

                if (!isReparse && isDir && TopLevelKnownDirectories.Contains(name)) continue;

                cleanup.UnknownCleanupPaths.Add(entryPath);
                string kind = isDir ? StorageRepairItemKinds.UnknownDirectory : StorageRepairItemKinds.UnknownFile;
                items.Add(CreateItem("filesystem", kind, name, null));
            }
        }

        if (IsRegularDirectory(storage))
        {
            foreach (var entryPath in Directory.EnumerateFileSystemEntries(storage))
            {
                token.ThrowIfCancellationRequested();
                string name = Path.GetFileName(entryPath);
                var attrs = File.GetAttributes(entryPath);
                bool isReparse = (attrs & FileAttributes.ReparsePoint) != 0;
                bool isDir = (attrs & FileAttributes.Directory) != 0;

                if (!isReparse && isDir && StorageKnownDirectories.Contains(name)) continue;
                if (!isReparse && !isDir && StorageKnownFiles.Contains(name)) continue;

                cleanup.UnknownCleanupPaths.Add(entryPath);
                string kind = isDir ? StorageRepairItemKinds.UnknownDirectory : StorageRepairItemKinds.UnknownFile;
                items.Add(CreateItem("filesystem", kind, "storage-v1/" + name, null));
            }
        }

        if (IsRegularDirectory(resources))
        {
            foreach (var entryPath in Directory.EnumerateFileSystemEntries(resources))
            {
                token.ThrowIfCancellationRequested();
                string name = Path.GetFileName(entryPath);
                var attrs = File.GetAttributes(entryPath);
                bool isReparse = (attrs & FileAttributes.ReparsePoint) != 0;
                bool isDir = (attrs & FileAttributes.Directory) != 0;

                if (!isReparse && isDir && ResourceKnownDirectories.Contains(name)) continue;

                cleanup.UnknownCleanupPaths.Add(entryPath);
                string kind = isDir ? StorageRepairItemKinds.UnknownDirectory : StorageRepairItemKinds.UnknownFile;
                items.Add(CreateItem("filesystem", kind, "resources-v1/" + name, null));
            }

            if (cacheAction == "keep_healthy")
            {
                ScanResourceDirectoryEntries("artwork", Path.Combine(resources, "artwork"), null, IsValidArtworkCommitted, IsValidArtworkTransient, items, cleanup, token);
                ScanResourceDirectoryEntries("music-audio", Path.Combine(resources, "music-audio"), null, IsValidMusicAudioCommitted, IsValidMusicAudioTransient, items, cleanup, token);
                ScanResourceDirectoryEntries("film-video", Path.Combine(resources, "film-video"), null, IsValidFilmBlockCommitted, IsValidFilmBlockTransient, items, cleanup, token);
            }
        }

        string musicDir = Path.Combine(root, "music");
        if (IsRegularDirectory(musicDir))
        {
            foreach (var entryPath in Directory.EnumerateFileSystemEntries(musicDir))
            {
                token.ThrowIfCancellationRequested();
                string name = Path.GetFileName(entryPath);
                var attrs = File.GetAttributes(entryPath);
                bool isReparse = (attrs & FileAttributes.ReparsePoint) != 0;
                bool isDir = (attrs & FileAttributes.Directory) != 0;

                if (!isReparse && isDir && MusicKnownDirectories.Contains(name)) continue;

                cleanup.UnknownCleanupPaths.Add(entryPath);
                string kind = isDir ? StorageRepairItemKinds.UnknownDirectory : StorageRepairItemKinds.UnknownFile;
                items.Add(CreateItem("filesystem", kind, "music/" + name, null));
            }
        }

        string catDir = Path.Combine(root, "cat");
        if (IsRegularDirectory(catDir))
        {
            foreach (var entryPath in Directory.EnumerateFileSystemEntries(catDir))
            {
                token.ThrowIfCancellationRequested();
                string name = Path.GetFileName(entryPath);
                var attrs = File.GetAttributes(entryPath);
                bool isReparse = (attrs & FileAttributes.ReparsePoint) != 0;
                bool isDir = (attrs & FileAttributes.Directory) != 0;

                if (!isReparse && isDir && CatKnownDirectories.Contains(name)) continue;

                cleanup.UnknownCleanupPaths.Add(entryPath);
                string kind = isDir ? StorageRepairItemKinds.UnknownDirectory : StorageRepairItemKinds.UnknownFile;
                items.Add(CreateItem("filesystem", kind, "cat/" + name, null));
            }
        }
    }

    private static IReadOnlyList<StorageRepairCategorySummary> GroupByCategory(List<StorageRepairUnrecognizedItem> items)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var buckets = new Dictionary<string, List<StorageRepairUnrecognizedItem>>(StringComparer.Ordinal);
        foreach (string category in StorageRepairDisplay.CategoryOrder)
            buckets[category] = [];

        foreach (var item in items)
        {
            if (!seen.Add(item.Id)) continue;
            string category = StorageRepairDisplay.IsValidCategory(item.Category) ? item.Category : "unknown";
            buckets[category].Add(item);
        }

        var summaries = new List<StorageRepairCategorySummary>();
        foreach (string category in StorageRepairDisplay.CategoryOrder)
        {
            var list = buckets[category];
            if (list.Count == 0) continue;
            list.Sort(static (a, b) =>
            {
                int cmp = StringComparer.Ordinal.Compare(a.Scope, b.Scope);
                if (cmp != 0) return cmp;
                cmp = StringComparer.Ordinal.Compare(a.Kind, b.Kind);
                if (cmp != 0) return cmp;
                return StringComparer.Ordinal.Compare(a.Target, b.Target);
            });
            summaries.Add(new StorageRepairCategorySummary(category, StorageRepairDisplay.CategoryTitle(category), list));
        }
        return summaries;
    }

    private static StorageRepairUnrecognizedItem CreateItem(string scope, string kind, string target, long? affectedCount)
    {
        string category = Classify(scope, target);
        string id = $"{scope}:{kind}:{target}";
        return new StorageRepairUnrecognizedItem(id, category, kind, scope, target, affectedCount);
    }

    internal static string Classify(string scope, string target)
    {
        string normalizedPath = target.Replace('\\', '/');

        // 1. Path-first rules (filesystem paths and storage-v1 database files).
        if (scope == "filesystem" || normalizedPath.Contains('/', StringComparison.Ordinal))
        {
            if (PathMatchesPrefix(normalizedPath, "resources-v1/music-audio") ||
                PathMatchesPrefix(normalizedPath, "music"))
                return "music";
            if (PathMatchesPrefix(normalizedPath, "resources-v1/film-video") ||
                PathMatchesPrefix(normalizedPath, "cat"))
                return "film";
            if (PathMatchesPrefix(normalizedPath, "resources-v1/artwork"))
                return "common";
            if (string.Equals(normalizedPath, "storage-v1/" + NativeDatabase.DataFileName, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(normalizedPath, "storage-v1/" + NativeDatabase.CacheFileName, StringComparison.OrdinalIgnoreCase))
                return "common";

            string stripped = normalizedPath;
            if (stripped.StartsWith("storage-v1/", StringComparison.OrdinalIgnoreCase))
                stripped = stripped["storage-v1/".Length..];
            else if (stripped.StartsWith("resources-v1/", StringComparison.OrdinalIgnoreCase))
                stripped = stripped["resources-v1/".Length..];
            return ClassifyByTokens(stripped);
        }

        // 2. Table / table.column exact prefix rules.
        int dot = normalizedPath.IndexOf('.');
        string table = dot >= 0 ? normalizedPath[..dot] : normalizedPath;
        string? column = dot >= 0 && dot + 1 < normalizedPath.Length ? normalizedPath[(dot + 1)..] : null;

        string? exact = ClassifyTableByExactPrefix(table);
        if (exact is not null) return exact;

        string byTableTokens = ClassifyByTokens(table);
        if (byTableTokens != "unknown") return byTableTokens;

        if (column is not null)
            return ClassifyByTokens(table + " " + column);

        return "unknown";
    }

    private static bool PathMatchesPrefix(string path, string prefix) =>
        string.Equals(path, prefix, StringComparison.OrdinalIgnoreCase) ||
        (path.Length > prefix.Length &&
         path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) &&
         path[prefix.Length] == '/');

    private static string? ClassifyTableByExactPrefix(string table)
    {
        string norm = table.ToLowerInvariant();
        while (true)
        {
            if (norm.StartsWith("ios_", StringComparison.Ordinal)) norm = norm["ios_".Length..];
            else if (norm.StartsWith("windows_", StringComparison.Ordinal)) norm = norm["windows_".Length..];
            else if (norm.StartsWith("cached_", StringComparison.Ordinal)) norm = norm["cached_".Length..];
            else break;
        }

        if (norm == "music" || norm.StartsWith("music_", StringComparison.Ordinal))
            return "music";
        if (norm.StartsWith("film_", StringComparison.Ordinal) ||
            norm.StartsWith("cat_", StringComparison.Ordinal) ||
            norm.StartsWith("tmdb_", StringComparison.Ordinal) ||
            norm.StartsWith("douban_", StringComparison.Ordinal) ||
            norm.StartsWith("pan_", StringComparison.Ordinal) ||
            norm.StartsWith("metadata_cache_", StringComparison.Ordinal))
            return "film";
        if (norm.StartsWith("novel_", StringComparison.Ordinal) ||
            norm.StartsWith("source_private_", StringComparison.Ordinal) ||
            norm.StartsWith("source_reader_", StringComparison.Ordinal))
            return "novel";
        if (CommonExactTables.Contains(norm) ||
            norm.StartsWith("app_", StringComparison.Ordinal) ||
            norm.StartsWith("sync_", StringComparison.Ordinal))
            return "common";

        return null;
    }

    private static string ClassifyByTokens(string input)
    {
        var tokens = Tokenize(input);
        if (tokens.Count == 0) return "unknown";
        foreach (string token in tokens) if (MusicKeywords.Contains(token)) return "music";
        foreach (string token in tokens) if (FilmKeywords.Contains(token)) return "film";
        foreach (string token in tokens) if (NovelKeywords.Contains(token)) return "novel";
        foreach (string token in tokens) if (CommonKeywords.Contains(token)) return "common";
        return "unknown";
    }

    private static List<string> Tokenize(string input)
    {
        var tokens = new List<string>();
        int start = -1;
        for (int i = 0; i < input.Length; i++)
        {
            char c = input[i];
            if (char.IsLetterOrDigit(c))
            {
                if (start < 0)
                {
                    start = i;
                }
                else if (char.IsUpper(c))
                {
                    char prev = input[i - 1];
                    bool nextIsLower = i + 1 < input.Length && char.IsLower(input[i + 1]);
                    if (char.IsLower(prev) || char.IsDigit(prev) || (char.IsUpper(prev) && nextIsLower))
                    {
                        tokens.Add(input[start..i].ToLowerInvariant());
                        start = i;
                    }
                }
            }
            else if (start >= 0)
            {
                tokens.Add(input[start..i].ToLowerInvariant());
                start = -1;
            }
        }
        if (start >= 0)
            tokens.Add(input[start..].ToLowerInvariant());
        return tokens;
    }

    private static bool IsLowerHex(ReadOnlySpan<char> span) =>
        span.Length > 0 && span.IndexOfAnyExcept("0123456789abcdef") < 0;

    private static bool IsValidArtworkCommitted(string name) =>
        name.Length == 41 &&
        name.EndsWith(".resource", StringComparison.Ordinal) &&
        IsLowerHex(name.AsSpan(0, 32));

    private static bool IsValidArtworkTransient(string name) =>
        name.Length == 39 &&
        name[0] == '.' &&
        name.EndsWith(".stage", StringComparison.Ordinal) &&
        IsLowerHex(name.AsSpan(1, 32));

    private static bool IsValidMusicAudioCommitted(string name) =>
        name.Length == 38 &&
        name.EndsWith(".audio", StringComparison.Ordinal) &&
        IsLowerHex(name.AsSpan(0, 32));

    private static bool IsValidMusicAudioTransient(string name) =>
        name.Length == 37 &&
        name.EndsWith(".part", StringComparison.Ordinal) &&
        IsLowerHex(name.AsSpan(0, 32));

    private static bool IsValidFilmBlockCommitted(string name)
    {
        if (name.Length < 70 || !name.EndsWith(".blk", StringComparison.Ordinal)) return false;
        ReadOnlySpan<char> stem = name.AsSpan(0, name.Length - 4);
        if (stem.Length < 66 || stem[64] != '-') return false;
        if (!IsLowerHex(stem[..64])) return false;
        ReadOnlySpan<char> indexSpan = stem[65..];
        if (indexSpan.IsEmpty) return false;
        foreach (char c in indexSpan)
            if (!char.IsAsciiDigit(c)) return false;
        return long.TryParse(indexSpan, NumberStyles.None, CultureInfo.InvariantCulture, out long index) && index >= 0;
    }

    private static bool IsValidFilmBlockTransient(string name)
    {
        if (name.Length < 103 || !name.EndsWith(".tmp", StringComparison.Ordinal)) return false;
        ReadOnlySpan<char> withoutExt = name.AsSpan(0, name.Length - 4);
        int dotIndex = withoutExt.Length - 33;
        if (dotIndex < 66 || withoutExt[dotIndex] != '.') return false;
        if (!IsLowerHex(withoutExt[(dotIndex + 1)..])) return false;
        ReadOnlySpan<char> stem = withoutExt[..dotIndex];
        if (stem[64] != '-' || !IsLowerHex(stem[..64])) return false;
        ReadOnlySpan<char> indexSpan = stem[65..];
        if (indexSpan.IsEmpty) return false;
        foreach (char c in indexSpan)
            if (!char.IsAsciiDigit(c)) return false;
        return long.TryParse(indexSpan, NumberStyles.None, CultureInfo.InvariantCulture, out long index) && index >= 0;
    }

    private static PathEntryKind GetEntryKind(string path)
    {
        FileAttributes attrs;
        try { attrs = File.GetAttributes(path); }
        catch (FileNotFoundException) { return PathEntryKind.Absent; }
        catch (DirectoryNotFoundException) { return PathEntryKind.Absent; }
        bool isReparse = (attrs & FileAttributes.ReparsePoint) != 0;
        bool isDir = (attrs & FileAttributes.Directory) != 0;
        if (isReparse) return isDir ? PathEntryKind.DirectoryReparsePoint : PathEntryKind.FileReparsePoint;
        return isDir ? PathEntryKind.RegularDirectory : PathEntryKind.RegularFile;
    }

    private static bool IsRegularDirectory(string path) =>
        GetEntryKind(path) == PathEntryKind.RegularDirectory;

    private static bool IsRegularFile(string path) =>
        GetEntryKind(path) == PathEntryKind.RegularFile;

    private bool IsStrictlyInsideRoot(string fullPath)
    {
        string normalized = Path.GetFullPath(fullPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        string prefix = root + Path.DirectorySeparatorChar;
        return normalized.StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
    }

    private bool IsProtectedWhitelistDirectoryPath(string normalizedPath)
    {
        string[] protectedDirs =
        [
            storage,
            Path.Combine(storage, "repair-archive"),
            resources,
            Path.Combine(resources, "artwork"),
            Path.Combine(resources, "music-audio"),
            Path.Combine(resources, "film-video"),
            Path.Combine(root, "tmp"),
            Path.Combine(root, "music"),
            Path.Combine(root, "music", "sources"),
            Path.Combine(root, "cat"),
            Path.Combine(root, "cat", "sources"),
            Path.Combine(root, "cat", "volumes")
        ];
        foreach (string dir in protectedDirs)
        {
            if (string.Equals(normalizedPath, dir, StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    private bool IsKnownStorageFilePath(string normalizedPath)
    {
        string? parent = Path.GetDirectoryName(normalizedPath);
        if (parent is null) return false;
        string normalizedParent = parent.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        string normalizedStorage = storage.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (!string.Equals(normalizedParent, normalizedStorage, StringComparison.OrdinalIgnoreCase))
            return false;
        return StorageKnownFiles.Contains(Path.GetFileName(normalizedPath));
    }

    private void EnsureLiveDirectory(string directoryPath)
    {
        string normalized = Path.GetFullPath(directoryPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (!IsStrictlyInsideRoot(normalized))
            throw new StorageException(StorageError.UnsafePath);
        var kind = GetEntryKind(normalized);
        if (kind == PathEntryKind.RegularDirectory) return;
        if (kind != PathEntryKind.Absent)
            DeleteEntryWithoutFollowingReparsePoints(normalized);
        Directory.CreateDirectory(normalized);
    }

    private void EmptyResourceDirectorySafe(string directoryPath)
    {
        string normalized = Path.GetFullPath(directoryPath);
        if (!IsStrictlyInsideRoot(normalized))
            throw new StorageException(StorageError.UnsafePath);
        if (!IsRegularDirectory(normalized)) return;
        foreach (var entry in Directory.EnumerateFileSystemEntries(normalized))
            DeleteEntryWithoutFollowingReparsePoints(entry);
    }

    private void DeletePathSafe(string targetPath)
    {
        string normalized = Path.GetFullPath(targetPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (!IsStrictlyInsideRoot(normalized))
            throw new StorageException(StorageError.UnsafePath);
        if (IsProtectedWhitelistDirectoryPath(normalized))
            throw new StorageException(StorageError.UnsafePath);
        DeleteEntryWithoutFollowingReparsePoints(normalized);
    }

    private void DeleteUnknownPathSafe(string targetPath)
    {
        string normalized = Path.GetFullPath(targetPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (!IsStrictlyInsideRoot(normalized))
            throw new StorageException(StorageError.UnsafePath);

        var kind = GetEntryKind(normalized);
        if (kind == PathEntryKind.Absent) return;

        if (IsProtectedWhitelistDirectoryPath(normalized))
        {
            if (kind == PathEntryKind.RegularDirectory) return;
            DeleteEntryWithoutFollowingReparsePoints(normalized);
            return;
        }

        if (IsKnownStorageFilePath(normalized) && kind == PathEntryKind.RegularFile)
            return;

        DeleteEntryWithoutFollowingReparsePoints(normalized);
    }

    private static void DeleteEntryWithoutFollowingReparsePoints(string path)
    {
        FileAttributes attrs;
        try { attrs = File.GetAttributes(path); }
        catch (FileNotFoundException) { return; }
        catch (DirectoryNotFoundException) { return; }
        if ((attrs & FileAttributes.ReparsePoint) != 0)
        {
            if ((attrs & FileAttributes.Directory) != 0)
                Directory.Delete(path, recursive: false);
            else
                File.Delete(path);
            return;
        }
        if ((attrs & FileAttributes.Directory) != 0)
        {
            foreach (var child in Directory.EnumerateFileSystemEntries(path))
                DeleteEntryWithoutFollowingReparsePoints(child);
            Directory.Delete(path, recursive: false);
            return;
        }
        File.Delete(path);
    }

    private static void TryDeleteStageDirectory(string stage)
    {
        try
        {
            DeleteEntryWithoutFollowingReparsePoints(stage);
        }
        catch { }
    }

    private static void DeleteDatabaseAndCompanions(string path)
    {
        foreach (var suffix in CompanionSuffixes)
            if (File.Exists(path + suffix)) File.Delete(path + suffix);
    }

    private static void MergeCleanup(CleanupPlan target, CleanupPlan source)
    {
        target.OrphanResourceDirectories.AddRange(source.OrphanResourceDirectories);
        target.OrphanResourceFiles.AddRange(source.OrphanResourceFiles);
        target.TransientCleanupPaths.AddRange(source.TransientCleanupPaths);
        target.UnknownCleanupPaths.AddRange(source.UnknownCleanupPaths);
    }

    private static SqliteConnection Open(string path, SqliteOpenMode mode) =>
        new(new SqliteConnectionStringBuilder { DataSource = path, Mode = mode, Pooling = false, DefaultTimeout = 5 }.ToString());

    private static async Task<int> InsertRow(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string table,
        string verb,
        string[] columns,
        object?[] values,
        CancellationToken token)
    {
        await using var insert = connection.CreateCommand();
        insert.Transaction = transaction;
        string columnSql = string.Join(',', columns.Select(Quote));
        insert.CommandText = $"{verb} INTO {Quote(table)}({columnSql}) VALUES({string.Join(',', columns.Select((_, i) => "$p" + i))})";
        for (int i = 0; i < columns.Length; i++)
            insert.Parameters.AddWithValue("$p" + i, values[i] ?? DBNull.Value);
        return await insert.ExecuteNonQueryAsync(token).ConfigureAwait(false);
    }

    private static bool IsSourceCorruption(SqliteException error) => error.SqliteErrorCode is 11 or 26;
    private static bool IsInvalidRow(SqliteException error) => error.SqliteErrorCode is 19 or 20;
    private sealed class SourceUnreadableException(SqliteException inner) : Exception("Source database is unreadable.", inner);
    private static string Quote(string value) => "\"" + value.Replace("\"", "\"\"", StringComparison.Ordinal) + "\"";

    private static async Task<HashSet<string>> ReadTables(SqliteConnection connection, CancellationToken token)
    {
        using var command = connection.CreateCommand();
        command.CommandText = "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY rowid";
        await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false);
        var names = new HashSet<string>(StringComparer.Ordinal);
        while (await reader.ReadAsync(token).ConfigureAwait(false)) names.Add(reader.GetString(0));
        return names;
    }

    private static async Task<List<string>> ReadTableOrder(SqliteConnection connection, SqliteTransaction transaction, CancellationToken token)
    {
        var tables = new List<string>();
        using (var command = connection.CreateCommand())
        {
            command.Transaction = transaction;
            command.CommandText = "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY rowid";
            await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false);
            while (await reader.ReadAsync(token).ConfigureAwait(false)) tables.Add(reader.GetString(0));
        }
        var order = tables.Select((name, index) => (name, index)).ToDictionary(x => x.name, x => x.index, StringComparer.Ordinal);
        var outgoing = tables.ToDictionary(name => name, _ => new HashSet<string>(StringComparer.Ordinal), StringComparer.Ordinal);
        var indegree = tables.ToDictionary(name => name, _ => 0, StringComparer.Ordinal);
        foreach (var child in tables)
        {
            using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText = "PRAGMA foreign_key_list(" + Quote(child) + ")";
            await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false);
            while (await reader.ReadAsync(token).ConfigureAwait(false))
            {
                string parent = reader.GetString(2);
                if (parent == child || !indegree.ContainsKey(parent) || !outgoing[parent].Add(child)) continue;
                indegree[child]++;
            }
        }
        var pending = new SortedSet<int>(indegree.Where(pair => pair.Value == 0).Select(pair => order[pair.Key]));
        var result = new List<string>(tables.Count);
        while (pending.Count > 0)
        {
            int index = pending.Min;
            pending.Remove(index);
            string name = tables[index];
            result.Add(name);
            foreach (string child in outgoing[name])
                if (--indegree[child] == 0) pending.Add(order[child]);
        }
        result.AddRange(tables.Where(name => !result.Contains(name, StringComparer.Ordinal)));
        return result;
    }

    private static async Task<HashSet<string>> ReadColumns(SqliteConnection connection, string table, CancellationToken token)
    {
        using var command = connection.CreateCommand();
        command.CommandText = "PRAGMA table_info(" + Quote(table) + ")";
        await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false);
        var names = new HashSet<string>(StringComparer.Ordinal);
        while (await reader.ReadAsync(token).ConfigureAwait(false)) names.Add(reader.GetString(1));
        return names;
    }

    private sealed record ColumnInfo(string Name, bool NotNull, string? DefaultValue);

    private static async Task<List<ColumnInfo>> ReadColumnInfo(SqliteConnection connection, string table, SqliteTransaction? transaction, CancellationToken token)
    {
        using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = "PRAGMA table_info(" + Quote(table) + ")";
        await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false);
        var columns = new List<ColumnInfo>();
        while (await reader.ReadAsync(token).ConfigureAwait(false))
            columns.Add(new(reader.GetString(1), reader.GetInt64(3) != 0, reader.IsDBNull(4) ? null : reader.GetString(4)));
        return columns;
    }

    private static async Task ResetCloudOverwriteState(SqliteConnection connection, SqliteTransaction transaction, CancellationToken token)
    {
        foreach (string table in new[] { "windows_music_sync_platforms", "windows_music_sync_state" })
        {
            var columns = await ReadColumnInfo(connection, table, transaction, token).ConfigureAwait(false);
            if (columns.Count == 0) continue;
            var names = columns.Select(column => column.Name).ToHashSet(StringComparer.Ordinal);
            var assignments = table.EndsWith("platforms", StringComparison.Ordinal)
                ? new[] { "overwrite_favorites_digest", "overwrite_playlists_digest", "approved_confirmation_token" }.Where(names.Contains).Select(name => Quote(name) + "=NULL").ToArray()
                : columns.Select(column => column.Name).Where(name => name.StartsWith("pending_", StringComparison.Ordinal) || name.StartsWith("confirmation_", StringComparison.Ordinal) || name.StartsWith("approved_", StringComparison.Ordinal)).Select(name => Quote(name) + "=NULL").ToArray();
            if (assignments.Length == 0) continue;
            using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText = "UPDATE " + Quote(table) + " SET " + string.Join(',', assignments);
            await command.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }
    }

    private static async Task<long> CountRows(SqliteConnection connection, string table, CancellationToken token, SqliteTransaction? transaction = null)
    {
        using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = "SELECT count(*) FROM " + Quote(table);
        return Convert.ToInt64(await command.ExecuteScalarAsync(token).ConfigureAwait(false));
    }

    private static async Task<long?> TryCountRowsForReport(SqliteConnection connection, string table, CancellationToken token)
    {
        try
        {
            return await CountRows(connection, table, token).ConfigureAwait(false);
        }
        catch (SqliteException error) when (IsSourceCorruption(error))
        {
            return null;
        }
        catch (SqliteException error)
        {
            throw new SourceUnreadableException(error);
        }
    }

    private static bool IsWalHeaderValid(string path)
    {
        using var stream = File.OpenRead(path);
        Span<byte> header = stackalloc byte[32];
        if (stream.Read(header) != 32) return false;
        uint magic = BinaryPrimitives.ReadUInt32BigEndian(header);
        bool little = magic == 0x377F0682;
        if (!little && magic != 0x377F0683 || BinaryPrimitives.ReadUInt32BigEndian(header[4..]) != 3007000) return false;
        uint page = BinaryPrimitives.ReadUInt32BigEndian(header[8..]);
        if (page < 512 || page > 65536 || (page & (page - 1)) != 0) return false;
        uint s1 = 0, s2 = 0;
        for (int i = 0; i < 24; i += 8)
        {
            uint a = little ? BinaryPrimitives.ReadUInt32LittleEndian(header[i..]) : BinaryPrimitives.ReadUInt32BigEndian(header[i..]);
            uint b = little ? BinaryPrimitives.ReadUInt32LittleEndian(header[(i + 4)..]) : BinaryPrimitives.ReadUInt32BigEndian(header[(i + 4)..]);
            s1 += a + s2;
            s2 += b + s1;
        }
        return s1 == BinaryPrimitives.ReadUInt32BigEndian(header[24..]) && s2 == BinaryPrimitives.ReadUInt32BigEndian(header[28..]);
    }
}
