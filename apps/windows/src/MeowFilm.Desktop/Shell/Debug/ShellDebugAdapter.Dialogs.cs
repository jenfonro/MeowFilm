using System.Text.Json;
using MeowFilm.Core.Debug;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Windows.Foundation;

namespace MeowFilm.Desktop;

internal sealed partial class ShellDebugAdapter
{
    private object? BuildActiveDialogStateOnUi()
    {
        if (shell.ActiveModalHost is not { ActiveContent: { } activePanel } host) return null;
        if (activePanel is IDesktopDebugModal modal)
        {
            var info = modal.DescribeDebugDialog();
            var explicitButtons = info.Buttons.Select((b, index) => (object)new
            {
                index,
                label = b.Label,
                automationName = b.AutomationName ?? b.Label,
                enabled = b.Enabled,
                kind = b.Action
            }).ToArray();
            return DescribeDialogSurface(
                id: info.Id,
                kind: info.Kind,
                fallbackTitle: info.FallbackTitle,
                message: info.Message,
                surface: info.Surface,
                explicitButtons: explicitButtons,
                stackDepth: host.StackDepth);
        }
        return DescribeDialogSurface(
            id: "channel-dialog",
            kind: "channel-dialog",
            fallbackTitle: NullIfEmpty(AutomationProperties.GetName(activePanel)) ?? "弹出层",
            message: "",
            surface: activePanel,
            explicitButtons: null,
            stackDepth: host.StackDepth);
    }

    private async Task<object> HandleDialogActionAsync(JsonElement? parameters)
    {
        var act = (DebugParams.GetString(parameters, "action") ?? "dismiss").Trim().ToLowerInvariant();
        var btnIndex = DebugParams.GetInt(parameters, "index");
        var btnLabel = DebugParams.GetString(parameters, "label")?.Trim();

        if (shell.ActiveModalHost is not { ActiveContent: { } activePanel } host)
            throw DebugApiException.InvalidState("No matching active dialog for dialog.action.");

        if (activePanel is IDesktopDebugModal modal)
        {
            if (act == "button")
            {
                var btns = modal.DescribeDebugDialog().Buttons;
                if (btnIndex is { } idx && idx >= 0 && idx < btns.Length)
                    act = btns[idx].Action;
                else if (!string.IsNullOrWhiteSpace(btnLabel) &&
                    btns.FirstOrDefault(b => string.Equals(b.Label, btnLabel, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(b.AutomationName, btnLabel, StringComparison.OrdinalIgnoreCase)) is { Label: not null } matched)
                    act = matched.Action;
            }
            return await modal.HandleDebugActionAsync(act);
        }

        if (act is "cancel" or "dismiss" or "close")
        {
            host.RequestClose();
            return new { dialog = "channel-dialog", action = "dismiss" };
        }

        throw DebugApiException.InvalidArgument($"No matching button for action '{act}' on 'channel-dialog'.");
    }

    private object DescribeDialogSurface(
        string id,
        string kind,
        string fallbackTitle,
        string message,
        FrameworkElement surface,
        object[]? explicitButtons,
        int stackDepth)
    {
        object? bounds = null;
        object? windowCenterOffset = null;
        if (surface.IsLoaded && surface.XamlRoot is not null && shell.Root.XamlRoot is not null && surface.ActualWidth > 0 && surface.ActualHeight > 0)
        {
            try
            {
                var rect = surface.TransformToVisual(shell.Root).TransformBounds(new Rect(0, 0, surface.ActualWidth, surface.ActualHeight));
                bounds = new
                {
                    x = Math.Round(rect.X, 1),
                    y = Math.Round(rect.Y, 1),
                    w = Math.Round(rect.Width, 1),
                    h = Math.Round(rect.Height, 1)
                };
                if (shell.Root.ActualWidth > 0 && shell.Root.ActualHeight > 0)
                {
                    double centerX = rect.X + rect.Width / 2.0;
                    double centerY = rect.Y + rect.Height / 2.0;
                    windowCenterOffset = new
                    {
                        dx = Math.Round(centerX - shell.Root.ActualWidth / 2.0, 1),
                        dy = Math.Round(centerY - shell.Root.ActualHeight / 2.0, 1)
                    };
                }
            }
            catch (ArgumentException) { }
        }

        object[] buttons = explicitButtons ?? [new { index = 0, label = "关闭", automationName = "关闭", enabled = true, kind = "dismiss" }];

        return new
        {
            open = true,
            id,
            kind,
            title = fallbackTitle,
            message,
            visibleTitles = string.IsNullOrEmpty(fallbackTitle) ? Array.Empty<string>() : new[] { fallbackTitle },
            bounds,
            windowCenterOffset,
            stackDepth,
            buttons
        };
    }

}
