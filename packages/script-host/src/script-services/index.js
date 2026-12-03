import * as http from 'node:http';
import { deferred, fault } from '../errors.js';
import { closeResource, ignoreError } from '../resource-close.js';
import * as tls from './tls-scope.js';
import * as client from './http-client.js';
import * as registry from './server-registry.js';

export class ScriptServices {
  constructor(session) {
    this.session = session;
    this.listeners = new Set(); this.aliases = new Map(); this.probes = new Set();
    this.probePorts = new Map(); this.nextProbePort = 49152; this.scopes = new Map();
    this.connections = new Set(); this.primary = null; this.main = null; this.claimed = false;
    this.started = deferred(); this.agents = new Set(); this.requestCleanup = new Map();
    this.connectionCleanup = new Map(); this.serverCleanup = new Map();
    this.cleanupState = { error: null }; this.nextNetworkId = 0;
    this.http = this.facade(http, false);
    this.https = this.facade((awaitImportHttps), true);
  }

  async prepare() {
    this.primary = this.server(http, false);
    await new Promise((resolve, reject) => {
      let settled = false;
      const finish = (callback, value) => {
        if (settled) return;
        settled = true;
        try { this.primary.off('error', failed); } catch {}
        try { this.primary.off('close', cancelled); } catch {}
        this.prepareCancel = null; callback(value);
      };
      const failed = () => finish(reject, fault('SERVICE_ERROR'));
      const cancelled = () => finish(reject, fault('SERVICE_CLOSED'));
      this.prepareCancel = cancelled;
      this.primary.once('error', failed); this.primary.once('close', cancelled);
      try { http.Server.prototype.listen.call(this.primary, 0, finish.bind(null, resolve)); }
      catch { failed(); }
    });
    return this.primary.address().port;
  }

  beginStop() {
    if (this.stopping) return;
    this.stopping = true;
    for (const target of new Set([...(this.session?.nativeRequests ?? []), ...this.connections, ...this.agents])) {
      try { if (!target.destroyed) target.destroy(); } catch (error) { this.cleanupState.error ??= error; }
    }
  }

  async close() {
    if (this.closing) return this.closing;
    this.beginStop();
    let failure;
    try { this.prepareCancel?.(); } catch (error) { failure = error; }
    this.prepareCancel = null; this.started.reject(fault('SERVICE_CLOSED'));
    this.closing = this.closeResources(failure);
    return this.closing;
  }

  async closeResources(initialFailure) {
    let failure = initialFailure ?? this.cleanupState.error;
    const failed = error => { failure ??= error; };
    const session = this.session;
    const requests = [...(session?.nativeRequests ?? [])], connections = [...this.connections];
    const probes = [...this.probes], listeners = [...this.listeners], waits = [];
    const add = (target, stop, release, options = {}) => waits.push(closeResource(target, {
      stop, release, timeoutMs: session?.limits?.cleanupTimeoutMs ?? 3000, ...options,
    }));
    for (const request of requests) add(request, () => { if (!request.destroyed) request.destroy(); },
      () => this.requestCleanup.get(request)?.(), { closed: value => value.closed && !this.requestCleanup.has(value) });
    for (const agent of [...this.agents]) {
      let state, agentFailure;
      try { state = agent[tls.agentOwner]; } catch (error) { agentFailure ??= error; }
      try { agent.destroy(); } catch (error) { agentFailure ??= error; }
      try { state?.release?.(); } catch (error) { agentFailure ??= error; }
      this.agents.delete(agent);
      try { delete agent[tls.agentOwner]; } catch (error) { agentFailure ??= error; }
      waits.push(Promise.resolve({ error: agentFailure }));
    }
    for (const socket of connections) add(socket, () => {
      const scope = socket[tls.ownerScope];
      if (scope && !scope.signal.aborted) scope.close(fault('SERVICE_CLOSED'));
      if (!socket.destroyed) socket.destroy();
    }, () => this.connectionCleanup.get(socket)?.(), { closed: value => value.closed && !this.connectionCleanup.has(value) });
    for (const server of probes) add(server, () => server.close(ignoreError), () => this.releaseProbe(server));
    for (const server of listeners) add(server, () => {
      let error;
      try { server.closeAllConnections?.(); } catch (value) { error = value; }
      try { if (!server.meowClosing) server.close(ignoreError); } catch (value) { if (value?.code !== 'ERR_SERVER_NOT_RUNNING') error ??= value; }
      if (error) throw error;
    }, () => this.serverCleanup.get(server)?.(), { closed: () => server.meowReleased ||
      (!server.listening && !server.meowClosing && !server.meowStarted && server !== this.primary) });
    for (const result of await Promise.all(waits)) {
      if (result.error?.code === 'TIMEOUT') failure ??= fault('TIMEOUT'); else if (result.error) failed(result.error);
    }
    for (const target of new Set([...requests, ...connections])) if (target[tls.ownerScope]) {
      try { target[tls.ownerScope].close?.(fault('SERVICE_CLOSED')); } catch (error) { failed(error); }
    }
    for (const scope of new Set(this.scopes.values())) try { scope.close?.(fault('SERVICE_CLOSED')); } catch (error) { failed(error); }
    session?.nativeRequests?.clear();
    this.listeners.clear(); this.probes.clear(); this.connections.clear(); this.requestCleanup.clear();
    this.connectionCleanup.clear(); this.serverCleanup.clear(); this.scopes.clear(); this.aliases.clear();
    this.probePorts.clear(); this.main = null; this.primary = null; this.session = null;
    failure ??= this.cleanupState.error; this.cleanupState.error = null;
    if (failure) throw failure;
  }
}

for (const [name, module, names] of [
  ['tls', tls, ['tlsOptions', 'serverOptions', 'createOutboundScope', 'createRequestScope', 'withScope', 'requestScope', 'assertDirectConnection']],
  ['client', client, ['create', 'facade', 'trackRequest', 'outboundURL', 'connection']],
  ['registry', registry, ['server', 'probe', 'claimProbe', 'releaseProbe', 'listener', 'accept', 'endpoint', 'endpoints', 'mapLocal']],
]) for (const method of names) Object.defineProperty(ScriptServices.prototype, method, {
  configurable: true, writable: true, value(...args) { return module[method](this, ...args); },
});

import * as https from 'node:https';
const awaitImportHttps = https;
