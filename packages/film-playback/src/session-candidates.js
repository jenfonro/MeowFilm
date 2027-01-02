import { isDeepStrictEqual } from 'node:util';
import { isCandidateAllowed, isItemBlocked, isLineBlocked } from './policy.js';
import { contentResults, matchesResults, normalizeDetail, recognizeCandidates } from './recognition.js';
import { classifySiteContentKind, parseTrailingNumericSeasonCandidate, resolveConsecutiveNumericSeasonSiblings, createRecognitionRules, providerFamily, qualityKey } from './rules.js';
import { clone, codeOf, identity, isIdentifier, normalizeWorkKey,
  resultDetailId, text } from './identity.js';
import { extractMaxEpisodeFromRemark, lineHasUnexpandedShare, manualIdentity, mergeExpandedLines } from './session-helpers.js';

const PLAYBACK_IO_TIMEOUT_MS = 15_000;

export function createSessionCandidates({ runtime, metadata }) {
  const { data, library, sourceRegistry, debug } = runtime;

  function reconcileDetailContentKind(session, result, baseDetail) {
    if (session.identity.kindExplicit || session.metadata.sources.length || baseDetail?.kind !== 'movie' || result.attachedDisplayOnly) return;
    const otherLoaded = session.candidates.results.filter(row => row !== result && !row.attachedDisplayOnly && row.baseDetail);
    if (otherLoaded.some(row => row.baseDetail.kind && row.baseDetail.kind !== 'movie')) return;
    session.identity.kind = 'movie';
    session.candidates.pendingNumericSiblings.clear();
    result.seasonHint = 0;
    if (!session.playback.current && !session.playback.activeResolution) {
      const intent = session.playback.playIntent;
      session.playback.playIntent = { mode: intent.mode, kind: 'movie', ...(intent.sourceFilter ? { sourceFilter: intent.sourceFilter } : {}) };
    }
  }

  function computeMatchScore(query, rawTitle) {
    const q = normalizeWorkKey(query);
    const t = normalizeWorkKey(rawTitle);
    if (!q || !t) return 0;
    if (t === q) return 1000;
    if (t.startsWith(q)) return 900;
    const idx = t.indexOf(q);
    if (idx >= 0) return 800 + Math.max(0, 60 - idx);
    return 0;
  }

  async function addResults(session, source, items, {
    kind = 'result',
    attachedDisplayOnly = false,
    admitted = () => true,
  } = {}) {
    if (!source || !Array.isArray(items) || !items.length) return false;
    const unchecked = items.filter(raw => kind === 'search' && !attachedDisplayOnly);
    let acceptedSet = null;
    let confirmedById = new Map();
    if (unchecked.length) {
      const target = {
        kind: session.identity.kind === 'movie' ? 'movie' : 'tv',
        title: session.identity.keyword,
        ...(session.metadata.tmdbSlot ? { metadataProvider: 'tmdb', metadataId: String(session.metadata.tmdbSlot.id) } : {}),
      };
      const siblingContext = session.identity.kind === 'movie' ? [] : [
        ...session.candidates.results
          .filter(row => !row.attachedDisplayOnly && row.contentKind !== 'movie' && row.kind !== 'movie' && classifySiteContentKind(row.raw) !== 'movie')
          .map(row => row.rawTitle || row.title),
        ...Array.from(session.candidates.pendingNumericSiblings.get(session.identity.sessionKey)?.values() ?? [], entry => entry.rawTitle),
      ];
      const matching = await contentResults(unchecked, { target, rules: session.candidates.rules, siblingContext });
      if (runtime.isClosed() || session.playback.released || !admitted()) return false;
      const pendingBySession = session.candidates.pendingNumericSiblings.get(session.identity.sessionKey) ?? new Map();
      const existingNonMovie = session.identity.kind === 'movie' ? [] : session.candidates.results
        .filter(row => !row.attachedDisplayOnly && row.contentKind !== 'movie' && row.kind !== 'movie' && classifySiteContentKind(row.raw) !== 'movie');

      if (session.identity.kind !== 'movie') {
        const movieDenied = new Set();
        for (let index = 0; index < unchecked.length; index++) {
          const raw = unchecked[index];
          const rawTitle = text(raw.rawTitle ?? raw.vod_name ?? raw.title ?? raw.name);
          const numeric = parseTrailingNumericSeasonCandidate(rawTitle);
          if (numeric?.baseKey === session.identity.sessionKey && classifySiteContentKind(raw) === 'movie') {
            session.candidates.pendingNumericSiblings.delete(session.identity.sessionKey);
            pendingBySession.clear();
            movieDenied.add(numeric.baseKey);
            continue;
          }
          if (!numeric || numeric.baseKey !== session.identity.sessionKey || movieDenied.has(numeric.baseKey) || matching[index]) continue;
          const detailId = resultDetailId(raw);
          if (!isIdentifier(detailId)) continue;
          const resultId = identity(source.key, detailId);
          pendingBySession.set(resultId, { id: resultId, source: { ...source, detailId, rawTitle, remark: text(raw.textBadge ?? raw.vod_remarks ?? raw.remark) }, raw: clone(raw.raw ?? raw), rawTitle,
            remark: text(raw.textBadge ?? raw.vod_remarks ?? raw.remark), score: Number(raw.score) || computeMatchScore(session.identity.keyword, rawTitle) });
        }
        const otherPendingCount = [...session.candidates.pendingNumericSiblings.entries()]
          .filter(([key]) => key !== session.identity.sessionKey).reduce((count, [, map]) => count + map.size, 0);
        while (otherPendingCount + pendingBySession.size > 64) {
          const firstKey = [...pendingBySession.keys()][0];
          if (firstKey === undefined) break;
          pendingBySession.delete(firstKey);
        }
        if (pendingBySession.size) session.candidates.pendingNumericSiblings.set(session.identity.sessionKey, pendingBySession);

        const incoming = unchecked.map(raw => ({ ...raw, rawTitle: text(raw.rawTitle ?? raw.vod_name ?? raw.title ?? raw.name) }));
        const pendingEntries = [...pendingBySession.values()];
        const combined = [...existingNonMovie, ...pendingEntries, ...incoming];
        const siblings = resolveConsecutiveNumericSeasonSiblings(combined);
        const incomingStart = existingNonMovie.length + pendingEntries.length;
        for (let index = 0; index < incoming.length; index++) {
          const confirmed = siblings.get(incomingStart + index);
          if (confirmed?.baseKey === session.identity.sessionKey) confirmedById.set(unchecked[index], confirmed);
        }
        for (let index = 0; index < existingNonMovie.length; index++) {
          const confirmed = siblings.get(index);
          if (!confirmed || confirmed.baseKey !== session.identity.sessionKey) continue;
          const existing = existingNonMovie[index];
          if (existing.seasonHint !== confirmed.season) {
            existing.seasonHint = confirmed.season;
            existing.smartMatchCache = null;
          }
        }
        for (let index = existingNonMovie.length; index < incomingStart; index++) {
          const confirmed = siblings.get(index);
          if (!confirmed || confirmed.baseKey !== session.identity.sessionKey) continue;
          const entry = pendingEntries[index - existingNonMovie.length];
          if (!runtime.currentSource(session, entry.source) || session.candidates.resultKeys.has(entry.id)) continue;
          const staged = session.candidates.pendingNumericSiblings.get(session.identity.sessionKey);
          staged?.delete(entry.id);
          if (!staged?.size) session.candidates.pendingNumericSiblings.delete(session.identity.sessionKey);
          session.candidates.resultKeys.add(entry.id);
          session.candidates.results.push({
            id: entry.id, source: entry.source, title: entry.rawTitle, rawTitle: entry.rawTitle, remark: entry.remark,
            raw: entry.raw, seasonHint: confirmed.season, remarkMaxEpisode: extractMaxEpisodeFromRemark(entry.remark),
            matchScore: entry.score, attachedDisplayOnly: false, state: 'idle', error: null,
          });
        }
      }
      acceptedSet = new Set(unchecked.filter((raw, index) => matching[index] || confirmedById.has(raw)));
    }

    const hints = new Map();
    if (session.identity.kind !== 'movie' && kind !== 'hydrate') {
      const pending = items.filter(row => !(row.seasonHint > 0) && (!acceptedSet || acceptedSet.has(row)));
      if (pending.length) {
        const seasons = await createRecognitionRules(session.candidates.rules).batch(pending.map(row => ({
          kind: 'season', record: {
            rawTitle: text(row.rawTitle ?? row.vod_name ?? row.title ?? row.name) || session.identity.fallbackTitle,
            vod_remarks: text(row.textBadge ?? row.vod_remarks ?? row.remark),
          },
        })));
        pending.forEach((row, index) => hints.set(row, seasons[index]));
      }
    }
    for (const raw of items) {
      const detailId = resultDetailId(raw);
      if (!isIdentifier(detailId)) continue;
      if (kind === 'search') session.candidates.search.get(source.key)?.seen.add(detailId);
      if (acceptedSet && !acceptedSet.has(raw)) continue;

      const id = identity(source.key, detailId);
      const rawTitle = text(raw.rawTitle ?? raw.vod_name ?? raw.title ?? raw.name) || session.identity.fallbackTitle;
      const remark = text(raw.textBadge ?? raw.vod_remarks ?? raw.remark);
      const seasonHint = raw.seasonHint > 0 ? raw.seasonHint : hints.get(raw) ?? confirmedById.get(raw)?.season;
      if (runtime.isClosed() || session.playback.released || !admitted()) return false;

      if (session.candidates.resultKeys.has(id)) {
        const existing = session.candidates.results.find(item => item.id === id);
        if (existing) {
          if (!attachedDisplayOnly) existing.attachedDisplayOnly = false;
          if (kind === 'result' && raw.sourceKind === 'site' && (!attachedDisplayOnly || existing.attachedDisplayOnly)) {
            existing.title = existing.rawTitle = existing.source.rawTitle = rawTitle;
            existing.remark = existing.source.remark = remark;
            existing.remarkMaxEpisode = extractMaxEpisodeFromRemark(`${remark} ${rawTitle}`);
            existing.raw = clone(raw.raw);
            existing.smartMatchCache = null;
            if (seasonHint) existing.seasonHint = seasonHint;
            continue;
          }
          if (rawTitle && !existing.rawTitle) existing.rawTitle = rawTitle;
          if (remark && !existing.remark) {
            existing.remark = remark;
            existing.remarkMaxEpisode = extractMaxEpisodeFromRemark(remark);
          }
          if (seasonHint && !existing.seasonHint) existing.seasonHint = seasonHint;
        }
        continue;
      }

      session.candidates.resultKeys.add(id);
      session.candidates.results.push({
        id,
        source: { ...source, detailId, rawTitle, remark },
        title: rawTitle,
        rawTitle,
        remark,
        raw: clone(raw.raw ?? raw),
        seasonHint: seasonHint ?? 0,
        remarkMaxEpisode: extractMaxEpisodeFromRemark(`${remark} ${rawTitle}`),
        matchScore: Number.isFinite(raw.score) ? raw.score : computeMatchScore(session.identity.keyword, rawTitle),
        attachedDisplayOnly,
        state: 'idle',
        error: null,
      });
    }
    return true;
  }

  function recognitionCacheInput(session, result, interceptionRev) {
    const manual = result.manualId ? runtime.currentManual(session, result) : null;
    const manualKey = manual ? manualIdentity(manual) : '';
    const effectiveManualSeason = manual?.seasonHint ?? result.source.manualSeasonHint;
    const titleSeasonHint = result.seasonHint > 0 ? result.seasonHint : undefined;
    const panInfo = sourceRegistry.panMappingsInfo();
    return {
      manual, manualKey, effectiveManualSeason, titleSeasonHint, panMappings: panInfo.mappings,
      sig: {
        linesRef: result.detail?.lines,
        rulesRev: session.candidates.rules.revision,
        kind: session.identity.kind,
        metadataRef: metadata.playbackMetadata(session),
        baselineRef: metadata.baselineMetadata(session),
        panRev: panInfo.revision,
        interceptionRev,
        manualKey,
        manualSeason: effectiveManualSeason,
        titleSeasonHint,
      },
    };
  }

  function matchesRecognitionCache(prev, sig) {
    return Boolean(prev &&
      prev.linesRef === sig.linesRef &&
      prev.rulesRev === sig.rulesRev &&
      prev.kind === sig.kind &&
      prev.metadataRef === sig.metadataRef &&
      prev.baselineRef === sig.baselineRef &&
      prev.panRev === sig.panRev &&
      prev.interceptionRev === sig.interceptionRev &&
      prev.manualKey === sig.manualKey &&
      prev.manualSeason === sig.manualSeason &&
      prev.titleSeasonHint === sig.titleSeasonHint);
  }

  /** Synchronous recognition-cache validity check for zero-await browse fast paths. */
  function hasValidRecognitionCache(session, result) {
    if (!result?.detail || !result.recognitionCache) return false;
    if (runtime.isClosed() || session.playback.released || !runtime.currentSource(session, result.source)) return false;
    return matchesRecognitionCache(result.recognitionCache,
      recognitionCacheInput(session, result, data.cachedInterceptionRevision()).sig);
  }

  /**
   * Single-pass recognition cache shared by directory browsing, `智能列表`, and smart playback.
   */
  async function ensureRecognized(session, result, lifetime = 'session', { canSchedule } = {}) {
    if ((canSchedule && !canSchedule()) || !result?.detail || runtime.isClosed() || session.playback.released || !runtime.currentSource(session, result.source)) {
      return [];
    }
    const detail = result.detail;
    const linesRef = detail.lines;
    const current = () => !runtime.isClosed() && !session.playback.released &&
      result.detail?.lines === linesRef && (!canSchedule || canSchedule()) &&
      session.candidates.results.includes(result) && runtime.currentSource(session, result.source);
    const interceptionInfo = await data.interceptionSettings();
    if (!current()) return [];
    const { manual, manualKey, effectiveManualSeason, titleSeasonHint, panMappings, sig: cacheSig } =
      recognitionCacheInput(session, result, interceptionInfo.revision);
    const prev = result.recognitionCache;
    if (matchesRecognitionCache(prev, cacheSig)) return prev.candidates;

    const source = { ...result.source };
    if (effectiveManualSeason !== undefined) source.manualSeasonHint = effectiveManualSeason;
    else delete source.manualSeasonHint;

    const baseCandidates = (await recognizeCandidates(detail, {
        kind: session.identity.kind,
        source,
        metadata: cacheSig.metadataRef,
        baselineMetadata: cacheSig.baselineRef,
        rules: session.candidates.rules,
      panMappings,
        panSettings: interceptionInfo,
        titleSeasonHint,
        rawTitle: result.rawTitle || result.title,
        completeDirectory: true,
      }))
      .map(cand => manual ? { ...cand, manualId: manual.id, manualIdentity: manualKey } : cand);

    if (!current()) return [];
    if (result.recognitionCache !== prev) {
      return hasValidRecognitionCache(session, result) ? result.recognitionCache.candidates : [];
    }
    if (!matchesRecognitionCache(cacheSig,
      recognitionCacheInput(session, result, data.cachedInterceptionRevision()).sig)) return [];

    const frozen = Object.freeze(baseCandidates.map(c => Object.freeze({ ...c })));
    // Update session.candidates in place for this result without wiping other results!
    for (const [id, cand] of session.candidates.items) {
      if (cand.source.key === result.source.key && cand.detailId === result.source.detailId) {
        session.candidates.items.delete(id);
      }
    }
    for (const cand of frozen) session.candidates.items.set(cand.id, cand);

    result.recognitionCache = { ...cacheSig, candidates: frozen };
    runtime.recognized(session);
    debug?.emit({
      level: 'debug', cat: 'film-playback', sub: 'film.playback', event: 'playback.candidates.recognized',
      data: { sessionId: session.identity.id, sourceKey: result.source.key, detailId: result.source.detailId, count: frozen.length },
    });
    return frozen;
  }

  function candidateMatchesSeason(session, candidate, targetSeason) {
    if (candidate.implicitSeason) return false;
    if (candidate.season === targetSeason && candidate.episode > 0) return true;
    if (candidate.globalEpisode === undefined) return false;
    const metadataValue = metadata.playbackMetadata(session);
    if (!metadataValue) return false;
    return metadata.episodeProjection(session, metadataValue).map.some(row =>
      row.globalEpisode === candidate.globalEpisode && row.season === targetSeason);
  }

  function smartResultEligible(session, result, targetSeason) {
    if (!result || result.attachedDisplayOnly) return false;
    const blocks = library.read().blocks;
    if (isItemBlocked(blocks, session.identity.targetId, result.source.key, result.source.detailId)) return false;
    if (result.manualId) return Boolean(runtime.currentManual(session, result));
    if (result.linkedHistory) return true;
    // If the site card explicitly specifies a different season (e.g. 第2季 when playing 第1季), skip in smart match!
    if (session.identity.kind === 'tv' && targetSeason > 0 && result.seasonHint > 0 && result.seasonHint !== targetSeason) {
      const metadataValue = metadata.playbackMetadata(session);
      const seasons = metadataValue?.doubanSeasons ?? metadataValue?.seasons ?? [];
      if (!metadataValue || seasons.filter(s => (s.season_number ?? s.season) > 0).length !== 1) {
        return false;
      }
    }
    if (metadata.isMultiSeasonSession(session) && targetSeason > 1) {
      const recognized = Boolean(result.detail && result.recognitionCache);
      const pendingShare = Boolean(result.detail?.lines?.some(line => lineHasUnexpandedShare(line, result.source.engine === 'pan')));
      if (recognized && !pendingShare) {
        if (!result.recognitionCache.candidates.some(candidate =>
          candidateMatchesSeason(session, candidate, targetSeason))) return false;
      } else if (result.seasonHint === 0) {
        const hasSeasonSplitCard = session.candidates.results.some(other =>
          other !== result && other.source.key === result.source.key &&
          !other.attachedDisplayOnly && other.seasonHint > 1 &&
          !isItemBlocked(blocks, session.identity.targetId, other.source.key, other.source.detailId));
        if (hasSeasonSplitCard) return false;
      }
    }
    return true;
  }

  async function smartResults(session, rows, targetSeason) {
    const siblingContext = session.identity.kind === 'movie' ? [] : [...new Set(session.candidates.results
      .filter(row => !row.attachedDisplayOnly && row.contentKind !== 'movie' && row.kind !== 'movie' && classifySiteContentKind(row.raw) !== 'movie')
      .map(row => row.rawTitle || row.title).filter(Boolean))];
    const siblingKey = identity([...new Set(siblingContext)].sort());
    const eligible = rows.filter(row => smartResultEligible(session, row, targetSeason));
    const metadataValue = metadata.playbackMetadata(session);
    if (!metadataValue) return eligible;
    const target = { ...metadataValue, kind: session.identity.kind, title: session.identity.keyword,
      ...(targetSeason > 0 ? { season: targetSeason } : {}) };
    const key = identity(session.identity.keyword, session.identity.kind, targetSeason, session.candidates.rules.revision, siblingKey);
    const pending = eligible.filter(row => !row.manualId && !row.linkedHistory && (row.smartMatchCache?.key !== key || row.smartMatchCache.metadata !== metadataValue));
    if (pending.length) {
      const matched = await matchesResults(pending.map(row => row.raw), { target, rules: session.candidates.rules, siblingContext });
      pending.forEach((row, index) => { row.smartMatchCache = { key, metadata: metadataValue, value: matched[index] }; });
    }
    return eligible.filter(row => row.manualId || row.linkedHistory || row.smartMatchCache.value);
  }

  function candidateAllowed(session, candidate, {
    gate = true,
    explicit = false,
    intent = session.playback.playIntent,
    retry = false,
  } = {}) {
    if (!candidate) return false;
    if (!retry && (session.candidates.excluded.has(candidate.id) ||
        candidate.fileIdentity !== undefined && session.candidates.excluded.has(candidate.fileIdentity))) {
      return false;
    }
    if (!runtime.currentSource(session, candidate.source)) return false;

    const result = session.candidates.results.find(r => r.source.key === candidate.source.key &&
      r.source.detailId === (candidate.detailId ?? candidate.source.detailId));
    if (!explicit && result?.attachedDisplayOnly) return false;
    if (candidate.manualId && !runtime.currentManual(session, candidate)) return false;

    if (!explicit) {
      if (intent.sourceFilter) {
        if (!runtime.sourceAllowed(session, candidate.source)) return false;
      } else if (!candidate.manualId && !result?.linkedHistory && !runtime.smartSourceAllowed(session, candidate.source)) {
        return false;
      }
    }

    const blocks = library.read().blocks.filter(row => row?.targetId === session.identity.targetId && !row.errorCode);
    const constraint = explicit ? { action: 'default' } : session.playback.constraint;

    const sourceFilter = explicit
      ? { candidateId: candidate.id }
      : (intent.mode === 'direct' && intent.candidateId ? { candidateId: intent.candidateId } : intent.sourceFilter);
    if (!isCandidateAllowed(candidate, {
      targetId: session.identity.targetId,
      kind: explicit ? 'source' : (intent.kind === 'source' ? 'source' : intent.kind ?? session.identity.kind),
      season: intent.season,
      episode: intent.episode,
      globalEpisode: intent.globalEpisode,
      constraint,
      excluded: retry ? new Set() : session.candidates.excluded,
      blocks,
      sourceFilter,
    })) {
      return false;
    }

    if (session.identity.kind === 'tv' && !explicit) {
      const metadataValue = metadata.playbackMetadata(session);
      if (metadataValue) {
        const projection = metadata.episodeProjection(session, metadataValue);
        const key = `${candidate.season}:${candidate.episode}`;
        if (projection.keys.has(key) && !projection.visibleKeys.has(key)) return false;
      }
    }

    if (!gate || explicit || session.candidates.discoveryComplete) return true;
    if (session.playback.constraint.action === 'pan') {
      return ['8k', '4k', '4k_hdr', '4k_fps'].includes(qualityKey(candidate.quality));
    }
    if (session.playback.constraint.action === 'quality') {
      const currentCand = session.playback.current?.candidate;
      const family = providerFamily(currentCand?.panProvider);
      return !family || providerFamily(candidate.panProvider) === family;
    }
    return true;
  }

  async function loadDetail(session, result, token, forBrowse = false, refresh = false, { canSchedule } = {}) {
    const blocks = library.read().blocks;
    if (!forBrowse && isItemBlocked(blocks, session.identity.targetId, result.source.key, result.source.detailId)) {
      return null;
    }
    const scope = token?.staged ? 'pendingBrowse' : (forBrowse ? 'browsing' : 'playback');
    const admitted = () => runtime.isActive(session, scope, token) &&
      (canSchedule ? canSchedule() : true) && session.candidates.results.includes(result) && runtime.currentSource(session, result.source);
    if (!admitted()) return null;
    const cached = !refresh && result.detail && result.detailEntry;
    // Cached recognition can finish a load of the same entry, not a failed refresh.
    const owner = { entry: cached || null };
    const ownsLoading = () => result.loadingOwner === owner;
    if (!cached || (!result.loadingOwner && !result.error) ||
        (result.state === 'loading' && result.loadingOwner?.entry === cached)) {
      result.loadingOwner = owner;
      if (!cached) {
        result.state = 'loading'; result.error = null; runtime.publish(session);
      }
    }
    try {
      const value = cached || await data.detailEntry(result.source, result.source.detailId, {
        canSchedule: admitted, refresh, ...(forBrowse ? {} : { timeoutMs: PLAYBACK_IO_TIMEOUT_MS }),
      });
      if (!admitted()) return null;
      // Only the latest read can replace existing detail. A still-active first
      // fill can reclaim an abandoned load at installation, never after awaiting
      // recognition: a newer refresh may have started and failed in between.
      if (!cached && (!result.detail || ownsLoading())) {
        if (!result.detail || !isDeepStrictEqual(result.detailEntry?.value, value.value)) {
          result.baseDetail = value.normalized
            ? clone(value.normalized)
            : normalizeDetail(clone(value.value), { source: result.source, panSettings: value.panSettings });
          reconcileDetailContentKind(session, result, result.baseDetail);
          if (!result.detail && !result.loadingOwner) result.loadingOwner = owner;
          result.detail = refresh
            ? { ...result.baseDetail, lines: [...result.baseDetail.lines] }
            : mergeExpandedLines(result.detail, result.baseDetail);
          if (result.baseDetail.rawTitle && !result.rawTitle) result.rawTitle = result.baseDetail.rawTitle;
          if (result.baseDetail.remark && !result.remark) {
            result.remark = result.baseDetail.remark;
            result.remarkMaxEpisode = extractMaxEpisodeFromRemark(`${result.remark} ${result.rawTitle}`);
          }
        }
        result.detailEntry = value;
        owner.entry = value;
      }
      await ensureRecognized(session, result, 'session', { canSchedule: admitted });
      if (!admitted()) return null;
      if (!cached && ownsLoading() && (result.state === 'idle' || result.state === 'error') &&
          result.detailEntry === value && hasValidRecognitionCache(session, result)) {
        result.loadingOwner = null;
        result.state = 'ready'; result.error = null;
        runtime.publish(session);
      }
      return result.detail;
    } catch (error) {
      if (!admitted()) return null;
      const code = codeOf(error);
      if (!forBrowse && (ownsLoading() || !session.playback.selectionError)) {
        session.playback.selectionError = code;
      }
      if (ownsLoading()) {
        result.loadingOwner = null;
        result.state = 'error'; result.error = code;
        runtime.publish(session);
      }
      if (forBrowse) throw error;
      return null;
    } finally {
      if (ownsLoading()) {
        result.loadingOwner = null;
        if (result.state === 'loading') {
          result.state = result.detail ? 'ready' : 'idle';
          result.error = null;
          runtime.publish(session);
        }
      }
    }
  }

  async function searchPage(session, source, { canSchedule, maxPages } = {}) {
    if (!source || source.enabled === false || source.searchable === false) return false;
    const state = session.candidates.search.get(source.key);
    if (!state || state.completed || (maxPages !== undefined && state.page >= maxPages)) return false;
    if (state.work) return state.work;
    const admitted = () => !runtime.isClosed() && !session.playback.released &&
      (canSchedule ? canSchedule() : true) && session.candidates.search.get(source.key) === state && runtime.currentSource(session, source);
    const work = (async () => {
      state.loading = true; state.error = null; runtime.publish(session);
      try {
        const page = await data.search(source, session.identity.keyword, state.page + 1,
          { canSchedule: admitted });
        if (!admitted()) return false;
        const alreadyConfirmed = page.page <= state.page;
        const hasNewRaw = page.items.some(raw => {
          const id = resultDetailId(raw);
          return isIdentifier(id) && !state.seen.has(id);
        });
        const added = await addResults(session, source, page.items, { kind: 'search', admitted });
        if (!admitted()) return false;
        if (!alreadyConfirmed) {
          state.page = page.page;
          state.completed ||= !page.hasMore || (!page.explicitPageCount && !hasNewRaw);
          state.error = null;
        }
        return true;
      } catch (error) {
        if (admitted()) {
          const code = codeOf(error);
          if (code === 'UNSUPPORTED_OPERATION' || code === 'CAPABILITY_UNAVAILABLE') {
            state.completed = true;
            state.error = null;
          } else {
            state.error = code;
          }
        }
        return false;
      } finally {
        state.loading = false; delete state.work;
        if (admitted()) runtime.publish(session);
      }
    })();
    state.work = work;
    return work;
  }

  /**
   * Pre-sorts candidate site results before fetching detail (aligned with playback.go:smartBuildCandidates).
   */
  function sortResultsForSmartSearch(session, results, targetSeason, targetEpisode) {
    const queryKey = normalizeWorkKey(session.identity.keyword);
    const multiSeason = metadata.isMultiSeasonSession(session);
    return [...results].sort((a, b) => {
      // 1. Cached ready detail first, error cooldown last
      const aReady = a.detail && a.state !== 'error' ? 1 : 0;
      const bReady = b.detail && b.state !== 'error' ? 1 : 0;
      if (aReady !== bReady) return bReady - aReady;
      const aFailed = a.state === 'error' ? 1 : 0;
      const bFailed = b.state === 'error' ? 1 : 0;
      if (aFailed !== bFailed) return aFailed - bFailed;

      // 2. Season hint alignment when multi-season
      if (session.identity.kind === 'tv' && targetSeason > 0 && multiSeason) {
        const sRank = item => targetSeason === 1
          ? item.seasonHint === 1 ? 3 : item.seasonHint === 0 ? 2 : 0
          : item.seasonHint === targetSeason ? 2 : item.seasonHint === 0 ? 1 : 0;
        if (sRank(a) !== sRank(b)) return sRank(b) - sRank(a);
      }

      // 3. Update progress badge >= requested episode
      if (session.identity.kind === 'tv' && targetEpisode > 0) {
        const epOk = item => item.remarkMaxEpisode === 0 || item.remarkMaxEpisode >= targetEpisode ? 1 : 0;
        if (epOk(a) !== epOk(b)) return epOk(b) - epOk(a);
      }

      // 4. Exact canonical key match > matchScore > configured site order
      const aExact = normalizeWorkKey(a.rawTitle || a.title) === queryKey ? 1 : 0;
      const bExact = normalizeWorkKey(b.rawTitle || b.title) === queryKey ? 1 : 0;
      if (aExact !== bExact) return bExact - aExact;
      if ((a.matchScore ?? 0) !== (b.matchScore ?? 0)) return (b.matchScore ?? 0) - (a.matchScore ?? 0);
      return (a.source.order ?? 999999) - (b.source.order ?? 999999);
    });
  }

  return {
    addResults,
    reconcileDetailContentKind,
    ensureRecognized,
    hasValidRecognitionCache,
    smartResults,
    candidateAllowed,
    loadDetail,
    searchPage,
    sortResultsForSmartSearch,
    isLineBlocked: (session, sourceKey, detailId, lineId) =>
      isLineBlocked(library.read().blocks, session.identity.targetId, sourceKey, detailId, lineId),
  };
}
