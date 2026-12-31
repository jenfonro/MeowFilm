using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using MeowFilm.Capabilities.Library;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

public sealed class MusicPlatformPriorityRow(string platform, bool enabled) : ISettingsPriorityItem
{
    private bool isEnabled = enabled;
    public string Platform { get; } = platform;
    public string Label => Platform switch { "karaoke" => "逐字", "translation" => "翻译", "romanization" => "音译", "origin" => "原平台", _ => MusicPlatformInfo.DisplayName(Platform) };
    public string? LogoUri => MusicPlatformInfo.LogoUri(Platform);
    public bool Enabled => isEnabled;
    internal void Apply(bool value)
    {
        if (isEnabled == value) return;
        isEnabled = value;
        PropertyChanged?.Invoke(this, new(nameof(Enabled)));
    }
    public event PropertyChangedEventHandler? PropertyChanged;
}

public sealed record MusicAppearancePalette(string Key, string Name, string Color)
{
    public string Key { get; } = Key;
    public string Name { get; } = Name;
    public string Color { get; } = Color;

    public static IReadOnlyList<MusicAppearancePalette> Options { get; } = Array.AsReadOnly(new[]
    {
        new MusicAppearancePalette("lilac", "星紫", "#D7D1F7"),
        new MusicAppearancePalette("coral", "桃雾", "#EFCFD0"),
        new MusicAppearancePalette("mint", "薄荷", "#E1FCED"),
        new MusicAppearancePalette("silver", "银霜", "#DAD8D9"),
        new MusicAppearancePalette("lemon", "暖柠", "#FCF7D7"),
        new MusicAppearancePalette("rose", "蔷薇", "#F0D0E7"),
        new MusicAppearancePalette("periwinkle", "雾蓝", "#DAE1FB"),
        new MusicAppearancePalette("peach", "杏橙", "#F6E7D4"),
        new MusicAppearancePalette("sky", "晴空", "#D7E8FA")
    });

    public static Brush Brush(string key)
    {
        var value = ColorValue(key);
        AppearanceColors.TryParse(value, out var color);
        return new SolidColorBrush(color);
    }
    public static bool IsValid(string key) =>
        Options.Any(p => p.Key == key) || AppearanceColors.TryParse(key, out _);
    public static string ColorValue(string key) =>
        Options.FirstOrDefault(p => p.Key == key)?.Color ??
        (AppearanceColors.TryParse(key, out var color) ? AppearanceColors.Hex(color) : Options[0].Color);
}

public sealed class MusicQualityRow(string key, bool enabled) : ISettingsPriorityItem
{
    private bool isEnabled = enabled;
    public string Key { get; } = key;
    public bool Enabled => isEnabled;
    public string Label => MusicQualityLabels.Name(Key);
    internal void Apply(bool value)
    {
        if (isEnabled == value) return;
        isEnabled = value;
        PropertyChanged?.Invoke(this, new(nameof(Enabled)));
    }
    public event PropertyChangedEventHandler? PropertyChanged;
}

/// <summary>A user-confirmed wrong source of one song, until restored.</summary>
public sealed class MusicSourceExclusionRow : INotifyPropertyChanged
{
    private bool canRestore;

    public MusicSourceExclusionRow(string songId, string provider, string platform, string title, string artist,
        string providerName, MusicSourceExclusionTier tier = MusicSourceExclusionTier.ProviderPlatform, bool canRestore = true, string? recordingSourceKey = null)
    {
        SongId = songId; Provider = provider; Platform = platform;
        Title = title; Artist = artist; ProviderName = providerName;
        Tier = tier; RecordingSourceKey = recordingSourceKey;
        this.canRestore = canRestore;
    }

    public string SongId { get; }
    public string Provider { get; }
    public string Platform { get; }
    public string Title { get; }
    public string Artist { get; }
    public string ProviderName { get; }
    public MusicSourceExclusionTier Tier { get; }
    public bool IsRecordingExclusion => Tier == MusicSourceExclusionTier.Recording;
    public string? RecordingSourceKey { get; }
    public string DisplayScope => IsRecordingExclusion ? $"{ProviderName}（单录音）" : ProviderName;
    public string PlatformName => MusicSourceRow.PlatformName(Platform);
    public string SongText => Artist.Length == 0 ? Title : $"{Title} - {Artist}";
    public bool CanRestore
    {
        get => canRestore;
        internal set
        {
            if (canRestore == value) return;
            canRestore = value;
            PropertyChanged?.Invoke(this, new(nameof(CanRestore)));
        }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
}

/// <summary>A pickable value of the manual exclusion form.</summary>
public sealed record MusicExclusionOption(string Key, string Name, string Detail = "")
{
    public string Key { get; } = Key;
    public string Name { get; } = Name;
    public string Detail { get; } = Detail;
}

public sealed class MusicSearchKindSettings(string kind) : INotifyPropertyChanged
{
    private int pages = 1, concurrency = 1, cacheMinutes = 60;
    private string[] savedOrder = [], savedEnabled = [];
    public string Kind { get; } = kind;
    public int Pages => pages;
    public int Concurrency => concurrency;
    public int CacheMinutes => cacheMinutes;
    public ObservableCollection<MusicPlatformPriorityRow> Platforms { get; } = [];
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void Apply(MusicSearchKindRecord value)
    {
        var enabled = value.Enabled.ToHashSet(StringComparer.Ordinal);
        var order = value.Order;
        savedOrder = order;
        savedEnabled = value.Enabled.ToArray();
        order = order.Concat(MusicPreferencesService.SearchPlatforms.Except(order)).ToArray();
        MusicSettingsPageController.ReconcilePriorityRows(Platforms, order, row => row.Platform,
            key => new(key, enabled.Contains(key)),
            (row, key) => row.Apply(enabled.Contains(key)));
        pages = (int)value.Pages; concurrency = (int)value.Concurrency; cacheMinutes = (int)value.CacheMinutes;
        Changed(nameof(Pages));
        Changed(nameof(Concurrency));
        Changed(nameof(CacheMinutes));
    }

    internal SearchKindState Snapshot() => new(savedOrder, savedEnabled, pages, concurrency, cacheMinutes);

    private void Changed([CallerMemberName] string name = "") =>
        PropertyChanged?.Invoke(this, new(name));
}

internal sealed record SearchKindState(string[] Order, string[] Enabled, int Pages, int Concurrency, int CacheMinutes)
{
    internal MusicSearchKindRecord ToRecord() => new(Order, Enabled, Pages, Concurrency, CacheMinutes);
}

public sealed class MusicFeedbackPlatformRow(string platform) : INotifyPropertyChanged
{
    private bool enabled;
    public string Platform { get; } = platform;
    public string Label => MusicPlatformInfo.DisplayName(Platform);
    public bool Enabled => enabled;
    internal void Apply(bool value)
    {
        if (enabled == value) return;
        enabled = value;
        PropertyChanged?.Invoke(this, new(nameof(Enabled)));
    }
    public event PropertyChangedEventHandler? PropertyChanged;
}

