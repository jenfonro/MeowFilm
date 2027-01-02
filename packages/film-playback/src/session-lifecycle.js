import { randomUUID } from 'node:crypto';
import { createRecognitionRules, providerFamily } from './rules.js';
import { codeOf, fields, identity, isIdentifier, normalizeWorkKey, object,
  requireValue, text, workTargetId } from './identity.js';
import { parseStandardSeasonTitle } from './rules.js';
import { cancelled, createSessionRecord, historyPosition, metadataIdentity, parseMetadataSourceId, raceBudget } from './session-helpers.js';
import { isItemBlocked } from './policy.js';

export function createSessionLifecycle({ runtime, metadata, candidates, browsing, selection, snapshot }) {
  const { data, library, rules, sourceRegistry, sessions, sessionsByKey, debug } = runtime;
  const releases = new WeakMap();
  const WARM_SESSION_IDLE_MS = 30 * 60_000;
  const WARM_SESSION_LIMIT = 24;
  const FILM_SYNC_INTERVAL_MS = 60_000;

  function cancelSyncTimer(session) {
    if (session.playback.syncTimer) {
      clearTimeout(session.playback.syncTimer);
      session.playback.syncTimer = null;
    }
    session.playback.syncCycleEndMs = 0;
    session.playback.pendingPauseFinalSync = false;
  }

  function scheduleSyncTimer(session) {
    if (session.playback.syncTimer) return session.playback.syncCycleEndMs;
    const targetId = session.identity.targetId;
    const endMs = Date.now() + FILM_SYNC_INTERVAL_MS;
    session.playback.syncCycleEndMs = endMs;
    const timer = setTimeout(() => {
      if (session.playback.syncTimer !== timer) return;
      session.playback.syncTimer = null;
      session.playback.syncCycleEndMs = 0;
      if (runtime.isClosed() || session.playback.released) {
        session.playback.pendingPauseFinalSync = false;
        return;
      }
      void runtime.syncHooks?.releaseHistoryOutbox?.(targetId);
      if (session.playback.pendingPauseFinalSync || session.playback.paused) {
        // Paused: synced once at cycle point, now stop timer and clear flag.
        session.playback.pendingPauseFinalSync = false;
        return;
      }
      if (session.playback.current && !session.playback.stopped) {
        scheduleSyncTimer(session);
      }
    }, FILM_SYNC_INTERVAL_MS);
    timer.unref?.();
    session.playback.syncTimer = timer;
    return endMs;
  }

  function normalizeSiteEntryKey(rawSite, liveSources) {
    if (!object(rawSite) || !isIdentifier(rawSite.detailId)) return null;
    const source = liveSources.find(value =>
      (rawSite.sourceKey && value.key === rawSite.sourceKey) ||
      (rawSite.installationId && rawSite.siteKey && value.installationId === rawSite.installationId &&
        value.siteId === rawSite.siteKey));
    return source ? identity(source.key, String(rawSite.detailId)) : null;
  }

  function syncSearchCursors(session, freshSources) {
    const previousCursors = session.candidates.search;
    const next = new Map();
    let changed = false;
    for (const src of freshSources) {
      const previous = session.candidates.search.get(src.key);
      if (previous && previous.generation === src.generation) next.set(src.key, previous);
      else {
        changed = true;
        next.set(src.key, { sourceKey: src.key, generation: src.generation, page: 0,
          completed: false, loading: false, error: null, seen: new Set() });
      }
    }
    if (next.size !== previousCursors.size) changed = true;
    session.candidates.search = next;
    if (changed) session.candidates.discoveryComplete = false;
    return changed;
  }

  function recordSupplementalMetadataError(session, error, provider) {
    if (['CANCELLED', 'CLOSED', 'NOT_CONFIGURED'].includes(codeOf(error))) return;
    session.metadata.error = codeOf(error);
    debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.metadata', event: 'metadata.enrichment_error',
      data: { sessionId: session.identity.id, provider, code: codeOf(error) }, error });
  }

  function computeNoSources(session) {
    const hasEnabledSite = session.candidates.sources.some(src => src.enabled !== false);
    const hasManualShare = library.read().manual.some(row =>
      row?.targetId === session.identity.targetId && row.enabled !== false && row.share);
    return !hasEnabledSite && !hasManualShare;
  }


  function groupSites(rows) {
    const groups = new Map();
    for (const item of rows) {
      if (!groups.has(item.siteKey)) groups.set(item.siteKey, []);
      groups.get(item.siteKey).push(item);
    }
    return groups;
  }

  async function isProviderConfigured(provider, options) {
    return provider === 'tmdb'
      ? data.isMetadataConfigured('tmdb', options)
      : data.hasDoubanCookie(options);
  }

  async function resolveMetadataDisplayIdentity(session) {
    const slots = [];
    if (session.metadata.tmdbSlot) {
      slots.push({
        provider: 'tmdb',
        metadataKind: session.metadata.tmdbSlot.kind,
        metadataId: String(session.metadata.tmdbSlot.id),
      });
    }
    if (session.metadata.doubanSlot) {
      slots.push({
        provider: 'douban',
        metadataKind: session.metadata.doubanSlot.kind,
        metadataId: String(session.metadata.doubanSlot.id),
      });
    }
    if (!slots.length) return null;
    const preferredProvider = runtime.preferences().metadataViewProvider;
    slots.sort((a, b) => Number(b.provider === preferredProvider) - Number(a.provider === preferredProvider));

    for (const slot of slots) {
      const sourceId = metadataIdentity({ provider: slot.provider, kind: slot.metadataKind, metadataId: slot.metadataId });
      const installed = session.metadata.sources.find(row => row.id === sourceId);
      if (installed) {
        return {
          kind: 'metadata',
          sourceId,
          state: 'ready',
          error: null,
          provider: slot.provider,
          metadataKind: slot.metadataKind,
          metadataId: slot.metadataId,
        };
      }
      if (/^[1-9]\d*$/.test(slot.metadataId)) {
        const cached = await data.cachedTargetMetadataEntry({
          kind: slot.metadataKind,
          metadataProvider: slot.provider,
          metadataId: slot.metadataId,
        });
        if (cached?.value) {
          const row = metadata.installMetadataRow(
            session,
            slot.provider,
            slot.metadataKind,
            slot.metadataId,
            cached.value,
            slot.provider === 'tmdb' ? cached.value.seasons : cached.value.doubanSeasons,
          );
          metadata.acceptMetadataCache(session, row.id, cached);
          const needsFullDetail = slot.provider === 'tmdb' && slot.metadataKind === 'tv' && !Array.isArray(cached.value.seasons);
          const state = needsFullDetail && await isProviderConfigured(slot.provider) ? 'loading' : 'ready';
          return {
            kind: 'metadata',
            sourceId: row.id,
            state,
            error: null,
            provider: slot.provider,
            metadataKind: slot.metadataKind,
            metadataId: slot.metadataId,
          };
        }
      }
      if (await isProviderConfigured(slot.provider)) {
        return {
          kind: 'metadata',
          sourceId,
          state: 'loading',
          error: null,
          provider: slot.provider,
          metadataKind: slot.metadataKind,
          metadataId: slot.metadataId,
        };
      }
    }
    return null;
  }

  async function lockHydratedDisplayIdentity(session) {
    const sourceId = session.browsing.sourceId;
    if (!sourceId) return;
    if (sourceId === 'smart') {
      session.entry.displayIdentity = {
        kind: 'smart',
        sourceId: 'smart',
        state: 'ready',
        error: null,
      };
      return;
    }
    if (sourceId.startsWith('meta:')) {
      const parsed = parseMetadataSourceId(sourceId);
      if (!parsed) return;
      if (session.metadata.sources.some(row => row.id === sourceId)) {
        session.entry.displayIdentity = {
          kind: 'metadata',
          sourceId,
          state: 'ready',
          error: null,
          provider: parsed.provider,
          metadataKind: parsed.kind,
          metadataId: parsed.metadataId,
        };
        return;
      }
      if (/^[1-9]\d*$/.test(parsed.metadataId)) {
        const cached = await data.cachedTargetMetadataEntry({
          kind: parsed.kind,
          metadataProvider: parsed.provider,
          metadataId: parsed.metadataId,
        });
        if (cached?.value) {
          const row = metadata.installMetadataRow(
            session,
            parsed.provider,
            parsed.kind,
            parsed.metadataId,
            cached.value,
            parsed.provider === 'tmdb' ? cached.value.seasons : cached.value.doubanSeasons,
          );
          metadata.acceptMetadataCache(session, row.id, cached);
          session.entry.displayIdentity = {
            kind: 'metadata',
            sourceId: row.id,
            state: 'ready',
            error: null,
            provider: parsed.provider,
            metadataKind: parsed.kind,
            metadataId: parsed.metadataId,
          };
          return;
        }
      }
      if (await isProviderConfigured(parsed.provider)) {
        if (parsed.provider === 'tmdb' && !session.metadata.tmdbSlot && /^[1-9]\d*$/.test(parsed.metadataId)) {
          session.metadata.tmdbSlot = { kind: parsed.kind, id: Number(parsed.metadataId) };
        } else if (parsed.provider === 'douban' && !session.metadata.doubanSlot) {
          session.metadata.doubanSlot = { kind: parsed.kind, id: parsed.metadataId };
        }
        session.entry.displayIdentity = {
          kind: 'metadata',
          sourceId,
          state: 'loading',
          error: null,
          provider: parsed.provider,
          metadataKind: parsed.kind,
          metadataId: parsed.metadataId,
        };
        session.browsing.loading = true;
        session.browsing.error = null;
      }
      return;
    }
    if (session.candidates.results.some(item => item.id === sourceId)) {
      session.entry.displayIdentity = {
        kind: 'site',
        sourceId,
        state: 'ready',
        error: null,
      };
    }
  }

  function displayIdentityFromSourceId(session, sourceId) {
    if (!sourceId) return null;
    if (sourceId === 'smart') {
      return { kind: 'smart', sourceId: 'smart', state: 'ready', error: null };
    }
    if (sourceId.startsWith('meta:')) {
      const row = session.metadata.sources.find(item => item.id === sourceId);
      const parsed = row
        ? { provider: row.provider, kind: row.kind, metadataId: row.metadataId }
        : parseMetadataSourceId(sourceId);
      if (!parsed) return null;
      return {
        kind: 'metadata',
        sourceId,
        state: row ? 'ready' : 'loading',
        error: null,
        provider: parsed.provider,
        metadataKind: parsed.kind,
        metadataId: parsed.metadataId,
      };
    }
    return { kind: 'site', sourceId, state: 'ready', error: null };
  }

  async function ingestEntryContext(session, entry, searchEntry, { isReentry = false } = {}) {
    if (entry.title && (!isReentry || !session.identity.fallbackTitle)) session.identity.fallbackTitle = text(entry.title);
    if (entry.poster && (!isReentry || !session.identity.fallbackPoster)) session.identity.fallbackPoster = text(entry.poster);
    if (entry.kind === 'movie' || entry.kind === 'tv') { session.identity.kind = entry.kind; session.identity.kindExplicit = true; if (entry.kind === 'movie') session.candidates.pendingNumericSiblings.clear(); }
    if (Number.isSafeInteger(entry.year) && entry.year > 0) session.identity.year = entry.year;

    // 1. Mount TMDB / Douban slots if provided by entry or search handoff
    if (object(entry.tmdb) && ['movie', 'tv'].includes(entry.tmdb.kind) && Number.isSafeInteger(entry.tmdb.id) && entry.tmdb.id > 0) {
      session.metadata.tmdbSlot = { kind: entry.tmdb.kind, id: entry.tmdb.id };
      session.identity.kind = entry.tmdb.kind;
      session.identity.kindExplicit = true;
      if (entry.tmdb.kind === 'movie') session.candidates.pendingNumericSiblings.clear();
    } else if (searchEntry?.tmdb) {
      session.metadata.tmdbSlot = { kind: searchEntry.tmdb.kind, id: searchEntry.tmdb.id };
      session.identity.kind = searchEntry.tmdb.kind;
      session.identity.kindExplicit = true;
      if (searchEntry.tmdb.kind === 'movie') session.candidates.pendingNumericSiblings.clear();
      if (searchEntry.tmdb.detail) {
        metadata.installMetadataRow(session, 'tmdb', searchEntry.tmdb.kind, searchEntry.tmdb.id, searchEntry.tmdb.detail);
      }
    }
    if (object(entry.douban) && ['movie', 'tv'].includes(entry.douban.kind) && text(entry.douban.id)) {
      session.metadata.doubanSlot = { kind: entry.douban.kind, id: text(entry.douban.id) };
      session.identity.kind = entry.douban.kind;
      session.identity.kindExplicit = true;
      if (entry.douban.kind === 'movie') session.candidates.pendingNumericSiblings.clear();
    }

    // 2. Sync search cursors if entering from a search session for the exact same canonical keyword
    if (searchEntry?.searchCursors?.length) {
      for (const cur of searchEntry.searchCursors) {
        const state = session.candidates.search.get(cur.sourceKey);
        if (state && cur.page >= state.page) {
          state.page = cur.page;
          state.completed ||= Boolean(cur.completed);
        }
      }
    }

    // All groups feed the same rule program; batch per site without chaining IPC.
    const batches = [];
    for (const source of session.candidates.sources) {
      if (source.enabled === false || source.searchable === false) continue;
      const state = session.candidates.search.get(source.key);
      if (!state || state.page !== 0) continue;
      const page = data.cachedSearch(source, session.identity.keyword, 1);
      if (!page) continue;
      batches.push(candidates.addResults(session, source, page.items, { kind: 'search' }));
      state.page = 1;
      state.completed = !page.hasMore;
    }
    for (const [rows, attachedDisplayOnly] of [[searchEntry?.groupItems, false], [searchEntry?.crossQueryItems, true]]) {
      for (const [key, items] of groupSites(rows ?? [])) {
        const source = session.candidates.sources.find(s => s.key === key);
        if (source) batches.push(candidates.addResults(session, source, items, { attachedDisplayOnly }));
      }
    }
    await Promise.all(batches);

    // 5. Ingest explicit siteEntry (from Site Category card or Search Raw split card)
    let clickedResultId = null;
    const rawSite = searchEntry?.selectedSite ?? entry.siteEntry ?? null;
    if (rawSite && isIdentifier(rawSite.detailId)) {
      const matchedSource = session.candidates.sources.find(s =>
        (rawSite.sourceKey && s.key === rawSite.sourceKey) ||
        (rawSite.installationId && rawSite.siteKey &&
          s.installationId === rawSite.installationId && s.siteId === rawSite.siteKey));
      if (matchedSource) {
        await candidates.addResults(session, matchedSource, [{
          id: rawSite.detailId,
          detailId: rawSite.detailId,
          rawTitle: text(rawSite.rawTitle) || text(entry.title),
          vod_name: text(rawSite.rawTitle) || text(entry.title),
          vod_remarks: text(rawSite.remark),
          seasonHint: rawSite.seasonHint ?? entry.seasonHint,
        }], { kind: 'linked' });
        clickedResultId = identity(matchedSource.key, rawSite.detailId);
      }
    }

    const isRawSearchCard = Boolean(searchEntry?.isRaw);
    const isSingleSiteCategoryCard = Boolean(!searchEntry && entry.siteEntry && clickedResultId);
    const clickedResult = clickedResultId ? session.candidates.results.find(r => r.id === clickedResultId) : null;

    // 6. Lock fixed external display identity for frame 1 (hydrate takes precedence)
    if (session.entry.hydrated && session.browsing.sourceId) {
      await lockHydratedDisplayIdentity(session);
    } else if (isSingleSiteCategoryCard && clickedResult) {
      session.entry.displayIdentity = {
        kind: 'site',
        sourceId: clickedResult.id,
        state: 'ready',
        error: null,
      };
      session.browsing.sourceId = clickedResult.id;
      session.browsing.lineId = null;
      session.browsing.loading = true;
      session.browsing.error = null;
    } else if (isRawSearchCard && clickedResult) {
      const metaIdentity = await resolveMetadataDisplayIdentity(session);
      if (metaIdentity) {
        session.entry.displayIdentity = {
          kind: 'site',
          sourceId: clickedResult.id,
          state: 'ready',
          error: null,
        };
        session.browsing.sourceId = clickedResult.id;
        session.browsing.lineId = null;
        session.browsing.loading = true;
        session.browsing.error = null;
      } else if (browsing.hasSmartList(session)) {
        session.entry.displayIdentity = {
          kind: 'smart',
          sourceId: 'smart',
          state: 'ready',
          error: null,
        };
        session.browsing.sourceId = 'smart';
        session.browsing.lineId = null;
        session.browsing.loading = true;
        session.browsing.error = null;
      } else {
        session.entry.displayIdentity = {
          kind: 'site',
          sourceId: clickedResult.id,
          state: 'ready',
          error: null,
        };
        session.browsing.sourceId = clickedResult.id;
        session.browsing.lineId = null;
        session.browsing.loading = true;
        session.browsing.error = null;
      }
    } else {
      const metaIdentity = await resolveMetadataDisplayIdentity(session);
      if (metaIdentity) {
        session.entry.displayIdentity = metaIdentity;
        session.browsing.sourceId = metaIdentity.sourceId;
        session.browsing.lineId = null;
        session.browsing.loading = true;
        session.browsing.error = null;
      } else if (!computeNoSources(session)) {
        if (browsing.hasSmartList(session)) {
          session.entry.displayIdentity = {
            kind: 'smart',
            sourceId: 'smart',
            state: 'ready',
            error: null,
          };
          session.browsing.sourceId = 'smart';
          session.browsing.lineId = null;
          session.browsing.loading = true;
          session.browsing.error = null;
        } else {
          const firstSite = browsing.initialSite(session);
          if (firstSite) {
            session.entry.displayIdentity = {
              kind: 'site',
              sourceId: firstSite.result.id,
              state: 'ready',
              error: null,
            };
            session.browsing.sourceId = firstSite.result.id;
            session.browsing.lineId = firstSite.line?.id ?? null;
            session.browsing.loading = true;
            session.browsing.error = null;
          } else {
            session.entry.displayIdentity = null;
            session.browsing.sourceId = null;
            session.browsing.lineId = null;
          }
        }
      }
    }

    return {
      clickedResultId,
      isRawSearchCard,
      isSingleSiteCategoryCard,
    };
  }

  async function selectSmartDirectory(session, season, preferredSmartResultId) {
    const selected = await browsing.selectSource(session, 'smart', { season, preferredSmartResultId });
    if (!selected) return false;
    if (session.browsing.sourceId !== 'smart' || session.browsing.userBrowsedSource) return true;
    const { seasonEpisodes } = browsing.smartListSeasons(session);
    const activeSeason = session.browsing.season ?? season ?? 1;
    const eps = [...(seasonEpisodes.get(activeSeason)?.keys() ?? [])].sort((a, b) => a - b);
    if (session.playback.playIntent.season !== activeSeason || (eps.length && !eps.includes(session.playback.playIntent.episode))) {
      session.playback.playIntent = {
        ...session.playback.playIntent,
        season: activeSeason,
        episode: eps.length && !eps.includes(session.playback.playIntent.episode) ? eps[0] : session.playback.playIntent.episode,
      };
    }
    return true;
  }

  async function enrichMetadataProvider(session, provider, slot, admitted) {
    const options = { rules: session.candidates.rules, canSchedule: admitted };
    const title = session.identity.keyword || session.identity.fallbackTitle;
    const isLockedPrimary = () => {
      const di = session.entry.displayIdentity;
      return Boolean(di?.kind === 'metadata' && di.provider === provider &&
        (!slot || di.sourceId === metadataIdentity({ provider, kind: slot.kind, metadataId: slot.id })));
    };
    try {
      const configured = await isProviderConfigured(provider, { checkSchedule: admitted });
      if (!admitted()) return;
      if (!configured) {
        if (isLockedPrimary() && session.entry.displayIdentity.state === 'loading' &&
            !session.metadata.sources.some(row => row.id === session.entry.displayIdentity.sourceId)) {
          session.entry.displayIdentity = null;
        }
        return;
      }
      let target, entry;
      if (slot) {
        target = { kind: slot.kind, title, metadataProvider: provider, metadataId: slot.id };
        entry = await data.targetMetadataEntry(target, options);
      } else {
        const match = provider === 'tmdb'
          ? await data.tmdbTargetEntry({ kind: session.identity.kind, title,
            ...(session.identity.year ? { year: session.identity.year } : {}) }, options)
          : await data.doubanTargetEntry({
            kind: session.identity.kind,
            title,
            ...(session.identity.requestedSeason ? { season: session.identity.requestedSeason } : {}),
          }, options);
        target = match?.target;
        entry = match?.entry;
      }
      if (!admitted()) return;
      if (!entry?.value) {
        if (isLockedPrimary() && session.entry.displayIdentity.state === 'loading' &&
            !session.metadata.sources.some(row => row.id === session.entry.displayIdentity.sourceId)) {
          session.entry.displayIdentity = null;
        }
        return;
      }
      const row = metadata.installMetadataRow(session, provider, target.kind, target.metadataId, entry.value,
        provider === 'tmdb' ? entry.value.seasons : entry.value.doubanSeasons);
      metadata.acceptMetadataCache(session, row.id, entry);
      if (session.entry.displayIdentity?.kind === 'metadata' && session.entry.displayIdentity.sourceId === row.id) {
        session.entry.displayIdentity.state = 'ready';
        session.entry.displayIdentity.error = null;
      }
    } catch (error) {
      if (!admitted()) return;
      const code = codeOf(error);
      if (isLockedPrimary() && !['CANCELLED', 'CLOSED', 'NOT_CONFIGURED'].includes(code)) {
        const di = session.entry.displayIdentity;
        di.state = 'failed';
        di.error = code;
        if (session.browsing.sourceId === di.sourceId) {
          session.browsing = { ...session.browsing, loading: false, refreshing: false, error: code };
        }
        debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.metadata', event: 'metadata.enrichment_error',
          data: { sessionId: session.identity.id, provider, code }, error });
        runtime.publish(session);
        return;
      }
      if (isLockedPrimary() && code === 'NOT_CONFIGURED' &&
          !session.metadata.sources.some(row => row.id === session.entry.displayIdentity.sourceId)) {
        session.entry.displayIdentity = null;
        return;
      }
      recordSupplementalMetadataError(session, error, provider);
    }
  }

  async function enrichMetadata(session, admitted) {
    const { tmdbSlot, doubanSlot } = session.metadata;
    await Promise.all([
      enrichMetadataProvider(session, 'tmdb', tmdbSlot, admitted),
      enrichMetadataProvider(session, 'douban', doubanSlot, admitted),
    ]);
  }

  function isPendingHydrateTargetReady(session, pending) {
    const target = pending?.browsing;
    if (!target?.sourceId) return false;
    if (target.sourceId === 'smart') {
      return browsing.hasSmartList(session) &&
        (pending.siteResults.length === 0 || !session.candidates.sourcesPending);
    }
    return session.candidates.results.some(item => item.id === target.sourceId);
  }

  function settlePendingHydrate(session) {
    if (session.playback.released) return;
    session.entry.resolution = session.metadata.sources.length || session.candidates.results.length ? 'matched' : 'unmatched';
    if (session.playback.stage === 'loading') {
      session.playback.stage = session.candidates.noSources ? 'unavailable' : 'idle';
      if (session.candidates.noSources) session.playback.error = 'NO_VIDEO_SOURCES';
    }
    runtime.publish(session);
  }

  async function initialize(session, entryIntent) {
    const token = {};
    session.entry.activeInit = token;
    session.entry.resolution = 'loading';
    session.entry.initializationError = null;
    const browseToken = {};
    session.browsing.activeBrowse = browseToken;
    const admitted = () => runtime.isActive(session, 'init', token);

    try {
      const previousHistory = session.entry.initialHistory;
      if (!admitted()) return;
      if (session.entry.hydrated) {
        const { sourceId, lineId, season } = session.browsing;
        session.entry.hydrated = null;
        session.candidates.noSources = computeNoSources(session);
        const pending = session.entry.pendingHydrate;
        if (pending?.browsing) {
          if (session.candidates.sourcesPending && !isPendingHydrateTargetReady(session, pending)) {
            session.browsing.sourceId = pending.browsing.sourceId;
            session.browsing.loading = true;
            session.browsing.error = null;
            runtime.detached(session, enrichMetadata(session, admitted));
            return;
          }
          if (!session.candidates.sourcesPending && !isPendingHydrateTargetReady(session, pending)) {
            session.entry.pendingHydrate = null;
          }
        }
        const selected = session.candidates.results.find(item => item.id === sourceId);
        if (selected || (sourceId === 'smart' && browsing.hasSmartList(session)) ||
            session.metadata.sources.some(row => row.id === sourceId)) {
          if (session.entry.pendingHydrate?.browsing?.sourceId === sourceId) {
            session.entry.pendingHydrate.browsing = null;
            if (session.entry.pendingHydrate.siteResults.length === 0 || !session.candidates.sourcesPending) {
              session.entry.pendingHydrate = null;
            }
          }
          const completed = await browsing.selectSource(session, sourceId, { lineId, season });
          if (!admitted() || !completed) return;
          session.entry.resolution = 'matched';
          if (session.playback.stage === 'loading') {
            session.playback.stage = session.candidates.noSources ? 'unavailable' : 'idle';
            if (session.candidates.noSources) session.playback.error = 'NO_VIDEO_SOURCES';
          }
          runtime.publish(session);
          return;
        }
      }
      if (!session.metadata.tmdbSlot && object(previousHistory?.tmdb) &&
          ['movie', 'tv'].includes(previousHistory.tmdb.kind) &&
          Number.isSafeInteger(previousHistory.tmdb.id) && previousHistory.tmdb.id > 0) {
        session.metadata.tmdbSlot = { kind: previousHistory.tmdb.kind, id: previousHistory.tmdb.id };
        session.identity.kind = previousHistory.tmdb.kind;
      }
      if (!session.metadata.doubanSlot && object(previousHistory?.douban) &&
          ['movie', 'tv'].includes(previousHistory.douban.kind) && text(previousHistory.douban.id)) {
        session.metadata.doubanSlot = { kind: previousHistory.douban.kind, id: text(previousHistory.douban.id) };
        if (!session.metadata.tmdbSlot) session.identity.kind = previousHistory.douban.kind;
      }
      session.candidates.noSources = computeNoSources(session);
      const lockedMetaLoading = session.entry.displayIdentity?.kind === 'metadata' &&
        session.entry.displayIdentity.state === 'loading';
      let backgroundMetadata = false;
      let secondaryEnrichment = null;
      if (lockedMetaLoading) {
        const primaryProvider = session.entry.displayIdentity.provider;
        const secondaryProvider = primaryProvider === 'tmdb' ? 'douban' : 'tmdb';
        const primarySlot = primaryProvider === 'tmdb'
          ? (session.metadata.tmdbSlot ?? { kind: session.entry.displayIdentity.metadataKind, id: Number(session.entry.displayIdentity.metadataId) })
          : (session.metadata.doubanSlot ?? { kind: session.entry.displayIdentity.metadataKind, id: session.entry.displayIdentity.metadataId });
        const secondarySlot = secondaryProvider === 'tmdb' ? session.metadata.tmdbSlot : session.metadata.doubanSlot;
        const primaryWork = enrichMetadataProvider(session, primaryProvider, primarySlot, admitted);
        const secondaryWork = enrichMetadataProvider(session, secondaryProvider, secondarySlot, admitted);
        await primaryWork;
        if (!admitted()) return;
        if (session.candidates.results.length > 0) {
          backgroundMetadata = true;
          secondaryEnrichment = secondaryWork;
        } else {
          await secondaryWork;
          if (!admitted()) return;
        }
      } else {
        const enrichment = enrichMetadata(session, admitted);
        backgroundMetadata = session.candidates.results.length > 0;
        if (backgroundMetadata) {
          // A site can be browsed and played before a slow metadata service answers.
          runtime.detached(session, enrichment.then(async () => {
            if (!admitted() || !session.metadata.sources.length) return;
            runtime.publish(session);
            await metadata.discoverAssociations(session);
          }));
        } else {
          await enrichment;
          if (!admitted()) return;
        }
      }

      // Step 2: Determine initial playIntent & resumePosition unless fast-start playback has begun.
      const preservePlaybackIntent = Boolean(session.playback.activeResolution || session.playback.current || session.playback.fastStartCache);
      if (!preservePlaybackIntent && session.metadata.sources.length > 0) {
        metadata.initializePlayIntentFromMetadata(session, previousHistory);
        const primaryMeta = metadata.playbackMetadataSource(session);
        if (primaryMeta?.kind === 'tv' && session.browsing.season !== null) {
          try {
            await metadata.ensureSeasonLoaded(session, primaryMeta, session.browsing.season, { canSchedule: admitted });
          } catch (error) {
            if (admitted()) recordSupplementalMetadataError(session, error, primaryMeta.provider);
          }
          if (!admitted()) return;
        }
      } else if (!preservePlaybackIntent) {
        // No official metadata on session
        const initialSeason = session.identity.requestedSeason ?? previousHistory?.episode?.season ?? 1;
        const initialEpisode = session.identity.requestedEpisode ?? previousHistory?.episode?.episode ?? 1;
        if (session.identity.kind === 'movie') {
          session.playback.playIntent = { mode: 'smart', kind: 'movie' };
          if (previousHistory) session.playback.resumePosition = historyPosition(previousHistory);
        } else {
          session.playback.playIntent = { mode: 'smart', kind: 'tv', season: initialSeason, episode: initialEpisode };
          session.browsing.season = initialSeason;
          if (previousHistory?.episode?.season === initialSeason && previousHistory?.episode?.episode === initialEpisode) {
            session.playback.resumePosition = historyPosition(previousHistory);
            session.playback.resumeCandidateId = text(previousHistory.candidateId) || null;
          }
        }
      }

      // Apply single-site Category card constraint or Raw split card affinity!
      const { clickedResultId, isRawSearchCard, isSingleSiteCategoryCard } = entryIntent;
      const clickedResult = clickedResultId ? session.candidates.results.find(r => r.id === clickedResultId) : null;

      if (isSingleSiteCategoryCard && clickedResult) {
        // Decision 2: Site Category card selects that site directly and does NOT auto-search all sites!
        session.playback.affinity = { sourceKey: clickedResult.source.key, detailId: clickedResult.source.detailId };
        session.playback.playIntent = {
          ...session.playback.playIntent,
          sourceFilter: { sourceKey: clickedResult.source.key, detailId: clickedResult.source.detailId },
        };
      } else if (isRawSearchCard && clickedResult) {
        // Requirement 2.2 & 3.4: Raw split card sets affinity to that exact site (never fetches Site #1!)
        session.playback.affinity = { sourceKey: clickedResult.source.key, detailId: clickedResult.source.detailId };
      }

      // Step 3: Choose & load initial directory source (honoring fixed displayIdentity)!
      if (runtime.isActive(session, 'browsing', browseToken)) {
        const displayIdentity = session.entry.displayIdentity;
        if (session.candidates.noSources) {
          // Still display Douban/TMDB episodes in directory even when no video sources are configured!
          const displayMeta = displayIdentity?.kind === 'metadata'
            ? session.metadata.sources.find(row => row.id === displayIdentity.sourceId) ?? null
            : session.metadata.sources[0] ?? null;
          if (displayMeta && displayMeta.kind === 'tv' && session.browsing.season !== null) {
            try {
              await metadata.ensureSeasonLoaded(session, displayMeta, session.browsing.season, { canSchedule: admitted });
            } catch (error) {
              if (admitted()) recordSupplementalMetadataError(session, error, displayMeta.provider);
            }
            if (!admitted()) return;
          }
          if (displayMeta && !displayIdentity) {
            session.entry.displayIdentity = displayIdentityFromSourceId(session, displayMeta.id);
          }
          if (displayIdentity?.kind === 'metadata' && displayIdentity.state === 'failed') {
            session.browsing = {
              ...session.browsing,
              sourceId: displayIdentity.sourceId,
              loading: false,
              refreshing: false,
              error: displayIdentity.error,
            };
          } else {
            session.browsing = {
              ...session.browsing,
              sourceId: displayMeta?.id ?? null,
              loading: false,
              refreshing: false,
              error: null,
            };
          }
        } else if (displayIdentity?.kind === 'metadata') {
          if (displayIdentity.state === 'failed') {
            session.browsing = {
              ...session.browsing,
              sourceId: displayIdentity.sourceId,
              lineId: null,
              loading: false,
              refreshing: false,
              error: displayIdentity.error,
            };
          } else {
            await browsing.selectSource(session, displayIdentity.sourceId, { season: session.browsing.season });
          }
        } else if (displayIdentity?.kind === 'site' &&
            session.candidates.results.some(r => r.id === displayIdentity.sourceId)) {
          await browsing.selectSource(session, displayIdentity.sourceId, {
            lineId: session.browsing.lineId ?? undefined,
            season: session.browsing.season ?? undefined,
          });
        } else if (displayIdentity?.kind === 'smart') {
          if (isRawSearchCard && clickedResult) {
            const rawSeason = session.identity.requestedSeason ?? (clickedResult.seasonHint > 0 ? clickedResult.seasonHint : 1);
            session.browsing.season = rawSeason;
            session.playback.playIntent = { ...session.playback.playIntent, kind: 'tv', season: rawSeason, episode: session.identity.requestedEpisode ?? 1 };
            await selectSmartDirectory(session, rawSeason, clickedResult.id);
          } else {
            const histResult = previousHistory?.sourceKey && previousHistory?.detailId
              ? session.candidates.results.find(result => result.source.key === previousHistory.sourceKey &&
                String(result.source.detailId) === String(previousHistory.detailId))
              : null;
            await selectSmartDirectory(session, session.browsing.season ?? undefined, histResult?.id);
          }
        } else if (isSingleSiteCategoryCard && clickedResult) {
          session.entry.displayIdentity = displayIdentityFromSourceId(session, clickedResult.id);
          await browsing.selectSource(session, clickedResult.id, { season: session.browsing.season ?? undefined });
        } else if (isRawSearchCard && clickedResult) {
          if (session.metadata.sources.length > 0) {
            session.entry.displayIdentity = displayIdentityFromSourceId(session, clickedResult.id);
            await browsing.selectSource(session, clickedResult.id, { season: session.browsing.season ?? undefined });
          } else if (browsing.hasSmartList(session)) {
            const rawSeason = session.identity.requestedSeason ?? (clickedResult.seasonHint > 0 ? clickedResult.seasonHint : 1);
            session.browsing.season = rawSeason;
            session.playback.playIntent = { ...session.playback.playIntent, kind: 'tv', season: rawSeason, episode: session.identity.requestedEpisode ?? 1 };
            session.entry.displayIdentity = displayIdentityFromSourceId(session, 'smart');
            await selectSmartDirectory(session, rawSeason, clickedResult.id);
          } else {
            session.entry.displayIdentity = displayIdentityFromSourceId(session, clickedResult.id);
            await browsing.selectSource(session, clickedResult.id);
          }
        } else if (session.metadata.sources.length > 0) {
          const { sourceId, lineId } = browsing.metadataDirectory(session);
          session.entry.displayIdentity = displayIdentityFromSourceId(session, sourceId);
          await browsing.selectSource(session, sourceId, { lineId, season: session.browsing.season });
        } else if (previousHistory?.sourceKey && previousHistory?.detailId) {
          const histSource = session.candidates.sources.find(source => source.key === previousHistory.sourceKey && source.enabled !== false);
          if (histSource && !isItemBlocked(library.read().blocks, session.identity.targetId, histSource.key, previousHistory.detailId)) {
            let histResult = session.candidates.results.find(result => result.source.key === histSource.key &&
              String(result.source.detailId) === String(previousHistory.detailId));
            if (!histResult) {
              await candidates.addResults(session, histSource, [{ id: previousHistory.detailId, detailId: previousHistory.detailId,
                rawTitle: session.identity.fallbackTitle, vod_name: session.identity.fallbackTitle }], { kind: 'linked' });
              if (!admitted()) return;
              histResult = session.candidates.results.find(result => result.source.key === histSource.key &&
                String(result.source.detailId) === String(previousHistory.detailId));
            }
            if (!runtime.isActive(session, 'browsing', browseToken)) histResult = null;
            if (histResult && browsing.hasSmartList(session)) {
              session.entry.displayIdentity = displayIdentityFromSourceId(session, 'smart');
              await browsing.selectSource(session, 'smart', { season: session.browsing.season ?? undefined,
                preferredSmartResultId: histResult.id });
            } else if (histResult) {
              session.entry.displayIdentity = displayIdentityFromSourceId(session, histResult.id);
              if (previousHistory.lineId != null) session.browsing.lineId = previousHistory.lineId;
              await browsing.selectSource(session, histResult.id);
            }
          }
        } else if (browsing.hasSmartList(session)) {
          session.entry.displayIdentity = displayIdentityFromSourceId(session, 'smart');
          await selectSmartDirectory(session, session.browsing.season ?? undefined);
        } else {
          const firstSite = browsing.initialSite(session);
          if (firstSite) {
            session.entry.displayIdentity = displayIdentityFromSourceId(session, firstSite.result.id);
            await browsing.selectSource(session, firstSite.result.id, { lineId: firstSite.line?.id });
          }
        }
        if (runtime.isActive(session, 'browsing', browseToken)) browsing.endBrowse(session);
      }

      if (!admitted()) return;

      // Kick off background association discovery (only runs if Cookie Douban / configured TMDB applies)
      if (secondaryEnrichment) {
        runtime.detached(session, secondaryEnrichment.then(async () => {
          if (!admitted()) return;
          runtime.publish(session);
          if (session.metadata.sources.length > 0) await metadata.discoverAssociations(session);
        }));
      } else if (!backgroundMetadata && session.metadata.sources.length > 0) {
        runtime.detached(session, metadata.discoverAssociations(session));
      }

      session.entry.resolution = session.metadata.sources.length || session.candidates.results.length ? 'matched' : 'unmatched';
      session.entry.initializationError = null;

      // Step 4: Handle terminal No-Video-Sources or Auto-Start / iOS Auto-Prepare (Decision 5)!
      if (session.candidates.noSources) {
        session.playback.stage = 'unavailable';
        session.playback.error = 'NO_VIDEO_SOURCES';
        runtime.publish(session);
        return;
      }

      if (!session.playback.current && !session.playback.activeResolution &&
          (session.playback.stage === 'loading' || session.playback.stage === 'idle')) {
        session.playback.stage = 'idle';
      }
      runtime.publish(session);

      if (session.identity.restoreOnly) return;

    } catch (error) {
      if (admitted()) {
        session.entry.pendingHydrate = null;
        session.browsing = { ...session.browsing, loading: false, refreshing: false, error: codeOf(error) };
        session.entry.resolution = 'error';
        session.entry.initializationError = codeOf(error);
        session.playback.stage = 'error';
        session.playback.error = codeOf(error);
        runtime.publish(session);
      }
    }
  }

  async function open(input, { searchEntry } = {}) {
    requireValue(!runtime.isClosed(), 'CLOSED');
    requireValue(object(input));

    const rawEntry = input.entry;
    requireValue(object(rawEntry) && text(rawEntry.title));

    const capturedRules = searchEntry?.ruleSnapshot ?? await rules.snapshot();
    const { sources: liveSources, pending: sourcesPending } = await sourceRegistry.liveSourcesState();
    requireValue(!runtime.isClosed(), 'CLOSED');

    const recognition = createRecognitionRules(capturedRules);
    const entryKindHint = rawEntry.kind === 'movie' || rawEntry.tmdb?.kind === 'movie' || searchEntry?.tmdb?.kind === 'movie' ? 'movie' : undefined;
    const title = text(rawEntry.title);
    const term = text(searchEntry?.keyword) || text(rawEntry.keyword) || title;
    const [canonical, titleEntry] = await Promise.all([
      recognition.canonical(term, entryKindHint),
      !entryKindHint && term !== title ? recognition.canonical(title, entryKindHint) : null,
    ]);
    const parsedSeason = entryKindHint ? null : parseStandardSeasonTitle(title).season;
    const siteEntryTitle = text(rawEntry.siteEntry?.rawTitle);
    const siteEntrySeason = !entryKindHint && !parsedSeason && siteEntryTitle && siteEntryTitle !== title
      ? parseStandardSeasonTitle(siteEntryTitle).season : null;
    const titleSeason = entryKindHint ? null : parsedSeason ?? siteEntrySeason ?? (titleEntry ?? canonical).season;
    const fallbackTitleSeason = Number.isSafeInteger(titleSeason) && titleSeason > 0 ? titleSeason : null;

    const keyword = text(canonical.keyword) || text(rawEntry.title);
    const sessionKey = canonical.sessionKey || normalizeWorkKey(keyword);
    requireValue(sessionKey.length > 0);
    const targetId = workTargetId(keyword);
    const registryKey = `work:${sessionKey}`;

    const requestedSeason = entryKindHint ? undefined : Number.isSafeInteger(rawEntry.season) && rawEntry.season > 0 ? rawEntry.season
      : (Number.isSafeInteger(searchEntry?.seasonHint) && searchEntry.seasonHint > 0 ? searchEntry.seasonHint
        : Number.isSafeInteger(rawEntry.seasonHint) && rawEntry.seasonHint > 0 ? rawEntry.seasonHint
          : (Number.isSafeInteger(titleSeason) && titleSeason > 0 ? titleSeason : undefined));
    const requestedEpisode = Number.isSafeInteger(rawEntry.episode) && rawEntry.episode > 0 ? rawEntry.episode : undefined;

    await pruneWarmSessions();
    requireValue(!runtime.isClosed(), 'CLOSED');
    const siteEntryKey = normalizeSiteEntryKey(searchEntry?.selectedSite ?? rawEntry.siteEntry, liveSources);

    // Reuse existing live keyword session if present!
    const entryKindExplicit = rawEntry.kind === 'movie' || rawEntry.kind === 'tv' || Boolean(rawEntry.tmdb || rawEntry.douban || searchEntry?.tmdb);
    const existing = sessionsByKey.get(registryKey);
    if (existing && !existing.playback.released) {
      const requestedKind = rawEntry.kind === 'movie' ? 'movie' : rawEntry.kind === 'tv' ? 'tv' : undefined;

      const slotChanged = (slot, value) => {
        if (!value) return false;
        const id = value.id ?? value.metadataId;
        return !slot || slot.kind !== value.kind || String(slot.id) !== String(id);
      };
      const hasOverride =
        (requestedKind !== undefined && requestedKind !== existing.identity.kind) ||
        (Number.isSafeInteger(rawEntry.year) && rawEntry.year > 0 && rawEntry.year !== existing.identity.year) ||
        (requestedSeason !== undefined && requestedSeason !== existing.identity.requestedSeason) ||
        (requestedEpisode !== undefined && requestedEpisode !== existing.identity.requestedEpisode) ||
        siteEntryKey !== existing.entry.siteEntryKey ||
        capturedRules.revision !== existing.candidates.rules.revision ||
        [searchEntry?.groupItems, searchEntry?.crossQueryItems].some((rows, index) => rows?.some(item => {
          const result = existing.candidates.results.find(row =>
            row.source.key === item.siteKey && row.source.detailId === item.detailId);
          return !result || (!index && result.attachedDisplayOnly) ||
            (item.rawTitle && result.rawTitle !== item.rawTitle) ||
            (item.textBadge && result.remark !== item.textBadge) ||
            (item.seasonHint && result.seasonHint !== item.seasonHint);
        })) ||
        slotChanged(existing.metadata.tmdbSlot, rawEntry.tmdb ?? searchEntry?.tmdb) ||
        slotChanged(existing.metadata.doubanSlot, rawEntry.douban);
      if (['matched', 'unmatched'].includes(existing.entry.resolution) && !hasOverride) {
        existing.sse.attachmentId = randomUUID();
        existing.sse.attached = true;
        existing.sse.detachedAt = 0;
        existing.playback.stopped = false;
        existing.identity.restoreOnly = input.restoreOnly === true;
        existing.entry.siteEntryKey = siteEntryKey;
        existing.candidates.rules = capturedRules;
        existing.candidates.sources = liveSources;
        existing.candidates.sourcesPending = Boolean(sourcesPending);
        syncSearchCursors(existing, liveSources);
        if (existing.playback.stage === 'stopped') {
          existing.playback.stage = 'idle';
          existing.playback.error = null;
        }
        runtime.publish(existing);
        return { ...snapshot.build(existing), attachmentId: existing.sse.attachmentId };
      }
      existing.sse.attachmentId = randomUUID();
      existing.sse.attached = true;
      existing.sse.detachedAt = 0;
      existing.playback.stopped = false;
      existing.identity.restoreOnly = input.restoreOnly === true;
      existing.entry.siteEntryKey = siteEntryKey;
      existing.candidates.rules = capturedRules;
      existing.candidates.sources = liveSources;
      existing.candidates.sourcesPending = Boolean(sourcesPending);
      syncSearchCursors(existing, liveSources);
      existing.identity.kindExplicit = entryKindExplicit;
      existing.candidates.pendingNumericSiblings.clear();
      existing.identity.fallbackTitleSeason = fallbackTitleSeason;
      existing.identity.requestedSeason = requestedSeason;
      existing.identity.requestedEpisode = requestedEpisode;
      existing.browsing.userBrowsedSource = false;
      if (existing.playback.current) {
        existing.playback.resumePosition = existing.playback.position;
        if (existing.playback.current.candidate?.fileIdentity) existing.playback.resumeCandidateId = existing.playback.current.candidate.id;
      }
      existing.playback.affinity = null;
      delete existing.playback.playIntent.sourceFilter;
      await existing.playback.current?.release?.();
      existing.playback.current = null;
      existing.candidates.excluded.clear();
      existing.entry.activeInit = null;
      existing.metadata.activeTask = null;
      existing.playback.activeResolution = null;
      existing.candidates.activeSearch = null;
      browsing.endBrowse(existing);
      existing.entry.displayIdentity = null;
      existing.entry.pendingHydrate = null;
      existing.browsing.sourceId = null;
      existing.browsing.lineId = null;
      existing.browsing.error = null;

      const entryIntent = await ingestEntryContext(existing, rawEntry, searchEntry, { isReentry: true });
      existing.candidates.noSources = computeNoSources(existing);
      existing.playback.stage = existing.candidates.noSources ? 'unavailable' : 'loading';
      existing.playback.error = existing.candidates.noSources ? 'NO_VIDEO_SOURCES' : null;
      existing.entry.resolution = 'loading';
      existing.entry.initializationError = null;
      runtime.publish(existing);
      existing.entry.initialization = runtime.tracked(initialize(existing, entryIntent));
      return { ...snapshot.build(existing), attachmentId: existing.sse.attachmentId };
    }

    // Build a brand-new keyword-anchored session
    const session = createSessionRecord({
      id: randomUUID(),
      registryKey,
      sessionKey,
      targetId,
      keyword,
      fallbackTitle: text(rawEntry.title),
      fallbackTitleSeason,
      fallbackPoster: text(rawEntry.poster),
      kind: rawEntry.kind === 'movie' ? 'movie' : 'tv',
      kindExplicit: entryKindExplicit,
      year: Number.isSafeInteger(rawEntry.year) && rawEntry.year > 0 ? rawEntry.year : undefined,
      requestedSeason,
      requestedEpisode,
      restoreOnly: input.restoreOnly === true,
      rules: capturedRules,
      sources: liveSources,
      sourcesPending,
      playIntent: {
        mode: 'smart',
        kind: rawEntry.kind === 'movie' ? 'movie' : 'tv',
        ...(requestedSeason ? { season: requestedSeason } : {}),
        ...(requestedEpisode ? { episode: requestedEpisode } : {}),
      },
    });
    session.sse.attachmentId = randomUUID();
    session.entry.siteEntryKey = siteEntryKey;
    session.entry.hydrated = object(input.hydrate) ? input.hydrate : null;
    session.playback.previewEpisodes = (library.read().previewTargets ?? []).includes(targetId);
    for (const source of liveSources) {
      session.candidates.search.set(source.key, {
        sourceKey: source.key, generation: source.generation, page: 0, completed: false, loading: false, error: null, seen: new Set(),
      });
    }

    const hydrate = object(input.hydrate) ? input.hydrate : null;
    const unmatchedSiteResults = [];
    const hydratedSourceId = hydrate && typeof hydrate.browsing?.sourceId === 'string' ? hydrate.browsing.sourceId : null;
    const isNonMetaHydratedSource = Boolean(hydratedSourceId && !hydratedSourceId.startsWith('meta:'));
    if (hydrate) {
      for (const [provider, slot] of [['tmdb', hydrate.tmdb], ['douban', hydrate.douban]]) {
        if (!object(slot) || !['movie', 'tv'].includes(slot.kind) || !isIdentifier(slot.id)) continue;
        const target = { kind: slot.kind, metadataProvider: provider, metadataId: String(slot.id) };
        const cached = await data.cachedTargetMetadataEntry(target);
        if (cached?.value) {
          const row = metadata.installMetadataRow(session, provider, slot.kind, slot.id, cached.value,
            provider === 'tmdb' ? cached.value.seasons : cached.value.doubanSeasons);
          metadata.acceptMetadataCache(session, row.id, cached);
        }
      }
      if (object(hydrate.browsing)) {
        if (typeof hydrate.browsing.sourceId === 'string') session.browsing.sourceId = hydrate.browsing.sourceId;
        if (hydrate.browsing.lineId !== undefined && hydrate.browsing.lineId !== null) session.browsing.lineId = String(hydrate.browsing.lineId);
        if (Number.isSafeInteger(hydrate.browsing.season) && hydrate.browsing.season > 0) session.browsing.season = hydrate.browsing.season;
      }
      if (object(hydrate.playIntent)) session.playback.playIntent = { ...session.playback.playIntent, ...hydrate.playIntent };
      if (object(hydrate.affinity)) session.playback.affinity = { ...hydrate.affinity };
      session.playback.shortVideo = hydrate.shortVideo === true;
      if (Number.isFinite(hydrate.position) && hydrate.position >= 0) {
        session.playback.position = hydrate.position;
        session.playback.resumePosition = hydrate.position;
      }
      if (typeof hydrate.paused === 'boolean') session.playback.paused = hydrate.paused;
      const batches = [];
      for (const receipt of Array.isArray(hydrate.siteResults) ? hydrate.siteResults : []) {
        if (!object(receipt) || typeof receipt.sourceKey !== 'string' || !Array.isArray(receipt.items)) continue;
        const source = liveSources.find(value => value.key === receipt.sourceKey);
        if (!source) {
          if (receipt.items.length > 0) unmatchedSiteResults.push(receipt);
          continue;
        }
        for (const attachedDisplayOnly of [false, true]) {
          const rows = receipt.items.filter(row => Boolean(row.attachedDisplayOnly) === attachedDisplayOnly);
          batches.push(candidates.addResults(session, source, rows, { kind: 'hydrate', attachedDisplayOnly }));
        }
      }
      await Promise.all(batches);
    }
    const entryIntent = await ingestEntryContext(session, rawEntry, searchEntry, { isReentry: false });
    const previousHistory = await library.history(session.identity.targetId);
    if (previousHistory) {
      session.entry.initialHistory = previousHistory;
      if (!hydrate && !session.identity.kindExplicit && !session.metadata.tmdbSlot && !session.metadata.doubanSlot) {
        const historyKind = previousHistory.tmdb?.kind ?? previousHistory.douban?.kind ?? previousHistory.kind;
        if (historyKind === 'movie' || historyKind === 'tv') {
          session.identity.kind = historyKind;
          if (historyKind === 'movie') session.playback.playIntent = { mode: 'smart', kind: 'movie' };
        }
      }
      if (!hydrate && session.identity.kind === 'movie') {
        session.playback.resumePosition = historyPosition(previousHistory);
      } else if (!hydrate && session.identity.kind === 'tv' && previousHistory.episode?.episode > 0) {
        const requestedMatches = session.identity.requestedEpisode !== undefined &&
          session.identity.requestedEpisode === previousHistory.episode.episode &&
          (session.identity.requestedSeason === undefined || session.identity.requestedSeason === previousHistory.episode.season);
        if (session.identity.requestedEpisode === undefined || requestedMatches) {
          session.playback.playIntent = { ...session.playback.playIntent, mode: 'smart', kind: 'tv',
            season: previousHistory.episode.season, episode: previousHistory.episode.episode,
            ...(previousHistory.episode.globalEpisode !== undefined ? { globalEpisode: previousHistory.episode.globalEpisode } : {}) };
          session.browsing.season = previousHistory.episode.season ?? session.browsing.season;
          session.playback.resumePosition = historyPosition(previousHistory);
        }
      }
    }
    if (!hydrate && session.identity.kind === 'tv' && session.identity.requestedEpisode !== undefined) {
      const requestedMatches = previousHistory?.episode?.episode === session.identity.requestedEpisode &&
        (session.identity.requestedSeason === undefined || session.identity.requestedSeason === previousHistory.episode.season);
      if (!requestedMatches) {
        session.playback.playIntent = { ...session.playback.playIntent, mode: 'smart', kind: 'tv',
          ...(session.identity.requestedSeason !== undefined ? { season: session.identity.requestedSeason } : {}),
          episode: session.identity.requestedEpisode };
      }
    }
    if (!hydrate && session.identity.kind === 'tv' && session.playback.playIntent.episode === undefined) {
      session.playback.playIntent = { ...session.playback.playIntent, kind: 'tv',
        season: session.identity.requestedSeason ?? 1, episode: 1 };
    }
    session.candidates.noSources = computeNoSources(session);
    if (hydrate && session.candidates.sourcesPending) {
      const targetReady = !isNonMetaHydratedSource
        ? true
        : hydratedSourceId === 'smart'
          ? (browsing.hasSmartList(session) && unmatchedSiteResults.length === 0)
          : session.candidates.results.some(r => r.id === hydratedSourceId);
      if (unmatchedSiteResults.length > 0 || !targetReady) {
        session.entry.pendingHydrate = {
          browsing: !targetReady
            ? { sourceId: hydratedSourceId, lineId: session.browsing.lineId, season: session.browsing.season }
            : null,
          siteResults: unmatchedSiteResults,
        };
        if (session.entry.pendingHydrate.browsing) {
          session.browsing.loading = true;
          session.browsing.error = null;
        }
      }
    }
    sessions.set(session.identity.id, session);
    sessionsByKey.set(registryKey, session);

    debug?.emit({
      level: 'info', cat: 'film-playback', sub: 'film.playback', event: 'playback.session.open',
      data: {
        sessionId: session.identity.id, targetId: session.identity.targetId,
        keyword: session.identity.keyword, sourceCount: liveSources.length, noSources: session.candidates.noSources,
      },
    });

    runtime.publish(session);
    session.entry.initialization = runtime.tracked(initialize(session, entryIntent));
    return { ...snapshot.build(session), attachmentId: session.sse.attachmentId };
  }

  function isProgressCommitted(selected, { position, duration, paused, ended }) {
    const last = selected?.lastCommittedState;
    return Boolean(last &&
      last.position === position &&
      last.duration === duration &&
      last.paused === paused &&
      last.ended === ended);
  }

  async function saveHistory(session, selected = session.playback.current, ended = false, syncOptions = {}) {
    if (!selected || !selected.hasProgress) return;
    const candidate = selected.candidate;
    const work = metadata.buildWorkInfo(session);
    const share = candidate.share
      ? {
        provider: candidate.share.provider,
        url: candidate.share.url,
        ...(candidate.share.password ? { password: candidate.share.password } : {}),
      }
      : undefined;
    const history = {
      targetId: session.identity.targetId,
      keyword: session.identity.keyword,
      title: work.title || session.identity.fallbackTitle,
      poster: work.poster || session.identity.fallbackPoster || '',
      kind: session.identity.kind,
      ...(session.identity.year ? { year: session.identity.year } : {}),
      ...(work.tmdb ? { tmdb: work.tmdb } : {}),
      ...(work.douban ? { douban: work.douban } : {}),
      sourceKey: candidate.source.key,
      detailId: candidate.detailId ?? candidate.source.detailId,
      lineId: candidate.lineId,
      lineLabel: text(candidate.lineLabel) || text(candidate.source.name),
      ...(share ? { share } : {}),
      candidateId: candidate.id,
      fileName: text(candidate.fileName ?? candidate.name),
      episode: session.identity.kind === 'tv' ? fields(selected.intent ?? session.playback.playIntent, ['season', 'episode', 'globalEpisode']) : undefined,
      position: session.playback.position,
      duration: session.playback.duration,
      paused: session.playback.paused,
      ended,
      updatedAt: Date.now(),
    };
    await library.saveHistory(history, syncOptions);
    session.entry.initialHistory = history;
    selected.lastCommittedState = {
      position: history.position,
      duration: history.duration,
      paused: history.paused,
      ended: history.ended,
      immediate: Boolean(syncOptions.immediate || history.ended),
    };
  }

  function report(session, event, selected = session.playback.current, force = false) {
    if (!selected || !selected.hasProgress || selected.play?.watchReport !== true) return;
    const payload = {
      sessionId: session.identity.id,
      occurrenceId: selected.occurrenceId,
      positionSeconds: session.playback.position,
      durationSeconds: session.playback.duration,
      event,
    };
    session.playback.reportQueue = session.playback.reportQueue.then(() => data.report(selected.candidate, payload)).then(() => {
      if (!session.playback.released && session.playback.current?.id === selected.id && session.playback.reportError !== null) {
        session.playback.reportError = null;
        runtime.publish(session);
      }
    }, error => {
      const nextError = codeOf(error);
      if (!session.playback.released && session.playback.current?.id === selected.id && session.playback.reportError !== nextError) {
        session.playback.reportError = nextError;
        runtime.publish(session);
      }
    });
    runtime.tracked(session.playback.reportQueue);
  }

  async function drainShortVideoNeighbors(session, predicate = () => true) {
    const neighbors = session.playback.shortVideoNeighbors;
    if (!neighbors) return;
    const entries = [...neighbors.entries()].filter(([, entry]) => predicate(entry));
    for (const [key] of entries) neighbors.delete(key);
    await Promise.all(entries.map(([, entry]) => entry.release?.()));
  }

  async function stop(session) {
    cancelSyncTimer(session);
    await drainShortVideoNeighbors(session);
    session.playback.shortVideo = false;
    session.playback.shortVideoPrefetchKey = null;
    session.playback.stopped = true;
    session.playback.stage = 'stopped';
    const current = session.playback.current;
    const release = session.playback.current?.release?.();
    session.playback.current = null;
    session.playback.activeResolution = null;
    session.candidates.activeSearch = null;
    browsing.endBrowse(session);
    session.entry.activeInit = null;
    session.entry.pendingHydrate = null;
    session.metadata.activeTask = null;
    let error;
    try {
      await release;
      if (current?.hasProgress) {
        const ended = Boolean(current.endedRecorded);
        const unchanged = isProgressCommitted(current, {
          position: session.playback.position,
          duration: session.playback.duration,
          paused: session.playback.paused,
          ended,
        });
        if (!unchanged) {
          await saveHistory(session, current, ended, { immediate: true });
        } else if (!current.lastCommittedState?.immediate) {
          await runtime.syncHooks?.releaseHistoryOutbox?.(session.identity.targetId);
        }
      }
    } catch (caught) { error = caught; }
    report(session, 'stopped', current, true);
    if (error) session.playback.error = codeOf(error);
    runtime.publish(session);
    if (error) throw error;
  }

  async function destroySession(session) {
    if (releases.has(session)) return releases.get(session);
    cancelSyncTimer(session);
    session.playback.released = true;
    session.entry.pendingHydrate = null;
    session.candidates.pendingNumericSiblings.clear();
    if (sessionsByKey.get(session.identity.registryKey) === session) {
      sessionsByKey.delete(session.identity.registryKey);
    }
    for (const listener of [...session.sse.listeners]) listener();
    const work = (async () => {
      let error;
      try { await stop(session); } catch (caught) { error = caught; }
      sessions.delete(session.identity.id);
      if (error) throw error;
      return { released: true };
    })();
    releases.set(session, work);
    return work;
  }

  async function releaseSession(session, input = {}) {
    if (typeof input.attachmentId === 'string' && input.attachmentId.length > 0 &&
        input.attachmentId !== session.sse.attachmentId) return { released: false, superseded: true };
    if (session.playback.released) return { released: true };
    if (!input.keepMedia || input.forceDestroy) await drainShortVideoNeighbors(session);
    session.playback.shortVideo = false;
    session.playback.shortVideoPrefetchKey = null;
    if (input.forceDestroy || runtime.isClosed()) {
      return destroySession(session);
    }
    if (input.keepMedia && session.playback.current) {
      session.playback.stopped = true;
      session.playback.activeResolution = null;
      session.candidates.activeSearch = null;
      browsing.endBrowse(session);
      session.entry.activeInit = null;
      session.metadata.activeTask = null;
      return { retained: true };
    }
    // Detach media & active playback work, keeping the keyword session warm in memory until idle eviction!
    session.sse.attached = false;
    session.sse.detachedAt = Date.now();
    await stop(session);
    await pruneWarmSessions();
    return { released: true, cachedInMemory: true };
  }

  async function pruneWarmSessions() {
    const now = Date.now();
    const detached = [...sessions.values()]
      .filter(session => !session.sse.attached && !session.playback.released)
      .sort((a, b) => (a.sse.detachedAt ?? 0) - (b.sse.detachedAt ?? 0));
    const expired = detached.filter(session => {
      const detachedAt = session.sse.detachedAt ?? 0;
      return !detachedAt || now - detachedAt >= WARM_SESSION_IDLE_MS;
    });
    const warm = detached.filter(session => !expired.includes(session));
    const overflow = warm.slice(0, Math.max(0, warm.length - WARM_SESSION_LIMIT));
    await Promise.allSettled([...expired, ...overflow].map(session => destroySession(session)));
  }

  async function refreshSources() {
    const { sources: freshSources, pending: sourcesPending } = await sourceRegistry.liveSourcesState();
    const freshSourceByKey = new Map(freshSources.map(source => [source.key, source]));
    for (const session of sessions.values()) {
      if (session.playback.released) continue;
      const wasNoSources = session.candidates.noSources;
      session.candidates.sources = freshSources;
      for (const res of session.candidates.results) {
        const freshSource = freshSourceByKey.get(res.source?.key);
        if (freshSource && freshSource.generation === res.source.generation) {
          res.source = {
            ...res.source,
            ...freshSource,
            detailId: res.source.detailId,
            rawTitle: res.source.rawTitle,
            remark: res.source.remark,
          };
        }
      }
      session.candidates.sourcesPending = Boolean(sourcesPending);
      const cursorsChanged = syncSearchCursors(session, freshSources);
      session.candidates.noSources = computeNoSources(session);

      if (session.entry.pendingHydrate) {
        if (session.browsing.userBrowsedSource) {
          session.entry.pendingHydrate = null;
        } else {
          const pending = session.entry.pendingHydrate;
          if (pending.siteResults.length > 0 && freshSources.length > 0) {
            const remaining = [];
            const batches = [];
            for (const receipt of pending.siteResults) {
              const source = freshSources.find(value => value.key === receipt.sourceKey);
              if (!source) {
                remaining.push(receipt);
                continue;
              }
              for (const attachedDisplayOnly of [false, true]) {
                const rows = receipt.items.filter(row => Boolean(row.attachedDisplayOnly) === attachedDisplayOnly);
                if (rows.length > 0) {
                  batches.push(candidates.addResults(session, source, rows, { kind: 'hydrate', attachedDisplayOnly }));
                }
              }
            }
            pending.siteResults = remaining;
            if (batches.length > 0) {
              await Promise.all(batches);
              if (session.playback.released) continue;
              session.candidates.noSources = computeNoSources(session);
            }
          }

          if (!session.entry.pendingHydrate || session.browsing.userBrowsedSource) {
            session.entry.pendingHydrate = null;
          } else {
            const currentPending = session.entry.pendingHydrate;
            const target = currentPending.browsing;
            if (target) {
              if (isPendingHydrateTargetReady(session, currentPending)) {
                session.browsing.loading = true;
                session.browsing.error = null;
                currentPending.browsing = null;
                if (currentPending.siteResults.length === 0 || !session.candidates.sourcesPending) {
                  session.entry.pendingHydrate = null;
                }
                if (!session.candidates.noSources && (wasNoSources || session.playback.error === 'NO_VIDEO_SOURCES')) {
                  if (session.playback.stage === 'unavailable') session.playback.stage = 'idle';
                  if (session.playback.error === 'NO_VIDEO_SOURCES') session.playback.error = null;
                }
                runtime.publish(session);
                runtime.detached(session, (async () => {
                  await session.entry.initialization;
                  if (session.playback.released || session.browsing.userBrowsedSource) return;
                  session.entry.displayIdentity = displayIdentityFromSourceId(session, target.sourceId);
                  let completed = false;
                  try {
                    completed = await browsing.selectSource(session, target.sourceId, {
                      lineId: target.lineId,
                      season: target.season,
                    });
                  } catch (error) {
                    if (cancelled(error) || session.playback.released || session.browsing.userBrowsedSource) return;
                    session.browsing = {
                      ...session.browsing,
                      loading: false,
                      refreshing: false,
                      error: codeOf(error),
                    };
                    completed = true;
                  }
                  if (session.playback.released || !completed) return;
                  settlePendingHydrate(session);
                })());
                continue;
              }
              if (session.candidates.sourcesPending) {
                session.browsing.loading = true;
                session.browsing.error = null;
                if (session.candidates.noSources && session.playback.stage !== 'playing') {
                  session.playback.stage = 'unavailable';
                  session.playback.error = 'NO_VIDEO_SOURCES';
                } else if (!session.candidates.noSources && (wasNoSources || session.playback.error === 'NO_VIDEO_SOURCES')) {
                  if (session.playback.stage === 'unavailable') session.playback.stage = 'idle';
                  if (session.playback.error === 'NO_VIDEO_SOURCES') session.playback.error = null;
                }
                runtime.publish(session);
                continue;
              }
              session.entry.pendingHydrate = null;
              if (session.candidates.noSources && session.playback.stage !== 'playing') {
                session.playback.stage = 'unavailable';
                session.playback.error = 'NO_VIDEO_SOURCES';
              } else if (!session.candidates.noSources && (wasNoSources || session.playback.error === 'NO_VIDEO_SOURCES')) {
                if (session.playback.stage === 'unavailable') session.playback.stage = 'idle';
                if (session.playback.error === 'NO_VIDEO_SOURCES') session.playback.error = null;
              }
              runtime.detached(session, (async () => {
                await session.entry.initialization;
                if (session.playback.released || session.browsing.userBrowsedSource) return;
                let completed = false;
                try {
                  if (session.candidates.noSources) {
                    const displayMeta = session.metadata.sources[0] ?? null;
                    if (displayMeta) {
                      session.entry.displayIdentity = displayIdentityFromSourceId(session, displayMeta.id);
                      completed = await browsing.selectSource(session, displayMeta.id, { season: session.browsing.season ?? undefined });
                    } else {
                      browsing.endBrowse(session);
                      session.browsing = { ...session.browsing, sourceId: null, lineId: null, loading: false, refreshing: false, error: null };
                      completed = true;
                    }
                  } else if (session.metadata.sources.length > 0) {
                    const { sourceId, lineId } = browsing.metadataDirectory(session);
                    session.entry.displayIdentity = displayIdentityFromSourceId(session, sourceId);
                    completed = await browsing.selectSource(session, sourceId, { lineId, season: session.browsing.season ?? undefined });
                  } else if (browsing.hasSmartList(session)) {
                    session.entry.displayIdentity = displayIdentityFromSourceId(session, 'smart');
                    completed = await selectSmartDirectory(session, session.browsing.season ?? undefined);
                  } else {
                    const firstSite = browsing.initialSite(session);
                    if (firstSite) {
                      session.entry.displayIdentity = displayIdentityFromSourceId(session, firstSite.result.id);
                      completed = await browsing.selectSource(session, firstSite.result.id, { lineId: firstSite.line?.id });
                    } else {
                      browsing.endBrowse(session);
                      session.browsing = { ...session.browsing, sourceId: null, lineId: null, loading: false, refreshing: false, error: null };
                      completed = true;
                    }
                  }
                } catch (error) {
                  if (cancelled(error) || session.playback.released || session.browsing.userBrowsedSource) return;
                  browsing.endBrowse(session);
                  session.browsing = { ...session.browsing, loading: false, refreshing: false, error: codeOf(error) };
                  completed = true;
                }
                if (session.playback.released || !completed) return;
                settlePendingHydrate(session);
              })());
              continue;
            }
            if (currentPending.siteResults.length === 0 || !session.candidates.sourcesPending) {
              session.entry.pendingHydrate = null;
            }
          }
        }
      }

      if (session.candidates.noSources && session.playback.stage !== 'playing') {
        session.playback.stage = 'unavailable';
        session.playback.error = 'NO_VIDEO_SOURCES';
        runtime.publish(session);
        continue;
      }
      if (!session.candidates.noSources && (wasNoSources || session.playback.error === 'NO_VIDEO_SOURCES')) {
        if (session.playback.stage === 'unavailable') session.playback.stage = 'idle';
        if (session.playback.error === 'NO_VIDEO_SOURCES') session.playback.error = null;
      }
      runtime.publish(session);
      if (freshSources.length > 0 && (wasNoSources || cursorsChanged) &&
          session.sse.attached && !session.playback.stopped &&
          session.candidates.results.length === 0 &&
          !session.browsing.userBrowsedSource &&
          (!session.browsing.sourceId || session.browsing.sourceId.startsWith('meta:')) &&
          !session.candidates.activeSearch) {
        const attachmentId = session.sse.attachmentId;
        const token = {};
        session.candidates.activeSearch = token;
        runtime.detached(session, (async () => {
          try {
            await session.entry.initialization;
            if (!runtime.isActive(session, 'search', token) || !session.sse.attached ||
                session.sse.attachmentId !== attachmentId || session.playback.stopped) return;
            const searchable = session.candidates.sources.filter(value => {
              if (value.enabled === false || value.searchable === false) return false;
              const st = session.candidates.search.get(value.key);
              return st && !st.completed && st.page === 0;
            });
            if (!searchable.length) return;
            await Promise.all(searchable.map(source => {
              const canSchedule = () => runtime.isActive(session, 'search', token);
              if (!canSchedule()) return undefined;
              return raceBudget(candidates.searchPage(session, source, { canSchedule, maxPages: 1 }),
                15_000, runtime.closeSignal);
            }));
            if (runtime.isActive(session, 'search', token) && session.sse.attached &&
                session.sse.attachmentId === attachmentId && !session.playback.stopped &&
                !session.browsing.userBrowsedSource) {
              await browsing.handoffEmptyDirectory(session);
            }
          } finally {
            if (session.candidates.activeSearch === token) session.candidates.activeSearch = null;
          }
        })());
      }
    }
  }

  async function invalidate(domain) {
    if (domain === 'film.video-sources') {
      await refreshSources();
      return;
    }
    const sourceScope = object(domain) && domain.kind === 'source' ? domain : null;
    const accountScope = object(domain) && domain.kind === 'script-account' ? domain : null;
    const matchesSource = source => Boolean(source) && (sourceScope
      ? source.engine === sourceScope.engine &&
        (sourceScope.sourceKey === undefined || source.key === sourceScope.sourceKey) &&
        (sourceScope.installationId === undefined || source.installationId === sourceScope.installationId) &&
        (sourceScope.generation === undefined || source.generation === sourceScope.generation)
      : accountScope ? source.engine === 'cat' && source.installationId === accountScope.installationId &&
        source.generation === accountScope.generation
        : domain === 'source' ? source.engine !== 'pan' : source.key === domain);
    const matchesAccount = provider => Boolean(provider) && (domain === 'pan' || providerFamily(provider) === providerFamily(domain));

    const reloadBrowsingMap = new Map();
    if (accountScope) {
      for (const session of sessions.values()) {
        if (session.playback.released) continue;
        const affectedResults = session.candidates.results.filter(r => matchesSource(r.source));
        if (!affectedResults.length) continue;
        const browsingAffected = Boolean(
          session.browsing.sourceId &&
          (session.browsing.sourceId === 'smart' || affectedResults.some(r => r.id === session.browsing.sourceId)),
        );
        if (!browsingAffected) continue;
        browsing.endBrowse(session);
        if (session.sse.attached && !session.playback.stopped) {
          reloadBrowsingMap.set(session, {
            sourceId: session.browsing.sourceId,
            season: session.browsing.season,
          });
          session.browsing.loading = true;
          session.browsing.error = null;
        }
      }
    }

    for (const session of sessions.values()) {
      if (session.playback.released) continue;
      if (['tmdb', 'douban'].includes(domain)) {
        session.metadata.views.clear();
        session.metadata.sources = session.metadata.sources.filter(r => r.provider !== domain);
        if (session.entry.displayIdentity?.kind === 'metadata' && session.entry.displayIdentity.provider === domain) {
          session.entry.displayIdentity = null;
        }
        if (browsing.reconcileSource(session)) runtime.publish(session);
      }
      await drainShortVideoNeighbors(session, entry => matchesSource(entry.candidate.source) || matchesAccount(entry.candidate.panProvider));
      for (const [key, pending] of session.candidates.pendingNumericSiblings) {
        for (const [id, entry] of pending) if (matchesSource(entry.source)) pending.delete(id);
        if (!pending.size) session.candidates.pendingNumericSiblings.delete(key);
      }
      const affectedResults = session.candidates.results.filter(r => matchesSource(r.source));
      for (const res of affectedResults) {
        for (const [id, cand] of session.candidates.items) {
          if (cand.source.key === res.source.key && cand.detailId === res.source.detailId) session.candidates.items.delete(id);
        }
      }
      if (affectedResults.length) {
        if (accountScope) {
          for (const res of affectedResults) {
            res.detail = null;
            res.baseDetail = null;
            res.recognitionCache = null;
            res.smartMatchCache = null;
            res.state = 'idle';
            res.error = null;
          }
          const saved = reloadBrowsingMap.get(session);
          if (saved && session.browsing.sourceId === saved.sourceId && !session.browsing.activeBrowse) {
            session.browsing.loading = true;
            session.browsing.error = null;
          }
        } else {
          session.candidates.results = session.candidates.results.filter(r => !matchesSource(r.source));
          session.candidates.resultKeys = new Set(session.candidates.results.map(r => r.id));
          if (session.entry.displayIdentity?.kind === 'site' &&
              affectedResults.some(r => r.id === session.entry.displayIdentity.sourceId)) {
            session.entry.displayIdentity = null;
          }
          if (browsing.reconcileSource(session)) runtime.publish(session);
        }
      }
      for (const [id, cand] of session.candidates.items) {
        if (matchesAccount(cand.panProvider)) session.candidates.items.delete(id);
      }
      const selected = session.playback.current;
      if (selected && (matchesSource(selected.candidate.source) || matchesAccount(selected.candidate.panProvider))) {
        await selected.release?.();
        session.playback.current = null;
        if (session.playback.activeResolution === selected.token) {
          session.playback.activeResolution = null;
          session.playback.resolutionWork = null;
        }
        if (session.playback.stage === 'playing' || session.playback.stage === 'resolving') session.playback.stage = 'idle';
      }
      const resolutionCandidate = session.playback.resolvingCandidate;
      const resolutionSourceAffected = Boolean(resolutionCandidate &&
        (matchesSource(resolutionCandidate.source) || matchesAccount(resolutionCandidate.panProvider))) ||
        [...session.candidates.search].some(([sourceKey, cursor]) => cursor.loading &&
          matchesSource(session.candidates.sources.find(value => value.key === sourceKey)));
      if (resolutionSourceAffected) {
        session.playback.activeResolution = null;
        session.playback.resolutionWork = null;
        session.playback.resolvingCandidate = null;
        if (session.playback.stage === 'resolving' || session.playback.stage === 'searching') session.playback.stage = 'idle';
      }
      for (const [sourceKey] of session.candidates.search) {
        const source = session.candidates.sources.find(value => value.key === sourceKey);
        if (source && matchesSource(source)) {
          session.candidates.search.set(sourceKey, { sourceKey, generation: source.generation, page: 0,
            completed: false, loading: false, error: null, seen: new Set() });
          session.candidates.discoveryComplete = false;
        }
      }
      runtime.publish(session);
    }
    await refreshSources();
    for (const [session, saved] of reloadBrowsingMap) {
      if (session.playback.released || session.playback.stopped || !session.sse.attached ||
          session.browsing.sourceId !== saved.sourceId || session.browsing.activeBrowse) {
        continue;
      }
      if (saved.sourceId !== 'smart') {
        const res = session.candidates.results.find(r => r.id === saved.sourceId);
        const live = Boolean(res && session.candidates.sources.some(s =>
          s.key === res.source.key && s.generation === res.source.generation));
        if (!live) {
          session.candidates.results = session.candidates.results.filter(r => r.id !== saved.sourceId);
          session.candidates.resultKeys = new Set(session.candidates.results.map(r => r.id));
          if (session.entry.displayIdentity?.kind === 'site' && session.entry.displayIdentity.sourceId === saved.sourceId) {
            session.entry.displayIdentity = null;
          }
          if (browsing.reconcileSource(session)) runtime.publish(session);
          if (session.entry.resolution === 'loading' || session.playback.stage === 'loading') {
            settlePendingHydrate(session);
          }
          continue;
        }
      }
      runtime.detached(session, (async () => {
        await session.entry.initialization;
        if (session.playback.released || session.playback.stopped || !session.sse.attached ||
            session.browsing.sourceId !== saved.sourceId || session.browsing.activeBrowse) return;
        let completed = false;
        try {
          completed = saved.sourceId === 'smart'
            ? await selectSmartDirectory(session, saved.season ?? undefined)
            : await browsing.selectSource(session, saved.sourceId, { season: saved.season ?? undefined });
        } catch (error) {
          if (cancelled(error) || session.playback.released || session.browsing.sourceId !== saved.sourceId) return;
          session.browsing = {
            ...session.browsing,
            loading: false,
            refreshing: false,
            error: codeOf(error),
          };
          runtime.publish(session);
          completed = true;
        }
        if (completed && !session.playback.released &&
            (session.entry.resolution === 'loading' || session.playback.stage === 'loading')) {
          settlePendingHydrate(session);
        }
      })());
    }
  }

  async function updateSourceDisplay(_engine, _instances) {
    await refreshSources();
  }

  return {
    open,
    initialize,
    isProgressCommitted,
    saveHistory,
    cancelSyncTimer,
    scheduleSyncTimer,
    report,
    stop,
    releaseSession,
    destroySession,
    invalidate,
    updateSourceDisplay,
    refreshSources,
    drainShortVideoNeighbors,
  };
}
