using MeowFilm.Core.Runtime;
using System.Collections.ObjectModel;
using System.ComponentModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Scripting;
using MeowFilm.Platform.Files;

namespace MeowFilm.Capabilities;

public sealed class MusicSourcesSettingsController(MusicPreferencesService preferences, MusicScriptOwner scripts,
    Func<string, Task> revokeSource, Func<string, Task<MusicOfficialCheckResult>> checkOfficialSource,
    IRuntimeRecovery? runtimeRecovery)
    : INotifyPropertyChanged
{
    private readonly HashSet<string> selectedKeys = [];
    private bool busy;
    public event PropertyChangedEventHandler? PropertyChanged;
    public bool HasRuntimeFailure { get; private set; }
    public bool CanRecoverRuntime => HasRuntimeFailure && !busy && runtimeRecovery?.CanRetry == true;
    public bool CanEditScripts => !busy && !HasRuntimeFailure;
    public async Task RecoverRuntimeAsync()
    {
        if (!CanRecoverRuntime) return;
        busy = true; NotifySelection();
        try
        {
            await runtimeRecovery!.RetryAsync();
            await RefreshAsync();
        }
        finally { busy = false; NotifySelection(); }
    }
    public bool CanCheckSelectedSources => !busy && Items.Any(row => selectedKeys.Contains(row.Key) && !row.Checking);
    public bool CanRemoveSelectedSources => !busy && Items.Any(row => selectedKeys.Contains(row.Key) && row.IsScript);
    public void SetSelectedSources(IReadOnlyCollection<string> ids)
    {
        selectedKeys.Clear(); selectedKeys.UnionWith(ids);
        foreach (var row in Items) row.Selected = selectedKeys.Contains(row.Key);
        NotifySelection();
    }
    private void NotifySelection()
    {
        PropertyChanged?.Invoke(this, new(nameof(CanCheckSelectedSources)));
        PropertyChanged?.Invoke(this, new(nameof(CanRemoveSelectedSources)));
        PropertyChanged?.Invoke(this, new(nameof(CanEditScripts)));
        PropertyChanged?.Invoke(this, new(nameof(HasRuntimeFailure)));
        PropertyChanged?.Invoke(this, new(nameof(CanRecoverRuntime)));
    }
    private readonly Dictionary<string, MusicSourcePlatformState> officialChecks = [];
    public ObservableCollection<MusicSourceRow> Items { get; } = [];
    public async Task RefreshAsync()
    {
        var official = await preferences.GetOfficialSourcesAsync();
        Apply(official.Platforms.Select(p => MusicSourceRow.BuiltIn(p, official.Enabled.Contains(p),
            officialChecks.GetValueOrDefault(p))).Concat(Items.Where(row => row.IsScript)).ToArray());
        MusicScriptSourceSnapshot sources;
        try { sources = await scripts.ListSourcesAsync(); }
        catch (MusicLibraryException error) when (error.Code == "SCRIPT_RUNTIME_UNAVAILABLE" || runtimeRecovery?.CanRetry == true)
        {
            HasRuntimeFailure = true;
            Apply(Items.Where(row => row.IsBuiltIn).ToArray());
            return;
        }
        HasRuntimeFailure = false;
        Apply(Items.Where(row => row.IsBuiltIn).Concat(sources.Items.Select(MusicSourceRow.FromScript)).ToArray());
    }
    private void Apply(MusicSourceRow[] next)
    {
        for (int i = 0; i < next.Length; i++)
        {
            int index = -1;
            for (int candidate = 0; candidate < Items.Count; candidate++)
                if (Items[candidate].Key == next[i].Key) { index = candidate; break; }
            if (index < 0) Items.Insert(i, next[i]);
            else { if (index != i) Items.Move(index, i); if (!Items[i].MatchesData(next[i])) Items[i] = next[i]; }
        }
        while (Items.Count > next.Length) Items.RemoveAt(Items.Count - 1);
        selectedKeys.IntersectWith(Items.Select(row => row.Key));
        foreach (var row in Items) row.Selected = selectedKeys.Contains(row.Key);
        NotifySelection();
    }

    public Task EnsureLoadedAsync() => Items.Count > 0 ? Task.CompletedTask : RefreshAsync();
    public async Task CheckSelectedAsync()
    {
        var targets = Items.Where(row => selectedKeys.Contains(row.Key) && !row.Checking).ToArray();
        busy = true; NotifySelection();
        try { await Task.WhenAll(targets.Select(CheckAsync)); }
        finally { busy = false; NotifySelection(); }
    }
    public async Task RemoveSelectedAsync()
    {
        var targets = Items.Where(row => selectedKeys.Contains(row.Key) && row.IsScript).ToArray();
        busy = true; NotifySelection();
        try { foreach (var row in targets) { await revokeSource(row.InstallationId!); await scripts.RemoveAsync(row.InstallationId!, CancellationToken.None); } await RefreshAsync(); }
        finally { busy = false; NotifySelection(); }
    }
    public async Task SetEnabledAsync(MusicSourceRow row, bool enabled)
    {
        if (row.IsBuiltIn)
        {
            var current = await preferences.GetOfficialSourcesAsync();
            var targets = current.Enabled.Where(p => p != row.Platform).ToList();
            if (enabled) targets.Add(row.Platform!);
            await preferences.SaveOfficialSourcesAsync(current.Revision, targets.ToArray(), CancellationToken.None);
            Apply(Items.Select(item => item.Key == row.Key
                ? MusicSourceRow.BuiltIn(row.Platform!, enabled, officialChecks.GetValueOrDefault(row.Platform!))
                : item).ToArray());
            return;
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
        NotifySelection();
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
            for (int index = 0; index < Items.Count; index++)
                if (Items[index].Key == row.Key) { Items[index] = updated; break; }
        }
        finally { row.Checking = false; NotifySelection(); }
    }
}
