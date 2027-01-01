import { Agent as HttpAgent } from 'node:http';
import { Agent as HttpsAgent } from 'node:https';
import { isUtf8 } from 'node:buffer';
import { createHash } from 'node:crypto';
import { cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { isDeepStrictEqual } from 'node:util';
import { readFileSync, mkdirSync, statSync } from 'node:fs';
import { resolve, join, isAbsolute } from 'node:path';
import { parse } from 'acorn';
import { WorkerSession, workerResult } from './worker-session.js';
import { CatStorage, catConfig, catConfigNodes } from './cat-storage.js';
import { createSourceDownload } from './source-download.js';
import { removePrivateVolume } from './private-volume.js';
import { PrivateSources } from './private-sources.js';
import { clone, fault, identifier, requireValue, safeError } from './errors.js';
import { ResourceScope } from './scope.js';
import { panProviders } from './cat-output.js';
import { isLoopbackHost } from './network-boundary.js';
import { closeResource } from './resource-close.js';
import { listenCatServer, resolveCatProxyTarget, sweepCatProxies } from './cat-server.js';
import { clearProxyManifests } from './cat-media-proxy.js';
import { isCatConfigSite } from './cat-config-site.js';

const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const same = isDeepStrictEqual;
const execution = spec => spec && [spec.sourceHash, catConfigNodes(spec), spec.version, spec.enabled, spec.inputIdentity];
const sameExecution = (a, b) => same(execution(a), execution(b));
const sameProviders = (a, b) => panProviders.every(provider =>
  (a?.[provider] === true) === (b?.[provider] === true));

function catSourceURL(value) {
  requireValue(typeof value === 'string' && value.trim().length > 0);
  let url;
  try { url = new URL(value); } catch { throw fault('INVALID_ARGUMENT'); }
  requireValue(['http:', 'https:'].includes(url.protocol));
  return value;
}
function catName(value) {
  requireValue(typeof value === 'string' && value.trim().length > 0);
  return value.trim();
}
function jsonShape(value) {
  try { return cloneJSONValue(value); }
  catch { throw fault('INVALID_ARGUMENT'); }
}
function normalizeCatConfig(input) {
  const value = jsonShape(input);
  requireValue(value && typeof value === 'object' && !Array.isArray(value));
  return value;
}
function decodeSource(bytes) {
  try {
    requireValue(isUtf8(bytes));
    const source = bytes.toString('utf8');
    requireValue(!source.startsWith('\uFEFF') && source.trim().length > 0);
    return source;
  } catch { throw fault('SCRIPT_PROTOCOL_ERROR'); }
}

/** Shared execution owner. A platform may supply native source intent; actual
 * source files, installation facts, sandbox and routing remain in this package. */
export class CatRuntime {
  constructor({ dataRoot, openDatabase, onDiagnostic, onScriptError, onNetwork, limits, configurationOwner = 'runtime', accounts, debug } = {}) {
    requireValue(typeof dataRoot === 'string' && isAbsolute(dataRoot));
    this.productRoot = resolve(dataRoot);
    requireValue(typeof openDatabase === 'function');
    this.openDatabase = openDatabase;
    this.dataRoot = join(this.productRoot, 'cat');
    this.privateSources = new PrivateSources(this.productRoot, 'cat');
    this.debug = debug ?? null;
    this.downloader = createSourceDownload({ debug: this.debug, debugCategory: 'film-catalog', debugSub: 'cat.download' });
    this.onDiagnostic = this.debug
      ? entry => {
          this.debug.emit({
            level: 'debug',
            cat: 'runtime-node',
            sub: 'script-host',
            event: 'script.diagnostic',
            data: entry,
          });
          onDiagnostic?.(entry);
        }
      : onDiagnostic;
    // Raw guest name/stack stay inside Debug logs; external observers keep the event + message shape.
    const observeScriptError = onScriptError
      ? ({ raw, ...entry }) => onScriptError(Object.freeze(entry)) : undefined;
    this.onScriptError = this.debug
      ? entry => {
          const { raw, ...data } = entry;
          this.debug.emit({
            level: 'error',
            cat: 'runtime-node',
            sub: 'script-host',
            event: 'script.error',
            data,
            error: raw ?? { message: entry.message },
          });
          observeScriptError?.(entry);
        }
      : observeScriptError;
    requireValue(['runtime', 'native'].includes(configurationOwner), 'INVALID_ARGUMENT');
    this.nativeConfiguration = configurationOwner === 'native';
    this.readyPromise = null;
    this.onNetwork = onNetwork; this.limits = limits;
    this.catLimits = Object.freeze({ initTimeoutMs: 60_000, requestTimeoutMs: 60_000,
      cleanupTimeoutMs: 3_000, ...this.limits });
    this.states = new Map();
    this.initializingWorkers = new Map();
    this.sessions = new Map(); this.snapshots = new Map(); this.proxies = new Map();
    this.candidates = new Map();
    this.candidateSpecs = new Map(); this.workers = new Set();
    this.replacements = new Set(); this.managementTasks = new Set();
    this.aggregatePort = 0;
    this.serverClosures = new WeakMap();
    this.pendingServerClosures = new Set();
    this.serverCloseFailure = null;
    this.proxyTasks = new Set();
    this.proxyCloseDebts = new Set();
    this.transactions = new Map(); this.pending = new Set(); this.closed = false;
    this.lifetime = new AbortController();
    this.proxyAgents = { 'http:': new HttpAgent({ keepAlive: true, maxFreeSockets: 8, timeout: 30_000 }),
      'https:': new HttpsAgent({ keepAlive: true, maxFreeSockets: 8, timeout: 30_000 }) };
    this.initialization = null;
    this.applied = new Map();
    this.failures = new Map();
    this.runtimeGenerations = new Map();
    this.accountSync = new WeakMap(); this.accountTasks = new Set();
    this.accountSavedListeners = new Set();
    this.stateChangedListeners = new Set();
    if (accounts) this.connectAccounts(accounts);
  }
  serverClosure(server, timeoutMs = 3000) {
    let state = this.serverClosures.get(server);
    if (!state) {
      state = closeResource(server, {
        stop: () => {
          let failure;
          try { server.closeAllConnections?.(); } catch (error) { failure = error; }
          try { server.close(() => {}); } catch (error) {
            if (error?.code !== 'ERR_SERVER_NOT_RUNNING') failure ??= error;
          }
          if (failure) throw failure;
        },
        release: () => server.removeAllListeners?.(),
        timeoutMs,
        closed: value => !value.listening,
      });
      this.serverClosures.set(server, state);
      this.pendingServerClosures.add(state);
      const ownerRef = new WeakRef(this);
      state.then(result => {
        const owner = ownerRef.deref();
        if (!owner) return;
        owner.pendingServerClosures.delete(state);
        if (result.error) owner.serverCloseFailure ??= safeError(result.error);
      }).catch(() => {});
    }
    return state;
  }
  async closeOwnedServer(server, timeoutMs = 3000) {
    if (!server) return true;
    const result = await this.serverClosure(server, timeoutMs);
    if (result.error) throw result.error;
    return result.complete;
  }
  async drainServerClosures() {
    const results = await Promise.allSettled([...this.pendingServerClosures]);
    const rejected = results.find(result => result.status === 'rejected');
    if (rejected) throw rejected.reason;
    const timeout = results.some(result => result.status === 'fulfilled' &&
      (!result.value.complete || result.value.error?.code === 'TIMEOUT'));
    if (timeout) throw fault('TIMEOUT');
    if (this.serverCloseFailure) throw this.serverCloseFailure;
  }
  async ensureReady() {
    requireValue(!this.closed, 'HOST_CLOSED');
    return this.readyPromise ??= (async () => {
        mkdirSync(this.dataRoot, { recursive: true });
        this.sourcesRoot = join(this.dataRoot, 'sources');
        mkdirSync(this.sourcesRoot, { recursive: true });
        this.settings = new CatStorage(this.productRoot, this.nativeConfiguration ? 'native' : 'standalone', this.openDatabase);
        await this.settings.ready;
        requireValue(!this.closed, 'HOST_CLOSED');
        this.aggregatePort = 0;
    })();
  }
  async ensureStarted() {
    requireValue(!this.closed, 'HOST_CLOSED');
    await this.ensureReady();
    if (!this.initialization) this.initialization = this.apply(this.settings.read(), { background: true });
    await this.initialization;
  }
  async start() {
    await this.ensureStarted();
    requireValue(!this.closed, 'HOST_CLOSED');
    const current = this.settings.read();
    const failedEnabledIds = new Set(current.scripts
      .filter(script => script.enabled === true &&
        (this.failures.has(script.installationId) || this.hostState(script.installationId)?.state === 'failed') &&
        !this.transactions.has(script.installationId) &&
        !this.replacements.has(script.installationId) &&
        !this.candidateSpecs.has(script.installationId) &&
        ![...this.managementTasks].some(task => task.installationId === script.installationId))
      .map(script => script.installationId));
    if (failedEnabledIds.size > 0) {
      await this.apply(current, { only: failedEnabledIds, background: true });
    }
    return this.statusSnapshot();
  }
  hostState(installationId) {
    return this.states.get(installationId) ?? null;
  }
  async startWorkerSession(id, spec, source, { contentHash, signal } = {}) {
    contentHash ??= hash(Buffer.from(source, 'utf8'));
    const generation = Math.max(1, Number(spec.sourceRevision || spec.inputRevision || 1),
      (this.runtimeGenerations.get(id) ?? 0) + 1);
    this.runtimeGenerations.set(id, generation);
    const version = spec.version ?? '0.0.0';
    const candidate = this.workerSession({ installationId: id, generation,
      revision: { source, version, protocol: 'cat', hash: contentHash,
        config: catConfig(spec), metadata: {}, protocolOptions: {}, permissions: { storage: [] } },
      limits: this.catLimits, onDiagnostic: this.onDiagnostic, onScriptError: this.onScriptError,
      startSignal: signal });
    const state = { state: 'initializing', enabled: true, generation, version,
      contentHash, capabilities: {}, lastFailure: null };
    this.initializingWorkers.set(id, candidate);
    this.states.set(id, state);
    try {
      await candidate.start({ signal });
      requireValue(!signal?.aborted, 'CANCELLED');
      await candidate.activate({ signal });
      requireValue(!signal?.aborted, 'CANCELLED');
      this.states.set(id, { ...state, state: 'ready', capabilities: candidate.capabilities ?? {} });
      return candidate;
    } catch (error) {
      await this.stopWorker(candidate).catch(() => {});
      this.states.set(id, { ...state, state: 'failed', lastFailure: safeError(error).code });
      throw error;
    } finally {
      if (this.initializingWorkers.get(id) === candidate) this.initializingWorkers.delete(id);
    }
  }
  disableState(id, spec) {
    this.states.set(id, { state: 'disabled', enabled: false, generation: 0,
      version: spec.version ?? '0.0.0', contentHash: spec.sourceHash ?? null,
      capabilities: {}, lastFailure: null });
  }
  serial(installationId, body) {
    requireValue(!this.closed, 'HOST_CLOSED');
    const previous = this.transactions.get(installationId) ?? Promise.resolve();
    const task = previous.catch(() => {}).then(() => {
      requireValue(!this.closed, 'HOST_CLOSED'); return body();
    });
    this.transactions.set(installationId, task);
    this.pending.add(task);
    task.finally(() => {
      this.pending.delete(task);
      if (this.transactions.get(installationId) === task) this.transactions.delete(installationId);
    }).catch(() => {});
    return task;
  }
  async configureGateway() {
    if (this.gatewayPending) return this.gatewayPending;
    // Only physical gateway creation is shared. Script initialization never
    // runs under this owner and cannot hold up another installation.
    this.gatewayPending = (async () => {
      for (;;) {
        const next = this.settings.read();
        const changed = !this.server || next.port !== this.settings.value.port;
        const candidate = changed ? await this.listen(next.port) : this.server;
        if (this.closed) {
          if (changed) await this.closeOwnedServer(candidate);
          throw fault('HOST_CLOSED');
        }
        const previous = this.server;
        this.server = candidate;
        this.aggregatePort = candidate.address().port;
        this.settings.publish(next);
        this.publishSettingsSnapshot(next);
        if (previous && previous !== candidate) this.serverClosure(previous);
        if (same(next, this.settings.read())) return;
      }
    })();
    try { await this.gatewayPending; }
    finally { this.gatewayPending = null; }
  }
  async rebindGateway() {
    if (this.closed) return;
    if (this.gatewayPending) await this.gatewayPending;
    if (this.closed) return;
    const enabled = this.settings.read().scripts.filter(script => script.enabled);
    if (!this.server && enabled.length === 0) return;
    const pending = (async () => {
      const previous = this.server;
      const configuredPort = this.settings?.value?.port ?? 0;
      if (previous) {
        this.server = null;
        try { await this.closeOwnedServer(previous); } catch { /* Previous listener may already be defunct. */ }
      }
      if (this.closed) return;
      const candidate = await this.listen(configuredPort);
      if (this.closed) {
        await this.closeOwnedServer(candidate).catch(() => {});
        return;
      }
      this.server = candidate;
      this.aggregatePort = candidate.address().port;
      const next = this.settings.read();
      this.publishSettingsSnapshot(next);
    })();
    this.gatewayPending = pending;
    try { await pending; }
    finally { if (this.gatewayPending === pending) this.gatewayPending = null; }
    const currentEnabled = this.settings.read().scripts.filter(script => script.enabled);
    await Promise.allSettled(currentEnabled.map(script => this.restart(script.installationId)));
    this.notifyStateChanged();
  }
  workerSession(input) {
    const candidate = new WorkerSession({
      ...input,
      debug: this.debug,
      protocol: 'cat',
      startSignal: input.startSignal
        ? AbortSignal.any([input.startSignal, this.lifetime.signal])
        : this.lifetime.signal,
      startParams: {
        dataRoot: this.dataRoot,
        settings: { value: this.workerSettings(input.installationId) },
        aggregate: { port: this.aggregatePort },
        sourceUrl: this.candidateSpecs.has(input.installationId)
          ? this.candidateSpecs.get(input.installationId).sourceUrl
          : this.settings.value.scripts?.find(script => script.installationId === input.installationId)?.sourceUrl ?? null,
      },
      processWorkerResult: (method, value, session) => {
        if (method !== 'invoke') return undefined;
        const result = value?.result;
        if (Array.isArray(value?.newProxies))
          this.registerProxyMappings(session, value.newProxies);
        return workerResult(result);
      },
      onEndpointsChanged: (session, cat) => {
        if (!session.live || !session.activated || !cat ||
          this.sessions.get(session.installationId) !== session) return;
        this.registerProxyMappings(session, cat.endpoints);
        this.snapshots.set(session.installationId, this.catSnapshot(cat));
        this.sweepProxies(session);
      },
      onNetwork: value => {
        this.debug?.emit({
          level: 'debug',
          cat: 'film-catalog',
          sub: 'cat.network',
          event: 'worker.network',
          data: value,
        });
        try { this.onNetwork?.(value); } catch { /* Observation cannot alter networking. */ }
      },
      onStopped: session => {
        this.debug?.emit({
          level: session.failure ? 'warn' : 'info',
          cat: 'runtime-node',
          sub: 'cat.worker',
          event: 'worker.stopped',
          data: {
            installationId: session.installationId,
            generation: session.generation,
            exitCode: session.exitCode ?? null,
          },
          error: session.failure ?? null,
        });
        if (this.candidates.get(session.installationId) === session)
          this.candidates.delete(session.installationId);
        if (!session.worker && !session.live) {
          this.workers.delete(session);
        }
        if (this.sessions.get(session.installationId) !== session) return;
        const state = this.states.get(session.installationId);
        if (state?.generation === session.generation && state.state === 'ready')
          this.states.set(session.installationId, { ...state, state: 'failed',
            lastFailure: session.failure?.code ?? 'STALE_SESSION' });
        this.sessions.delete(session.installationId);
        this.snapshots.delete(session.installationId);
        this.sweepProxies();
        this.notifyStateChanged();
      },
    });
    this.candidates.set(input.installationId, candidate);
    this.workers.add(candidate);
    this.debug?.emit({
      level: 'info',
      cat: 'runtime-node',
      sub: 'cat.worker',
      event: 'worker.created',
      data: { installationId: input.installationId, generation: input.generation, totalWorkers: this.workers.size },
    });
    return candidate;
  }
  publishCandidate(installationId) {
    const candidate = this.candidates.get(installationId);
    const state = this.hostState(installationId);
    // An activated Worker is still a trial until host has crossed its signal
    // fence and committed that generation. Endpoints and proxy registrations
    // become visible only after the installation transaction accepts it.
    if (!candidate?.live || !candidate.activated || state?.state !== 'ready' ||
      candidate.generation !== state.generation || !candidate.catSnapshot?.endpoint) return;
    this.sessions.set(installationId, candidate);
    this.snapshots.set(installationId, this.catSnapshot(candidate.catSnapshot));
    this.registerProxyMappings(candidate, candidate.catSnapshot.endpoints);
    this.candidates.delete(installationId);
    this.sweepProxies();
    this.scheduleAccountSync(candidate, this.accounts?.providers, true);
    this.notifyStateChanged();
  }
  connectAccounts(accounts) {
    requireValue(!this.accounts && typeof accounts?.read === 'function' &&
      typeof accounts.subscribe === 'function' && Array.isArray(accounts.providers));
    this.accounts = accounts;
    this.releaseAccounts = accounts.subscribe(event => {
      if (event.kind === 'status-expired') return;
      for (const session of this.sessions.values()) this.scheduleAccountSync(session, [event.provider]);
    });
    for (const session of this.sessions.values()) this.scheduleAccountSync(session, accounts.providers, true);
  }
  onAccountSaved(listener) {
    this.accountSavedListeners.add(listener);
    return () => this.accountSavedListeners.delete(listener);
  }
  onStateChanged(listener) {
    this.stateChangedListeners.add(listener);
    return () => this.stateChangedListeners.delete(listener);
  }
  notifyStateChanged() {
    if (this.closed) return;
    for (const listener of this.stateChangedListeners) {
      try { listener(); } catch { /* Observation cannot change runtime state. */ }
    }
  }
  scheduleAccountSync(session, providers, initialSync = false) {
    if (!this.accounts || !providers || this.closed) return;
    for (const provider of providers)
      this.queueAccountSync(session, { provider }, { automatic: true, initialSync }).catch(() => {});
  }
  queueAccountSync(session, { provider, credentials }, { signal, automatic = false, initialSync = false } = {}) {
    requireValue(this.accounts || credentials !== null && typeof credentials === 'object' && !Array.isArray(credentials));
    const input = this.accounts ? null : cloneJSONValue(credentials);
    let state = this.accountSync.get(session);
    if (!state) {
      state = { tail: Promise.resolve(), records: new Map(), savedRevisions: new Map() };
      this.accountSync.set(session, state);
    }
    const record = { provider, status: 'pending' };
    state.records.set(provider, record);
    const scope = new ResourceScope();
    let started = false;
    const failed = error => {
      if (state.records.get(provider) !== record) return;
      record.status = 'failed'; record.errorCode = safeError(error).code;
    };
    if (signal) {
      const abort = () => scope.close(safeError(signal.reason, 'CANCELLED'));
      if (signal.aborted) abort();
      else {
        signal.addEventListener('abort', abort, { once: true });
        scope.add(() => signal.removeEventListener('abort', abort));
      }
    }
    const assertCurrent = () => {
      requireValue(!this.closed, 'HOST_CLOSED');
      requireValue(session.live && this.sessions.get(session.installationId) === session, 'STALE_SESSION');
    };
    const work = state.tail.then(async () => {
      scope.assertOpen();
      assertCurrent();
      let current = input;
      if (this.accounts) {
        if (!this.accounts.providers.includes(provider)) {
          record.status = 'unsupported';
          return { status: 'unsupported' };
        }
        const account = await scope.race(this.accounts.read(provider));
        scope.assertOpen();
        assertCurrent();
        record.revision = account.revision; record.rowRevision = account.rowRevision;
        // App-connected writes always read the sole account owner at execution
        // time. Caller credentials cannot become a second account fact.
        current = account.credentials;
        if (account.revision === 0) {
          state.savedRevisions.delete(provider);
          if (automatic && state.records.get(provider) === record) state.records.delete(provider);
          else record.status = 'unsupported';
          return { status: 'unsupported' };
        }
      }
      let value;
      this.debug?.emit({
        level: 'debug',
        cat: 'runtime-node',
        sub: 'cat.accountSync',
        event: 'account.sync.start',
        data: {
          installationId: session.installationId,
          generation: session.generation,
          provider,
          automatic,
          revision: record.revision ?? null,
          rowRevision: record.rowRevision ?? null,
        },
      });
      try {
        started = true;
        value = await session.request('management.sync', { input: {
          provider, credentials: current,
        } }, { signal: scope.signal, awaitCancelled: true });
      } catch (error) {
        const code = safeError(error).code;
        this.debug?.emit({
          level: 'warn',
          cat: 'runtime-node',
          sub: 'cat.accountSync',
          event: 'account.sync.error',
          data: {
            installationId: session.installationId,
            generation: session.generation,
            provider,
            automatic,
            code,
          },
          error,
        });
        if (!session.live) {
          this.failures.set(session.installationId, code);
          await this.stopWorker(session);
        }
        throw error;
      }
      assertCurrent();
      if (value.status === 'saved') {
        const previousRevision = state.savedRevisions.get(provider);
        if (record.revision !== undefined) state.savedRevisions.set(provider, record.revision);
        if (!this.accounts || previousRevision !== record.revision) {
          this.publishAccountSaved(session, state, record, initialSync);
        }
      }
      record.status = value.status === 'saved' ? 'saved' : 'unsupported';
      delete record.errorCode;
      this.debug?.emit({
        level: 'info',
        cat: 'runtime-node',
        sub: 'cat.accountSync',
        event: 'account.sync.end',
        data: {
          installationId: session.installationId,
          generation: session.generation,
          provider,
          automatic,
          status: record.status,
          protocol: value.protocol ?? null,
          revision: record.revision ?? null,
        },
      });
      return value;
    }).catch(error => {
      failed(error);
      throw error;
    });
    const result = Promise.resolve().then(() => scope.race(work)).catch(error => {
      if (!started) failed(error);
      throw error;
    });
    state.tail = work.catch(() => {});
    this.accountTasks.add(work);
    work.finally(() => this.accountTasks.delete(work)).catch(() => {});
    work.finally(() => scope.close()).catch(() => {});
    return result;
  }
  publishAccountSaved(session, state, record, initialSync) {
    for (const listener of this.accountSavedListeners) {
      // Revocation is synchronous; its physical drain can include an invoke
      // waiting for this tail and therefore has independent lifetime ownership.
      const drain = Promise.resolve(listener({ installationId: session.installationId,
        generation: session.generation, provider: record.provider, initialSync })).catch(error => {
        if (state.records.get(record.provider) === record) {
          record.status = 'failed'; record.errorCode = safeError(error).code;
        }
      });
      this.accountTasks.add(drain);
      drain.finally(() => this.accountTasks.delete(drain)).catch(() => {});
    }
  }
  async waitAccountSync(session, signal) {
    const scope = new ResourceScope(signal);
    try {
      for (;;) {
        const tail = this.accountSync.get(session)?.tail;
        if (!tail) return;
        await scope.race(tail);
        if (tail === this.accountSync.get(session)?.tail) return;
      }
    } catch (error) {
      if (signal?.aborted) throw fault('CANCELLED');
      throw error;
    } finally { scope.close(); }
  }
  registerProxyMappings(session, entries) {
    for (const entry of entries) {
      const id = entry?.id ?? entry?.proxyId;
      if (typeof id !== 'string' || typeof entry.origin !== 'string') continue;
      const current = this.proxies.get(id);
      if (current && current.session !== session) continue;
      if (current?.origin === entry.origin) continue;
      this.proxies.set(id, { session, origin: entry.origin });
    }
  }
  catSnapshot(cat) {
    return {
      endpoint: clone(cat.endpoint),
      endpoints: clone(cat.endpoints),
      aggregatePort: this.aggregatePort,
    };
  }
  mapSnapshotProxy(session, snapshot, value, proxyOrigin = `http://127.0.0.1:${snapshot.aggregatePort}`) {
    const url = new URL(value);
    requireValue(['http:', 'https:'].includes(url.protocol), 'UNSUPPORTED_PROTOCOL');
    const port = Number(url.port || (url.protocol === 'https:' ? 443 : 80));
    // Local listener aliases are address translation, not an access filter:
    // any other HTTP(S) address is returned unchanged.
    const endpoint = snapshot.endpoints.find(item => {
      const actual = new URL(item.origin);
      return actual.origin === url.origin || isLoopbackHost(url.hostname) &&
        actual.protocol === url.protocol &&
        (Number(actual.port || (actual.protocol === 'https:' ? 443 : 80)) === port ||
          item.requestedPorts?.includes(port));
    });
    if (!endpoint) return url.href;
    const mapped = new URL(`${proxyOrigin}/proxy/${session.installationId}/${session.generation}/${endpoint.proxyId}${url.pathname}${url.search}${url.hash}`);
    mapped.username = url.username; mapped.password = url.password;
    return mapped.href;
  }
  workerSettings(_installationId, next = this.settings.value) {
    return cloneJSONValue({ providers: next.providers, mappings: next.mappings });
  }
  sessionRoutingMatches(session, next = this.settings.value) {
    return !!session && sameProviders(session.input.startParams.settings.value.providers, next.providers);
  }
  publishSettingsSnapshot(next) {
    const aggregate = { port: this.aggregatePort };
    const sessions = new Set([...this.initializingWorkers.values(),
      ...this.sessions.values(), ...this.candidates.values()]);
    for (const session of sessions) {
      // Guest caches contain responses produced by this execution mode. Retire
      // that execution before publishing another mode, rather than changing
      // the meaning of its cached tokens and file IDs in place.
      if (!this.sessionRoutingMatches(session, next)) {
        if (!session.stopRequested) {
          const stopping = session.stop(fault('STALE_SESSION'));
          this.pending.add(stopping);
          stopping.finally(() => this.pending.delete(stopping)).catch(() => {});
        }
        continue;
      }
      const snapshot = this.snapshots.get(session.installationId);
      if (snapshot && this.sessions.get(session.installationId) === session)
        snapshot.aggregatePort = aggregate.port;
      try { session.publishSettings({ settings: this.workerSettings(session.installationId, next), aggregate }); }
      catch { /* Settings observation cannot block publication. */ }
    }
  }
  limit(name) {
    return this.catLimits[name];
  }
  sourceName(sourceHash) {
    requireValue(typeof sourceHash === 'string' && /^[a-f0-9]{64}$/.test(sourceHash), 'CORRUPT_STORAGE');
    return `sources/${sourceHash}.js`;
  }
  readSource(sourceHash) {
    const bytes = this.privateSources.read(this.sourceName(sourceHash));
    requireValue(bytes !== null, 'CORRUPT_STORAGE');
    return bytes;
  }
  deleteSource(sourceHash) {
    const name = this.sourceName(sourceHash);
    if (this.nativeConfiguration && this.settings.read().scripts.some(script => script.localHash === sourceHash)) return;
    this.privateSources.remove(name);
  }
  async apply(next, { background = false, only = null, signal } = {}) {
    requireValue(!signal?.aborted, 'CANCELLED');
    const identities = new Set();
    for (const spec of next.scripts) {
      identifier(spec?.installationId);
      requireValue(!identities.has(spec.installationId), 'CORRUPT_STORAGE');
      identities.add(spec.installationId);
    }
    const previous = this.settings.value.scripts;
    await this.configureGateway();
    requireValue(!this.closed, 'HOST_CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
    const ids = only ?? new Set([...this.applied.keys(), ...previous.map(spec => spec.installationId),
      ...next.scripts.map(spec => spec.installationId)]);
    const applyOne = async installationId => {
      const spec = next.scripts.find(value => value.installationId === installationId);
      const old = this.applied.get(installationId);
      const state = this.hostState(installationId);
      if (!spec) {
        let failure;
        try { await this.stopInstance(installationId); }
        catch (error) { failure = safeError(error, 'SERVICE_ERROR'); }
        this.states.delete(installationId);
        this.applied.delete(installationId); this.failures.delete(installationId);
        this.sessions.delete(installationId); this.snapshots.delete(installationId);
        this.runtimeGenerations.delete(installationId);
        if (![...this.workers].some(worker => worker.installationId === installationId &&
          (worker.worker || worker.live))) {
          try { removePrivateVolume(this.dataRoot, installationId); }
          catch (error) { this.failures.set(installationId, safeError(error, 'STORAGE_ERROR').code); }
          const hashes = new Set([old?.sourceHash,
            previous.find(value => value.installationId === installationId)?.sourceHash].filter(Boolean));
          for (const sourceHash of hashes) {
            if (this.settings.read().scripts.some(value => value.sourceHash === sourceHash)) continue;
            try { this.deleteSource(sourceHash); }
            catch (error) { this.failures.set(installationId, safeError(error, 'STORAGE_ERROR').code); }
          }
          await this.settings.prune?.(installationId);
        }
        if (failure) throw failure;
        return;
      }
      if (old && (state ? state.enabled === spec.enabled : !spec.enabled) &&
        (!spec.enabled || state?.state === 'ready' && this.sessions.get(installationId)?.live &&
          this.sessionRoutingMatches(this.sessions.get(installationId))) && sameExecution(old, spec) &&
        !this.failures.has(installationId) && state?.state !== 'failed') {
        this.applied.set(installationId, spec);
        return;
      }
      await this.applyChange({ spec, existing: Boolean(state), signal });
      if (old && old.sourceHash !== spec.sourceHash && !this.failures.has(installationId) &&
        !this.settings.read().scripts.some(value => value.sourceHash === old.sourceHash)) {
        try { this.deleteSource(old.sourceHash); }
        catch (error) { this.failures.set(installationId, safeError(error, 'STORAGE_ERROR').code); }
      }
    };
    if (background) {
      for (const id of ids) {
        const spec = next.scripts.find(value => value.installationId === id);
        if (!spec?.enabled) { await applyOne(id); continue; }
        this.serial(id, () => applyOne(id)).finally(() => this.sweepProxies()).catch(() => {});
      }
    } else {
      const results = await Promise.allSettled([...ids].map(applyOne));
      const failed = results.find(result => result.status === 'rejected');
      if (failed) throw failed.reason;
    }
    this.sweepProxies();
    return this.applyResult();
  }
  applyResult() {
    return { applied: !this.failures.size,
      failures: [...this.failures].map(([installationId, code]) => ({ installationId, code })) };
  }
  async applyChange({ spec, existing, signal }) {
    requireValue(!signal?.aborted, 'CANCELLED');
    const cachedBytes = spec.sourceHash !== null
      ? this.privateSources.read(this.sourceName(spec.sourceHash)) : null;
    if (this.nativeConfiguration && spec.enabled && (spec.sourceHash === null ||
      spec.loadedIdentity !== spec.inputIdentity || cachedBytes === null)) {
      return this.applyConfiguredSource(spec, signal);
    }
    const id = spec.installationId;
    this.candidateSpecs.set(id, spec);
    if (spec.enabled === true) {
      this.failures.delete(id);
      this.notifyStateChanged();
    }
    let failed = false;
    try {
      requireValue(typeof spec.enabled === 'boolean', 'CORRUPT_STORAGE');
      // Refresh/restart use the current file after the old owner exits. They
      // do not have the source rollback transaction used by an explicit update.
      await this.stopInstance(id);
      requireValue(!signal?.aborted, 'CANCELLED');
      if (!spec.enabled) {
        this.disableState(id, spec);
        this.failures.delete(id);
        return;
      }
      const source = decodeSource(cachedBytes ?? this.readSource(spec.sourceHash));
      await this.startWorkerSession(id, spec, source, { contentHash: spec.sourceHash, signal });
      const sites = this.hostSites(id);
      if (!same(sites, spec.sites)) {
        const diskScripts = this.settings.read().scripts;
        const currentScript = diskScripts.find(script => script.installationId === id);
        requireValue(currentScript && sameExecution(currentScript, spec), 'STORAGE_CONFLICT');
        const next = await this.settings.saveInstallations({
          upserts: [{ ...currentScript, sites }],
          orderedIds: diskScripts.map(script => script.installationId),
        });
        spec.sites = sites;
        this.settings.publish(next);
        this.publishSettingsSnapshot(next);
      }
      this.failures.delete(id);
    } catch (error) {
      failed = true;
      this.failures.set(id, safeError(error).code);
    } finally {
      this.candidateSpecs.delete(id);
      this.applied.set(id, spec);
      this.publishCandidate(id);
      if (failed) this.notifyStateChanged();
    }
  }
  configuredSource(spec, signal) {
    requireValue(Number.isSafeInteger(spec.inputRevision) && spec.inputRevision > 0, 'CORRUPT_STORAGE');
    if (spec.sourceType === 'network') return this.downloadSource(catSourceURL(spec.sourceUrl), signal);
    requireValue(spec.sourceType === 'local', 'CORRUPT_STORAGE');
    requireValue(typeof spec.localHash === 'string' && /^[a-f0-9]{64}$/.test(spec.localHash), 'CORRUPT_STORAGE');
    if (spec.localPath === null) return Promise.resolve(this.readSource(spec.localHash));
    try {
      requireValue(typeof spec.localPath === 'string' && isAbsolute(spec.localPath) && !/[\u0000-\u001f]/.test(spec.localPath), 'CORRUPT_STORAGE');
      const state = statSync(spec.localPath);
      requireValue(state.isFile(), 'CORRUPT_STORAGE');
      const bytes = readFileSync(spec.localPath);
      if (hash(bytes) !== spec.localHash) throw fault('STORAGE_CONFLICT');
      return Promise.resolve(bytes);
    } catch (error) { return Promise.reject(safeError(error, 'CORRUPT_STORAGE')); }
  }
  async applyConfiguredSource(spec, signal) {
    const id = spec.installationId, scope = new ResourceScope(signal);
    const task = { installationId: id, scope, restore: false };
    this.managementTasks.add(task);
    this.candidateSpecs.set(id, spec);
    if (spec.enabled === true) {
      this.failures.delete(id);
      this.notifyStateChanged();
    }
    let failed = false;
    try {
      await this.stopInstance(id);
      scope.assertOpen();
      const bytes = await this.configuredSource(spec, scope.signal);
      const source = decodeSource(bytes);
      this.validateSource(source);
      await this.settings.reload();
      scope.assertOpen();
      requireValue(sameExecution(this.settings.read().scripts.find(value => value.installationId === id), spec),
        'STALE_SESSION');
      await this.replaceSource({ installationId: id, source }, task, { bytes });
      this.settings.publish(this.settings.read());
      this.failures.delete(id);
    } catch (error) {
      failed = true;
      const original = safeError(error);
      const code = original.code;
      this.debug?.emit({
        level: 'error',
        cat: 'runtime-node',
        sub: 'cat.runtime',
        event: 'configured.source.error',
        data: { installationId: id, inputIdentity: spec.inputIdentity, code },
        error,
      });
      try {
        await this.settings.reload();
        const current = this.settings.read().scripts.find(value => value.installationId === id);
        if (current?.inputIdentity === spec.inputIdentity && current.enabled === spec.enabled) {
          await this.saveSpec(current, { ...current, updateState: 'failed', updateError: code });
          this.failures.set(id, code);
          this.applied.set(id, current);
        }
      } catch (secondaryError) {
        this.debug?.emit({
          level: 'warn',
          cat: 'runtime-node',
          sub: 'cat.runtime',
          event: 'configured.source.persist_error',
          data: { installationId: id, originalCode: code, code: safeError(secondaryError).code },
          error: secondaryError,
        });
        if (!this.failures.has(id)) this.failures.set(id, code);
      }
    } finally {
      this.candidateSpecs.delete(id);
      this.managementTasks.delete(task);
      scope.close();
      if (failed) this.notifyStateChanged();
    }
  }
  captureInitialization(installationId) {
    identifier(installationId);
    requireValue(!this.closed, 'HOST_CLOSED');
    const worker = this.initializingWorkers.get(installationId);
    return () => {
      if (worker) {
        const stopping = this.stopWorker(worker);
        this.pending.add(stopping);
        stopping.finally(() => this.pending.delete(stopping)).catch(() => {});
      }
    };
  }
  async refresh({ signal, onSettingsPublished, change } = {}) {
    requireValue(signal === undefined || signal instanceof AbortSignal);
    requireValue(!signal?.aborted, 'CANCELLED');
    await this.ensureStarted();
    requireValue(!signal?.aborted, 'CANCELLED');
    const diskSettings = change?.sections?.length ? await this.settings.reloadSlice(change) : await this.settings.reload();
    requireValue(!signal?.aborted, 'CANCELLED');
    const previousSettings = new Map(this.settings.value.scripts.map(script =>
      [script.installationId, script]));
    const diskScripts = new Map(diskSettings.scripts.map(script => [script.installationId, script]));
    for (const id of new Set([...previousSettings.keys(), ...diskScripts.keys()])) {
      if (!sameExecution(previousSettings.get(id), diskScripts.get(id))) {
        this.cancelManagement(id, fault('STALE_SESSION'));
        this.captureInitialization(id)();
      }
    }
    // Publishing settings also updates gateway/worker snapshots. It does not
    // establish that a queued installation change has run.
    await this.configureGateway();
    requireValue(!signal?.aborted, 'CANCELLED');
    const candidates = change?.scripts?.length ? new Set(change.scripts) : null;
    const ids = [...new Set([...this.applied.keys(), ...previousSettings.keys(), ...diskScripts.keys()])]
      .filter(id => {
        const spec = diskScripts.get(id);
        if ((!candidates || candidates.has(id)) && (!same(this.applied.get(id), spec) || this.failures.has(id))) return true;
        const state = this.hostState(id);
        return state?.state === 'failed' || state && state.enabled !== spec?.enabled ||
          spec?.enabled && (state?.state !== 'ready' || !this.sessions.get(id)?.live ||
            !this.sessionRoutingMatches(this.sessions.get(id)));
      });
    onSettingsPublished?.();
    const results = await Promise.allSettled(ids.map(id => this.manage(id, signal, async task => {
      await this.apply(this.settings.read(), { only: new Set([id]), signal: task.scope.signal });
      task.scope.assertOpen();
    })));
    requireValue(!signal?.aborted, 'CANCELLED');
    const failed = results.find(result => result.status === 'rejected');
    if (failed) throw failed.reason;
    this.notifyStateChanged();
    return this.applyResult();
  }

  hostSites(installationId) {
    return Object.entries(this.hostState(installationId)?.capabilities ?? {})
      .map(([key, value]) => ({ key, ...value }));
  }
  async stopWorker(worker) {
    let failure;
    const proxyClosing = this.drainProxies(worker, fault('STALE_SESSION')).catch(error => {
      failure ??= error;
    });
    try { await worker.stop(); } catch (error) { failure ??= error; }
    try {
      requireValue(!worker.worker && !worker.live, 'SERVICE_ERROR');
    } catch (error) { failure ??= error; }
    await proxyClosing;
    if (!worker.worker && !worker.live) {
      this.workers.delete(worker);
      this.debug?.emit({
        level: failure ? 'warn' : 'info',
        cat: 'runtime-node',
        sub: 'cat.worker',
        event: 'worker.removed',
        data: {
          installationId: worker.installationId,
          generation: worker.generation,
          remainingWorkers: this.workers.size,
        },
        error: failure ?? null,
      });
    }
    if (failure) throw failure;
  }
  async drainProxies(session, reason = fault('HOST_CLOSED')) {
    const tasks = [...this.proxyTasks].filter(task => !session || task.session === session);
    for (const task of tasks) task.scope.close(reason);
    await Promise.allSettled(tasks.map(task => task.done));
    const debt = [...this.proxyCloseDebts].find(item => !session || item.session === session);
    if (debt) throw debt.failure;
  }
  async stopInstance(installationId) {
    let failure;
    const initializing = this.initializingWorkers.get(installationId);
    if (initializing) {
      try { await this.stopWorker(initializing); }
      catch (error) { failure = error; }
    }
    // Worker failure can detach the public session before its thread exits.
    // Keep that owner until termination is confirmed before sharing its volume.
    for (const worker of this.workers) {
      if (worker.installationId !== installationId) continue;
      try { await this.stopWorker(worker); } catch (error) { failure ??= error; }
    }
    const state = this.states.get(installationId);
    if (state) this.disableState(installationId, { version: state.version, sourceHash: state.contentHash });
    if (failure) throw failure;
  }
  cancelManagement(installationId, reason = fault('CANCELLED')) {
    for (const task of this.managementTasks) {
      if (task.installationId !== installationId) continue;
      task.restore = false;
      task.scope.close(reason);
      task.recovery?.close(reason);
    }
  }
  async manage(installationId, signal, body, replacement, preflight) {
    identifier(installationId);
    requireValue(signal === undefined || signal instanceof AbortSignal);
    requireValue(!signal?.aborted, 'CANCELLED');
    await this.ensureStarted();
    requireValue(!signal?.aborted, 'CANCELLED');
    const scope = new ResourceScope();
    const cancel = () => scope.close(fault('CANCELLED'));
    const previous = [...this.managementTasks].filter(task => task.installationId === installationId);
    const stop = this.captureInitialization(installationId);
    const preserveRecovery = replacement === 'CANCELLED';
    const preempt = () => {
      scope.assertOpen();
      if (!replacement) return;
      for (const task of previous) {
        if (!this.managementTasks.has(task)) continue;
        if (!preserveRecovery) task.restore = false;
        task.scope.close(fault(replacement));
        if (!preserveRecovery) task.recovery?.close(fault(replacement));
      }
      // Queued disable/uninstall has not committed a new enabled intent.
      // The candidate's own signal cancels it; its independent rollback must finish.
      if (!preserveRecovery || !this.replacements.has(installationId)) stop();
    };
    const task = { installationId, scope, restore: true };
    this.managementTasks.add(task);
    try {
      signal?.addEventListener('abort', cancel, { once: true });
      scope.assertOpen();
      // Reserve this installation's transaction immediately. Source preflight
      // may run while its predecessor initializes, but only valid replacement
      // input cancels the captured predecessor; a later owner is never selected.
      const prepared = preflight ? Promise.resolve().then(() => preflight(task)).then(value => {
        preempt(); return { value };
      }).catch(error => ({ error })) : null;
      if (prepared) {
        this.pending.add(prepared);
        prepared.finally(() => this.pending.delete(prepared)).catch(() => {});
      } else preempt();
      return await this.serial(installationId, async () => {
        if (!prepared) scope.assertOpen();
        return body(task, prepared ? await prepared : undefined);
      });
    } finally {
      this.managementTasks.delete(task);
      signal?.removeEventListener('abort', cancel);
      scope.close();
      this.notifyStateChanged();
    }
  }
  installedSpec(installationId) {
    const spec = this.settings.read().scripts.find(script => script.installationId === installationId);
    requireValue(spec, 'NOT_FOUND');
    return spec;
  }
  async saveSpec(previous, spec) {
    let next, failure;
    try {
      const value = this.settings.read();
      const current = value.scripts.find(script => script.installationId === spec.installationId);
        requireValue(same(current, previous), 'STORAGE_CONFLICT');
      const scripts = current
        ? value.scripts.map(script => script.installationId === spec.installationId ? spec : script)
        : [...value.scripts, spec];
      next = await this.settings.saveInstallations({ upserts: [spec], orderedIds: scripts.map(script => script.installationId) });
    } catch (error) {
      next = this.settings.read();
      if (!same(next.scripts.find(script => script.installationId === spec.installationId), spec)) throw error;
      failure = error;
    }
    this.settings.publish(next);
    // A metadata commit cannot acknowledge execution changes awaiting refresh.
    if (sameExecution(this.applied.get(spec.installationId), spec))
      this.applied.set(spec.installationId, spec);
    this.publishSettingsSnapshot(next);
    if (failure) throw failure;
    return next;
  }
  sourceSpec(proposal, previous) {
    if (proposal.name !== undefined) catName(proposal.name);
    requireValue(proposal.enabled === undefined || typeof proposal.enabled === 'boolean');
    requireValue(proposal.version === undefined || typeof proposal.version === 'string' &&
      proposal.version.length > 0);
    requireValue(proposal.sourceType === undefined || ['local', 'network'].includes(proposal.sourceType));
    const spec = { ...previous, installationId: proposal.installationId,
      ...(proposal.config !== undefined ? { config: proposal.config }
        : previous?.configNodes && previous.config === undefined ? { configNodes: previous.configNodes }
        : { config: previous?.config ?? {} }),
      version: proposal.version ?? previous?.version ?? '0.0.0',
      enabled: proposal.enabled ?? previous?.enabled ?? true,
      name: catName(proposal.name ?? previous?.name ?? proposal.installationId),
      sourceType: proposal.sourceType ?? previous?.sourceType ?? 'local',
      sourceUrl: proposal.sourceUrl === undefined ? previous?.sourceUrl ?? null : proposal.sourceUrl,
      importedAt: previous?.importedAt ?? null, updatedAt: previous?.updatedAt ?? null,
      updateState: previous?.updateState ?? 'idle', updateError: previous?.updateError ?? null,
      sites: previous?.sites ?? [],
      ...(this.nativeConfiguration ? { localPath: previous.localPath, localHash: previous.localHash,
        inputRevision: previous.inputRevision, inputIdentity: previous.inputIdentity,
        loadedIdentity: previous.inputIdentity } : {}),
    };
    if (spec.sourceType === 'network') catSourceURL(spec.sourceUrl);
    else requireValue(spec.sourceUrl === null);
    return spec;
  }
  validateSource(source, contentHash) {
    requireValue(typeof source === 'string');
    requireValue(contentHash === undefined || typeof contentHash === 'string' && /^[a-f0-9]{64}$/.test(contentHash));
    const bytes = Buffer.from(source);
    decodeSource(bytes);
    try { parse(source, { ecmaVersion: 'latest', allowReturnOutsideFunction: true }); }
    catch { throw fault('SCRIPT_EXCEPTION'); }
    return bytes;
  }
  async install(input, { signal } = {}) {
    const proposal = { ...input };
    identifier(proposal.installationId);
    requireValue(typeof proposal.source === 'string');
    requireValue(signal === undefined || signal instanceof AbortSignal);
    requireValue(!signal?.aborted, 'CANCELLED');
    if (proposal.config !== undefined) proposal.config = normalizeCatConfig(proposal.config);
    await this.ensureStarted();
    this.sourceSpec(proposal, this.settings.read().scripts.find(script =>
      script.installationId === proposal.installationId));
    const bytes = this.validateSource(proposal.source, proposal.contentHash);
    return this.manage(proposal.installationId, signal,
      task => this.replaceSource(proposal, task, { bytes }), 'STALE_SESSION');
  }
  async downloadSource(sourceUrl, signal) {
    const target = catSourceURL(sourceUrl);
    const scope = new ResourceScope(signal, this.limit('requestTimeoutMs'));
    try {
      scope.assertOpen();
      const response = await this.downloader({ url: target, options: {}, signal: scope.signal, validateURL: catSourceURL });
      scope.assertOpen();
      requireValue(response.statusCode >= 200 && response.statusCode < 300, 'HTTP_ERROR');
      return response.body;
    } finally { scope.close(); }
  }
  async update({ installationId, source, contentHash }, { signal } = {}) {
    // A runtime buffer is decoded here so encoding failures are visible in the
    // installation's durable update result as well as the RPC error envelope.
    identifier(installationId);
    requireValue(signal === undefined || signal instanceof AbortSignal);
    requireValue(!signal?.aborted, 'CANCELLED');
    requireValue(contentHash === undefined || typeof contentHash === 'string' && /^[a-f0-9]{64}$/.test(contentHash));
    const bytes = Buffer.isBuffer(source) ? Buffer.from(source) : null;
    await this.ensureStarted();
    const accepted = this.installedSpec(installationId);
    requireValue(accepted.sourceType === 'local'
      ? typeof source === 'string' || bytes : source === undefined && contentHash === undefined);
    return this.manage(installationId, signal, async (task, prepared) => {
      const previous = this.installedSpec(installationId);
      try {
        task.scope.assertOpen();
        if (prepared.error) throw prepared.error;
        requireValue(previous.sourceType === 'local'
          ? typeof source === 'string' || bytes : source === undefined);
        return await this.replaceSource({ installationId, source: prepared.value.source, contentHash }, task,
          { update: true, bytes: prepared.value.bytes });
      } catch (error) {
        // A post-rename failure may already have committed the candidate.
        // Never turn that accepted version into a failed/rolled-back update.
        const current = this.installedSpec(installationId);
        if (same(current, previous)) await this.saveSpec(current, { ...current,
          updateState: 'failed', updateError: task.scope.signal.aborted
            ? task.scope.reason.code : safeError(error, 'STORAGE_ERROR').code });
        throw task.scope.signal.aborted ? task.scope.reason : error;
      }
    }, 'STALE_SESSION', async task => {
      const current = this.installedSpec(installationId);
      requireValue(current.sourceType === 'local'
        ? typeof source === 'string' || bytes : source === undefined);
      const downloaded = current.sourceType === 'network'
        ? await this.downloadSource(current.sourceUrl, task.scope.signal) : null;
      const text = downloaded ? decodeSource(downloaded) : bytes ? decodeSource(bytes) : source;
      return { source: text, bytes: this.validateSource(text, contentHash) };
    });
  }
  async replaceSource(proposal, task, { update = false, bytes } = {}) {
    const { installationId, source } = proposal;
    const current = this.settings.read();
    const previous = current.scripts.find(script => script.installationId === installationId);
    const spec = this.sourceSpec(proposal, previous);
    bytes ??= this.validateSource(source, proposal.contentHash);
    spec.sourceHash = proposal.contentHash ?? hash(bytes);
    task.scope.assertOpen();
    const previousBytes = previous?.sourceHash
      ? this.privateSources.read(this.sourceName(previous.sourceHash)) : null;
    let previousSource = this.sessions.get(installationId)?.revision.source ?? null;
    if (previousSource === null && previousBytes) {
      try { previousSource = decodeSource(previousBytes); } catch { /* An invalid old file can still be replaced. */ }
    }
    const changed = Boolean(previous?.sourceHash && previousSource !== source);
    if (update && !changed && (!spec.enabled || this.hostState(installationId)?.state === 'ready')) {
      await this.saveSpec(previous, { ...previous, updateState: 'unchanged', updateError: null });
      return this.instance(installationId);
    }
    const targetName = this.sourceName(spec.sourceHash);
    const replacedBytes = this.privateSources.read(targetName);
    let touchedSource = false, committed = false, failure;
    this.replacements.add(installationId);
    this.candidateSpecs.set(installationId, spec);
    try {
      await this.stopInstance(installationId);
      task.scope.assertOpen();
      if (!previous) removePrivateVolume(this.dataRoot, installationId);
      if (spec.enabled) {
        await this.startWorkerSession(installationId, spec, source,
          { contentHash: spec.sourceHash, signal: task.scope.signal });
        spec.sites = this.hostSites(installationId);
      } else this.disableState(installationId, spec);
      task.scope.assertOpen();
      requireValue(!this.closed, 'HOST_CLOSED');
      const now = Date.now();
      if (!previous?.sourceHash) spec.importedAt = now;
      if (changed) spec.updatedAt = now;
      spec.updateState = previous?.sourceHash ? changed ? 'updated' : 'unchanged' : 'idle';
      spec.updateError = null;
      if (this.nativeConfiguration) {
        await this.settings.reload();
        task.scope.assertOpen();
        requireValue(same(this.settings.read().scripts.find(script => script.installationId === installationId), previous),
          'STALE_SESSION');
      }
      // The candidate has passed activation (or syntax validation if disabled).
      // Until this point both the old source and its description remain durable.
      touchedSource = true;
      this.privateSources.write(targetName, bytes);
      try { await this.saveSpec(previous, spec); }
      catch (error) {
        const disk = this.settings.read();
        if (same(disk.scripts.find(script => script.installationId === installationId), spec)) {
          committed = true;
        }
        throw error;
      }
      committed = true;
    } catch (error) {
      if (!committed) {
        // Stop a candidate completely before restoring the old revision on the
        // same private volume. Cancellation never commits partially tested code.
        if (previous) this.candidateSpecs.set(installationId, previous);
        else this.candidateSpecs.delete(installationId);
        try {
          await this.stopInstance(installationId);
          if (touchedSource) {
            const currentBytes = this.privateSources.read(targetName);
            if (replacedBytes && (!currentBytes || !currentBytes.equals(replacedBytes))) {
              this.privateSources.write(targetName, replacedBytes);
            } else if (!replacedBytes && !this.settings.read().scripts.some(script => script.sourceHash === spec.sourceHash)) {
              this.deleteSource(spec.sourceHash);
            }
          }
          if (!this.closed && (!this.nativeConfiguration || task.restore)) {
            if (previous && previousSource !== null) {
              if (previous.enabled && task.restore) {
                const recovery = task.recovery = new ResourceScope();
                try { await this.startWorkerSession(installationId, previous, previousSource,
                  { contentHash: previous.sourceHash, signal: recovery.signal }); }
                finally { task.recovery = null; recovery.close(); }
              } else this.disableState(installationId, previous);
              this.failures.delete(installationId);
            } else {
              this.states.delete(installationId);
              if (previous?.enabled) this.failures.set(installationId, 'CORRUPT_STORAGE');
            }
          }
          if (!previous) removePrivateVolume(this.dataRoot, installationId);
        } catch (recoveryError) { this.failures.set(installationId, safeError(recoveryError, 'STORAGE_ERROR').code); }
        if (previous) this.applied.set(installationId, previous);
      }
      failure = task.scope.signal.aborted ? task.scope.reason : error;
      if (!committed && !previous && !this.failures.has(installationId))
        this.failures.set(installationId, safeError(failure, 'STORAGE_ERROR').code);
    } finally {
      if (committed) {
        this.applied.set(installationId, spec);
        this.failures.delete(installationId);
      }
      this.replacements.delete(installationId);
      this.candidateSpecs.delete(installationId);
      this.publishCandidate(installationId);
      this.sweepProxies();
      if (committed && previous?.sourceHash && previous.sourceHash !== spec.sourceHash &&
        !this.settings.value.scripts.some(script => script.sourceHash === previous.sourceHash)) {
        try { this.deleteSource(previous.sourceHash); }
        catch (error) { failure ??= error; }
      }
    }
    if (failure) throw failure;
    return this.instance(installationId);
  }
  async restart(installationId, { signal } = {}) {
    identifier(installationId);
    requireValue(signal === undefined || signal instanceof AbortSignal);
    requireValue(!signal?.aborted, 'CANCELLED');
    await this.ensureStarted();
    requireValue(this.installedSpec(installationId).enabled, 'DISABLED');
    return this.manage(installationId, signal, async task => {
      const spec = this.installedSpec(installationId);
      requireValue(spec.enabled, 'DISABLED');
      await this.applyChange({ spec, existing: !!this.hostState(installationId), signal: task.scope.signal });
      task.scope.assertOpen();
      this.settings.publish(this.settings.read());
      if (this.failures.has(installationId)) throw fault(this.failures.get(installationId));
      return this.instance(installationId);
    }, 'STALE_SESSION');
  }
  async updateConfigured(installationId, { signal } = {}) {
    requireValue(this.nativeConfiguration, 'PERMISSION_DENIED');
    await this.ensureStarted();
    await this.settings.reload();
    const identity = this.installedSpec(installationId).inputIdentity;
    return this.manage(installationId, signal, async (task, prepared) => {
      try {
        task.scope.assertOpen();
        if (prepared.error) throw prepared.error;
        const current = this.installedSpec(installationId);
        requireValue(current.inputIdentity === identity && current.inputIdentity === prepared.value.identity, 'STALE_SESSION');
        return await this.replaceSource({ installationId, source: prepared.value.source }, task,
          { bytes: prepared.value.bytes, update: true });
      } catch (error) {
        const latest = this.settings.read().scripts.find(spec => spec.installationId === installationId);
        if (latest?.inputIdentity === identity)
          await this.saveSpec(latest, { ...latest, updateState: 'failed', updateError: safeError(error).code });
        throw error;
      }
    }, 'STALE_SESSION', async task => {
      const current = this.installedSpec(installationId);
      requireValue(current.inputIdentity === identity, 'STALE_SESSION');
      const bytes = await this.configuredSource(current, task.scope.signal);
      const source = decodeSource(bytes);
      return { identity: current.inputIdentity, source, bytes: this.validateSource(source) };
    });
  }
  async uninstall(installationId, { signal } = {}) {
    return this.manage(installationId, signal, async task => {
      const scripts = this.settings.read().scripts.filter(script => script.installationId !== installationId);
      const next = await this.settings.saveInstallations({ removedIds: [installationId], orderedIds: scripts.map(script => script.installationId) });
      return this.apply(next, { only: new Set([installationId]), signal: task.scope.signal });
    }, 'CANCELLED');
  }
  starting(installationId, state = this.hostState(installationId),
    snapshot = this.snapshots.get(installationId)) {
    if (this.replacements.has(installationId)) return true;
    if (this.candidateSpecs.get(installationId)?.enabled === true) return true;
    if (this.failures.has(installationId)) return false;
    const spec = this.settings.value.scripts.find(script =>
      script.installationId === installationId);
    if (!spec?.enabled) return false;
    const session = this.sessions.get(installationId);
    if (session && (!session.live || !this.sessionRoutingMatches(session))) return true;
    if (this.nativeConfiguration && spec.loadedIdentity !== spec.inputIdentity) return true;
    if (!state || state.state === 'initializing') return true;
    if (!state.enabled) return false;
    return state.state === 'ready' && !snapshot;
  }
  instance(installationId) {
    const spec = this.settings.value.scripts.find(script =>
      script.installationId === installationId);
    const state = this.hostState(installationId), snapshot = this.snapshots.get(installationId);
    const failure = this.failures.get(installationId);
    const sync = this.accountSync.get(this.sessions.get(installationId));
    const accountSync = sync ? [...sync.records.values()].map(record => ({ ...record })) : null;
    const status = this.replacements.has(installationId) ||
      this.candidateSpecs.get(installationId)?.enabled === true ? 'starting'
      : failure ? 'failed' : spec?.enabled === false ? 'disabled'
      : this.starting(installationId, state, snapshot) ? 'starting'
        : !state ? 'disabled'
          : !state.enabled ? 'disabled' : state.state;
    return { installationId, generation: status === 'ready' ? state.generation : 0, state: status,
      name: spec?.name ?? installationId, sourceType: spec?.sourceType ?? 'local',
      sourceUrl: spec?.sourceUrl ?? null, enabled: spec?.enabled ?? false,
      importedAt: spec?.importedAt ?? null, updatedAt: spec?.updatedAt ?? null,
      updateState: spec?.updateState ?? 'idle', updateError: spec?.updateError ?? null,
      version: status === 'ready' ? state.version : spec?.version ?? state?.version ?? '0.0.0',
      sourceHash: status === 'starting' ? spec?.sourceHash ?? null
        : state?.contentHash ?? spec?.sourceHash ?? null,
      error: status === 'starting' ? null
        : (failure ?? state?.lastFailure ?? accountSync?.find(record => record.status === 'failed')?.errorCode ?? null),
      ...(accountSync ? { accountSync } : {}),
      sites: cloneJSONValue((status === 'ready' ? this.hostSites(installationId) : spec?.sites ?? [])
        .map(site => ({ ...site, isConfigSite: isCatConfigSite(site) }))),
      ...(this.nativeConfiguration ? { inputRevision: spec?.inputRevision ?? 0 } : {}),
      ...(status === 'ready' && snapshot ? {
        ...(typeof snapshot.endpoint?.managementUrl === 'string' && snapshot.endpoint.managementUrl
          ? { managementUrl: snapshot.endpoint.managementUrl } : {}),
        endpoints: snapshot.endpoints.map(({ proxyId, ...endpoint }) => endpoint) } : {}) };
  }
  getSession(installationId, generation) {
    requireValue(this.settings.value.scripts.find(script =>
      script.installationId === installationId)?.enabled !== false, 'DISABLED');
    requireValue(!this.starting(installationId), 'STARTING');
    const state = this.hostState(installationId), snapshot = this.snapshots.get(installationId);
    requireValue(state?.state === 'ready' && snapshot, 'DISABLED');
    requireValue(generation === undefined || state.generation === generation, 'STALE_SESSION');
    const session = this.sessions.get(installationId);
    requireValue(session, 'DISABLED');
    return session;
  }
  proxyTarget(url, parts) { return resolveCatProxyTarget(this, url, parts); }
  async invoke(target, options) {
    const signal = options?.signal;
    await this.ensureStarted();
    const session = this.getSession(target.installationId, target.generation);
    await this.waitAccountSync(session, signal);
    const assertCurrent = () => {
      requireValue(!signal?.aborted, 'CANCELLED');
      requireValue(!this.closed, 'HOST_CLOSED');
      requireValue(session.live && this.sessions.get(session.installationId) === session, 'STALE_SESSION');
      requireValue(this.sessionRoutingMatches(session), 'STALE_SESSION');
    };
    assertCurrent();
    let result;
    // Both successful and failed receipts must still belong to this session.
    try { result = await session.invoke(target,
      { ...options, timeoutMs: options?.timeoutMs ?? this.catLimits.requestTimeoutMs }); }
    finally { assertCurrent(); }
    return result;
  }
  async status() {
    await this.ensureStarted();
    return this.statusSnapshot();
  }
  statusSnapshot() {
    return { aggregate: {
      origin: `http://127.0.0.1:${this.server.address().port}` },
      routing: this.workerSettings(null),
      instances: [...new Set([...this.settings.value.scripts.map(spec => spec.installationId),
        ...this.replacements])].map(id => this.instance(id)) };
  }
  listen(port) { return listenCatServer(this, port); }
  sweepProxies(session) { sweepCatProxies(this, session); }
  diagnostics() {
    const liveWorkerSessions = [...this.workers].filter(worker => worker.live);
    const liveWorkers = liveWorkerSessions.length;
    const activeSockets = liveWorkers === 0 ? 0
      : liveWorkerSessions.every(worker => Object.hasOwn(worker.statsSnapshot, 'sockets'))
        ? liveWorkerSessions.reduce((total, worker) => total + worker.statsSnapshot.sockets, 0)
        : null;
    return {
      closed: this.closed,
      installations: this.sessions.size,
      totalWorkers: this.workers.size,
      liveWorkers,
      activeSockets,
      readyWorkers: [...this.states.values()].filter(entry => entry.state === 'ready').length,
      activeProxies: this.proxies.size,
      pendingRequests: this.pending.size,
      failures: this.failures.size,
    };
  }
  async close() {
    if (this.closing) return this.closing;
    this.closed = true;
    this.releaseAccounts?.();
    this.closing = (async () => {
      let failure;
      const proxyClosing = this.drainProxies().catch(error => { failure ??= error; });
      for (const task of this.managementTasks) {
        task.restore = false;
        task.scope.close(fault('HOST_CLOSED'));
        task.recovery?.close(fault('HOST_CLOSED'));
      }
      this.lifetime.abort(fault('HOST_CLOSED'));
      for (const worker of this.initializingWorkers.values()) {
        const stopping = this.stopWorker(worker);
        this.pending.add(stopping);
        stopping.finally(() => this.pending.delete(stopping)).catch(error => {
          failure ??= safeError(error, 'SERVICE_ERROR');
        });
      }
      // Stop workers before waiting for serialized runtime work that may be
      // waiting on one of those workers to initialize or answer an RPC.
      const workersClosing = Promise.all([...this.workers].map(worker =>
        this.stopWorker(worker).catch(error => { failure ??= safeError(error, 'SERVICE_ERROR'); })));
      await Promise.allSettled([this.initialization, this.gatewayPending, ...this.pending, ...this.accountTasks]);
      await this.readyPromise?.catch(() => {});
      await workersClosing;
      for (const worker of this.workers) {
        try { await this.stopWorker(worker); }
        catch (error) { failure ??= safeError(error, 'SERVICE_ERROR'); }
      }
      await proxyClosing;
      for (const agent of Object.values(this.proxyAgents)) agent.destroy();
      try { await this.downloader?.close?.(); } catch (error) { failure ??= error; }
      this.sessions.clear();
      this.candidates.clear();
      this.candidateSpecs.clear(); this.replacements.clear();
      this.snapshots.clear();
      if (this.server) this.serverClosure(this.server);
      this.server = null;
      try { await this.drainServerClosures(); }
      catch (error) { failure ??= safeError(error, 'SERVICE_ERROR'); }
      this.serverClosures = new WeakMap();
      this.pendingServerClosures.clear();
      this.serverCloseFailure = null;
      for (const entry of this.proxies.values()) clearProxyManifests(entry);
      this.proxies.clear();
      this.proxyCloseDebts.clear();
      this.applied.clear(); this.failures.clear();
      this.runtimeGenerations.clear();
      this.states.clear(); this.initializingWorkers.clear();
      this.accountSavedListeners.clear(); this.stateChangedListeners.clear(); this.accounts = null;
      this.transactions.clear(); this.pending.clear();
      this.initialization = null;
      this.readyPromise = null;
      try { await this.settings?.close(); } catch (error) { failure ??= error; }
      this.settings = null;
      this.onDiagnostic = null; this.onScriptError = null; this.onNetwork = null;
      if (failure) throw failure;
    })();
    return this.closing;
  }
}

export const createCatRuntime = options => new CatRuntime(options);
