import { EventEmitter } from 'node:events';
import { requireValue, fault } from '../errors.js';
import { ResourceScope } from '../scope.js';
import { afterCloseDispatch, ignoreError } from '../resource-close.js';
import { ownerScope, scopeCleanup, resourceOwner, requestScope, createRequestScope } from './tls-scope.js';
import { socketError } from './http-client.js';
import { isLoopbackHost } from '../network-boundary.js';
export class PortProbeServer extends EventEmitter {
  constructor(owner, options = {}) {
    super();
    requireValue(options && typeof options === 'object' && !Array.isArray(options), 'INVALID_ARGUMENT');
    this.owner = owner;
    this.session = new WeakRef(owner.session);
    this.listening = false;
    this.timeout = 0;
    this.port = null;
  }

  listen(...args) {
    requireValue(this.owner, 'SERVICE_CLOSED');
    requireValue(!this.scope?.signal.aborted, 'SERVICE_CLOSED');
    if (this.listening) throw socketError('ERR_SERVER_ALREADY_LISTEN');
    const options = args[0] && typeof args[0] === 'object' ? args[0] : {
      port: args[0], host: typeof args[1] === 'string' ? args[1] : undefined,
    };
    requireValue(options.path === undefined && options.fd === undefined &&
      options.handle === undefined, 'PERMISSION_DENIED');
    const requested = Number(options.port);
    requireValue(Number.isInteger(requested) && requested >= 0 && requested <= 65535,
      'INVALID_ARGUMENT');
    const callback = args.findLast(value => typeof value === 'function');
    const port = this.owner.claimProbe(this, requested);
    if (port === null) {
      queueMicrotask(() => this.emit('error', socketError('EADDRINUSE')));
      return this;
    }
    this.port = port;
    this.listening = true;
    if (callback) this.once('listening', callback);
    queueMicrotask(() => {
      if (!this.listening || this.port !== port) return;
      this.emit('listening');
    });
    return this;
  }

  close(callback) {
    requireValue(callback === undefined || typeof callback === 'function', 'INVALID_ARGUMENT');
    if (!this.listening) {
      if (typeof callback === 'function') {
        const session = this.session.deref(), scope = session?.scope();
        queueMicrotask(() => session?.runCallback(callback, undefined,
          [socketError('ERR_SERVER_NOT_RUNNING')], scope));
      }
      return this;
    }
    if (callback) this.once('close', callback);
    this.owner?.releaseProbe(this);
    this.listening = false;
    this.port = null;
    queueMicrotask(() => {
      this.emit('close');
    });
    return this;
  }

  address() {
    return this.listening
      ? { address: '127.0.0.1', family: 'IPv4', port: this.port }
      : null;
  }

  getConnections(callback) {
    requireValue(typeof callback === 'function', 'INVALID_ARGUMENT');
    const session = this.session.deref(), scope = session?.scope();
    queueMicrotask(() => session?.runCallback(callback, undefined, [null, 0], scope));
    return this;
  }

  closeAllConnections() { return this; }
  closeIdleConnections() { return this; }
  ref() { return this; }
  unref() { return this; }
  setTimeout(value, callback) {
    requireValue(Number.isFinite(Number(value)) && Number(value) >= 0, 'INVALID_ARGUMENT');
    this.timeout = Number(value);
    if (typeof callback === 'function') this.once('timeout', callback);
    return this;
  }
}

/** Physical listeners are owned by a single installation/generation. Browser pages use these origins directly; only Cat/media aggregation rewrites paths. */

export function server(services, native, secure, options = {}) {
  const creationScope = services.session.resourceScope?.() ?? services.session.scope();
  const ownerState = { owner: services, creationScope };
  let closeDispatching = false;
  creationScope.assertOpen?.();
  const Parent = native.Server;
  class ManagedServer extends Parent {
    emit(event, ...args) {
      if (event === 'close') {
        closeDispatching = true;
        try { return super.emit(event, ...args); }
        finally { closeDispatching = false; closed(); }
      }
      const owner = ownerState.owner;
      if (!owner) {
        if (event === 'request' || ['upgrade', 'connect'].includes(event)) {
          try { args[1]?.destroy?.(); } catch {}
          return true;
        }
        return super.emit(event, ...args);
      }
      if (event === 'request' && !owner.accept(args[0], args[1], this, secure)) return true;
      if (['upgrade', 'connect'].includes(event) && !owner.accept(args[0], {
        writeHead: status => args[1].write(`HTTP/1.1 ${status} Forbidden\r\nContent-Length: 0\r\n\r\n`),
        end: () => args[1].destroy(),
      }, this, secure)) return true;
      if (event === 'request') {
        const scope = owner.requestScope(args[0]);
        owner.session.node?.observeEmitter(args[0]);
        owner.session.node?.observeEmitter(args[1]);
        return owner.session.contextScope.run(scope, () => super.emit(event, ...args));
      }
      return super.emit(event, ...args);
    }
    close(...args) {
      const closing = this.meowClosing;
      this.meowClosing = true;
      try { return super.close(...args); }
      catch (error) { this.meowClosing = closing; throw error; }
    }
    listen(...args) {
      const owner = ownerState.owner;
      const creationScope = ownerState.creationScope;
      requireValue(owner && !owner.stopping, 'SERVICE_CLOSED');
      requireValue(creationScope && !this.meowReleased &&
        !creationScope.signal?.aborted, 'SERVICE_CLOSED');
      if (args[0] && typeof args[0] === 'object')
        requireValue(args[0].path === undefined && args[0].fd === undefined &&
          args[0].handle === undefined, 'PERMISSION_DENIED');
      let port = typeof args[0] === 'object' ? args[0]?.port : args[0];
      requireValue(Number.isInteger(Number(port)) && Number(port) >= 0 &&
        Number(port) <= 65535, 'PERMISSION_DENIED');
      port = Number(port);
      const previous = port === 0 ? null : owner.aliases.get(port);
      requireValue((!previous || previous === this) && !owner.probePorts.has(port),
        'SERVICE_EXISTS');
      owner.main ??= this;
      if (port !== 0) owner.aliases.set(port, this);
      const callback = args.findLast(value => typeof value === 'function');
      if (this === owner.primary && this.listening) {
        requireValue(!this.meowStarted, 'SERVICE_EXISTS');
        this.meowStarted = true;
        if (callback) this.once('listening', callback);
        queueMicrotask(() => {
          this.emit('listening');
          if (this === owner.main) owner.started.resolve();
          owner.session?.endpointsChanged?.();
        });
        return this;
      }
      this.meowStarted = true;
      try {
        if (callback) this.once('listening', callback);
        return Parent.prototype.listen.call(this, 0, () => {
          if (this === owner.main) owner.started.resolve();
          owner.session?.endpointsChanged?.();
        });
      } catch (error) {
        if (callback) this.removeListener('listening', callback);
        this.meowStarted = false;
        if (port !== 0 && owner.aliases.get(port) === this) owner.aliases.delete(port);
        if (owner.main === this) owner.main = null;
        throw error;
      }
    }
  }
  const server = new ManagedServer(services.serverOptions(options, secure));
  server.meowSecure = secure;
  server.meowReleased = false;
  server.meowClosing = false;
  try {
    Object.defineProperty(server, resourceOwner, {
      configurable: true, value: services,
    });
    services.listeners.add(server);
  } catch (error) {
    services.listeners.delete(server);
    try { delete server[resourceOwner]; } catch {}
    try { server.closeAllConnections?.(); } catch {}
    try { server.close?.(); } catch {}
    throw error;
  }
  const connected = socket => {
    const owner = ownerState.owner;
    const session = owner?.session;
    if (!session?.root || session.root.signal.aborted || owner.stopping) {
      try { socket.destroy(); } catch {}
      return;
    }
    const scope = new ResourceScope(session.root.signal);
    const connections = owner.connections;
    const cleanups = owner.connectionCleanup;
    const failures = owner.cleanupState;
    connections.add(socket);
    const state = { active: true, detach: () => {}, detachClosed: null, scope };
    const close = () => {
      if (!state.active) return;
      state.active = false;
      const ownedScope = state.scope;
      state.scope = null;
      const detach = state.detach;
      state.detach = null;
      const detachClosed = state.detachClosed;
      state.detachClosed = null;
      try { detachClosed?.(); } catch (error) { failures.error ??= error; }
      socket.off('error', ignoreError);
      try { detach?.(); } catch (error) { failures.error ??= error; }
      delete socket[ownerScope];
      delete socket[resourceOwner];
      connections.delete(socket);
      cleanups.delete(socket);
      if (!ownedScope.signal.aborted) {
        try { ownedScope.close(fault('SERVICE_CLOSED')); }
        catch (error) { failures.error ??= error; }
      }
    };
    cleanups.set(socket, close);
    try {
      socket.on('error', ignoreError);
      state.detachClosed = afterCloseDispatch(socket, close);
      Object.defineProperty(socket, ownerScope, {
        configurable: true, value: scope,
      });
      Object.defineProperty(socket, resourceOwner, {
        configurable: true, value: services,
      });
      state.detach = scope.add(() => {
        if (!socket.destroyed) socket.destroy();
      });
      session.node?.observeEmitter(socket);
      if (socket.closed) close();
    } catch (error) {
      try { if (!socket.destroyed) socket.destroy(); } catch {}
      try { close(); } catch {}
      ownerState.owner?.session?.diagnose?.(error);
    }
  };
  const failed = error => {
    ownerState.owner?.session?.diagnose?.(error);
  };
  const secured = socket => ownerState.owner?.session.node?.observeEmitter(socket);
  let released = false;
  const closed = () => {
    // Reentrant cleanup cannot retire ownership during terminal dispatch.
    if (released || closeDispatching) return;
    released = true;
    const owner = ownerState.owner;
    ownerState.owner = null;
    ownerState.creationScope = null;
    server.meowReleased = true;
    for (const [event, listener] of [
      ['connection', connected], ['secureConnection', secured], ['error', failed],
    ]) server.off(event, listener);
    try { server[scopeCleanup]?.(); } catch (error) { if (owner) owner.cleanupState.error ??= error; }
    server[scopeCleanup] = null;
    owner?.listeners.delete(server);
    if (owner) {
      for (const [port, target] of owner.aliases) if (target === server) owner.aliases.delete(port);
      if (owner.main === server) owner.main = null;
      owner.serverCleanup.delete(server);
    }
    server.removeAllListeners?.();
    delete server[resourceOwner];
    owner?.session?.endpointsChanged?.();
  };
  services.serverCleanup.set(server, closed);
  try {
    server.on('connection', connected);
    if (secure) server.on('secureConnection', secured);
    server.on('error', failed);
    if (creationScope !== services.session.root) {
      const detach = creationScope.add(() => {
        if (server.listening || server.meowStarted || server === services.primary) {
          try { server.closeAllConnections?.(); } catch {}
          try { if (!server.meowClosing) server.close(); } catch {}
        } else if (!server.meowClosing) services.serverCleanup.get(server)?.();
      });
      if (!released) server[scopeCleanup] = detach;
      else detach();
      creationScope.assertOpen?.();
    }
  } catch (error) {
    closed();
    throw error;
  }
  return server;

}
export function probe(services, ...args) {
  requireValue(!services.stopping, 'SERVICE_CLOSED');
  const listener = args.find(value => typeof value === 'function');
  const options = args.find(value => value && typeof value === 'object') ?? {};
  const server = new PortProbeServer(services, options);
  services.session.node?.observeEmitter(server);
  if (listener) server.on('connection', listener);
  const scope = services.session.resourceScope?.() ?? services.session.scope();
  scope.assertOpen?.();
  try {
    Object.defineProperty(server, resourceOwner, {
      configurable: true, value: services,
    });
    server.scope = scope;
    if (scope !== services.session.root) {
      scope.add(() => {
        if (server.listening) server.close();
        else services.releaseProbe(server);
      });
      scope.assertOpen?.();
    }
    return server;
  } catch (error) {
    services.releaseProbe(server);
    try { server.removeAllListeners(); } catch {}
    throw error;
  }

}
export function claimProbe(services, server, requested) {
  requireValue(!services.stopping, 'SERVICE_CLOSED');
  const claimed = port => services.aliases.has(port) || services.probePorts.has(port) ||
    [...services.listeners].some(listener => listener.listening &&
      listener.address?.()?.port === port);
  let port = requested;
  if (port === 0) {
    const first = services.nextProbePort;
    do {
      const candidate = services.nextProbePort++;
      if (services.nextProbePort > 65535) services.nextProbePort = 49152;
      if (!claimed(candidate)) {
        port = candidate;
        break;
      }
    } while (services.nextProbePort !== first);
    requireValue(port !== 0, 'RESOURCE_LIMIT');
  }
  if (claimed(port)) return null;
  try {
    services.probePorts.set(port, server);
    services.probes.add(server);
  } catch (error) {
    services.probePorts.delete(port);
    services.probes.delete(server);
    throw error;
  }
  return port;

}
export function releaseProbe(services, server) {
  services.probes.delete(server);
  for (const [port, target] of services.probePorts)
    if (target === server) services.probePorts.delete(port);
  try { delete server[resourceOwner]; } catch {
    try { server[resourceOwner] = null; } catch {}
  }
  server.owner = null;
  server.scope = null;

}
export function listener(services, port) {
  const target = [...services.listeners].find(server => server.meowStarted && server.listening &&
    server.address?.()?.port === Number(port)) ?? services.aliases.get(Number(port));
  return target?.meowStarted && target.listening ? target : null;

}
export function accept(services, request, response) {
  const session = services.session;
  if (!session || services.stopping) {
    response.writeHead(410, { 'content-length': '0' });
    response.end();
    return false;
  }
  const scopeToken = request.headers['x-meow-request-scope'];
  let parent = session.root;
  if (scopeToken !== undefined) {
    parent = services.scopes.get(scopeToken);
    if (!parent || parent.signal.aborted) {
      response.writeHead(410, { 'content-length': '0' }); response.end(); return false;
    }
  }
  services.createRequestScope(parent, request, response, parent);
  delete request.headers['x-meow-request-scope'];
  const raw = request.rawHeaders;
  if (raw) for (let index = raw.length - 2; index >= 0; index -= 2)
    if (raw[index].toLowerCase() === 'x-meow-request-scope') raw.splice(index, 2);
  return true;

}
export function endpoint(services) {
  requireValue(services.session?.live && services.main?.meowStarted && services.main.listening, 'SERVICE_CLOSED');
  const origin = `${services.main.meowSecure ? 'https' : 'http'}://127.0.0.1:${services.main.address().port}`;
  return { origin, managementUrl: `${origin}/website` };

}
export function endpoints(services) {
  return [...services.listeners].filter(server => server.meowStarted && server.listening).map(server => {
    const origin = `${server.meowSecure ? 'https' : 'http'}://127.0.0.1:${server.address().port}`;
    return { origin, requestedPorts: [...services.aliases].filter(([, target]) => target === server).map(([port]) => port),
      managementUrl: `${origin}/website` };
  });

}
export function mapLocal(services, value) {
  let url;
  try { url = new URL(value); } catch { return null; }
  if (!['http:', 'https:'].includes(url.protocol) || !isLoopbackHost(url.hostname)) return null;
  const server = services.listener(Number(url.port || (url.protocol === 'https:' ? 443 : 80)));
  if (!server) return null;
  requireValue(server.meowSecure === (url.protocol === 'https:'), 'UNMAPPED_LOCAL_URL');
  url.hostname = '127.0.0.1'; url.port = String(server.address().port);
  return url;

}
