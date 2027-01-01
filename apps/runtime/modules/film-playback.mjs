import { contracts } from '../contracts.mjs';
import { isDeepStrictEqual } from 'node:util';
import { performance } from 'node:perf_hooks';
import {
  createPlaybackCache,
  createPlaybackLibrary,
  createStreamCleaner,
  createPlaybackData,
  createPlaybackService,
  createFilmRulesService,
  createFilmSearchService,
  createFilmCatalog,
  createFilmSourceRegistry,
  fail,
  object,
  requireValue,
} from '@meowfilm/film-playback';
import { tmdbQuery } from './metadata/tmdb-query.mjs';

/** App-owned business module, borrowing already-assembled provider owners. */
export function createFilmPlaybackModule({ dataRoot, openDatabase, providers, debug, syncHooks = null }) {
  requireValue(object(providers) && ['cat', 'pan', 'tmdb', 'douban'].every(id => providers[id]));
  const providerPorts = Object.freeze(providers);
  const cache = createPlaybackCache();
  const library = createPlaybackLibrary({ dataRoot, openDatabase, syncHooks });
  const sourceRegistry = createFilmSourceRegistry({ providerPorts, dataRoot, openDatabase });
  const catalog = createFilmCatalog();
  const streamCleaner = createStreamCleaner({ debug });
  const data = createPlaybackData({ providerPorts, normalizeTmdbQuery: tmdbQuery, cache, dataRoot, openDatabase, debug, sourceRegistry });
  const rules = createFilmRulesService({ dataRoot, openDatabase, debug });
  const search = createFilmSearchService({ data, rules, catalog, sourceRegistry, dataRoot, openDatabase, debug });
  const service = createPlaybackService({ data, library, streamCleaner, rules, sourceRegistry, catalog, debug, syncHooks });
  const spec = contracts.film;
  let closed = false, closing;

  const stateMethod = { cat: 'status', tmdb: 'settings.get', douban: 'settings.get' };

  async function providerState(moduleId) {
    const port = providerPorts[moduleId];
    await port.ready();
    const reply = await port[stateMethod[moduleId]]({});
    if (reply?.ok !== true) throw Object.assign(new Error(reply?.error?.code ?? 'PROVIDER_STATE_FAILED'), { code: reply?.error?.code ?? 'PROVIDER_STATE_FAILED' });
    return ['tmdb', 'douban'].includes(moduleId) ? { revision: reply.value?.revision } : reply.value;
  }

  const settledStates = new Map();
  let stateQueue = Promise.resolve();
  const initialStatesReady = Promise.all(['cat', 'tmdb', 'douban'].map(moduleId => {
    const work = stateQueue.then(async () => {
      settledStates.set(moduleId, await providerState(moduleId));
    });
    stateQueue = work.catch(error => {
      debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.providers', event: 'provider.state.error', data: { moduleId }, error });
    }).catch(() => {});
    return stateQueue;
  }));
  const moduleReady = Promise.all([library.ready, sourceRegistry.ready, data.playRoutes.ready, search.ready, initialStatesReady]);
  const subscriptions = [];
  const pendingInvalidations = new Set();
  const trackInvalidation = promise => { pendingInvalidations.add(promise); promise.finally(() => pendingInvalidations.delete(promise)).catch(error => debug?.emit({ level: 'error', cat: 'film-playback', sub: 'film.providers', event: 'provider.invalidation.error', error })); return promise; };
  subscriptions.push(providerPorts.cat.onAccountSaved(input =>
    trackInvalidation(invalidate({ kind: 'script-account', ...input }))));
  subscriptions.push(providerPorts.cat.onStateChanged(() => trackInvalidation(observeProviderChange('cat'))));
  subscriptions.push(providerPorts.pan.accounts.subscribe(event => {
    if (event.kind === 'account-changed') return trackInvalidation(invalidate(event.provider));
  }));
  if (syncHooks?.subscribeSharedPan) {
    subscriptions.push(syncHooks.subscribeSharedPan(() => trackInvalidation(invalidate('pan'))));
  }
  subscriptions.push(providerPorts.tmdb.onStateChanged(() => trackInvalidation(observeProviderChange('tmdb', undefined, { succeeded: true }))));
  subscriptions.push(providerPorts.douban.onStateChanged(() => trackInvalidation(observeProviderChange('douban', undefined, { succeeded: true }))));

  const sourceChanged = (a, b) => ['generation', 'revision', 'state', 'enabled', 'sourceHash', 'contentHash']
    .some(key => a?.[key] !== b?.[key]) || Boolean(a) !== Boolean(b);

  const sourceMatches = (scope, domain) => object(domain) ?
    (domain.kind === 'source' || domain.kind === 'script-account' && !scope.accountProvider) &&
    scope.sourceEngine === (domain.kind === 'script-account' ? 'cat' : domain.engine) &&
    (domain.installationId === undefined || scope.sourceInstallationId === domain.installationId) &&
    (domain.generation === undefined || scope.sourceGeneration === domain.generation)
    : domain === 'source' ? scope.sourceEngine === 'cat'
      : domain === 'pan' ? Boolean(scope.accountProvider)
        : scope.sourceKey === domain || scope.accountProvider === domain;

  async function invalidate(domain, instances, discardCacheError = false) {
    const results = await Promise.allSettled([
      domain === 'film.video-sources' ? Promise.resolve() : data.invalidate(domain),
      service.invalidate(domain, instances),
      domain === 'film.video-sources' ? search.videoSourcesChanged() : search.invalidate(domain),
      domain === 'film.video-sources' ? Promise.resolve() : streamCleaner.invalidate(scope => sourceMatches(scope, domain)),
    ]);
    const failure = results.find((result, index) => result.status === 'rejected' &&
      !(discardCacheError && index === 0 && result.reason?.code === 'STORAGE_ERROR'));
    if (failure) throw failure.reason;
  }

  async function applyProviderChange(moduleId, before, after, { succeeded } = {}) {
    const work = [];
    if (moduleId === 'cat') {
      const old = before?.instances ?? [], next = after?.instances ?? [];
      const routingChanged = before !== undefined && !isDeepStrictEqual(before.routing, after?.routing);
      const interceptionChanged = !isDeepStrictEqual(before?.routing?.providers, after?.routing?.providers) || !isDeepStrictEqual(before?.routing?.mappings, after?.routing?.mappings);
      if (interceptionChanged) work.push(data.invalidateInterception());
      const ids = new Set([...old, ...next].map(row => row.installationId));
      let anySourceChanged = false;
      for (const installationId of ids) {
        if (routingChanged || sourceChanged(old.find(row => row.installationId === installationId),
            next.find(row => row.installationId === installationId))) {
          anySourceChanged = true;
          work.push(invalidate({ kind: 'source', engine: moduleId, installationId, routingChanged }, next));
        }
      }
      const results = await Promise.allSettled(work);
      const failure = results.find(result => result.status === 'rejected');
      if (failure) throw failure.reason;
      const readinessChanged = before === undefined || anySourceChanged ||
        next.some(row => row.state === 'ready' &&
          !old.some(item => item.installationId === row.installationId && item.state === 'ready')) ||
        next.some(row => row.state === 'starting' &&
          !old.some(item => item.installationId === row.installationId && item.state === 'starting')) ||
        old.some(item => item.state === 'starting' &&
          !next.some(row => row.installationId === item.installationId && row.state === 'starting'));
      if (readinessChanged) await search.videoSourcesChanged();
      await service.updateSourceDisplay(moduleId, next);
      return;
    } else if (moduleId !== 'pan' && (after?.revision !== before?.revision || succeeded && after?.revision === undefined)) {
      work.push(invalidate(moduleId, undefined, true));
    }
    const results = await Promise.allSettled(work);
    const failure = results.find(result => result.status === 'rejected');
    if (failure) throw failure.reason;
  }

  function observeProviderChange(moduleId, before, change) {
    const work = stateQueue.then(async () => {
      const prior = before ?? settledStates.get(moduleId);
      const after = await providerState(moduleId);
      if (isDeepStrictEqual(prior, after)) return;
      await applyProviderChange(moduleId, prior, after, change);
      settledStates.set(moduleId, after);
    });
    stateQueue = work.catch(error => {
      debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.providers', event: 'provider.state.error', data: { moduleId }, error });
    }).catch(() => {});
    return work;
  }

  async function enrichLibraryPayload(payload) {
    const sourceKeys = new Set([...payload.manual, ...payload.blocks].map(row => row?.sourceKey).filter(value => typeof value === 'string' && value));
    const targetIds = new Set([...payload.manual, ...payload.blocks].map(row => row?.targetId).filter(value => typeof value === 'string' && value));
    const [sourceNames, availableSources, targets] = await Promise.all([
      sourceRegistry.historySourceNames(sourceKeys), sourceRegistry.catalogSources(), library.readTargetMetadata(targetIds),
    ]);
    return { ...payload, sourceNames: Object.fromEntries(sourceNames), availableSources, targets };
  }

  const operations = {
    'session.open': async input => {
      const searchEntry = input.searchReference ? search.resolveEntry(input.searchReference) : null;
      return service.open(input, searchEntry ? { searchEntry } : undefined);
    },
    'session.command': (input, context) => service.command(input, { signal: context?.signal }),
    'browse.inspect': (input, context) => service.inspectBrowse(input, { signal: context?.signal }),
    'session.snapshot': input => service.snapshot(input),
    'session.release': input => service.release(input),
    'play.resolve': (input, context) => service.resolvePlay(input, { signal: context?.signal }),
    'play.prefetch': (input, context) => service.prefetchPlay(input, { signal: context?.signal }),
    'play.danmaku': input => service.danmaku(input),
    'play.progress': input => service.reportProgress(input),
    'play.block': input => service.blockSource(input),
    'play.chapters': input => service.recognizeMediaChapters(input),
    'library.get': async input => enrichLibraryPayload(await service.library(input)),
    'history.get': async input => {
      const value = await service.history(input);
      const neededKeys = new Set(value.history
        .filter(item => !(item?.tmdb && (item.tmdb.kind === 'movie' || item.tmdb.kind === 'tv') && Number.isSafeInteger(item.tmdb.id) && item.tmdb.id > 0))
        .map(item => typeof item?.sourceKey === 'string' && item.sourceKey.trim().length > 0 ? item.sourceKey : null)
        .filter(Boolean));
      const sourceNames = neededKeys.size === 0 ? new Map() : await sourceRegistry.historySourceNames(neededKeys);
      return { ...value, history: value.history.map(item => catalog.history(item, sourceNames)) };
    },
    'library.remove': async input => { const result = await service.removeLibrary(input); return input.kind === 'blocks' ? enrichLibraryPayload(result) : result; },
    'manual.update': input => service.updateManual(input),
    'source.search': (input, context) => service.searchSite(input, { signal: context?.signal }),
    'rules.group.preview': input => rules.previewGroup(input),
    'rules.preview': input => rules.preview(input),
    'search.open': (input, context) => search.open(input, { signal: context?.signal }),
    'search.snapshot': input => search.snapshot(input),
    'search.command': input => search.command(input),
    'search.release': input => search.release(input),
    'data.metadata.entry': input => data.metadataEntry(input.provider, input.path, input.query,
      { imageSize: input.imageSize, refresh: input.refresh })
      .then(entry => ({ ...entry, value: catalog.metadata(input.provider, input.path, entry.value) })),
    'data.invalidate': async input => {
      requireValue(typeof input.domain === 'string' && input.domain.length > 0);
      await invalidate(input.domain);
      return { invalidated: true };
    },
  };

  const methods = Object.freeze(Object.fromEntries(Object.entries(operations).map(([operation, handler]) =>
      [spec.prefix + operation, async (input, context) => {
        if (closed) throw fail('CLOSED');
        if (context?.signal?.aborted) throw fail('CANCELLED');
        requireValue(object(input));
        await moduleReady;
        if (closed) throw fail('CLOSED');
        if (context?.signal?.aborted) throw fail('CANCELLED');
        if (!debug) return { ok: true, contract: spec.contract, value: await handler(input, context) };
        const startedAt = performance.now();
        const cat = operation.startsWith('search.') || operation === 'data.search' || operation === 'source.search' ? 'search'
          : operation.startsWith('data.') ? 'film-catalog' : 'film-playback';
        const sub = `film.${operation}`;
        debug.emit({ level: 'debug', cat, sub, event: 'film.call.start', data: { operation, input } });
        try {
          const value = await handler(input, context);
          debug.emit({ level: 'debug', cat, sub, event: 'film.call.end', durationMs: performance.now() - startedAt, data: { operation, value } });
          return { ok: true, contract: spec.contract, value };
        } catch (error) {
          debug.emit({ level: 'warn', cat, sub, event: 'film.call.error', durationMs: performance.now() - startedAt,
            data: { operation, input, code: error?.code ?? null }, error });
          throw error;
        }
      }])));
  return Object.freeze({
    id: 'film',
    ready: moduleReady,
    version: spec.version,
    contract: spec.contract,
    diagnostics() {
      return {
        closed,
        cache: cache.diagnostics(),
        data: data.diagnostics(),
      media: streamCleaner.diagnostics(),
        search: search.diagnostics(),
        playback: service.diagnostics(),
        rules: rules.diagnostics(),
      };
    },
    clearMemoryCache: () => cache.clearMemory(),
    rebind: () => streamCleaner.rebind(),
    async settingsChanged(change) {
      const { block } = change;
      debug?.emit({ level: 'info', cat: 'film-playback', sub: 'film.settings', event: 'settings.changed', data: { block } });
      if (block === 'film.rules') {
        await rules.settingsChanged(change);
        await search.invalidate('film.rules');
      }
      else if (block === 'film.preferences') { await library.reloadPreferences(); await service.settingsChanged(); }
      else if (block === 'film.video-sources') { await sourceRegistry.reloadVideoSources(); await invalidate('film.video-sources'); }
      else if (block === 'cat.sources') {
        await sourceRegistry.reloadCatRouting();
        await observeProviderChange('cat');
      }
    },
    methods,
    events(path, context) {
      if (closed) throw fail('CLOSED');
      if (context?.signal?.aborted) throw fail('CANCELLED');
      const id = path.pathname.split('/')[4];
      requireValue(path.searchParams.getAll('after').length <= 1);
      const rawAfter = path.searchParams.get('after');
      const after = rawAfter === null ? -1 : (/^(?:-1|0|[1-9][0-9]*)$/.test(rawAfter) ? Number(rawAfter) : NaN);
      requireValue(Number.isSafeInteger(after) && after >= -1);
      const isSearch = search.has(id);
      debug?.emit({
        level: 'debug',
        cat: isSearch ? 'search' : 'film-playback',
        sub: isSearch ? 'film.search.events' : 'film.playback.events',
        event: 'events.subscribe',
        data: { sessionId: id, after },
      });
      return isSearch ? search.events(id, after, context?.signal) : service.events(id, after, context?.signal);
    },
    close() {
      return closing ??= (async () => {
        closed = true;
        for (const unsubscribe of subscriptions.splice(0)) unsubscribe?.();
        const stage1 = await Promise.allSettled([
          service.close(), search.close(), streamCleaner.close(), rules.close(),
        ]);
        const stage2 = await Promise.allSettled([
          data.close(), cache.close(), stateQueue, ...pendingInvalidations,
        ]);
        const stage3 = await Promise.allSettled([library.close(), sourceRegistry.close()]);
        const failure = [...stage1, ...stage2, ...stage3].find(result => result.status === 'rejected');
        if (failure) throw failure.reason;
      })();
    },
  });
}
