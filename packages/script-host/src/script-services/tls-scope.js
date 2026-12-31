import { requireValue, fault } from '../errors.js';
import { ResourceScope } from '../scope.js';
import { randomBytes } from 'node:crypto';
import { afterCloseDispatch } from '../resource-close.js';
export const tlsOptionNames = Object.freeze(['servername', 'rejectUnauthorized', 'ca', 'cert', 'key', 'pfx',
  'passphrase', 'ciphers', 'minVersion', 'maxVersion', 'ALPNProtocols', 'session',
  'checkServerIdentity', 'family', 'secureOptions', 'secureProtocol', 'ecdhCurve',
  'sigalgs', 'dhparam', 'secureContext', 'honorCipherOrder']);
export const ownerScope = Symbol('script-request-scope');
export const scopeCleanup = Symbol('script-service-scope-cleanup');
export const agentOwner = Symbol('script-agent-owner');
export const resourceOwner = Symbol('script-resource-owner');

export function tlsOptions(services, options = {}, { client = false, local = false } = {}) {
  requireValue(options.socketPath === undefined && options.fd === undefined, 'PERMISSION_DENIED');
  const selected = Object.fromEntries(tlsOptionNames.filter(key => options[key] !== undefined)
    .map(key => [key, options[key]]));
  if (client) {
    if (local) {
      selected.rejectUnauthorized = false;
      delete selected.checkServerIdentity;
    } else if (selected.rejectUnauthorized === undefined) {
      const rejectEnv = services?.session?.node?.process?.env?.NODE_TLS_REJECT_UNAUTHORIZED;
      if (rejectEnv === '0' || rejectEnv === 0) selected.rejectUnauthorized = false;
    }
  }
  return selected;

}
export function serverOptions(services, options, secure) {
  return { ...(secure ? services.tlsOptions(options) : {}),
    ...Object.fromEntries(['keepAliveTimeout', 'headersTimeout', 'requestTimeout',
      'maxHeaderSize', 'joinDuplicateHeaders', 'IncomingMessage', 'ServerResponse']
      .filter(key => options[key] !== undefined)
      .map(key => [key, options[key]])) };

}
export function createOutboundScope(services, context) {
  const origin = context?.originScope ?? context;
  const scope = new ResourceScope(services.session.root.signal);
  scope.originScope = origin;
  for (const key of ['siteId', 'requestId', 'settings', 'panShares'])
    if (origin && Object.hasOwn(origin, key)) scope[key] = origin[key];
  // A script request can outlive the inbound exchange, including a delayed
  // ClientRequest.end() or a request to another listener of this instance.
  // Keep its token and adapter signal alive after a normal response, without
  // retaining invocation-only cancellation privileges.
  if (origin && origin !== services.session.root && origin !== services.session.resourceScope?.()) {
    const ended = () => {
      if (!origin.completedResponse) scope.close(origin.reason);
    };
    origin.signal.addEventListener('abort', ended, { once: true });
    scope.add(() => origin.signal.removeEventListener('abort', ended));
    if (origin.signal.aborted) ended();
  }
  return scope;

}
export function createRequestScope(services, parent, request, response, transferScope = parent) {
  const failures = services.cleanupState;
  // RPC cancellation terminates the transport. The request's resources live
  // until that transport actually closes, not until a sibling control call
  // completes; otherwise framework queue-release handlers are skipped.
  const scope = new ResourceScope(services.session.root.signal);
  scope.ownsTransport = true;
  scope.assertOpen();
  for (const key of ['siteId', 'requestId', 'settings', 'panShares'])
    if (Object.hasOwn(transferScope, key)) scope[key] = transferScope[key];
  scope.failureScope = transferScope;
  const state = { scope };
  const close = () => {
    const ownedScope = state.scope;
    if (!ownedScope || ownedScope.signal.aborted) return;
    // Normal completion ends the inbound exchange, not the outbound work
    // the script started while serving it. An aborted exchange still cancels
    // its pending transport. ResourceScope's default reason cannot tell them
    // apart; use the actual ServerResponse completion fact.
    ownedScope.completedResponse = response.writableFinished === true;
    try { ownedScope.close(); } catch (error) { failures.error ??= error; }
  };
  // Upgraded connections have no ServerResponse; their actual transport
  // supplies the same terminal dispatch boundary.
  const completionTarget = typeof response.emit === 'function' ? response : request.socket;
  const observableCompletion = typeof completionTarget?.emit === 'function';
  const terminate = () => {
    try {
      if (!response.destroyed) {
        if (typeof response.destroy === 'function') response.destroy();
        else response.end?.();
      }
      if (!observableCompletion) close();
    } catch (error) {
      failures.error ??= error;
      scope.close(fault('SERVICE_ERROR'));
    }
  };
  const listeners = [
    { target: request, event: 'aborted', callback: terminate, attached: false },
    { target: request.socket, event: 'close', callback: terminate, attached: false },
  ];
  let active = true, parentAttached = false, detachCompleted = null;
  const cleanup = () => {
    if (!active) return;
    let failure;
    for (const listener of listeners) {
      if (!listener.attached) continue;
      listener.target?.off?.(listener.event, listener.callback);
      listener.attached = false;
    }
    if (request[ownerScope] === scope) delete request[ownerScope];
    try { detachCompleted?.(); } catch (error) { failure ??= error; }
    detachCompleted = null;
    if (parentAttached) {
      transferScope.signal.removeEventListener('abort', terminate);
      parentAttached = false;
    }
    // The response belongs to the transport scope and may still be writing.
    // Releasing the scope must not truncate a completed script response.
    if (!response.writableEnded && !response.destroyed && !scope.completedResponse) {
      try {
        if (typeof response.destroy === 'function') response.destroy();
        else response.end?.();
      } catch (error) { failure ??= error; }
    }
    state.scope = null;
    active = false;
    if (failure) {
      failures.error ??= failure;
      throw failure;
    }
  };
  try {
    Object.defineProperty(request, ownerScope, {
      configurable: true, value: scope,
    });
    scope.add(cleanup);
    scope.assertOpen();
    if (observableCompletion) detachCompleted = afterCloseDispatch(completionTarget, close);
    for (const listener of listeners) {
      listener.target?.once?.(listener.event, listener.callback);
      listener.attached = true;
    }
    if (transferScope !== services.session.root) {
      transferScope.signal.addEventListener('abort', terminate, { once: true });
      parentAttached = true;
    }
    if (transferScope.signal.aborted) terminate();
  } catch (error) {
    try { scope.close(fault('SERVICE_ERROR')); } catch {}
    if (active) try { cleanup(); } catch {}
    throw error;
  }
  return scope;

}
export function withScope(services, scope) {
  const id = randomBytes(24).toString('hex');
  scope.assertOpen?.();
  services.scopes.set(id, scope);
  let active = true;
  let detach = () => {};
  try {
    detach = scope.add(() => {
      if (!active) return;
      active = false;
      services.scopes.delete(id);
    });
    scope.assertOpen?.();
    return { id, release: () => {
      if (!active) return;
      active = false;
      let failure;
      try { detach(); } catch (error) { failure = error; }
      detach = () => {};
      try { services.scopes.delete(id); } catch (error) { failure ??= error; }
      if (failure) throw failure;
    } };
  } catch (error) {
    active = false;
    try { detach(); } catch {}
    services.scopes.delete(id);
    throw error;
  }

}
export function requestScope(services, request) { return request?.[ownerScope]; }
export function assertDirectConnection(services, host) {
  services.session.interceptor?.rejectConnection(host, services.session.scope?.());

}
