using System.Text.Json;

namespace MeowFilm.Capabilities;

public enum FilmSearchChannelState { Idle, Loading, Completed, NoSources, Unavailable, Error, Cancelled, Unknown }

public sealed class FilmSearchContext
{
    internal FilmSearchContext(FilmSearchSession session, string selectionId, FilmEntry entry)
    {
        Session = session;
        SelectionId = selectionId;
        Entry = entry;
    }

    public FilmSearchSession Session { get; }
    public string Query => Session.Query;
    public string SessionId => Session.Id;
    public string SelectionId { get; private set; }
    public FilmEntry Entry { get; private set; }

    internal void Update(string selectionId, FilmEntry entry)
    {
        if (selectionId.Length > 0) SelectionId = selectionId;
        Entry = entry;
    }

    internal object? Reference => Session.Retired || SessionId.Length == 0
        ? null
        : new { sessionId = SessionId, selectionId = SelectionId };
}

internal static class FilmSearchJson
{
    internal static string Text(JsonElement value, string key) => value.ValueKind == JsonValueKind.Object &&
        value.TryGetProperty(key, out var field) ? DisplayText(field) : "";

    internal static string DisplayText(JsonElement field)
    {
        if (field.ValueKind == JsonValueKind.String) return field.GetString()!;
        if (field.ValueKind != JsonValueKind.Array) return "";
        var units = new char[field.GetArrayLength()];
        int index = 0;
        foreach (var unit in field.EnumerateArray())
        {
            if (unit.ValueKind != JsonValueKind.Number || !unit.TryGetUInt16(out ushort value)) return "";
            units[index++] = (char)value;
        }
        // WinUI text is a projection only; the original JSON remains the transport identity.
        return System.Text.Encoding.Unicode.GetString(System.Text.Encoding.Unicode.GetBytes(units));
    }
}
