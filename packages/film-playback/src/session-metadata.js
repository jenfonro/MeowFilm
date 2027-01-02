import { isDeepStrictEqual } from 'node:util';
import { buildEpisodeMap, matchEpisodeMaps, resolveEpisode, sameSeasonPartition } from './episodes.js';
import { clone, codeOf, fail, fields, text } from './identity.js';
import { isItemBlocked } from './policy.js';
import { historyPosition, mergeSeason, metadataIdentity } from './session-helpers.js';
import { resolveConsecutiveNumericSeasonSiblings } from './rules.js';

export function createSessionMetadata({ runtime }) {
  const { data, catalog, episodeMaps } = runtime;

  function episodeMap(metadata) {
    if (!metadata) return [];
    let map = episodeMaps.get(metadata);
    if (!map) { map = buildEpisodeMap(metadata); episodeMaps.set(metadata, map); }
    return map;
  }

  function playbackMetadataSource(session) {
    return session.metadata.sources.find(row => row.id === session.metadata.playbackSourceId)
      ?? session.metadata.sources.find(row => row.provider === 'tmdb')
      ?? session.metadata.sources[0]
      ?? null;
  }

  function playbackMetadata(session) {
    const selected = playbackMetadataSource(session);
    return selected ? session.metadata.views.get(selected.id)?.display ?? selected.metadata : null;
  }

  function baselineMetadata(session) {
    const primary = playbackMetadataSource(session);
    if (!primary) return null;
    const other = session.metadata.sources.find(row => row.provider !== primary.provider);
    return other ? session.metadata.views.get(other.id)?.display ?? other.metadata : null;
  }

  function selectedMetadataSource(session) {
    if (typeof session.browsing.sourceId === 'string' && session.browsing.sourceId.startsWith('meta:')) {
      return session.metadata.sources.find(row => row.id === session.browsing.sourceId) ?? null;
    }
    return null;
  }

  function episodeProjection(session, metadata) {
    if (!metadata) return { map: [], visible: [], keys: new Set(), visibleKeys: new Set(), seasons: new Map() };
    const today = new Date(Date.now() + 8 * 3_600_000).toISOString().slice(0, 10);
    const map = episodeMap(metadata);
    const next = metadata?.next_episode_to_air;
    const nextSeason = next?.season_number, nextEpisode = next?.episode_number;
    const hasNext = Number.isSafeInteger(nextSeason) && Number.isSafeInteger(nextEpisode) &&
      nextSeason > 0 && nextEpisode > 0 && metadata?.status !== 'Ended';
    const lastEpisode = next?.air_date && next.air_date <= today ? nextEpisode : nextEpisode - 1;
    const visible = map.filter(row => session.playback.previewEpisodes || (!row.air_date || row.air_date <= today) &&
      (!hasNext || row.season < nextSeason || row.season === nextSeason && row.episode <= lastEpisode));
    const canTogglePreview = map.length > visible.length || session.playback.previewEpisodes && map.some(row =>
      (row.air_date && row.air_date > today) ||
      (hasNext && (row.season > nextSeason || row.season === nextSeason && row.episode > lastEpisode)));
    return {
      metadata,
      today,
      preview: session.playback.previewEpisodes,
      canTogglePreview,
      map,
      visible,
      keys: new Set(map.map(row => `${row.season}:${row.episode}`)),
      visibleKeys: new Set(visible.map(row => `${row.season}:${row.episode}`)),
      seasons: new Map(),
    };
  }

  function metadataCacheState(session, id) {
    const view = session.metadata.views.get(id);
    if (!view?.cache) return null;
    const base = clone(view.cache);
    if (view.expiresAt <= Date.now()) base.status = 'stale';
    return base;
  }

  function acceptMetadataCache(session, id, entry, season, display) {
    const view = session.metadata.views.get(id);
    if (!view) return;
    if (season === undefined) {
      view.cache = entry?.cache ?? null;
      view.expiresAt = entry?.expiresAt ?? Infinity;
    } else {
      view.display = display;
      view.loadedSeasons.add(season);
    }
  }

  function metadataDisplay(session, row) {
    const base = row.provider === 'douban' && row.seasons?.length
      ? { ...row.metadata, doubanSeasons: row.seasons }
      : row.metadata;
    const id = row.id ?? metadataIdentity(row);
    const previous = session.metadata.views.get(id);
    if (previous && (previous.base === base || isDeepStrictEqual(previous.base, base))) {
      return previous.display;
    }
    const loadedSeasons = new Set((base?.doubanSeasons ?? base?.seasons ?? [])
      .filter(s => Array.isArray(s.episodes))
      .map(s => s.season_number ?? s.season));
    session.metadata.views.set(id, { ...previous, base, display: base, loadedSeasons });
    return base;
  }

  function installMetadataRow(session, provider, kind, metadataIdValue, metadata, seasons) {
    const title = text(metadata?.title ?? metadata?.name) || session.identity.fallbackTitle;
    const titleSeason = Number.isSafeInteger(metadata?.titleSeason) && metadata.titleSeason > 0
      ? metadata.titleSeason
      : null;
    const row = {
      provider,
      kind,
      metadataId: String(metadataIdValue),
      title,
      titleSeason,
      metadata,
      ...(seasons?.length ? { seasons } : Array.isArray(metadata?.doubanSeasons) ? { seasons: metadata.doubanSeasons } : {}),
    };
    row.id = metadataIdentity(row);
    const idx = session.metadata.sources.findIndex(item => item.provider === provider);
    if (idx >= 0) session.metadata.sources[idx] = row;
    else session.metadata.sources.push(row);
    session.metadata.sources.sort((a, b) => (a.provider === 'tmdb' ? 0 : 1) - (b.provider === 'tmdb' ? 0 : 1));
    metadataDisplay(session, row);
    session.identity.kind = kind;
    session.identity.kindExplicit = true;
    if (kind === 'movie') session.candidates.pendingNumericSiblings.clear();
    if (provider === 'tmdb') session.metadata.tmdbSlot = { kind, id: Number(metadataIdValue) };
    if (provider === 'douban') session.metadata.doubanSlot = { kind, id: String(metadataIdValue) };
    const preferred = session.metadata.sources.find(item => item.provider === 'tmdb') ?? session.metadata.sources[0];
    session.metadata.playbackSourceId = preferred?.id ?? null;
    if (session.entry.displayIdentity?.kind === 'metadata' && session.entry.displayIdentity.sourceId === row.id) {
      session.entry.displayIdentity.state = 'ready';
      session.entry.displayIdentity.error = null;
    }
    return row;
  }

  function initializePlayIntentFromMetadata(session, previousHistory) {
    const primary = playbackMetadataSource(session);
    if (!primary) return;
    const { identity, playback } = session;
    identity.kind = primary.kind;
    if (primary.kind === 'movie') {
      playback.playIntent = { mode: 'smart', kind: 'movie' };
      if (previousHistory) playback.resumePosition = historyPosition(previousHistory);
      return;
    }
    const display = session.metadata.views.get(primary.id)?.display ?? primary.metadata;
    const map = episodeMap(display);
    const positiveEpisodes = map.filter(row => row.season > 0 && row.episode > 0);
    if (!positiveEpisodes.length) return;

    let chosen = null;
    if (identity.requestedEpisode !== undefined) {
      chosen = resolveEpisode(positiveEpisodes, {
        ...(identity.requestedSeason !== undefined ? { season: identity.requestedSeason } : {}),
        episode: identity.requestedEpisode,
      }) ?? positiveEpisodes.find(row => row.episode === identity.requestedEpisode) ?? null;
    }
    if (!chosen && identity.requestedSeason !== undefined) {
      chosen = positiveEpisodes.find(row => row.season === identity.requestedSeason) ?? null;
    }
    if (!chosen && previousHistory?.episode?.episode > 0) {
      chosen = positiveEpisodes.find(row =>
        (previousHistory.episode.season === undefined || row.season === previousHistory.episode.season) &&
        row.episode === previousHistory.episode.episode) ?? null;
    }
    // Fix standalone Season 2 (e.g. 庆余年 第二季) where globalEpisode 1 does not exist:
    // fall back cleanly to the first available positive episode!
    chosen ??= resolveEpisode(positiveEpisodes, { globalEpisode: 1 }) ?? positiveEpisodes[0];

    playback.playIntent = {
      mode: 'smart',
      kind: 'tv',
      season: chosen.season,
      episode: chosen.episode,
      ...(chosen.globalEpisode !== undefined ? { globalEpisode: chosen.globalEpisode } : {}),
    };
    const availableSeasons = new Set(positiveEpisodes.map(row => row.season));
    if (session.browsing.season === null || session.browsing.season === undefined ||
        !availableSeasons.has(session.browsing.season)) {
      session.browsing.season = chosen.season;
    }
    if (previousHistory?.episode &&
        chosen.season === previousHistory.episode.season &&
        chosen.episode === previousHistory.episode.episode) {
      playback.resumePosition = historyPosition(previousHistory);
    }
  }

  async function ensureSeasonLoaded(session, row, season, { canSchedule = () => true, refresh = false, requestedEpisode } = {}) {
    if (!row || row.kind !== 'tv' || !Number.isSafeInteger(season) || season < 0) return null;
    if (!canSchedule()) return null;
    const view = session.metadata.views.get(row.id);
    let display = view?.display ?? metadataDisplay(session, row);
    if (!refresh && view?.loadedSeasons.has(season)) return display;

    const subjectId = row.provider === 'douban'
      ? (display?.doubanSeasons ?? row.seasons ?? []).find(s => s.season === season)?.metadataId ?? row.metadataId
      : row.metadataId;
    const target = { kind: 'tv', metadataProvider: row.provider, metadataId: subjectId };
    const entry = await data.seasonMetadataEntry(target, season, {
      rules: session.candidates.rules,
      canSchedule,
      refresh,
      requestedEpisode,
    });
    if (!entry || !canSchedule()) return display;
    display = mergeSeason(row.provider, display, season, entry.value);

    // Enrich Douban generated episodes with TMDB episode titles/stills when TMDB is also mounted.
    if (row.provider === 'douban') {
      const tmdbRow = session.metadata.sources.find(item => item.provider === 'tmdb' && item.kind === 'tv');
      if (tmdbRow) {
        let tmdbDisplay = session.metadata.views.get(tmdbRow.id)?.display ?? metadataDisplay(session, tmdbRow);
        const sameSeasons = sameSeasonPartition(display, tmdbDisplay);
        const neededSeasons = new Set(sameSeasons ? [season]
          : matchEpisodeMaps(display, tmdbDisplay).filter(r => r.episode.season === season && r.match).map(r => r.match.season));
        const pendingNums = [...neededSeasons].filter(num => !session.metadata.views.get(tmdbRow.id)?.loadedSeasons.has(num));
        if (pendingNums.length > 0) {
          const results = new Array(pendingNums.length).fill(null);
          let cursor = 0;
          const workerCount = Math.min(4, pendingNums.length);
          await Promise.all(Array.from({ length: workerCount }, async () => {
            while (canSchedule()) {
              const index = cursor;
              if (index >= pendingNums.length) return;
              cursor += 1;
              const num = pendingNums[index];
              results[index] = await data.seasonMetadataEntry(
                { kind: 'tv', metadataProvider: 'tmdb', metadataId: tmdbRow.metadataId },
                num,
                { rules: session.candidates.rules, canSchedule, refresh },
              ).catch(error => {
                if (canSchedule()) recordMetadataError(session, error, tmdbRow, num);
                return null;
              });
            }
          }));
          if (!canSchedule()) return display;
          for (let index = 0; index < pendingNums.length; index += 1) {
            const tmdbSeason = results[index];
            if (!tmdbSeason) continue;
            const num = pendingNums[index];
            tmdbDisplay = mergeSeason('tmdb', tmdbDisplay, num, tmdbSeason.value);
            acceptMetadataCache(session, tmdbRow.id, tmdbSeason, num, tmdbDisplay);
          }
        }
        const mergedEpisodes = matchEpisodeMaps(display, tmdbDisplay)
          .filter(r => r.episode.season === season)
          .map(({ episode, match }) => ({
            ...(match ? fields(match, ['name', 'overview', 'still_path', 'runtime', 'air_date']) : {}),
            ...episode,
          }));
        display = mergeSeason('douban', display, season, { ...entry.value, episodes: mergedEpisodes });
      }
    }

    acceptMetadataCache(session, row.id, entry, season, display);
    return display;
  }

  async function discoverAssociations(session) {
    const primary = session.metadata.sources[0];
    if (!primary) return;
    const token = {};
    session.metadata.activeTask = token;
    const admitted = () => runtime.isActive(session, 'metadata', token);
    try {
      const rows = await data.metadataSources({
        kind: primary.kind,
        title: primary.title,
        metadataProvider: primary.provider,
        metadataId: primary.metadataId,
      }, { rules: session.candidates.rules, canSchedule: admitted });
      if (!admitted() || !rows.length) return;
      for (const item of rows) {
        installMetadataRow(session, item.provider, item.kind, item.metadataId, item.metadata, item.seasons);
      }
      if (admitted()) runtime.publish(session);
    } catch (error) {
      if (admitted()) recordMetadataError(session, error, primary);
    }
  }

  function buildWorkInfo(session) {
    const tmdbRow = session.metadata.sources.find(row => row.provider === 'tmdb') ?? null;
    const doubanRow = session.metadata.sources.find(row => row.provider === 'douban') ?? null;
    const sibling = session.identity.kind !== 'movie' && !tmdbRow
      ? [...resolveConsecutiveNumericSeasonSiblings(session.candidates.results).values()].find(row => row.baseKey === session.identity.sessionKey)
      : null;
    return catalog.formatWorkInfo({
      siblingBaseTitle: sibling?.baseTitle ?? '',
      fallbackTitle: session.identity.fallbackTitle,
      fallbackTitleSeason: session.identity.fallbackTitleSeason ?? null,
      requestedSeason: session.identity.requestedSeason ?? null,
      fallbackPoster: session.identity.fallbackPoster,
      fallbackKind: session.identity.kind,
      keyword: session.identity.keyword,
      targetId: session.identity.targetId,
      tmdbRow: tmdbRow ? {
        ...tmdbRow,
        metadata: session.metadata.views.get(tmdbRow.id)?.display ?? tmdbRow.metadata,
      } : null,
      doubanRow: doubanRow ? {
        ...doubanRow,
        metadata: session.metadata.views.get(doubanRow.id)?.display ?? doubanRow.metadata,
      } : null,
      doubanTitleSeason: doubanRow?.titleSeason ?? null,
    });
  }

  function requireFreshMetadata(session) {
    const primary = playbackMetadataSource(session);
    if (!primary) return;
    const cache = metadataCacheState(session, primary.id);
    if (cache?.status === 'stale') throw fail(cache.error?.code ?? 'STALE_METADATA');
  }

  function recordMetadataError(session, error, row, season) {
    if (['CANCELLED', 'CLOSED', 'NOT_CONFIGURED'].includes(codeOf(error))) return;
    session.metadata.error = codeOf(error);
    runtime.debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.metadata', event: 'metadata.enrichment_error',
      data: { sessionId: session.identity.id, provider: row.provider, season, code: codeOf(error) }, error });
    runtime.publish(session);
  }

  function isMultiSeasonSession(session) {
    if (session.identity.kind !== 'tv') return false;
    if (session.identity.requestedSeason > 1) return true;
    const value = playbackMetadata(session);
    if ((value?.doubanSeasons ?? value?.seasons ?? []).filter(row => (row.season_number ?? row.season) > 0).length > 1) return true;
    const blocks = runtime.library.read().blocks;
    const seasons = new Set();
    for (const result of session.candidates.results) {
      if (result.attachedDisplayOnly) continue;
      if (isItemBlocked(blocks, session.identity.targetId, result.source.key, result.source.detailId)) continue;
      if (result.seasonHint > 1) return true;
      for (const candidate of result.recognitionCache?.candidates ?? []) {
        if (candidate.implicitSeason || !(candidate.season > 0)) continue;
        if (candidate.season > 1) return true;
        seasons.add(candidate.season);
        if (seasons.size > 1) return true;
      }
    }
    return false;
  }

  return {
    isMultiSeasonSession,
    episodeMap,
    playbackMetadataSource,
    playbackMetadata,
    baselineMetadata,
    selectedMetadataSource,
    episodeProjection,
    metadataCacheState,
    acceptMetadataCache,
    metadataDisplay,
    installMetadataRow,
    initializePlayIntentFromMetadata,
    ensureSeasonLoaded,
    discoverAssociations,
    buildWorkInfo,
    requireFreshMetadata,
  };
}
