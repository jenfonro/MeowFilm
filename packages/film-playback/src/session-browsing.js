import { isDeepStrictEqual } from 'node:util';
import { isItemBlocked, isLineBlocked } from './policy.js';
import { clone, codeOf, fail, identity, isIdentifier, requireValue, text } from './identity.js';
import { cancelled, extractMaxEpisodeFromRemark, formatQualityBadge, isPanAccountUnavailable, isUnexpandedShareEpisode,
  lineHasUnexpandedShare, mergeExpandedLines, raceBudget, replaceLine } from './session-helpers.js';
import { normalizeDetail } from './recognition.js';
import { providerFamily, qualityKey } from './rules.js';

const AUTO_MAX_SEARCH_PAGES = 3;
const AUTO_SEARCH_BUDGET_MS = 15_000;
import { SERVER_QUALITY_ORDER as QUALITY_ORDER } from '@meowfilm/film-rules/quality';
const QUALITY_RANK = new Map(QUALITY_ORDER.map((key, index) => [key, QUALITY_ORDER.length - index]));
const movieQualityRank = quality => QUALITY_RANK.get(qualityKey(quality)) ?? 0;

export function createSessionBrowsing({ runtime, metadata, candidates }) {
  const { data, library } = runtime;

  function pendingShare(session, result, line) {
    return lineHasUnexpandedShare(line, result.source.engine === 'pan') &&
      !candidates.isLineBlocked(session, result.source.key, result.source.detailId, line.id);
  }

  function pendingSmartResult(session, result) {
    return !result.detail || !candidates.hasValidRecognitionCache(session, result) ||
      result.detail.lines.some(line => pendingShare(session, result, line));
  }

  function visibleResult(session, result, blocks = library.read().blocks) {
    return !session.candidates.noSources && runtime.currentSource(session, result.source) &&
      !isItemBlocked(blocks, session.identity.targetId, result.source.key, result.source.detailId) &&
      (result.source.engine !== 'pan' || !result.manualId || runtime.currentManual(session, result)?.share);
  }

  function visibleResults(session) {
    const blocks = library.read().blocks;
    return session.candidates.results.filter(result => visibleResult(session, result, blocks));
  }

  function eligibleSmartResult(session, result) {
    if (result.attachedDisplayOnly || (result.state === 'error' && !result.detail)) return false;
    return pendingSmartResult(session, result) || result.recognitionCache.candidates.some(c => c.episode > 0);
  }

  function hasSmartList(session) {
    const displayIdentity = session.entry.displayIdentity;
    if (session.candidates.noSources || session.identity.kind === 'movie') return false;
    if (displayIdentity?.kind === 'metadata') return false;
    if (displayIdentity?.kind !== 'smart' && session.browsing.sourceId !== 'smart' &&
        session.metadata.sources.length > 0) return false;
    const blocks = library.read().blocks;
    for (const result of session.candidates.results) {
      if (!visibleResult(session, result, blocks) || !eligibleSmartResult(session, result)) continue;
      return true;
    }
    return false;
  }

  function endBrowse(session) {
    const browse = session.browsing;
    browse.activeBrowse?.finish?.();
    browse.activeBrowse = null;
    browse.pendingBrowse?.finish?.();
    browse.pendingBrowse = null;
    browse.loadingMoreToken = null;
    browse.loading = false;
    browse.refreshing = false;
  }

  function displayableResult(session, results, preferred) {
    let fallback;
    for (const result of results) {
      const isManual = result.source.engine === 'pan';
      const line = result.detail?.lines.find(item =>
        !candidates.isLineBlocked(session, result.source.key, result.source.detailId, item.id) &&
        item.episodes.some(ep => !isUnexpandedShareEpisode(ep, { isManual, lineExpanded: Boolean(item.expanded) })));
      if (!line) continue;
      if (!fallback || result.id === preferred || (fallback.result.error && !result.error)) fallback = { result, line };
      if (result.id === preferred || (!preferred && !result.error)) break;
    }
    return fallback;
  }

  function initialSite(session, results = visibleResults(session)) {
    const displayable = displayableResult(session, results);
    if (displayable) return displayable;
    const result = results.find(item => item.state !== 'error');
    return result ? { result } : null;
  }

  // The same entry policy applies whether metadata precedes the first browse,
  // arrives while smart recognition is running, or comes from an association.
  function metadataDirectory(session) {
    const { sources } = session.metadata;
    const tmdb = sources.find(row => row.provider === 'tmdb');
    const pinned = session.playback.playIntent?.sourceFilter ??
      (session.entry.siteEntryKey ? session.playback.affinity : null);
    if (pinned || !tmdb) {
      const results = visibleResults(session);
      const exact = pinned && results.find(item => item.source.key === pinned.sourceKey &&
        item.source.detailId === pinned.detailId);
      if (exact) return { sourceId: exact.id };
      if (!tmdb) {
        const site = initialSite(session, results.filter(item => !item.attachedDisplayOnly));
        if (site) return { sourceId: site.result.id, lineId: site.line?.id };
      }
    }
    const provider = runtime.preferences().metadataViewProvider;
    const row = sources.find(item => item.provider === provider) ?? tmdb ?? sources[0];
    return { sourceId: row.id };
  }

  async function selectMetadataDirectory(session) {
    const { browsing, playback } = session;
    if (browsing.sourceId && browsing.sourceId !== 'smart' &&
        (browsing.userBrowsedSource || playback.userSelected)) return;
    const { sourceId, lineId } = metadataDirectory(session);
    if (sourceId === browsing.sourceId) return;
    if (sourceId.startsWith('meta:') && !browsing.userBrowsedSource && !playback.userSelected &&
        !playback.current && !playback.activeResolution && !playback.affinity && !playback.playIntent?.sourceFilter) {
      metadata.initializePlayIntentFromMetadata(session, session.entry.initialHistory);
      if (playback.playIntent?.kind === 'tv' && Number.isSafeInteger(playback.playIntent.season)) {
        browsing.season = playback.playIntent.season;
      }
    }
    await selectSource(session, sourceId, { lineId, season: browsing.season });
  }

  // A directory that is no longer selectable must not keep a request alive or
  // borrow a menu label.
  function reconcileSource(session) {
    const browse = session.browsing;
    const selected = browse.sourceId;
    if (!selected) return false;
    if (session.candidates.sourcesPending && session.entry.pendingHydrate?.browsing?.sourceId === selected) {
      return false;
    }
    if (selected.startsWith('meta:')) {
      if (session.metadata.sources.some(row => row.id === selected)) return false;
      const displayIdentity = session.entry.displayIdentity;
      if (displayIdentity?.kind === 'metadata' && displayIdentity.sourceId === selected) return false;
    } else if (selected === 'smart') {
      if (hasSmartList(session)) return false;
      if (session.entry.displayIdentity?.kind !== 'smart' && session.metadata.sources.length) {
        // selectSource installs the new owner and its loading state before its
        // first await. Initialization owns the first read for a hydrated menu.
        if (!session.entry.hydrated && !session.playback.stopped) {
          runtime.detached(session, selectMetadataDirectory(session));
          return true;
        }
        endBrowse(session);
        browse.sourceId = null;
        browse.lineId = null;
        browse.loading = !session.playback.stopped;
        browse.error = null;
        return true;
      }
    } else {
      const result = session.candidates.results.find(item => item.id === selected);
      const ownerResult = browse.activeBrowse?.result;
      if (result && (!ownerResult || ownerResult === result) && visibleResult(session, result)) return false;
    }

    const preferred = browse.activeBrowse?.preferredSmartResultId;
    const results = visibleResults(session);
    const fallback = displayableResult(session, results, preferred);
    endBrowse(session);
    browse.sourceId = fallback?.result.id ?? null;
    browse.lineId = fallback?.line.id ?? null;
    browse.error = fallback ? (fallback.result.error ?? null) : (results.find(result => result.error)?.error ?? 'NOT_FOUND');
    return true;
  }

  function smartListSeasons(session) {
    const seasonEpisodes = new Map();
    const eligible = visibleResults(session).filter(result => eligibleSmartResult(session, result));

    for (const result of eligible) {
      if (pendingSmartResult(session, result)) {
        const bucket = result.seasonHint > 0 ? result.seasonHint : 1;
        if (!seasonEpisodes.has(bucket)) seasonEpisodes.set(bucket, new Map());
      }
      const cands = candidates.hasValidRecognitionCache(session, result) ? result.recognitionCache.candidates : [];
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
    return eligible.some(result => pendingSmartResult(session, result)) || canLoadMoreSources(session);
  }

  async function expandResultForSmartList(session, result, token, canSchedule, { automatic = false, preferredSeason } = {}) {
    const admitted = () => canSchedule() && session.candidates.results.includes(result) && visibleResult(session, result);
    if (!admitted()) return;
    try {
      if (!candidates.hasValidRecognitionCache(session, result)) {
        if (!result.detail || result.detailEntry) {
          const detail = await candidates.loadDetail(session, result, token, true, false, { canSchedule: admitted });
          if (!detail || !admitted()) return;
        } else {
          await candidates.ensureRecognized(session, result, 'session', { canSchedule: admitted });
        }
      }
    } catch (error) {
      runtime.debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.playback', event: 'playback.smart-list.result.failed',
        data: { sessionId: session.identity.id, sourceKey: result.source.key, detailId: result.source.detailId, error: codeOf(error) }, error });
      return;
    }
    if (!admitted() || !result.detail?.lines?.length) return;
    const accounts = await data.panAccounts({ canSchedule: admitted }).catch(() => null);
    if (!admitted() || !result.detail?.lines?.length) return;
    const pendingLines = [];
    for (let i = 0; i < result.detail.lines.length; i++) {
      const current = result.detail.lines[i];
      if (!pendingShare(session, result, current)) continue;
      const line = result.baseDetail?.lines.find(base => base.id === current.id) ?? current;
      const shareProviders = [...new Set(line.episodes.map(ep => ep.share?.provider).filter(Boolean))];
      if (shareProviders.length > 0 && shareProviders.every(provider => isPanAccountUnavailable(accounts?.get(provider)))) continue;
      pendingLines.push({ lineId: current.id, line });
    }
    if (!pendingLines.length) return;
    let stopAdmitting = false;
    let cursor = 0;
    const workerAdmitted = () => !stopAdmitting && admitted();
    const workerCount = Math.min(4, pendingLines.length);
    await Promise.all(Array.from({ length: workerCount }, async () => {
      while (workerAdmitted()) {
        const index = cursor;
        if (index >= pendingLines.length) return;
        cursor += 1;
        const { lineId, line } = pendingLines[index];
        try {
          const expanded = await data.expand(result.source, line, {
            canSchedule: workerAdmitted,
          });
          if (!admitted()) return;
          const lineIdx = result.detail?.lines?.findIndex(value => value.id === lineId) ?? -1;
          if (lineIdx < 0 || result.detail.lines[lineIdx].expanded) continue;
          replaceLine(result, result.detail, lineIdx, expanded);
          await candidates.ensureRecognized(session, result, 'session', { canSchedule: admitted });
          if (!admitted()) return;
          if (preferredSeason !== undefined) {
            if (result.recognitionCache?.candidates.some(c => c.episode > 0 &&
              (c.season > 0 ? c.season : 1) === preferredSeason)) stopAdmitting = true;
          } else if (!automatic && expanded.episodes.some(item =>
            !isUnexpandedShareEpisode(item, { isManual: result.source.engine === 'pan', lineExpanded: Boolean(expanded.expanded) }))) {
            stopAdmitting = true;
          }
        } catch (error) {
          runtime.debug?.emit({ level: 'debug', cat: 'film-playback', sub: 'film.playback', event: 'playback.share.expand.failed', data: { sessionId: session.identity.id, sourceKey: result.source.key, detailId: result.source.detailId, lineId: line.id, error: codeOf(error) } });
        }
      }
    }));
  }

  async function ensureSmartListSeasonPopulated(session, preferredResultId = null, token = session.browsing.activeBrowse, {
    initialSeason,
    commitSeason = true,
    canSchedule,
  } = {}) {
    const admitted = () => (canSchedule ? canSchedule() : runtime.isActive(session, token?.staged ? 'pendingBrowse' : 'browsing', token));
    const initial = smartListSeasons(session);
    let targetSeason = initialSeason !== undefined ? initialSeason : session.browsing.season;
    const setTargetSeason = next => {
      targetSeason = next;
      if (commitSeason) session.browsing.season = next;
    };
    if (!initial.eligible.length) return targetSeason ?? null;

    if (!targetSeason || !initial.orderedSeasons.includes(targetSeason)) {
      setTargetSeason(initial.orderedSeasons[0] ?? 1);
    }

    // If a specific raw card site was clicked, load ONLY that site first!
    if (preferredResultId) {
      const targetResult = initial.eligible.find(r => r.id === preferredResultId);
      if (targetResult) {
        await expandResultForSmartList(session, targetResult, token, admitted, { preferredSeason: targetSeason });
        if (!admitted()) return targetSeason;
        const updated = smartListSeasons(session);
        if (!updated.orderedSeasons.includes(targetSeason)) {
          setTargetSeason(updated.orderedSeasons[0] ?? 1);
        } else if ((updated.seasonEpisodes.get(targetSeason)?.size ?? 0) === 0 &&
            candidates.hasValidRecognitionCache(session, targetResult)) {
          const targetCandSeasons = [...new Set(
            (targetResult.recognitionCache?.candidates ?? [])
              .filter(c => c.episode > 0)
              .map(c => c.season > 0 ? c.season : 1),
          )].sort((a, b) => a - b);
          if (targetCandSeasons.length) {
            setTargetSeason(targetCandSeasons[0]);
          }
        }
        if ((updated.seasonEpisodes.get(targetSeason)?.size ?? 0) > 0) {
          return targetSeason;
        }
      }
    }

    const populateSeason = async seasonToFill => {
      const current = smartListSeasons(session);
      if ((current.seasonEpisodes.get(seasonToFill)?.size ?? 0) > 0) return;
      // The preferred site already had its turn; a failure there must not crowd out fallback sites.
      const pending = result => result.id !== preferredResultId && pendingSmartResult(session, result);
      const matching = current.eligible.filter(r =>
        pending(r) && (r.seasonHint === seasonToFill || (seasonToFill === 1 && r.seasonHint === 0)));
      const candidatesToLoad = [...matching, ...current.eligible.filter(r => pending(r) && !matching.includes(r))];
      // Once the target season has been populated, stop admitting new detail/share
      // expansions. Requests already in flight keep running and may still settle into
      // the cache, but they must not start another expansion after the hit.
      let accepting = true;
      let resolvePopulated;
      const populated = new Promise(resolve => { resolvePopulated = resolve; });
      const populationAdmitted = () => accepting && admitted();
      // Recognition may also finish in playback while every browse request is still in flight.
      token.onRecognized = () => {
        if (populationAdmitted() && (smartListSeasons(session).seasonEpisodes.get(seasonToFill)?.size ?? 0) > 0) {
          accepting = false;
          resolvePopulated();
        }
      };
      try {
        const work = Promise.all(candidatesToLoad.map(item =>
          runtime.tracked(expandResultForSmartList(session, item, token, populationAdmitted, { automatic: true }))));
        await Promise.race([work, populated]);
      } finally {
        accepting = false;
        delete token.onRecognized;
      }
    };

    await populateSeason(targetSeason);
    if (!admitted()) return targetSeason;

    // Re-sync selected season after actual recognition in case hinted results failed or shifted seasons.
    const after = smartListSeasons(session);
    if (after.orderedSeasons.length && !after.orderedSeasons.includes(targetSeason)) {
      setTargetSeason(after.orderedSeasons[0]);
      if ((after.seasonEpisodes.get(targetSeason)?.size ?? 0) === 0) {
        await populateSeason(targetSeason);
      }
    }
    return targetSeason;
  }

  function selectPopulatedDirectory(session) {
    const { seasonEpisodes, orderedSeasons } = smartListSeasons(session);
    if (seasonEpisodes.get(session.browsing.season)?.size) return;
    const populated = orderedSeasons.find(season => seasonEpisodes.get(season).size);
    if (populated) {
      session.browsing.season = populated;
    }
  }

  async function loadMoreSmartEpisodes(session) {
    if (session.browsing.sourceId !== 'smart' || !hasSmartList(session) || isLoadingMore(session)) return;
    return startBrowse(session, session.browsing.activeBrowse?.preferredSmartResultId,
      token => readMoreSmartEpisodes(session, token));
  }

  async function readMoreSmartEpisodes(session, token) {
    session.browsing.loadingMoreToken = token;
    const admitted = () => runtime.isActive(session, 'browsing', token);
    runtime.publish(session);
    try {
      let { eligible } = smartListSeasons(session);
      let unexpanded = eligible.filter(r => pendingSmartResult(session, r));

      if (!unexpanded.length && canLoadMoreSources(session)) {
        const searchable = session.candidates.sources.filter(s => s.enabled !== false && s.searchable !== false);
        await Promise.all(searchable.filter(s => { const st = session.candidates.search.get(s.key); return st && st.page < AUTO_MAX_SEARCH_PAGES && !st.completed; })
          .map(s => {
            const deadline = Date.now() + AUTO_SEARCH_BUDGET_MS;
            const remainingMs = deadline - Date.now();
            const work = candidates.searchPage(session, s, { canSchedule: admitted, maxPages: AUTO_MAX_SEARCH_PAGES });
            return raceBudget(work, remainingMs, runtime.closeSignal);
          }));
        if (!admitted()) return;
        eligible = smartListSeasons(session).eligible;
        unexpanded = eligible.filter(r => pendingSmartResult(session, r));
      }

      const targetSeason = session.browsing.season ?? 1;
      unexpanded.sort((a, b) => {
        const aMatch = a.seasonHint === targetSeason || (targetSeason === 1 && a.seasonHint === 0) ? 1 : 0;
        const bMatch = b.seasonHint === targetSeason || (targetSeason === 1 && b.seasonHint === 0) ? 1 : 0;
        if (aMatch !== bMatch) return bMatch - aMatch;
        return (a.source.order ?? 999999) - (b.source.order ?? 999999);
      });

      await Promise.all(unexpanded.map(result => expandResultForSmartList(session, result, token, admitted)));
      if (admitted()) selectPopulatedDirectory(session);
    } finally {
      if (session.browsing.loadingMoreToken === token) {
        session.browsing.loadingMoreToken = null;
        if (admitted()) runtime.publish(session);
      }
    }
  }

  function summarizeInspectLines(detail, { isManual = false } = {}) {
    const lines = [];
    for (const line of detail?.lines ?? []) {
      if (!Array.isArray(line?.episodes) || line.episodes.length === 0) continue;
      const id = String(line.id);
      const label = text(line.label) || id;
      const provider = providerFamily(line.provider) ??
        providerFamily(line.episodes[0]?.provider) ??
        providerFamily(line.episodes[0]?.share?.provider) ??
        null;
      const requiresPanExpand = lineHasUnexpandedShare(line, isManual);
      const isPan = Boolean(isManual || requiresPanExpand ||
        (provider && (line.expanded || line.episodes.some(ep => Boolean(ep?.share)))));
      let episodeCount = null;
      if (!requiresPanExpand) {
        const count = line.episodes.filter(ep =>
          !isUnexpandedShareEpisode(ep, { isManual, lineExpanded: Boolean(line.expanded) })).length;
        if (count <= 0) continue;
        episodeCount = count;
      }
      lines.push({ id, label, provider, isPan, requiresPanExpand, episodeCount });
    }
    const autoSelectLineId = lines.length === 1 && !lines[0].isPan ? lines[0].id : null;
    return { lines, autoSelectLineId };
  }

  async function ensureResultDetail(session, result, { refresh = false, signal, canSchedule } = {}) {
    if (signal?.aborted) throw fail('CANCELLED');
    if (canSchedule && !canSchedule()) throw fail('CANCELLED');
    if (result.source.engine === 'pan') {
      const row = runtime.currentManual(session, result);
      requireValue(row?.share, 'NOT_FOUND');
      if (!refresh && result.detail) {
        if (!result.loadingOwner && (result.state !== 'ready' || result.error !== null)) {
          result.state = 'ready';
          result.error = null;
          runtime.publish(session);
        }
        return result.detail;
      }
      const line = {
        id: row.id,
        label: row.name || row.provider,
        provider: row.provider,
        episodes: [{
          id: row.id,
          name: row.name || session.identity.fallbackTitle,
          share: { ...row.share, provider: row.provider },
        }],
      };
      const detail = { lines: [line], detailId: row.id };
      result.baseDetail = detail;
      result.detail = detail;
      if (!result.loadingOwner && (result.state !== 'ready' || result.error !== null)) {
        result.state = 'ready';
        result.error = null;
        runtime.publish(session);
      }
      return detail;
    }

    if (!refresh && result.detail && result.detailEntry) {
      if (!result.loadingOwner && (result.state !== 'ready' || result.error !== null)) {
        result.state = 'ready';
        result.error = null;
        runtime.publish(session);
      }
      return result.detail;
    }

    try {
      const value = await data.detailEntry(result.source, result.source.detailId, {
        refresh,
        signal,
        canSchedule,
      });
      if (signal?.aborted || (canSchedule && !canSchedule())) throw fail('CANCELLED');
      if (!session.candidates.results.includes(result) || !runtime.currentSource(session, result.source)) {
        throw fail('STALE_SOURCE');
      }
      if (refresh || !result.detail || !isDeepStrictEqual(result.detailEntry?.value, value.value)) {
        const baseDetail = value.normalized
          ? clone(value.normalized)
          : normalizeDetail(clone(value.value), { source: result.source, panSettings: value.panSettings });
        candidates.reconcileDetailContentKind(session, result, baseDetail);
        result.baseDetail = baseDetail;
        result.detail = refresh
          ? { ...baseDetail, lines: [...baseDetail.lines] }
          : mergeExpandedLines(result.detail, baseDetail);
        if (baseDetail.rawTitle && !result.rawTitle) result.rawTitle = baseDetail.rawTitle;
        if (baseDetail.remark && !result.remark) {
          result.remark = baseDetail.remark;
          result.remarkMaxEpisode = extractMaxEpisodeFromRemark(`${result.remark} ${result.rawTitle}`);
        }
      }
      result.detailEntry = value;
      if (!result.loadingOwner && (result.state !== 'ready' || result.error !== null)) {
        result.state = 'ready';
        result.error = null;
        runtime.publish(session);
      }
      return result.detail;
    } catch (error) {
      if (!cancelled(error) && !result.detail && !result.loadingOwner &&
          session.candidates.results.includes(result) && runtime.currentSource(session, result.source)) {
        const code = codeOf(error);
        if (result.state !== 'error' || result.error !== code) {
          result.state = 'error';
          result.error = code;
          runtime.publish(session);
        }
      }
      throw error;
    }
  }

  async function inspectSource(session, sourceId, { refresh = false, signal } = {}) {
    requireValue(text(sourceId) && sourceId !== 'smart' && !sourceId.startsWith('meta:'), 'INVALID_REQUEST');
    if (signal?.aborted) throw fail('CANCELLED');
    const result = session.candidates.results.find(r => r.id === sourceId);
    requireValue(result && visibleResult(session, result), 'NOT_FOUND');
    const detail = await ensureResultDetail(session, result, { refresh, signal });
    if (signal?.aborted) throw fail('CANCELLED');
    const isManual = result.source.engine === 'pan';
    return {
      sessionId: session.identity.id,
      sourceId: result.id,
      kind: (isManual || Boolean(result.manualId)) ? 'manual' : 'site',
      ...summarizeInspectLines(detail, { isManual }),
    };
  }

  function settlePendingHydrateOnManualSwitch(session) {
    session.entry.pendingHydrate = null;
    if (session.entry.resolution === 'loading') {
      session.entry.resolution = session.metadata.sources.length || session.candidates.results.length ? 'matched' : 'unmatched';
    }
    if (session.playback.stage === 'loading') {
      session.playback.stage = session.candidates.noSources ? 'unavailable' : 'idle';
      if (session.candidates.noSources) session.playback.error = 'NO_VIDEO_SOURCES';
    }
  }

  async function switchSource(session, sourceId, { lineId, season, signal } = {}) {
    requireValue(text(sourceId), 'INVALID_REQUEST');
    if ((sourceId === 'smart' || sourceId.startsWith('meta:')) && lineId !== undefined && lineId !== null) {
      throw fail('INVALID_REQUEST');
    }
    if (signal?.aborted) throw fail('CANCELLED');

    session.browsing.pendingBrowse?.finish?.();
    let finishPending;
    const superseded = new Promise(resolve => { finishPending = resolve; });
    const token = { staged: true, finish: finishPending };
    session.browsing.pendingBrowse = token;
    if (signal) {
      if (signal.aborted) finishPending();
      else signal.addEventListener('abort', finishPending, { once: true });
    }
    const admitted = () => runtime.isActive(session, 'pendingBrowse', token) && !signal?.aborted;
    const raceSuperseded = work => {
      Promise.resolve(work).catch(() => {});
      return Promise.race([work, superseded.then(() => { throw fail('CANCELLED'); })]);
    };

    try {
      if (sourceId.startsWith('meta:')) {
        let metaRow = session.metadata.sources.find(r => r.id === sourceId);
        if (!metaRow) {
          const displayIdentity = session.entry.displayIdentity;
          requireValue(displayIdentity?.kind === 'metadata' && displayIdentity.sourceId === sourceId, 'NOT_FOUND');
          displayIdentity.state = 'loading';
          displayIdentity.error = null;
          runtime.publish(session);
          try {
            const fresh = await raceSuperseded(data.targetMetadataEntry(
              { kind: displayIdentity.metadataKind, metadataProvider: displayIdentity.provider, metadataId: displayIdentity.metadataId },
              { rules: session.candidates.rules, canSchedule: admitted, refresh: true },
            ));
            if (!admitted()) throw fail('CANCELLED');
            requireValue(fresh?.value, 'NOT_FOUND');
            metaRow = metadata.installMetadataRow(
              session,
              displayIdentity.provider,
              displayIdentity.metadataKind,
              displayIdentity.metadataId,
              fresh.value,
              displayIdentity.provider === 'tmdb' ? fresh.value.seasons : fresh.value.doubanSeasons,
            );
            metadata.acceptMetadataCache(session, metaRow.id, fresh);
            displayIdentity.state = 'ready';
            displayIdentity.error = null;
          } catch (error) {
            if (!cancelled(error) && session.entry.displayIdentity === displayIdentity) {
              const code = codeOf(error);
              displayIdentity.state = 'failed';
              displayIdentity.error = code;
              if (session.browsing.sourceId === sourceId) {
                session.browsing = { ...session.browsing, loading: false, refreshing: false, error: code };
              }
              runtime.publish(session);
            }
            throw error;
          }
        }
        const display = session.metadata.views.get(metaRow.id)?.display ?? metadata.metadataDisplay(session, metaRow);
        const seasons = (display?.doubanSeasons ?? display?.seasons ?? [])
          .map(s => s.season_number ?? s.season)
          .filter(n => Number.isSafeInteger(n) && n > 0)
          .sort((a, b) => a - b);
        const nextSeason = seasons.length === 0
          ? null
          : (season ?? (seasons.includes(session.browsing.season) ? session.browsing.season : seasons[0]));
        const metaView = session.metadata.views.get(metaRow.id);
        if (metaRow.kind === 'tv' && nextSeason !== null && !metaView?.loadedSeasons.has(nextSeason)) {
          await raceSuperseded(metadata.ensureSeasonLoaded(session, metaRow, nextSeason, { canSchedule: admitted }));
        }
        if (!admitted()) throw fail('CANCELLED');
        const previousSourceId = session.browsing.sourceId;
        endBrowse(session);
        if (session.playback.playIntent.sourceFilter && metaRow.id !== previousSourceId) {
          delete session.playback.playIntent.sourceFilter;
        }
        session.browsing = {
          ...session.browsing,
          sourceId: metaRow.id,
          lineId: null,
          season: nextSeason,
          loading: false,
          refreshing: false,
          error: null,
          userBrowsedSource: true,
        };
        settlePendingHydrateOnManualSwitch(session);
        runtime.publish(session);
        return;
      }

      if (sourceId === 'smart') {
        requireValue(hasSmartList(session), 'NOT_FOUND');
        const resolvedSeason = await raceSuperseded(ensureSmartListSeasonPopulated(session, null, token, {
          initialSeason: season ?? session.browsing.season,
          commitSeason: false,
          canSchedule: admitted,
        }));
        if (!admitted()) throw fail('CANCELLED');
        const { orderedSeasons, seasonEpisodes } = smartListSeasons(session);
        const populatedSeason = (seasonEpisodes.get(resolvedSeason)?.size
          ? resolvedSeason
          : orderedSeasons.find(s => seasonEpisodes.get(s)?.size)) ?? null;
        if (populatedSeason === null) throw fail('EMPTY_DIRECTORY');
        if (!admitted()) throw fail('CANCELLED');
        const previousSourceId = session.browsing.sourceId;
        endBrowse(session);
        if (session.playback.playIntent.sourceFilter && previousSourceId !== 'smart') {
          delete session.playback.playIntent.sourceFilter;
        }
        session.browsing = {
          ...session.browsing,
          sourceId: 'smart',
          lineId: null,
          season: populatedSeason,
          loading: false,
          refreshing: false,
          error: null,
          userBrowsedSource: true,
        };
        settlePendingHydrateOnManualSwitch(session);
        runtime.publish(session);
        return;
      }

      const result = session.candidates.results.find(r => r.id === sourceId);
      requireValue(result && visibleResult(session, result), 'NOT_FOUND');
      const isManual = result.source.engine === 'pan';
      const resultAdmitted = () => admitted() && session.candidates.results.includes(result) && visibleResult(session, result);

      let detail = await raceSuperseded(ensureResultDetail(session, result, {
        refresh: false,
        signal,
        canSchedule: resultAdmitted,
      }));
      if (!resultAdmitted()) throw fail('CANCELLED');

      let line;
      if (lineId !== undefined && lineId !== null) {
        line = detail.lines.find(l => String(l.id) === String(lineId));
        requireValue(line, 'NOT_FOUND');
      } else {
        line = detail.lines.find(l => Array.isArray(l.episodes) && l.episodes.length > 0);
        if (!line) throw fail('EMPTY_DIRECTORY');
      }

      if (lineHasUnexpandedShare(line, isManual)) {
        const baseLine = result.baseDetail?.lines.find(l => String(l.id) === String(line.id)) ?? line;
        const expanded = await raceSuperseded(data.expand(result.source, baseLine, {
          signal,
          canSchedule: resultAdmitted,
        }));
        if (!resultAdmitted()) throw fail('CANCELLED');
        const lineIdx = detail.lines.findIndex(l => String(l.id) === String(line.id));
        if (lineIdx >= 0) detail = replaceLine(result, detail, lineIdx, expanded);
        line = detail.lines.find(l => String(l.id) === String(line.id)) ?? expanded;
      }

      await raceSuperseded(candidates.ensureRecognized(session, result, 'session', { canSchedule: resultAdmitted }));
      if (!resultAdmitted()) throw fail('CANCELLED');

      const playableCount = (line.episodes ?? []).filter(ep =>
        !isUnexpandedShareEpisode(ep, { isManual, lineExpanded: Boolean(line.expanded) })).length;
      if (playableCount <= 0) throw fail('EMPTY_DIRECTORY');
      if (!resultAdmitted()) throw fail('CANCELLED');

      const previousSourceId = session.browsing.sourceId;
      endBrowse(session);
      if (session.playback.playIntent.sourceFilter && result.id !== previousSourceId) {
        delete session.playback.playIntent.sourceFilter;
      }
      if (!result.loadingOwner) {
        result.state = 'ready';
        result.error = null;
      }
      session.browsing = {
        ...session.browsing,
        sourceId: result.id,
        lineId: line.id,
        ...(season !== undefined && season !== null ? { season } : {}),
        loading: false,
        refreshing: false,
        error: null,
        userBrowsedSource: true,
      };
      settlePendingHydrateOnManualSwitch(session);
      runtime.publish(session);
    } finally {
      signal?.removeEventListener('abort', finishPending);
      if (session.browsing.pendingBrowse === token) session.browsing.pendingBrowse = null;
      delete token.onRecognized;
      delete token.finish;
    }
  }

  async function handoffEmptyDirectory(session) {
    if (session.browsing.userBrowsedSource || session.candidates.noSources) return false;
    if (session.browsing.sourceId || session.entry.displayIdentity) return false;
    if (hasSmartList(session)) {
      session.entry.displayIdentity = {
        kind: 'smart',
        sourceId: 'smart',
        state: 'ready',
        error: null,
      };
      await selectSource(session, 'smart');
      return true;
    }
    const site = initialSite(session, visibleResults(session).filter(item => !item.attachedDisplayOnly));
    if (site) {
      session.entry.displayIdentity = {
        kind: 'site',
        sourceId: site.result.id,
        state: 'ready',
        error: null,
      };
      await selectSource(session, site.result.id, { lineId: site.line?.id });
      return true;
    }
    return false;
  }

  async function loadConcreteDirectory(session, result, lineId, { token, refresh = false, season } = {}) {
    const ownsBrowse = () => runtime.isActive(session, 'browsing', token);
    const admitted = () => ownsBrowse() && session.candidates.results.includes(result) && visibleResult(session, result);
    if (!ownsBrowse()) return;
    requireValue(admitted(), 'NOT_FOUND');
    token.result = result;
    const isManual = result.source.engine === 'pan';
    const pickLine = detail => lineId !== undefined && lineId !== null
      ? detail.lines.find(l => String(l.id) === String(lineId))
      : (detail.lines.find(l => String(l.id) === String(session.browsing.lineId)) ?? detail.lines[0]);
    if (!refresh && result.detail && candidates.hasValidRecognitionCache(session, result)) {
      const line = pickLine(result.detail);
      if (line && !lineHasUnexpandedShare(line, isManual) &&
          (result.source.engine !== 'pan' || runtime.currentManual(session, result)?.share)) {
        if (!result.loadingOwner) {
          result.state = 'ready';
          result.error = null;
        }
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
      if (isManual) {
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

      if (line && (refresh || lineHasUnexpandedShare(line, isManual))) {
        const baseLine = result.baseDetail?.lines.find(l => l.id === line.id) ?? line;
        const expanded = await data.expand(result.source, baseLine, { canSchedule: admitted, refresh });
        if (!admitted()) return;
        detail = replaceLine(result, detail, detail.lines.findIndex(l => l.id === line.id), expanded);
        line = detail.lines.find(l => l.id === line.id);
      }
      await candidates.ensureRecognized(session, result, 'session', { canSchedule: admitted });
      if (!admitted()) return;

      if (isManual) {
        result.state = 'ready';
        result.error = null;
      }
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
    } finally {
      if (ownsBrowse()) runtime.publish(session);
    }
  }

  async function startBrowse(session, preferredSmartResultId, read) {
    endBrowse(session);
    const token = { preferredSmartResultId };
    const finished = new Promise(resolve => { token.finish = resolve; });
    session.browsing.activeBrowse = token;
    session.browsing.error = null;
    // A new owner or a lost source ends the caller's wait, not its in-flight I/O.
    try {
      await Promise.race([runtime.tracked(read(token)), finished]);
      return runtime.isActive(session, 'browsing', token);
    } finally {
      delete token.finish;
    }
  }

  function selectSource(session, sourceId, options = {}) {
    return startBrowse(session, options.preferredSmartResultId, token => readSource(session, sourceId, token, options));
  }

  async function readSource(session, sourceId, token, { lineId, season, refresh = false, preferredSmartResultId = null }) {
    const admitted = () => runtime.isActive(session, 'browsing', token);

    if (typeof sourceId === 'string' && sourceId.startsWith('meta:')) {
      let metaRow = session.metadata.sources.find(r => r.id === sourceId);
      if (!metaRow) {
        const displayIdentity = session.entry.displayIdentity;
        requireValue(displayIdentity?.kind === 'metadata' && displayIdentity.sourceId === sourceId, 'NOT_FOUND');
        displayIdentity.state = 'loading';
        displayIdentity.error = null;
        session.browsing = {
          ...session.browsing,
          sourceId,
          lineId: null,
          ...(season !== undefined ? { season } : {}),
          loading: true,
          refreshing: false,
          error: null,
        };
        runtime.publish(session);
        try {
          const fresh = await data.targetMetadataEntry(
            { kind: displayIdentity.metadataKind, metadataProvider: displayIdentity.provider, metadataId: displayIdentity.metadataId },
            { rules: session.candidates.rules, canSchedule: admitted, refresh: true },
          );
          if (!admitted()) return;
          requireValue(fresh?.value, 'NOT_FOUND');
          metaRow = metadata.installMetadataRow(
            session,
            displayIdentity.provider,
            displayIdentity.metadataKind,
            displayIdentity.metadataId,
            fresh.value,
            displayIdentity.provider === 'tmdb' ? fresh.value.seasons : fresh.value.doubanSeasons,
          );
          metadata.acceptMetadataCache(session, metaRow.id, fresh);
          displayIdentity.state = 'ready';
          displayIdentity.error = null;
          if (!session.playback.userSelected && !session.playback.current &&
              !session.playback.activeResolution && !session.playback.affinity &&
              !session.playback.playIntent?.sourceFilter) {
            metadata.initializePlayIntentFromMetadata(session, session.entry.initialHistory);
          }
          const display = session.metadata.views.get(metaRow.id)?.display ?? metadata.metadataDisplay(session, metaRow);
          const seasons = (display?.doubanSeasons ?? display?.seasons ?? [])
            .map(s => s.season_number ?? s.season)
            .filter(n => Number.isSafeInteger(n) && n > 0)
            .sort((a, b) => a - b);
          const nextSeason = seasons.length === 0
            ? null
            : (season ?? (seasons.includes(session.browsing.season) ? session.browsing.season : seasons[0]));
          if (metaRow.kind === 'tv' && nextSeason !== null) {
            await metadata.ensureSeasonLoaded(session, metaRow, nextSeason, { canSchedule: admitted, refresh: true });
          }
          if (!admitted()) return;
          session.browsing = {
            ...session.browsing,
            sourceId: metaRow.id,
            lineId: null,
            season: nextSeason,
            loading: false,
            refreshing: false,
            error: null,
          };
        } catch (error) {
          if (!admitted()) return;
          const code = codeOf(error);
          if (session.entry.displayIdentity === displayIdentity &&
              !session.metadata.sources.some(r => r.id === sourceId)) {
            displayIdentity.state = 'failed';
            displayIdentity.error = code;
          }
          session.browsing = { ...session.browsing, loading: false, refreshing: false, error: code };
        }
        runtime.publish(session);
        return;
      }
      const display = session.metadata.views.get(metaRow.id)?.display ?? metadata.metadataDisplay(session, metaRow);
      const seasons = (display?.doubanSeasons ?? display?.seasons ?? [])
        .map(s => s.season_number ?? s.season)
        .filter(n => Number.isSafeInteger(n) && n > 0)
        .sort((a, b) => a - b);
      const nextSeason = seasons.length === 0
        ? null
        : (season ?? (seasons.includes(session.browsing.season) ? session.browsing.season : seasons[0]));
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
          if (fresh?.value) {
            const updated = metadata.installMetadataRow(
              session,
              metaRow.provider,
              metaRow.kind,
              metaRow.metadataId,
              fresh.value,
              metaRow.provider === 'tmdb' ? fresh.value.seasons : fresh.value.doubanSeasons,
            );
            metadata.acceptMetadataCache(session, updated.id, fresh);
          }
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
      if (!refresh && hasSmartList(session)) {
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
      if (!admitted()) return;
      try {
        await ensureSmartListSeasonPopulated(session, preferredSmartResultId, token);
        if (admitted()) selectPopulatedDirectory(session);
        if (!admitted()) return;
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
    await loadConcreteDirectory(session, result, lineId, { token, refresh, season });
  }

  function buildDirectorySnapshot(session, selectedId = session.browsing.sourceId) {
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
          .filter(c => {
            if (c.eligible === false) return false;
            const lineExpanded = Boolean(resultOf(c)?.detail?.lines.find(l => String(l.id) === String(c.lineId))?.expanded);
            return !isUnexpandedShareEpisode(c, { isManual: c.source?.engine === 'pan', lineExpanded });
          })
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
        mode: !rawSeasons.length && !items.length && !session.browsing.loading ? 'empty' : 'episodes',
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
      (candidates.hasValidRecognitionCache(session, result) ? result.recognitionCache.candidates : [])
        .filter(c => c.lineId === line.id && !c.variant)
        .map(c => [c.episodeId, c]),
    );
    const isManual = result.source.engine === 'pan';
    const rawFiles = line.episodes.filter(item =>
      !isUnexpandedShareEpisode(item, { isManual, lineExpanded: Boolean(line.expanded) }));
    const seasonSet = new Set();
    for (const ep of rawFiles) {
      const cand = recognizedByEpId.get(ep.id);
      if (cand?.season > 0 && cand?.episode > 0 && !cand.implicitSeason) seasonSet.add(cand.season);
    }
    if (session.identity.kind === 'movie') seasonSet.clear();
    else if (!seasonSet.size && rawFiles.length && result.seasonHint >= 2) seasonSet.add(result.seasonHint);
    const orderedSeasons = [...seasonSet].sort((a, b) => a - b);
    const selectedSeason = orderedSeasons.length > 1
      ? (orderedSeasons.includes(session.browsing.season) ? session.browsing.season : orderedSeasons[0])
      : orderedSeasons.length === 1 && orderedSeasons[0] >= 2 ? orderedSeasons[0] : null;

    const filteredFiles = orderedSeasons.length > 1 && selectedSeason !== null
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
        : orderedSeasons.length === 1 && orderedSeasons[0] >= 2
          ? [{ season: orderedSeasons[0], label: `第${orderedSeasons[0]}季`, episodeCount: rawFiles.length }] : [],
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
    visibleResults,
    initialSite,
    endBrowse,
    reconcileSource,
    hasSmartList,
    smartListSeasons,
    canLoadMoreSources,
    loadMoreSmartEpisodes,
    selectSource,
    inspectSource,
    switchSource,
    handoffEmptyDirectory,
    metadataDirectory,
    selectMetadataDirectory,
    buildDirectorySnapshot,
    isMultiSeasonSession: metadata.isMultiSeasonSession,
  };
}
