using System.Runtime.CompilerServices;
using System.Text.Json;
using MeowFilm.Core.Runtime;
using MeowFilm.Media;

namespace MeowFilm.Capabilities;

internal sealed class FilmPlaybackClient(IRuntimeClient client)
{
    internal async Task<JsonElement> CallAsync(string operation, object parameters, CancellationToken token = default)
    {
        var envelope = await client.CallAsync("film." + operation, FilmJson.Encode(parameters), token).ConfigureAwait(false);
        if (envelope.ValueKind != JsonValueKind.Object || FilmJson.Text(envelope, "contract") != "film.playback.v1")
            throw new FilmPlaybackException("INVALID_RESPONSE");
        var ok = FilmJson.Member(envelope, "ok");
        if (ok.ValueKind == JsonValueKind.False)
            throw new FilmPlaybackException(FilmJson.RequiredText(envelope, "code"));
        if (ok.ValueKind != JsonValueKind.True || !envelope.TryGetProperty("value", out var value))
            throw new FilmPlaybackException("INVALID_RESPONSE");
        return value.Clone();
    }

    internal Task<JsonElement> CommandAsync(Guid sessionId, string action, object? parameters = null,
        CancellationToken token = default)
    {
        var values = new Dictionary<string, object?> { ["sessionId"] = sessionId.ToString(), ["action"] = action };
        if (parameters is not null)
            foreach (var field in FilmJson.Encode(parameters).EnumerateObject()) values.Add(field.Name, field.Value);
        return CallAsync("session.command", values, token);
    }

    internal async IAsyncEnumerable<FilmPlaybackSnapshot> ObserveAsync(Guid sessionId, long after,
        [EnumeratorCancellation] CancellationToken token)
    {
        await foreach (var value in client.EventsAsync("film", sessionId, after, token).ConfigureAwait(false))
        {
            var snapshot = new FilmPlaybackSnapshot(value);
            if (snapshot.SessionId != sessionId) throw new FilmPlaybackException("INVALID_RESPONSE");
            yield return snapshot;
        }
    }

    internal async Task<FilmPlayResolution> ResolvePlayAsync(Guid sessionId,
        IReadOnlyDictionary<string, object?> input, CancellationToken token = default)
    {
        var raw = await ResolveValueAsync(sessionId, input, token).ConfigureAwait(false);
        return FilmPlayResolution.Read(raw);
    }

    internal Task<JsonElement> ReportProgressAsync(Guid sessionId, string occurrenceId,
        double position, double duration, bool paused, CancellationToken token = default) =>
        CallAsync("play.progress", new
        {
            sessionId = sessionId.ToString(), occurrenceId, position, duration, paused
        }, token);

    internal Task<JsonElement> BlockSourceAsync(Guid sessionId, string occurrenceId,
        bool wholeItem, CancellationToken token = default) =>
        CallAsync("play.block", new { sessionId = sessionId.ToString(), occurrenceId, wholeItem }, token);

    internal async Task<FilmPlayResolution> SwitchAsync(Guid sessionId, string failedCandidateId, bool paused,
        CancellationToken token = default) => FilmPlayResolution.Read(await ResolveValueAsync(sessionId,
        new Dictionary<string, object?>
        {
            ["mode"] = "smart", ["action"] = "switch",
            ["failedCandidateId"] = failedCandidateId, ["paused"] = paused
        }, token).ConfigureAwait(false));

    internal async Task<FilmPlayResolution> NextAsync(Guid sessionId, bool paused,
        CancellationToken token = default) => FilmPlayResolution.Read(await ResolveValueAsync(sessionId,
        new Dictionary<string, object?>
        {
            ["mode"] = "smart", ["action"] = "next", ["paused"] = paused
        }, token).ConfigureAwait(false));

    internal async Task<FilmChapterSegments> RecognizeChaptersAsync(Guid sessionId, string occurrenceId,
        IReadOnlyList<FilmMediaChapter> chapters, CancellationToken token = default)
    {
        var value = await CallAsync("play.chapters", new
        {
            sessionId = sessionId.ToString(), occurrenceId,
            chapters = chapters.Select(chapter => new
            {
                title = chapter.Title,
                start = chapter.StartSeconds,
                end = chapter.EndSeconds
            }).ToArray()
        }, token).ConfigureAwait(false);
        return FilmChapterSegments.Read(value);
    }

    private async Task<JsonElement> ResolveValueAsync(Guid sessionId, IReadOnlyDictionary<string, object?> input,
        CancellationToken token)
    {
        var parameters = new Dictionary<string, object?>(input, StringComparer.Ordinal);
        parameters["sessionId"] = sessionId.ToString();
        return await CallAsync("play.resolve", parameters, token).ConfigureAwait(false);
    }

    internal async Task ReleaseAsync(Guid sessionId, bool keepMedia = false, CancellationToken token = default)
    {
        var result = await CallAsync("session.release", new { sessionId = sessionId.ToString(), keepMedia }, token).ConfigureAwait(false);
        if (!FilmJson.Bool(result, "released") && !FilmJson.Bool(result, "retained"))
            throw new FilmPlaybackException("INVALID_RESPONSE");
    }
}
