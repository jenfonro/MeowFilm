using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using MeowFilm.Core.Debug;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Platform.Debug;

public sealed class DebugStorageQueryHost(NativeDatabase database) : IDebugStorageQueryHost
{
    public async Task<object> ExecuteReadOnlyQueryAsync(string sql, JsonElement? parameters, int maxRows, CancellationToken cancellationToken)
    {
        if (string.IsNullOrWhiteSpace(sql))
            throw DebugApiException.InvalidArgument("SQL query must be a non-empty string.");
        maxRows = Math.Clamp(maxRows, 1, 5000);
        var started = Stopwatch.GetTimestamp();
        var result = await database.ReadAsync(session =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            try
            {
                using var cmd = session.Connection.CreateCommand();
                cmd.CommandText = sql;
                BindDebugParameters(cmd, parameters);
                using var reader = cmd.ExecuteReader();
                var columns = new string[reader.FieldCount];
                var seenNames = new Dictionary<string, int>(StringComparer.Ordinal);
                for (int i = 0; i < columns.Length; i++)
                {
                    var rawName = reader.GetName(i);
                    if (seenNames.TryGetValue(rawName, out var count))
                    {
                        seenNames[rawName] = count + 1;
                        columns[i] = $"{rawName}_{count + 1}";
                    }
                    else { seenNames[rawName] = 1; columns[i] = rawName; }
                }
                var rows = new List<Dictionary<string, object?>>();
                bool truncated = false;
                while (reader.Read())
                {
                    if (rows.Count >= maxRows) { truncated = true; break; }
                    var row = new Dictionary<string, object?>(columns.Length, StringComparer.Ordinal);
                    for (int i = 0; i < columns.Length; i++)
                    {
                        var value = reader.IsDBNull(i) ? null : reader.GetValue(i);
                        if (value is byte[] blob) value = Convert.ToBase64String(blob);
                        row[columns[i]] = value;
                    }
                    rows.Add(row);
                }
                return (columns, rows, truncated);
            }
            catch (SqliteException ex) { throw DebugApiException.InvalidArgument($"Read-only SQL query failed: {ex.Message}"); }
            catch (InvalidOperationException ex) { throw DebugApiException.InvalidArgument($"Read-only SQL query failed: {ex.Message}"); }
        }, cancellationToken).ConfigureAwait(false);
        var elapsedMs = Stopwatch.GetElapsedTime(started).TotalMilliseconds;
        var dbLabel = database.Role == DatabaseRole.Cache ? "cache" : "data";
        if (DebugLog.IsEnabled)
            DebugLog.Info(DebugCategories.Storage, "debug-sql", "query.readonly",
                new { db = dbLabel, sql, rowCount = result.rows.Count, truncated = result.truncated }, durationMs: elapsedMs);
        return new { db = dbLabel, columns = result.columns, rows = result.rows, rowCount = result.rows.Count,
            truncated = result.truncated, durationMs = Math.Round(elapsedMs, 3) };
    }

    private static void BindDebugParameters(SqliteCommand cmd, JsonElement? parameters)
    {
        if (parameters is not { } p) return;
        if (p.ValueKind == JsonValueKind.Array)
        {
            var sqlText = cmd.CommandText;
            string? numberedPrefix = sqlText.Contains("$1", StringComparison.Ordinal) ? "$" : sqlText.Contains("?1", StringComparison.Ordinal) ? "?" : sqlText.Contains("@1", StringComparison.Ordinal) ? "@" : sqlText.Contains(":1", StringComparison.Ordinal) ? ":" : null;
            var values = p.EnumerateArray().Select(JsonToDbValue).ToArray();
            if (numberedPrefix is not null) for (int i = 0; i < values.Length; i++) cmd.Parameters.AddWithValue($"{numberedPrefix}{i + 1}", values[i]);
            else { cmd.CommandText = RewritePositionalPlaceholders(sqlText, values.Length); for (int i = 0; i < values.Length; i++) cmd.Parameters.AddWithValue($"$__p{i + 1}", values[i]); }
        }
        else if (p.ValueKind == JsonValueKind.Object)
            foreach (var prop in p.EnumerateObject()) cmd.Parameters.AddWithValue(prop.Name.StartsWith('$') || prop.Name.StartsWith('@') || prop.Name.StartsWith(':') ? prop.Name : "$" + prop.Name, JsonToDbValue(prop.Value));
    }

    private static string RewritePositionalPlaceholders(string sql, int count)
    {
        if (count <= 0 || !sql.Contains('?')) return sql;
        var sb = new StringBuilder(sql.Length + count * 4); bool inSingle=false,inDouble=false,inLineComment=false,inBlockComment=false; int nextIndex=1;
        for (int i=0;i<sql.Length;i++) { char c=sql[i], next=i+1<sql.Length?sql[i+1]:'\0'; if(inLineComment){sb.Append(c);if(c=='\n')inLineComment=false;continue;} if(inBlockComment){sb.Append(c);if(c=='*'&&next=='/'){sb.Append(next);inBlockComment=false;i++;}continue;} if(inSingle){sb.Append(c);if(c=='\''&&next=='\''){sb.Append(next);i++;continue;}if(c=='\'')inSingle=false;continue;} if(inDouble){sb.Append(c);if(c=='"'&&next=='"'){sb.Append(next);i++;continue;}if(c=='"')inDouble=false;continue;} if(c=='-'&&next=='-'){inLineComment=true;sb.Append(c);sb.Append(next);i++;continue;} if(c=='/'&&next=='*'){inBlockComment=true;sb.Append(c);sb.Append(next);i++;continue;} if(c=='\''){inSingle=true;sb.Append(c);continue;} if(c=='"'){inDouble=true;sb.Append(c);continue;} if(c=='?'&&!char.IsAsciiDigit(next)&&nextIndex<=count){sb.Append("$__p").Append(nextIndex++);continue;} sb.Append(c); }
        return sb.ToString();
    }
    private static object JsonToDbValue(JsonElement value) => value.ValueKind switch { JsonValueKind.Null or JsonValueKind.Undefined => DBNull.Value, JsonValueKind.String => value.GetString()!, JsonValueKind.True => 1L, JsonValueKind.False => 0L, JsonValueKind.Number when value.TryGetInt64(out var i) => i, JsonValueKind.Number => value.GetDouble(), _ => value.GetRawText() };
}
