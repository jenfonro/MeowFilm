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
export function createFilmPlaybackModule({ dataRoot, openDatabase, providers, configurationOwner = 'runtime', debug }) {
  requireValue(object(providers) && ['cat', 'source', 'pan', 'tmdb', 'douban'].every(id => providers[id]));
  const providerPorts = Object.freeze(providers);
  const cache = createPlaybackCache();
  const library = createPlaybackLibrary({ dataRoot, openDatabase, configurationOwner });
  const sourceRegistry = createFilmSourceRegistry({ providerPorts, dataRoot, openDatabase, configurationOwner });
  const catalog = createFilmCatalog();
  const streamCleaner = createStreamCleaner({ debug });
  const data = createPlaybackData({ providerPorts, normalizeTmdbQuery: tmdbQuery, cache, dataRoot, openDatabase, debug, sourceRegistry });
  const rules = createFilmRulesService({ dataRoot, openDatabase, configurationOwner, debug });
  const moduleReady = Promise.all([library.ready, sourceRegistry.ready]);
  const search = createFilmSearchService({ data, rules, catalog, sourceRegistry, debug });
  const service = createPlaybackService({ data, library, streamCleaner, rules, sourceRegistry, catalog, debug });
  const spec = contracts.film;
  let closed = false, closing;

  const stateMethod = { cat: 'status', source: 'status', tmdb: 'settings.get', douban: 'settings.get' };

  async function providerState(moduleId) {
    const port = providerPorts[moduleId];
    await port.ready();
    const reply = await port[stateMethod[moduleId]]({});
    if (moduleId === 'source' && reply?.ok === false && reply.code === 'CLOSED') return { instances: [] };
    if (reply?.ok !== true) return null;
    return ['tmdb', 'douban'].includes(moduleId) ? { revision: reply.value?.revision } : reply.value;
  }

  const settledStates = new Map();
  let stateQueue = Promise.resolve();
  const subscriptions = [];
  const pendingInvalidations = new Set();
  const trackInvalidation = promise => { pendingInvalidations.add(promise); promise.finally(() => pendingInvalidations.delete(promise)).catch(() => {}); return promise; };
  subscriptions.push(providerPorts.cat.onAccountSaved(input => trackInvalidation(invalidate({ kind: 'script-account', ...input }))));
  subscriptions.push(providerPorts.cat.onStateChanged(() => { trackInvalidation(observeProviderChange('cat')); }));
  subscriptions.push(providerPorts.source.onStateChanged(() => { trackInvalidation(observeProviderChange('source')); }));
  subscriptions.push(providerPorts.pan.accounts.subscribe(event => {
    if (event.kind === 'account-changed') trackInvalidation(invalidate(event.provider));
  }));
  subscriptions.push(providerPorts.tmdb.onStateChanged(() => { trackInvalidation(observeProviderChange('tmdb', undefined, { succeeded: true })); }));
  subscriptions.push(providerPorts.douban.onStateChanged(() => { trackInvalidation(observeProviderChange('douban', undefined, { succeeded: true })); }));

  const sourceChanged = (a, b) => ['generation', 'revision', 'state', 'enabled', 'sourceHash', 'contentHash']
    .some(key => a?.[key] !== b?.[key]) || Boolean(a) !== Boolean(b);

  const sourceMatches = (scope, domain) => object(domain) ?
    (domain.kind === 'source' || domain.kind === 'script-account' && !scope.accountProvider) &&
    scope.sourceEngine === (domain.kind === 'script-account' ? 'cat' : domain.engine) &&
    (domain.installationId === undefined || scope.sourceInstallationId === domain.installationId) &&
    (domain.generation === undefined || scope.sourceGeneration === domain.generation)
    : domain === 'source' ? ['cat', 'source'].includes(scope.sourceEngine)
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
    let instances;
    if (moduleId === 'cat' || moduleId === 'source') {
      const old = before?.instances ?? [], next = after?.instances ?? [];
      instances = next;
      const routingChanged = moduleId === 'cat' && !isDeepStrictEqual(before?.routing, after?.routing);
      const interceptionChanged = moduleId === 'cat' && (!isDeepStrictEqual(before?.routing?.providers, after?.routing?.providers) || !isDeepStrictEqual(before?.routing?.mappings, after?.routing?.mappings));
      if (interceptionChanged) work.push(data.invalidateInterception());
      const ids = new Set([...old, ...next].map(row => row.installationId));
      for (const installationId of ids) {
        if (routingChanged || sourceChanged(old.find(row => row.installationId === installationId),
            next.find(row => row.installationId === installationId))) {
          work.push(invalidate({ kind: 'source', engine: moduleId, installationId }, next));
        }
      }
    } else if (moduleId !== 'pan' && (after?.revision !== before?.revision || succeeded && after?.revision === undefined)) {
      work.push(invalidate(moduleId, undefined, true));
    }
    const results = await Promise.allSettled(work);
    const failure = results.find(result => result.status === 'rejected');
    if (failure) throw failure.reason;
    if (instances) await service.updateSourceDisplay(moduleId, instances);
  }

  function observeProviderChange(moduleId, before, change) {
    const work = stateQueue.then(async () => {
      const prior = before ?? settledStates.get(moduleId);
      const after = await providerState(moduleId);
      await applyProviderChange(moduleId, prior, after, change);
      settledStates.set(moduleId, after);
    });
    stateQueue = work.catch(error => {
      debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.providers', event: 'provider.state.error', data: { moduleId }, error });
    }).catch(() => {});
    return work;
  }
  for (const moduleId of ['source', 'tmdb', 'douban']) {
    const work = stateQueue.then(async () => settledStates.set(moduleId, await providerState(moduleId)));
    stateQueue = work.catch(error => {
      debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.providers', event: 'provider.state.error', data: { moduleId }, error });
    }).catch(() => {});
  }

  const operations = {
    'session.open': async input => {
      const searchEntry = input.searchReference ? search.resolveEntry(input.searchReference) : null;
      return service.open(input, searchEntry ? { searchEntry } : undefined);
    },
    'session.command': input => service.command(input),
    'search.update': input => service.searchUpdate(input),
    'session.snapshot': input => service.snapshot(input),
    'session.release': input => service.release(input),
    'play.resolve': (input, signal) => service.resolvePlay(input, { signal }),
    'play.progress': (input, signal) => service.reportProgress(input, { signal }),
    'play.block': (input, signal) => service.blockSource(input, { signal }),
    'play.chapters': (input, signal) => service.recognizeMediaChapters(input, { signal }),
    'settings.get': () => service.settings(),
    'settings.set': input => service.setSettings(input),
    'library.get': async input => {
      const value = await service.library(input);
      return { ...value, history: value.history.map(catalog.history) };
    },
    'library.remove': input => service.removeLibrary(input),
    'manual.update': input => service.updateManual(input),
    'rules.get': () => rules.snapshot(),
    'rules.set': (input, signal) => rules.set(input, { signal }),
    'rules.group.set': (input, signal) => rules.setGroup(input, { signal }),
    'rules.group.defaults': (input, signal) => rules.groupDefaults(input, { signal }),
    'rules.group.preview': (input, signal) => rules.previewGroup(input, { signal }),
    'rules.restore': (input, signal) => rules.restore(input, { signal }),
    'rules.preview': (input, signal) => rules.preview(input, { signal }),
    'rules.normalize': (input, signal) => rules.normalize(input, { signal }),
    'rules.clear': (input, signal) => rules.clear(input, { signal }),
    'search.open': (input, signal) => search.open(input, { signal }),
    'search.snapshot': input => search.snapshot(input),
    'search.command': input => search.command(input),
    'search.release': input => search.release(input),
    'data.catalog': async (input, signal) => {
      const source = await sourceRegistry.resolveSingleSource(input.source, { signal });
      const value = await data.catalog(source, input.action, input.payload, { signal, refresh: input.refresh });
      return catalog.sourceRows(source, value);
    },
    'data.search': async (input, signal) => {
      const source = await sourceRegistry.resolveSingleSource(input.source, { signal });
      const value = await data.search(source, input.query, input.page, { signal, refresh: input.refresh });
      return {
        ...value,
        raw: catalog.sourceRows(source, value.raw),
        items: catalog.sourceRows(source, { items: value.items }).items,
      };
    },
    'data.detail': async (input, signal) => {
      const source = await sourceRegistry.resolveSingleSource(input.source, { signal });
      const value = await data.detail(source, input.detailId, { signal, refresh: input.refresh });
      return catalog.directory(source, value);
    },
    'data.metadata': (input, signal) => data.metadata(input.provider, input.path, input.query,
      { signal, imageSize: input.imageSize, refresh: input.refresh })
      .then(value => catalog.metadata(input.provider, input.path, value)),
    'data.metadata.entry': (input, signal) => data.metadataEntry(input.provider, input.path, input.query,
      { signal, imageSize: input.imageSize, refresh: input.refresh })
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
        if (!debug) return { ok: true, contract: spec.contract, value: await handler(input) };
        const startedAt = performance.now();
        const cat = operation.startsWith('search.') || operation === 'data.search' ? 'search'
          : operation.startsWith('data.') ? 'film-catalog' : 'film-playback';
        const sub = `film.${operation}`;
        debug.emit({ level: 'debug', cat, sub, event: 'film.call.start', data: { operation, input } });
        try {
          const value = await handler(input);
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
    async settingsChanged(change) {
      const { block } = change;
      debug?.emit({ level: 'info', cat: 'film-playback', sub: 'film.settings', event: 'settings.changed', data: { block } });
      if (block === 'film.rules') await rules.settingsChanged(change);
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
