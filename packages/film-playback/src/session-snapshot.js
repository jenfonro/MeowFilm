import { providerFamily, qualityKey } from './rules.js';
import { clone, text } from './identity.js';
import { formatQualityBadge, formatEpisodeLabel, historyHasSourceBinding, panDisplayLabel, resolveIntentDirectTarget, resolveIntentCoordinates, matchesPlayIntentHistory, samePlayIntent } from './session-helpers.js';

import { SERVER_QUALITY_ORDER } from '@meowfilm/film-rules/quality';
const PAN_ORDER = ['yidong', 'tianyi', 'quark', 'uc', 'baidu'];
const CIRCLED_DIGITS = ['①', '②', '③', '④', '⑤', '⑥', '⑦', '⑧', '⑨', '⑩',
  '⑪', '⑫', '⑬', '⑭', '⑮', '⑯', '⑰', '⑱', '⑲', '⑳'];
const formatCircledIndex = index => CIRCLED_DIGITS[index] ?? `(${index + 1})`;



function formatSourceLabel(candidate) {
  if (!candidate) return '';
  const siteName = text(candidate.source?.name) || text(candidate.source?.key);
  const lineLabel = text(candidate.lineLabel);
  if (siteName && lineLabel && lineLabel !== siteName) return `${siteName} · ${lineLabel}`;
  return siteName || lineLabel;
}

export function createSessionSnapshot({ runtime, metadata, browsing, selection }) {
  function buildSourceMenu(session) {
    // Requirement 1.1: When no video sources & no manual shares exist, source dropdown
    // must display "暂无可用视频源" and be disabled — metadata items must NOT masquerade as video sources!
    if (session.candidates.noSources) {
      return {
        selectedId: null,
        placeholder: session.candidates.sourcesPending ? '正在加载站点源…' : '暂无可用视频源',
        disabled: true,
        canLoadMore: false,
        loadingMore: false,
        options: [],
      };
    }

    const options = [];
    for (const row of session.metadata.sources) {
      const label = row.provider === 'tmdb' ? 'TMDB' : '豆瓣';
      options.push({
        id: row.id,
        kind: row.provider,
        label,
        triggerLabel: label,
        subtitle: row.title,
        state: 'ready',
        error: null,
      });
    }
    const displayIdentity = session.entry.displayIdentity;
    if (displayIdentity?.kind === 'metadata' &&
        !session.metadata.sources.some(row => row.id === displayIdentity.sourceId)) {
      const provider = displayIdentity.provider;
      const label = provider === 'tmdb' ? 'TMDB' : '豆瓣';
      const failed = displayIdentity.state === 'failed';
      const anchor = {
        id: displayIdentity.sourceId,
        kind: provider,
        label,
        triggerLabel: label,
        subtitle: session.identity.fallbackTitle,
        state: failed ? 'error' : 'loading',
        error: failed ? (displayIdentity.error ?? null) : null,
      };
      if (provider === 'tmdb') options.unshift(anchor);
      else options.push(anchor);
    }

    if (browsing.hasSmartList(session)) {
      options.push({
        id: 'smart',
        kind: 'smart',
        label: '智能列表',
        triggerLabel: '智能列表',
        subtitle: '',
        state: session.browsing.sourceId === 'smart' && session.browsing.loading ? 'loading' : 'ready',
        error: null,
      });
    }

    const visibleResults = browsing.visibleResults(session);
    const sourceGroupKey = result => {
      const isManual = result.source.engine === 'pan' || Boolean(result.manualId);
      return isManual ? result.id : result.source.key;
    };
    const groupCounts = new Map();
    for (const result of visibleResults) {
      const key = sourceGroupKey(result);
      groupCounts.set(key, (groupCounts.get(key) ?? 0) + 1);
    }
    const groupOrdinals = new Map();
    for (const result of visibleResults) {
      const isManual = result.source.engine === 'pan' || Boolean(result.manualId);
      const groupKey = sourceGroupKey(result);
      const index = groupOrdinals.get(groupKey) ?? 0;
      groupOrdinals.set(groupKey, index + 1);
      const ordinal = (groupCounts.get(groupKey) ?? 0) > 1 ? formatCircledIndex(index) : '';
      const siteName = text(result.source.name) || result.source.key;
      const itemTitle = text(result.rawTitle || result.title);
      const titleSuffix = itemTitle && itemTitle !== session.identity.keyword ? ` · ${itemTitle}` : '';
      const label = `${siteName}${titleSuffix}${ordinal ? ` ${ordinal}` : ''}`;
      const triggerLabel = `${siteName}${ordinal ? ` ${ordinal}` : ''}`;
      options.push({
        id: result.id,
        kind: isManual ? 'manual' : 'site',
        ...(isManual ? {} : { sourceKey: result.source.key, detailId: result.source.detailId }),
        label,
        triggerLabel,
        subtitle: text(result.remark),
        state: result.state,
        error: result.error ?? null,
      });
    }

    const loadingMore = [...session.candidates.search.values()].some(st => st.loading);
    const canLoadMore = browsing.canLoadMoreSources(session);
    const selectedId = options.some(opt => opt.id === session.browsing.sourceId)
      ? session.browsing.sourceId
      : null;

    return {
      selectedId,
      placeholder: options.length === 0 && loadingMore ? '正在搜索站点源…' : '选择站点源',
      disabled: options.length === 0 && !canLoadMore && !loadingMore,
      canLoadMore,
      loadingMore,
      options,
    };
  }

  function buildLineMenu(session, selectedId) {
    if (!selectedId || selectedId === 'smart' || selectedId.startsWith('meta:')) {
      return { visible: false, selectedId: null, options: [] };
    }
    const result = session.candidates.results.find(r => r.id === selectedId);
    const lines = result?.detail?.lines ?? [];
    if (!lines.length) {
      return { visible: false, selectedId: null, options: [] };
    }
    const activeLine = lines.find(l => String(l.id) === String(session.browsing.lineId)) ?? lines[0];
    return {
      visible: lines.length > 1,
      selectedId: String(activeLine.id),
      options: lines.map(line => ({
        id: String(line.id),
        label: text(line.label) || String(line.id),
        provider: providerFamily(line.provider) ?? null,
      })),
    };
  }

  function buildPlayerState(session, work) {
    const active = session.playback.current ?? null;
    const displayCand = active?.candidate ?? session.playback.resolvingCandidate ??
      (session.playback.stage === 'cached' ? selection.peekCachedCandidate(session) : null);
    const override = active?.displayOverride;
    const activeCand = override ? { ...displayCand, quality: override.quality, panProvider: override.panProvider,
      lineLabel: override.lineLabel, path: override.path, fileName: override.fileName, source: { ...displayCand?.source, name: override.siteLabel || override.sourceLabel } } : displayCand;
    const activeQuality = qualityKey(override?.quality ?? activeCand?.quality);
    const activePan = providerFamily(override?.panProvider ?? activeCand?.panProvider) ?? '';

    const qualitySet = new Set();
    const panSet = new Set();
    for (const cand of session.candidates.items.values()) {
      if (session.identity.kind === 'tv' && session.playback.playIntent.episode > 0) {
        if (cand.episode !== session.playback.playIntent.episode) continue;
        if (session.playback.playIntent.season > 0 && cand.season !== session.playback.playIntent.season) continue;
      }
      if (session.playback.playIntent.sourceFilter &&
          (cand.source.key !== session.playback.playIntent.sourceFilter.sourceKey ||
           cand.detailId !== session.playback.playIntent.sourceFilter.detailId ||
           session.playback.playIntent.sourceFilter.lineId !== undefined && cand.lineId !== session.playback.playIntent.sourceFilter.lineId)) continue;
      const qk = qualityKey(cand.quality);
      if (qk) qualitySet.add(qk);
      const pf = providerFamily(cand.panProvider);
      if (pf) panSet.add(pf);
    }

    const smart = session.playback.playIntent.mode === 'smart' && !session.candidates.noSources;
    const availableQualities = SERVER_QUALITY_ORDER
      .filter(key => smart || qualitySet.has(key))
      .map(key => ({
        key,
        label: formatQualityBadge(key),
        active: session.playback.constraint.action === 'quality'
          ? qualityKey(session.playback.constraint.quality) === key
          : activeQuality === key,
      }));

    const preferences = runtime.preferences();
    const orderedPans = [...new Set([...(preferences.panOrder ?? []), ...PAN_ORDER])].filter(provider => PAN_ORDER.includes(provider));
    const availablePans = orderedPans
      .filter(provider => smart || panSet.has(provider))
      .map(provider => ({
        provider,
        label: panDisplayLabel(provider),
        active: session.playback.constraint.action === 'pan'
          ? providerFamily(session.playback.constraint.provider) === provider
          : activePan === provider,
      }));

    const canPrevious = !session.candidates.noSources && Boolean(selection.adjacent(session, -1));
    const canNext = !session.candidates.noSources && Boolean(selection.adjacent(session, 1));
    const hasActiveMedia = Boolean(active);
    const siteLabel = (() => {
      if (!activeCand) return '';
      const source = activeCand.source ?? {};
      const match = session.candidates.results.find(r =>
        r.source?.key === source.key && r.source?.detailId === activeCand.detailId);
      const siteName = text(source.name) || text(source.key);
      const title = text(match?.rawTitle || match?.title);
      if (siteName && title) return `${siteName}-${title}`;
      return siteName || title;
    })();
    const lineLabel = text(activeCand?.lineLabel) || text(activeCand?.flag);
    const rawPath = text(activeCand?.path);
    const pathParts = rawPath.split(/[\\/]+/).filter(Boolean);
    const path = pathParts.length > 1 ? `/${pathParts.slice(0, -1).join('/')}` : '';
    const rawFileName = text(activeCand?.rawName) || text(activeCand?.fileName) || text(activeCand?.name);
    const fileNameParts = rawFileName.split(/[\\/]+/).filter(Boolean);
    const fileName = fileNameParts.at(-1) || '';
    const hasTmdb = Boolean(session.metadata.tmdbSlot || session.metadata.sources.some(row => row.provider === 'tmdb'));
    const intentDirectTarget = resolveIntentDirectTarget(session, session.playback.playIntent);
    const { season: activeSeason, episode: activeEpisode } = resolveIntentCoordinates(session.playback.playIntent, intentDirectTarget);
    const activeEpisodeLabel = formatEpisodeLabel(session.playback.playIntent, { hasTmdb, directTarget: intentDirectTarget });
    const historyMatches = matchesPlayIntentHistory(session.playback.playIntent, session.entry.initialHistory, hasTmdb);
    const lastFailedMatches = session.playback.lastFailed && samePlayIntent(session.playback.lastFailed.intent, session.playback.playIntent);
    const targetResumePos = samePlayIntent(session.playback.activePlayIntent, session.playback.playIntent) && session.playback.position > 0
      ? session.playback.position
      : session.playback.resumePosition > 0 ? session.playback.resumePosition
        : lastFailedMatches && session.playback.lastFailed.position > 0 ? session.playback.lastFailed.position : 0;
    const resumePreview = historyMatches && targetResumePos > 0
      ? { position: Math.min(targetResumePos, session.entry.initialHistory.duration), duration: session.entry.initialHistory.duration }
      : null;

    const history = session.entry.initialHistory;
    const hasSourceBinding = history ? historyHasSourceBinding(history, runtime.library.read().blocks) : false;
    return {
      history: history ? {
        candidateId: history.candidateId,
        fileName: history.fileName,
        season: history.episode?.season ?? null,
        episode: history.episode?.episode ?? null,
        globalEpisode: history.episode?.globalEpisode ?? null,
        position: history.position,
        duration: history.duration,
        ended: history.ended,
        hasSourceBinding,
      } : null,
      shortVideo: session.playback.shortVideo,
      mode: session.playback.playIntent.mode,
      canAutoSwitch: session.playback.playIntent.mode === 'smart' && !session.playback.playIntent.sourceFilter,
      canRetry: hasActiveMedia || Boolean(session.playback.lastFailed),
      canPrevious,
      canNext,
      canSwitchSource: hasActiveMedia && !session.candidates.noSources,
      canBlockSource: hasActiveMedia && !session.candidates.noSources,
      activeSourceLabel: override?.sourceLabel ?? formatSourceLabel(activeCand),
      activeEpisodeLabel,
      activeSeason: activeSeason ?? null,
      activeEpisode: activeEpisode ?? null,
      resumePreview,
      activeQuality,
      activePan,
      constraint: clone(session.playback.constraint),
      availableQualities,
      availablePans,
      preferences: clone(runtime.preferences()),
      current: active ? {
        id: active.occurrenceId,
        ...(active.cleanerLastError?.() ? { mediaError: active.cleanerLastError() } : {}),
        occurrenceId: active.occurrenceId,
        ...(active.routeKey ? { routeKey: active.routeKey } : {}),
        ...(active.probeMeta ? { probeMeta: active.probeMeta } : {}),
        ...(active.entityId ? { entityId: active.entityId } : {}),
        candidateId: active.candidate.id,
        prewarm: Boolean(active.prewarm),
        position: session.playback.position,
        duration: session.playback.duration,
        paused: session.playback.paused,
        title: work.title,
        season: resolveIntentCoordinates(active.intent, active.intent?.mode === 'direct' ? active.candidate : null).season ?? null,
        episode: resolveIntentCoordinates(active.intent, active.intent?.mode === 'direct' ? active.candidate : null).episode ?? null,
        globalEpisode: active.intent?.globalEpisode ?? active.candidate.globalEpisode ?? null,
        episodeLabel: formatEpisodeLabel(active.intent, { hasTmdb, directTarget: active.intent?.mode === 'direct' ? active.candidate : null }),
        sourceLabel: override?.sourceLabel ?? formatSourceLabel(active.candidate),
        quality: formatQualityBadge(override?.quality ?? active.candidate.quality),
        provider: providerFamily(override?.panProvider ?? active.candidate.panProvider) ?? null,
        siteLabel: override?.siteLabel ?? siteLabel,
        lineLabel: override?.lineLabel ?? lineLabel,
        path: override?.path ?? path,
        fileName: override?.fileName ?? fileName,
      } : null,
    };
  }

  function build(session) {
    const work = metadata.buildWorkInfo(session);
    const sourceMenu = buildSourceMenu(session);
    const lineMenu = buildLineMenu(session, sourceMenu.selectedId);
    // Metadata remains readable even when the video-source menu is disabled.
    const directory = browsing.buildDirectorySnapshot(session,
      session.candidates.noSources && session.browsing.sourceId?.startsWith('meta:')
        ? session.browsing.sourceId : sourceMenu.selectedId);
    const player = buildPlayerState(session, work);
    const siteResults = new Map();
    for (const item of session.candidates.results) {
      if (item.source.engine === 'pan') continue;
      const sourceKey = item.source.key;
      if (!siteResults.has(sourceKey)) siteResults.set(sourceKey, { sourceKey, items: [] });
      siteResults.get(sourceKey).items.push({
        detailId: item.source.detailId, rawTitle: item.rawTitle, remark: item.remark, seasonHint: item.seasonHint,
        attachedDisplayOnly: Boolean(item.attachedDisplayOnly),
      });
    }

    return {
      sessionId: session.identity.id,
      sequence: session.sse.sequence,
      hydrate: {
        ...(session.metadata.tmdbSlot ? { tmdb: { kind: session.metadata.tmdbSlot.kind, id: session.metadata.tmdbSlot.id } } : {}),
        ...(session.metadata.doubanSlot ? { douban: { kind: session.metadata.doubanSlot.kind, id: session.metadata.doubanSlot.id } } : {}),
        browsing: { sourceId: session.browsing.sourceId, lineId: session.browsing.lineId,
          ...(session.browsing.season ? { season: session.browsing.season } : {}) },
        playIntent: clone(session.playback.playIntent), affinity: session.playback.affinity ? clone(session.playback.affinity) : null,
        shortVideo: session.playback.shortVideo, position: session.playback.position, paused: session.playback.paused,
        siteResults: [...siteResults.values()],
      },
      rulesRevision: session.candidates.rules.revision,
      targetId: session.identity.targetId,
      keyword: session.identity.keyword,
      stage: session.playback.stage,
      error: session.playback.error,
      errorStage: session.playback.error && session.playback.error === session.playback.feedbackFailure?.code ? session.playback.feedbackFailure.stage : null,
      reportError: session.playback.reportError,
      noSources: session.candidates.noSources,
      sourcesPending: Boolean(session.candidates.sourcesPending),
      entryResolution: session.entry.resolution,
      initializationError: session.entry.initializationError,
      metadataError: session.metadata.error,
      work,
      sourceMenu,
      lineMenu,
      directory,
      player,
    };
  }

  return { build };
}
