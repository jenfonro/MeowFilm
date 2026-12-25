using MeowFilm.Desktop;
using System.Text.Json;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

internal sealed class HistoryDebugAdapter(HistoryPage page) : IDebugModuleAdapter
{
    private static readonly IReadOnlyList<string> Targets =
    [
        "history", "history.film", "history.novel"
    ];

    public string DebugModuleId => page.Id;
    public IReadOnlyList<string> SupportedDebugTargets => Targets;

    public string? DescribeCurrentTarget(bool settingsOpen, out string? settingsSection)
    {
        settingsSection = null;
        return "history";
    }

    public async Task<bool> TryOpenDebugTargetAsync(string target, JsonElement? parameters, CancellationToken cancellationToken)
    {
        string? wantedTab = target switch
        {
            "history.film" => "film",
            "history.novel" => "novel",
            "history" => DebugParams.GetString(parameters, "tab") ?? DebugParams.GetString(parameters, "domain"),
            _ => null
        };
        if (target is not ("history" or "history.film" or "history.novel"))
            return false;

        if (!string.IsNullOrWhiteSpace(wantedTab))
        {
            var normalizedTab = wantedTab.Trim().ToLowerInvariant();
            if (normalizedTab is not ("film" or "novel"))
                throw DebugApiException.InvalidArgument($"Unsupported history tab '{wantedTab}' (expected 'film' or 'novel').");
            await page.SelectTabAsync(normalizedTab, cancellationToken);
        }
        else
        {
            page.ActiveController.TryExitData();
        }

        if (DebugParams.GetString(parameters, "section") is { Length: > 0 } section)
            page.ActiveController.OpenDataSection(section);
        return true;
    }


    public Task<object?> BuildDebugContentAsync(bool settingsOpen, int maxItems, bool includeRaw, CancellationToken cancellationToken)
    {
        var controller = page.ActiveController;
        var tabs = DesktopDebugTabs.FromDefinitions(page.Tabs.Select(tab => (tab.Id, tab.Label)).ToArray(), page.SelectedTab, "domain");

        string domainKind = controller.Domain;
        var active = controller.ActiveData;
        object[] sections = controller.IsData
            ? [new DebugSection(0, active.Key, active.Title, domainKind, "grid", active.ShowPageAction,
                active.Items.Count, active.Items.Take(maxItems).Select((card, index) => ProjectCard(card, index, domainKind)).ToArray())]
            : controller.Sections.Select((section, index) => (object)new DebugSection(index, section.Key, section.Title,
                domainKind, "rail", true, section.Items.Count,
                section.Items.Take(maxItems).Select((card, itemIndex) => ProjectCard(card, itemIndex, domainKind)).ToArray())).ToArray();

        var sectionError = controller.IsData
            ? (controller.ActiveData.State == CatalogSectionState.Failed ? controller.ActiveData.StatusText : "")
            : controller.Sections.FirstOrDefault(s => s.State == CatalogSectionState.Failed)?.StatusText ?? "";

        return Task.FromResult<object?>(new DebugContent(Target: "history",
                Kind: "sections",
                Loading: controller.IsLoading,
                Error: sectionError.Length > 0 ? sectionError : null,
                Tabs: tabs,
                Sections: sections,
                HasMore: controller.IsData && controller.ActiveData.ShowPageAction).WithExtra(new { selectedTab = page.SelectedTab, viewMode = controller.IsData ? "grid" : "home" }));
    }

    private static object ProjectCard(ICatalogCardDisplay card, int index, string kind) => new
    {
        index,
        id = card.Id,
        kind,
        title = card.Title,
        subtitle = card.Subtitle,
        badge = card.TextBadge,
        score = card.Score,
        poster = card.Poster,
        actions = new[] { "open" }
    };

    public async Task<object?> TryHandleDebugActionAsync(string action, JsonElement? parameters, bool settingsOpen, CancellationToken cancellationToken)
    {
        var controller = page.ActiveController;
        switch (action)
        {
            case "refresh":
                await controller.ReloadAsync(cancellationToken);
                return new { refreshed = true, tab = page.SelectedTab };

            case "tab.select":
            {
                var matched = DebugLookup.ResolveTab(page.Tabs.ToArray(), parameters, "History tab", (tab, id) =>
                    string.Equals(tab.Id, id, StringComparison.OrdinalIgnoreCase) || string.Equals(tab.Label, id, StringComparison.OrdinalIgnoreCase));
                await page.SelectTabAsync(matched.Id, cancellationToken);
                return new { group = "domain", selected = matched.Id };
            }

            case "section.more":
            {
                if (!controller.IsHome)
                    throw DebugApiException.InvalidState("section.more is only supported on history home view.");
                var sec = ResolveSection(controller, parameters);
                await controller.OpenSectionAsync(sec);
                return new { invoked = true, tab = page.SelectedTab, section = sec.Key, title = sec.Title };
            }

            case "section.item.invoke":
            {
                ICatalogCardDisplay card;
                if (controller.IsData)
                {
                    card = ResolveCard(controller.ActiveData.Items, parameters, "itemIndex", "itemId");
                }
                else
                {
                    var sec = ResolveSection(controller, parameters);
                    card = ResolveCard(sec.Items, parameters, "itemIndex", "itemId");
                }
                await controller.ActivateCardAsync(card);
                return new { invoked = true, tab = page.SelectedTab, id = card.Id, title = card.Title };
            }

            case "list.item.invoke":
            {
                if (!controller.IsData)
                    throw DebugApiException.InvalidState("list.item.invoke is only supported in secondary grid mode; use section.item.invoke on home mode.");
                var card = ResolveCard(controller.ActiveData.Items, parameters, "index", "id");
                await controller.ActivateCardAsync(card);
                return new { invoked = true, tab = page.SelectedTab, id = card.Id, title = card.Title };
            }

            case "list.load_more":
                if (controller.IsData)
                {
                    await controller.LoadMoreDataAsync();
                    return new { loadedMore = true, count = controller.ActiveData.Items.Count };
                }
                return new { loadedMore = false };

            case "setting.action":
            {
                var cmd = (DebugParams.GetString(parameters, "command") ?? "").Trim().ToLowerInvariant();
                if (cmd == "clear_history")
                {
                    var dom = DebugParams.GetString(parameters, "domain")?.Trim().ToLowerInvariant() ?? page.SelectedTab;
                    IHistoryDomainProvider targetController = dom == "novel" ? page.NovelController : page.FilmController;
                    await targetController.ClearHistoryDirectAsync(cancellationToken);
                    return new { executed = true, domain = targetController.Domain, command = cmd };
                }
                if (cmd == "request_clear_history")
                {
                    var dom = DebugParams.GetString(parameters, "domain")?.Trim().ToLowerInvariant() ?? page.SelectedTab;
                    IHistoryDomainProvider targetController = dom == "novel" ? page.NovelController : page.FilmController;
                    _ = targetController.InvokeSectionActionAsync(targetController.HistorySection, page.DialogOwner);
                    return new { requested = true, domain = targetController.Domain, command = cmd };
                }
                return null;
            }

            default:
                return null;
        }
    }

    private static HistoryHomeSection ResolveSection(IHistoryDomainProvider controller, JsonElement? parameters) =>
        DebugLookup.ResolveSection(controller.Sections.ToArray(), parameters, "History section", (section, id) =>
            string.Equals(section.Key, id, StringComparison.OrdinalIgnoreCase) || string.Equals(section.Title, id, StringComparison.OrdinalIgnoreCase));
    private static ICatalogCardDisplay ResolveCard(IReadOnlyList<ICatalogCardDisplay> items, JsonElement? parameters, string indexKey, string idKey)
    {
        if (items.Count == 0) throw DebugApiException.InvalidState("Target history section has no items.");
        return DesktopDebugCatalog.ResolveCard(items, parameters, "History item", card => card.Id, card => card.Title, indexKey == "itemIndex");
    }
}
