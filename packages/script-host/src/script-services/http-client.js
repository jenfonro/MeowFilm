import * as http from 'node:http';
import * as https from 'node:https';
import * as dns from 'node:dns';
import * as runtimeTransport from '@meowfilm/runtime-bridge/transport';
import { requireValue } from '../errors.js';
import { afterCloseDispatch, ignoreError } from '../resource-close.js';
import { isLoopbackHost } from '../network-boundary.js';
import { tlsOptionNames, agentOwner, resourceOwner } from './tls-scope.js';
const httpRequestOptionNames = Object.freeze(['protocol', 'hostname', 'host', 'port', 'path',
  'method', 'headers', 'auth', 'timeout', 'agent', 'socketPath', 'fd', 'createConnection', 'lookup',
  ...tlsOptionNames]);
const requestHost = host => String(host).includes(':') && !String(host).startsWith('[') ? `[${host}]` : host;
const connectHost = host => typeof host === 'string' && host.startsWith('[') && host.endsWith(']')
  ? host.slice(1, -1) : host;
function localHeaders(input, scope) {
  const entries = [];
  if (Array.isArray(input)) {
    for (let index = 0; index + 1 < input.length; index += 2) entries.push([input[index], input[index + 1]]);
  } else entries.push(...Object.entries(input ?? {}));
  const headers = Object.fromEntries(entries.filter(([key]) => String(key).toLowerCase() !== 'x-meow-request-scope'));
  headers['x-meow-request-scope'] = scope;
  return headers;
}

export const socketError = code => Object.assign(new Error(code), { code });

function createProtectedLookup(port) {
  return (hostname, options, callback) => {
    if (typeof options === 'function') { callback = options; options = {}; }
    dns.lookup(hostname, options, (error, address, family) => {
      if (error) { callback(error); return; }
      if (Array.isArray(address)) {
        for (const entry of address) {
          if (runtimeTransport.isProtectedSelfAddress(entry.address, port)) {
            callback(socketError('PERMISSION_DENIED'));
            return;
          }
        }
        callback(null, address);
        return;
      }
      if (runtimeTransport.isProtectedSelfAddress(address, port)) {
        callback(socketError('PERMISSION_DENIED'));
        return;
      }
      callback(null, address, family);
    });
  };
}

export function projectHttpRequestOptions(value, managedAgent = agent => agent === false) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return value;
  const fields = managedAgent(value.agent) ? httpRequestOptionNames.filter(key => key !== 'createConnection') : httpRequestOptionNames;
  return Object.fromEntries(fields.filter(key => Object.prototype.propertyIsEnumerable.call(value, key)).map(key => [key, value[key]]));
}

export function create(services, native, secure, ...args) {
  requireValue(!services.stopping, 'SERVICE_CLOSED');
  const handler = args.find(value => typeof value === 'function');
  const options = args.find(value => value && typeof value === 'object') ?? {};
  const server = !secure && !services.claimed ? services.primary : services.server(native, secure, options);
  requireValue(server, 'SERVICE_CLOSED');
  if (!secure && server === services.primary) services.claimed = true;
  if (server === services.primary) {
    const selected = services.serverOptions(options, secure);
    for (const key of ['keepAliveTimeout', 'headersTimeout', 'requestTimeout'])
      if (selected[key] !== undefined) server[key] = selected[key];
  }
  services.session.node?.observeEmitter(server);
  if (handler) server.on('request', handler);
  return server;

}
export function facade(services, native, secure) {
  const create = (...args) => services.create(native, secure, ...args);
  const owner = services;
  function Agent(options = {}) {
    // Native Agent.createConnection never escapes. Its sockets are routed
    // through the exact same connection validation as net/tls.
    const scope = owner.session.resourceScope?.() ?? owner.session.root;
    scope?.assertOpen?.();
    const agentTls = secure ? owner.tlsOptions(options, { client: true }) : {};
    const agent = new native.Agent({ ...agentTls,
      ...Object.fromEntries(['keepAlive', 'keepAliveMsecs', 'maxSockets', 'maxFreeSockets',
        'maxTotalSockets', 'scheduling', 'timeout'].filter(key => options[key] !== undefined)
        .map(key => [key, options[key]])) });
    const connect = agent.createConnection;
    agent.createConnection = function(options, callback) {
      requireValue(options.socketPath === undefined && options.fd === undefined &&
        !options.path && !options.socket && !options.lookup && !options.createConnection,
      'PERMISSION_DENIED');
      const mapped = owner.connection(options, secure);
      const effectivePort = Number(mapped.port || (secure ? 443 : 80));
      if (!mapped.meowLocal) {
        const probeUrl = `${secure ? 'https:' : 'http:'}//${requestHost(mapped.host)}:${effectivePort}/`;
        requireValue(!runtimeTransport.isProtectedSelfUrl(probeUrl), 'PERMISSION_DENIED');
      }
      const clean = { ...options, host: mapped.host, port: mapped.port,
        ...(!mapped.meowLocal ? { lookup: createProtectedLookup(effectivePort) } : {}),
        ...(secure ? owner.tlsOptions({ ...agentTls, ...options },
          { client: true, local: Boolean(mapped.meowLocal) }) : {}) };
      const socket = connect.call(this, clean, secure ? callback : undefined);
      owner.session.node?.ownNetwork(socket, options.host ?? options.hostname ?? 'localhost');
      if (!secure && typeof callback === 'function') socket.once('connect', callback);
      return socket;
    };
    const destroy = agent.destroy.bind(agent);
    const state = { owner, detach: null, released: false, release: null };
    const releaseOwnership = () => {
      if (state.released) return;
      state.released = true;
      const current = state.owner, detach = state.detach;
      state.owner = null;
      state.detach = null;
      detach?.();
      current?.agents.delete(agent);
      delete agent[agentOwner];
      Object.defineProperty(agent, 'destroy', {
        configurable: true, writable: true, value: destroy,
      });
    };
    state.release = releaseOwnership;
    let tracked = false;
    try {
      Object.defineProperty(agent, 'destroy', {
        configurable: true,
        value(...input) {
          const result = destroy(...input);
          releaseOwnership();
          return result;
        },
      });
      owner.agents.add(agent);
      tracked = true;
      Object.defineProperty(agent, agentOwner, {
        configurable: true, value: state,
      });
      if (scope && scope !== owner.session.root && typeof scope.add === 'function') {
        state.detach = scope.add(() => agent.destroy());
        scope.assertOpen?.();
      }
      return agent;
    } catch (error) {
      try { destroy(); } catch {}
      if (tracked) {
        try { releaseOwnership(); } catch {}
      } else {
        state.owner = null;
        state.detach = null;
        try {
          Object.defineProperty(agent, 'destroy', {
            configurable: true, writable: true, value: destroy,
          });
        } catch {}
      }
      throw error;
    }
  }
  const agent = new Agent({ keepAlive: true });
  const request = (...args) => {
    const callback = args.findLast(value => typeof value === 'function');
    let options;
    if (typeof args[0] === 'string' || args[0] instanceof URL) {
      const url = new URL(args[0]);
      options = { protocol: url.protocol, hostname: url.hostname, port: url.port,
        path: url.pathname + url.search,
        ...(url.username || url.password ? { auth: `${decodeURIComponent(url.username)}:${decodeURIComponent(url.password)}` } : {}),
        ...(typeof args[1] === 'object' ? args[1] : {}) };
    } else options = projectHttpRequestOptions(args[0],
      value => value === false || services.agents.has(value)) ?? {};
    // As in Node, an explicit Agent (including agent:false's one-shot Agent)
    // owns connection creation. Its unused per-request callback is metadata,
    // not permission to replace the controlled transport.
    if (options.agent === false || services.agents.has(options.agent))
      options = projectHttpRequestOptions(options, () => true);
    requireValue(options.socketPath === undefined && options.fd === undefined &&
      !options.createConnection && !options.lookup, 'PERMISSION_DENIED');
    options.protocol ??= secure ? 'https:' : 'http:';
    if (options.protocol !== (secure ? 'https:' : 'http:')) {
      const error = Object.assign(new TypeError('Invalid request protocol'), { code: 'ERR_INVALID_PROTOCOL' });
      services.session.emitScriptDiagnostic?.({
        kind: error.name, reason: 'host', code: error.code,
      }, services.session.scope());
      throw error;
    }
    options.hostname ??= options.host ?? 'localhost';
    options.port = Number(options.port || (options.protocol === 'https:' ? 443 : 80));
    const rawPath = options.path === undefined || options.path === null || options.path === ''
      ? '/' : String(options.path);
    options.path = rawPath.startsWith('/') ? rawPath : '/' + rawPath;
    requireValue(typeof options.hostname === 'string' && Number.isInteger(options.port) &&
      options.port > 0 && options.port <= 65535 &&
      !/[\r\n\u0000]/.test(options.path), 'INVALID_ARGUMENT');
    // Keep attribution and pending-transport cancellation separate from the
    // session ownership of script-created handles and connection pools.
    const context = services.session.scope();
    requireValue(!services.stopping, 'SERVICE_CLOSED');
    services.session.resourceScope().assertOpen();
    const requested = new URL(`${options.protocol}//${requestHost(options.hostname)}:${options.port}${options.path ?? '/'}`);
    const loopback = isLoopbackHost(requested.hostname);
    const local = loopback && Boolean(services.listener(options.port));
    if (local) {
      const target = services.listener(options.port);
      requireValue(target && target.meowSecure === (requested.protocol === 'https:'), 'UNMAPPED_LOCAL_URL');
      options.hostname = '127.0.0.1'; options.host = '127.0.0.1'; options.port = target.address().port;
    } else {
      requireValue(!runtimeTransport.isProtectedSelfUrl(requested.href), 'PERMISSION_DENIED');
      if (loopback) {
        options.hostname = connectHost(options.hostname);
        if (options.host !== undefined) options.host = connectHost(options.host);
      }
    }
    const selectedAgent = options.agent === undefined ? agent : options.agent;
    requireValue(selectedAgent === false || services.agents.has(selectedAgent), 'PERMISSION_DENIED');
    const outbound = services.createOutboundScope(context);
    let scopeToken;
    try {
      scopeToken = local ? services.withScope(outbound) : null;
      if (local) options.headers = localHeaders(options.headers, scopeToken.id);
      const clean = { ...(secure ? services.tlsOptions(options, { client: true, local }) : {}),
        protocol: options.protocol,
        hostname: options.hostname, port: options.port, path: options.path, method: options.method,
        headers: options.headers, auth: options.auth, timeout: options.timeout, agent: selectedAgent,
        ...(!local && selectedAgent === false ? { lookup: createProtectedLookup(options.port) } : {}),
      };
      const intercepted = !loopback && services.session.interceptor?.request(requested, clean, outbound);
      if (intercepted) {
        return services.trackRequest(intercepted, outbound, callback);
      }
      return services.trackRequest((clean.protocol === 'https:' ? https : http).request(clean), outbound, callback, scopeToken);
    }
    catch (error) { scopeToken?.release(); outbound.close(); throw error; }
  };
  const Server = function(...args) { return create(...args); };
  Server.prototype = native.Server.prototype;
  Agent.prototype = native.Agent.prototype;
  return { ...Object.fromEntries(['METHODS', 'STATUS_CODES']
    .filter(key => key in native).map(key => [key, native[key]])),
    Server, createServer: create, IncomingMessage: http.IncomingMessage,
    ServerResponse: http.ServerResponse, OutgoingMessage: http.OutgoingMessage,
    Agent, request, get: (...args) => {
      const client = request(...args);
      try { client.end(); } catch (error) { client.destroy(); throw error; }
      return client;
    },
    globalAgent: agent,
  };

}
export function trackRequest(services, client, context, callback, scopeToken) {
  const requests = services.session.nativeRequests;
  const cleanups = services.requestCleanup;
  const failures = services.cleanupState;
  const networkId = ++services.nextNetworkId;
  const state = {
    active: true, detach: () => {}, detachClosed: null, owner: services, context, callback, scopeToken,
  };
  const release = () => {
    if (!state.active) return;
    state.active = false;
    try { state.detachClosed?.(); } catch (error) { failures.error ??= error; }
    state.detachClosed = null;
    for (const [event, listener] of [
      ['response', responded], ['socket', connected],
      ['error', failed], ['error', ignoreError],
    ]) client.off?.(event, listener);
    const detach = state.detach;
    const token = state.scopeToken;
    const context = state.context;
    state.detach = null;
    state.scopeToken = null;
    state.owner = null;
    state.context = null;
    state.callback = null;
    try { detach?.(); } catch (error) { failures.error ??= error; }
    try { token?.release(); } catch (error) { failures.error ??= error; }
    try { context?.close(); } catch (error) { failures.error ??= error; }
    requests.delete(client);
    cleanups.delete(client);
    delete client[resourceOwner];
  };
  const responded = response => {
    const session = state.owner?.session;
    if (!session?.live) {
      try { response.destroy?.(); } catch {}
      return;
    }
    session.node?.observeEmitter(response);
    session.networkEvent?.({
      phase: 'response', networkId, statusCode: response.statusCode,
      scope: session.scopeIdentity(state.context),
    });
    if (state.callback) session.runCallback(state.callback, client, [response],
      state.context?.originScope ?? state.context);
  };
  const failed = error => {
    const session = state.owner?.session;
    if (!session) return;
    session.networkEvent?.({
      phase: 'error', networkId,
      code: error.code === 'ETIMEDOUT' ? 'TIMEOUT' : 'NETWORK_ERROR',
      scope: session.scopeIdentity(state.context),
    });
  };
  const connected = socket => state.owner?.session.node?.observeEmitter(socket);
  requests.add(client);
  cleanups.set(client, release);
  try {
    client.on('error', ignoreError);
    state.detachClosed = afterCloseDispatch(client, release);
    Object.defineProperty(client, resourceOwner, {
      configurable: true, value: services,
    });
    services.session.networkEvent?.({
      phase: 'request', networkId, scope: services.session.scopeIdentity(context),
    });
    client.once('response', responded);
    client.once('error', failed);
    client.once('socket', connected);
    if (client.socket) connected(client.socket);
    state.detach = context.add(() => { if (!client.destroyed) client.destroy(); });
    context.assertOpen?.();
    if (client.closed) release();
    services.session.node?.observeEmitter(client);
  } catch (error) {
    try { client.off?.('response', responded); } catch {}
    try { client.off?.('error', failed); } catch {}
    try { client.off?.('socket', connected); } catch {}
    try { if (!client.destroyed) client.destroy(); } catch {}
    try { release(); } catch {}
    try {
      if (!client.closed) client.on?.('error', ignoreError);
    } catch {}
    throw error;
  }
  return client;

}
export function outboundURL(services, input) {
  requireValue(!services.stopping, 'SERVICE_CLOSED');
  const target = new URL(input);
  requireValue(['http:', 'https:'].includes(target.protocol), 'INVALID_ARGUMENT');
  services.assertDirectConnection(target.hostname);
  if (isLoopbackHost(target.hostname)) {
    const mapped = services.mapLocal(target.href);
    if (mapped) return mapped;
  }
  return target;

}
export function connection(services, options, secure = false) {
  requireValue(!services.stopping, 'SERVICE_CLOSED');
  const host = options.host ?? options.hostname ?? 'localhost';
  requireValue(typeof host === 'string' && !/[\\/\u0000]/.test(host), 'PERMISSION_DENIED');
  services.assertDirectConnection(host);
  if (!isLoopbackHost(host)) {
    return { ...options, host };
  }
  const listener = services.listener(options.port);
  if (!listener) return { ...options, host: connectHost(host) };
  requireValue(listener.meowSecure === secure, 'UNMAPPED_LOCAL_URL');
  return { ...options, host: '127.0.0.1', port: listener.address().port, meowLocal: true };

}
