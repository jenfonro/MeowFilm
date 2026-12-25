namespace MeowFilm.Core.Collections;

public static class KeyedCollectionSync
{
    public static void Sync<T, TKey>(IList<T> target, IReadOnlyList<T> desired,
        Func<T, TKey> keySelector, Action<T, T>? updateExisting = null,
        IEqualityComparer<TKey>? comparer = null)
    {
        ArgumentNullException.ThrowIfNull(target); ArgumentNullException.ThrowIfNull(desired);
        ArgumentNullException.ThrowIfNull(keySelector);
        comparer ??= EqualityComparer<TKey>.Default;
        var desiredKeys = new HashSet<TKey>(comparer);
        for (int i = 0; i < desired.Count; i++) desiredKeys.Add(keySelector(desired[i]));
        for (int i = target.Count - 1; i >= 0; i--)
            if (!desiredKeys.Contains(keySelector(target[i]))) target.RemoveAt(i);
        for (int i = 0; i < desired.Count; i++)
        {
            var wanted = desired[i]; var key = keySelector(wanted);
            int found = -1;
            for (int j = i; j < target.Count; j++) if (comparer.Equals(keySelector(target[j]), key)) { found = j; break; }
            if (found < 0) target.Insert(i, wanted);
            else { if (found != i) { var item = target[found]; target.RemoveAt(found); target.Insert(i, item); } updateExisting?.Invoke(target[i], wanted); }
        }
    }
}
