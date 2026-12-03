import { createHash } from 'node:crypto';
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
  normalizeSourceDefinition,
  SourceRuntimeError,
} from '@meowfilm/source-runtime';

import { BridgeError } from '@meowfilm/runtime-bridge';
import { isRawJSON, stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { canonicalJSON } from './json-canonical.mjs';
import { SourceCandidates, InstallationOperations } from './source-candidates.mjs';
import { createSourceLibrary } from './source-library.mjs';
import { createSourceWebBroker } from './source-web.mjs';
import { createSourceRules } from './source-rules.mjs';
import { contracts } from '../contracts.mjs';

const sourceRuntimeContract = contracts.source.contract;
const protocols = new Set(['legado', 'qysg', 'cat']);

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
const digest = value => createHash('sha256').update(value).digest('hex');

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

function metadataValue(value) {
  requireValue(object(value));
  return value;
}

const canonical = value => canonicalJSON(value, 0);

function errorCode(error) {
  if (error instanceof Failure) return error.code;
  if (error instanceof BridgeError) return 'INVALID_REQUEST';
  if (['STORAGE_CORRUPT', 'STORAGE_SCHEMA'].includes(error?.code)) return 'CORRUPT_STORAGE';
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
    VIRTUAL_ROUTE_NOT_FOUND: 'VIRTUAL_ROUTE_NOT_FOUND',
  })[code] ?? 'SOURCE_FAILURE';
}

export function createSourceRuntimeModule({
  platform = 'unknown',
  dataRoot,
  openDatabase,
  configurationOwner = 'runtime',
  debug,
} = {}) {
  const activeNetwork = createNodeNetwork({
    debug,
    debugCategory: scope => scope?.protocol === 'cat' ? 'film-catalog' : 'novel',
    debugSub: 'source.http',
  });
  requireValue(typeof activeNetwork === 'function' &&
    typeof platform === 'string' && platform.length > 0 &&
    ['runtime', 'native'].includes(configurationOwner));
  const web = createSourceWebBroker();
  const stateListeners = new Set();
  const notifyStateChanged = () => { for (const listener of stateListeners) { try { listener(); } catch {} } };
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
  });
  const host = createScriptHost({
    adapters: { legado: adapter, qysg: adapter, cat: adapter },
    debug,
  });
  const sources = new SourceCandidates({ module: 'source', fail: code => new Failure(code) });
  const operations = new InstallationOperations();
  const bindings = new Map();
  const initialLoads = new Map();
  const profileInstallations = new Set();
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
  const library = createSourceLibrary({ dataRoot, openDatabase, host, owner, web, network: activeNetwork, configurationOwner,
    fail: code => new Failure(code), errorCode, guard, lifetime,
    externalInstallation: id => bindings.has(id) || operations.has(id), operations, debug });
  const current = id => host.list().find(value => value.installationId === id);
  const instance = (binding, live = current(binding.installationId)) => {
    requireValue(live && live.generation === binding.generation, 'STALE_SOURCE');
    return {
      installationId: binding.installationId,
      revision: binding.revision,
      generation: binding.generation,
      state: live.state,
      protocol: live.protocol,
      importedProtocol: binding.importedProtocol,
      version: live.version,
      contentHash: live.contentHash,
      uploadHash: binding.uploadHash,
      capabilities: live.capabilities,
    };
  };
  const cleanup = installationId => {
    requireValue(!host.stats().cleanupIssues.some(issue =>
      issue.installationId === installationId) &&
      host.cleanupPending(installationId) === 0, 'SOURCE_CLEANUP');
  };
  const releaseProfiles = async (installationId, keepGeneration) => {
    const keep = keepGeneration === undefined
      ? '' : `source:${installationId}:${keepGeneration}`;
    try { await owner.releaseProfiles(`source:${installationId}:`, keep); }
    catch { throw new Failure('SOURCE_CLEANUP'); }
  };
  const checkGeneration = (binding, live) => {
    if (!binding || !live || binding.generation === live.generation) return;
    requireValue(live.generation > binding.generation &&
      live.contentHash === binding.contentHash && live.version === binding.version &&
      live.protocol === binding.protocol, 'SOURCE_CLEANUP');
  };
  const refreshBinding = async (binding, live) => {
    if (!binding || !live || binding.generation === live.generation) return;
    checkGeneration(binding, live);
    cleanup(binding.installationId);
    await releaseProfiles(binding.installationId, live.generation);
    requireValue(current(binding.installationId)?.generation === live.generation, 'STALE_SOURCE');
    binding.generation = live.generation;
    binding.observe = host.observe(binding.installationId);
  };
  const interruptLoad = params => {
    if (!operations.has(params.installationId)) return;
    const stop = host.captureInitialization(params.installationId);
    if (!stop) return;
    const old = bindings.get(params.installationId), live = current(params.installationId);
    if ((old?.revision ?? 0) !== params.expectedRevision) return;
    requireValue(!old || params.revision >= old.revision, 'STALE_SOURCE');
    sources.peek(params.installationId, params.sourceRevision);
    if (old?.revision === params.revision) return;
    requireValue(!old || live?.generation === old.generation && live.state === 'ready', 'SOURCE_DISABLED');
    stop();
  };
  const interruptUnload = params => {
    if (!operations.has(params.installationId)) return;
    const binding = bindings.get(params.installationId), live = current(params.installationId);
    if (!binding) {
      const initial = initialLoads.get(params.installationId);
      if (!initial) return;
      requireValue(initial.revision === params.revision && params.generation === undefined, 'STALE_SOURCE');
      host.captureInitialization(params.installationId)?.();
      return initial;
    }
    if (binding?.revision !== params.revision || live?.generation !== binding?.generation ||
        params.generation !== undefined && params.generation !== binding?.generation) return;
    host.captureInitialization(params.installationId)?.();
  };

  function method(parametersUsed, body) {
    return async (parameters = {}, context = {}, debugHook) => {
      try {
        requireValue(object(context));
        const { signal } = context;
        requireValue(signal === undefined || signal instanceof AbortSignal);
        guard(signal);
        requireValue(object(parameters));
        const captured = Object.fromEntries(parametersUsed
          .filter(key => Object.hasOwn(parameters, key)).map(key => [key, parameters[key]]));
        const active = signal ? AbortSignal.any([lifetime.signal, signal]) : lifetime.signal;
        const result = await body(captured, active);
        guard(active);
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
    sources.close();
    const rulesClosed = rules.close();
    closing = (async () => {
      let result;
      let hostClosed = true;
      let profilesReleased = true;
      try { result = await host.close(); }
      catch { hostClosed = false; }
      finally {
        await operations.drain();
        await activeNetwork.close?.();
        try { await rulesClosed; } catch { hostClosed = false; }
        try { await library.close(); } catch { profilesReleased = false; }
        for (const id of bindings.keys()) profileInstallations.add(id);
        const released = await Promise.allSettled(
          [...profileInstallations].map(id => releaseProfiles(id)),
        );
        profilesReleased &&= released.every(value => value.status === 'fulfilled');
        bindings.clear();
        profileInstallations.clear();
        notifyStateChanged();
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
    }),
    'source.runtime.load': method([
      'sourceRevision', 'installationId', 'revision', 'expectedRevision', 'protocol', 'version', 'metadata',
    ], (params, signal) => {
      guard(signal);
      identifier(params.installationId);
      requireValue(!library.owns(params.installationId), 'STALE_SOURCE');
      integer(params.revision, 1);
      integer(params.expectedRevision);
      if (params.protocol !== undefined) {
        text(params.protocol);
        requireValue(protocols.has(params.protocol), 'UNSUPPORTED_PROTOCOL');
      }
      const version = params.version ?? '1.0.0';
      text(version);
      requireValue(/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$(?![\s\S])/.test(version));
      const metadata = metadataValue(params.metadata ?? {});
      integer(params.sourceRevision, 1);
      interruptLoad(params);
      return operations.run(params.installationId, async () => {
        guard(signal);
        const id = params.installationId;
        const old = bindings.get(id);
        const live = current(id);
        requireValue((old?.revision ?? 0) === params.expectedRevision, 'STALE_SOURCE');
        await refreshBinding(old, live);
        guard(signal);
        requireValue(Boolean(old) === Boolean(live), 'SOURCE_CLEANUP');
        requireValue(!old || params.revision >= old.revision, 'STALE_SOURCE');
        const uploaded = sources.peek(id, params.sourceRevision);
        let execution = uploaded.execution;
        if (!execution || execution.inputProtocol !== params.protocol) {
          try {
            const normalized = normalizeSourceDefinition(uploaded.source, params.protocol);
            const source = stringifyJSONValue(normalized.source);
            const hash = source === uploaded.source ? uploaded.contentHash
              : source === execution?.source ? execution.hash : digest(source);
            // Revision equality retains the existing object-order-independent
            // definition identity, separate from actual executed byte identity.
            const identity = canonical(normalized.source);
            execution = { inputProtocol: params.protocol, protocol: normalized.protocol,
              importedProtocol: normalized.importedProtocol, source, hash,
              identityHash: identity === source ? hash : digest(identity) };
            uploaded.execution = execution;
          } catch (error) {
            sources.finish(sources.take(id, params.sourceRevision));
            throw error;
          }
        }
        const { protocol, importedProtocol, source: normalizedSource, hash: executionHash, identityHash } = execution;
        const signature = digest(canonical({
          protocol,
          importedProtocol,
          contentHash: identityHash,
          version,
          metadata,
        }));
        if (old?.revision === params.revision) {
          requireValue(old.signature === signature, 'SOURCE_INTEGRITY');
          requireValue(live.generation === old.generation && live.state === 'ready', 'SOURCE_DISABLED');
          sources.finish(sources.take(id, params.sourceRevision), true);
          return { instance: instance(old, live) };
        }
        requireValue(!old || live.state === 'ready' && live.generation === old.generation,
          'SOURCE_DISABLED');
        const spec = {
          installationId: id,
          protocol,
          source: normalizedSource,
          contentHash: executionHash,
          version,
          metadata: { ...metadata, importedProtocol },
          permissions: { storage: [] },
          enabled: true,
        };
        const uploadHash = uploaded.contentHash;
        sources.take(id, params.sourceRevision);
        profileInstallations.add(id);
        const initial = old ? null : { revision: params.revision, binding: null };
        if (initial) initialLoads.set(id, initial);
        try {
          const result = old ? await host.update(id, spec, { signal }) : await host.install(spec, { signal });
          guard(signal);
          const next = current(id);
          requireValue(next && result?.generation === next.generation &&
            next.state === 'ready' && next.protocol === protocol &&
            next.contentHash === executionHash && next.version === version,
          'SOURCE_INTEGRITY');
          cleanup(id);
          const binding = {
            installationId: id,
            revision: params.revision,
            generation: next.generation,
            protocol,
            importedProtocol,
            uploadHash,
            signature,
            contentHash: next.contentHash,
            version: next.version,
            observe: host.observe(id),
          };
          const response = { instance: instance(binding, next) };
          if (initial) initial.binding = binding;
          bindings.set(id, binding);
          notifyStateChanged();
          await releaseProfiles(id, next.generation);
          guard(signal);
          sources.finish(uploaded, true);
          return response;
        } catch (error) {
          sources.finish(uploaded);
          if (closed) throw error;
          const remaining = current(id);
          if (old && remaining?.generation === old.generation &&
              remaining.state === 'ready' && remaining.contentHash === live.contentHash) {
            cleanup(id);
            await releaseProfiles(id, old.generation);
          } else if (old && remaining) {
            try {
              const restored = await host.rollback(id);
              const recovered = current(id);
              requireValue(recovered && restored.generation === recovered.generation &&
                recovered.state === 'ready' && recovered.protocol === live.protocol &&
                recovered.contentHash === live.contentHash && recovered.version === live.version,
              'SOURCE_CLEANUP');
              bindings.set(id, { ...old, generation: recovered.generation, observe: host.observe(id) });
              notifyStateChanged();
              cleanup(id);
              await releaseProfiles(id, recovered.generation);
            } catch {
              bindings.delete(id); notifyStateChanged(); sources.retire(id);
              try { if (current(id)) await host.uninstall(id); }
              catch { /* Report the cleanup failure below. */ }
              await releaseProfiles(id);
              throw new Failure('SOURCE_CLEANUP');
            }
          } else {
            bindings.delete(id); notifyStateChanged(); sources.retire(id);
            if (remaining) {
              try { await host.uninstall(id); }
              catch { throw new Failure('SOURCE_CLEANUP'); }
            }
            cleanup(id);
            await releaseProfiles(id);
            profileInstallations.delete(id);
          }
          throw error;
        } finally {
          if (initial) initialLoads.delete(id);
        }
      });
    }),
    'source.runtime.unload': method(
      ['installationId', 'revision', 'generation'],
      (params, signal) => {
        guard(signal);
        identifier(params.installationId);
        requireValue(!library.owns(params.installationId), 'STALE_SOURCE');
        integer(params.revision, 1);
        if (params.generation !== undefined) integer(params.generation, 1);
        const initial = interruptUnload(params);
        return operations.run(params.installationId, async () => {
          guard(signal);
          const binding = bindings.get(params.installationId);
          const live = current(params.installationId);
          requireValue(binding && live, 'SOURCE_NOT_FOUND');
          // An unload admitted against an unpublished candidate cannot select
          // a later same-revision installation after waiting for the queue.
          requireValue(!initial || binding === initial.binding, 'STALE_SOURCE');
          await refreshBinding(binding, live);
          requireValue(binding.revision === params.revision &&
            (params.generation === undefined || binding.generation === params.generation),
          'STALE_SOURCE');
          sources.remove(params.installationId);
          try { await host.uninstall(params.installationId); }
          catch { throw new Failure('SOURCE_CLEANUP'); }
          finally {
            if (!current(params.installationId)) bindings.delete(params.installationId);
          }
          requireValue(!current(params.installationId), 'SOURCE_CLEANUP');
          cleanup(params.installationId);
          await releaseProfiles(params.installationId);
          profileInstallations.delete(params.installationId);
          notifyStateChanged();
          return { unloaded: true, cleanupComplete: true };
        });
      },
    ),
    'source.runtime.invoke': method([
      'installationId', 'revision', 'generation', 'action', 'payload', 'timeoutMs',
    ], async (params, signal) => {
      identifier(params.installationId);
      requireValue(!library.owns(params.installationId), 'STALE_SOURCE');
      identifier(params.action);
      integer(params.revision, 1);
      integer(params.generation, 1);
      requireValue(object(params.payload));
      const { binding, live } = await operations.run(params.installationId, async () => {
        guard(signal);
        const binding = bindings.get(params.installationId);
        const live = current(params.installationId);
        requireValue(binding && live, 'SOURCE_NOT_FOUND');
        await refreshBinding(binding, live);
        return { binding, live };
      });
      requireValue(binding.revision === params.revision &&
        binding.generation === params.generation &&
        live.generation === params.generation, 'STALE_SOURCE');
      requireValue(live.state === 'ready', 'SOURCE_DISABLED');
      const invocation = host.invoke({
        installationId: params.installationId,
        generation: params.generation,
        siteId: 'source',
        operation: params.action,
        payload: params.payload,
      });
      invocation.catch(() => {});
      let onAbort, value;
      try { value = signal ? await Promise.race([invocation, new Promise((_, reject) => {
        onAbort = () => reject(new Failure('CANCELLED'));
        if (signal.aborted) onAbort();
        else signal.addEventListener('abort', onAbort, { once: true });
      })]) : await invocation; }
      finally { if (onAbort) signal.removeEventListener('abort', onAbort); }
      guard(signal);
      requireValue(bindings.get(params.installationId) === binding &&
        current(params.installationId)?.generation === params.generation, 'STALE_SOURCE');
      if (params.action === 'image' && value?.body instanceof Uint8Array) {
        return { ...value, body: Buffer.from(value.body).toString('base64') };
      }
      return value ?? null;
    }),
    'source.runtime.status': method([], (_params, signal) => {
      guard(signal);
      return { instances: [...bindings.values()].map(binding => {
        const live = operations.has(binding.installationId)
          ? binding.observe() : current(binding.installationId);
        checkGeneration(binding, live);
        return instance({ ...binding, generation: live?.generation }, live);
      }) };
    }),
    'source.runtime.close': async (_params, _context, debugHook) => close(debugHook),
  };

  const libraryParameters = {
    'library.apply': ['revision', 'sources'],
    'library.list': [],
    'library.get': ['installationId'],
    'library.previewImport': ['text', 'url', 'fileName'],
    'library.import': ['text', 'url', 'fileName'],
    'library.save': ['installationId', 'expectedRevision', 'definition'],
    'library.update': ['installationId', 'expectedRevision', 'patch'],
    'library.remove': ['installationId', 'expectedRevision'],
    'library.export': ['installationIds'],
    'library.exportCookies': [],
    'library.replaceCookies': ['items'],
    'library.invoke': ['installationId', 'revision', 'action', 'payload'],
    'library.image': ['installationId', 'revision', 'url', 'bookUrl', 'kind'],
    'library.releaseImage': ['reference'],
  };
  for (const [name, parametersUsed] of Object.entries(libraryParameters)) {
    methods[`source.runtime.${name}`] = method(parametersUsed, (params, signal) => {
      if (parametersUsed.includes('installationId')) identifier(params.installationId);
      if (parametersUsed.includes('expectedRevision')) integer(params.expectedRevision, 1);
      if (parametersUsed.includes('revision')) integer(params.revision, 1);
      if (name === 'library.import' || name === 'library.previewImport') {
        requireValue((typeof params.text === 'string') !== (typeof params.url === 'string'));
        requireValue(params.text === undefined || typeof params.text === 'string');
        requireValue(params.url === undefined || typeof params.url === 'string');
        requireValue(params.fileName === undefined || typeof params.fileName === 'string');
      }
      if (name === 'library.update') {
        requireValue(object(params.patch));
        for (const key of ['name', 'group']) if (params.patch[key] !== undefined) {
          requireValue(typeof params.patch[key] === 'string');
        }
        for (const key of ['enabled', 'enabledExplore']) if (params.patch[key] !== undefined) {
          requireValue(typeof params.patch[key] === 'boolean');
        }
        if (params.patch.order !== undefined) {
          if (isRawJSON(params.patch.order)) params.patch.order = Number(params.patch.order.rawJSON);
          requireValue(Number.isFinite(params.patch.order));
        }
      }
      if (name === 'library.export') {
        requireValue(Array.isArray(params.installationIds));
        params.installationIds.forEach(identifier);
      }
      if (name === 'library.replaceCookies') {
        requireValue(Array.isArray(params.items));
      }
      if (name === 'library.invoke') { identifier(params.action); requireValue(object(params.payload)); }
      if (name === 'library.image') {
        requireValue(typeof params.url === 'string' && typeof params.bookUrl === 'string' &&
          ['cover', 'content'].includes(params.kind));
      }
      if (name === 'library.releaseImage') {
        requireValue(typeof params.reference === 'string' &&
          /^\/v1\/source\/images\/[A-Za-z0-9-]+$/.test(params.reference));
      }
      library.interrupt(name, params);
      return library.methods[name](params, signal);
    });
  }
  methods['source.runtime.web.pending'] = method([], () => web.pending());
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
        const protocol = typeof parameters?.installationId === 'string'
          ? bindings.get(parameters.installationId)?.protocol : undefined;
        const cat = ['load', 'unload', 'status', 'close'].includes(op)
          ? 'runtime-node'
          : op === 'invoke' && protocol === 'cat'
            ? 'film-catalog'
            : 'novel';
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
  async function upload(input, bytes, { signal } = {}) {
    try { guard(signal); return success(sources.put(input, bytes, signal)); }
    catch (error) { return failure(error); }
  }
  const port = Object.freeze({ ready: () => library.ready,
    status: (params, context) => methods['source.runtime.status'](params, context),
    invoke: (params, context) => methods['source.runtime.invoke'](params, context),
    onStateChanged: listener => { stateListeners.add(listener); return () => stateListeners.delete(listener); } });
  const immutableMethods = Object.freeze(methods);
  return Object.freeze({
    id: 'source',
    ready: library.ready,
    version: contracts.source.version,
    contract: sourceRuntimeContract,
    diagnostics: () => ({
      closed,
      bindings: bindings.size,
      webPending: web.pendingCount(),
      activeEventStreams: web.activeEventStreams(),
      host: host.stats(),
      rules: rules.diagnostics(),
      library: library.diagnostics(),
    }),
    clearMemoryCache: () => library.clearMemoryCache(),
    methods: immutableMethods,
    port,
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
    upload,
    close: () => close(),
    image: (reference, context) => library.image(reference, context),
  });
}
