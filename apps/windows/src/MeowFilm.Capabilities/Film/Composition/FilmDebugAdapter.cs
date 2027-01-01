using MeowFilm.Desktop;
using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal sealed class FilmDebugAdapter(FilmCapability capability) : IDebugModuleAdapter
{
    private static readonly IReadOnlyList<string> FilmTargets =
    [
        "film.home", "film.data", "film.detail", "film.playback", "settings.film"
    ];

    public string DebugModuleId => capability.Id;
    public object? GetDebugAuxiliaryWindowRoot(string window) => window.Trim().ToLowerInvariant() is "film-player" or "pip" or "fullscreen"
        ? capability.DebugView.PlaybackViewControl.DebugPlayerWindowRoot : null;
    public IReadOnlyList<string> SupportedDebugTargets => FilmTargets;

    public string? DescribeCurrentTarget(bool settingsOpen, out string? settingsSection)
    {
        if (settingsOpen)
        {
            settingsSection = capability.DebugSettings.CurrentDebugSection ?? "rules";
            return "settings.film";
        }
        settingsSection = null;
        return capability.DebugRoute switch
        {
            FilmCapability.HomeRoute => "film.home",
            FilmCapability.DataRoute => "film.data",
            FilmCapability.PlaybackRoute => "film.playback",
            _ => "film.home"
        };
    }

    public async Task<bool> TryOpenDebugTargetAsync(string target, JsonElement? parameters, CancellationToken cancellationToken)
    {
        DebugLog.Info(DebugCategories.FilmCatalog, "debug.nav", "open.target", new { target, @params = parameters });
        switch (target)
        {
            case "film.home":
            {
                var wantedSource = DebugParams.GetString(parameters, "sourceId")
                    ?? DebugParams.GetString(parameters, "siteKey")
                    ?? DebugParams.GetString(parameters, "source");
                if (!string.IsNullOrWhiteSpace(wantedSource))
                {
                    await capability.Sources.InitializeAsync(cancellationToken);
                    var matched = capability.Sources.Videos
                        .Where(v => v.Options.Enabled && v.Options.HomeVisible)
                        .FirstOrDefault(v =>
                            string.Equals(v.Key.SiteKey, wantedSource, StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(v.Name, wantedSource, StringComparison.OrdinalIgnoreCase) ||
                            string.Equals($"{v.Key.InstallationId}:{v.Key.SiteKey}", wantedSource, StringComparison.OrdinalIgnoreCase))
                        ?? throw DebugApiException.NotFound($"Film home source not found or not home-visible: '{wantedSource}'.");
                    await capability.Catalog.SelectSourceAsync(matched.Key);
                }
                await capability.NavigateAsync(FilmCapability.HomeRoute, cancellationToken);
                return true;
            }
            case "film.data":
            {
                var category = DebugParams.GetString(parameters, "category");
                FilmDataSection selected = capability.Catalog.ActiveData;
                if (!string.IsNullOrWhiteSpace(category))
                {
                    selected = capability.Catalog.DataSections.FirstOrDefault(s =>
                        string.Equals(s.Key, category, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(s.Title, category, StringComparison.OrdinalIgnoreCase))
                        ?? throw DebugApiException.NotFound($"Film category not found: '{category}'.");
                }
                await SwitchDataAsync(selected, cancellationToken);
                return true;
            }
            case "film.detail":
            case "film.playback":
                if (capability.PlaybackSession.Playback is null)
                    throw DebugApiException.InvalidState("No active film playback session; open a film card first.");
                await capability.NavigateAsync(FilmCapability.PlaybackRoute, cancellationToken);
                return true;
            default:
                return false;
        }
    }

    public Task<bool> TryOpenDebugSettingsSectionAsync(string section, CancellationToken cancellationToken) =>
        capability.DebugSettings.SelectDebugSectionAsync(section);

    public Task<object?> BuildDebugContentAsync(bool settingsOpen, int maxItems, bool includeRaw, CancellationToken cancellationToken)
    {
        if (settingsOpen) return Task.FromResult<object?>(BuildSettingsDebugContent());
        if (capability.IsHome) return Task.FromResult<object?>(BuildHomeDebugContent(maxItems));
        if (capability.IsData) return Task.FromResult<object?>(BuildDataDebugContent(maxItems));
        return Task.FromResult<object?>(BuildPlaybackDebugContent(maxItems));
    }

    public async Task<object?> TryHandleDebugActionAsync(string action, JsonElement? parameters, bool settingsOpen, CancellationToken cancellationToken)
    {
        switch (action)
        {
            case "home.open_source":
            {
                if (!capability.IsHome) throw DebugApiException.InvalidState("home.open_source is only supported on film.home.");
                string? sourceId = DebugParams.GetString(parameters, "sourceId");
                string? siteKey = DebugParams.GetString(parameters, "siteKey");
                string? installationId = DebugParams.GetString(parameters, "installationId");
                string? name = DebugParams.GetString(parameters, "name");
                if (string.IsNullOrWhiteSpace(sourceId) && string.IsNullOrWhiteSpace(siteKey) &&
                    string.IsNullOrWhiteSpace(installationId) && string.IsNullOrWhiteSpace(name))
                    throw DebugApiException.InvalidArgument("home.open_source requires sourceId, siteKey, installationId, or name.");
                var source = capability.Sources.Videos.Where(video => video.Options.Enabled && video.Options.HomeVisible)
                    .FirstOrDefault(video =>
                        (string.IsNullOrWhiteSpace(sourceId) ||
                         string.Equals(video.Key.SiteKey, sourceId, StringComparison.Ordinal) ||
                         string.Equals($"{video.Key.InstallationId}:{video.Key.SiteKey}", sourceId, StringComparison.Ordinal) ||
                         string.Equals($"cat:{video.Key.InstallationId}:{video.Key.SiteKey}", sourceId, StringComparison.Ordinal) ||
                         string.Equals(video.Key.ToString(), sourceId, StringComparison.Ordinal)) &&
                        (string.IsNullOrWhiteSpace(siteKey) || string.Equals(video.Key.SiteKey, siteKey, StringComparison.Ordinal)) &&
                        (string.IsNullOrWhiteSpace(installationId) || string.Equals(video.Key.InstallationId, installationId, StringComparison.Ordinal)) &&
                        (string.IsNullOrWhiteSpace(name) || string.Equals(video.Name, name, StringComparison.Ordinal)))
                    ?? throw DebugApiException.NotFound("Film home source not found or not home-visible.");
                bool launched = false;
                string? error = null;
                Uri? managementUri = null;
                if (source.IsConfigSite)
                {
                    var result = await capability.OpenCatConfigAsync(source.Key.InstallationId);
                    launched = result.Launched; error = result.ErrorMessage; managementUri = result.Uri;
                }
                else await capability.Catalog.SelectSourceAsync(source.Key);
                return new { isConfigSite = source.IsConfigSite,
                    selectedSourceKey = capability.Catalog.SelectedSourceKey is { } selectedKey
                        ? new { installationId = selectedKey.InstallationId, siteKey = selectedKey.SiteKey } : null,
                    launched, installationId = source.Key.InstallationId,
                    managementUrl = managementUri?.AbsoluteUri, error };
            }
            case "refresh":
                if (capability.IsData) { await capability.Catalog.RefreshDataAsync(); return new { refreshed = true, route = capability.DebugRoute }; }
                if (capability.IsHome)
                {
                    foreach (var sec in capability.Catalog.Sections) await capability.Catalog.RefreshSectionAsync(sec);
                    return new { refreshed = true, route = capability.DebugRoute };
                }
                if (capability.IsPlayback && capability.PlaybackSession.Playback is not null) { await capability.PlaybackSession.Playback.Session.CommandAsync("browse.refresh"); return new { refreshed = true, route = capability.DebugRoute }; }
                return new { refreshed = false };

            case "section.item.invoke":
            {
                FilmCardItem card;
                if (capability.IsData)
                {
                    card = ResolveFilmCard(capability.Catalog.ActiveData.Items, parameters);
                }
                else if (capability.IsHome)
                {
                    var sec = ResolveFilmSection(parameters);
                    card = ResolveFilmCard(sec.Items, parameters);
                }
                else
                {
                    throw DebugApiException.InvalidState("section.item.invoke is only supported on film.home or film.data.");
                }
                DebugLog.Info(DebugCategories.FilmCatalog, "debug.action", "section.item.invoke", new { id = card.Id, title = card.Title });
                await capability.OpenPlaybackAsync(card);
                return new { invoked = true, id = card.Id, title = card.Title, route = capability.DebugRoute };
            }

            case "section.page":
            {
                if (!capability.IsHome)
                    throw DebugApiException.InvalidState("section.page is only supported on film.home.");
                var sec = ResolveFilmSection(parameters);
                int direction = DebugParams.GetString(parameters, "direction")?.Trim().ToLowerInvariant() switch
                {
                    "previous" or "prev" or "left" => -1,
                    "next" or "right" or null => 1,
                    _ => throw DebugApiException.InvalidArgument("Invalid shelf page direction.")
                };
                var shelf = capability.DebugView.BrowseViewControl.FindHomeShelf(sec)
                    ?? throw DebugApiException.InvalidState("Film section shelf is not mounted.");
                return await shelf.DebugPageAsync(direction, cancellationToken);
            }

            case "section.more":
            {
                if (!capability.IsHome)
                    throw DebugApiException.InvalidState("section.more is only supported on film.home.");
                var sec = ResolveFilmSection(parameters);
                var dataSec = capability.Catalog.DataSections.FirstOrDefault(d => d.Key == sec.Key) ?? capability.Catalog.DataSections[0];
                await SwitchDataAsync(dataSec, cancellationToken);
                return new { invoked = true, section = sec.Title, route = capability.DebugRoute };
            }

            case "tab.select":
            {
                var group = (DebugParams.GetString(parameters, "group") ?? "category").Trim().ToLowerInvariant();
                if (group == "settings-section" || settingsOpen)
                    return await TryHandleSettingsTabSelectAsync(parameters);
                var target = DebugLookup.ResolveTab(capability.Catalog.DataSections, parameters, "Film category tab",
                    (item, id) => string.Equals(item.Key, id, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Title, id, StringComparison.OrdinalIgnoreCase));
                await SwitchDataAsync(target, cancellationToken);
                return new { group = "category", selected = target.Title };
            }

            case "list.load_more":
                if (capability.IsData) { await capability.Catalog.LoadMoreDataAsync(); return new { loadedMore = true }; }
                return new { loadedMore = false };

            case "source_picker":
                return HandleDebugSourcePickerOpen(parameters);

            case "source_picker.click_row":
            case "source_picker_click_row":
                return await HandleDebugSourcePickerClickRowAsync(parameters, cancellationToken);

            case "source_picker.click_line":
            case "source_picker_click_line":
                return await HandleDebugSourcePickerClickLineAsync(parameters, cancellationToken);

            case "directory.scroll":
            case "scroll_episodes":
                return await HandleDebugDirectoryScrollAsync(parameters, cancellationToken);

            case "directory.select_range":
            case "select_episode_range":
                return HandleDebugSelectEpisodeRange(parameters);

            case "setting.set":
                return await TryHandleSettingSetAsync(parameters, cancellationToken);

            case "setting.action":
                try { return await TryHandleSettingActionAsync(parameters, cancellationToken); }
                catch (FilmSourceException ex) { throw ex.Code switch { "INVALID_ARGUMENT" => DebugApiException.InvalidArgument(ex.Message), "NOT_FOUND" => DebugApiException.NotFound(ex.Message), "STORAGE_CONFLICT" or "DISABLED" or "BUSY" or "NOT_READY" => DebugApiException.InvalidState(ex.Message), _ => ex }; }

            default:
                return null;
        }
    }

    public async Task<byte[]?> CaptureDebugAuxiliaryWindowPngAsync(string window, CancellationToken cancellationToken)
    {
        if (string.Equals(window, "film-player", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(window, "pip", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(window, "fullscreen", StringComparison.OrdinalIgnoreCase))
        {
            return await capability.DebugView.PlaybackViewControl.CapturePlayerWindowPngAsync(cancellationToken);
        }
        return null;
    }

    public Task<object?> TryDebugNovelCommandAsync(string command, JsonElement? parameters, CancellationToken cancellationToken) =>
        Task.FromResult<object?>(null);

    private object BuildHomeDebugContent(int maxItems) => new DebugContent("film.home", "sections",
        Loading: capability.Catalog.ShowHomeLoading,
        Sections: capability.Catalog.Sections.Select((section, index) => (object)Section(index, section.Key, section.Title, "rail", true, section.Items, maxItems)).ToArray(),
        Player: BuildFilmPlayerSnapshot()).WithExtra(new
        {
            selectedSource = capability.Sources.Videos.FirstOrDefault(v => v.Key == capability.Catalog.SelectedSourceKey) is { } sel
                ? new { installationId = sel.Key.InstallationId, siteKey = sel.Key.SiteKey, name = sel.Name }
                : null,
            homeVideos = capability.Sources.Videos.Where(v => v.Options.Enabled && v.Options.HomeVisible).OrderBy(v => v.Order)
                .Select(v => new { installationId = v.Key.InstallationId, siteKey = v.Key.SiteKey, name = v.Name,
                    isConfigSite = v.IsConfigSite, detectionResult = v.Detection?.Result,
                    canConfigure = capability.Sources.Cats.FirstOrDefault(cat => cat.InstallationId == v.Key.InstallationId)?.CanConfigure ?? false,
                    selected = v.Key == capability.Catalog.SelectedSourceKey }).ToArray()
        });

    private object BuildDataDebugContent(int maxItems)
    {
        var catalog = capability.Catalog;
        var section = catalog.ActiveData;
        return new DebugContent("film.data", "sections", Loading: section.State == CatalogSectionState.Loading,
            Error: section.State == CatalogSectionState.Failed ? "LOAD_FAILED" : null,
            Tabs: catalog.DataSections.Select((item, index) => (object)new DebugTab("category", index, item.Key, item.Title, ReferenceEquals(item, section))).ToArray(),
            Sections: [Section(0, section.Key, section.Title, "grid", section.ShowPageAction, section.Items, maxItems)],
            HasMore: section.ShowPageAction, Player: BuildFilmPlayerSnapshot());
    }

    private static DebugSection Section(int index, string id, string title, string layout, bool more,
        IReadOnlyList<ICatalogCardDisplay> cards, int maxItems) => new(index, id, title, "film", layout, more, cards.Count,
            cards.Take(maxItems).Select((card, at) => (object)DesktopDebugCatalog.ProjectCard(at, card.Id, "film", card.Title,
                card.Score, card.Score, card.Poster, ["open", "play"])).ToArray());

    private FilmHomeSection ResolveFilmSection(JsonElement? parameters) => DebugLookup.ResolveSection(capability.Catalog.Sections,
        parameters, "Film section", (section, id) => string.Equals(section.Key, id, StringComparison.OrdinalIgnoreCase) || string.Equals(section.Title, id, StringComparison.OrdinalIgnoreCase));

    private static FilmCardItem ResolveFilmCard(IReadOnlyList<ICatalogCardDisplay> rawItems, JsonElement? parameters) =>
        DesktopDebugCatalog.ResolveCard(rawItems.OfType<FilmCardItem>().ToArray(), parameters, "Film item", card => card.Id, card => card.Title);

    private object BuildPlaybackDebugContent(int maxItems)
    {
        var pb = BuildFilmPlayerSnapshot();
        var playback = capability.PlaybackSession.Playback;
        return new DebugContent("film.playback", "player", Loading: playback?.PlayerBusy ?? false,
            Error: playback is { ExecutionFailed: true } or { ConnectionFailed: true } ? playback.StatusText : null,
            Detail: playback is null ? null : new
            {
                targetId = playback.TargetId,
                title = playback.Title,
                hasLogo = playback.HasLogo,
                seededFromCache = playback.SeededFromCache,
                overviewExpanded = playback.OverviewExpanded,
                episodeFallbackCandidatesCount = playback.EpisodeFallbackCandidatesCount,
                displayBackdrop = playback.DisplayBackdrop,
                canTogglePlayback = playback.CanTogglePlayback,
                shortVideoButton = playback.ShortVideo,
                selectedSeason = playback.Season,
                hasSeasons = playback.HasSeasons,
                hasMultipleSeasons = playback.HasMultipleSeasons,
                hasSingleNonFirstSeason = playback.HasSingleNonFirstSeason,
                singleSeasonLabel = playback.SingleSeasonLabel,
                selectedSourceId = playback.SourceId,
                selectedLineId = playback.LineId,
                selectedEpisodeId = playback.SelectedEpisode?.Identity,
                selectedEpisodeNumber = playback.SelectedEpisode?.Number,
                isListLayout = playback.IsListLayout,
                sourcesPending = playback.SourcesPending,
                noSources = playback.NoSources,
                directoryLoading = playback.ListLoading,
                canLoadMoreEpisodes = playback.CanLoadMoreEpisodes,
                canSearchMore = playback.CanSearchMore,
                sourcePicker = capability.DebugView.PlaybackViewControl.DebugSourcePickerState,
                directoryScroll = playback.DirectoryView?.BuildDebugScrollState(),
                hasEpisodeRanges = playback.HasEpisodeRanges,
                episodeRanges = playback.EpisodeRanges.Select((r, i) => new
                {
                    index = i,
                    start = r.Start,
                    end = r.End,
                    label = r.Label,
                    targetIndex = r.TargetIndex,
                    isSelected = r.IsSelected
                }).ToArray(),
                seasons = playback.Seasons.Select((s, i) => new { index = i, id = s.Id, season = s.Season, label = s.Label, selected = playback.Season == s.Season }).ToArray(),
                sources = playback.Sources.Select((s, i) => new { index = i, id = s.Id, title = s.Label, label = s.Label, selected = ReferenceEquals(s, playback.SelectedSource) }).ToArray(),
                lines = playback.Lines.Select((l, i) => new { index = i, id = l.Id, title = l.Label, label = l.Label, selected = ReferenceEquals(l, playback.SelectedLine) }).ToArray(),
                episodes = playback.Episodes.Take(maxItems).Select((e, i) => new { index = i, id = e.Identity, title = e.Title, number = e.Number, selected = e.IsSelected }).ToArray()
            },
            Player: pb);
    }

    public async Task<object?> GetDebugPlaybackStateAsync(CancellationToken cancellationToken)
    {
        if (capability.PlaybackSession.Playback is { Session.HasOutput: true } page)
        {
            try { await page.Session.ReadDiagnosticsAsync(); }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { }
        }
        return BuildFilmPlayerSnapshot();
    }

    private object BuildFilmPlayerSnapshot()
    {
        var filmPlayback = capability.PlaybackSession;
        var page = capability.PlaybackSession.Playback;
        var videoTracks = page is { Session.HasOutput: true } ? page.Session.VideoTracks : [];
        var audioTracks = page is { Session.HasOutput: true } ? page.Session.AudioTracks : [];
        var subtitleTracks = page is { Session.HasOutput: true } ? page.Session.SubtitleTracks : [];
        var chapters = page?.Session.Chapters ?? [];
        var diag = page is { Session.HasOutput: true } ? page.Session.SnapshotDiagnostics : null;
        var playerView = capability.DebugView.PlaybackViewControl;
        var pacing = filmPlayback.FramePacingStats;
        var uiRates = playerView.DebugReadUiUpdateRates();
        var output = filmPlayback.HasOutput ? filmPlayback.Output : null;

        string? snapshotError = page?.CurrentSnapshotError is { Length: > 0 } snapErr && snapErr != "NO_VIDEO_SOURCES" ? snapErr : null;
        string? lastError = !string.IsNullOrEmpty(filmPlayback.ExecutionError) ? filmPlayback.ExecutionError
            : snapshotError;

        string state;
        if (filmPlayback.HasOutput)
        {
            state = filmPlayback.IsBuffering ? "buffering"
                : filmPlayback.IsPlaying ? "playing" : "paused";
        }
        else if (page?.NoSources == true)
        {
            state = "unavailable";
        }
        else if (page is { ExecutionFailed: true } or { ConnectionFailed: true } ||
                 page?.CurrentStage is "error" or "unavailable")
        {
            state = "error";
        }
        else if (page?.CurrentStage == "ended")
        {
            state = "ended";
        }
        else
        {
            state = "stopped";
        }

        return new
        {
            shortVideo = page?.ShortVideo ?? false,
            shortVideoPager = playerView.DebugShortVideoPagerSnapshot(),
            shortVideoPreload = filmPlayback.GetShortVideoPreloadSnapshot(),
            episodeLabel = page?.PlayerEpisodeLabel ?? "",
            topTitle = page?.PlayerTopTitle ?? "",
            shortVideoTitle = page?.ShortVideoTitle ?? "",
            displayPositionSec = Math.Round(filmPlayback.DisplayPosition, 3),
            displayDurationSec = Math.Round(filmPlayback.DisplayDuration, 3),
            progressLabel = filmPlayback.ProgressLabel,
            progressConfirmed = filmPlayback.ProgressConfirmed,
            infoPanel = playerView.DebugBuildInfoPanelState(),
            defaultRate = filmPlayback.PlayerSettings.DefaultRate, danmaku = filmPlayback.PlayerSettings.Current,
            danmakuCount = filmPlayback.Comments.Length, canLoadMoreEpisodes = page?.CanLoadMoreEpisodes,
            activePanel = playerView.DebugActivePlayerPanel,
            controlsVisible = playerView.DebugControlsVisible,
            activeWindow = (playerView.IsPipActive || playerView.IsFullscreenActive) ? "film-player" : "main",
            panelOptions = new { pan = (page?.PlayerPanOptions ?? []).Select(o => o.Label).ToArray(), quality = (page?.PlayerQualityOptions ?? []).Select(o => o.Label).ToArray(), rate = new[] { "0.75×", "1×", "1.25×", "1.5×", "2×", "2.5×", "3×" } },
            state,
            stage = page?.CurrentStage,
            engine = "libmpv",
            title = page?.Title ?? filmPlayback.MediaTitle,
            source = page?.SelectedSource?.Label,
            episode = page?.SelectedEpisode?.Title,
            line = page?.SelectedLine?.Label,
            positionSec = Math.Round(filmPlayback.Position, 3),
            durationSec = Math.Round(filmPlayback.Duration, 3),
            bufferedSec = Math.Round(filmPlayback.BufferedUntil, 3),
            canSeek = filmPlayback.CanSeek,
            paused = filmPlayback.HasOutput && !filmPlayback.IsPlaying && !filmPlayback.IsBuffering,
            desiredPlaying = filmPlayback.DesiredPlaying,
            buffering = filmPlayback.IsBuffering,
            videoSize = filmPlayback.VideoWidth > 0 && filmPlayback.VideoHeight > 0
                ? new { width = filmPlayback.VideoWidth, height = filmPlayback.VideoHeight } : null,
            rate = filmPlayback.Rate,
            aspect = filmPlayback.Aspect,
            volume = Math.Round(filmPlayback.Volume / 100.0, 4),
            muted = filmPlayback.IsMuted,
            pictureInPicture = playerView.IsPipActive,
            pictureInPictureState = playerView.IsPipActive ? "active" : (filmPlayback.HasOutput ? "possible" : "unavailable"),
            fullscreen = playerView.IsFullscreenActive,
            nativeHdr = output?.NativeHdr ?? false,
            toneMapped = output?.ToneMapped ?? false,
            dolbyVision = output?.DolbyVision ?? false,
            hardwareDecoding = output?.HardwareDecoding ?? false,
            audioDegraded = output?.AudioDegraded ?? false,
            submittedPictures = output?.SubmittedPictures ?? 0UL,
            statusText = page?.PlayerStatusText,
            videoTracks = videoTracks.Select(t => new { id = t.TrackIndex, index = t.TrackIndex, name = t.Label, title = t.Label, selected = t.IsSelected }).ToArray(),
            audioTracks = audioTracks.Select(t => new { id = t.TrackIndex, index = t.TrackIndex, name = t.Label, title = t.Label, selected = t.IsSelected }).ToArray(),
            subtitleTracks = subtitleTracks.Select(t => new { id = t.TrackIndex, index = t.TrackIndex, name = t.Label, title = t.Label, selected = t.IsSelected }).ToArray(),
            selectedVideoTrack = page?.Session.SelectedVideoTrackIndex,
            selectedAudioTrack = page?.Session.SelectedAudioTrackIndex,
            selectedSubtitleTrack = page?.Session.SelectedSubtitleTrackIndex,
            chapters = chapters.Select((c, idx) => new
            {
                index = idx,
                id = c.Index,
                title = c.Title,
                startSec = Math.Round(c.StartSeconds, 3),
                endSec = Math.Round(c.EndSeconds, 3),
                current = page is not null && page.Session.ActiveChapterIndex == idx
            }).ToArray(),
            activeChapterIndex = page is { Session.ActiveChapterIndex: >= 0 } activePage ? activePage.Session.ActiveChapterIndex : (int?)null,
            activeChapterTitle = page?.Session.ActiveChapterTitle is { Length: > 0 } chapterTitle ? chapterTitle : null,
            diagnostics = diag is null ? null : new
            {
                submittedPictures = diag.SubmittedFrames,
                droppedFrames = diag.DroppedFrames,
                renderFps = diag.RenderFps is double renderFps ? Math.Round(renderFps, 2) : (double?)null,
                decoderFrameDropCount = diag.DecoderFrameDropCount,
                cacheTimeSec = diag.CacheTimeSeconds is double cacheTime ? Math.Round(cacheTime, 3) : (double?)null,
                demuxerCacheSec = diag.DemuxerCacheDurationSeconds is double demuxerCache ? Math.Round(demuxerCache, 3) : (double?)null,
                hardwareDecoding = diag.HardwareDecoding,
                avSyncSec = diag.AvSyncSeconds,
                hwdecCurrent = diag.HwdecCurrent,
                videoPixelFormat = diag.VideoPixelFormat,
                videoHwPixelFormat = diag.VideoHwPixelFormat,
                displayHdrEnabled = diag.DisplayHdrEnabled,
                toneMapped = diag.ToneMapped,
                nativeHdr = output?.NativeHdr ?? false,
                dolbyVision = output?.DolbyVision ?? false,
                audioDegraded = output?.AudioDegraded ?? false,
                avgFrameIntervalMs = pacing.AvgFrameIntervalMs is double avgMs ? Math.Round(avgMs, 2) : (double?)null,
                maxFrameIntervalMs = pacing.MaxFrameIntervalMs is double maxMs ? Math.Round(maxMs, 2) : (double?)null,
                stutterFrameCount = pacing.StutterFrameCount,
                uiProgressUpdatesPerSec = uiRates.UiProgressUpdatesPerSec,
                uiFullMediaUpdatesPerSec = uiRates.UiFullMediaUpdatesPerSec,
                lastError = diag.LastError
            },
            lastError
        };
    }

    public async Task<object?> TryDebugPlaybackCommandAsync(string command, JsonElement? parameters, CancellationToken cancellationToken)
    {
        DebugLog.Info(DebugCategories.FilmPlayback, "debug.command", "playback." + command, new { @params = parameters });
        var session = capability.PlaybackSession;
        var view = capability.DebugView.PlaybackViewControl;
        if (command is "read_tracks" or "select_subtitle_track" or "select_chapter") _ = RequirePage();
        if ((command is "volume" or "read_tracks" or "select_video_track" or "select_audio_track" or "select_subtitle_track" or "select_chapter")
            && !session.HasOutput) throw DebugApiException.InvalidState("No active native film output.");
        string Text(string name, string? alternate = null) => DebugParams.GetString(parameters, name)
            ?? (alternate is null ? null : DebugParams.GetString(parameters, alternate))
            ?? throw DebugApiException.InvalidArgument($"{command} requires '{name}'.");
        double Number(string name, string? alternate = null) => DebugParams.GetDouble(parameters, name)
            ?? (alternate is null ? null : DebugParams.GetDouble(parameters, alternate))
            ?? throw DebugApiException.InvalidArgument($"{command} requires numeric '{name}'.");
        FilmSelection Selection(IReadOnlyList<FilmSelection> options, string label) => DebugLookup.ResolveItem(options,
            parameters, label, (item, id) => string.Equals(item.Id, id, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(item.Label, id, StringComparison.OrdinalIgnoreCase), idKeys: ["id"], defaultIndex: null);
        switch (command)
        {
            case "shortvideo":
            {
                var shortPage = RequirePage();
                bool enabled = DebugParams.GetBool(parameters, "enabled") ?? !shortPage.ShortVideo;
                await session.CommandAsync("shortvideo", new { enabled });
                break;
            }
            case "shortvideo_swipe":
            {
                var shortPage = RequirePage();
                if (!shortPage.ShortVideo)
                    throw DebugApiException.InvalidState("Short-video mode is not enabled.");
                string phase = DebugParams.GetString(parameters, "phase") ?? "full";
                string input = DebugParams.GetString(parameters, "input") ?? "drag";
                int? direction = DebugParams.GetInt(parameters, "direction");
                if (direction is null && DebugParams.GetString(parameters, "direction") is { Length: > 0 } dirText)
                {
                    direction = dirText.Trim().ToLowerInvariant() switch
                    {
                        "next" or "down" or "1" or "+1" => 1,
                        "previous" or "prev" or "up" or "-1" => -1,
                        _ => throw DebugApiException.InvalidArgument($"Unsupported short-video swipe direction '{dirText}'.")
                    };
                }
                double deltaRatio = DebugParams.GetDouble(parameters, "deltaRatio")
                    ?? DebugParams.GetDouble(parameters, "ratio")
                    ?? (direction is { } explicitDir ? -0.35 * explicitDir : -0.35);
                object swipe;
                try { swipe = await view.DebugShortVideoSwipeAsync(deltaRatio, phase, input, direction, cancellationToken); }
                catch (ArgumentException error) { throw DebugApiException.InvalidArgument(error.Message); }
                catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
                return new { swipe, player = BuildFilmPlayerSnapshot() };
            }
            case "info_url_toggle":
                try { view.DebugToggleMediaInfoUrl(DebugParams.GetBool(parameters, "expanded")); }
                catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
                break;
            case "panel":
                string panel = Text("panel");
                if (panel is not ("settings" or "danmaku" or "info" or "pan" or "quality" or "rate" or "none")) throw DebugApiException.InvalidArgument($"Unknown player panel '{panel}'.");
                try { view.DebugSetPlayerPanel(panel, DebugParams.GetBool(parameters, "open")); }
                catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
                break;
            case "source_picker":
                return HandleDebugSourcePickerOpen(parameters);
            case "source_picker.click_row":
            case "source_picker_click_row":
                return await HandleDebugSourcePickerClickRowAsync(parameters, cancellationToken);
            case "source_picker.click_line":
            case "source_picker_click_line":
                return await HandleDebugSourcePickerClickLineAsync(parameters, cancellationToken);
            case "directory.scroll":
            case "scroll_episodes":
                return await HandleDebugDirectoryScrollAsync(parameters, cancellationToken);
            case "directory.select_range":
            case "select_episode_range":
                return HandleDebugSelectEpisodeRange(parameters);
            case "play":
                if (!session.HasOutput && session.Playback is not { CanPlay: true })
                    throw DebugApiException.InvalidState("No active film output or playable film page.");
                await session.SetDesiredPlayingAsync(true);
                break;
            case "toggle":
                await session.TogglePlaybackAsync();
                break;
            case "pause":
                await session.SetDesiredPlayingAsync(false);
                break;
            case "stop":
                if (session.HasSession || session.HasOutput) await session.StopPlaybackAsync();
                break;
            case "next": await session.StepAsync(true); break;
            case "previous":
            case "prev": await session.StepAsync(false); break;
            case "seek": await session.SeekPlaybackAsync(Number("seconds", "position")); break;
            case "rate": await session.RateAsync(Number("rate", "value")); break;
            case "aspect":
                string? aspect = DebugParams.GetString(parameters, "aspect") ?? DebugParams.GetString(parameters, "value");
                await session.AspectAsync(string.IsNullOrWhiteSpace(aspect) || string.Equals(aspect, "default", StringComparison.OrdinalIgnoreCase) ? null : aspect.Trim());
                break;
            case "volume":
                double volume = Number("volume", "value");
                if (!double.IsFinite(volume) || volume < 0 || volume > 1) throw DebugApiException.InvalidArgument($"volume {volume} out of range (0..1).");
                session.Volume = (int)Math.Round(volume * 100);
                break;
            case "mute": await session.SetMutedAsync(DebugParams.GetBool(parameters, "muted") ?? DebugParams.GetBool(parameters, "value") ?? !session.IsMuted); break;
            case "pip_start":
                if (!view.TrySetPip(true)) throw DebugApiException.InvalidState("Unable to start film PiP window (no active output).");
                break;
            case "pip_stop": view.TrySetPip(false); break;
            case "fullscreen":
                if (!view.TrySetFullscreen(DebugParams.GetBool(parameters, "enabled") ?? DebugParams.GetBool(parameters, "value") ?? !view.IsFullscreenActive))
                    throw DebugApiException.InvalidState("Unable to change film fullscreen state.");
                break;
            case "read_tracks":
                await session.ReadTracksAsync(); await session.ReadChaptersAsync(); await session.ReadDiagnosticsAsync();
                break;
            case "select_video_track":
            case "select_audio_track":
                int track = DebugParams.ParseTrackIndex(parameters) ?? throw DebugApiException.InvalidArgument($"{command} requires integer 'id' or 'index'.");
                if (command == "select_video_track") await session.SelectVideoTrackAsync(track);
                else await session.SelectAudioTrackAsync(track);
                break;
            case "select_subtitle_track":
                int? subtitle = DebugParams.ParseTrackIndex(parameters);
                bool disable = DebugParams.GetBool(parameters, "disable") == true || HasExplicitNullTrackParam(parameters) || subtitle is < 0;
                if (!disable && subtitle is null) throw DebugApiException.InvalidArgument("select_subtitle_track requires 'id', 'index', or 'disable': true.");
                await session.SelectSubtitleTrackAsync(disable ? null : subtitle);
                break;
            case "select_chapter":
                if (session.Chapters.Count == 0) throw DebugApiException.InvalidState("Current film media has no chapters.");
                await session.SelectChapterAsync(DebugLookup.ResolveItem(session.Chapters, parameters, "Chapter",
                    (item, title) => string.Equals(item.Title, title, StringComparison.OrdinalIgnoreCase), idKeys: ["title"], defaultIndex: null));
                break;
            case "switch": case "pan": case "quality": case "block": case "retry":
            case "select_candidate": case "select_episode": case "select_source": case "select_line":
            case "toggle_favorite": case "select_season": case "episodes_more": case "search_more":
                var page = RequirePage();
                switch (command)
                {
                    case "switch": await session.SwitchSourceAsync(page); break;
                    case "pan": await session.ChangePanAsync(page, Text("provider", "value")); break;
                    case "quality": await session.ChangeQualityAsync(page, Text("quality", "value")); break;
                    case "block":
                        string occurrence = session.CurrentOccurrenceId is { Length: > 0 } current ? current : throw DebugApiException.InvalidState("No active playback occurrence to block.");
                        await session.BlockSourceAsync(page, occurrence, false);
                        break;
                    case "retry":
                        if (!page.CanRetryMedia) throw DebugApiException.InvalidState("No retryable film media.");
                        await session.RetryAsync(page);
                        break;
                    case "select_candidate":
                        string candidate = DebugParams.GetInt(parameters, "index") is not null
                            ? DebugLookup.ResolveItem(page.Candidates, parameters, "Candidate").Id : Text("id");
                        await page.SelectCandidateAsync(candidate);
                        break;
                    case "select_episode":
                        await page.SelectEpisodeAsync(DebugLookup.ResolveItem(page.Episodes, parameters, "Episode", (item, id) =>
                            string.Equals(item.Identity, id, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Title, id, StringComparison.OrdinalIgnoreCase), idKeys: ["id"], defaultIndex: null));
                        break;
                    case "select_source": await page.BrowseSourceAsync(Selection(page.Sources, "Source")); break;
                    case "select_line": await page.BrowseLineAsync(Selection(page.Lines, "Line")); break;
                    case "toggle_favorite":
                        await page.ToggleFavoriteAsync();
                        return new { favorite = page.IsFavorite, title = page.Title };
                    case "select_season":
                        var season = DebugParams.GetInt(parameters, "season") is { } number
                            ? page.Seasons.FirstOrDefault(item => item.Season == number) ?? throw DebugApiException.NotFound($"Season {number} not found.")
                            : DebugLookup.ResolveItem(page.Seasons, parameters, "Season", idKeys: [], defaultIndex: null);
                        await page.BrowseSeasonAsync(season);
                        break;
                    case "episodes_more": await page.LoadMoreEpisodesAsync(); break;
                    case "search_more": await page.SearchMoreSourcesAsync(DebugParams.GetBool(parameters, "manual") ?? true); break;
                }
                break;
            default: return null;
        }
        return BuildFilmPlayerSnapshot();
    }

    private static bool HasExplicitNullTrackParam(JsonElement? parameters)
    {
        if (parameters is not { ValueKind: JsonValueKind.Object } obj) return false;
        return (obj.TryGetProperty("id", out var idProp) && idProp.ValueKind == JsonValueKind.Null) ||
               (obj.TryGetProperty("index", out var idxProp) && idxProp.ValueKind == JsonValueKind.Null);
    }

    private object BuildSettingsDebugContent() => new DebugContent("settings.film", "settings",
        Tabs: capability.DebugSettings.DescribeDebugTabs(), Settings: capability.DebugSettings.BuildDebugSnapshot());

    private async Task<object> TryHandleSettingsTabSelectAsync(JsonElement? parameters)
    {
        var fsv = capability.DebugSettings;
        string key = DebugParams.GetString(parameters, "id") ?? DesktopDebugTabs.ResolveKey(
            fsv.GetDebugTabIds().Select(id => (id, id)).ToArray(), parameters, "Film settings tab");
        if (!await fsv.SelectDebugSectionAsync(key))
            throw DebugApiException.NotFound($"Film settings section not found: '{key}'.");
        return new { group = "settings-section", selected = key };
    }

    private async Task<object> TryHandleSettingSetAsync(JsonElement? parameters, CancellationToken cancellationToken)
    {
        var fsv = capability.DebugSettings;
        var key = (DebugParams.GetString(parameters, "key") ?? "").Trim().ToLowerInvariant();
        if (parameters is not { ValueKind: JsonValueKind.Object } obj || !obj.TryGetProperty("value", out var val))
            throw DebugApiException.InvalidArgument("Missing 'value'.");
        var store = capability.PlaybackSession.PlayerSettings;
        if (key == "defaultrate" && val.ValueKind == JsonValueKind.Number && FilmDanmakuSettingsStore.Rates.Contains(val.GetDouble()))
        {
            await store.SaveDefaultAsync(val.GetDouble());
            return new { saved = true, domain = "film", key, value = store.DefaultRate };
        }
        if (key == "historyfaststart")
        {
            if (val.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
                throw DebugApiException.InvalidArgument("Boolean 'value' is required for historyFastStart.");
            var preferences = await capability.PlaybackSettings.ReadPreferencesAsync(cancellationToken);
            var saved = await capability.PlaybackSettings.SavePreferencesAsync(preferences with { HistoryFastStart = val.GetBoolean() }, "historyFastStart");
            capability.DebugSettings.DebugPlaybackSettings?.RefreshPreferences(saved);
            return new { saved = true, domain = "film", key = "historyFastStart", value = saved.HistoryFastStart };
        }
        if (key.StartsWith("danmaku.", StringComparison.Ordinal))
        {
            var field = new[] { "enabled", "displayArea", "opacity", "fontScale", "blockFixed", "blockScroll", "blockColor", "blockAdvanced", "blockRepeatCount" }
                .SingleOrDefault(name => key.Equals("danmaku." + name, StringComparison.OrdinalIgnoreCase));
            if (field is null) throw DebugApiException.InvalidArgument("Unknown danmaku setting.");
            var result = await store.ImportAsync(JsonSerializer.SerializeToElement(new Dictionary<string, JsonElement> { [field] = val }));
            if (result.Unadopted > 0) throw DebugApiException.InvalidArgument("Invalid danmaku setting.");
            return new { saved = true, domain = "film", key, value = store.Current };
        }
        if (key.StartsWith("paninterception.", StringComparison.Ordinal) || key.StartsWith("pan.", StringComparison.Ordinal))
        {
            var provider = key[(key.IndexOf('.') + 1)..];
            if (val.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
                throw DebugApiException.InvalidArgument("Boolean 'value' is required for pan interception setting.");
            bool ok = await fsv.TryDebugSetPanInterceptionAsync(provider, val.GetBoolean(), cancellationToken);
            if (!ok) throw DebugApiException.InvalidArgument($"Unsupported pan provider '{provider}'.");
            return new { saved = true, domain = "film", key, value = val.GetBoolean() };
        }
        throw DebugApiException.InvalidArgument($"Unsupported film setting key '{key}'.");
    }

    private async Task<object?> TryHandleSettingActionAsync(JsonElement? parameters, CancellationToken cancellationToken)
    {
        var fsv = capability.DebugSettings;
        var sources = capability.Sources;
        var metadata = capability.Metadata;
        var cmd = (DebugParams.GetString(parameters, "command") ?? "").Trim().ToLowerInvariant();
        if (cmd == "historyfaststartinfo" || cmd.StartsWith("manual.", StringComparison.Ordinal) || cmd.StartsWith("block.", StringComparison.Ordinal))
        {
            var playbackResult = await fsv.TryDebugPlaybackSettingsActionAsync(cmd, parameters, cancellationToken);
            if (playbackResult is not null) return new { executed = true, domain = "film", command = cmd, result = playbackResult };
        }
        if (cmd == "video.detect")
        {
            var installationId = DebugParams.GetString(parameters, "installationId")
                ?? throw DebugApiException.InvalidArgument("video.detect requires 'installationId'.");
            var siteKey = DebugParams.GetString(parameters, "siteKey")
                ?? throw DebugApiException.InvalidArgument("video.detect requires 'siteKey'.");
            var key = new FilmSourceKey(installationId, siteKey);
            await sources.DetectAsync(key);
            fsv.SyncDebugSources();
            var video = sources.Videos.FirstOrDefault(item => item.Key == key)
                ?? throw DebugApiException.NotFound("Film video source not found.");
            return new { executed = true, domain = "film", command = cmd, installationId, siteKey,
                enabled = video.Options.Enabled, homeVisible = video.Options.HomeVisible,
                searchEnabled = video.Options.SearchEnabled, aggregateImages = video.Options.AggregateImages,
                detectionResult = video.Detection?.Result, steps = video.Detection?.Steps.Count ?? 0 };
        }
        if (cmd == "video.list") {
            var installationId = DebugParams.GetString(parameters, "installationId");
            await sources.InitializeAsync(cancellationToken);
            var videos = sources.Videos.Where(v => installationId is null || v.Key.InstallationId == installationId).Select(v => new { installationId = v.Key.InstallationId, siteKey = v.Key.SiteKey, name = v.Name, enabled = v.Options.Enabled, searchEnabled = v.Options.SearchEnabled, homeVisible = v.Options.HomeVisible, aggregateImages = v.Options.AggregateImages, isConfigSite = v.IsConfigSite, detectionResult = v.Detection?.Result }).ToArray();
            return new { videosCount = videos.Length, videos };
        }
        if (cmd == "cat.list")
        {
            await sources.InitializeAsync(cancellationToken);
            var cats = sources.Cats.Select(cat => new { installationId = cat.InstallationId, name = cat.Name,
                sourceType = cat.SourceType, enabled = cat.Enabled, state = cat.State, generation = cat.Generation,
                managementUrl = cat.ManagementUrl, canConfigure = cat.CanConfigure, sitesCount = cat.Sites.Count }).ToArray();
            return new { catsCount = cats.Length, cats };
        }
        if (cmd == "cat.configure")
        {
            string? installationId = DebugParams.GetString(parameters, "installationId") ?? DebugParams.GetString(parameters, "id");
            string? name = DebugParams.GetString(parameters, "name");
            int? index = DebugParams.GetInt(parameters, "index");
            await sources.InitializeAsync(cancellationToken);
            var cat = installationId is not null ? sources.Cats.FirstOrDefault(item => item.InstallationId == installationId)
                : name is not null ? sources.Cats.FirstOrDefault(item => string.Equals(item.Name, name, StringComparison.OrdinalIgnoreCase))
                : index is { } at && at >= 0 && at < sources.Cats.Count ? sources.Cats[at] : null;
            if (cat is null) throw DebugApiException.NotFound("Film cat source not found.");
            var result = await capability.OpenCatConfigAsync(cat.InstallationId);
            return new { executed = true, domain = "film", command = cmd, installationId = cat.InstallationId,
                name = cat.Name, launched = result.Launched, managementUrl = result.Uri?.AbsoluteUri, error = result.ErrorMessage };
        }
        if (cmd == "video.set_enabled") {
            var installationId = DebugParams.GetString(parameters, "installationId");
            static IReadOnlySet<string>? Keys(JsonElement? e, string name) { if (e is not { ValueKind: JsonValueKind.Object } o || !o.TryGetProperty(name, out var v)) return null; if (v.ValueKind != JsonValueKind.Array) throw DebugApiException.InvalidArgument($"{name} must be an array."); return v.EnumerateArray().Select(x => x.GetString() ?? throw DebugApiException.InvalidArgument($"{name} values must be strings.")).ToHashSet(StringComparer.Ordinal); }
            var videos = await sources.SetVideosEnabledAsync(installationId, Keys(parameters,"onlySiteKeys"), Keys(parameters,"enableSiteKeys"), Keys(parameters,"disableSiteKeys"), cancellationToken);
            fsv.SyncDebugSources();
            var result = videos.Select(v => new { installationId = v.Key.InstallationId, siteKey = v.Key.SiteKey, name = v.Name, enabled = v.Options.Enabled, searchEnabled = v.Options.SearchEnabled, homeVisible = v.Options.HomeVisible, aggregateImages = v.Options.AggregateImages }).ToArray();
            return new { videosCount = videos.Count, videos = result };
        }
        if (cmd == "video.delete")
        {
            var installationId = DebugParams.GetString(parameters, "installationId")
                ?? throw DebugApiException.InvalidArgument("video.delete requires 'installationId'.");
            var siteKey = DebugParams.GetString(parameters, "siteKey")
                ?? throw DebugApiException.InvalidArgument("video.delete requires 'siteKey'.");
            await sources.InitializeAsync(cancellationToken);
            await sources.DeleteVideoAsync(new FilmSourceKey(installationId, siteKey), cancellationToken);
            fsv.SyncDebugSources();
            return new { executed = true, domain = "film", command = cmd, installationId, siteKey,
                deleted = true, videosCount = sources.Videos.Count };
        }
        if (cmd == "rules.focus_group")
        {
            var group = DebugParams.GetString(parameters, "group") ?? "Episode";
            fsv.DebugFocusRuleGroup(group);
            return new { executed = true, domain = "film", command = cmd, group };
        }
        if (cmd == "rules.add")
        {
            var group = DebugParams.GetString(parameters, "group")
                ?? throw DebugApiException.InvalidArgument("rules.add requires 'group'.");
            var pattern = DebugParams.GetString(parameters, "pattern")
                ?? throw DebugApiException.InvalidArgument("rules.add requires 'pattern'.");
            var replace = DebugParams.GetString(parameters, "replace") ?? "";
            var flags = DebugParams.GetString(parameters, "flags") ?? "";
            var saved = await fsv.DebugAddRuleAsync(group, pattern, replace, flags, cancellationToken);
            return new { executed = true, domain = "film", command = cmd, group,
                episodeCount = saved.EpisodeRules.Count, episodeCleanCount = saved.EpisodeCleanRegexRules.Count,
                movieCount = saved.MovieRules.Count, searchCount = saved.AggregateRegexRules.Count,
                seasonCount = saved.SeasonRules.Count };
        }
        if (cmd == "rules.restore_defaults")
        {
            var section = DebugParams.GetString(parameters, "section") ?? "Episode";
            if (!Enum.TryParse<MeowFilm.Capabilities.Film.Rules.FilmRuleSection>(section, ignoreCase: true, out var target))
                throw DebugApiException.InvalidArgument($"Unknown rule section '{section}'.");
            var saved = await fsv.DebugRestoreRulesAsync(target, cancellationToken);
            return new { executed = true, domain = "film", command = cmd, section = target.ToString(),
                episodeCount = saved.EpisodeRules.Count, episodeCleanCount = saved.EpisodeCleanRegexRules.Count,
                movieCount = saved.MovieRules.Count, searchCount = saved.AggregateRegexRules.Count,
                seasonCount = saved.SeasonRules.Count };
        }
        if (cmd == "video.aggregate_images")
        {
            var installationId = DebugParams.GetString(parameters, "installationId")
                ?? throw DebugApiException.InvalidArgument("video.aggregate_images requires 'installationId'.");
            var siteKey = DebugParams.GetString(parameters, "siteKey")
                ?? throw DebugApiException.InvalidArgument("video.aggregate_images requires 'siteKey'.");
            await sources.InitializeAsync(cancellationToken);
            var video = sources.Videos.FirstOrDefault(item => item.Key.InstallationId == installationId &&
                item.Key.SiteKey == siteKey) ?? throw DebugApiException.NotFound("Film video source not found.");
            bool enabled = DebugParams.GetBool(parameters, "enabled") ?? true;
            if (enabled && !video.AllowsAggregateImages)
                throw DebugApiException.InvalidArgument("Aggregate images requires an enabled searchable video source.");
            await sources.SaveVideoOptionsAsync(video.Key,
                video.Options with { AggregateImages = enabled }, cancellationToken: cancellationToken);
            fsv.SyncDebugSources();
            return new { executed = true, domain = "film", command = cmd, installationId, siteKey,
                aggregateImages = sources.Videos.Single(item => item.Key == video.Key).Options.AggregateImages };
        }
        if (cmd == "refresh_sources")
        {
            await sources.RefreshAsync(cancellationToken);
            fsv.SyncDebugSources();
            return new
            {
                executed = true,
                domain = "film",
                command = cmd,
                catsCount = sources.Cats.Count,
                videosCount = sources.Videos.Count
            };
        }
        if (cmd == "cat.import")
        {
            var filePath = DebugParams.GetString(parameters, "filePath");
            var sourceType = (DebugParams.GetString(parameters, "sourceType") ??
                (filePath is not null ? "local" : "network")).Trim().ToLowerInvariant();
            var sourceUrl = DebugParams.GetString(parameters, "sourceUrl");
            var name = DebugParams.GetString(parameters, "name") ?? "猫源";
            await sources.InitializeAsync(cancellationToken);
            var cat = sourceType == "local"
                ? await sources.ImportLocalAsync(name, filePath ?? "", cancellationToken)
                : await sources.ImportNetworkAsync(name, sourceUrl ?? "", cancellationToken);
            fsv.SyncDebugSources();
            return new
            {
                executed = true,
                domain = "film",
                command = cmd,
                installationId = cat.InstallationId,
                name = cat.Name,
                sourceType = cat.SourceType,
                state = cat.State,
                generation = cat.Generation,
                error = cat.Error,
                videoCount = sources.Videos.Count(v => v.Key.InstallationId == cat.InstallationId)
            };
        }
        if (cmd is "cat.delete" or "cat.restart" or "cat.update" or "cat.enable")
        {
            var installationId = DebugParams.GetString(parameters, "installationId")
                ?? throw DebugApiException.InvalidArgument($"'{cmd}' requires 'installationId'.");
            var enabled = DebugParams.GetBool(parameters, "enabled");
            var filePath = DebugParams.GetString(parameters, "filePath");
            await sources.InitializeAsync(cancellationToken);
            if (cmd == "cat.delete")
            {
                await sources.DeleteCatAsync(installationId, cancellationToken);
                fsv.SyncDebugSources();
                return new { executed = true, domain = "film", command = cmd, installationId, deleted = true };
            }
            var cat = cmd switch
            {
                "cat.restart" => await sources.RestartCatAsync(installationId, cancellationToken),
                "cat.update" => await sources.UpdateCatAsync(installationId, filePath, cancellationToken),
                "cat.enable" => await sources.EnableCatAsync(installationId, enabled ?? true, cancellationToken),
                _ => throw DebugApiException.InvalidArgument($"Unsupported cat command '{cmd}'.")
            };
            fsv.SyncDebugSources();
            return new
            {
                executed = true,
                domain = "film",
                command = cmd,
                installationId = cat.InstallationId,
                state = cat.State,
                generation = cat.Generation,
                enabled = cat.Enabled,
                error = cat.Error
            };
        }
        if (cmd == "account.save")
        {
            var platform = (DebugParams.GetString(parameters, "platform") ?? "").Trim().ToLowerInvariant();
            var descriptor = PanSettingsStore.FindProvider(platform)
                ?? throw DebugApiException.InvalidArgument($"Unsupported pan platform '{platform}'.");
            var credentials = new Dictionary<string, object>(StringComparer.Ordinal);
            if (parameters is { ValueKind: JsonValueKind.Object } obj &&
                obj.TryGetProperty("credentials", out var creds) && creds.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in creds.EnumerateObject())
                {
                    if (prop.Value.ValueKind == JsonValueKind.String && prop.Value.GetString() is { } s && s.Length > 0)
                        credentials[prop.Name] = s;
                    else if (prop.Value.ValueKind == JsonValueKind.Number && prop.Value.TryGetInt64(out long n))
                        credentials[prop.Name] = n;
                }
            }
            foreach (var field in descriptor.CredentialFields)
            {
                if (credentials.ContainsKey(field)) continue;
                if (field == "refreshedAt")
                {
                    if (parameters is { ValueKind: JsonValueKind.Object } pObj &&
                        pObj.TryGetProperty(field, out var rProp) &&
                        rProp.ValueKind == JsonValueKind.Number && rProp.TryGetInt64(out long ts))
                    {
                        credentials[field] = ts;
                    }
                }
                else if (DebugParams.GetString(parameters, field) is { Length: > 0 } val)
                {
                    credentials[field] = val;
                }
            }
            var panStore = new PanSettingsStore(sources.Runtime, capability.DebugStorage);
            var saved = await panStore.SaveAsync(descriptor.Provider, credentials, cancellationToken);
            var account = saved.Account;
            await fsv.DebugPanAccounts.ReloadAsync();
            return new
            {
                executed = true,
                domain = "film",
                command = cmd,
                platform = account.Provider,
                name = descriptor.Name,
                status = account.Status,
                configured = account.Configured,
                revision = account.Revision,
                runtimeSynced = saved.Delivery is RuntimeSettingsDelivery.Delivered or RuntimeSettingsDelivery.RuntimeNotStarted,
                runtimeDelivery = saved.Delivery switch
                {
                    RuntimeSettingsDelivery.Delivered => "delivered",
                    RuntimeSettingsDelivery.RuntimeNotStarted => "runtimeNotStarted",
                    RuntimeSettingsDelivery.Failed failed => failed.ErrorCode ?? "failed",
                    _ => "failed"
                }
            };
        }
        if (cmd == "metadata.save")
        {
            var provider = (DebugParams.GetString(parameters, "provider") ?? "").Trim().ToLowerInvariant();
            if (provider == "tmdb")
            {
                var current = await metadata.GetSettingsAsync(cancellationToken);
                var patch = FilmSettingsLogic.BuildTmdbPatch(
                    DebugParams.GetString(parameters, "apiBase") ?? (current.ApiBase == FilmMetadataSettingsStore.TmdbDefaults.ApiBase ? "" : current.ApiBase),
                    DebugParams.GetString(parameters, "imageBase") ?? (current.ImageBase == FilmMetadataSettingsStore.TmdbDefaults.ImageBase ? "" : current.ImageBase),
                    DebugParams.GetString(parameters, "apiToken") ?? current.ApiToken,
                    DebugParams.GetString(parameters, "language") ?? current.Language,
                    DebugParams.GetString(parameters, "region") ?? current.Region,
                    DebugParams.GetBool(parameters, "includeAdult") ?? current.IncludeAdult);
                var saved = await metadata.SaveSettingsAsync(patch, cancellationToken);
                fsv.SyncDebugMetadata(saved);
                return new
                {
                    executed = true,
                    domain = "film",
                    command = cmd,
                    provider = "tmdb",
                    apiBase = saved.ApiBase,
                    imageBase = saved.ImageBase,
                    configured = saved.ApiToken.Length > 0
                };
            }
            if (provider == "douban")
            {
                var current = await metadata.GetDoubanSettingsAsync(cancellationToken);
                var dataRouteId = DebugParams.GetString(parameters, "dataRoute") ?? FilmSettingsLogic.ResolveDoubanDataRouteId(current);
                var imageRouteId = DebugParams.GetString(parameters, "imageRoute") ?? FilmSettingsLogic.ResolveDoubanImageRouteId(current);
                var dataRoute = FilmSettingsLogic.DoubanDataRoutes.FirstOrDefault(r => r.Id == dataRouteId) ?? FilmSettingsLogic.DoubanDataRoutes[0];
                var imageRoute = FilmSettingsLogic.DoubanImageRoutes.FirstOrDefault(r => r.Id == imageRouteId) ?? FilmSettingsLogic.DoubanImageRoutes[0];
                var patch = FilmSettingsLogic.BuildDoubanPatch(
                    current,
                    dataRoute,
                    DebugParams.GetString(parameters, "apiProxy") ?? current.ApiProxy,
                    imageRoute,
                    DebugParams.GetString(parameters, "imageProxy") ?? current.ImageProxy,
                    DebugParams.GetString(parameters, "cookie") ?? current.Cookie);
                var saved = await metadata.SaveDoubanSettingsAsync(patch, cancellationToken);
                fsv.SyncDebugDouban(saved);
                return new
                {
                    executed = true,
                    domain = "film",
                    command = cmd,
                    provider = "douban",
                    apiBase = saved.ApiBase,
                    imageBase = saved.ImageBase,
                    hasCookie = saved.Cookie.Length > 0
                };
            }
            throw DebugApiException.InvalidArgument($"Unsupported metadata provider '{provider}'.");
        }
        if (cmd is "account.login" or "account.login.close")
        {
            var platform = DebugParams.GetString(parameters, "platform");
            var close = cmd.EndsWith(".close", StringComparison.Ordinal) || DebugParams.GetBool(parameters, "close") == true;
            var mode = DebugParams.GetString(parameters, "mode");
            return await fsv.DebugPanAccountLoginAsync(platform, close, mode, cancellationToken);
        }
        if (cmd is "account.logout" or "account.logout.close")
        {
            var platform = DebugParams.GetString(parameters, "platform");
            var close = cmd.EndsWith(".close", StringComparison.Ordinal) || DebugParams.GetBool(parameters, "close") == true;
            var confirm = DebugParams.GetBool(parameters, "confirm") == true;
            return await fsv.DebugPanAccountLogoutAsync(platform, close, confirm, cancellationToken);
        }
        throw DebugApiException.InvalidArgument($"Unsupported film settings command '{cmd}'.");
    }
    private async Task SwitchDataAsync(FilmDataSection selected, CancellationToken token)
    {
        capability.Catalog.SelectData(selected);
        await capability.NavigateAsync(FilmCapability.DataRoute, token);
    }
    private object HandleDebugSourcePickerOpen(JsonElement? parameters)
    {
        var page = RequirePage();
        var view = capability.DebugView.PlaybackViewControl;
        bool open = DebugParams.GetBool(parameters, "open")
            ?? DebugParams.GetBool(parameters, "value")
            ?? !view.IsSourcePickerOpen;
        try { view.DebugSetSourcePickerOpen(open); }
        catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
        return new
        {
            sourcePicker = view.DebugSourcePickerState,
            selectedSourceId = page.SourceId,
            selectedLineId = page.LineId
        };
    }

    private async Task<object> HandleDebugSourcePickerClickRowAsync(JsonElement? parameters, CancellationToken cancellationToken)
    {
        var page = RequirePage();
        var view = capability.DebugView.PlaybackViewControl;
        string? sourceId = DebugParams.GetString(parameters, "sourceId") ?? DebugParams.GetString(parameters, "id");
        int? index = DebugParams.GetInt(parameters, "index");
        object pickerState;
        try { pickerState = await view.DebugClickSourcePickerRowAsync(sourceId, index, cancellationToken); }
        catch (KeyNotFoundException error) { throw DebugApiException.NotFound(error.Message); }
        catch (ArgumentException error) { throw DebugApiException.InvalidArgument(error.Message); }
        catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
        return new
        {
            sourcePicker = pickerState,
            selectedSourceId = page.SourceId,
            selectedLineId = page.LineId,
            episodeCount = page.Episodes.Count,
            candidateCount = page.Candidates.Count
        };
    }

    private async Task<object> HandleDebugSourcePickerClickLineAsync(JsonElement? parameters, CancellationToken cancellationToken)
    {
        var page = RequirePage();
        var view = capability.DebugView.PlaybackViewControl;
        string? sourceId = DebugParams.GetString(parameters, "sourceId");
        string? lineId = DebugParams.GetString(parameters, "lineId") ?? DebugParams.GetString(parameters, "id");
        int? index = DebugParams.GetInt(parameters, "index");
        object pickerState;
        try { pickerState = await view.DebugClickSourcePickerLineAsync(sourceId, lineId, index, cancellationToken); }
        catch (KeyNotFoundException error) { throw DebugApiException.NotFound(error.Message); }
        catch (ArgumentException error) { throw DebugApiException.InvalidArgument(error.Message); }
        catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
        return new
        {
            sourcePicker = pickerState,
            selectedSourceId = page.SourceId,
            selectedLineId = page.LineId,
            episodeCount = page.Episodes.Count,
            candidateCount = page.Candidates.Count
        };
    }

    private async Task<object> HandleDebugDirectoryScrollAsync(JsonElement? parameters, CancellationToken cancellationToken)
    {
        var page = RequirePage();
        if (DebugParams.GetString(parameters, "layout") is { Length: > 0 } layout)
        {
            string normalized = layout.Trim().ToLowerInvariant();
            if (normalized == "list") page.SetListLayout(true);
            else if (normalized == "horizontal") page.SetListLayout(false);
            else throw DebugApiException.InvalidArgument($"Invalid episode layout '{layout}' (expected 'horizontal' or 'list').");
        }
        var directoryView = page.DirectoryView ?? throw DebugApiException.InvalidState("Episode directory view is not mounted.");
        int? episodeNumber = DebugParams.GetInt(parameters, "episodeNumber");
        int? index = DebugParams.GetInt(parameters, "index");
        double? offset = DebugParams.GetDouble(parameters, "offset");
        bool? disableAnimation = DebugParams.GetBool(parameters, "disableAnimation");
        object scrollState;
        try { scrollState = await directoryView.DebugScrollToAsync(episodeNumber, index, offset, disableAnimation, cancellationToken); }
        catch (KeyNotFoundException error) { throw DebugApiException.NotFound(error.Message); }
        catch (ArgumentException error) { throw DebugApiException.InvalidArgument(error.Message); }
        catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
        return new
        {
            scrolled = true,
            scroll = scrollState,
            selectedEpisodeId = page.SelectedEpisode?.Identity,
            selectedEpisodeNumber = page.SelectedEpisode?.Number,
            episodeRanges = page.EpisodeRanges.Select((r, i) => new
            {
                index = i,
                start = r.Start,
                end = r.End,
                label = r.Label,
                targetIndex = r.TargetIndex,
                isSelected = r.IsSelected
            }).ToArray()
        };
    }

    private object HandleDebugSelectEpisodeRange(JsonElement? parameters)
    {
        var page = RequirePage();
        var view = capability.DebugView.PlaybackViewControl;
        if (page.EpisodeRanges.Count == 0)
            throw DebugApiException.InvalidState("Current film directory has no episode ranges.");
        FilmEpisodeRange? range = null;
        if (DebugParams.GetInt(parameters, "start") is int start)
            range = page.EpisodeRanges.FirstOrDefault(r => r.Start == start);
        else if (DebugParams.GetString(parameters, "label") is { Length: > 0 } label)
            range = page.EpisodeRanges.FirstOrDefault(r => string.Equals(r.Label, label.Trim(), StringComparison.OrdinalIgnoreCase));
        else if (DebugParams.GetInt(parameters, "index") is int idx)
        {
            if (idx < 0 || idx >= page.EpisodeRanges.Count)
                throw DebugApiException.InvalidArgument($"Episode range index {idx} out of range (0..{page.EpisodeRanges.Count - 1}).");
            range = page.EpisodeRanges[idx];
        }
        else
            throw DebugApiException.InvalidArgument("Specify 'index', 'label', or 'start' to select an episode range.");
        if (range is null) throw DebugApiException.NotFound("Episode range not found.");
        try { view.DebugSelectEpisodeRange(range); }
        catch (InvalidOperationException error) { throw DebugApiException.InvalidState(error.Message); }
        return new
        {
            selectedRange = new { start = range.Start, end = range.End, label = range.Label, targetIndex = range.TargetIndex, isSelected = range.IsSelected },
            selectedEpisodeNumber = page.SelectedEpisode?.Number,
            episodeRanges = page.EpisodeRanges.Select((r, i) => new
            {
                index = i,
                start = r.Start,
                end = r.End,
                label = r.Label,
                targetIndex = r.TargetIndex,
                isSelected = r.IsSelected
            }).ToArray()
        };
    }

    private FilmPlaybackPage RequirePage() => capability.PlaybackSession.Playback ?? throw DebugApiException.InvalidState("No active film playback page.");
}
