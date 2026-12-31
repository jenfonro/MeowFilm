using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record FilmDanmakuSettings(bool Enabled = true, int DisplayArea = 50, int Opacity = 80, int FontScale = 100,
    bool BlockFixed = false, bool BlockScroll = false, bool BlockColor = false, bool BlockAdvanced = false, bool BlockRepeatCount = false);

internal sealed class FilmDanmakuSettingsStore(IStorageDatabase database)
{
    internal static readonly double[] Rates = [0.75, 1, 1.25, 1.5, 2, 2.5, 3];
    internal FilmDanmakuSettings Current { get; private set; } = new();
    internal double DefaultRate { get; private set; } = 1;
    internal event Action? Changed;
    private readonly SemaphoreSlim writes = new(1, 1);

    internal async Task LoadAsync(CancellationToken token)
    {
        (Current, DefaultRate) = await database.ReadSnapshotAsync(db =>
        {
            var model = db.Query("""
                SELECT enabled, display_area, opacity, font_scale, block_fixed, block_scroll, block_color, block_advanced, block_repeat_count
                FROM film_danmaku_settings WHERE singleton=1
                """, r => new FilmDanmakuSettings(r.GetBool(0), r.GetInt32(1), r.GetInt32(2), r.GetInt32(3), r.GetBool(4),
                    r.GetBool(5), r.GetBool(6), r.GetBool(7), r.GetBool(8))).SingleOrDefault() ?? new();
            double rate = db.Query("SELECT default_rate FROM windows_film_player_preferences WHERE singleton=1",
                r => r.GetDouble(0)).SingleOrDefault(1d);
            return (model, rate);
        }, token);
        Changed?.Invoke();
    }

    internal async Task SaveDefaultAsync(double value)
    {
        await database.WriteAsync(db =>
        {
            db.Execute("""
                INSERT INTO windows_film_player_preferences(singleton,default_rate) VALUES(1,$rate)
                ON CONFLICT(singleton) DO UPDATE SET default_rate=excluded.default_rate
                """, ("$rate", value));
            return true;
        });
        DefaultRate = value;
        Changed?.Invoke();
    }

    internal async Task SetAsync(Func<FilmDanmakuSettings, FilmDanmakuSettings> change)
    {
        await writes.WaitAsync();
        try
        {
            var next = change(Current);
            if (next == Current) return;
            await database.WriteAsync(db =>
            {
                db.Execute("""
                    INSERT OR REPLACE INTO film_danmaku_settings(singleton,enabled,display_area,opacity,font_scale,
                        block_fixed,block_scroll,block_color,block_advanced,block_repeat_count)
                    VALUES(1,$enabled,$area,$opacity,$scale,$fixed,$scroll,$color,$advanced,$repeat)
                    """, ("$enabled", next.Enabled ? 1 : 0), ("$area", next.DisplayArea), ("$opacity", next.Opacity),
                    ("$scale", next.FontScale), ("$fixed", next.BlockFixed ? 1 : 0), ("$scroll", next.BlockScroll ? 1 : 0),
                    ("$color", next.BlockColor ? 1 : 0), ("$advanced", next.BlockAdvanced ? 1 : 0),
                    ("$repeat", next.BlockRepeatCount ? 1 : 0));
                SyncOutboxHelper.EnqueueInTransaction(db, "film_preferences", "singleton", "upsert");
                return true;
            });
            SyncOutboxHelper.NotifyCommitted("film_preferences", "singleton");
            Current = next;
            Changed?.Invoke();
        }
        finally { writes.Release(); }
    }

    internal async Task<SettingsTransferGroupResult> ImportAsync(JsonElement block)
    {
        var result = new SettingsTransferGroupResult("film", "danmaku");
        bool Bool(string name, bool old)
        {
            if (SettingsTransferJson.TryGetBool(block, name, out bool value)) return value;
            if (block.TryGetProperty(name, out _)) result.AddUnadopted("invalid_" + name);
            return old;
        }
        int Number(string name, int old, Func<int, bool> valid)
        {
            if (SettingsTransferJson.TryGetInt32(block, name, out int value) && valid(value)) return value;
            if (block.TryGetProperty(name, out _)) result.AddUnadopted("invalid_" + name);
            return old;
        }
        var before = Current;
        await SetAsync(old => new(Bool("enabled", old.Enabled), Number("displayArea", old.DisplayArea, v => v is 25 or 50 or 75 or 100),
            Number("opacity", old.Opacity, v => v is >= 10 and <= 100), Number("fontScale", old.FontScale, v => v is 75 or 85 or 100 or 115 or 130),
            Bool("blockFixed", old.BlockFixed), Bool("blockScroll", old.BlockScroll), Bool("blockColor", old.BlockColor),
            Bool("blockAdvanced", old.BlockAdvanced), Bool("blockRepeatCount", old.BlockRepeatCount)));
        if (Current != before) result.Applied++; else result.Unchanged++;
        return result;
    }
}
