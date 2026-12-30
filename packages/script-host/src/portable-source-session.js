import { SourceSession, sourceFault, sourceSafeError } from '@meowfilm/source-runtime';
import { fault, requireValue } from './errors.js';
import { NativeEngine } from './native-engine.js';
import { loadPortableRealm } from './native-loader.js';
import { raceSignal, waitWithTimeout } from './scope.js';
import { sourceCapabilitySync } from './source-capabilities.js';

const hostError = error => fault(error?.code);

class RealmSandbox {
  constructor(owner, engine, onCapability, onSync, onScriptError) {
    Object.assign(this, { owner, engine, onCapability, onSync, onScriptError });
    this.tasks = new Map();
    this.callbacks = new Map();
    this.nextCallback = 0;
    this.live = true;
    this.ready = new Promise((resolve, reject) => { this.resolveReady = resolve; this.rejectReady = reject; });
    this.ready.catch(() => {});
  }

  async load(kind, source, metadata) {
    await this.engine.call('load', [kind, source, { ...metadata,
      observeScriptErrors: Boolean(this.onScriptError) }], {
      scope: 0, timeoutMs: this.owner.limits.initTimeoutMs,
    });
    const deadline = AbortSignal.timeout(this.owner.limits.initTimeoutMs);
    return raceSignal(AbortSignal.any([this.owner.lifecycle.signal, deadline]), this.ready, 'TIMEOUT');
  }

  activate() { this.activated = true; }

  context(id) {
    requireValue(this.live, 'STALE_SESSION');
    if (id === 0) {
      const { signal } = this.owner.lifecycle;
      requireValue(!signal.aborted && !this.activated, 'STALE_SESSION');
      return { context: { startup: true }, signal };
    }
    const task = this.tasks.get(id);
    requireValue(task && !task.signal?.aborted, 'STALE_SESSION');
    return task;
  }

  async hostCall(operation, payload, scopeId) {
    requireValue(operation === 'bridge' && Array.isArray(payload), 'CAPABILITY_UNAVAILABLE');
    const [name, ...args] = payload;
    switch (name) {
      case 'ready':
        this.capabilities = args[0] ?? {};
        this.resolveReady(this.capabilities);
        return null;
      case 'startupFailure':
        this.rejectReady(sourceFault(args[0]));
        return null;
      case 'result': {
        const [id, ok, value] = args;
        const entry = this.tasks.get(id);
        if (!entry || entry.signal?.aborted) return null;
        if (ok) entry.resolve(value ?? null);
        else entry.reject(sourceFault(value));
        return null;
      }
      case 'capability': {
        const [id, callbackId, capability, ...parameters] = args;
        const task = this.context(id);
        const input = capability === 'bridge.call'
          ? { name: parameters[0], args: parameters.slice(1) }
          : Object.fromEntries(parameters[0].map((key, index) => [key, parameters[index + 1]]));
        await Promise.resolve().then(() => this.onCapability(capability, input, {
          ...task.context, signal: task.signal,
        })).then(
          value => this.settle(callbackId, true, value ?? null),
          error => this.settle(callbackId, false, sourceSafeError(error, 'CAPABILITY_UNAVAILABLE').code),
        ).catch(() => {});
        return null;
      }
      case 'scriptError': {
        const [id, detail] = args;
        this.onScriptError?.({ scopeId: id, ...detail });
        return null;
      }
      case 'callbackDone': return null;
      case 'callbackFailure': {
        const task = this.tasks.get(scopeId);
        task?.reject(sourceFault(args[1]));
        return null;
      }
      default: throw sourceFault('UNSUPPORTED_OPTION');
    }
  }

  hostCallSync(operation, payload) {
    if (operation === 'source.utility') return sourceCapabilitySync(operation, payload);
    requireValue(operation === 'bridge' && Array.isArray(payload), 'CAPABILITY_UNAVAILABLE');
    const [name, ...args] = payload;
    if (name === 'source.utility') return sourceCapabilitySync(name, args);
    requireValue(name === 'sync', 'CAPABILITY_UNAVAILABLE');
    const [id, capability, keys, ...values] = args;
    const task = this.context(id);
    const input = Object.fromEntries(keys.map((key, index) => [key, values[index]]));
    return this.onSync(capability, input, { ...task.context, signal: task.signal }) ?? null;
  }

  settle(id, ok, value) {
    if (!this.live) return;
    this.engine.call('settle', [id, ok, value], { timeoutMs: this.owner.limits.cleanupTimeoutMs }).catch(() => {});
  }

  execute(method, args, { signal, context = {} } = {}) {
    requireValue(this.live && this.activated, 'PERMISSION_DENIED');
    const id = context.invocationId;
    requireValue(Number.isSafeInteger(id) && id > 0 && !this.tasks.has(id), 'SCRIPT_PROTOCOL_ERROR');
    let resolve, reject;
    const result = new Promise((yes, no) => { resolve = yes; reject = no; });
    result.catch(() => {});
    this.tasks.set(id, { context, signal, resolve, reject });
    const abort = () => reject(sourceSafeError(signal.reason, 'CANCELLED'));
    if (signal?.aborted) abort();
    else signal?.addEventListener('abort', abort, { once: true });
    this.engine.call(method, [id, ...args], { scope: id, signal,
      timeoutMs: this.owner.limits.requestTimeoutMs }).catch(reject);
    return result.finally(() => {
      if (this.tasks.get(id)?.resolve === resolve) this.tasks.delete(id);
      signal?.removeEventListener('abort', abort);
      this.engine.call('releaseTask', [id], { timeoutMs: this.owner.limits.cleanupTimeoutMs }).catch(() => {});
    });
  }

  invoke(action, payload, options) { return this.execute('invoke', [action, payload ?? {}], options); }
  evaluate(source, bindings, options) { return this.execute('evaluate', [source, bindings ?? {}], options); }
  close(reason = sourceFault('STALE_SESSION')) {
    this.live = false;
    this.rejectReady(reason);
    for (const task of this.tasks.values()) task.reject(reason);
    this.tasks.clear();
  }
  stats() { return { live: this.live, invocations: this.tasks.size, timers: 0,
    networkRequests: 0, pendingAdapterTasks: 0 }; }
}

class PortableSourceSession {
  constructor({ installationId, generation, revision, capabilities, metadata = {}, startupResource,
    onDiagnostic, onScriptError, onFailure, limits }) {
    Object.assign(this, { installationId, generation, revision, capabilities,
      metadata, startupResource, onDiagnostic, onScriptError, onFailure, limits });
    this.live = true;
    this.activated = false;
    this.lifecycle = new AbortController();
  }

  diagnostic(operation, code, phase, extra = null) {
    try { this.onDiagnostic?.({ installationId: this.installationId, generation: this.generation,
      protocol: this.revision.protocol, operation, code, phase, ...(extra ?? {}) }); } catch {}
  }

  async start() {
    try {
      this.sourceSession = new SourceSession({
        installationId: this.installationId, generation: this.generation,
        source: this.revision.source, protocol: this.revision.protocol,
        capabilities: this.capabilities,
        startupResource: this.startupResource && ((kind, identity, load, signal) =>
          this.startupResource({ installationId: this.installationId, generation: this.generation, signal },
            kind, identity, load)),
        metadata: { ...this.metadata, ...this.revision.metadata, adapterVersion: this.revision.version },
        limits: { cleanupTimeoutMs: this.limits.cleanupTimeoutMs },
        onDiagnostic: event => this.onDiagnostic?.({ installationId: this.installationId,
          generation: this.generation, protocol: this.revision.protocol, ...event }),
        createSandbox: async ({ onCapability, onSync, onScriptError }) => {
          const engine = await this.ensureEngine();
          this.sandbox = new RealmSandbox(this, engine, onCapability, onSync,
            detail => this.onScriptError?.({ installationId: this.installationId,
              generation: this.generation, protocol: this.revision.protocol, ...detail }));
          return this.sandbox;
        },
      });
      this.description = await this.sourceSession.start();
      requireValue(this.live, 'STALE_SESSION');
      return this;
    } catch (error) {
      const failure = this.failure ?? (!this.live ? fault('STALE_SESSION') : hostError(error));
      await this.stop().catch(() => {});
      throw failure;
    }
  }

  async ensureEngine() {
    if (this.engine) return this.engine;
    if (this.engineStarting) return this.engineStarting;
    this.engineStarting = (async () => {
      const source = await loadPortableRealm();
      requireValue(this.live, 'STALE_SESSION');
      this.engine = NativeEngine.create({ source, jsStackBytes: 256 * 1024,
        threadStackBytes: 512 * 1024, signal: this.lifecycle.signal,
        timeoutMs: this.limits.initTimeoutMs, cleanupTimeoutMs: this.limits.cleanupTimeoutMs,
        onHostCall: (operation, payload, scope) => this.sandbox?.hostCall(operation, payload, scope),
        onHostCallSync: (operation, payload) => this.sandbox?.hostCallSync(operation, payload),
        onEvent: (name, value, scope) => {
          if (name === 'failure') this.fail(hostError(value), value?.stats ?? null);
          else if (name === 'diagnostic') this.diagnostic(value?.operation ?? 'script', value?.code ?? 'SCRIPT_EXCEPTION',
            this.activated ? 'running' : 'initialization', { requestId: scope || null });
        },
      });
      this.engine.exited.then(result => { if (this.live) this.fail(hostError(result), result); });
      await this.engine.ready;
      return this.engine;
    })();
    try { return await this.engineStarting; }
    finally { this.engineStarting = undefined; }
  }

  activate() {
    requireValue(this.live && this.sourceSession, 'STALE_SESSION');
    this.sourceSession.activate();
    this.activated = true;
  }

  async invoke(request, { signal, timeoutMs } = {}) {
    requireValue(this.live && this.activated && request?.siteId === 'source', 'STALE_SESSION');
    const controller = new AbortController();
    const abort = () => controller.abort(signal.reason);
    if (signal?.aborted) abort(); else signal?.addEventListener('abort', abort, { once: true });
    const timeout = timeoutMs ?? this.limits.requestTimeoutMs;
    requireValue(Number.isSafeInteger(timeout) && timeout > 0 && timeout <= this.limits.requestTimeoutMs);
    const timer = setTimeout(() => controller.abort(fault('TIMEOUT')), timeout);
    try {
      return await raceSignal(controller.signal,
        this.sourceSession.invoke(request.operation, request.payload ?? {}, { signal: controller.signal }),
        'CANCELLED');
    } catch (error) { throw hostError(error); }
    finally { clearTimeout(timer); signal?.removeEventListener('abort', abort); }
  }

  fail(error, stats = null) {
    if (!this.live) return;
    const ready = this.activated;
    this.failure = hostError(error);
    this.diagnostic('native.unresponsive', this.failure.code, ready ? 'running' : 'initialization',
      stats ? { stats } : null);
    this.stop(this.failure).catch(() => {});
    try { this.onFailure?.(this.failure, { ready }); } catch {}
  }

  stop(reason = fault('STALE_SESSION')) {
    if (this.stopping) return this.stopping;
    this.live = false;
    this.activated = false;
    this.lifecycle.abort(reason);
    this.stopping = (async () => {
      this.sandbox?.close(reason);
      const sourceClosing = this.sourceSession?.close();
      const engineClosing = this.engine?.stop(reason.code);
      await Promise.all([sourceClosing, engineClosing]);
    })();
    this.stopping.catch(() => {});
    return this.stopping;
  }

  async drainAdapters() {
    const retirement = this.adapterRetirement();
    if (!retirement.pendingAdapterTasks()) return;
    await waitWithTimeout(retirement.idle, this.limits.cleanupTimeoutMs);
    if (retirement.pendingAdapterTasks()) this.cleanupError = 'SCRIPT_CLEANUP';
  }

  adapterRetirement() { return this.sourceSession?.adapterRetirement() ?? { pendingAdapterTasks: () => 0, idle: Promise.resolve() }; }

  stats() {
    const source = this.sourceSession?.stats();
    return { live: this.live, invocations: source?.invocations ?? 0,
      timers: source?.timers ?? 0, networkRequests: source?.networkRequests ?? 0,
      pendingAdapterTasks: source?.pendingAdapterTasks ?? 0, cleanupError: this.cleanupError,
      ...(this.engine ? { native: this.engine.stats() } : {}) };
  }
}

export function createPortableSourceAdapter({ capabilities, metadata = {}, startupResource } = {}) {
  requireValue(capabilities && typeof capabilities.call === 'function');
  requireValue(metadata && typeof metadata === 'object' && !Array.isArray(metadata));
  return input => new PortableSourceSession({ ...input, capabilities, metadata, startupResource });
}
