using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;

namespace MeowFilm.Capabilities;

/// <summary>Presentation projection of the runtime-normalized directory snapshot.</summary>
public sealed class FilmEpisodeDirectory : INotifyPropertyChanged
{
    private readonly ObservableCollection<FilmEpisodeItem> episodes = [];
    private readonly ObservableCollection<FilmCandidateItem> candidates = [];
    private string mode = "";
    private JsonElement rows;
    private string currentPoster = "";
    private string currentOverview = "";
    private IReadOnlyList<string> currentFallbackImageCandidates = [];
    private FilmEpisodeItem? selectedEpisode;
    private FilmCandidateItem? selectedCandidate;

    public IReadOnlyList<FilmEpisodeItem> Episodes => episodes;
    public IReadOnlyList<FilmCandidateItem> Candidates => candidates;
    public double HorizontalOffset { get; set; }
    internal double VerticalOffset { get; set; }
    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler? DataReady;
    public event EventHandler? ActiveSelectionChanged;

    internal bool Apply(string nextMode, JsonElement nextRows, string poster, string overview, IReadOnlyList<string> fallbackImageCandidates)
    {
        string previousActive = selectedEpisode?.Identity ?? selectedCandidate?.Id ?? "";
        bool sameInputs = mode == nextMode && currentPoster == poster &&
            currentOverview == overview && currentFallbackImageCandidates.SequenceEqual(fallbackImageCandidates, StringComparer.Ordinal) && FilmJson.Equal(rows, nextRows);
        if (sameInputs) return false;

        mode = nextMode;
        currentPoster = poster;
        currentOverview = overview;
        currentFallbackImageCandidates = fallbackImageCandidates;
        rows = FilmJson.Copy(nextRows);
        bool structureChanged = false;

        if (nextMode == "movies")
        {
            var duplicates = new Dictionary<string, int>(StringComparer.Ordinal);
            var previousChoices = candidates.ToDictionary(item => item.Id, StringComparer.Ordinal);
            var nextChoices = FilmJson.Array(rows).Select(row =>
            {
                var candidate = FilmCandidateItem.Read(row, poster, overview);
                int count = duplicates.GetValueOrDefault(candidate.DisplayLabel) + 1;
                duplicates[candidate.DisplayLabel] = count;
                if (count > 1) candidate = candidate with { DisplayLabel = $"{candidate.DisplayLabel} ({count})" };
                if (previousChoices.TryGetValue(candidate.Id, out var existing) && existing.SameDisplay(candidate))
                    candidate = existing;
                candidate.Select(FilmJson.Bool(row, "active"));
                return candidate;
            }).ToArray();

            selectedCandidate = nextChoices.FirstOrDefault(c => c.IsSelected);
            if (Synchronize(candidates, nextChoices, item => item.Id))
            {
                structureChanged = true;
                PropertyChanged?.Invoke(this, new(nameof(Candidates)));
            }
            if (episodes.Count > 0)
            {
                selectedEpisode?.Select(false);
                selectedEpisode = null;
                ClearItems(episodes);
                structureChanged = true;
                PropertyChanged?.Invoke(this, new(nameof(Episodes)));
            }
            DataReady?.Invoke(this, EventArgs.Empty);
            if (previousActive != (selectedCandidate?.Id ?? "")) ActiveSelectionChanged?.Invoke(this, EventArgs.Empty);
            return structureChanged;
        }

        if (nextMode is "episodes" or "files")
        {
            var rowArray = FilmJson.Array(rows);
            var previous = episodes.ToDictionary(item => item.Identity, StringComparer.Ordinal);
            var used = new HashSet<FilmEpisodeItem>(ReferenceEqualityComparer.Instance);
            var next = new FilmEpisodeItem?[rowArray.Length];
            for (int index = 0; index < rowArray.Length; index++)
            {
                var row = rowArray[index];
                string identity = FilmJson.RequiredText(row, "id");
                if (!previous.TryGetValue(identity, out var item) || !used.Add(item)) continue;
                item.Apply(row, poster, fallbackImageCandidates);
                next[index] = item;
            }
            for (int index = 0; index < rowArray.Length; index++)
            {
                if (next[index] is not null) continue;
                var row = rowArray[index];
                int? season = FilmJson.Integer(row, "season"), number = FilmJson.Integer(row, "episode");
                var slot = episodes.FirstOrDefault(item => !used.Contains(item) && item.Season == season && item.Number == number && season is not null && number is not null);
                if (slot is null) continue;
                used.Add(slot);
                slot.Rebind(FilmJson.RequiredText(row, "id"), row, poster, fallbackImageCandidates);
                next[index] = slot;
            }
            var reusable = episodes.Where(item => !used.Contains(item)).ToArray();
            int reuse = 0;
            for (int index = 0; index < rowArray.Length; index++)
            {
                if (next[index] is { } matched) continue;
                var row = rowArray[index];
                string identity = FilmJson.RequiredText(row, "id");
                if (reuse < reusable.Length)
                {
                    var item = reusable[reuse++];
                    item.Rebind(identity, row, poster, fallbackImageCandidates);
                    next[index] = item;
                }
                else
                {
                    var item = new FilmEpisodeItem(identity);
                    item.Apply(row, poster, fallbackImageCandidates);
                    next[index] = item;
                }
            }
            var nextItems = next.Select(item => item!).ToArray();

            selectedEpisode = nextItems.FirstOrDefault(e => e.IsSelected);
            if (SynchronizeBySlot(episodes, nextItems, item => item.SlotId))
            {
                structureChanged = true;
                PropertyChanged?.Invoke(this, new(nameof(Episodes)));
            }
            if (candidates.Count > 0)
            {
                selectedCandidate?.Select(false);
                selectedCandidate = null;
                ClearItems(candidates);
                structureChanged = true;
                PropertyChanged?.Invoke(this, new(nameof(Candidates)));
            }
            DataReady?.Invoke(this, EventArgs.Empty);
            if (previousActive != (selectedEpisode?.Identity ?? "")) ActiveSelectionChanged?.Invoke(this, EventArgs.Empty);
            return structureChanged;
        }

        if (episodes.Count > 0)
        {
            selectedEpisode?.Select(false);
            selectedEpisode = null;
            ClearItems(episodes);
            structureChanged = true;
            PropertyChanged?.Invoke(this, new(nameof(Episodes)));
        }
        if (candidates.Count > 0)
        {
            selectedCandidate?.Select(false);
            selectedCandidate = null;
            ClearItems(candidates);
            structureChanged = true;
            PropertyChanged?.Invoke(this, new(nameof(Candidates)));
        }
        DataReady?.Invoke(this, EventArgs.Empty);
        if (previousActive.Length > 0) ActiveSelectionChanged?.Invoke(this, EventArgs.Empty);
        return structureChanged;
    }

    internal void SyncPlaying(bool isPlaying)
    {
        foreach (var item in episodes)
            item.SetPlaying(isPlaying && item.IsSelected);
    }

    private static void ClearItems<T>(ObservableCollection<T> target)
    {
        for (int i = target.Count - 1; i >= 0; i--) target.RemoveAt(i);
    }

    private static bool Synchronize<T>(ObservableCollection<T> target, IReadOnlyList<T> next, Func<T, string> keyOf)
        where T : class
    {
        if (target.SequenceEqual(next, ReferenceEqualityComparer.Instance)) return false;
        var keep = next.Select(keyOf).ToHashSet(StringComparer.Ordinal);
        for (int i = target.Count - 1; i >= 0; i--)
        {
            if (!keep.Contains(keyOf(target[i]))) target.RemoveAt(i);
        }
        for (int index = 0; index < next.Count; index++)
        {
            var item = next[index];
            if (index < target.Count && ReferenceEquals(target[index], item)) continue;
            string key = keyOf(item);
            int existingIndex = -1;
            for (int j = index; j < target.Count; j++)
            {
                if (string.Equals(keyOf(target[j]), key, StringComparison.Ordinal)) { existingIndex = j; break; }
            }
            if (existingIndex >= 0)
            {
                if (!ReferenceEquals(target[existingIndex], item)) target[existingIndex] = item;
                if (existingIndex != index) target.Move(existingIndex, index);
            }
            else
            {
                target.Insert(index, item);
            }
        }
        return true;
    }

    private static bool SynchronizeBySlot<T>(ObservableCollection<T> target, IReadOnlyList<T> next, Func<T, Guid> keyOf)
        where T : class
    {
        if (target.SequenceEqual(next, ReferenceEqualityComparer.Instance)) return false;
        var keep = next.Select(keyOf).ToHashSet();
        for (int i = target.Count - 1; i >= 0; i--)
        {
            if (!keep.Contains(keyOf(target[i]))) target.RemoveAt(i);
        }
        for (int index = 0; index < next.Count; index++)
        {
            var item = next[index];
            if (index < target.Count && ReferenceEquals(target[index], item)) continue;
            Guid key = keyOf(item);
            int existingIndex = -1;
            for (int j = index; j < target.Count; j++)
            {
                if (keyOf(target[j]) == key) { existingIndex = j; break; }
            }
            if (existingIndex >= 0)
            {
                if (!ReferenceEquals(target[existingIndex], item)) target[existingIndex] = item;
                if (existingIndex != index) target.Move(existingIndex, index);
            }
            else
            {
                target.Insert(index, item);
            }
        }
        return true;
    }
}

public sealed record FilmDirectTarget(string Json)
{
    internal static FilmDirectTarget Empty { get; } = new("null");
    internal static FilmDirectTarget Read(JsonElement value) => value.ValueKind is JsonValueKind.Undefined ? Empty : new(value.GetRawText());
    internal JsonElement ToJson() => JsonDocument.Parse(Json).RootElement.Clone();
}

public sealed class FilmEpisodeItem : INotifyPropertyChanged
{
    private sealed record Display(int? Season, int? Number, string NumberLabel, string Title,
        string FileName, string Overview, string Image, IReadOnlyList<string> ImageCandidates, string Duration, string Path, string Quality,
        FilmDirectTarget Direct);
    private Display display = new(null, null, "", "", "", "", "", [], "", "", "", FilmDirectTarget.Empty);
    private bool selected;
    private bool playing;

    internal FilmEpisodeItem(string identity) { Identity = identity; }
    public string Identity { get; private set; }
    internal Guid SlotId { get; } = Guid.NewGuid();

    internal void Rebind(string identity, JsonElement row, string fallbackPoster, IReadOnlyList<string> fallbackImageCandidates)
    {
        if (Identity != identity)
        {
            Identity = identity;
            Changed(nameof(Identity));
            Changed(nameof(CanSelect));
        }
        Apply(row, fallbackPoster, fallbackImageCandidates);
    }

    internal void SetPlaying(bool value)
    {
        if (playing == value) return;
        playing = value;
        Changed(nameof(IsPlaying));
    }

    internal void Apply(JsonElement row, string fallbackPoster, IReadOnlyList<string> fallbackImageCandidates)
    {
        int? season = FilmJson.Integer(row, "season");
        int? episode = FilmJson.Integer(row, "episode");
        string numberLabel = FilmJson.Text(row, "numberLabel");
        string title = FilmJson.Text(row, "title");
        string fileName = FilmJson.Text(row, "fileName");
        string summary = FilmJson.Text(row, "summary");
        string still = FilmJson.Text(row, "still");
        string duration = FilmJson.Text(row, "duration");
        string path = FilmJson.Text(row, "path");
        string quality = FilmJson.Text(row, "quality");
        bool active = FilmJson.Bool(row, "active");
        var direct = FilmDirectTarget.Read(FilmJson.Member(row, "direct"));

        var imageCandidates = new List<string>();
        void AddImage(string address) { if (address.Length > 0 && !imageCandidates.Contains(address, StringComparer.Ordinal)) imageCandidates.Add(address); }
        AddImage(still);
        foreach (var address in fallbackImageCandidates) AddImage(address);
        var next = new Display(
            season,
            episode,
            numberLabel,
            title.Length > 0 ? title : fileName,
            fileName,
            summary,
            imageCandidates.FirstOrDefault() ?? fallbackPoster,
            imageCandidates,
            duration,
            path,
            quality,
            direct);

        if (display != next)
        {
            var old = display;
            display = next;
            if (old.Season != next.Season) Changed(nameof(Season));
            if (old.Number != next.Number) Changed(nameof(Number));
            if (old.NumberLabel != next.NumberLabel) Changed(nameof(EpisodeNumberLabel));
            if (old.Title != next.Title) { Changed(nameof(Title)); Changed(nameof(Label)); }
            if (old.FileName != next.FileName) Changed(nameof(OriginalName));
            if (old.Overview != next.Overview) { Changed(nameof(Overview)); Changed(nameof(HasOverview)); }
            if (old.Image != next.Image) Changed(nameof(Image));
            if (!old.ImageCandidates.SequenceEqual(next.ImageCandidates, StringComparer.Ordinal)) Changed(nameof(ImageCandidates));
            if (old.Duration != next.Duration) { Changed(nameof(Duration)); Changed(nameof(HasDuration)); }
            if (old.Path != next.Path) Changed(nameof(Path));
            if (old.Quality != next.Quality) Changed(nameof(Quality));
            if (old.Direct != next.Direct) Changed(nameof(Direct));
        }

        Select(active);
    }

    internal void Select(bool value)
    {
        if (selected == value) return;
        selected = value;
        Changed(nameof(IsSelected));
        Changed(nameof(CurrentStatus));
    }

    public int? Season => display.Season;
    public int? Number => display.Number;
    public string OriginalName => display.FileName;
    public string Title => display.Title;
    public string EpisodeNumberLabel => display.NumberLabel.Length > 0 ? $"第{display.NumberLabel}集" : display.Title;
    public string Label => display.Title;
    public string Quality => display.Quality;
    internal JsonElement Direct => display.Direct.ToJson();
    public string Overview => display.Overview;
    public bool HasOverview => display.Overview.Length > 0;
    public string Image => display.Image;
    public string ArtworkIdentity => SlotId.ToString("N");
    public IReadOnlyList<string> ImageCandidates => display.ImageCandidates;
    public string Duration => display.Duration;
    public bool HasDuration => display.Duration.Length > 0;
    public string Path => display.Path;
    public bool CanSelect => Identity.Length > 0;
    public string CurrentStatus => IsSelected ? "当前" : "";
    public bool IsSelected => selected;
    public bool IsPlaying => playing;
    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
}

public sealed class FilmDirectoryRow(string name, string path, bool isDirectory, string? itemId, bool isCurrent)
{
    public string Name { get; } = name;
    public string Path { get; } = path;
    public bool IsDirectory { get; } = isDirectory;
    public string? ItemId { get; } = itemId;
    public bool IsCurrent { get; } = isCurrent;
    public string Label => IsDirectory ? "目录 · " + Name : IsCurrent ? "当前 · " + Name : Name;

    internal FilmDirectoryRow WithCurrent(bool current) =>
        IsCurrent == current ? this : new(Name, Path, IsDirectory, ItemId, current);
}

/// <summary>Groups returned file paths into a folder tree; clicking forwards semantic itemId to Node.</summary>
internal sealed class FilmDirectory
{
    private sealed class Folder(string path, Folder? parent)
    {
        internal readonly string Path = path;
        internal readonly Folder? Parent = parent;
        internal readonly Dictionary<string, Folder> Children = new(StringComparer.Ordinal);
        internal readonly List<FilmDirectoryRow> Files = [];
    }

    private readonly Folder root = new("", null);
    private Folder current;
    private string currentItemId;

    internal FilmDirectory(JsonElement rawItems, string currentItemId)
    {
        current = root;
        this.currentItemId = currentItemId;
        foreach (var file in FilmJson.Array(rawItems))
        {
            string itemId = FilmJson.RequiredText(file, "id");
            string name = FilmJson.Text(file, "fileName");
            if (name.Length == 0) name = FilmJson.Text(file, "title");
            string path = FilmJson.Text(file, "path");
            string[] segments = path.Split(['/', '\\'], StringSplitOptions.RemoveEmptyEntries);
            var folder = root;
            for (int index = 0; index < segments.Length - 1; index++)
            {
                string segment = segments[index];
                if (!folder.Children.TryGetValue(segment, out var child))
                    folder.Children.Add(segment, child = new(folder.Path + "/" + segment, folder));
                folder = child;
            }
            string displayName = name.Length > 0 ? name : segments.LastOrDefault() ?? itemId;
            folder.Files.Add(new(displayName, path, false, itemId, FilmJson.Bool(file, "active")));
        }
    }

    internal string Path => current.Path.Length == 0 ? "/" : current.Path;
    internal bool CanBack => current.Parent is not null;
    internal IReadOnlyList<FilmDirectoryRow> Rows => current.Children.Select(pair =>
        new FilmDirectoryRow(pair.Key, pair.Value.Path, true, null, false)).Concat(current.Files.Select(row =>
            row.WithCurrent(currentItemId.Length > 0 ? row.ItemId == currentItemId : row.IsCurrent))).ToArray();

    internal bool UpdateCurrent(string itemId)
    {
        if (currentItemId == itemId) return false;
        currentItemId = itemId;
        return true;
    }

    internal void Back() { if (current.Parent is { } parent) current = parent; }

    internal void Enter(FilmDirectoryRow row)
    {
        if (!row.IsDirectory || !current.Children.TryGetValue(row.Name, out var folder) || folder.Path != row.Path)
            throw new FilmPlaybackException("INVALID_REQUEST");
        current = folder;
    }
}
