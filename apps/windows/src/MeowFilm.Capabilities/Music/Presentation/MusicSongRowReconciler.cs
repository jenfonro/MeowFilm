using System.Collections.ObjectModel;

namespace MeowFilm.Capabilities;

internal static class MusicSongRowReconciler
{
    internal static void Reconcile(ObservableCollection<SongRow> target, IReadOnlyList<SongRow> next)
    {
        var available = target.GroupBy(row => row.SelectionKey, StringComparer.Ordinal)
            .ToDictionary(group => group.Key, group => new Queue<SongRow>(group), StringComparer.Ordinal);
        var rows = next.Select(song =>
        {
            if (!available.TryGetValue(song.SelectionKey, out var occurrences) || occurrences.Count == 0) return song;
            var retained = occurrences.Dequeue();
            if (!ReferenceEquals(retained, song)) retained.ApplyRepository(song.Record);
            return retained;
        }).ToArray();
        var retainedRows = rows.ToHashSet(ReferenceEqualityComparer.Instance);
        for (int index = target.Count - 1; index >= 0; index--)
            if (!retainedRows.Contains(target[index])) target.RemoveAt(index);
        for (int index = 0; index < rows.Length; index++)
        {
            var row = rows[index];
            if (index < target.Count && ReferenceEquals(target[index], row)) continue;
            int previous = -1;
            for (int position = index + 1; position < target.Count; position++)
                if (ReferenceEquals(target[position], row)) { previous = position; break; }
            if (previous >= 0) target.Move(previous, index);
            else target.Insert(index, row);
        }
    }
}
