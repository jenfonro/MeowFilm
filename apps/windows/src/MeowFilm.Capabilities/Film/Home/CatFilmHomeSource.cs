using System.Text.Json;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal sealed record CatFilmCategoryDescriptor(string Id, string Title,
    IReadOnlyList<CatalogFilterRowDefinition> FilterRows, FilmCatSource Cat, FilmVideoSource Video);

internal sealed record CatFilmHomeSnapshot(IReadOnlyList<FilmHomeSection> Sections,
    IReadOnlyList<CatFilmCategoryDescriptor> Categories);

internal sealed record CatFilmCategoryPage(IReadOnlyList<FilmCardItem> Items, int? NextPage);

internal sealed class CatFilmHomeSource(IRuntimeClient runtime)
{
    private const int PreviewCategoryCount = 6;
    private readonly CatScriptTransport transport = new(runtime);

    internal async Task<CatFilmHomeSnapshot> LoadHomeAsync(FilmCatSource cat, FilmVideoSource video,
        Func<bool> canSchedule, CancellationToken ct)
    {
        var fields = await InvokeAsync("home", cat, video, new { }, ct).ConfigureAwait(false);
        var filterMap = fields.TryGetProperty("filters", out var filterValue) && filterValue.ValueKind == JsonValueKind.Object
            ? filterValue : default;
        var categoryList = new List<CatFilmCategoryDescriptor>();
        if (fields.TryGetProperty("class", out var classValue) && classValue.ValueKind == JsonValueKind.Array)
        {
            foreach (var row in classValue.EnumerateArray())
            {
                string? id = OptionalText(row, "type_id");
                string? title = OptionalText(row, "type_name");
                if (string.IsNullOrEmpty(id) || string.IsNullOrEmpty(title)) continue;
                JsonElement rows = filterMap.ValueKind == JsonValueKind.Object && filterMap.TryGetProperty(id, out var value) ? value : default;
                categoryList.Add(new CatFilmCategoryDescriptor(id, title, ParseFilters(rows), cat, video));
            }
        }
        CatFilmCategoryDescriptor[] categories = categoryList.ToArray();

        var recommendations = ReadList(fields);
        Exception? recommendationError = null;
        if (recommendations.Count == 0 && video.Actions.Contains("homeVod", StringComparer.Ordinal))
        {
            ct.ThrowIfCancellationRequested();
            if (!canSchedule()) throw new OperationCanceledException(ct);
            try { recommendations = ReadList(await InvokeAsync("homeVod", cat, video, new { }, ct).ConfigureAwait(false)); }
            catch (Exception error) when (error is not OperationCanceledException) { recommendationError = error; }
        }

        var sections = new List<FilmHomeSection>();
        if (recommendations.Count > 0)
            sections.Add(FilmHomeSection.ForCat("recommend", "推荐", Items(recommendations, video), canOpenTitle: false));
        else if (recommendationError is not null)
            sections.Add(FilmHomeSection.FailedForCat("recommend", "推荐", canOpenTitle: false));

        var previewTasks = categories.Take(PreviewCategoryCount).Select(async category =>
        {
            try
            {
                ct.ThrowIfCancellationRequested();
                if (!canSchedule()) throw new OperationCanceledException(ct);
                var page = await LoadCategoryAsync(category, new Dictionary<string, string>(), 1, ct).ConfigureAwait(false);
                return (category, items: (IReadOnlyList<FilmCardItem>)page.Items.Take(12).ToArray(), error: (Exception?)null);
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception error) when (error is not OperationCanceledException)
            { return (category, items: (IReadOnlyList<FilmCardItem>)[], error); }
        }).ToArray();
        var previews = await Task.WhenAll(previewTasks).ConfigureAwait(false);
        var previewById = new Dictionary<string, (CatFilmCategoryDescriptor category, IReadOnlyList<FilmCardItem> items, Exception? error)>(StringComparer.Ordinal);
        foreach (var preview in previews)
            previewById.TryAdd(preview.category.Id, preview);
        foreach (var category in categories)
        {
            if (previewById.TryGetValue(category.Id, out var preview))
            {
                sections.Add(preview.error is null
                    ? FilmHomeSection.ForCat(category.Id, category.Title, preview.items, category)
                    : FilmHomeSection.FailedForCat(category.Id, category.Title, category));
            }
            else
            {
                sections.Add(FilmHomeSection.ForCat(category.Id, category.Title, [], category));
            }
        }
        return new(sections, categories);
    }

    internal async Task<CatFilmCategoryPage> LoadCategoryAsync(CatFilmCategoryDescriptor category,
        IReadOnlyDictionary<string, string> filters, int page, CancellationToken ct)
    {
        var active = filters.Where(pair => pair.Value.Length > 0).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        var fields = await InvokeAsync("category", category.Cat, category.Video,
            new { id = category.Id, page = page.ToString(System.Globalization.CultureInfo.InvariantCulture),
                filter = active.Count > 0, filters = active }, ct).ConfigureAwait(false);
        if (fields.ValueKind != JsonValueKind.Object || !fields.TryGetProperty("list", out var list) ||
            list.ValueKind != JsonValueKind.Array) throw new FilmSourceException("INVALID_RESPONSE");
        var items = Items(list.EnumerateArray().ToArray(), category.Video);
        int current = fields.TryGetProperty("page", out var pageValue) && int.TryParse(pageValue.ToString(), out int parsed) ? parsed : page;
        int? pageCount = fields.TryGetProperty("pagecount", out var countValue) && int.TryParse(countValue.ToString(), out int count) ? count : null;
        return new(items, pageCount is { } total ? current < total ? current + 1 : null : items.Count > 0 ? current + 1 : null);
    }

    private async Task<JsonElement> InvokeAsync(string operation, FilmCatSource cat, FilmVideoSource video,
        object payload, CancellationToken ct)
    {
        if (!cat.CanDetect) throw new FilmSourceException("NOT_READY");
        var root = await transport.CallAsync("invoke", new { installationId = cat.InstallationId, generation = cat.Generation,
            siteId = video.Key.SiteKey, operation, payload }, ct).ConfigureAwait(false);
        if (root.ValueKind != JsonValueKind.String) return root;
        using var document = JsonDocument.Parse(root.GetString()!);
        return document.RootElement.Clone();
    }

    private static IReadOnlyList<CatalogFilterRowDefinition> ParseFilters(JsonElement rows)
    {
        if (rows.ValueKind != JsonValueKind.Array) return [];
        var result = new List<CatalogFilterRowDefinition>();
        foreach (var row in rows.EnumerateArray())
        {
            string? key = OptionalText(row, "key");
            string? title = OptionalText(row, "name");
            if (string.IsNullOrEmpty(key) || string.IsNullOrEmpty(title)) continue;
            if (!row.TryGetProperty("value", out var values) || values.ValueKind != JsonValueKind.Array) continue;
            var options = new List<CatalogFilterOptionDefinition>();
            foreach (var option in values.EnumerateArray())
            {
                string? name = OptionalText(option, "n");
                string? val = OptionalText(option, "v");
                if (name is null || val is null) continue;
                options.Add(new CatalogFilterOptionDefinition(name, val));
            }
            if (options.Count == 0) continue;
            result.Add(new CatalogFilterRowDefinition(key, title, options[0].Value, options.ToArray()));
        }
        return result;
    }

    private static IReadOnlyList<JsonElement> ReadList(JsonElement root) =>
        root.ValueKind == JsonValueKind.Object && root.TryGetProperty("list", out var value) && value.ValueKind == JsonValueKind.Array
            ? value.EnumerateArray().ToArray() : [];

    private static IReadOnlyList<FilmCardItem> Items(IReadOnlyList<JsonElement> rows, FilmVideoSource video)
    {
        string sourceKey = video.Key.InstallationId + ":" + video.Key.SiteKey;
        var result = new List<FilmCardItem>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var row in rows)
        {
            if (row.ValueKind != JsonValueKind.Object) continue;
            string? title = OptionalText(row, "vod_name");
            if (string.IsNullOrWhiteSpace(title) || !row.TryGetProperty("vod_id", out var detail)) continue;
            string? id = TryScalarText(detail);
            if (string.IsNullOrEmpty(id)) continue;
            string poster = OptionalText(row, "vod_pic") ?? "", remark = OptionalText(row, "vod_remarks") ?? "";
            string detailKind = detail.ValueKind == JsonValueKind.String ? "text" : "number";
            string cardId = sourceKey + "|" + detailKind + ":" + id;
            if (!seen.Add(cardId)) continue;
            var site = new FilmSiteEntryRef(sourceKey, video.Key.InstallationId, video.Key.SiteKey, detail.Clone(), title, remark, poster);
            string targetId = "work:" + NormalizeWorkKey(title);
            var entry = new FilmEntry(targetId, title, title, Poster: poster, TextBadge: remark,
                SiteLabel: video.Name, SiteEntry: site);
            result.Add(new(cardId, title, poster, "") { TextBadge = remark, Entry = entry });
        }
        return result;
    }


    private static string NormalizeWorkKey(string value)
    {
        var normalized = value.Normalize(System.Text.NormalizationForm.FormKC).ToLowerInvariant();
        var chars = normalized.Where(ch => !char.IsWhiteSpace(ch) && !char.IsPunctuation(ch) && !char.IsSymbol(ch)).ToArray();
        return chars.Length == 0 ? normalized : new string(chars);
    }
    private static string? OptionalText(JsonElement value, string key)
    {
        if (value.ValueKind != JsonValueKind.Object || !value.TryGetProperty(key, out var found) ||
            found.ValueKind is JsonValueKind.Null or JsonValueKind.Undefined) return null;
        return TryScalarText(found);
    }
    private static string? TryScalarText(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.String => value.GetString(),
        JsonValueKind.Number => value.ToString(),
        _ => null
    };
}
