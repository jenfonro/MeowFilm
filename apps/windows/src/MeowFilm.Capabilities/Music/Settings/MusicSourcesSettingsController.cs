using System.Collections.ObjectModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Scripting;
using MeowFilm.Platform.Files;

namespace MeowFilm.Capabilities;

public sealed class MusicSourcesSettingsController(MusicPreferencesService preferences, MusicScriptOwner scripts,
    Func<string, Task> revokeSource, Func<string, Task<MusicOfficialCheckResult>> checkOfficialSource)
{
    private readonly Dictionary<string, MusicSourcePlatformState> officialChecks = [];
    public ObservableCollection<MusicSourceRow> Items { get; } = [];
    public async Task RefreshAsync()
    {
        var official = await preferences.GetOfficialSourcesAsync();
        var sources = await scripts.ListSourcesAsync();
        var next = official.Platforms.Select(p => MusicSourceRow.BuiltIn(p, official.Enabled.Contains(p), officialChecks.GetValueOrDefault(p)))
            .Concat(sources.Items.Select(MusicSourceRow.FromScript)).ToArray();
        for (int i = 0; i < next.Length; i++)
        {
            var old = Items.FirstOrDefault(row => row.Key == next[i].Key);
            int index = old is null ? -1 : Items.IndexOf(old);
            if (index < 0) Items.Insert(i, next[i]);
            else { if (index != i) Items.Move(index, i); if (!Items[i].MatchesData(next[i])) Items[i] = next[i]; }
        }
        while (Items.Count > next.Length) Items.RemoveAt(Items.Count - 1);
    }
    public async Task SetEnabledAsync(MusicSourceRow row, bool enabled)
    {
        if (row.IsBuiltIn)
        {
            var current = await preferences.GetOfficialSourcesAsync();
            var targets = current.Enabled.Where(p => p != row.Platform).ToList();
            if (enabled) targets.Add(row.Platform!);
            await preferences.SaveOfficialSourcesAsync(current.Revision, targets.ToArray(), CancellationToken.None);
        }
        else
        {
            if (!enabled) await revokeSource(row.InstallationId!);
            await scripts.SetEnabledAsync(row.InstallationId!, enabled, CancellationToken.None);
        }
        await RefreshAsync();
    }
    public async Task AddNetworkAsync(string name, string address)
    {
        var detail = await scripts.DownloadAsync(address, CancellationToken.None);
        if (name.Length > 0) await scripts.EditAsync(detail.Item.InstallationId, name, cancellationToken: CancellationToken.None);
        await RefreshAsync();
    }
    public async Task AddFileAsync(string path, string? installationId = null)
    {
        var selected = await SelectedScriptSnapshot.ReadAsync(path, CancellationToken.None);
        if (installationId is not null) await revokeSource(installationId);
        await scripts.AddAsync(selected.Bytes, selected.Basename, installationId, CancellationToken.None);
        await RefreshAsync();
    }
    public async Task<string?> ReadAddressAsync(MusicSourceRow row) =>
        (await scripts.GetSourceDetailAsync(row.InstallationId!)).Item.Origin.Url;
    public async Task EditAsync(MusicSourceRow row, string name, string address)
    {
        await scripts.EditAsync(row.InstallationId!, name, address, row.Kind == MusicSourceKind.Network, CancellationToken.None);
        await RefreshAsync();
    }
    public async Task UpdateAsync(MusicSourceRow row)
    {
        await revokeSource(row.InstallationId!);
        await scripts.UpdateAsync(row.InstallationId!, CancellationToken.None); await RefreshAsync();
    }
    public async Task RollbackAsync(MusicSourceRow row)
    {
        await revokeSource(row.InstallationId!);
        await scripts.RollbackAsync(row.InstallationId!, CancellationToken.None); await RefreshAsync();
    }
    public async Task RemoveAsync(MusicSourceRow row)
    {
        await revokeSource(row.InstallationId!);
        await scripts.RemoveAsync(row.InstallationId!, CancellationToken.None); await RefreshAsync();
    }
    public async Task CheckAsync(MusicSourceRow row)
    {
        row.Checking = true;
        try
        {
            MusicSourceRow updated;
            if (row.IsBuiltIn)
            {
                var result = await checkOfficialSource(row.Platform!);
                var state = new MusicSourcePlatformState(row.Platform!, result.State == "ok" ? "ok" : "failed");
                officialChecks[row.Platform!] = state;
                var current = Items.FirstOrDefault(item => item.Key == row.Key);
                updated = MusicSourceRow.BuiltIn(row.Platform!, current?.Enabled ?? row.Enabled, state);
            }
            else updated = MusicSourceRow.FromScript((await scripts.CheckSourceAsync(row.InstallationId!)).Item);
            var existing = Items.FirstOrDefault(item => item.Key == row.Key);
            if (existing is not null) Items[Items.IndexOf(existing)] = updated;
        }
        finally { row.Checking = false; }
    }
}
