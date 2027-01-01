import { performance } from 'node:perf_hooks';
import {
  createNodeNetwork,
  createNodeSourceCapabilities,
  createPortableSourceAdapter,
  createScriptHost,
  ScriptHostError,
} from '@meowfilm/script-host';
import {
  createCapabilityClient,
  SourceRuntimeError,
} from '@meowfilm/source-runtime';

import { BridgeError } from '@meowfilm/runtime-bridge';
import { createSourceLibrary } from './source-library.mjs';
import { createSourceWebBroker } from './source-web.mjs';
import { createSourceRules } from './source-rules.mjs';
import { contracts } from '../contracts.mjs';

const sourceRuntimeContract = contracts.source.contract;
class Failure extends Error {
  constructor(code) {
    super(typeof code === 'string' && /^[A-Z][A-Z0-9_]{0,63}$/.test(code) ? code : 'SOURCE_FAILURE');
    this.code = this.message;
  }
}

const requireValue = (condition, code = 'INVALID_REQUEST') => {
  if (!condition) throw new Failure(code);
};
const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);

function text(value) {
  requireValue(typeof value === 'string' && value.trim().length > 0 &&
    !/[\u0000-\u001f\u007f]/.test(value));
}

function identifier(value) {
  text(value);
  requireValue(/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$(?![\s\S])/.test(value));
}

function integer(value, minimum = 0) {
  requireValue(Number.isSafeInteger(value) && value >= minimum);
}

function errorCode(error) {
  if (error instanceof Failure) return error.code;
  if (error instanceof BridgeError) return 'INVALID_REQUEST';
  if (['STORAGE_CORRUPT', 'STORAGE_SCHEMA'].includes(error?.code)) return 'CORRUPT_STORAGE';
  if (error?.code === 'STORAGE_CONFLICT') return 'STORAGE_CONFLICT';
  if (['STORAGE_IO', 'STORAGE_BUSY', 'STORAGE_FULL', 'STORAGE_READONLY', 'STORAGE_RESULT_LIMIT', 'STORAGE_ERROR'].includes(error?.code))
    return 'STORAGE_ERROR';
  const code = error instanceof ScriptHostError || error instanceof SourceRuntimeError
    ? error.code : error?.name === 'AbortError' ? 'CANCELLED' : '';
  return ({
    INVALID_ARGUMENT: 'INVALID_REQUEST',
    HOST_CLOSED: 'CLOSED',
    CANCELLED: 'CANCELLED',
    TIMEOUT: 'TIMEOUT',
    STALE_SESSION: 'STALE_SOURCE',
    DISABLED: 'SOURCE_DISABLED',
    NOT_FOUND: 'SOURCE_NOT_FOUND',
    ALREADY_EXISTS: 'STALE_SOURCE',
    RESOURCE_LIMIT: 'LIMIT',
    UNSUPPORTED_PROTOCOL: 'UNSUPPORTED_PROTOCOL',
    UNSUPPORTED_ACTION: 'UNSUPPORTED_ACTION',
    UNSUPPORTED_RULE: 'UNSUPPORTED_RULE',
    UNSUPPORTED_SCRIPT_ASYNC: 'UNSUPPORTED_RULE',
    UNSUPPORTED_OPTION: 'UNSUPPORTED_RULE',
    UNSUPPORTED_CRYPTO: 'CAPABILITY_UNAVAILABLE',
    UNSUPPORTED_DEPENDENCY: 'UNSUPPORTED_DEPENDENCY',
    CAPABILITY_UNAVAILABLE: 'CAPABILITY_UNAVAILABLE',
    NATIVE_ARTIFACT_INVALID: 'CAPABILITY_UNAVAILABLE',
    NATIVE_ABI_MISMATCH: 'CAPABILITY_UNAVAILABLE',
    PERMISSION_DENIED: 'PERMISSION_DENIED',
    WEB_INTERACTION_REQUIRED: 'WEB_INTERACTION_REQUIRED',
    NETWORK_ERROR: 'NETWORK_ERROR',
    HTTP_ERROR: 'HTTP_ERROR',
    INVALID_RESPONSE: 'INVALID_RESPONSE',
    STORAGE_ERROR: 'STORAGE_ERROR',
    STORAGE_CORRUPT: 'CORRUPT_STORAGE',
    STORAGE_SCHEMA: 'CORRUPT_STORAGE',
    CORRUPT_STORAGE: 'CORRUPT_STORAGE',
    SCRIPT_CLEANUP: 'SOURCE_CLEANUP',
  })[code] ?? 'SOURCE_FAILURE';
}

export function createSourceRuntimeModule({
  platform = 'unknown',
  dataRoot,
  openDatabase,
  debug,
} = {}) {
  const activeNetwork = createNodeNetwork({
    debug,
    debugCategory: 'novel',
    debugSub: 'source.http',
  });
  requireValue(typeof activeNetwork === 'function' &&
    typeof platform === 'string' && platform.length > 0);
  const web = createSourceWebBroker();
  const owner = createNodeSourceCapabilities({
    network: activeNetwork, web: input => web.interact(input),
    readStorage: input => library.readStorage(input),
    onProfileChange: prefix => library.profileChanged(prefix),
  });
  const capabilities = createCapabilityClient({
    invoke: (name, input, context) => {
      try { library.prepareCapability(name, input, context); }
      catch (error) {
        throw new ScriptHostError(error?.code === 'STALE_SOURCE' ? 'STALE_SESSION' : error?.code);
      }
      if (name === 'reader.values.read' || name === 'reader.values.apply') {
        return library.readerValues(name, input, context);
      }
      return owner.invoke(name, input, context);
    },
  });
  const adapter = createPortableSourceAdapter({
    capabilities,
    metadata: { platform },
    startupResource: (...args) => library.startupResource(...args),
  });
  const host = createScriptHost({
    adapters: { legado: adapter, qysg: adapter },
    debug,
  });
  const lifetime = new AbortController();
  const rules = createSourceRules({ debug });
  let closed = false;
  let closing;

  const success = value => ({ ok: true, contract: sourceRuntimeContract, value });
  const failure = error => ({ ok: false, contract: sourceRuntimeContract, code: errorCode(error) });
  const guard = signal => {
    requireValue(!closed, 'CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
  };
  const library = createSourceLibrary({ dataRoot, openDatabase, host, owner, web, debug,
    fail: code => new Failure(code), errorCode, guard, lifetime });

  function method(parametersUsed, body, { propagateSignal = false } = {}) {
    return async (parameters = {}, context = {}, debugHook) => {
      try {
        requireValue(object(context));
        const { signal } = context;
        requireValue(signal === undefined || signal instanceof AbortSignal);
        guard(signal);
        requireValue(object(parameters));
        const captured = Object.fromEntries(parametersUsed
          .filter(key => Object.hasOwn(parameters, key)).map(key => [key, parameters[key]]));
        const activeSignal = propagateSignal && signal ? AbortSignal.any([signal, lifetime.signal]) : lifetime.signal;
        const result = await body(captured, activeSignal);
        guard(activeSignal);
        return success(result);
      } catch (error) {
        debugHook?.onError?.(error);
        return failure(error);
      }
    };
  }

  async function shutdown() {
    if (closing) return closing;
    closed = true;
    lifetime.abort();
    web.close();
    library.retireAll();
    const rulesClosed = rules.close();
    closing = (async () => {
      let result;
      let hostClosed = true;
      let profilesReleased = true;
      try { result = await host.close(); }
      catch { hostClosed = false; }
      finally {
        await activeNetwork.close?.();
        try { await rulesClosed; } catch { hostClosed = false; }
        try { await library.close(); } catch { profilesReleased = false; }
      }
      requireValue(hostClosed && result?.cleanupComplete && profilesReleased, 'SOURCE_CLEANUP');
      return { closed: true, cleanupComplete: true };
    })();
    return closing;
  }

  const methods = {
    'source.runtime.rules.process': method(['request'], async (params, signal) => {
      try { return await rules.process(params.request, { signal }); }
      catch (error) { throw new Failure(error?.code); }
    }, { propagateSignal: true }),

  };

  const libraryParameters = {
    'library.exportCookies': [],
    'library.replaceCookies': ['items'],
    'library.invoke': ['installationId', 'revision', 'action', 'payload', 'callId'],
    'library.probe': ['installationId', 'revision', 'actions', 'callId'],
    'library.image': ['installationId', 'revision', 'url', 'bookUrl', 'kind'],
    'library.releaseImage': ['reference'],
  };
  for (const [name, parametersUsed] of Object.entries(libraryParameters)) {
    methods[`source.runtime.${name}`] = method(parametersUsed, (params, signal) => {
      if (parametersUsed.includes('installationId')) identifier(params.installationId);
      if (parametersUsed.includes('revision')) integer(params.revision, 1);
      if (name === 'library.replaceCookies') {
        requireValue(Array.isArray(params.items));
      }
      if (name === 'library.invoke') { identifier(params.action); requireValue(object(params.payload)); if (params.callId !== undefined) identifier(params.callId); }
      if (name === 'library.probe') { requireValue(Array.isArray(params.actions) && params.actions.every(action => typeof action === 'string' && action.length > 0)); if (params.callId !== undefined) identifier(params.callId); }
      if (name === 'library.image') {
        requireValue(typeof params.url === 'string' && typeof params.bookUrl === 'string' &&
          ['cover', 'content'].includes(params.kind));
      }
      if (name === 'library.releaseImage') {
        requireValue(typeof params.reference === 'string' &&
          /^\/v1\/source\/images\/[A-Za-z0-9-]+$/.test(params.reference));
      }
      return library.methods[name](params, signal);
    }, { propagateSignal: name === 'library.probe' });
  }
  methods['source.runtime.web.respond'] = method(['id', 'result', 'cancelled'], params => {
    identifier(params.id);
    requireValue(params.cancelled === undefined || typeof params.cancelled === 'boolean');
    requireValue(!(params.cancelled === true && Object.hasOwn(params, 'result')));
    requireValue(params.cancelled === true || Object.hasOwn(params, 'result'));
    return web.respond(params);
  });

  if (debug) {
    for (const [name, handler] of Object.entries(methods)) {
      const op = name.slice('source.runtime.'.length);
      methods[name] = async (parameters = {}, context = {}) => {
        const startedAt = performance.now();
        let rawError = null;
        const cat = 'novel';
        const sub = `source.${op}`;
        debug.emit({ level: 'debug', cat, sub, event: 'source.call.start', data: { operation: op, input: parameters } });
        const reply = await handler(parameters, context, { onError: err => { rawError = err; } });
        debug.emit({
          level: reply?.ok === false ? 'warn' : 'debug',
          cat,
          sub,
          event: reply?.ok === false ? 'source.call.error' : 'source.call.end',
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

  const close = async debugHook => {
    try { return success(await shutdown()); }
    catch (error) { debugHook?.onError?.(error); return failure(error); }
  };
  const immutableMethods = Object.freeze(methods);
  return Object.freeze({
    id: 'source',
    ready: library.ready,
    version: contracts.source.version,
    contract: sourceRuntimeContract,
    diagnostics: () => ({
      closed,
      webPending: web.pendingCount(),
      activeEventStreams: web.activeEventStreams(),
      host: host.stats(),
      rules: rules.diagnostics(),
      library: library.diagnostics(),
    }),
    clearMemoryCache: () => library.clearMemoryCache(),
    settingsChanged: change => library.settingsChanged(change),
    methods: immutableMethods,
    events(url, context) {
      if (closed) throw new Failure('CLOSED');
      if (context?.signal?.aborted) throw new Failure('CANCELLED');
      const id = url.pathname.split('/')[4];
      const raw = url.searchParams.get('after');
      requireValue(url.searchParams.getAll('after').length <= 1);
      const after = raw === null ? -1 : (/^(?:-1|0|[1-9][0-9]*)$/.test(raw) ? Number(raw) : NaN);
      requireValue(Number.isSafeInteger(after) && after >= -1);
      debug?.emit({ level: 'debug', cat: 'novel', sub: 'source.web.events', event: 'events.subscribe', data: { sessionId: id, after } });
      return web.events(id, after, context?.signal);
    },
    close: () => close(),
    image: (reference, context) => library.image(reference, context),
  });
}
