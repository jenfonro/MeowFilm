using System.Text.Json;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal sealed class CatScriptTransport(IRuntimeClient runtime)
{
    private static readonly TimeSpan ProbeTimeout = TimeSpan.FromSeconds(180);

    internal async Task<JsonElement> CallAsync(string operation, object parameters, CancellationToken token)
    {
        try
        {
            var reply = operation == "probe"
                ? await runtime.CallAsync("cat.script." + operation, parameters, ProbeTimeout, token).ConfigureAwait(false)
                : await runtime.CallAsync("cat.script." + operation, parameters, token).ConfigureAwait(false);
            return Value(reply, token);
        }
        catch (BridgeException error) when (error.Code == "CANCELLED" && token.IsCancellationRequested)
        { throw new OperationCanceledException(error.Message, error, token); }
        catch (BridgeException error) when (error.Code == "CANCELLED")
        { throw new FilmSourceException("CANCELLED", error.Message); }
    }

    private static JsonElement Value(JsonElement reply, CancellationToken token)
    {
        // IRuntimeClient validates the complete cat.script.v2 envelope.
        if (!reply.GetProperty("ok").GetBoolean())
        {
            string code = reply.GetProperty("code").GetString()!;
            if (code == "CANCELLED" && token.IsCancellationRequested) throw new OperationCanceledException(code, token);
            if (code == "CANCELLED") throw new FilmSourceException("CANCELLED");
            throw new FilmSourceException(code);
        }
        token.ThrowIfCancellationRequested();
        return reply.GetProperty("value");
    }

    internal static string Text(JsonElement value, string property)
    {
        Require(value.ValueKind == JsonValueKind.Object && value.TryGetProperty(property, out var text) &&
            text.ValueKind == JsonValueKind.String);
        return value.GetProperty(property).GetString()!;
    }

    internal static string? OptionalText(JsonElement value, string property) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(property, out var text) &&
        text.ValueKind == JsonValueKind.String ? text.GetString() : null;

    internal static long Integer(JsonElement value, string property)
    {
        Require(value.ValueKind == JsonValueKind.Object && value.TryGetProperty(property, out var number) &&
            number.ValueKind == JsonValueKind.Number && number.TryGetInt64(out long integer) &&
            integer >= 0 && integer <= BridgeCodec.MaximumSafeInteger);
        return value.GetProperty(property).GetInt64();
    }

    internal static void Require(bool condition)
    {
        if (!condition) throw new FilmSourceException("INVALID_RESPONSE");
    }
}

/// <summary>Thin client adapter delegating cat source probing to Node's cat.script.probe owner.</summary>
internal sealed class FilmSourceProbe(CatScriptTransport transport, FilmCatSource cat, FilmVideoSource site)
{
    internal async Task<FilmSourceDetection> RunAsync(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        JsonElement value;
        try
        {
            value = await transport.CallAsync("probe", new
            {
                installationId = cat.InstallationId,
                generation = cat.Generation,
                siteId = site.Key.SiteKey,
                siteApi = site.Api,
                siteName = site.Name,
                actions = site.Actions
            }, token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { throw; }
        catch (FilmSourceException error) when (IsStaleCancellation(error.Code))
        {
            throw new OperationCanceledException(error.Code, error, token);
        }
        catch (BridgeException error) when (IsStaleCancellation(error.Code))
        {
            throw new OperationCanceledException(error.Code, error, token);
        }

        token.ThrowIfCancellationRequested();
        string result = CatScriptTransport.Text(value, "result");
        CatScriptTransport.Require(result is "valid" or "search_error" or "category_error" or "invalid" or "skipped");
        long checkedAt = CatScriptTransport.Integer(value, "checkedAt");
        CatScriptTransport.Require(value.TryGetProperty("playbackResolved", out var resolved) &&
            resolved.ValueKind is JsonValueKind.True or JsonValueKind.False);
        CatScriptTransport.Require(value.TryGetProperty("steps", out var stepsValue) &&
            stepsValue.ValueKind == JsonValueKind.Array);

        var steps = new List<FilmSourceProbeStep>();
        foreach (var step in stepsValue.EnumerateArray())
        {
            CatScriptTransport.Require(step.ValueKind == JsonValueKind.Object);
            string operation = CatScriptTransport.Text(step, "operation");
            string status = CatScriptTransport.Text(step, "status");
            string? reason = CatScriptTransport.OptionalText(step, "reason");
            steps.Add(new(operation, status, reason));
        }

        return new(result, checkedAt, resolved.GetBoolean(), Array.AsReadOnly(steps.ToArray()));
    }

    private static bool IsStaleCancellation(string code) =>
        code is "CANCELLED" or "STALE_SESSION" or "HOST_CLOSED" or "CLOSED" or "DISABLED" or "STARTING";
}
