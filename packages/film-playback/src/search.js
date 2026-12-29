import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { NativeJsonProgram } from '@meowfilm/script-host/native-json';
import { createSnapshotStream } from '@meowfilm/runtime-bridge/sse';
import { clone, codeOf, normalizeWorkKey, object, requireValue, text } from './identity.js';
import { filmRuleFailure } from './rules.js';

const require = createRequire(import.meta.url);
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
export function createFilmSearchService({ data, rules, catalog, sourceRegistry, debug = null }) {
  requireValue(catalog && typeof catalog.searchCards === 'function' && sourceRegistry);
  const processor = new NativeJsonProgram(readFileSync(require.resolve('@meowfilm/film-search'), 'utf8'), {
    debug,
    name: 'film-search',
  });
  const sessions = new Map(), jobs = new Set();
  let closed = false, closing;

  function get(id) {
    requireValue(!closed, 'CLOSED');
    const session = sessions.get(id);
    requireValue(session && !session.released, 'NOT_FOUND');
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
      rulesRevision: session.ruleSnapshot.revision,
      round: session.round,
      sequence: session.sequence,
      siteState: session.siteState,
      metadataState: session.metadataState,
      sitesCompleted: session.cursors.filter(c => !c.recovery && (c.ended || c.failed || (c.confirmedPage >= 1 && c.page > c.confirmedPage))).length,
      sitesTotal: session.cursors.length,
      metadataError: session.metadataError ?? null,
      loading: session.loading,
      hasMore: !session.loading && !session.stopped && !session.invalidated &&
        session.firstRoundSettled && canLoadMore(session),
      noSources: session.cursors.length === 0,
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
        session.projectDirty = false;
        requireValue(isProjectActive(), 'CANCELLED');
        const value = await invoke(session, runToken, {
          operation: 'display',
          query: session.query,
          aggregateRules: session.ruleSnapshot.rules.aggregateRegexRules,
          seasonRules: session.ruleSnapshot.rules.seasonRules,
          siteItems: session.siteItems.slice(),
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
      } while (session.projectDirty && isProjectActive());
    })();
    session.projectWork = work;
    void work.finally(() => { if (session.projectWork === work) session.projectWork = null; }).catch(() => {});
    return work;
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
      await Promise.all(cursors.map(async cursor => {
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
            session.identities.add(key); session.siteItems.push(item); added++;
          }
          cursor.confirmedPage = cursor.page;
          cursor.ended = !mapped.hasMore || !mapped.explicitPageCount && added === 0;
          cursor.failed = false; cursor.page++; cursor.recovery = false; succeeded++;
          if (session.awaitingMetadataSearch && !session.tmdbMapped) publish(session);
          else await display(session, runToken);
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
    const releaseMetadataGate = () => {
      if (session.activeRun === runToken) session.awaitingMetadataSearch = false;
    };
    try {
    if (!await data.isMetadataConfigured('tmdb', { signal: session.controller.signal })) {
      session.metadataState = 'unavailable';
      releaseMetadataGate();
      if (session.siteItems.length > 0 && active(session, runToken)) await display(session, runToken);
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
            releaseMetadataGate();
            if (session.siteItems.length > 0 && active(session, runToken)) await display(session, runToken);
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
              releaseMetadataGate();
              if (session.siteItems.length > 0 && active(session, runToken)) await display(session, runToken);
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
        releaseMetadataGate();
      }
      await display(session, runToken);
      const pendingDetails = session.tmdbItems.slice().filter(item =>
        item.tmdbType === 'tv' && !session.detailCompleted.has(metadataIdentity(item)));
      await Promise.all(pendingDetails.map(async item => {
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
          void display(session, runToken);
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
      releaseMetadataGate();
      if (active(session, runToken)) publish(session);
    }
    } finally { releaseMetadataGate(); }
  }

  function start(session, mode) {
    requireValue(!session.invalidated, 'STALE_SESSION');
    if (session.loading) return session.work;
    session.controller = new AbortController();
    session.stopped = false; session.loading = true;
    const runToken = {};
    session.activeRun = runToken;
    if (mode !== 'resume' || session.round === 0) session.round++;
    if (mode !== 'resume') for (const cursor of session.cursors) if (!cursor.ended && !cursor.failed) cursor.recovery = true;
    publish(session);
    session.work = track((async () => {
      try {
        const cursors = session.cursors.filter(cursor => !cursor.ended &&
          (mode !== 'resume' || cursor.recovery));
        const metadataPending = ['idle', 'loading', 'cancelled'].includes(session.metadataState) ||
          mode === 'more' && session.metadataState === 'failed';
        session.awaitingMetadataSearch = Boolean(metadataPending && !session.firstRoundSettled && !session.tmdbMapped);
        await settle([readPages(session, runToken, cursors),
          metadataPending ? readMetadata(session, runToken) : Promise.resolve()]);
        admitted(session, runToken);
        try {
          await project(session, runToken);
          if (session.cursors.every(cursor => cursor.ended)) session.siteState = 'completed';
          if (active(session, runToken)) session.firstRoundSettled = true;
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
          session.order = session.cards.map(item => item.displayKey);
          session.rawOrder = session.rawCards.map(item => item.displayKey);
          session.loading = false; publish(session);
        }
      }
    })());
    return session.work;
  }

  async function open(input, { signal } = {}) {
    requireValue(!closed, 'CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
    requireValue(object(input) && text(input.query));
    const allSources = await sourceRegistry.liveSources({ signal });
    const sources = allSources.filter(source => source.enabled !== false && source.searchable !== false);
    const ruleSnapshot = await rules.snapshot();
    requireValue(!closed, 'CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
    const session = {
      id: randomUUID(),
      query: input.query.trim(),
      ruleSnapshot,
      cursors: sources.map((source, order) => ({
        source, order, page: 1, confirmedPage: 0, ended: false, failed: false, recovery: true, pages: new Map(),
      })),
      coverSite: sources.find(source => source.aggregateImages)?.key ?? '',
      round: 0, firstRoundSettled: false, sequence: 0, activeRun: null, awaitingMetadataSearch: false,
      lockedPosters: Object.create(null),
      controller: new AbortController(), work: Promise.resolve(),
      stopped: false, released: false, invalidated: false, loading: false,
      siteState: 'idle', metadataState: 'idle', siteItems: [], tmdbItems: [],
      metadataSearch: null, metadataQuery: input.query.trim(), metadataSearchCompleted: false,
      tmdbMapped: false, details: new Map(), detailCompleted: new Set(), metadataReads: new Map(),
      cards: [], rawCards: [], cleanCards: [], cleanRawCards: [], order: [], rawOrder: [], identities: new Set(),
      selections: new Map(), listeners: new Set(),
    };
    sessions.set(session.id, session);
    debug?.emit({ level: 'info', cat: 'search', sub: 'film.search', event: 'search.open',
      data: { sessionId: session.id, query: session.query, sourceCount: sources.length } });
    start(session, 'first');
    return snapshot(session);
  }

  function stop(session) {
    session.activeRun = null;
    session.awaitingMetadataSearch = false;
    for (const listener of [...session.listeners]) listener();
    if (session.stopped) return false;
    session.stopped = true;
    session.loading = false;
    if (session.siteState === 'loading' || session.siteState === 'idle') session.siteState = 'cancelled';
    if (session.metadataState === 'loading' || session.metadataState === 'idle') session.metadataState = 'cancelled';
    publish(session, { force: true });
    return true;
  }

  function invalidateSession(session) {
    const alreadyInvalidated = session.invalidated;
    session.invalidated = true;
    const published = stop(session);
    session.controller.abort();
    if (!published && !alreadyInvalidated) publish(session, { force: true });
  }

  async function command(input) {
    const session = get(input.sessionId);
    requireValue(['more', 'stop', 'resume'].includes(input.action));
    const cmdToken = {};
    session.activeCommand = cmdToken;
    const work = session.work;
    if (input.action === 'stop') stop(session);
    else if (!session.loading) {
      requireValue(!session.invalidated, 'STALE_SESSION');
      if (input.action === 'resume') {
        if (session.stopped) {
          await work;
          if (session.released || session.closed || closed || session.invalidated || session.activeCommand !== cmdToken) return snapshot(session);
          if (!session.closed && session.stopped) start(session, 'resume');
        }
      } else if (session.firstRoundSettled && canLoadMore(session)) {
        await work;
        if (session.released || session.closed || closed || session.invalidated || session.activeCommand !== cmdToken) return snapshot(session);
        if (!session.closed && session.firstRoundSettled) start(session, 'more');
      }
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
    if (!session || session.released) return null;
    const selectionId = text(reference.selectionId);
    if (!selectionId) return null;
    const selected = session.selections.get(selectionId);
    if (!selected) return null;

    const isRaw = rawSelection(selected);
    const keyword = text(selected.keyword) || text(selected.aggregateContentKey) || text(selected.title);
    const targetWorkKey = normalizeWorkKey(keyword);
    const queryWorkKey = normalizeWorkKey(session.query);

    const workCard = session.cards.find(c => c.displayKey === `work:${targetWorkKey}`) ?? null;
    const tmdbCarrier = selected.sourceKind === 'tmdb'
      ? selected
      : (workCard?.sourceKind === 'tmdb' ? workCard : null);

    const matchesTargetWork = item => item.groupKey === targetWorkKey ||
      normalizeWorkKey(item.keyword || item.aggregateContentKey || item.title) === targetWorkKey;
    const groupItems = [];
    const groupItemKeys = new Set();
    for (const item of [...(Array.isArray(selected.aggregateItems) ? selected.aggregateItems : []),
      ...session.siteItems]) {
      if (!matchesTargetWork(item)) continue;
      const key = itemIdentity(item);
      if (groupItemKeys.has(key)) continue;
      groupItemKeys.add(key);
      groupItems.push(item);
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
    return createSnapshotStream({
      listeners: session.listeners,
      isClosed: () => closed || session.released,
      getSequence: () => session.sequence,
      getSnapshot: () => snapshot(session),
      after,
      signal,
    });
  }

  async function release(input) {
    const session = get(input.sessionId);
    stop(session); session.closed = true; session.released = true;
    for (const listener of [...session.listeners]) listener();
    sessions.delete(session.id);
    return { released: true };
  }

  async function invalidate(domain) {
    const affected = [...sessions.values()].filter(session => domain === 'tmdb' ||
      domain === 'film.video-sources' ||
      session.cursors.some(({ source }) => domain === 'source' ||
        typeof domain === 'string' && source.key === domain ||
        object(domain) && (domain.kind === 'source' || domain.kind === 'script-account') &&
          source.engine === (domain.kind === 'script-account' ? 'cat' : domain.engine) &&
          (domain.installationId === undefined || source.installationId === domain.installationId) &&
          (domain.generation === undefined || source.generation === domain.generation)));
    for (const session of affected) invalidateSession(session);
    await Promise.allSettled(affected.map(session => session.work));
  }

  const sameSearchSource = (before, after) => {
    const oldSource = { ...before }, newSource = { ...after };
    delete oldSource.aggregateImages;
    delete newSource.aggregateImages;
    return stringifyJSONValue(oldSource) === stringifyJSONValue(newSource);
  };

  async function videoSourcesChanged() {
    const sources = (await sourceRegistry.liveSources())
      .filter(source => source.enabled !== false && source.searchable !== false);
    const coverSite = sources.find(source => source.aggregateImages)?.key ?? '';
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
      if (session.coverSite === coverSite) continue;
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
      }
    }
    await settle(work);
  }

  return {
    open, command, resolveEntry, release, events, invalidate, videoSourcesChanged,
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
          stop(session); session.released = true;
          session.closed = true;
          session.controller.abort();
          for (const listener of [...session.listeners]) listener();
        }
        closed = true;
        await Promise.allSettled([...jobs]);
        sessions.clear();
        await processor.close();
      })();
    },
  };
}
