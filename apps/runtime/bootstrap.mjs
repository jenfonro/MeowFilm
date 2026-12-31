import { performance } from 'node:perf_hooks';
import { BridgeError, HTTP_PROTOCOL, createHttpServer, validateSession } from '@meowfilm/runtime-bridge';
import { registerProtectedPort } from '@meowfilm/runtime-bridge/transport';
import { contracts } from './contracts.mjs';
import { createNodeDebug } from './debug.mjs';

const invalid = () => { throw new BridgeError('INVALID_REQUEST'); };
const publicCodes = new Set(['INVALID_REQUEST', 'METHOD_NOT_FOUND', 'PERMISSION_DENIED',
  'CLOSED', 'CANCELLED', 'TIMEOUT', 'INVALID_RESPONSE', 'PAYLOAD_TOO_LARGE']);
const validCode = code => typeof code === 'string' && /^[A-Z][A-Z0-9_]{0,63}$/.test(code);
const success = value => ({ ok: true, contract: HTTP_PROTOCOL, value });
const uploadStatus = reply => reply.ok ? 200 : ({ INVALID_REQUEST: 400, NOT_FOUND: 404,
  METHOD_NOT_FOUND: 404, PERMISSION_DENIED: 403, CLOSED: 503, CANCELLED: 499,
  TIMEOUT: 504, PAYLOAD_TOO_LARGE: 413, STORAGE_BUSY: 503, SCRIPT_INTEGRITY: 422 })[reply.code] ?? 502;
const failureCode = id => ({ music: 'SCRIPT_FAILURE', source: 'SOURCE_FAILURE',
  cat: 'SCRIPT_EXCEPTION', pan: 'PAN_FAILURE', tmdb: 'UPSTREAM_FORMAT', douban: 'UPSTREAM_FORMAT',
  film: 'UPSTREAM_ERROR', netease: 'SDK_FAILURE', 'music-platform': 'INVALID_RESPONSE', sync: 'SYNC_FAILURE' })[id];
function failureReply(error, contract, moduleId) {
  const code = moduleId === undefined ? (publicCodes.has(error?.code) ? error.code : 'INVALID_RESPONSE')
    : (validCode(error?.code) ? error.code : failureCode(moduleId));
  return { ok: false, contract, code,
    ...(Number.isSafeInteger(error?.retryAfterSeconds) && error.retryAfterSeconds > 0
      ? { retryAfterSeconds: error.retryAfterSeconds } : {}) };
}
const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const plain = value => object(value) && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null);
const SETTINGS_CHANGE_SHAPES = {
  'novel.sources': { sections: 'strings', sources: 'strings' },
  'cat.sources': { sections: ['port', 'providers', 'mappings', 'scripts'], scripts: 'strings', providers: ['baidu', 'quark', 'uc', 'tianyi', 'yidong'] },
  'pan.accounts': { providers: ['baidu', 'quark', 'uc', 'tianyi', 'yidong'], action: ['replace', 'clear'] },
  tmdb: { fields: ['apiBase', 'imageBase', 'apiKey', 'accessToken', 'language', 'region', 'includeAdult'] },
  douban: { fields: ['apiBase', 'searchBase', 'imageBase', 'apiProxy', 'imageProxy', 'cookie'] },
  'film.rules': { groups: ['episodeCleanRegexRules', 'episodeRules', 'movieRules', 'aggregateRegexRules', 'seasonRules'] },
  'film.preferences': { fields: ['ruleOrder', 'panOrder', 'keywords', 'siteCleanKeywords', 'metadataViewProvider'] },
  'film.video-sources': { action: ['upsert', 'remove', 'reorder', 'sync'], keys: 'keys' },
};
function validateSettingsChangedPayload(input) {
  if (!plain(input) || Object.keys(input).some(key => !['block', 'sections', 'scripts', 'providers', 'action', 'fields', 'groups', 'keys', 'sources'].includes(key)) || !Object.hasOwn(SETTINGS_CHANGE_SHAPES, input.block)) invalid();
  const allowed = SETTINGS_CHANGE_SHAPES[input.block];
  for (const [key, value] of Object.entries(input)) {
    if (key === 'block') continue;
    const rule = allowed[key];
    if (!rule) invalid();
    if (rule === 'strings') { if (!Array.isArray(value) || value.some(item => typeof item !== 'string' || !item.length)) invalid(); }
    else if (rule === 'keys') { if (!Array.isArray(value) || value.some(item => !plain(item) || Object.keys(item).some(field => !['installationId', 'siteKey'].includes(field)) || !['installationId', 'siteKey'].every(field => typeof item[field] === 'string' && item[field].length))) invalid(); }
    else if (key === 'action') { if (!rule.includes(value)) invalid(); }
    else if (Array.isArray(rule)) { if (!Array.isArray(value) || value.some(item => !rule.includes(item))) invalid(); }
    else invalid();
  }
}

export async function closeModulesInOrder(modules, { debug } = {}) {
  const startedAt = debug ? performance.now() : 0;
  const list = Array.isArray(modules) ? [...new Set(modules)] : [];
  const stage1 = list.filter(module => module?.id === 'film' || module?.id === 'music-platform');
  const stage3 = list.filter(module => ['pan', 'tmdb', 'douban', 'netease'].includes(module?.id));
  const staged = new Set([...stage1, ...stage3]);
  // Stage 2 includes music, cat, source, and sync (after Stage 1 film stops/flushes, before Stage 3).
  const stage2 = list.filter(module => !staged.has(module));
  const results = [];
  for (const group of [stage1, stage2, stage3]) {
    if (group.length) results.push(...await Promise.allSettled(group.map(module => Promise.resolve().then(() => module?.close?.()))));
  }
  const failed = results.filter(result => result.status === 'rejected' || result.value?.ok === false);
  debug?.emit({ level: failed.length ? 'error' : 'info', cat: 'runtime-node', sub: 'runtime.dispose',
    event: failed.length ? 'runtime.dispose.error' : 'runtime.dispose.end', durationMs: debug ? performance.now() - startedAt : undefined,
    data: { moduleCount: list.length, failedCount: failed.length }, error: failed.find(result => result.status === 'rejected')?.reason });
  if (failed.length) {
    const first = failed[0];
    throw first.status === 'rejected' ? first.reason : first.value;
  }
}

/** Lifecycle session configuration; no platform bootstrap or persistent identity. */
export function createAppRuntime({ sessionId, sessionToken,
  product = 'aggregate', modules, settingsChanged, debug: rawDebug, storageHost } = {}) {
  validateSession({ sessionId });
  if (typeof product !== 'string' || !/^[a-z][a-z0-9-]{0,63}$(?![\s\S])/.test(product) ||
      settingsChanged !== undefined && typeof settingsChanged !== 'function') invalid();
  const debug = rawDebug !== undefined ? createNodeDebug(rawDebug) : null;
  let disposed = false, disposal, shutdown, closing;
  const protectedPorts = new Set();
  let currentPortRelease;
  const dispose = () => disposal ??= closeModulesInOrder(modules, { debug });
  const descriptors = [], methods = new Map(), owners = new Map();
  try {
    if (!Array.isArray(modules) || !modules.length) invalid();
    for (const module of modules) {
      const contract = contracts[module?.id];
      if (!contract || owners.has(module.id) || typeof module.close !== 'function' ||
          !module.methods || typeof module.methods !== 'object') invalid();
      const entries = Object.entries(module.methods);
      for (const [name, handler] of entries) {
        if (!name.startsWith(contract.prefix) || typeof handler !== 'function' || methods.has(name)) invalid();
        methods.set(name, handler);
      }
      owners.set(module.id, module);
      descriptors.push({ id: module.id, version: module.version, contract: module.contract,
        methods: entries.map(([name]) => name).sort() });
    }
    if (debug) {
      debug.emit({
        level: 'info',
        cat: 'runtime-node',
        sub: 'runtime.assembly',
        event: 'runtime.assembled',
        data: { product, sessionId, modules: descriptors.map(item => ({ id: item.id, contract: item.contract, version: item.version, methodCount: item.methods.length })) },
      });
    }
  } catch (error) {
    if (debug) {
      debug.emit({ level: 'error', cat: 'runtime-node', sub: 'runtime.assembly', event: 'runtime.assembly.error', data: { product, sessionId }, error });
    }
    throw error;
  }
  function collectModuleDiagnostics() {
    const out = {};
    for (const [id, module] of owners.entries()) {
      if (typeof module.diagnostics !== 'function') {
        out[id] = { contract: module.contract, version: module.version };
        continue;
      }
      try {
        out[id] = module.diagnostics();
      } catch (error) {
        out[id] = { error: error?.message ?? String(error) };
      }
    }
    if (storageHost) {
      try {
        out.storage = storageHost.diagnostics();
      } catch (error) {
        out.storage = { error: error?.message ?? String(error) };
      }
    }
    return out;
  }
  function wrapRoute(route, meta) {
    if (!debug || !route) return route;
    const originalHandler = route.handler;
    return {
      ...route,
      handler: async (input, context) => {
        const opId = context?.debugOpId || context?.requestId;
        const traceId = context?.debugTraceId;
        const startedAt = performance.now();
        return debug.runWithContext({ opId, traceId }, async () => {
          const startData = {
            method: meta.httpMethod,
            path: meta.path,
            ...(meta.search ? { query: meta.search } : {}),
            requestId: context?.requestId,
            ...(meta.moduleId ? { moduleId: meta.moduleId } : {}),
            ...(meta.rpcMethod ? { rpcMethod: meta.rpcMethod } : {}),
            ...(meta.inputSummary ? meta.inputSummary(input) : meta.rpcMethod
              ? { inputKeys: input && typeof input === 'object' ? Object.keys(input) : [], inputType: typeof input }
              : input !== null && input !== undefined ? { input } : {}),
          };
          debug.emit({ level: 'debug', cat: 'runtime-bridge', sub: meta.sub, event: 'http.request', data: startData });
          try {
            const reply = await originalHandler(input, context);
            const durationMs = performance.now() - startedAt;
            if (route.responseType === 'stream') {
              if (reply?.ok === false) {
                debug.emit({
                  level: 'warn',
                  cat: 'runtime-bridge',
                  sub: meta.sub,
                  event: 'http.stream.rejected',
                  durationMs,
                  data: { method: meta.httpMethod, path: meta.path, code: reply.code, contract: reply.contract },
                });
              } else {
                debug.emit({
                  level: 'debug',
                  cat: 'runtime-bridge',
                  sub: meta.sub,
                  event: 'http.stream.open',
                  durationMs,
                  data: { method: meta.httpMethod, path: meta.path, status: reply?.status, headers: reply?.headers },
                });
                const body = reply?.body;
                if (body && typeof body.once === 'function') {
                  const contentType = String(reply?.headers?.['content-type'] ?? reply?.headers?.['Content-Type'] ?? '');
                  const isSse = contentType.toLowerCase().startsWith('text/event-stream');
                  let sseEvents = 0;
                  if (isSse && typeof reply?.observe === 'function') {
                    reply.observe(chunk => {
                        debug.emit({
                          level: 'debug',
                          cat: 'runtime-bridge',
                          sub: meta.sub,
                          event: 'http.sse.event',
                          opId,
                          traceId,
                          data: { path: meta.path, index: ++sseEvents, chunk },
                        });
                    });
                  }
                  let streamDone = false;
                  const finishStream = (reason, streamError) => {
                    if (streamDone) return;
                    streamDone = true;
                    debug.emit({
                      level: streamError ? 'warn' : 'debug',
                      cat: 'runtime-bridge',
                      sub: meta.sub,
                      event: streamError ? 'http.stream.error' : 'http.stream.close',
                      opId,
                      traceId,
                      durationMs: performance.now() - startedAt,
                      data: {
                        method: meta.httpMethod,
                        path: meta.path,
                        reason,
                        ...(isSse ? { eventCount: sseEvents } : {}),
                      },
                      error: streamError ?? null,
                    });
                  };
                  body.once('end', () => finishStream('end'));
                  body.once('error', err => finishStream('error', err));
                  body.once('close', () => finishStream('close'));
                }
              }
              return reply;
            }
            debug.emit({
              level: reply?.ok === false ? 'warn' : 'debug',
              cat: 'runtime-bridge',
              sub: meta.sub,
              event: 'http.response',
              durationMs,
              data: {
                method: meta.httpMethod,
                path: meta.path,
                ...(meta.rpcMethod ? { rpcMethod: meta.rpcMethod } : {}),
                ok: reply?.ok,
                ...(reply?.ok === false ? { code: reply.code } : meta.rpcMethod ? {} : { value: reply?.value }),
              },
            });
            return reply;
          } catch (error) {
            debug.emit({
              level: 'error',
              cat: 'runtime-bridge',
              sub: meta.sub,
              event: 'http.error',
              durationMs: performance.now() - startedAt,
              data: { method: meta.httpMethod, path: meta.path, ...(meta.rpcMethod ? { rpcMethod: meta.rpcMethod } : {}) },
              error,
            });
            throw error;
          }
        });
      },
    };
  }
  function resolveDebugRoute(method, url, headers) {
    if (!debug || url.search) return;
    const hasJsonContent = headers?.['content-type'] === 'application/json';
    const optionalJsonContent = hasJsonContent ? {
      contentType: 'application/json',
      validate(input) { if (!object(input)) invalid(); },
    } : {};
    const withCtx = fn => (input, context) => debug.runWithContext(
      { opId: context?.debugOpId, traceId: context?.debugTraceId },
      () => fn(input, context),
    );
    if (method === 'GET' && url.pathname === '/v1/debug/diagnostics') {
      return {
        contract: HTTP_PROTOCOL,
        handler: withCtx(() => success(debug.getDiagnostics({
          activeRequests: server.state.active,
          moduleDiagnostics: collectModuleDiagnostics(),
        }))),
      };
    }
    if (method === 'POST' && url.pathname === '/v1/debug/config') {
      return {
        contract: HTTP_PROTOCOL,
        contentType: 'application/json',
        validate(input) { debug.validateConfigPatch(input); },
        handler: withCtx(input => success(debug.updateConfig(input))),
      };
    }
    if (method === 'POST' && url.pathname === '/v1/debug/gc') {
      return {
        contract: HTTP_PROTOCOL,
        ...optionalJsonContent,
        handler: withCtx(() => success(debug.runGc({
          clearCaches() {
            const cleared = {};
            for (const [id, module] of owners.entries()) {
              if (typeof module.clearMemoryCache !== 'function') continue;
              try { cleared[id] = module.clearMemoryCache(); }
              catch (error) { cleared[id] = { error: error?.message ?? String(error) }; }
            }
            return cleared;
          },
        }))),
      };
    }
    if (method === 'POST' && url.pathname === '/v1/debug/heapsnapshot') {
      return {
        contract: HTTP_PROTOCOL,
        ...optionalJsonContent,
        handler: withCtx(() => success(debug.writeHeapSnapshot())),
      };
    }
    if (method === 'POST' && url.pathname === '/v1/debug/cpu-profile') {
      return {
        contract: HTTP_PROTOCOL,
        ...(hasJsonContent ? {
          contentType: 'application/json',
          validate(input) {
            if (!object(input)) invalid();
            if (input.durationMs !== undefined &&
                (!Number.isSafeInteger(input.durationMs) || input.durationMs < 500 || input.durationMs > 60000)) invalid();
          },
        } : {}),
        handler: withCtx(async (input, context) => {
          const durationMs = input?.durationMs ?? 5000;
          return success(await debug.captureCpuProfile({ durationMs, signal: context?.signal }));
        }),
      };
    }
  }
  let server;
  try {
    server = createHttpServer({ sessionId, sessionToken, resolve: ({ method, url, headers }) => {
    if (debug && url.pathname.startsWith('/v1/debug/')) {
      return resolveDebugRoute(method, url, headers);
    }
    if (method === 'GET' && url.pathname === '/v1/describe' && !url.search) {
      return wrapRoute({ contract: HTTP_PROTOCOL,
        handler: () => success({ protocol: HTTP_PROTOCOL, product, modules: descriptors }) },
      { httpMethod: method, path: url.pathname, sub: 'runtime.describe' });
    }
    if (method === 'POST' && url.pathname === '/v1/settings/changed' && !url.search && settingsChanged) {
      return wrapRoute({ contract: HTTP_PROTOCOL, contentType: 'application/json',
        validate: validateSettingsChangedPayload,
        handler: async input => {
          try {
            if (disposed) throw new BridgeError('CLOSED');
            await settingsChanged(input);
            return success({ notified: true });
          } catch (error) {
            if (debug) {
              debug.emit({ level: 'error', cat: 'runtime-node', sub: 'settings.changed',
                event: 'settings.changed.error', data: { block: input?.block }, error });
            }
            return failureReply(error, HTTP_PROTOCOL);
          }
        } }, { httpMethod: method, path: url.pathname, sub: 'runtime.settings' });
    }
    const parts = url.pathname.split('/');
    const module = owners.get(parts[2]), contract = contracts[parts[2]];
    if (!module || parts[1] !== 'v1') return;
    if (method === 'GET' && parts.length === 5 && parts[3] === 'events' && module.events) {
      return wrapRoute({ contract: module.contract, responseType: 'stream',
        handler: async (_input, context) => {
          if (disposed) return { ok: false, contract: module.contract, code: 'CLOSED' };
          try { return await module.events(url, context); }
          catch (error) {
            if (debug) {
              debug.emit({ level: 'error', cat: 'runtime-node', sub: `${module.id}.events`,
                event: 'module.events.error', data: { path: url.pathname, query: url.search }, error });
            }
            return failureReply(error, module.contract, module.id);
          }
        } }, { httpMethod: method, path: url.pathname, search: url.search, moduleId: module.id, sub: `${module.id}.events` });
    }
    if (method === 'GET' && parts[3] === 'images' && module.image && !url.search) {
      return wrapRoute({ contract: module.contract, responseType: 'stream',
        handler: async (_input, context) => {
          if (disposed) return { ok: false, contract: module.contract, code: 'CLOSED' };
          try { return await module.image(url.pathname, context); }
          catch (error) {
            if (debug) {
              debug.emit({ level: 'error', cat: 'runtime-node', sub: `${module.id}.image`,
                event: 'module.image.error', data: { path: url.pathname }, error });
            }
            return failureReply(error, module.contract, module.id);
          }
        } }, { httpMethod: method, path: url.pathname, moduleId: module.id, sub: `${module.id}.image` });
    }
    if (method === 'PUT' && parts.length === 6 && parts[3] === 'sources' && module.upload) {
      let installationId, basename;
      try {
        installationId = decodeURIComponent(parts[4]);
        const query = url.search.slice(1).split('&').filter(Boolean);
        if (query.length > 1 || query.length && !query[0].startsWith('basename=')) invalid();
        if (query.length) basename = decodeURIComponent(query[0].slice('basename='.length));
      } catch { invalid(); }
      if (!/^[1-9][0-9]*$(?![\s\S])/.test(parts[5]) || !Number.isSafeInteger(Number(parts[5]))) invalid();
      const sourceRevision = Number(parts[5]);
      return wrapRoute({ contract: module.contract, contentType: 'application/octet-stream',
        status: uploadStatus,
        handler: (bytes, context) => module.upload({ installationId, sourceRevision,
          ...(basename === undefined ? {} : { basename }) }, bytes, context) },
      {
        httpMethod: method,
        path: url.pathname,
        search: url.search,
        moduleId: module.id,
        sub: `${module.id}.upload`,
        inputSummary: bytes => ({ installationId, sourceRevision, ...(basename !== undefined ? { basename } : {}),
          bytes: bytes?.byteLength ?? 0 }),
      });
    }
    if (method !== 'POST' || parts.length !== 4 || url.search) return;
    const rpcMethod = contract.prefix + parts[3];
    const handler = methods.get(rpcMethod);
    if (!handler) return;
    return wrapRoute({ contract: module.contract, contentType: 'application/json',
      handler: async (input, context) => {
        if (disposed) throw new BridgeError('CLOSED');
        try {
          const reply = await handler(input, context);
          if (reply?.ok === false && reply.contract === contract.contract && !validCode(reply.code)) {
            if (debug) {
              debug.emit({ level: 'error', cat: 'runtime-node', sub: rpcMethod,
                event: 'module.reply.unmapped_code', data: { moduleId: module.id, rpcMethod, rawCode: reply.code } });
            }
            return { ok: false, contract: contract.contract, code: failureCode(module.id) };
          }
          return reply;
        } catch (error) {
          if (debug) {
            debug.emit({ level: 'error', cat: 'runtime-node', sub: rpcMethod,
              event: 'module.method.exception',
              data: module.id === 'sync'
                ? { moduleId: module.id, rpcMethod, inputKeys: input && typeof input === 'object' ? Object.keys(input) : [] }
                : { moduleId: module.id, rpcMethod, input },
              error });
          }
          return failureReply(error, contract.contract, module.id);
        }
      } }, { httpMethod: method, path: url.pathname, moduleId: module.id, rpcMethod, sub: rpcMethod });
  } });
  } catch (error) {
    if (debug) {
      debug.emit({ level: 'error', cat: 'runtime-node', sub: 'runtime.assembly', event: 'runtime.server.error', data: { product, sessionId }, error });
    }
    throw error;
  }
  const runtime = Object.freeze({
    get baseUrl() { return server.baseUrl; },
    get state() { return server.state; },
    async start() {
      if (disposed) throw new BridgeError('CLOSED');
      const startedAt = debug ? performance.now() : 0;
      if (debug) {
        debug.emit({ level: 'info', cat: 'runtime-node', sub: 'runtime.start', event: 'runtime.start.begin', data: { product } });
      }
      try {
        await Promise.all(modules.map(module => module.ready));
        if (disposed) throw new BridgeError('CLOSED');
        await server.start();
        currentPortRelease = registerProtectedPort(Number(new URL(server.baseUrl).port));
        protectedPorts.add(currentPortRelease);
        if (debug) {
          debug.emit({
            level: 'info',
            cat: 'runtime-node',
            sub: 'runtime.start',
            event: 'runtime.start.ready',
            durationMs: performance.now() - startedAt,
            data: { product, baseUrl: server.baseUrl },
          });
          await debug.flush();
        }
        return runtime;
      }
      catch (error) {
        if (debug) {
          debug.emit({
            level: 'error',
            cat: 'runtime-node',
            sub: 'runtime.start',
            event: 'runtime.start.error',
            durationMs: performance.now() - startedAt,
            data: { product },
            error,
          });
        }
        await dispose().catch(() => {});
        throw error;
      }
    },
    async rebind() {
      if (disposed) throw new BridgeError('CLOSED');
      const nextBaseUrl = await server.rebind();
      const nextRelease = registerProtectedPort(Number(new URL(nextBaseUrl).port));
      protectedPorts.add(nextRelease);
      const previousRelease = currentPortRelease;
      currentPortRelease = nextRelease;
      if (previousRelease) { previousRelease(); protectedPorts.delete(previousRelease); }
      for (const module of modules) {
        if (typeof module.rebind === 'function') {
          await module.rebind();
        }
      }
      debug?.emit({
        level: 'info',
        cat: 'runtime-node',
        sub: 'runtime.rebind',
        event: 'runtime.rebind.ready',
        data: { product, baseUrl: nextBaseUrl },
      });
      return nextBaseUrl;
    },
    close() {
      return closing ??= (async () => {
        const startedAt = debug ? performance.now() : 0;
        if (debug) {
          debug.emit({ level: 'info', cat: 'runtime-node', sub: 'runtime.close', event: 'runtime.close.begin', data: { product } });
        }
        let serverError, disposeError;
        disposed = true;
        try { await server.close(); } catch (error) { serverError = error; }
        for (const release of protectedPorts) release();
        protectedPorts.clear();
        try { await dispose(); } catch (error) { disposeError = error; }
        const results = [serverError, disposeError].filter(Boolean).map(reason => ({ status: 'rejected', reason }));
        if (debug) {
          const failed = results.filter(result => result.status === 'rejected');
          debug.emit({
            level: failed.length ? 'error' : 'info',
            cat: 'runtime-node',
            sub: 'runtime.close',
            event: failed.length ? 'runtime.close.error' : 'runtime.close.end',
            durationMs: performance.now() - startedAt,
            data: { product, failedCount: failed.length },
            error: failed[0]?.reason,
          });
        }
        if (results.some(result => result.status === 'rejected')) throw results.find(result => result.status === 'rejected').reason;
      })();
    },
  });
  return runtime;
}
