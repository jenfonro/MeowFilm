import { performance } from 'node:perf_hooks';
import { createScriptHost, createNodeNetwork, ScriptHostError } from '@meowfilm/script-host';
import { BridgeError } from '@meowfilm/runtime-bridge';
import { contracts } from '../contracts.mjs';
import { SourceCandidates, InstallationOperations } from './source-candidates.mjs';
import { createMusicCatalog } from './music-script/catalog.mjs';
import { createMusicImporter, sourceURL } from './music-script/import.mjs';
import {
  createMusicInvoker, errorCode, Failure, fields, installation, lxInfo, lxValue,
  mediaCandidate, musicPlatforms, object, plainText, requireValue, sitePattern,
  storageError, uuidPattern,
} from './music-script/invoke.mjs';

const musicScriptContract = contracts.music.contract;

/**
 * Shared LX music source management and execution. This module is the only
 * writer of music installation facts, declarations/checks and private KV in the
 * shared database, plus immutable source files in `<dataRoot>/music`.
 * Native hosts supply the data root, file selection and presentation.
 * ScriptHost executes guest code in isolated QuickJS heaps.
 */
export function createMusicScriptModule({ dataRoot, openDatabase, debug, syncOutbox = false } = {}) {
  const activeNetwork = createNodeNetwork({ debug, debugCategory: 'music-playback', debugSub: 'music.script.http' });
  requireValue(typeof dataRoot === 'string' && typeof activeNetwork === 'function');
  const failures = new Map(), observations = new Map();
  const adapterTasks = new Set(), proposals = new Map(), active = new Map(), retirements = new Map();
  const activeCalls = new Map(), callDrains = new Map();
  const sources = new SourceCandidates({ module: 'music', fail: code => new Failure(code),
    readPublished: record => catalogApi.readSource(record) });
  const operations = new InstallationOperations();
  const lifetime = new AbortController();
  let closed = false, closing;

  function track(input, promise, kind = 'network') {
    const task = { installationId: input.installationId, generation: input.generation, kind, promise };
    adapterTasks.add(task);
    promise.finally(() => adapterTasks.delete(task)).catch(() => {});
    return promise;
  }

  const trackedNetwork = input => track(input.scope, Promise.resolve().then(() => activeNetwork(input)));
  trackedNetwork.close = () => activeNetwork.close?.();
  const host = createScriptHost({
    network: trackedNetwork,
    storage: Object.fromEntries(['get', 'set', 'delete'].map(operation =>
      [operation, input => storage(operation, input)])),
    debug,
  });

  const live = id => host.list().find(record => record.installationId === id);

  const catalogApi = createMusicCatalog({
    dataRoot,
    openDatabase,
    debug,
    proposals,
    failures,
    observations,
    active,
    live,
    syncOutbox,
  });

  function guard(signal) {
    requireValue(!closed, 'CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
  }

  function retire(id) {
    const existing = retirements.get(id);
    if (existing) return existing;
    if ((activeCalls.get(id) ?? 0) > 0) {
      const pending = callDrains.get(id);
      if (pending) return pending.promise;
      let resolve;
      const result = new Promise(done => { resolve = done; });
      callDrains.set(id, { promise: result, resolve });
      return result;
    }
    observations.delete(id);
    if (!live(id)) return Promise.resolve();
    const result = Promise.resolve(host.uninstall(id));
    retirements.set(id, result);
    result.finally(() => { if (retirements.get(id) === result) retirements.delete(id); }).catch(() => {});
    return result;
  }

  function releaseCall(id) {
    const remaining = activeCalls.get(id) - 1;
    if (remaining) activeCalls.set(id, remaining);
    else {
      activeCalls.delete(id);
      const drain = callDrains.get(id);
      if (drain) {
        callDrains.delete(id);
        drain.resolve(closed ? undefined : retire(id));
      }
    }
    return remaining;
  }

  // Loading and publishing a declaration also use the engine, before the
  // invocation is admitted. The operation releases that ownership in locked.
  function beginEngineUse(id) {
    active.get(id).usingEngine = true;
    return retirements.get(id);
  }

  function retireIfIdle(id) {
    if (!closed && !activeCalls.has(id) && !active.get(id)?.usingEngine) return retire(id);
  }

  function endEngineUse(id) {
    active.get(id).usingEngine = false;
    return retireIfIdle(id);
  }

  function cleanup(id, keepGeneration) {
    requireValue(!host.stats().cleanupIssues.some(issue => issue.installationId === id) &&
      ![...adapterTasks].some(task => task.installationId === id && task.kind === 'network' &&
        task.generation !== keepGeneration), 'SCRIPT_CLEANUP');
  }

  // Admission targets the captured operation/initializer, never a future successor.
  function interrupt(id) {
    const stop = host.captureInitialization(id);
    const owner = active.get(id);
    if (owner) { owner.superseded = true; owner.controller.abort(); }
    stop?.();
  }

  function locked(id, signal, body, { admitCall = false } = {}) {
    return operations.run(id, async () => {
      guard(signal);
      const owner = { controller: new AbortController(), superseded: false, usingEngine: false };
      active.set(id, owner);
      const scoped = AbortSignal.any([signal, owner.controller.signal]);
      try {
        const value = await body(scoped);
        guard(scoped);
        if (admitCall) activeCalls.set(id, (activeCalls.get(id) ?? 0) + 1);
        return value;
      } catch (error) {
        if (owner.superseded && !signal.aborted && !closed && errorCode(error) !== 'SCRIPT_CLEANUP')
          throw new Failure('STALE_SOURCE');
        throw error;
      } finally {
        active.delete(id);
        if (owner.usingEngine && !activeCalls.has(id) && !closed) await retire(id);
      }
    });
  }

  /** Guest KV permission is checked both before enqueueing and before commit. */
  async function storage(operation, input) {
    try {
      requireValue(object(input) && typeof input.installationId === 'string' && uuidPattern.test(input.installationId) &&
        Number.isSafeInteger(input.generation) && input.generation > 0 && typeof input.siteId === 'string' &&
        sitePattern.test(input.siteId) && typeof input.key === 'string' && input.key.length > 0, 'PERMISSION_DENIED');
      const check = () => {
        requireValue(!closed && input.signal instanceof AbortSignal && !input.signal.aborted &&
          typeof input.isCurrent === 'function' && input.isCurrent() === true, 'STALE_SOURCE');
        const record = live(input.installationId);
        requireValue(record?.state === 'ready' && record.generation === input.generation, 'STALE_SOURCE');
        requireValue(Object.hasOwn(record.capabilities, input.siteId), 'PERMISSION_DENIED');
      };
      const value = await catalogApi.persistence.kv(operation, input, check);
      return operation === 'get' ? lxValue(value) : null;
    } catch (error) {
      if (error instanceof ScriptHostError) throw error;
      if (error instanceof BridgeError) throw storageError('INVALID_REQUEST');
      if (error?.code === 'STORAGE_CORRUPT') throw storageError('CORRUPT_STORAGE');
      throw storageError(error instanceof Failure ? error.code : error?.code ?? 'STORAGE_ERROR');
    }
  }

  const invoker = createMusicInvoker({
    host,
    catalogApi,
    failures,
    observations,
    live,
    retire,
    retireIfIdle,
    releaseCall,
    beginEngineUse,
    endEngineUse,
    cleanup,
    locked,
    guard,
    isClosed: () => closed,
  });

  const importer = createMusicImporter({
    debug,
    track,
    guard,
    catalogApi,
    invoker,
    sources,
    locked,
    interrupt,
  });

  const success = value => ({ ok: true, contract: musicScriptContract, value });
  const failure = error => ({ ok: false, contract: musicScriptContract, code: errorCode(error) });
  function business(allowed, required, body) {
    return async (parameters = {}, context = {}, debugHook) => {
      try {
        requireValue(object(context));
        const { signal } = context;
        requireValue(signal === undefined || signal instanceof AbortSignal);
        await catalogApi.ready;
        guard(signal);
        fields(parameters, required ?? allowed);
        const captured = Object.fromEntries(allowed
          .filter(key => Object.hasOwn(parameters, key)).map(key => [key, parameters[key]]));
        const result = await body(captured, lifetime.signal);
        guard(lifetime.signal);
        return success(result);
      } catch (error) {
        debugHook?.onError?.(error);
        return failure(closed && errorCode(error) === 'CANCELLED' ? new Failure('CLOSED') : error);
      }
    };
  }

  async function upload(input, bytes, { signal } = {}) {
    try { guard(signal); installation(input?.installationId); return success(sources.put(input, bytes, signal)); }
    catch (error) { return failure(error); }
  }

  async function shutdown() {
    if (closing) return closing;
    closed = true;
    lifetime.abort();
    sources.close();
    closing = (async () => {
      let result, cleanupFailure;
      try { result = await host.close(); } catch (error) { cleanupFailure = error; }
      finally {
        await operations.drain();
        await Promise.allSettled([...activeCalls.keys()].map(retire));
        await importer.close();
        // Downloads have no guest session to drain them; wait for the actual adapter.
        await Promise.allSettled([...adapterTasks].filter(task => task.kind === 'download').map(task => task.promise));
        await catalogApi.drainAndClose();
        try { await activeNetwork.close?.(); } catch (error) { cleanupFailure ??= error; }
        failures.clear(); observations.clear();
      }
      requireValue(!cleanupFailure && result?.cleanupComplete && adapterTasks.size === 0, 'SCRIPT_CLEANUP');
      return { closed: true, cleanupComplete: true };
    })();
    return closing;
  }

  async function close(debugHook) {
    try { return success(await shutdown()); }
    catch (error) { debugHook?.onError?.(error); return failure(error); }
  }

  const methods = {
    'music.script.sources.list': business([], undefined, () => {
      const value = catalogApi.catalog();
      return { revision: value.revision, items: value.installations.map(item => catalogApi.view(item, { isolateCorrupt: true })) };
    }),
    'music.script.sources.detail': business(['installationId'], undefined, params => {
      installation(params.installationId);
      return { item: catalogApi.view(catalogApi.find(params.installationId)) };
    }),
    'music.script.sources.add': business(['installationId', 'sourceRevision'], undefined, importer.addFromUpload),
    'music.script.sources.download': business(['url', 'installationId', 'enabled', 'suppressOutbox'], ['url'], importer.downloadSource),
    'music.script.sources.edit': business(['installationId', 'name', 'url', 'suppressOutbox'], ['installationId'], (params, signal) => {
      installation(params.installationId);
      requireValue(params.suppressOutbox === undefined || typeof params.suppressOutbox === 'boolean', 'INVALID_REQUEST');
      requireValue(params.name !== undefined || params.url !== undefined);
      if (params.name !== undefined) requireValue(plainText(params.name, undefined, false) && params.name.trim().length > 0);
      const url = params.url === undefined ? undefined : sourceURL(params.url);
      requireValue(url === undefined || catalogApi.find(params.installationId).origin.kind === 'network');
      const suppressOutbox = params.suppressOutbox === true;
      return locked(params.installationId, signal, async () => {
        await catalogApi.edit(params.installationId, target => {
          if (params.name !== undefined) target.name = params.name.trim();
          if (url !== undefined) target.origin = { kind: 'network', url };
        }, { suppressOutbox });
        return { item: catalogApi.view(catalogApi.find(params.installationId)) };
      });
    }),
    'music.script.sources.update': business(['installationId', 'sourceRevision', 'suppressOutbox'], ['installationId'], importer.updateSource),
    'music.script.sources.rollback': business(['installationId', 'suppressOutbox'], ['installationId'], (params, signal) => {
      installation(params.installationId);
      requireValue(params.suppressOutbox === undefined || typeof params.suppressOutbox === 'boolean', 'INVALID_REQUEST');
      const suppressOutbox = params.suppressOutbox === true;
      const item = catalogApi.find(params.installationId);
      requireValue(item.previous, 'ROLLBACK_UNAVAILABLE');
      interrupt(params.installationId);
      return locked(params.installationId, signal, scoped => {
        const current = catalogApi.find(params.installationId);
        requireValue(current.previous, 'ROLLBACK_UNAVAILABLE');
        return invoker.replace(current.id, current.previous, current.current, scoped, { suppressOutbox });
      });
    }),
    'music.script.sources.enable': business(['installationId', 'suppressOutbox'], ['installationId'], (params, signal) => {
      installation(params.installationId);
      requireValue(params.suppressOutbox === undefined || typeof params.suppressOutbox === 'boolean', 'INVALID_REQUEST');
      const suppressOutbox = params.suppressOutbox === true;
      catalogApi.find(params.installationId);
      return locked(params.installationId, signal, async scoped => {
        const item = catalogApi.find(params.installationId);
        const record = await invoker.ensureLoaded(item, scoped, true);
        try {
          guard(scoped);
          await catalogApi.edit(item.id, target => {
            const declared = catalogApi.declaredOf(record);
            if (target.enabled && catalogApi.sameDeclaration(target.declared, declared)) return false;
            target.enabled = true; target.declared = declared;
          }, { suppressOutbox });
          observations.set(item.id, host.observe(item.id));
          await endEngineUse(item.id);
        } catch (error) {
          if (!item.enabled) observations.delete(item.id);
          throw error;
        }
        return { item: catalogApi.view(catalogApi.find(item.id)) };
      });
    }),
    'music.script.sources.disable': business(['installationId', 'suppressOutbox'], ['installationId'], (params, signal) => {
      installation(params.installationId);
      requireValue(params.suppressOutbox === undefined || typeof params.suppressOutbox === 'boolean', 'INVALID_REQUEST');
      const suppressOutbox = params.suppressOutbox === true;
      const admitted = catalogApi.find(params.installationId);
      interrupt(params.installationId);
      if (admitted.enabled) failures.set(admitted.id, { contentHash: admitted.current.contentHash, code: 'SOURCE_DISABLED' });
      return locked(params.installationId, signal, async () => {
        const item = catalogApi.find(params.installationId);
        sources.remove(item.id); observations.delete(item.id);
        let cleanupFailure;
        try { await retire(item.id); } catch (error) { cleanupFailure = error; }
        await catalogApi.edit(item.id, target => { if (!target.enabled) return false; target.enabled = false; }, { suppressOutbox });
        requireValue(!cleanupFailure && !live(item.id), 'SCRIPT_CLEANUP');
        cleanup(item.id);
        failures.delete(item.id);
        return { item: catalogApi.view(catalogApi.find(item.id)) };
      });
    }),
    'music.script.sources.remove': business(['installationId', 'suppressOutbox'], ['installationId'], (params, signal) => {
      installation(params.installationId);
      requireValue(params.suppressOutbox === undefined || typeof params.suppressOutbox === 'boolean', 'INVALID_REQUEST');
      const suppressOutbox = params.suppressOutbox === true;
      const admitted = catalogApi.find(params.installationId);
      interrupt(params.installationId);
      if (admitted.enabled) failures.set(admitted.id, { contentHash: admitted.current.contentHash, code: 'SOURCE_DISABLED' });
      return locked(params.installationId, signal, async () => {
        const item = catalogApi.find(params.installationId);
        sources.remove(item.id); observations.delete(item.id);
        let cleanupFailure;
        try { await retire(item.id); } catch (error) { cleanupFailure = error; }
        await catalogApi.commit(next => { next.installations = next.installations.filter(entry => entry?.id !== item.id); }, { suppressOutbox });
        failures.delete(item.id); catalogApi.collect();
        requireValue(!cleanupFailure && !live(item.id), 'SCRIPT_CLEANUP');
        cleanup(item.id);
        return { removed: true };
      });
    }),
    'music.script.sources.check': business(['installationId'], undefined, (params, signal) => {
      installation(params.installationId);
      return invoker.check(params.installationId, signal);
    }),
    'music.script.resolve': business(['installationId', 'platform', 'quality', 'musicInfo'], undefined,
      (params, signal) => {
        installation(params.installationId);
        requireValue(musicPlatforms.includes(params.platform) && typeof params.quality === 'string' &&
          /^[A-Za-z0-9_]{1,32}$/.test(params.quality) && object(params.musicInfo));
        const expected = { installationId: params.installationId, siteKey: params.platform,
          requestedQuality: params.quality };
        const musicInfo = lxInfo(lxValue(params.musicInfo));
        return invoker.run(params.installationId, params.platform, 'musicUrl',
          { type: params.quality, musicInfo }, signal, (value, record) => ({
            installationId: params.installationId, generation: record.generation, contentHash: record.contentHash,
            platform: params.platform, quality: params.quality,
            ...mediaCandidate(value, expected),
          }));
      }),
    'music.script.invoke': business(['installationId', 'siteId', 'operation', 'payload'], undefined,
      (params, signal) => {
        installation(params.installationId);
        requireValue(typeof params.siteId === 'string' && sitePattern.test(params.siteId) &&
          typeof params.operation === 'string' && sitePattern.test(params.operation) && object(params.payload));
        const payload = lxValue(params.payload);
        const info = object(payload.musicInfo) ? lxInfo(payload.musicInfo) : undefined;
        return invoker.run(params.installationId, params.siteId, params.operation,
          info ? { ...payload, musicInfo: info } : payload, signal, value => value);
      }),
  };

  if (debug) {
    for (const [name, handler] of Object.entries(methods)) {
      const op = name.slice('music.script.'.length);
      const cat = op.startsWith('sources.') || op === 'close' ? 'runtime-node' : 'music-playback';
      const sub = `music.script.${op}`;
      methods[name] = async (parameters = {}, context = {}) => {
        const startedAt = performance.now();
        let rawError = null;
        debug.emit({ level: 'debug', cat, sub, event: 'script.call.start', data: { operation: op, input: parameters } });
        const reply = await handler(parameters, context, { onError: err => { rawError = err; } });
        debug.emit({
          level: reply?.ok === false ? 'warn' : 'debug',
          cat,
          sub,
          event: reply?.ok === false ? 'script.call.error' : 'script.call.end',
          durationMs: performance.now() - startedAt,
          data: reply?.ok === false
            ? { operation: op, input: parameters, code: reply.code }
            : { operation: op, result: reply?.value },
          error: reply?.ok === false ? rawError : null,
        });
        return reply;
      };
    }
  }

  return Object.freeze({
    id: 'music',
    ready: catalogApi.ready,
    version: contracts.music.version,
    contract: musicScriptContract,
    diagnostics: () => ({
      closed,
      installations: catalogApi.count(),
      activeOperations: active.size,
      activeCalls: activeCalls.size,
      pendingAdapterTasks: adapterTasks.size,
      host: host.stats(),
    }),
    methods: Object.freeze(methods),
    upload,
    close,
  });
}
