import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { NativeJsonProgram } from '@meowfilm/script-host/native-json';
import { createSnapshotStream } from '@meowfilm/runtime-bridge/sse';
import { setImmediate } from 'node:timers/promises';
import { createSearchCache } from './search-cache.js';
import { identity, clone, codeOf, normalizeWorkKey, object, requireValue, text } from './identity.js';
import { filmRuleFailure, filmRuleTextPrelude } from './rules.js';

const require = createRequire(import.meta.url);
const fingerprint = sources => identity(sources.map(({ aggregateImages, generation, ...source }) => source));
const itemIdentity = item => stringifyJSONValue([item.siteKey, item.detailId]);
const metadataIdentity = item => `${item.tmdbType}:${item.tmdbId}`;
const metadataSearchRequest = query => ({ kind: 'metadata', provider: 'tmdb',
  path: '/3/search/multi', query: { query, page: 1 }, imageSize: 'w500' });
const metadataDetailRequest = item => ({ kind: 'metadata', provider: 'tmdb',
  path: `/3/${item.tmdbType}/${item.tmdbId}`, query: {}, imageSize: 'original' });
const TMDB_DETAIL_FIELDS = ['title', 'original_title', 'name', 'original_name', 'release_date',
  'first_air_date', 'backdrop_path', 'status', 'seasons', 'next_episode_to_air'];
const detailPayload = payload => payload && typeof payload === 'object' && !Array.isArray(payload)
  ? Object.fromEntries(TMDB_DETAIL_FIELDS
    .filter(key => payload[key] !== undefined).map(key => [key, payload[key]]))
  : payload;
const members = card => card.aggregateItems?.length ? card.aggregateItems
  : card.sourceKind === 'site' ? [card] : [];
const rawSelection = card => card.sourceKind === 'site' && card.displayKey.startsWith('site:');

const settle = async works => {
  const results = await Promise.allSettled(works);
  const failure = results.find(result => result.status === 'rejected');
  if (failure) throw failure.reason;
};

/**
 * Owns search scheduling and clean card projections inside Node.
 * Shares `film.data` 1h search/metadata cache in-process with `film.playback`,
 * never dumping cacheEntries or raw spider rows to UI clients.
 */
export function createFilmSearchService({ data, rules, catalog, sourceRegistry, dataRoot, openDatabase, debug = null }) {
  requireValue(catalog && typeof catalog.searchCards === 'function' && sourceRegistry);
  const processor = new NativeJsonProgram([filmRuleTextPrelude, readFileSync(require.resolve('@meowfilm/film-search'), 'utf8')].join('\n'), {
    debug,
    name: 'film-search',
  });
  const cache = createSearchCache(dataRoot, openDatabase);
  const opening = new Map(), byKey = new Map();
  const sessions = new Map(), jobs = new Set();
  let closed = false, closing;

  function get(id) {
    requireValue(!closed, 'CLOSED');
    const session = sessions.get(id);
    requireValue(session && !session.released, 'SESSION_NOT_FOUND');
    return session;
  }
  function active(session, runToken) {
    return session.activeRun === runToken && !session.closed;
  }
  function admitted(session, runToken) {
    requireValue(active(session, runToken), 'CANCELLED');
  }
  function options(session, runToken) {
    return { signal: session.controller.signal, canSchedule: () => active(session, runToken) };
  }
  function canLoadMore(session) {
    return session.siteState !== 'failed' &&
      session.cursors.some(cursor => !cursor.ended && !cursor.failed);
  }
  function snapshot(session) {
    return {
      sessionId: session.id,
      query: session.query,
      queryKey: session.queryKey,
      rulesRevision: session.ruleSnapshot.revision,
      round: session.round,
      sequence: session.sequence,
      siteState: session.siteState,
      metadataState: session.metadataState,
      sitesCompleted: session.cursors.filter(c => !c.recovery && (c.ended || c.failed || (c.confirmedPage >= 1 && c.page > c.confirmedPage))).length,
      sitesTotal: session.cursors.length,
      metadataError: session.metadataError ?? null,
      error: session.error ?? null,
      loading: session.loading,
      hasMore: !session.loading && !session.stopped && !session.invalidated &&
        session.firstRoundSettled && canLoadMore(session),
      noSources: session.cursors.length === 0,
      sourcesPending: Boolean(session.sourcesPending),
      sourcesFingerprint: session.sourcesFingerprint,
      invalidated: session.invalidated,
      cards: clone(session.cleanCards),
      rawCards: clone(session.cleanRawCards),
    };
  }
  function publish(session, { force = false } = {}) {
    if (closed || session.released || (!force && session.stopped)) return;
    session.sequence++;
    for (const listener of [...session.listeners]) listener();
  }
  function track(work) {
    jobs.add(work);
    work.then(() => jobs.delete(work), () => jobs.delete(work));
    return work;
  }
  async function invoke(session, runToken, input, activeCheck = () => active(session, runToken)) {
    requireValue(activeCheck(), 'CANCELLED');
    let value;
    try {
      value = await processor.invoke(input, { signal: session.controller.signal });
    } catch (error) {
      requireValue(activeCheck(), 'CANCELLED');
      throw filmRuleFailure(error);
    }
    requireValue(activeCheck(), 'CANCELLED');
    return value;
  }

  function project(session, runToken, independent = false) {
    const isProjectActive = () => independent
      ? !closed && !session.released && !session.invalidated && !session.stopped && !session.loading
      : active(session, runToken);
    if (session.projectWork) {
      session.projectDirty = true;
      return session.projectWork;
    }
    const work = (async () => {
      do {
        await setImmediate();
        session.projectDirty = false;
        requireValue(isProjectActive(), 'CANCELLED');
        const value = await invoke(session, runToken, {
          operation: 'display',
          query: session.query,
          aggregateRules: session.ruleSnapshot.rules.aggregateRegexRules,
          seasonRules: session.ruleSnapshot.rules.seasonRules,
          siteItems: session.siteItems.map(({ raw, ...item }) => item),
          tmdbItems: session.tmdbItems.slice(),
          siteOrder: session.cursors.map(cursor => cursor.source.key),
          searchCoverSite: session.coverSite,
          previousPosters: session.lockedPosters,
          previousOrder: session.order,
          previousRawOrder: session.rawOrder,
        }, isProjectActive);
        requireValue(isProjectActive(), 'CANCELLED');
        session.cards = value.cards;
        session.rawCards = value.rawCards;
        for (const card of session.cards) if (card.sourceKind !== 'tmdb' && card.poster) session.lockedPosters[card.displayKey] = card.poster;
        session.cleanCards = catalog.searchCards(value.cards);
        session.cleanRawCards = catalog.searchCards(value.rawCards);
        for (const card of [...session.cards, ...session.rawCards]) session.selections.set(card.displayKey, card);
        publish(session);
        if (!independent) checkpoint(session);
      } while (session.projectDirty && isProjectActive());
    })();
    session.projectWork = work;
    void work.finally(() => { if (session.projectWork === work) session.projectWork = null; }).catch(() => {});
    return work;
  }

  // Keep only the latest pending projection while SQLite is writing the previous one.
  const CHECKPOINT_THROTTLE_MS = 1800;
  function clearCheckpointTimer(session) {
    if (session.checkpointTimer) {
      clearTimeout(session.checkpointTimer);
      session.checkpointTimer = null;
    }
  }
  function flushCheckpoint(session) {
    clearCheckpointTimer(session);
    if (session.invalidated || session.released) return;
    if (session.saving) {
      session.writePending = true;
      return;
    }
    session.saving = track(Promise.resolve().then(async () => {
      do {
        session.writePending = false;
        if (session.invalidated) break;
        try {
          await cache.save(session);
        } catch (error) {
          session.error = codeOf(error);
          publish(session);
          debug?.emit({ level: 'error', cat: 'search', sub: 'film.search', event: 'search.cache.error', error });
        }
      } while (session.writePending && !session.invalidated);
      session.saving = null;
    }));
  }
  function checkpoint(session, { immediate = false } = {}) {
    if (session.invalidated || session.released) {
      clearCheckpointTimer(session);
      return;
    }
    if (immediate) {
      flushCheckpoint(session);
      return;
    }
    if (session.checkpointTimer) return;
    session.checkpointTimer = setTimeout(() => {
      session.checkpointTimer = null;
      flushCheckpoint(session);
    }, CHECKPOINT_THROTTLE_MS);
    session.checkpointTimer.unref?.();
  }

  function display(session, runToken) {
    return project(session, runToken);
  }

  async function readPages(session, runToken, cursors) {
    if (!cursors.length) {
      if (session.siteState !== 'failed') session.siteState = 'completed';
      return;
    }
    session.siteState = 'loading';
    let succeeded = 0, unsupported = 0;
    try {
      await settle(cursors.map(async cursor => {
        cursor.recovery = true;
        try {
          let read = cursor.pages.get(cursor.page);
          if (!read) {
            let value;
            try {
              value = await data.search(cursor.source, session.query, cursor.page, options(session, runToken));
            } catch (error) {
              admitted(session, runToken);
              if (error.code === 'STALE_SOURCE') throw error;
              if (error.code === 'UNSUPPORTED_OPERATION' || error.code === 'CAPABILITY_UNAVAILABLE') {
                cursor.ended = true;
                unsupported++;
              } else {
                cursor.failed = true;
              }
              cursor.recovery = false;
              debug?.emit({ level: 'debug', cat: 'search', sub: 'film.search', event: 'search.page.error',
                data: { sessionId: session.id, sourceKey: cursor.source.key, page: cursor.page, code: codeOf(error) } });
              publish(session);
              return;
            }
            admitted(session, runToken);
            read = { value }; cursor.pages.set(cursor.page, read);
          }
          const mapped = await invoke(session, runToken, {
            operation: 'site',
            query: session.query,
            aggregateRules: session.ruleSnapshot.rules.aggregateRegexRules,
            seasonRules: session.ruleSnapshot.rules.seasonRules,
            site: {
              siteKey: cursor.source.key,
              siteId: cursor.source.siteId,
              installationId: cursor.source.installationId,
              generation: cursor.source.generation,
              siteName: cursor.source.name,
              order: cursor.source.order ?? cursor.order,
            },
            page: cursor.page,
            payload: read.value.raw,
          });
          let added = 0;
          for (const item of mapped.items) {
            const key = itemIdentity(item);
            if (session.identities.has(key)) continue;
            session.identities.set(key, item); session.siteItems.push(item); added++;
          }
          cursor.confirmedPage = cursor.page;
          cursor.ended = !mapped.hasMore || !mapped.explicitPageCount && added === 0;
          cursor.failed = false; cursor.page++; cursor.recovery = false; succeeded++;
          await display(session, runToken);
        } catch (error) {
          admitted(session, runToken);
          cursor.recovery = false;
          if (error.code === 'STALE_SOURCE') invalidateSession(session);
          throw error;
        }
      }));
      admitted(session, runToken);
      session.siteState = (succeeded || unsupported === cursors.length) ? 'completed' : 'failed';
    } catch (error) {
      if (active(session, runToken)) session.siteState = 'failed';
      throw error;
    } finally {
      if (active(session, runToken)) publish(session);
    }
  }

  async function metadataRead(session, runToken, request) {
    admitted(session, runToken);
    const key = stringifyJSONValue(request);
    let read = session.metadataReads.get(key);
    if (!read) {
      const value = await data.metadata(request.provider, request.path, request.query,
        { ...options(session, runToken), imageSize: request.imageSize });
      admitted(session, runToken);
      read = { value }; session.metadataReads.set(key, read);
    }
    return read.value;
  }

  async function readMetadata(session, runToken) {
    const configured = await data.isMetadataConfigured('tmdb', { signal: session.controller.signal });
    admitted(session, runToken);
    if (!configured) {
      session.metadataState = 'unavailable';
      return;
    }
    session.metadataState = 'loading';
    session.metadataError = null;
    try {
      if (!session.metadataSearchCompleted) {
        if (session.metadataSearch === null) {
          try {
            session.metadataSearch = await metadataRead(session, runToken, metadataSearchRequest(session.query));
          } catch (error) {
            admitted(session, runToken);
            if (error.code === 'STALE_METADATA') { invalidateSession(session); throw error; }
            session.metadataState = ['CAPABILITY_UNAVAILABLE', 'NOT_CONFIGURED'].includes(error.code)
              ? 'unavailable' : 'failed';
            session.metadataError = codeOf(error);
            debug?.emit({ level: 'warn', cat: 'search', sub: 'film.search', event: 'search.metadata.error',
              data: { sessionId: session.id, query: session.query, code: session.metadataError }, error });
            return;
          }
          session.metadataQuery = session.query;
        }
        let payload = session.metadataSearch;
        if (payload.results.length === 0) {
          const fallback = await invoke(session, runToken, { operation: 'fallback', query: session.query });
          if (fallback.query) {
            let next;
            try {
              next = await metadataRead(session, runToken, metadataSearchRequest(fallback.query));
            } catch (error) {
              admitted(session, runToken);
              if (error.code === 'STALE_METADATA') { invalidateSession(session); throw error; }
              session.metadataState = ['CAPABILITY_UNAVAILABLE', 'NOT_CONFIGURED'].includes(error.code)
                ? 'unavailable' : 'failed';
              session.metadataError = codeOf(error);
              debug?.emit({ level: 'warn', cat: 'search', sub: 'film.search', event: 'search.metadata.error',
                data: { sessionId: session.id, query: session.query, code: session.metadataError }, error });
              return;
            }
            if (next.results.length) {
              payload = next; session.metadataQuery = fallback.query;
            }
          }
        }
        session.metadataSearch = payload; session.metadataSearchCompleted = true;
      }
      if (!session.tmdbMapped) {
        const mapped = await invoke(session, runToken,
          { operation: 'tmdb', query: session.query, payload: session.metadataSearch });
        session.tmdbItems = mapped.items; session.tmdbMapped = true;
      }
      await display(session, runToken);
      const pendingDetails = session.tmdbItems.slice().filter(item =>
        item.tmdbType === 'tv' && !session.detailCompleted.has(metadataIdentity(item)));
      await settle(pendingDetails.map(async item => {
        const key = metadataIdentity(item);
        try {
          let payload = session.details.get(key);
          if (!session.details.has(key)) {
            payload = await metadataRead(session, runToken, metadataDetailRequest(item));
            session.details.set(key, payload);
          }
          const enhanced = await invoke(session, runToken, { operation: 'detail', item,
            payload: detailPayload(payload),
            today: new Date(Date.now() + 8 * 3_600_000).toISOString().slice(0, 10) });
          const index = session.tmdbItems.findIndex(row => metadataIdentity(row) === key);
          if (index >= 0) session.tmdbItems[index] = enhanced;
          session.detailCompleted.add(key);
          await display(session, runToken);
        } catch (error) {
          if (['CANCELLED', 'CLOSED'].includes(error?.code)) throw error;
          admitted(session, runToken);
          session.detailCompleted.add(key);
          debug?.emit({ level: 'warn', cat: 'search', sub: 'film.search', event: 'search.detail.error',
            data: { sessionId: session.id, tmdbType: item.tmdbType, tmdbId: item.tmdbId, code: codeOf(error) } });
        }
      }));
      admitted(session, runToken);
      session.metadataState = 'completed';
    } catch (error) {
      if (active(session, runToken)) {
        session.metadataState = 'failed';
        session.metadataError = codeOf(error);
        debug?.emit({ level: 'warn', cat: 'search', sub: 'film.search', event: 'search.metadata.error',
          data: { sessionId: session.id, query: session.query, code: session.metadataError }, error });
      }
      throw error;
    } finally {
      if (active(session, runToken)) publish(session);
    }
  }

  function start(session, mode) {
    requireValue(!session.invalidated, 'STALE_SESSION');
    if (session.loading) return session.work;
    session.controller = new AbortController();
    session.stopped = false; session.loading = true; session.error = null;
    const runToken = {};
    session.activeRun = runToken;
    if (mode !== 'resume' || session.round === 0) session.round++;
    if (mode !== 'resume') for (const cursor of session.cursors) if (!cursor.ended && !cursor.failed) cursor.recovery = true;
    publish(session);
    session.work = track((async () => {
      try {
        const cursors = session.cursors.filter(cursor => !cursor.ended &&
          (mode !== 'resume' || cursor.recovery));
        const metadataPending = ['idle', 'loading'].includes(session.metadataState) ||
          mode === 'more' && session.metadataState === 'failed';
        await settle([readPages(session, runToken, cursors),
          metadataPending ? readMetadata(session, runToken) : Promise.resolve()]);
        admitted(session, runToken);
        try {
          await project(session, runToken);
          admitted(session, runToken);
          if (session.cursors.every(cursor => cursor.ended)) session.siteState = 'completed';
          session.firstRoundSettled = true;
          session.order = session.cards.map(item => item.displayKey);
          session.rawOrder = session.rawCards.map(item => item.displayKey);
        } catch (error) {
          if (active(session, runToken)) {
            if (session.siteState === 'completed') session.siteState = 'failed';
          }
          throw error;
        }
      } catch (error) {
        if (active(session, runToken)) session.error = codeOf(error);
      } finally {
        if (session.activeRun === runToken && !session.closed) {
          session.loading = false; publish(session); checkpoint(session, { immediate: true });
        }
      }
    })());
    return session.work;
  }

  async function open(input, { signal } = {}) {
    requireValue(!closed, 'CLOSED');
    requireValue(object(input) && text(input.query));
    const queryKey = normalizeWorkKey(input.query);
    let session;
    for (let attempt = 0; attempt < 2; attempt++) {
      let pending = opening.get(queryKey);
      if (!pending) {
        pending = track(prepare(input, queryKey, () => opening.get(queryKey) === pending).finally(() => {
          if (opening.get(queryKey) === pending) opening.delete(queryKey);
        }));
        opening.set(queryKey, pending);
      }
      try {
        session = await pending;
        requireValue(!closed, 'CLOSED');
        if (signal?.aborted) {
          queueMicrotask(() => recycle(session));
          requireValue(false, 'CANCELLED');
        }
        requireValue(!session.invalidated && !session.released, 'STALE_SESSION');
        break;
      } catch (error) {
        if (attempt === 0 && error?.code === 'STALE_SESSION' && !closed && !signal?.aborted) continue;
        throw error;
      }
    }
    const attachmentId = randomUUID();
    session.attachments.set(attachmentId, true);
    if (session.stopped) resume(session);
    return { ...snapshot(session), attachmentId };
  }

  async function prepare(input, queryKey, current) {
    const [{ sources: allSources, pending: sourcesPending }, ruleSnapshot, tmdbFingerprint] = await Promise.all([
      sourceRegistry.liveSourcesState(), rules.snapshot(), data.tmdbRevision(),
    ]);
    requireValue(!closed, 'CLOSED');
    const sources = allSources.filter(source => source.enabled !== false && source.searchable !== false);
    const sourcesFingerprint = fingerprint(sources);
    const cacheKey = identity(queryKey, sourcesFingerprint, ruleSnapshot.revision, tmdbFingerprint);
    requireValue(current(), 'STALE_SESSION');
    const existing = byKey.get(cacheKey);
    if (existing) {
      if (existing.sourcesPending !== Boolean(sourcesPending)) {
        existing.sourcesPending = Boolean(sourcesPending);
        publish(existing);
      }
      return existing;
    }
    const session = {
      id: randomUUID(), attachments: new Map(), cacheKey, sourcesFingerprint, tmdbFingerprint,
      sourcesPending: Boolean(sourcesPending),
      query: input.query.trim(),
      queryKey,
      ruleSnapshot,
      cursors: sources.map((source, order) => ({
        source, order, page: 1, confirmedPage: 0, ended: false, failed: false, recovery: true, pages: new Map(),
      })),
      coverSite: sources.find(source => source.aggregateImages)?.key ?? '',
      round: 0, firstRoundSettled: false, sequence: 0, activeRun: null,
      lockedPosters: Object.create(null),
      controller: new AbortController(), work: Promise.resolve(),
      stopped: false, released: false, invalidated: false, loading: false,
      siteState: 'idle', metadataState: 'idle', siteItems: [], tmdbItems: [],
      metadataSearch: null, metadataQuery: input.query.trim(), metadataSearchCompleted: false,
      tmdbMapped: false, details: new Map(), detailCompleted: new Set(), metadataReads: new Map(),
      cards: [], rawCards: [], cleanCards: [], cleanRawCards: [], order: [], rawOrder: [], identities: new Map(),
      selections: new Map(), listeners: new Set(),
    };
    const restored = await cache.restore(session);
    if (restored) await project(session, null, true);
    requireValue(!closed, 'CLOSED');
    requireValue(current(), 'STALE_SESSION');
    sessions.set(session.id, session);
    byKey.set(cacheKey, session);
    debug?.emit({ level: 'info', cat: 'search', sub: 'film.search', event: 'search.open',
      data: { sessionId: session.id, query: session.query, sourceCount: sources.length, restored } });
    if (!restored) start(session, 'first');
    else if (session.cursors.some(c => c.recovery) || session.siteState === 'loading' || !session.firstRoundSettled ||
        ['idle', 'loading'].includes(session.metadataState)) start(session, 'resume');
    return session;
  }

  function resume(session) {
    if (session.cursors.some(c => c.recovery) || session.siteState === 'loading' || !session.firstRoundSettled ||
        ['idle', 'loading'].includes(session.metadataState)) {
      start(session, 'resume');
    } else {
      session.stopped = false;
      publish(session);
    }
  }

  function stop(session) {
    session.activeRun = null;
    session.projectWork = null;
    const hadPendingCheckpoint = Boolean(session.checkpointTimer);
    if (session.stopped) {
      if (hadPendingCheckpoint) checkpoint(session, { immediate: true });
      return false;
    }
    const unfinished = session.loading;
    session.stopped = true;
    session.loading = false;
    if (unfinished || hadPendingCheckpoint) checkpoint(session, { immediate: true });
    publish(session, { force: true });
    return true;
  }

  function invalidateSession(session) {
    const alreadyInvalidated = session.invalidated;
    session.invalidated = true;
    clearCheckpointTimer(session);
    if (byKey.get(session.cacheKey) === session) byKey.delete(session.cacheKey);
    const published = stop(session);
    session.controller.abort();
    if (!published && !alreadyInvalidated) publish(session, { force: true });
  }

  async function command(input) {
    const session = get(input.sessionId);
    requireValue(!session.invalidated || input.action === 'stop', 'STALE_SESSION');
    requireValue(['more', 'stop', 'resume'].includes(input.action));
    if (input.action === 'stop' || input.action === 'resume') {
      requireValue(session.attachments.has(input.attachmentId), 'SESSION_NOT_FOUND');
      if (input.action === 'stop') {
        session.attachments.set(input.attachmentId, false);
        if (![...session.attachments.values()].some(Boolean)) stop(session);
      } else {
        session.attachments.set(input.attachmentId, true);
        if (session.stopped) resume(session);
      }
    } else if (!session.loading && !session.stopped && session.firstRoundSettled && canLoadMore(session)) {
      start(session, 'more');
    }
    return snapshot(session);
  }

  /**
   * Internal single-direction search -> playback handoff inside Node.
   * Returns matched group items, raw card selection intent, and cross-query display attachments.
   */
  function resolveEntry(reference) {
    if (!object(reference) || !text(reference.sessionId)) return null;
    const session = sessions.get(reference.sessionId);
    if (!session || session.released || session.invalidated) return null;
    const selectionId = text(reference.selectionId);
    if (!selectionId) return null;
    const selected = session.selections.get(selectionId);
    if (!selected) return null;

    const isRaw = rawSelection(selected);
    const keyword = text(selected.keyword) || text(selected.aggregateContentKey) || text(selected.title);
    const targetWorkKey = normalizeWorkKey(keyword);
    const queryWorkKey = session.queryKey;

    const workCard = session.cards.find(c => c.displayKey === `work:${targetWorkKey}`) ?? null;
    const tmdbCarrier = selected.sourceKind === 'tmdb'
      ? selected
      : (workCard?.sourceKind === 'tmdb' ? workCard : null);

    const matchesTargetWork = item => item.groupKey === targetWorkKey ||
      normalizeWorkKey(item.keyword || item.aggregateContentKey || item.title) === targetWorkKey;
    const groupItems = [];
    const groupItemKeys = new Set();
    const resolvedAggregateItems = Array.isArray(selected.aggregateItems) ? selected.aggregateItems : (Array.isArray(workCard?.aggregateItems) ? workCard.aggregateItems : []);
    for (const item of [...resolvedAggregateItems, ...session.siteItems]) {
      if (!matchesTargetWork(item)) continue;
      const key = itemIdentity(item);
      if (groupItemKeys.has(key)) continue;
      groupItemKeys.add(key);
      const base = session.identities.get(key);
      if (base) groupItems.push({ ...base, seasonHint: item.seasonHint, seasonHintLabel: item.seasonHintLabel, keyword: item.keyword, groupKey: item.groupKey, contentKind: item.contentKind });
    }

    // Cross-query attachment: e.g. searched "仙逆" and clicked "仙逆高清" -> attach "仙逆" items for display only.
    const crossQueryItems = queryWorkKey && queryWorkKey !== targetWorkKey
      ? session.siteItems.filter(item =>
        normalizeWorkKey(item.keyword || item.aggregateContentKey || item.title) === queryWorkKey)
      : [];

    const sameKeywordSearch = Boolean(queryWorkKey && queryWorkKey === targetWorkKey && !session.invalidated);
    const searchCursors = sameKeywordSearch
      ? session.cursors.map(cursor => ({
        sourceKey: cursor.source.key,
        page: cursor.confirmedPage,
        completed: cursor.ended,
      }))
      : [];

    return {
      query: session.query,
      isRaw,
      keyword,
      seasonHint: Number.isSafeInteger(selected.seasonHint) && selected.seasonHint > 0 ? selected.seasonHint : undefined,
      selectedSite: isRaw ? {
        sourceKey: selected.siteKey,
        detailId: selected.detailId,
        rawTitle: selected.rawTitle || selected.title,
        remark: selected.textBadge,
        seasonHint: selected.seasonHint,
      } : null,
      tmdb: tmdbCarrier ? {
        kind: tmdbCarrier.tmdbType,
        id: tmdbCarrier.tmdbId,
        detail: session.details.get(metadataIdentity(tmdbCarrier)) ?? null,
      } : null,
      groupItems: clone(groupItems),
      crossQueryItems: clone(crossQueryItems),
      searchCursors,
      ruleSnapshot: session.ruleSnapshot,
    };
  }

  function events(id, after = -1, signal) {
    const session = get(id);
    requireValue(Number.isSafeInteger(after) && after >= -1);
    const stream = createSnapshotStream({
      listeners: session.listeners,
      isClosed: () => closed || session.released,
      getSequence: () => session.sequence,
      getSnapshot: () => snapshot(session),
      after,
      signal,
    });
    stream.body.once('close', () => recycle(session));
    return stream;
  }

  function recycle(session) {
    if (session.attachments.size || session.listeners.size || session.released) return;
    stop(session);
    if (session.saving) {
      void session.saving.then(() => recycle(session));
      return;
    }
    clearCheckpointTimer(session);
    session.closed = true;
    session.released = true;
    sessions.delete(session.id);
    if (byKey.get(session.cacheKey) === session) byKey.delete(session.cacheKey);
  }

  async function release(input) {
    const session = get(input.sessionId);
    requireValue(session.attachments.delete(input.attachmentId), 'SESSION_NOT_FOUND');
    if (![...session.attachments.values()].some(Boolean)) stop(session);
    recycle(session);
    await session.saving;
    return { released: true };
  }

  async function invalidate(domain) {
    const affected = [...sessions.values()].filter(session => domain === 'tmdb' || domain === 'film.rules' ||
      domain === 'film.video-sources' ||
      session.cursors.some(({ source }) => domain === 'source' ||
        typeof domain === 'string' && source.key === domain ||
        object(domain) && (domain.kind === 'source' || domain.kind === 'script-account') &&
          source.engine === (domain.kind === 'script-account' ? 'cat' : domain.engine) &&
          (domain.installationId === undefined || source.installationId === domain.installationId) &&
          (domain.generation === undefined || source.generation === domain.generation)));
    for (const session of affected) invalidateSession(session);
    const newlyInvalidated = new Set(affected);
    if (affected.length || ['source', 'film.video-sources', 'film.rules', 'tmdb'].includes(domain) ||
        ['source', 'script-account'].includes(domain?.kind)) {
      opening.clear();
      // A worker generation belongs to live sessions only. Persistent entries
      // already key on script contents, searchable sites and saved accounts.
      if (domain?.kind === 'source' ? domain.routingChanged : !domain?.initialSync) await cache.clear();
    }
    if ((domain === 'source' || domain?.kind === 'source') &&
        [...sessions.values()].some(session => !session.released && !session.invalidated)) {
      const liveBefore = [...sessions.values()].filter(session => !session.released && !session.invalidated);
      await videoSourcesChanged();
      for (const session of liveBefore) {
        if (session.invalidated) newlyInvalidated.add(session);
      }
    }
    await Promise.allSettled([...newlyInvalidated].map(session => session.work));
  }

  const sameSearchSource = (before, after) => {
    const oldSource = { ...before }, newSource = { ...after };
    delete oldSource.aggregateImages;
    delete newSource.aggregateImages;
    return stringifyJSONValue(oldSource) === stringifyJSONValue(newSource);
  };

  async function videoSourcesChanged() {
    opening.clear();
    if (!sessions.size) return;
    const { sources: allSources, pending } = await sourceRegistry.liveSourcesState();
    const sources = allSources.filter(source => source.enabled !== false && source.searchable !== false);
    const coverSite = sources.find(source => source.aggregateImages)?.key ?? '';
    // liveSources can be a partial set while workers and account sync start.
    // Match the full fingerprint on open; TTL and LRU retire unused sets.
    const work = [];
    for (const session of sessions.values()) {
      if (session.released || session.invalidated) continue;
      const cursors = session.cursors;
      const sameSources = cursors.length === sources.length &&
        cursors.every((cursor, index) => sameSearchSource(cursor.source, sources[index]));
      if (!sameSources) {
        invalidateSession(session);
        continue;
      }
      for (let index = 0; index < cursors.length; index++) cursors[index].source = sources[index];
      const pendingChanged = Boolean(session.sourcesPending) !== Boolean(pending);
      if (pendingChanged) session.sourcesPending = Boolean(pending);
      if (session.coverSite === coverSite) {
        if (pendingChanged) publish(session);
        continue;
      }
      session.coverSite = coverSite;
      session.lockedPosters = Object.create(null);
      if (session.loading && session.activeRun) {
        work.push(display(session, session.activeRun).catch(error => {
          if (error?.code !== 'CANCELLED') throw error;
        }));
      } else if (!session.loading && !session.stopped) {
        work.push(project(session, null, true).catch(error => {
          if (error?.code !== 'CANCELLED') throw error;
        }));
      } else if (pendingChanged) {
        publish(session);
      }
    }
    await settle(work);
  }

  return {
    ready: cache.ready, open, command, resolveEntry, release, events, invalidate, videoSourcesChanged,
    has: id => sessions.has(id),
    snapshot: input => snapshot(get(input.sessionId)),
    diagnostics() {
      let activeEventStreams = 0;
      for (const session of sessions.values()) activeEventStreams += session.listeners.size;
      return {
        closed,
        activeSessions: sessions.size,
        activeJobs: jobs.size,
        activeEventStreams,
        program: processor.stats(),
      };
    },
    close() {
      return closing ??= (async () => {
        for (const session of sessions.values()) {
          clearCheckpointTimer(session);
          stop(session); session.released = true;
          session.closed = true;
          session.controller.abort();
          for (const listener of [...session.listeners]) listener();
        }
        closed = true;
        await Promise.allSettled([...jobs]);
        sessions.clear();
        byKey.clear();
        await Promise.all([processor.close(), cache.close()]);
      })();
    },
  };
}
