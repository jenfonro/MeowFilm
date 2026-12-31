using Microsoft.Data.Sqlite;

namespace MeowFilm.Platform.Storage;

/// <summary>Builds an isolated candidate from the installed schema and source database metadata.</summary>
public sealed class StorageRepairService(string dataRoot)
{
    private readonly Dictionary<string, StorageRepairPreview> previews = new(StringComparer.Ordinal);
    private readonly string root = Path.GetFullPath(dataRoot);
    private readonly string storage = Path.Combine(Path.GetFullPath(dataRoot), "storage-v1");
    private string StageRoot => Path.Combine(root, "tmp", "storage-repair");

    public async Task<StorageRepairPreview> PreparePreviewAsync(StorageStartupDiagnosis diagnosis, CancellationToken token = default)
    {
        Directory.CreateDirectory(StageRoot);
        foreach (var old in Directory.EnumerateDirectories(StageRoot)) Directory.Delete(old, true);
        string id = Guid.NewGuid().ToString("N");
        string stage = Path.Combine(StageRoot, id);
        Directory.CreateDirectory(stage);
        var restored = new List<StorageRepairEntry>();
        var skipped = new List<StorageRepairEntry>();
        var uncertain = new List<StorageRepairEntry>();
        string sourcePath = Path.Combine(storage, NativeDatabase.DataFileName);
        string candidatePath = Path.Combine(stage, "candidate.sqlite3");
        string dataAction = diagnosis.Data.ErrorCode is null ? "keep_healthy" : "fresh_empty";
        try
        {
            if (diagnosis.Data.ErrorCode is not null && File.Exists(sourcePath) && new FileInfo(sourcePath).Length > 0)
            {
                var sourceCopy = Path.Combine(stage, "source.sqlite3");
                File.Copy(sourcePath, sourceCopy);
                var wal = sourcePath + "-wal";
                if (File.Exists(wal) && new FileInfo(wal).Length > 0)
                {
                    if (IsWalHeaderValid(wal)) File.Copy(wal, sourceCopy + "-wal");
                    else uncertain.Add(new("storage", NativeDatabase.DataFileName, "WAL_UNREADABLE", 0));
                }
                try
                {
                    try { await ImportRecognizedRows(sourceCopy, candidatePath, restored, skipped, uncertain, token).ConfigureAwait(false); }
                    catch (SourceUnreadableException) when (File.Exists(sourceCopy + "-wal"))
                    {
                        foreach (var suffix in new[] { "", "-wal", "-shm", "-journal" }) if (File.Exists(candidatePath + suffix)) File.Delete(candidatePath + suffix);
                        File.Delete(sourceCopy + "-wal");
                        restored.Clear(); skipped.Clear();
                        uncertain.Add(new("storage", NativeDatabase.DataFileName, "WAL_UNREADABLE", 0));
                        await ImportRecognizedRows(sourceCopy, candidatePath, restored, skipped, uncertain, token).ConfigureAwait(false);
                    }
                    dataAction = "restore_schema_known";
                }
                catch (SourceUnreadableException)
                {
                    dataAction = "fresh_empty";
                    uncertain.Add(new("storage", NativeDatabase.DataFileName, "SOURCE_UNREADABLE", 0));
                    foreach (var suffix in new[] { "", "-wal", "-shm", "-journal" }) if (File.Exists(candidatePath + suffix)) File.Delete(candidatePath + suffix);
                    restored.Clear(); skipped.Clear();
                    await CreateEmptyCandidate(candidatePath).ConfigureAwait(false);
                }
            }
            else if (diagnosis.Data.ErrorCode is not null)
                await CreateEmptyCandidate(candidatePath).ConfigureAwait(false);
            var preview = new StorageRepairPreview(id, dataAction, diagnosis.Cache.ErrorCode is null ? "keep_healthy" : "drop_and_rebuild",
                restored, skipped, uncertain, diagnosis.Data.ErrorCode is null ? null : "storage-v1/repair-archive");
            previews.Add(id, preview);
            return preview;
        }
        catch
        {
            Directory.Delete(stage, true);
            throw;
        }
    }

    public async Task CommitPreparedRepairAsync(string repairId, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        string stage = Path.Combine(StageRoot, repairId);
        if (!Directory.Exists(stage) || !previews.TryGetValue(repairId, out var preview)) throw new StorageException(StorageError.InvalidRequest);
        string candidate = Path.Combine(stage, "candidate.sqlite3");
        string data = Path.Combine(storage, NativeDatabase.DataFileName);
        if (preview.DataAction != "keep_healthy")
        {
            if (!File.Exists(candidate)) throw new StorageException(StorageError.Corrupt);
            await VerifyCandidate(candidate, token).ConfigureAwait(false);
            string archive = Path.Combine(storage, "repair-archive", DateTime.UtcNow.ToString("yyyyMMddTHHmmssZ") + "-" + repairId[..8]);
            Directory.CreateDirectory(archive);
            foreach (var suffix in new[] { "", "-wal", "-shm", "-journal" })
                if (File.Exists(data + suffix)) File.Move(data + suffix, Path.Combine(archive, Path.GetFileName(data) + suffix));
            try { File.Move(candidate, data); }
            catch
            {
                foreach (var file in Directory.EnumerateFiles(archive)) File.Move(file, Path.Combine(storage, Path.GetFileName(file)), overwrite: false);
                throw;
            }
        }
        var cache = Path.Combine(storage, NativeDatabase.CacheFileName);
        if (preview.CacheAction == "drop_and_rebuild")
        {
            foreach (var suffix in new[] { "", "-wal", "-shm", "-journal" }) if (File.Exists(cache + suffix)) File.Delete(cache + suffix);
            foreach (var directory in new[] { Path.Combine(root, "resources-v1", "artwork"), Path.Combine(root, "resources-v1", "music-audio"), Path.Combine(root, "resources-v1", "film-video") })
                if (Directory.Exists(directory)) Directory.Delete(directory, true);
        }
        Directory.Delete(stage, true);
        previews.Remove(repairId);
    }

    public void CancelPreparedRepair(string repairId)
    {
        string stage = Path.Combine(StageRoot, repairId);
        if (Directory.Exists(stage)) Directory.Delete(stage, true);
        previews.Remove(repairId);
    }

    private static async Task CreateEmptyCandidate(string path)
    {
        var schema = StorageSchema.Read(DatabaseRole.Data);
        await using var connection = Open(path, SqliteOpenMode.ReadWriteCreate);
        await connection.OpenAsync().ConfigureAwait(false);
        using (var pragmas = connection.CreateCommand()) { pragmas.CommandText = "PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF; PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;"; await pragmas.ExecuteNonQueryAsync().ConfigureAwait(false); }
        await using var transaction = connection.BeginTransaction();
        using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = schema.Sql +
            "INSERT INTO storage_identity(singleton,schema_hash) VALUES(1,$hash); PRAGMA application_id=0x4D464442; PRAGMA user_version=1;";
        command.Parameters.AddWithValue("$hash", schema.Hash);
        await command.ExecuteNonQueryAsync().ConfigureAwait(false);
        await transaction.CommitAsync().ConfigureAwait(false);
        using var seal = connection.CreateCommand(); seal.CommandText = "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;"; await seal.ExecuteNonQueryAsync().ConfigureAwait(false);
    }

    private static async Task VerifyCandidate(string path, CancellationToken token)
    {
        if (File.Exists(path + "-wal") || File.Exists(path + "-shm")) throw new StorageException(StorageError.Corrupt);
        await using var connection = Open(path, SqliteOpenMode.ReadOnly);
        await connection.OpenAsync(token).ConfigureAwait(false);
        using var command = connection.CreateCommand(); command.CommandText = "PRAGMA application_id;";
        using (var queryOnly = connection.CreateCommand()) { queryOnly.CommandText = "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;"; await queryOnly.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
        if (Convert.ToInt64(await command.ExecuteScalarAsync(token).ConfigureAwait(false)) != NativeDatabase.DataApplicationId)
            throw new StorageException(StorageError.UnsupportedVersion);
        command.CommandText = "PRAGMA user_version;";
        if (Convert.ToInt64(await command.ExecuteScalarAsync(token).ConfigureAwait(false)) != NativeDatabase.FormatVersion)
            throw new StorageException(StorageError.UnsupportedVersion);
        command.CommandText = "SELECT schema_hash FROM storage_identity WHERE singleton=1";
        if ((string?)await command.ExecuteScalarAsync(token).ConfigureAwait(false) != StorageSchema.Read(DatabaseRole.Data).Hash)
            throw new StorageException(StorageError.UnsupportedVersion);
        command.CommandText = "PRAGMA quick_check";
        if ((string?)await command.ExecuteScalarAsync(token).ConfigureAwait(false) != "ok") throw new StorageException(StorageError.Corrupt);
        command.CommandText = "PRAGMA foreign_key_check";
        await using var rows = await command.ExecuteReaderAsync(token).ConfigureAwait(false);
        if (await rows.ReadAsync(token).ConfigureAwait(false)) throw new StorageException(StorageError.Corrupt);
    }

    private static async Task ImportRecognizedRows(string source, string candidate, List<StorageRepairEntry> restored,
        List<StorageRepairEntry> skipped, List<StorageRepairEntry> uncertain, CancellationToken token)
    {
        var schema = StorageSchema.Read(DatabaseRole.Data);
        await using var dst = Open(candidate, SqliteOpenMode.ReadWriteCreate);
        await dst.OpenAsync(token).ConfigureAwait(false);
        using (var pragmas = dst.CreateCommand())
        { pragmas.CommandText = "PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF; PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;"; await pragmas.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
        await using var tx = dst.BeginTransaction();
        using (var setup = dst.CreateCommand())
        {
            setup.Transaction = tx;
            setup.CommandText = schema.Sql +
                "INSERT INTO storage_identity(singleton,schema_hash) VALUES(1,$hash); PRAGMA application_id=0x4D464442; PRAGMA user_version=1;";
            setup.Parameters.AddWithValue("$hash", schema.Hash);
            await setup.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }
        await using var src = Open(source, SqliteOpenMode.ReadOnly);
        var tables = await ReadTableOrder(dst, tx, token).ConfigureAwait(false);
        HashSet<string> sourceTables;
        try
        {
            await src.OpenAsync(token).ConfigureAwait(false);
            using (var pragma = src.CreateCommand()) { pragma.CommandText = "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;"; await pragma.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
            sourceTables = await ReadTables(src, token).ConfigureAwait(false);
        }
        catch (SqliteException error)
        {
            throw new SourceUnreadableException(error);
        }
        foreach (var unknown in sourceTables.Except(tables, StringComparer.Ordinal))
            skipped.Add(new("storage", unknown, "UNRECOGNIZED_TABLE", await CountRowsForReport(src, unknown, token, uncertain).ConfigureAwait(false)));
        foreach (string table in tables)
        {
            token.ThrowIfCancellationRequested();
            var targetInfo = await ReadColumnInfo(dst, table, tx, token).ConfigureAwait(false);
            var targetCols = targetInfo.Select(column => column.Name).ToHashSet(StringComparer.Ordinal);
            if (!sourceTables.Contains(table, StringComparer.Ordinal)) continue;
            HashSet<string> sourceCols;
            try { sourceCols = await ReadColumns(src, table, token).ConfigureAwait(false); }
            catch (SqliteException error) when (IsSourceCorruption(error))
            {
                uncertain.Add(new("storage", table, "TABLE_SCAN_TRUNCATED", 0));
                continue;
            }
            catch (SqliteException error)
            {
                throw new SourceUnreadableException(error);
            }
            var cols = targetInfo.Select(column => column.Name).Where(sourceCols.Contains).ToArray();
            if (cols.Length == 0 || table == "storage_identity") continue;
            foreach (string unknown in sourceCols.Except(targetCols, StringComparer.Ordinal))
                skipped.Add(new("storage", table + "." + unknown, "UNRECOGNIZED_COLUMN", 0));
            if (table is "windows_music_feedback_outbox" or "windows_music_sync_pending_items" or "sync_outbox_events")
            { skipped.Add(new("storage", table, "DISCARDED_SAFETY_BOUNDARY", await CountRowsForReport(src, table, token, uncertain).ConfigureAwait(false))); continue; }
            if (targetInfo.Any(column => column.NotNull && column.DefaultValue is null && !cols.Contains(column.Name, StringComparer.Ordinal)))
            { skipped.Add(new("storage", table, "MISSING_REQUIRED_COLUMN", await CountRowsForReport(src, table, token, uncertain).ConfigureAwait(false))); continue; }
            long seedRows = await CountRows(dst, table, token, tx).ConfigureAwait(false);
            string insertVerb = seedRows > 0 ? "INSERT OR REPLACE" : "INSERT";
            string columnSql = string.Join(',', cols.Select(Quote));
            string order = cols.Contains("node_id", StringComparer.Ordinal) ? " ORDER BY node_id ASC" : "";
            await using var read = src.CreateCommand();
            read.CommandText = $"SELECT {columnSql} FROM {Quote(table)}{order}";
            SqliteDataReader reader;
            try { reader = await read.ExecuteReaderAsync(token).ConfigureAwait(false); }
            catch (SqliteException error) when (IsSourceCorruption(error))
            {
                uncertain.Add(new("storage", table, "TABLE_SCAN_TRUNCATED", 0));
                restored.Add(new("storage", table, "IMPORTED", 0));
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
                            var values = new object?[cols.Length];
                            for (int i = 0; i < cols.Length; i++) values[i] = reader.IsDBNull(i) ? DBNull.Value : reader.GetValue(i);
                            batchRows.Add(values);
                        }
                    }
                    catch (SqliteException error) when (error.SqliteErrorCode is 11 or 26)
                    {
                        truncated = true;
                    }
                    catch (SqliteException error)
                    {
                        throw new SourceUnreadableException(error);
                    }
                    if (batchRows.Count == 0) break;
                    using (var batch = dst.CreateCommand()) { batch.Transaction = tx; batch.CommandText = "SAVEPOINT sp_batch"; await batch.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
                    batchOpen = true;
                    bool batchFailed = false;
                    long batchCopied = 0;
                    foreach (var values in batchRows)
                    {
                        try { batchCopied += await InsertRow(dst, tx, table, insertVerb, cols, values, token).ConfigureAwait(false); }
                        catch (SqliteException error) when (IsInvalidRow(error)) { batchFailed = true; break; }
                    }
                    if (!batchFailed)
                    {
                        copied += batchCopied;
                        using var releaseBatch = dst.CreateCommand(); releaseBatch.Transaction = tx; releaseBatch.CommandText = "RELEASE sp_batch"; await releaseBatch.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                        batchOpen = false;
                    }
                    else
                    {
                        using (var rollbackBatch = dst.CreateCommand()) { rollbackBatch.Transaction = tx; rollbackBatch.CommandText = "ROLLBACK TO sp_batch"; await rollbackBatch.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
                        using (var releaseBatch = dst.CreateCommand()) { releaseBatch.Transaction = tx; releaseBatch.CommandText = "RELEASE sp_batch"; await releaseBatch.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
                        batchOpen = false;
                        foreach (var values in batchRows)
                        {
                            using (var rowSave = dst.CreateCommand()) { rowSave.Transaction = tx; rowSave.CommandText = "SAVEPOINT sp_row"; await rowSave.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
                            try
                            {
                                int changed = await InsertRow(dst, tx, table, insertVerb, cols, values, token).ConfigureAwait(false);
                                copied += changed;
                                using var releaseRow = dst.CreateCommand(); releaseRow.Transaction = tx; releaseRow.CommandText = "RELEASE sp_row"; await releaseRow.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                            }
                            catch (SqliteException error) when (IsInvalidRow(error))
                            {
                                using var rollbackRow = dst.CreateCommand(); rollbackRow.Transaction = tx; rollbackRow.CommandText = "ROLLBACK TO sp_row; RELEASE sp_row"; await rollbackRow.ExecuteNonQueryAsync(token).ConfigureAwait(false);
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
                    using (var rollback = dst.CreateCommand()) { rollback.Transaction = tx; rollback.CommandText = "ROLLBACK TO sp_batch"; await rollback.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
                    using var cleanup = dst.CreateCommand(); cleanup.Transaction = tx; cleanup.CommandText = "RELEASE sp_batch"; await cleanup.ExecuteNonQueryAsync(token).ConfigureAwait(false);
                }
                throw;
            }
            if (truncated) uncertain.Add(new("storage", table, "TABLE_SCAN_TRUNCATED", copied));
            restored.Add(new("storage", table, "IMPORTED", copied));
            if (dropped > 0) skipped.Add(new("storage", table, "INVALID_ROWS", dropped));
        }
        }
        await ResetCloudOverwriteState(dst, tx, token).ConfigureAwait(false);
        using (var check = dst.CreateCommand())
        {
            check.Transaction = tx; check.CommandText = "PRAGMA foreign_key_check";
            await using var rows = await check.ExecuteReaderAsync(token).ConfigureAwait(false);
            if (await rows.ReadAsync(token).ConfigureAwait(false)) throw new StorageException(StorageError.Corrupt);
        }
        using (var check = dst.CreateCommand()) { check.Transaction = tx; check.CommandText = "PRAGMA quick_check"; if ((string?)await check.ExecuteScalarAsync(token).ConfigureAwait(false) != "ok") throw new StorageException(StorageError.Corrupt); }
        await tx.CommitAsync(token).ConfigureAwait(false);
        using (var seal = dst.CreateCommand()) { seal.CommandText = "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;"; await seal.ExecuteNonQueryAsync(token).ConfigureAwait(false); }
    }

    private static SqliteConnection Open(string path, SqliteOpenMode mode) => new(new SqliteConnectionStringBuilder { DataSource = path, Mode = mode, Pooling = false, DefaultTimeout = 5 }.ToString());
    private static async Task<int> InsertRow(SqliteConnection connection, SqliteTransaction transaction, string table,
        string verb, string[] columns, object?[] values, CancellationToken token)
    {
        await using var insert = connection.CreateCommand();
        insert.Transaction = transaction;
        string columnSql = string.Join(',', columns.Select(Quote));
        insert.CommandText = $"{verb} INTO {Quote(table)}({columnSql}) VALUES({string.Join(',', columns.Select((_, i) => "$p" + i))})";
        for (int i = 0; i < columns.Length; i++) insert.Parameters.AddWithValue("$p" + i, values[i] ?? DBNull.Value);
        return await insert.ExecuteNonQueryAsync(token).ConfigureAwait(false);
    }
    private static bool IsSourceCorruption(SqliteException error) => error.SqliteErrorCode is 11 or 26;
    private static bool IsInvalidRow(SqliteException error) => error.SqliteErrorCode is 19 or 20;
    private sealed class SourceUnreadableException(SqliteException inner) : Exception("Source database is unreadable.", inner);
    private static string Quote(string value) => "\"" + value.Replace("\"", "\"\"", StringComparison.Ordinal) + "\"";
    private static async Task<HashSet<string>> ReadTables(SqliteConnection connection, CancellationToken token)
    {
        using var command = connection.CreateCommand(); command.CommandText = "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY rowid";
        await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false); var names = new HashSet<string>(StringComparer.Ordinal);
        while (await reader.ReadAsync(token).ConfigureAwait(false)) names.Add(reader.GetString(0)); return names;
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
            using var command = connection.CreateCommand(); command.Transaction = transaction; command.CommandText = "PRAGMA foreign_key_list(" + Quote(child) + ")";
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
            int index = pending.Min; pending.Remove(index); string name = tables[index]; result.Add(name);
            foreach (string child in outgoing[name]) if (--indegree[child] == 0) pending.Add(order[child]);
        }
        result.AddRange(tables.Where(name => !result.Contains(name, StringComparer.Ordinal)));
        return result;
    }
    private static async Task<HashSet<string>> ReadColumns(SqliteConnection connection, string table, CancellationToken token)
    {
        using var command = connection.CreateCommand(); command.CommandText = "PRAGMA table_info(" + Quote(table) + ")";
        await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false); var names = new HashSet<string>(StringComparer.Ordinal);
        while (await reader.ReadAsync(token).ConfigureAwait(false)) names.Add(reader.GetString(1)); return names;
    }
    private sealed record ColumnInfo(string Name, bool NotNull, string? DefaultValue);
    private static async Task<List<ColumnInfo>> ReadColumnInfo(SqliteConnection connection, string table, SqliteTransaction? transaction, CancellationToken token)
    {
        using var command = connection.CreateCommand(); command.Transaction = transaction; command.CommandText = "PRAGMA table_info(" + Quote(table) + ")";
        await using var reader = await command.ExecuteReaderAsync(token).ConfigureAwait(false); var columns = new List<ColumnInfo>();
        while (await reader.ReadAsync(token).ConfigureAwait(false)) columns.Add(new(reader.GetString(1), reader.GetInt64(3) != 0, reader.IsDBNull(4) ? null : reader.GetString(4)));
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
            using var command = connection.CreateCommand(); command.Transaction = transaction;
            command.CommandText = "UPDATE " + Quote(table) + " SET " + string.Join(',', assignments);
            await command.ExecuteNonQueryAsync(token).ConfigureAwait(false);
        }
    }
    private static async Task<long> CountRows(SqliteConnection connection, string table, CancellationToken token, SqliteTransaction? transaction = null)
    { using var command = connection.CreateCommand(); command.Transaction = transaction; command.CommandText = "SELECT count(*) FROM " + Quote(table); return Convert.ToInt64(await command.ExecuteScalarAsync(token).ConfigureAwait(false)); }
    private static async Task<long> CountRowsForReport(SqliteConnection connection, string table, CancellationToken token, List<StorageRepairEntry> uncertain)
    {
        try { return await CountRows(connection, table, token).ConfigureAwait(false); }
        catch (SqliteException error) when (IsSourceCorruption(error))
        {
            uncertain.Add(new("storage", table, "TABLE_SCAN_TRUNCATED", 0));
            return 0;
        }
        catch (SqliteException error)
        {
            throw new SourceUnreadableException(error);
        }
    }
    private static bool IsWalHeaderValid(string path)
    {
        using var stream = File.OpenRead(path); Span<byte> header = stackalloc byte[32];
        if (stream.Read(header) != 32) return false;
        uint magic = System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header);
        bool little = magic == 0x377F0682;
        if (!little && magic != 0x377F0683 || System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header[4..]) != 3007000) return false;
        uint page = System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header[8..]);
        if (page < 512 || page > 65536 || (page & (page - 1)) != 0) return false;
        uint s1 = 0, s2 = 0;
        for (int i = 0; i < 24; i += 8) { uint a = little ? System.Buffers.Binary.BinaryPrimitives.ReadUInt32LittleEndian(header[i..]) : System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header[i..]); uint b = little ? System.Buffers.Binary.BinaryPrimitives.ReadUInt32LittleEndian(header[(i + 4)..]) : System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header[(i + 4)..]); s1 += a + s2; s2 += b + s1; }
        return s1 == System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header[24..]) && s2 == System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header[28..]);
    }
}
