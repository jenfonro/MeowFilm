import { parseJSONText, stringifyJSONValue, cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import * as http from 'node:http';
import * as https from 'node:https';
import { randomBytes } from 'node:crypto';
import { AsyncLocalStorage } from 'node:async_hooks';
import { createNodeRealm } from './node-realm.js';
import { NodeCapabilities } from './node-capabilities.js';
import { ScriptServices } from './script-services.js';
import { PanInterceptor } from './pan-interceptor.js';
import { ResourceScope, raceSignal } from './scope.js';
import { clone, deferred, fault, requireValue, safeError } from './errors.js';
import { normalizeCatOutput, addExtension, mergeExtension,
  ownedExtension, extensionKey, providerEnabled, parseM3U8Metadata } from './cat-output.js';
import { decodePanResource } from '@meowfilm/runtime-bridge/pan-resource';
import { isLoopbackHost } from './network-boundary.js';
import { describeScriptError } from './script-diagnostic.js';

function resourceOf(id) {
  try { return decodePanResource(id); }
  catch { throw fault('INVALID_ARGUMENT'); }
}

function fixedOriginURL(origin, path, search = '', hash = '') {
  requireValue(typeof path === 'string' && path.startsWith('/'), 'INVALID_ARGUMENT');
  const target = new URL(origin);
  target.pathname = path;
  target.search = search;
  target.hash = hash;
  return target;
}

const configuredSites = config =>
  config?.video?.sites ?? config?.sites ?? config?.data?.video?.sites ?? config?.data?.sites;
const AUTO_INIT_TIMEOUT_MS = 10_000;

function guardClientRequestErrors(client) {
  const state = {
    client, active: true, failure: null, error: () => {}, closed: null,
  };
  state.closed = () => {
    if (!state.active) return;
    state.active = false;
    const target = state.client;
    state.client = null;
    try { target?.off?.('close', state.closed); } catch (error) { state.failure ??= error; }
    try { target?.off?.('error', state.error); } catch (error) { state.failure ??= error; }
    state.closed = null;
    state.error = null;
  };
  try { client.on('error', state.error); } catch (error) { state.failure ??= error; }
  try { client.once('close', state.closed); } catch (error) { state.failure ??= error; }
  try { if (client.closed) state.closed(); } catch (error) { state.failure ??= error; }
  return state;
}

export class CatSession {
  #cleanupScope = null;

  constructor({ dataRoot, settings, aggregate, onNetwork, onActivate, onStop,
    onEndpointsChanged, ...input }) {
    // Timeout values come from ScriptHost's single per-protocol definition.
    const { installationId, generation, revision, sourceUrl, onDiagnostic, onScriptError,
      onFailure, limits } = input;
    Object.assign(this, { installationId, generation, revision,
      sourceUrl: typeof sourceUrl === 'string' ? sourceUrl : null, onDiagnostic,
      onScriptError, onFailure, limits });
    this.live = true;
    this.activated = false;
    this.ready = deferred();
    this.root = new ResourceScope();
    this.scriptResources = new ResourceScope(this.root.signal);
    this.contextScope = new AsyncLocalStorage();
    this.invocations = new Map();
    this.timers = new Map();
    this.adapterTasks = new Set();
    this.nextId = 0;
    requireValue(typeof dataRoot === 'string', 'CAPABILITY_UNAVAILABLE');
    requireValue(onNetwork === undefined || typeof onNetwork === 'function');
    requireValue(onActivate === undefined || typeof onActivate === 'function');
    requireValue(onStop === undefined || typeof onStop === 'function');
    requireValue(onEndpointsChanged === undefined || typeof onEndpointsChanged === 'function');
    this.settings = settings ?? { value: { providers: {}, mappings: [] } };
    this.aggregatePort = aggregate?.port ?? 0;
    this.onNetwork = onNetwork;
    this.onActivate = onActivate;
    this.onStop = onStop;
    this.onEndpointsChanged = onEndpointsChanged;
    this.capabilities = Object.create(null);
    this.services = new ScriptServices(this);
    this.node = new NodeCapabilities(this, this.services, dataRoot);
    this.interceptor = new PanInterceptor();
    this.nativeRequests = new Set();
    this.sites = new Map();
    this.initedSites = new Set();
    this.initPromises = new Map();
    this.proxyMappings = new Map();
    this.pendingProxies = new Set();
    this.stopNotified = false;

  }
  applySettings(value) {
    if (!value || typeof value !== 'object' || Array.isArray(value)) return;
    this.settings.value = value;
  }
  applyAggregate({ port } = {}) {
    requireValue(Number.isSafeInteger(port) && port > 0, 'INVALID_ARGUMENT');
    this.aggregatePort = port;
  }
  async start(spec = {}) {
    if (spec.settings?.value) this.applySettings(spec.settings.value);
    const timeout = setTimeout(() => this.fail(fault('TIMEOUT')), this.limits.initTimeoutMs);
    try {
      const port = await this.services.prepare();
      this.realm = createNodeRealm(this, this.node);
      if (!this.live) throw fault('STALE_SESSION');
      this.contextScope.run(this.root, () => this.realm.boot(this.revision.source,
        { config: this.revision.config, env: {
          PORT: String(port), DEV_HTTP_PORT: String(port), HTTP_PORT: String(port),
          HOST: '127.0.0.1',
          NODE_PATH: '/', CATPAW_DIST_AUTH: '0', CATPAW_CUSTOM_SPIDER_ENABLED: '0',
        }, port, sourceUrl: this.sourceUrl })).catch(error => this.fail(error));
      await this.ready.promise;
      await this.root.race(this.services.started.promise);
      const { config, origin: configOrigin } = await this.readConfig();
      const sites = configuredSites(config);
      requireValue(Array.isArray(sites) && sites.length > 0, 'SCRIPT_PROTOCOL_ERROR');
      for (const site of sites) {
        requireValue(site && typeof site.key === 'string' && site.key.length > 0 &&
          site.key.length <= 1024 && !this.sites.has(site.key), 'SCRIPT_PROTOCOL_ERROR');
        requireValue(typeof site.api === 'string', 'SCRIPT_PROTOCOL_ERROR');
        let target;
        try { target = new URL(site.api, configOrigin); }
        catch { throw fault('SCRIPT_PROTOCOL_ERROR'); }
        requireValue(['http:', 'https:'].includes(target.protocol) &&
          !target.search && !target.hash, 'SCRIPT_PROTOCOL_ERROR');
        if (isLoopbackHost(target.hostname)) {
          const secure = target.protocol === 'https:';
          const requestedPort = Number(target.port || (secure ? 443 : 80));
          const listener = this.services.listener(requestedPort);
          if (!listener && this.services.main?.meowStarted && this.services.main.listening &&
            this.services.main.meowSecure === secure) {
            this.services.aliases.set(requestedPort, this.services.main);
          }
        }
        const actual = this.services.outboundURL(target.href);
        this.sites.set(site.key, { ...site, api: actual.href.replace(/\/$/, '') });
        this.capabilities[site.key] = { actions: [], methods: {}, discovery: 'opaque-http',
          api: actual.pathname, name: site.name ?? site.key };
      }
      const discovered = this.realm.describe([...this.sites]);
      requireValue(Array.isArray(discovered) && discovered.length <= this.sites.size,
        'SCRIPT_PROTOCOL_ERROR');
      const described = new Set();
      for (const entry of discovered) {
        requireValue(Array.isArray(entry) && entry.length === 2, 'SCRIPT_PROTOCOL_ERROR');
        const [key, capability] = entry;
        requireValue(typeof key === 'string' && this.sites.has(key) && !described.has(key) &&
          capability && typeof capability === 'object' && !Array.isArray(capability),
        'SCRIPT_PROTOCOL_ERROR');
        requireValue(Array.isArray(capability.actions) &&
          capability.actions.every(action => typeof action === 'string' &&
            /^[A-Za-z][\w-]{0,63}$/.test(action)) &&
          capability.methods && typeof capability.methods === 'object' &&
          !Array.isArray(capability.methods) &&
          Object.entries(capability.methods).every(([action, method]) =>
            capability.actions.includes(action) &&
            ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD', 'OPTIONS'].includes(method)) &&
          ['declared', 'registered-routes', 'source-routes', 'opaque-http'].includes(capability.discovery),
        'SCRIPT_PROTOCOL_ERROR');
        described.add(key);
        Object.assign(this.capabilities[key], {
          actions: [...new Set(capability.actions)],
          methods: { ...capability.methods },
          discovery: capability.discovery,
        });
      }
      this.configOrigin = configOrigin;
      this.config = config;
      this.endpointsChanged();
      return this;
    } catch (error) {
      this.fail(error);
      throw this.failure ?? safeError(error);
    } finally { clearTimeout(timeout); }
  }

  scope() { return this.contextScope.getStore() ?? this.root; }
  resourceScope() { return this.scriptResources; }
  isCleanupScope(scope) {
    return Boolean(scope && scope === this.#cleanupScope && !scope.signal.aborted);
  }
  assertLive() {
    if (!this.live) throw fault('STALE_SESSION');
    this.root.assertOpen();
  }
  scopeIdentity(scope = this.scope()) {
    return Object.freeze({ installationId: this.installationId, generation: this.generation,
      siteId: scope?.siteId ?? null, requestId: scope?.requestId ?? null });
  }
  trackAdapter(input) {
    const task = Promise.resolve(input);
    this.adapterTasks.add(task);
    const done = () => this.adapterTasks.delete(task);
    task.then(done, done);
    return task;
  }
  async waitForAdapters() {
    // Check after dispatch, so completion callbacks can register their actual
    // follow-up I/O before the owner is declared idle.
    do {
      await Promise.allSettled([...this.adapterTasks]);
      await new Promise(resolve => setImmediate(resolve));
    } while (this.adapterTasks.size);
  }
  async drainAdapters() {
    let timer;
    try {
      await Promise.race([this.waitForAdapters(), new Promise((_, reject) => {
        timer = setTimeout(() => reject(fault('TIMEOUT')), this.limits.cleanupTimeoutMs);
      })]);
    } finally { clearTimeout(timer); }
  }
  runCallback(callback, receiver, args, scope = this.scope()) {
    if (!this.live && !this.isCleanupScope(scope)) return;
    return this.contextScope.run(scope ?? this.root, () => {
      try {
        const result = Reflect.apply(callback, receiver, args);
        if (result && typeof result.then === 'function')
          Promise.resolve(result).catch(error => this.callbackFailed(error, scope));
        return result;
      } catch (error) { this.callbackFailed(error, scope); }
    });
  }
  diagnose(error, scope = this.scope()) {
    const event = Object.freeze({ ...this.scopeIdentity(scope), ...describeScriptError(error) });
    try { this.onDiagnostic?.(event); } catch {}
    if (typeof error?.message === 'string') {
      const raw = { message: error.message };
      for (const key of ['name', 'stack', 'code']) if (typeof error[key] === 'string' && error[key]) raw[key] = error[key];
      try { this.onScriptError?.(Object.freeze({ ...event, message: error.message, raw })); } catch {}
    }
  }
  emitScriptDiagnostic(diagnostic, scope, message) {
    const event = Object.freeze({ ...this.scopeIdentity(scope), ...diagnostic });
    try { this.onDiagnostic?.(event); } catch {}
    if (typeof message === 'string') {
      try { this.onScriptError?.(Object.freeze({ ...event, message })); } catch {}
    }
  }
  fail(error) {
    if (!this.live || this.failure) return;
    const ready = this.activated;
    this.failure = safeError(error);
    this.ready.reject(this.failure);
    this.stop(this.failure);
    try { this.onFailure?.(this.failure, Object.freeze({ ready })); } catch {}
  }

  storageWritten(scope = this.scope()) {
    if (scope.storageReceipt) scope.storageReceipt.resolve();
  }

  scriptInfo() {
    return { name: 'Cat script', version: this.revision.version };
  }

  async readConfig() {
    const primary = this.services.endpoint().origin;
    const origins = [...new Set([primary, ...this.services.endpoints().map(value => value.origin)])];
    let rejected, malformed = false;
    for (const origin of origins) {
      for (const path of ['/full-config', '/config']) {
        const scope = new ResourceScope(this.root.signal);
        scope.requestId = ++this.nextId;
        try {
          const config = await this.read(path, {}, scope, 'GET', origin);
          const sites = configuredSites(config);
          if (Array.isArray(sites) && sites.length > 0) {
            const target = new URL(origin);
            const listener = this.services.listener(Number(target.port ||
              (target.protocol === 'https:' ? 443 : 80)));
            requireValue(listener, 'SERVICE_CLOSED');
            this.services.main = listener;
            return { config, origin };
          }
          malformed = true;
        } catch (error) {
          const failure = safeError(error);
          if (failure.code !== 'CAPABILITY_UNAVAILABLE' && failure.statusCode !== 404) rejected ??= failure;
        } finally { scope.close(); }
      }
    }
    if (rejected) throw rejected;
    throw fault(malformed ? 'SCRIPT_PROTOCOL_ERROR' : 'CAPABILITY_UNAVAILABLE');
  }

  async management(path, payload, method = 'GET', { requireWrite = false,
    origin = this.services.endpoint().origin, signal = null } = {}) {
    const scope = new ResourceScope(this.root.signal, this.limits.requestTimeoutMs);
    scope.requestId = ++this.nextId;
    if (requireWrite) scope.storageReceipt = deferred();
    const abort = () => scope.close(signal.reason instanceof Error
      ? signal.reason : fault('CANCELLED'));
    if (signal) {
      if (signal.aborted) abort();
      else signal.addEventListener('abort', abort, { once: true });
    }
    try {
      const value = await this.read(path, payload, scope, method, origin);
      if (requireWrite && successfulManagement(value)) {
        await scope.race(scope.storageReceipt.promise);
      }
      return value;
    } finally {
      try { signal?.removeEventListener('abort', abort); } catch { /* Scope close remains authoritative. */ }
      scope.close();
    }
  }

  callbackFailed(error, scope, failureScope = null) {
    if (!this.live) {
      if (this.isCleanupScope(scope)) scope.close(safeError(error));
      return;
    }
    const failure = safeError(error);
    const diagnostic = target => {
      try {
        this.onDiagnostic?.(Object.freeze({ ...this.scopeIdentity(target),
          kind: 'ScriptCallbackError', reason: 'script', code: failure.code }));
      } catch { /* Background diagnostics cannot change script state. */ }
    };
    // A finished inbound request no longer owns a failure. Do not promote its
    // callback error to the still-running read it was originally waiting on.
    const origin = failureScope ?? scope;
    if (origin?.signal?.aborted) {
      diagnostic(origin);
      return;
    }
    // An inbound script request's failure belongs to the originating request
    // when one exists, so closing it reports the callback's actual reason.
    const target = [failureScope?.failureScope, failureScope, scope?.failureScope, scope]
      .find(candidate => candidate && candidate !== this.root &&
        candidate !== this.resourceScope() && !candidate.signal?.aborted);
    if (target) {
      try { target.close(failure); } catch { /* The invocation reports its own failure. */ }
      return;
    }
    diagnostic(origin ?? this.root);
  }

  async read(path, payload, scope, method = 'POST', origin = this.services.endpoint().origin) {
    scope.assertOpen();
    const target = new URL(path, origin);
    const query = method === 'GET' || method === 'HEAD';
    if (query) {
      requireValue(payload === null || typeof payload === 'object' && !Array.isArray(payload));
      for (const [key, value] of Object.entries(payload ?? {}))
        if (value !== undefined) target.searchParams.set(key,
          value !== null && typeof value === 'object' ? stringifyJSONValue(value) : String(value));
    }
    const raw = query ? null : Buffer.from(stringifyJSONValue(payload));
    let token;
    let request, requestGuard, response;
    let task, value, failure;
    try {
      token = this.services.withScope(scope);
      task = new Promise((resolve, reject) => {
      let settled = false, stop = () => {};
      const cleanup = () => {
        for (const [target, event, listener] of [
          [request, 'error', requestFailed], [request, 'close', requestClosed],
          [response, 'data', data], [response, 'error', responseFailed],
          [response, 'end', ended], [response, 'aborted', aborted],
          [response, 'close', responseClosed],
        ]) target?.off(event, listener);
      };
      const finish = (success, value) => {
        if (settled) return;
        settled = true;
        cleanup();
        stop();
        chunks = [];
        length = 0;
        (success ? resolve : reject)(value);
      };
      const requestFailed = error => finish(false,
        scope.signal.aborted ? scope.reason : safeError(error, 'NETWORK_ERROR'));
      const requestClosed = () => {
        if (!response) finish(false, scope.signal.aborted ? scope.reason : fault('NETWORK_ERROR'));
      };
      let chunks, length;
      const data = chunk => {
        if (settled) return;
        length += chunk.length;
        chunks.push(Buffer.from(chunk));
      };
      const responseFailed = error => finish(false, safeError(error, 'NETWORK_ERROR'));
      const ended = () => {
        if (response.statusCode < 200 || response.statusCode >= 300) {
          const failure = fault('UPSTREAM_HTTP_ERROR');
          failure.statusCode = response.statusCode;
          try {
            const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
            const detail = body?.error && typeof body.error === 'object' ? body.error : body;
            const message = detail?.message ?? detail?.msg ?? detail?.err ??
              (typeof detail?.error === 'string' ? detail.error : null);
            if (typeof message === 'string')
              this.emitScriptDiagnostic(describeScriptError({
                name: detail.name, message, code: detail.code,
              }), scope, message);
          } catch { /* Only structured error fields contribute a sanitized diagnostic. */ }
          try {
            this.onDiagnostic?.(Object.freeze({ ...this.scopeIdentity(scope),
              kind: 'ScriptHTTPError', reason: 'http', statusCode: response.statusCode }));
          } catch { /* Observation cannot change the script response. */ }
          return finish(false, failure);
        }
        try {
          const text = Buffer.concat(chunks).toString('utf8');
          if (!text.trim()) finish(true, null);
          else {
            try { finish(true, parseJSONText(text)); }
            catch {
              const contentType = String(response.headers['content-type'] ?? '');
              if (!contentType || /^text\//i.test(contentType) &&
                !/(?:\/|\+)json(?:\s*;|$)/i.test(contentType)) finish(true, text);
              else finish(false, fault('INVALID_JSON'));
            }
          }
        } catch (error) { finish(false, safeError(error, 'SERVICE_ERROR')); }
      };
      const aborted = () => finish(false, fault('NETWORK_ERROR'));
      const responseClosed = () => {
        if (!response.complete)
          finish(false, scope.signal.aborted ? scope.reason : fault('NETWORK_ERROR'));
      };
      const responded = incoming => {
        if (settled) {
          try { incoming.destroy(); } catch { /* The request is already settled. */ }
          return;
        }
        response = incoming;
        chunks = [];
        length = 0;
        try {
          response.on('data', data);
          response.once('error', responseFailed);
          response.once('end', ended);
          response.once('aborted', aborted);
          response.once('close', responseClosed);
          if (scope.signal.aborted) {
            finish(false, scope.reason);
            try { response.destroy(); } catch { /* Request ownership cleanup still follows. */ }
          }
        } catch (error) {
          finish(false, safeError(error, 'NETWORK_ERROR'));
          try { response.destroy(); } catch { /* Request ownership cleanup still follows. */ }
        }
      };
      try {
        request = (target.protocol === 'https:' ? https : http).request(target, {
          ...(target.protocol === 'https:' ? { rejectUnauthorized: false } : {}),
          agent: false, method,
          headers: { 'x-meow-request-scope': token.id,
            ...(raw ? { 'content-type': 'application/json', 'content-length': raw.length } : {}) },
        }, responded);
        requestGuard = guardClientRequestErrors(request);
        if (requestGuard.failure) throw requestGuard.failure;
        request.once('error', requestFailed);
        request.once('close', requestClosed);
        stop = scope.add(() => {
          finish(false, scope.reason ?? fault('CANCELLED'));
          try { response?.destroy(); } catch {}
          try { request?.destroy(); } catch {}
        });
        if (!settled) request.end(raw);
      } catch (error) {
        finish(false, safeError(error, 'NETWORK_ERROR'));
        try { response?.destroy(); } catch {}
        try { request?.destroy(); } catch {}
        }
      });
      value = await scope.race(this.trackAdapter(task));
    } catch (error) { failure = error; }
    const failed = error => { failure ??= safeError(error, 'SERVICE_ERROR'); };
    try { response?.destroy(); } catch (error) { failed(error); }
    try { request?.destroy(); } catch (error) { failed(error); }
    if (requestGuard) {
      try { if (request?.closed) requestGuard.closed?.(); } catch (error) { failed(error); }
      if (requestGuard.failure) failed(requestGuard.failure);
      requestGuard = null;
    }
    try { token?.release(); } catch (error) { failed(error); }
    if (failure) throw failure;
    return value;
  }

  async readText(url, headers = {}, timeoutMs = 3000, signal = null) {
    const scope = new ResourceScope(this.root.signal, timeoutMs);
    const abort = () => scope.close(signal.reason instanceof Error
      ? signal.reason : fault('CANCELLED'));
    if (signal) {
      if (signal.aborted) abort();
      else signal.addEventListener('abort', abort, { once: true });
    }
    let client, clientGuard, response;
    let value, failure;
    try {
      value = await this.contextScope.run(scope, () => scope.race(new Promise((resolve, reject) => {
        const safeHeaders = Object.fromEntries(Object.entries(headers ?? {}).filter(([key, value]) =>
          typeof key === 'string' && !/[\r\n\u0000]/.test(key) &&
          !/^(?:content-length|transfer-encoding|connection)$/i.test(key) &&
          (typeof value === 'string' || Array.isArray(value) && value.every(item => typeof item === 'string'))));
        safeHeaders['accept-encoding'] = 'identity';
        const target = new URL(url);
        const chunks = [];
        let length = 0, settled = false, release = () => {};
        const cleanup = () => {
          for (const [target, event, listener] of [
            [client, 'response', responded], [client, 'error', clientFailed],
            [client, 'close', clientClosed], [response, 'data', data],
            [response, 'error', responseFailed], [response, 'aborted', aborted],
            [response, 'end', ended], [response, 'close', responseClosed],
          ]) target?.off(event, listener);
        };
        const finish = (success, value) => {
          if (settled) return;
          settled = true;
          cleanup();
          release();
          chunks.length = 0;
          length = 0;
          (success ? resolve : reject)(value);
        };
        const clientFailed = error => finish(false, safeError(error, 'NETWORK_ERROR'));
        const clientClosed = () => {
          if (!response) finish(false, scope.signal.aborted ? scope.reason : fault('NETWORK_ERROR'));
        };
        const data = chunk => {
          if (settled) return;
          length += chunk.length;
          chunks.push(Buffer.from(chunk));
        };
        const responseFailed = error => finish(false, safeError(error, 'NETWORK_ERROR'));
        const aborted = () => finish(false, fault('NETWORK_ERROR'));
        const ended = () => {
          if (response.statusCode < 200 || response.statusCode >= 300)
            finish(false, fault('UPSTREAM_HTTP_ERROR'));
          else {
            try { finish(true, Buffer.concat(chunks, length).toString('utf8')); }
            catch (error) { finish(false, safeError(error, 'SERVICE_ERROR')); }
          }
        };
        const responseClosed = () => {
          if (!response.complete) finish(false,
            scope.signal.aborted ? scope.reason : fault('NETWORK_ERROR'));
        };
        const responded = incoming => {
          if (settled) {
            try { incoming.destroy(); } catch { /* The request is already settled. */ }
            return;
          }
          response = incoming;
          try {
            response.on('data', data);
            response.once('error', responseFailed);
            response.once('aborted', aborted);
            response.once('end', ended);
            response.once('close', responseClosed);
            if (scope.signal.aborted) {
              finish(false, scope.reason);
              try { response.destroy(); } catch { /* Request ownership cleanup still follows. */ }
            }
          } catch (error) {
            finish(false, safeError(error, 'NETWORK_ERROR'));
            try { response.destroy(); } catch { /* Request ownership cleanup still follows. */ }
          }
        };
        try {
          client = (target.protocol === 'https:' ? this.services.https : this.services.http)
            .request(url, { method: 'GET', headers: safeHeaders,
              ...(target.protocol === 'https:' && isLoopbackHost(target.hostname)
                ? { rejectUnauthorized: false } : {}) });
          clientGuard = guardClientRequestErrors(client);
          if (clientGuard.failure) throw clientGuard.failure;
          client.once('response', responded);
          client.once('error', clientFailed);
          client.once('close', clientClosed);
          release = scope.add(() => {
            finish(false, scope.reason ?? fault('CANCELLED'));
            try { response?.destroy(); } catch {}
            try { client?.destroy(); } catch {}
          });
          client.end();
        } catch (error) {
          finish(false, safeError(error, 'NETWORK_ERROR'));
          try { response?.destroy(); } catch {}
          try { client?.destroy(); } catch {}
        }
      })));
    } catch (error) { failure = error; }
    const failed = error => { failure ??= safeError(error, 'SERVICE_ERROR'); };
    try { signal?.removeEventListener('abort', abort); }
    catch { /* Scope close remains authoritative. */ }
    try { scope.close(); } catch (error) { failed(error); }
    try { response?.destroy(); } catch (error) { failed(error); }
    try { client?.destroy(); } catch (error) { failed(error); }
    if (clientGuard) {
      try { if (client?.closed) clientGuard.closed?.(); } catch (error) { failed(error); }
      if (clientGuard.failure) failed(clientGuard.failure);
      clientGuard = null;
    }
    if (failure) throw failure;
    return value;
  }

  invoke(input, options = {}) {
    return this.invokeTurn(input, options);
  }
  enhanceResult(value) {
    const owned = Boolean(value && typeof value === 'object' && value[ownedExtension]);
    if (!owned) return value;
    const result = cloneJSONValue({ ...value });
    Object.defineProperty(result, ownedExtension, { value: true });
    return result;
  }
  proxyForOrigin(origin, pending = false) {
    let entry = [...this.proxyMappings.values()].find(item => item.origin === origin);
    if (!entry) {
      entry = { id: randomBytes(24).toString('hex'), origin };
      this.proxyMappings.set(entry.id, entry);
      if (pending) this.pendingProxies.add(entry.id);
    }
    return entry;
  }
  mapProxy(value, baseOrigin) {
    if (typeof value !== 'string') return value;
    const webPrefix = 'js2p://_WEB_';
    if (value.startsWith(webPrefix)) value = new URL(value.slice(webPrefix.length),
      baseOrigin ?? this.services.endpoint().origin).href;
    else if (value.startsWith('/') && !value.startsWith('//')) value = new URL(value,
      baseOrigin ?? this.services.endpoint().origin).href;
    // The worker owns the real listener table. Keep alias and HTTP(S)
    // mismatch semantics identical to direct CatSession use.
    const local = this.services.mapLocal(value);
    if (!local) return value;
    const entry = this.proxyForOrigin(local.origin, true);
    const mapped = new URL(`http://127.0.0.1:${this.aggregatePort || Number(new URL(
      this.services.endpoint().origin).port)}/proxy/${this.installationId}/${this.generation}/${entry.id}${local.pathname}${local.search}${local.hash}`);
    mapped.username = local.username; mapped.password = local.password;
    return mapped.href;
  }
  takeNewProxies() {
    const entries = [...this.pendingProxies]
      .map(id => this.proxyMappings.get(id)).filter(Boolean);
    this.pendingProxies.clear();
    return entries.map(({ id, origin }) => ({ id, origin }));
  }
  proxyEndpoints() {
    return this.services.endpoints().map(endpoint => ({
      ...endpoint, proxyId: this.proxyForOrigin(endpoint.origin).id,
    }));
  }
  ensureSiteInited(siteId, site) {
    const existing = this.initPromises.get(siteId);
    if (existing) return existing;
    const knownMethod = this.capabilities[siteId]?.methods?.init;
    const firstMethod = knownMethod ?? 'POST';
    const initTimeoutMs = Math.min(AUTO_INIT_TIMEOUT_MS, this.limits.initTimeoutMs);
    const initScope = new ResourceScope(this.root.signal, initTimeoutMs);
    const promise = (async () => {
      try {
        const requestInit = async method => {
          if (initScope.signal.aborted) return { notFound: false };
          const scope = new ResourceScope(initScope.signal);
          scope.siteId = siteId;
          scope.requestId = ++this.nextId;
          scope.settings = this.settings.value;
          scope.panShares = new Map();
          this.invocations.set(scope.requestId, { scope });
          try {
            await this.contextScope.run(scope, () =>
              this.read(site.api + '/init', {}, scope, method));
            return { notFound: false };
          } catch (error) {
            if (error?.code === 'UPSTREAM_HTTP_ERROR' && error?.statusCode === 404)
              return { notFound: true };
            return { notFound: false };
          } finally {
            try { scope.close(); }
            finally { this.invocations.delete(scope.requestId); }
          }
        };
        const first = await requestInit(firstMethod);
        if (first.notFound && !knownMethod && firstMethod === 'POST' &&
          this.live && !initScope.signal.aborted)
          await requestInit('GET');
      } finally {
        try { initScope.close(); }
        finally {
          if (this.live && !this.root.signal.aborted) this.initedSites.add(siteId);
        }
      }
    })().finally(() => {
      this.initPromises.delete(siteId);
    });
    const entry = { promise, scope: initScope };
    this.initPromises.set(siteId, entry);
    return entry;
  }
  endpointSnapshot() {
    const main = this.services.main;
    return { endpoint: this.live && main?.meowStarted && main.listening ? this.endpoint() : null,
      endpoints: this.proxyEndpoints(),
      aggregatePort: this.aggregatePort };
  }

  async invokeTurn({ siteId, operation, payload }, { signal, timeoutMs, onPhase } = {}) {
    this.assertLive();
    const site = this.sites.get(siteId);
    requireValue(site, 'CAPABILITY_UNAVAILABLE');
    requireValue(typeof operation === 'string' && /^[A-Za-z][\w-]{0,63}$/.test(operation) &&
      !['config', 'full-config', 'website'].includes(operation), 'CAPABILITY_UNAVAILABLE');
    if (signal?.aborted) throw fault('CANCELLED');
    const siteOrigin = new URL(site.api).origin;
    const settings = this.settings.value;
    const resource = operation === 'play' && payload && typeof payload === 'object'
      ? resourceOf(payload.id) : null;
    if (resource) {
      requireValue(providerEnabled(settings, resource.provider), 'CAPABILITY_UNAVAILABLE');
      requireValue(resource.installationId === this.installationId && resource.siteId === siteId,
        'PERMISSION_DENIED');
      return addExtension({ parse: 0, url: payload.id }, { resources: [{
        kind: 'pan', id: payload.id, provider: resource.provider,
        installationId: this.installationId, siteId,
      }] });
    }
    if (operation !== 'init' && !this.initedSites.has(siteId)) {
      const entry = this.ensureSiteInited(siteId, site);
      const remainingMs = Math.max(1, Math.trunc(entry.scope.deadline - Date.now()));
      onPhase?.('auto-init', { timeoutMs: remainingMs });
      await raceSignal(signal, entry.promise, 'CANCELLED');
      this.assertLive();
      if (signal?.aborted) throw fault('CANCELLED');
    }
    onPhase?.('business');
    const scope = new ResourceScope(this.root.signal, timeoutMs ?? this.limits.requestTimeoutMs);
    scope.siteId = siteId; scope.requestId = ++this.nextId;
    scope.settings = settings;
    scope.panShares = new Map();
    const abort = () => scope.close(fault('CANCELLED'));
    this.invocations.set(scope.requestId, { scope });
    let listening = false;
    try {
      if (signal?.aborted) abort();
      else if (signal) {
        signal.addEventListener('abort', abort, { once: true });
        listening = true;
      }
      if (operation === 'play' && payload && typeof payload === 'object' &&
        this.interceptor.reference(scope, payload.id)) throw fault('PAN_INTERCEPTION_UNSUPPORTED');
      const method = this.capabilities[siteId]?.methods?.[operation] ?? 'POST';
      const value = await this.contextScope.run(scope,
        () => this.read(site.api + '/' + encodeURIComponent(operation), payload, scope, method));
      scope.assertOpen();
      if (operation === 'init') this.initedSites.add(siteId);
      if (this.interceptor.hasFailure(scope.panShares)) throw fault('PAN_INTERCEPTION_UNSUPPORTED');
      const output = normalizeCatOutput(value, { settings, operation,
        shares: [...scope.panShares.values()], installationId: this.installationId, siteId,
        resolveReference: (value, label) => this.interceptor.reference(scope, value, label),
        mapUrl: value => this.mapProxy(value, siteOrigin) });
      if (operation === 'detail' && scope.panShares.size &&
        !(output?.[ownedExtension] && output[extensionKey]?.resources?.length))
        throw fault('PAN_INTERCEPTION_UNSUPPORTED');
      return output;
    } catch (error) {
      scope.assertOpen();
      if (this.interceptor.hasFailure(scope.panShares) &&
        ['UPSTREAM_HTTP_ERROR', 'SCRIPT_EXCEPTION', 'INVALID_JSON', 'SCRIPT_PROTOCOL_ERROR'].includes(error?.code))
        throw fault('PAN_INTERCEPTION_UNSUPPORTED');
      throw error;
    } finally {
      try { if (listening) signal.removeEventListener('abort', abort); }
      finally {
        try { scope.close(); }
        finally { this.invocations.delete(scope.requestId); }
      }
    }
  }

  activate() {
    this.assertLive();
    this.activated = true;
    try { this.onActivate?.(this); }
    catch { /* Lifecycle observation cannot change activation. */ }
  }
  async enhanceM3U8(value, { owned = false, signal = null } = {}) {
    try {
      const url = new URL(value.url);
      let source = url.href;
      const prefixBase = `/proxy/${this.installationId}/${this.generation}/`;
      const id = url.hostname === '127.0.0.1' &&
        Number(url.port) === this.aggregatePort &&
        url.pathname.startsWith(prefixBase) ? url.pathname.split('/')[4] : null;
      const entry = id ? this.proxyMappings.get(id) : null;
      if (entry) {
        const prefix = `${prefixBase}${id}`;
        source = fixedOriginURL(entry.origin,
          url.pathname.slice(prefix.length) || '/', url.search, url.hash).href;
      }
      const text = await this.readText(source, value.header ?? value.headers, 3000, signal);
      const variants = parseM3U8Metadata(text, source)
        .map(variant => ({ ...variant, url: this.mapProxy(variant.url) }));
      if (!variants.length) return value;
      const extension = { media: [...(Array.isArray(value._meow?.media)
        ? value._meow.media : []), { variants }] };
      return owned || value[ownedExtension] ? mergeExtension(value, extension)
        : addExtension(value, extension);
    } catch (error) {
      if (signal?.aborted || !this.live ||
          ['CANCELLED', 'TIMEOUT', 'STALE_SESSION', 'HOST_CLOSED'].includes(error?.code)) {
        throw safeError(error, signal?.aborted ? 'CANCELLED' : 'STALE_SESSION');
      }
      return value;
    }
  }
  endpointsChanged() {
    const endpoints = this.proxyEndpoints();
    const valid = new Set(endpoints.map(endpoint => endpoint.origin));
    for (const [id, entry] of this.proxyMappings)
      if (!valid.has(entry.origin)) {
        this.proxyMappings.delete(id);
        this.pendingProxies.delete(id);
      }
    try { this.onEndpointsChanged?.(this); }
    catch { /* Lifecycle observation cannot change listener state. */ }
  }
  networkEvent(event) {
    try { this.onNetwork?.(event); }
    catch { /* Network observation cannot change script networking. */ }
  }
  endpoint() { return clone(this.services.endpoint()); }
  stats() {
    return { live: this.live, timers: this.timers.size, invocations: this.invocations.size,
      pendingAdapterTasks: this.adapterTasks.size, networkRequests: this.nativeRequests.size,
      listeners: [...this.services.listeners].filter(server => server.listening).length,
      sockets: this.node.networkResources.size + this.services.connections.size,
      streams: this.node.streams.size + this.node.volume.streams.size,
      webResources: this.node.webResources.size, descriptors: this.node.volume.descriptors.size,
      memory: process.memoryUsage(),
      ...(this.cleanupError === undefined ? {} : { cleanupError: this.cleanupError }) };
  }
  stop(reason = fault('STALE_SESSION')) {
    if (this.stopping) return this.stopping;
    // Publish the stop owner before destroy/abort can synchronously reenter it.
    const stopping = deferred();
    this.stopping = stopping.promise;
    this.stopOwned(reason).then(stopping.resolve, stopping.reject);
    return this.stopping;
  }
  async stopOwned(reason) {
    let cleanupFailure;
    const failed = error => {
      const failure = safeError(error, 'SERVICE_ERROR');
      cleanupFailure ??= failure;
      this.cleanupError ??= failure.code;
    };
    const wasLive = this.live;
    this.live = false;
    this.activated = false;
    this.ready.reject(reason);
    // Start real I/O cancellation before a cooperative stop hook waits for
    // close. Keep the root/volume open until that hook has flushed its writes.
    try { this.services.beginStop(); }
    catch (error) { failed(error); }
    this.node.webPipeAbort.abort(fault('CANCELLED'));
    for (const socket of this.node.networkResources) {
      try { if (!socket.destroyed) socket.destroy(); } catch (error) { failed(error); }
    }
    if (wasLive && this.realm) {
      const scope = new ResourceScope(this.root.signal, this.limits.cleanupTimeoutMs);
      this.#cleanupScope = scope;
      try {
        await scope.race(this.contextScope.run(scope, () => this.realm.stop()));
      } catch (error) { failed(error); }
      finally {
        this.#cleanupScope = null;
        scope.close(reason);
      }
    }
    try { this.root.close(reason); }
    catch (error) { failed(error); }
    for (const request of this.nativeRequests) {
      try { if (!request.destroyed) request.destroy(); }
      catch (error) { failed(error); }
    }
    try { await this.node.close(); }
    catch (error) { failed(error); }
    try { await this.drainAdapters(); }
    catch (error) { failed(error); }
    // Terminal native callbacks can fail after node.close has already succeeded.
    // Collect their errors after physical adapter completion, without awaiting guest promises.
    if (this.node.failure) failed(this.node.failure);
    try { this.realm?.close(); }
    catch (error) { failed(error); }
    this.interceptor.close();
    this.realm = null;
    if (!this.stopNotified) {
      this.stopNotified = true;
      try { this.onStop?.(this); }
      catch (error) { failed(error); }
    }
    if (cleanupFailure) throw cleanupFailure;
  }
}

export function successfulManagement(value) {
  return value && typeof value === 'object' &&
    (Object.hasOwn(value, 'code') ? value.code === 0 || value.code === '0' : value.success === true);
}
