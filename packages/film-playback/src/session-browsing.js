import { isItemBlocked, isLineBlocked } from './policy.js';
import { codeOf, fail, identity, isIdentifier, requireValue, text } from './identity.js';
import { formatQualityBadge, raceBudget, replaceLine } from './session-helpers.js';
import { qualityKey } from './rules.js';
import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';

const AUTO_MAX_SEARCH_PAGES = 3;
const AUTO_SEARCH_BUDGET_MS = 15_000;
import { SERVER_QUALITY_ORDER as QUALITY_ORDER } from '@meowfilm/film-rules/quality';
const QUALITY_RANK = new Map(QUALITY_ORDER.map((key, index) => [key, QUALITY_ORDER.length - index]));
const movieQualityRank = quality => QUALITY_RANK.get(qualityKey(quality)) ?? 0;

function lineHasUnexpandedShare(line) {
  return Boolean(line && !line.expanded && line.episodes?.some(item =>
    item.share && parseShare(item.playId) !== null));
}

function resultHasPlayableInlineEpisodes(result) {
  return Boolean(result?.detail?.lines?.some(line =>
    line.episodes?.some(item => !(item.share && parseShare(item.playId) !== null))));
}

export function createSessionBrowsing({ runtime, metadata, candidates }) {
  const { data, library } = runtime;

  function eligibleSmartListResults(session) {
    const blocks = library.read().blocks;
    return session.candidates.results.filter(result => {
      if (result.attachedDisplayOnly) return false;
      if (!runtime.currentSource(session, result.source)) return false;
      if (isItemBlocked(blocks, session.identity.targetId, result.source.key, result.source.detailId)) return false;
      if (result.state === 'error' && !result.detail) return false;
      if (result.detail && result.recognitionCache) {
        const hasTvEpisode = result.recognitionCache.candidates.some(c =>
          c.episode !== undefined && c.episode > 0);
        const hasPendingShare = result.detail.lines.some(lineHasUnexpandedShare);
        if (!hasTvEpisode && !hasPendingShare) return false;
      }
      return true;
    });
  }

  function hasSmartList(session) {
    if (session.metadata.sources.length > 0 || session.identity.kind === 'movie') return false;
    return eligibleSmartListResults(session).length >= 2;
  }

  function smartListSeasons(session) {
    const seasonEpisodes = new Map();
    const eligible = eligibleSmartListResults(session);
    const eligibleIds = new Set(eligible.map(r => r.id));

    for (const result of eligible) {
      if (!result.detail || !result.recognitionCache || result.detail.lines.some(lineHasUnexpandedShare)) {
        const bucket = result.seasonHint > 0 ? result.seasonHint : 1;
        if (!seasonEpisodes.has(bucket)) seasonEpisodes.set(bucket, new Map());
      }
      const cands = result.recognitionCache?.candidates ?? [];
      for (const cand of cands) {
        if (!cand.episode || cand.episode <= 0) continue;
        const season = cand.season && cand.season > 0 ? cand.season : 1;
        if (!seasonEpisodes.has(season)) seasonEpisodes.set(season, new Map());
        const epMap = seasonEpisodes.get(season);
        const prev = epMap.get(cand.episode);
        if (!prev || (cand.seasonRank ?? 0) > (prev.seasonRank ?? 0)) {
          epMap.set(cand.episode, cand);
        }
      }
    }

    // If none have explicit season yet, ensure Season 1 bucket exists when results exist.
    if (!seasonEpisodes.size && eligibleIds.size >= 2) {
      seasonEpisodes.set(1, new Map());
    }

    const orderedSeasons = [...seasonEpisodes.keys()].sort((a, b) => a - b);
    return { orderedSeasons, seasonEpisodes, eligible };
  }

  function isLoadingMore(session) {
    return Boolean(session.browsing.loadingMoreToken && session.browsing.activeBrowse === session.browsing.loadingMoreToken);
  }

  function canLoadMoreSources(session) {
    if (session.candidates.noSources) return false;
    return session.candidates.sources
      .filter(s => s.enabled !== false && s.searchable !== false)
      .some(s => {
        const st = session.candidates.search.get(s.key);
        return st && !st.completed && st.page < AUTO_MAX_SEARCH_PAGES;
      });
  }

  function canLoadMoreSmartEpisodes(session) {
    if (!hasSmartList(session)) return false;
    const { eligible } = smartListSeasons(session);
    const hasUnexpanded = eligible.some(r => !r.detail || r.detail.lines.some(lineHasUnexpandedShare));
    return hasUnexpanded || canLoadMoreSources(session);
  }

  async function expandResultForSmartList(session, result, admitted, onPopulated) {
    if (!result.detail) {
      const detail = await candidates.loadDetail(session, result, session.browsing.activeBrowse, true, false);
      if (!detail || !admitted()) return;
      onPopulated?.();
    }
    if (result.detail?.lines?.some(lineHasUnexpandedShare)) {
      for (let i = 0; i < result.detail.lines.length && admitted(); i++) {
        const line = result.baseDetail?.lines[i] ?? result.detail.lines[i];
        if (!lineHasUnexpandedShare(line)) continue;
        if (candidates.isLineBlocked(session, result.source.key, result.source.detailId, line.id)) continue;
        try {
          const expanded = await data.expand(result.source, line, { canSchedule: admitted });
          if (!admitted()) return;
          replaceLine(result, result.detail, i, expanded);
          await candidates.ensureRecognized(session, result, 'session');
          onPopulated?.();
          if (resultHasPlayableInlineEpisodes(result)) break;
        } catch (error) {
          runtime.debug?.emit({ level: 'debug', cat: 'film-playback', sub: 'film.playback', event: 'playback.share.expand.failed', data: { sessionId: session.identity.id, sourceKey: result.source.key, detailId: result.source.detailId, lineId: line.id, error: codeOf(error) } });
        }
      }
    } else if (result.detail) {
      await candidates.ensureRecognized(session, result, 'session');
      onPopulated?.();
    }
  }

  async function ensureSmartListSeasonPopulated(session, preferredResultId = null, token = session.browsing.activeBrowse) {
    const admitted = () => runtime.isActive(session, 'browsing', token);
    const initial = smartListSeasons(session);
    if (!initial.eligible.length) return;

    let targetSeason = session.browsing.season;
    if (!targetSeason || !initial.orderedSeasons.includes(targetSeason)) {
      targetSeason = initial.orderedSeasons[0] ?? 1;
      session.browsing.season = targetSeason;
    }

    // If a specific raw card site was clicked, load ONLY that site first!
    if (preferredResultId) {
      const targetResult = initial.eligible.find(r => r.id === preferredResultId);
      if (targetResult) {
        await expandResultForSmartList(session, targetResult, admitted);
        if (!admitted()) return;
        const updated = smartListSeasons(session);
        if (!updated.orderedSeasons.includes(session.browsing.season)) {
          session.browsing.season = updated.orderedSeasons[0] ?? 1;
        } else if ((updated.seasonEpisodes.get(session.browsing.season)?.size ?? 0) === 0) {
          const targetCandSeasons = [...new Set(
            (targetResult.recognitionCache?.candidates ?? [])
              .filter(c => c.episode > 0)
              .map(c => c.season > 0 ? c.season : 1),
          )].sort((a, b) => a - b);
          if (targetCandSeasons.length) {
            session.browsing.season = targetCandSeasons[0];
          }
        }
        if ((updated.seasonEpisodes.get(session.browsing.season)?.size ?? 0) > 0) {
          return;
        }
      }
    }

    const populateSeason = async seasonToFill => {
      const current = smartListSeasons(session);
      if ((current.seasonEpisodes.get(seasonToFill)?.size ?? 0) > 0) return;
      const matching = current.eligible.filter(r =>
        !r.detail && (r.seasonHint === seasonToFill || (seasonToFill === 1 && r.seasonHint === 0)));
      const candidatesToLoad = matching.length ? matching : current.eligible.filter(r => !r.detail);
      let resolvePopulated;
      const populated = new Promise(resolve => { resolvePopulated = resolve; });
      const work = Promise.all(candidatesToLoad.map(async item => {
        if (!admitted()) return;
        await expandResultForSmartList(session, item, admitted, () => {
          if ((smartListSeasons(session).seasonEpisodes.get(seasonToFill)?.size ?? 0) > 0) resolvePopulated();
        });
        if ((smartListSeasons(session).seasonEpisodes.get(seasonToFill)?.size ?? 0) > 0) resolvePopulated();
      }));
      runtime.tracked(work);
      work.catch(() => {});
      if ((smartListSeasons(session).seasonEpisodes.get(seasonToFill)?.size ?? 0) > 0) return;
      await Promise.race([work, populated]);
    };

    await populateSeason(session.browsing.season ?? targetSeason);
    if (!admitted()) return;

    // Re-sync selected season after actual recognition in case hinted results failed or shifted seasons.
    const after = smartListSeasons(session);
    if (after.orderedSeasons.length && !after.orderedSeasons.includes(session.browsing.season)) {
      session.browsing.season = after.orderedSeasons[0];
      if ((after.seasonEpisodes.get(session.browsing.season)?.size ?? 0) === 0) {
        await populateSeason(session.browsing.season);
      }
    }
  }

  async function loadMoreSmartEpisodes(session) {
    if (!hasSmartList(session) || isLoadingMore(session)) return;
    const token = {};
    session.browsing.activeBrowse = token;
    session.browsing.loadingMoreToken = token;
    const admitted = () => runtime.isActive(session, 'browsing', token);
    runtime.publish(session);
    try {
      let { eligible } = smartListSeasons(session);
      let unexpanded = eligible.filter(r =>
        !r.detail || r.detail.lines.some(lineHasUnexpandedShare));

      if (!unexpanded.length && canLoadMoreSources(session)) {
        const searchable = session.candidates.sources.filter(s => s.enabled !== false && s.searchable !== false);
        await Promise.all(searchable.filter(s => { const st = session.candidates.search.get(s.key); return st && st.page < AUTO_MAX_SEARCH_PAGES && !st.completed; })
          .map(s => {
            const deadline = Date.now() + AUTO_SEARCH_BUDGET_MS;
            const remainingMs = deadline - Date.now();
            const work = candidates.searchPage(session, s, { canSchedule: admitted, maxPages: AUTO_MAX_SEARCH_PAGES, timeoutMs: Math.max(1, remainingMs) });
            return raceBudget(work, remainingMs, runtime.closeSignal);
          }));
        if (!admitted()) return;
        eligible = smartListSeasons(session).eligible;
        unexpanded = eligible.filter(r =>
          !r.detail || r.detail.lines.some(lineHasUnexpandedShare));
      }

      const targetSeason = session.browsing.season ?? 1;
      unexpanded.sort((a, b) => {
        const aMatch = a.seasonHint === targetSeason || (targetSeason === 1 && a.seasonHint === 0) ? 1 : 0;
        const bMatch = b.seasonHint === targetSeason || (targetSeason === 1 && b.seasonHint === 0) ? 1 : 0;
        if (aMatch !== bMatch) return bMatch - aMatch;
        return (a.source.order ?? 999999) - (b.source.order ?? 999999);
      });

      const batch = unexpanded;
      await Promise.all(batch.map(async result => {
        if (!admitted()) return;
        await expandResultForSmartList(session, result, admitted);
      }));
    } finally {
      if (session.browsing.loadingMoreToken === token) {
        session.browsing.loadingMoreToken = null;
        if (admitted()) runtime.publish(session);
      }
    }
  }

  async function browseConcreteResult(session, result, lineId, { token, refresh = false, season } = {}) {
    const admitted = () => runtime.isActive(session, 'browsing', token) &&
      runtime.currentSource(session, result.source);
    const pickLine = detail => lineId !== undefined && lineId !== null
      ? detail.lines.find(l => String(l.id) === String(lineId))
      : (detail.lines.find(l => String(l.id) === String(session.browsing.lineId)) ?? detail.lines[0]);
    if (!refresh && result.detail && candidates.hasValidRecognitionCache(session, result)) {
      const line = pickLine(result.detail);
      if (line && !lineHasUnexpandedShare(line) &&
          (result.source.engine !== 'pan' || runtime.currentManual(session, result)?.share)) {
        result.state = 'ready';
        result.error = null;
        session.browsing = {
          ...session.browsing,
          sourceId: result.id,
          lineId: line.id,
          ...(season !== undefined ? { season } : {}),
          loading: false,
          refreshing: false,
          error: null,
        };
        runtime.publish(session);
        return;
      }
    }
    session.browsing = {
      ...session.browsing,
      sourceId: result.id,
      lineId: lineId ?? session.browsing.lineId ?? null,
      ...(season !== undefined ? { season } : {}),
      loading: true,
      refreshing: Boolean(result.detail),
      error: null,
    };
    runtime.publish(session);

    try {
      let detail;
      if (result.source.engine === 'pan') {
        const row = runtime.currentManual(session, result);
        requireValue(row?.share, 'NOT_FOUND');
        if (!refresh && result.detail) detail = result.detail;
        else {
          const line = {
            id: row.id,
            label: row.name || row.provider,
            provider: row.provider,
            episodes: [{ id: row.id, name: row.name || session.identity.fallbackTitle, share: { ...row.share, provider: row.provider } }],
          };
          detail = { lines: [line], detailId: row.id };
          result.baseDetail = detail; result.detail = detail;
        }
      } else {
        detail = await candidates.loadDetail(session, result, token, true, refresh);
      }
      if (!admitted()) return;
      if (!detail) throw fail(result.error ?? 'UPSTREAM_ERROR');

      let line = lineId !== undefined && lineId !== null
        ? detail.lines.find(l => String(l.id) === String(lineId))
        : (detail.lines.find(l => String(l.id) === String(session.browsing.lineId)) ?? detail.lines[0]);
      if (lineId !== undefined && lineId !== null) requireValue(line, 'NOT_FOUND');

      session.browsing = {
        ...session.browsing,
        sourceId: result.id,
        lineId: line?.id ?? null,
      };
      runtime.publish(session);

      if (line && (refresh || lineHasUnexpandedShare(line))) {
        const baseLine = result.baseDetail?.lines.find(l => l.id === line.id) ?? line;
        const expanded = await data.expand(result.source, baseLine, { canSchedule: admitted, refresh });
        if (!admitted()) return;
        detail = replaceLine(result, detail, detail.lines.findIndex(l => l.id === line.id), expanded);
        line = detail.lines.find(l => l.id === line.id);
      }
      await candidates.ensureRecognized(session, result, 'session');
      if (!admitted()) return;

      result.state = 'ready';
      result.error = null;
      session.browsing = {
        ...session.browsing,
        sourceId: result.id,
        lineId: line?.id ?? null,
        loading: false,
        refreshing: false,
        error: null,
      };
    } catch (error) {
      if (!admitted()) return;
      session.browsing = {
        ...session.browsing,
        loading: false,
        refreshing: false,
        error: codeOf(error),
      };
    }
    runtime.publish(session);
  }

  async function selectSource(session, sourceId, { lineId, season, refresh = false, preferredSmartResultId = null } = {}) {
    const token = {};
    session.browsing.activeBrowse = token;
    const admitted = () => runtime.isActive(session, 'browsing', token);

    if (typeof sourceId === 'string' && sourceId.startsWith('meta:')) {
      const metaRow = session.metadata.sources.find(r => r.id === sourceId);
      requireValue(metaRow, 'NOT_FOUND');
      const display = session.metadata.views.get(metaRow.id)?.display ?? metadata.metadataDisplay(session, metaRow);
      const seasons = (display?.doubanSeasons ?? display?.seasons ?? [])
        .map(s => s.season_number ?? s.season)
        .filter(n => Number.isSafeInteger(n) && n > 0)
        .sort((a, b) => a - b);
      const nextSeason = season ?? (seasons.includes(session.browsing.season) ? session.browsing.season : seasons[0] ?? null);
      const metaView = session.metadata.views.get(metaRow.id);
      if (!refresh && (metaRow.kind !== 'tv' || nextSeason === null || metaView?.loadedSeasons.has(nextSeason))) {
        session.browsing = {
          ...session.browsing,
          sourceId: metaRow.id,
          lineId: null,
          season: nextSeason,
          loading: false,
          refreshing: false,
          error: null,
        };
        runtime.publish(session);
        return;
      }
      session.browsing = {
        ...session.browsing,
        sourceId: metaRow.id,
        lineId: null,
        season: nextSeason,
        loading: metaRow.kind === 'tv' && nextSeason !== null,
        refreshing: !refresh,
        error: null,
      };
      runtime.publish(session);
      try {
        if (refresh) {
          const fresh = await data.targetMetadataEntry(
            { kind: metaRow.kind, metadataProvider: metaRow.provider, metadataId: metaRow.metadataId },
            { rules: session.candidates.rules, canSchedule: admitted, refresh: true },
          );
          if (!admitted()) return;
          if (fresh?.value) metadata.installMetadataRow(session, metaRow.provider, metaRow.kind, metaRow.metadataId, fresh.value);
        }
        if (metaRow.kind === 'tv' && nextSeason !== null) {
          await metadata.ensureSeasonLoaded(session, metaRow, nextSeason, { canSchedule: admitted, refresh });
        }
        if (!admitted()) return;
        session.browsing = { ...session.browsing, loading: false, refreshing: false, error: null };
      } catch (error) {
        if (!admitted()) return;
        session.browsing = { ...session.browsing, loading: false, refreshing: false, error: codeOf(error) };
      }
      runtime.publish(session);
      return;
    }

    if (sourceId === 'smart') {
      if (!refresh && !preferredSmartResultId && hasSmartList(session)) {
        const { orderedSeasons, seasonEpisodes } = smartListSeasons(session);
        const selectedSeason = orderedSeasons.includes(season) ? season
          : orderedSeasons.includes(session.browsing.season) ? session.browsing.season
            : (orderedSeasons[0] ?? null);
        if (selectedSeason !== null && (seasonEpisodes.get(selectedSeason)?.size ?? 0) > 0) {
          session.browsing = {
            ...session.browsing,
            sourceId: 'smart',
            lineId: null,
            season: selectedSeason,
            loading: false,
            refreshing: false,
            error: null,
          };
          runtime.publish(session);
          return;
        }
      }
      session.browsing = {
        ...session.browsing,
        sourceId: 'smart',
        lineId: null,
        ...(season !== undefined ? { season } : {}),
        loading: true,
        refreshing: false,
        error: null,
      };
      runtime.publish(session);
      try {
        await ensureSmartListSeasonPopulated(session, preferredSmartResultId, token);
        if (!admitted()) return;
        // If after loading details fewer than 2 valid TV results remain, fall back cleanly to first concrete site.
        if (!hasSmartList(session) && session.candidates.results.length > 0) {
          const fallback = preferredSmartResultId
            ? (session.candidates.results.find(r => r.id === preferredSmartResultId) ?? session.candidates.results[0])
            : session.candidates.results[0];
          await browseConcreteResult(session, fallback, undefined, { token });
          return;
        }
        session.browsing = { ...session.browsing, loading: false, refreshing: false, error: null };
      } catch (error) {
        if (!admitted()) return;
        session.browsing = { ...session.browsing, loading: false, refreshing: false, error: codeOf(error) };
      }
      runtime.publish(session);
      return;
    }

    const result = session.candidates.results.find(r => r.id === sourceId);
    requireValue(result, 'NOT_FOUND');
    await browseConcreteResult(session, result, lineId, { token, refresh, season });
  }

  function buildDirectorySnapshot(session) {
    const current = session.playback.current;
    const activeIntent = session.playback.playIntent;
    const initialHistory = session.entry.initialHistory;
    const activeCand = current?.candidate;
    const fileActive = (cand, rowId) => {
      if (activeIntent?.mode === 'direct' && (!current || current.prewarm || activeIntent.itemId)) {
        return Boolean(cand && activeIntent.candidateId === cand.id || activeIntent.itemId === rowId);
      }
      if (activeCand) return Boolean(cand && (activeCand.id === cand.id || activeCand.parentId === cand.id));
      return null;
    };
    const selectedId = session.browsing.sourceId;

    // 1. Metadata Directory (TMDB / Douban)
    if (typeof selectedId === 'string' && selectedId.startsWith('meta:')) {
      const metaRow = session.metadata.sources.find(r => r.id === selectedId);
      if (!metaRow) {
        return {
          mode: 'empty',
          loading: Boolean(session.browsing.loading),
          refreshing: Boolean(session.browsing.refreshing),
          error: session.browsing.error ?? null,
          seasons: [],
          selectedSeason: null,
          canLoadMore: false,
          loadingMore: false,
          previewEpisodes: session.playback.previewEpisodes,
          canTogglePreview: false,
          items: [],
          rawItems: [],
        };
      }
      if (metaRow.kind === 'movie') {
        const blocks = library.read().blocks;
        const resultOf = cand => session.candidates.results.find(r => r.source.key === cand.source.key &&
          r.source.detailId === (cand.detailId ?? cand.source.detailId));
        const lineOrder = cand => {
          const lines = resultOf(cand)?.detail?.lines ?? [];
          const index = lines.findIndex(line => String(line.id) === String(cand.lineId));
          return index < 0 ? 0 : index;
        };
        const siteOrder = cand => Number.isFinite(cand.source?.order) ? cand.source.order : 999999;
        const movieCands = [...session.candidates.items.values()]
          .filter(c => c.eligible !== false && !(c.share && parseShare(c.playId) !== null))
          .filter(c => runtime.currentSource(session, c.source))
          .filter(c => {
            if (resultOf(c)?.attachedDisplayOnly) return false;
            const detailId = c.detailId ?? c.source.detailId;
            if (isItemBlocked(blocks, session.identity.targetId, c.source.key, detailId)) return false;
            return !isLineBlocked(blocks, session.identity.targetId, c.source.key, detailId, c.lineId);
          })
          .sort((a, b) => siteOrder(a) - siteOrder(b) ||
            movieQualityRank(b.quality) - movieQualityRank(a.quality) ||
            lineOrder(a) - lineOrder(b) ||
            (a.index ?? 0) - (b.index ?? 0));
        const labelCounts = new Map();
        const items = movieCands.map((cand, idx) => {
          const quality = formatQualityBadge(cand.quality);
          const sourceLabel = text(cand.source?.name) || text(cand.source?.key);
          const base = quality ? `${quality} - ${sourceLabel}` : sourceLabel;
          const count = (labelCounts.get(base) ?? 0) + 1;
          labelCounts.set(base, count);
          const rowId = `cand:${cand.id}`;
          return {
            id: rowId,
            index: idx,
            season: null,
            episode: null,
            numberLabel: String(idx + 1).padStart(2, '0'),
            title: count > 1 ? `${base} ${count}` : base,
            fileName: text(cand.fileName) || text(cand.name),
            path: text(cand.path),
            sourceLabel,
            summary: '',
            still: '',
            duration: '',
            airDate: '',
            quality,
            active: fileActive(cand, rowId) ?? false,
          };
        });
        return {
          mode: 'movies',
          loading: Boolean(session.browsing.loading),
          refreshing: Boolean(session.browsing.refreshing),
          error: session.browsing.error ?? null,
          seasons: [],
          selectedSeason: null,
          canLoadMore: false,
          loadingMore: false,
          previewEpisodes: false,
          canTogglePreview: false,
          items,
          rawItems: [],
        };
      }
      const display = session.metadata.views.get(metaRow.id)?.display ?? metaRow.metadata;
      const proj = metadata.episodeProjection(session, display);
      const rawSeasons = (display?.doubanSeasons ?? display?.seasons ?? [])
        .map(s => ({
          season: s.season_number ?? s.season,
          count: s.episode_count ?? s.episodeCount ?? (Array.isArray(s.episodes) ? s.episodes.length : 0),
        }))
        .filter(s => Number.isSafeInteger(s.season) && s.season > 0)
        .sort((a, b) => a.season - b.season);
      const selectedSeason = rawSeasons.some(s => s.season === session.browsing.season)
        ? session.browsing.season
        : (rawSeasons[0]?.season ?? null);
      const seasonItems = selectedSeason === null ? [] : proj.visible.filter(ep => ep.season === selectedSeason);

      // IMPORTANT: Never copy the main show intro onto generated Douban episode cards!
      const items = seasonItems.map((ep, idx) => {
        const epNum = ep.episode;
        const rawTitle = text(ep.name);
        const defaultLabel = `第${String(epNum).padStart(2, '0')}集`;
        const title = rawTitle && rawTitle !== `第 ${epNum} 集` && rawTitle !== `Episode ${epNum}`
          ? `${defaultLabel} · ${rawTitle}`
          : defaultLabel;
        const duration = Number.isFinite(ep.runtime) && ep.runtime > 0 ? `${Math.round(ep.runtime)}分钟` : '';
        const isActive = activeIntent?.kind === 'tv' &&
          (ep.globalEpisode !== undefined && activeIntent.globalEpisode !== undefined
            ? ep.globalEpisode === activeIntent.globalEpisode
            : ep.season === activeIntent.season && ep.episode === activeIntent.episode);
        return {
          id: `ep:${ep.season}:${ep.episode}${ep.globalEpisode !== undefined ? `:${ep.globalEpisode}` : ''}`,
          index: idx,
          season: ep.season,
          episode: ep.episode,
          globalEpisode: ep.globalEpisode ?? null,
          numberLabel: String(epNum).padStart(2, '0'),
          title,
          fileName: '',
          summary: text(ep.overview),
          still: text(ep.still_path),
          duration,
          airDate: text(ep.air_date),
          quality: '',
          active: Boolean(isActive),
        };
      });

      return {
        mode: 'episodes',
        loading: Boolean(session.browsing.loading),
        refreshing: Boolean(session.browsing.refreshing),
        error: session.browsing.error ?? null,
        seasons: rawSeasons.map(s => ({ season: s.season, label: `第${s.season}季`, episodeCount: s.count })),
        selectedSeason,
        canLoadMore: false,
        loadingMore: false,
        previewEpisodes: session.playback.previewEpisodes,
        canTogglePreview: Boolean(proj.canTogglePreview && metaRow.provider === 'tmdb'),
        items,
        rawItems: [],
      };
    }

    // 2. Smart List Directory (`智能列表` when no TMDB & no Douban & >= 2 valid results)
    if (selectedId === 'smart' && hasSmartList(session)) {
      const { orderedSeasons, seasonEpisodes } = smartListSeasons(session);
      const selectedSeason = orderedSeasons.includes(session.browsing.season)
        ? session.browsing.season
        : (orderedSeasons[0] ?? 1);
      const epMap = seasonEpisodes.get(selectedSeason) ?? new Map();
      const sortedEpNums = [...epMap.keys()].sort((a, b) => a - b);
      const items = sortedEpNums.map((epNum, idx) => {
        const bestCand = epMap.get(epNum);
        const isActive = activeIntent?.kind === 'tv' &&
          activeIntent.season === selectedSeason &&
          activeIntent.episode === epNum;
        return {
          id: `smart:${selectedSeason}:${epNum}`,
          index: idx,
          season: selectedSeason,
          episode: epNum,
          globalEpisode: bestCand?.globalEpisode ?? null,
          numberLabel: String(epNum).padStart(2, '0'),
          title: `第${String(epNum).padStart(2, '0')}集`,
          fileName: text(bestCand?.fileName),
          path: text(bestCand?.path),
          sourceLabel: text(bestCand?.source?.name) || text(bestCand?.source?.key),
          summary: '',
          still: '',
          duration: '',
          airDate: '',
          quality: formatQualityBadge(bestCand?.quality),
          active: Boolean(isActive),
        };
      });

      return {
        mode: 'episodes',
        loading: Boolean(session.browsing.loading),
        refreshing: Boolean(session.browsing.refreshing),
        error: session.browsing.error ?? null,
        seasons: orderedSeasons.map(s => ({
          season: s,
          label: `第${s}季`,
          episodeCount: seasonEpisodes.get(s)?.size ?? 0,
        })),
        selectedSeason,
        canLoadMore: canLoadMoreSmartEpisodes(session),
        loadingMore: isLoadingMore(session),
        previewEpisodes: false,
        canTogglePreview: false,
        items,
        rawItems: [],
      };
    }

    // 3. Concrete Site / Manual Pan Line Directory
    const result = session.candidates.results.find(r => r.id === selectedId);
    const line = result?.detail?.lines.find(l => String(l.id) === String(session.browsing.lineId)) ?? result?.detail?.lines[0] ?? null;
    if (!result || !line) {
      return {
        mode: 'empty',
        loading: Boolean(session.browsing.loading),
        refreshing: Boolean(session.browsing.refreshing),
        error: session.browsing.error ?? null,
        seasons: [],
        selectedSeason: null,
        canLoadMore: false,
        loadingMore: false,
        previewEpisodes: false,
        canTogglePreview: false,
        items: [],
        rawItems: [],
      };
    }

    const recognizedByEpId = new Map(
      (result.recognitionCache?.candidates ?? [])
        .filter(c => c.lineId === line.id && !c.variant)
        .map(c => [c.episodeId, c]),
    );
    const rawFiles = line.episodes.filter(item => !(item.share && parseShare(item.playId) !== null));
    const seasonSet = new Set();
    for (const ep of rawFiles) {
      const cand = recognizedByEpId.get(ep.id);
      if (cand?.season > 0 && cand?.episode > 0 && !cand.implicitSeason) seasonSet.add(cand.season);
    }
    const orderedSeasons = [...seasonSet].sort((a, b) => a - b);
    const selectedSeason = orderedSeasons.length > 1
      ? (orderedSeasons.includes(session.browsing.season) ? session.browsing.season : orderedSeasons[0])
      : null;

    const filteredFiles = selectedSeason !== null
      ? rawFiles.filter(ep => {
        const cand = recognizedByEpId.get(ep.id);
        return !cand?.season || cand.season === selectedSeason;
      })
      : rawFiles;

    const siteLabel = text(result.source.name) || result.source.key;
    const mapFileRow = (ep, idx) => {
      const cand = recognizedByEpId.get(ep.id);
      const displayTitle = text(cand?.fileName) || text(ep.name) || `条目 ${idx + 1}`;
      const rowId = cand ? `cand:${cand.id}` : `raw:${result.id}:${line.id}:${ep.index}`;
      const selectedPlayId = ep.playId ?? ep.id;
      const directCandidateId = !cand && isIdentifier(selectedPlayId)
        ? identity('direct', result.source.key, result.source.detailId, line.id,
          ep.share
            ? identity('share', ep.share.provider, ep.share.shareId ?? ep.share.id ?? ep.share.url, selectedPlayId)
            : identity('script', result.source.key, result.source.detailId, line.id, selectedPlayId))
        : null;
      const rowCandidateId = cand ? cand.id : directCandidateId;
      const isActive = fileActive(cand, rowId) ?? Boolean(
        initialHistory?.candidateId && rowCandidateId && initialHistory.candidateId === rowCandidateId ||
        cand?.episode > 0 && (
          initialHistory && initialHistory.sourceKey === result.source.key &&
            String(initialHistory.detailId) === String(result.source.detailId) && String(initialHistory.lineId) === String(line.id) &&
            initialHistory.episode?.episode === cand.episode && initialHistory.episode?.season === cand.season ||
          activeIntent?.kind === 'tv' && cand.season === activeIntent.season && cand.episode === activeIntent.episode));
      return {
        id: rowId,
        candidateId: rowCandidateId,
        globalEpisode: cand?.globalEpisode ?? ep.globalEpisode ?? null,
        ...(cand ? {} : { direct: {
          sourceKey: result.source.key,
          detailId: result.source.detailId,
          lineId: line.id,
          playFlag: line.flag ?? line.id,
          playId: selectedPlayId,
          ...(typeof (ep.fileName ?? ep.name) === 'string' ? { fileName: ep.fileName ?? ep.name } : {}),
          ...(typeof ep.path === 'string' ? { pathName: ep.path } : {}),
        } }),
        index: idx,
        season: cand?.season ?? null,
        episode: cand?.episode ?? null,
        numberLabel: cand?.episode ? String(cand.episode).padStart(2, '0') : String(idx + 1).padStart(2, '0'),
        title: text(ep.name) || displayTitle,
        fileName: displayTitle,
        path: text(cand?.path ?? ep.path),
        sourceLabel: siteLabel,
        summary: '',
        still: '',
        duration: '',
        airDate: '',
        quality: formatQualityBadge(cand?.quality),
        active: isActive,
      };
    };

    const items = filteredFiles.map(mapFileRow);
    const rawItems = rawFiles.map(mapFileRow);

    return {
      mode: session.identity.kind === 'movie' ? 'movies' : 'files',
      loading: Boolean(session.browsing.loading),
      refreshing: Boolean(session.browsing.refreshing),
      error: session.browsing.error ?? null,
      seasons: orderedSeasons.length > 1
        ? orderedSeasons.map(s => ({ season: s, label: `第${s}季`, episodeCount: 0 }))
        : [],
      selectedSeason,
      canLoadMore: false,
      loadingMore: false,
      previewEpisodes: false,
      canTogglePreview: false,
      items,
      rawItems,
    };
  }

  return {
    hasSmartList,
    smartListSeasons,
    canLoadMoreSources,
    loadMoreSmartEpisodes,
    selectSource,
    buildDirectorySnapshot,
    isMultiSeasonSession: metadata.isMultiSeasonSession,
  };
}
