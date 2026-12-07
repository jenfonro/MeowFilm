using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

/// <summary>Coordinates settings presentation independently of book navigation and discovery.</summary>
internal sealed class NovelSettingsController(NovelCapability owner)
{
    private bool applyingReaderSettings;

    internal void RefreshReaderSettings()
    {
        if (!owner.IsStopping && !applyingReaderSettings && DesktopVisual.IsVisible(owner.DebugView) &&
            owner.Route == NovelCapability.ReaderRoute && owner.Session is { NeedsReprocessing: true, Loading: false })
            owner.RunUi(ApplyReaderSettingsAsync);
    }

    private async Task ApplyReaderSettingsAsync(CancellationToken token)
    {
        if (applyingReaderSettings) return;
        applyingReaderSettings = true;
        try
        {
            while (DesktopVisual.IsVisible(owner.DebugView) && owner.Route == NovelCapability.ReaderRoute &&
                   owner.Session is { NeedsReprocessing: true, Loading: false })
            {
                token.ThrowIfCancellationRequested();
                await owner.ReprocessCurrentAsync(token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Novel, "reader", "settings.reprocess_error", error: error);
            if (!owner.IsStopping) owner.Notify("小说设置已保存，当前正文暂未生效");
        }
        finally { applyingReaderSettings = false; }
    }

    internal void RefreshRules() => owner.DebugSettings.RefreshRulesIfVisible();
    internal void RefreshSources() => owner.DebugSettings.RefreshSourcesIfVisible();
    internal Task ImportAsync(FrameworkElement element, CancellationToken token) => owner.DebugSettings.ImportFromAsync(element, token);
}
