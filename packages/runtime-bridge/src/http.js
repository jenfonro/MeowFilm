import http from 'node:http';
import { randomUUID, timingSafeEqual } from 'node:crypto';
import { Readable, Writable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { BridgeError, HTTP_PROTOCOL } from './errors.js';
import { decodeJSONValue } from './json.js';
import { stringifyJSONValue } from './json-value.js';
import { MAX_REQUEST_BODY_BYTES } from './transport.js';

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$(?![\s\S])/i;
const streamHeaderNames = new Set(['content-type', 'content-length', 'cache-control', 'etag', 'last-modified']);
const invalid = () => { throw new BridgeError('INVALID_REQUEST'); };
const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);

export function validateSession({ sessionId }) {
  if (typeof sessionId !== 'string' || !uuid.test(sessionId)) invalid();
}
function envelope(value, contract) {
  if (!object(value) || typeof value.ok !== 'boolean' || value.contract !== contract) throw new BridgeError('INVALID_RESPONSE');
  if (value.ok) {
    if (!Object.hasOwn(value, 'value')) throw new BridgeError('INVALID_RESPONSE');
  } else if (typeof value.code !== 'string' || !value.code) {
    throw new BridgeError('INVALID_RESPONSE');
  }
  return value;
}
const failed = code => ({ ok: false, contract: HTTP_PROTOCOL, code });

function streamHeaders(reply) {
  if (!object(reply) ||
      !['status', 'headers', 'body', 'dispose'].every(name => Object.hasOwn(reply, name)) ||
      reply.status !== 200 || !object(reply.headers) ||
      !(reply.body instanceof Readable) || reply.body.destroyed || reply.body.readableEnded ||
      typeof reply.dispose !== 'function') throw new BridgeError('INVALID_RESPONSE');
  if (reply.body.readableEmitClose === false) throw new BridgeError('INVALID_RESPONSE');
  const headers = {};
  for (const [name, value] of Object.entries(reply.headers)) {
    const lower = name.toLowerCase();
    if (!streamHeaderNames.has(lower) || Object.hasOwn(headers, lower) ||
        !(typeof value === 'string' || lower === 'content-length' && Number.isSafeInteger(value) && value >= 0) ||
        lower === 'content-length' && (!/^[0-9]+$(?![\s\S])/.test(String(value)) ||
          !Number.isSafeInteger(Number(value)))) {
      throw new BridgeError('INVALID_RESPONSE');
    }
    http.validateHeaderValue(lower, value);
    headers[lower] = String(value);
  }
  if (!headers['content-type']?.trim()) throw new BridgeError('INVALID_RESPONSE');
  return headers;
}

async function streamResponse(reply, response, { signal, requestId, contract, onCleanupFailure }, send) {
  const dispose = reply?.dispose;
  const body = reply?.body instanceof Readable ? reply.body : undefined;
  const closed = body && (body.closed ? Promise.resolve() : new Promise(resolve => body.once('close', resolve)));
  let disposal;
  const release = () => disposal ??= (async () => {
    body?.destroy();
    const results = await Promise.allSettled([closed,
      Promise.resolve().then(() => typeof dispose === 'function' ? dispose.call(reply) : undefined)]);
    if (results[1].status === 'rejected') {
      onCleanupFailure();
      throw new BridgeError('INVALID_RESPONSE');
    }
  })();
  const releaseInBackground = () => { void release().catch(() => {}); };
  body?.once('end', releaseInBackground);
  body?.once('error', releaseInBackground);
  try {
    signal.addEventListener('abort', releaseInBackground, { once: true });
    if (signal.aborted) return;
    if (reply?.ok === false) {
      envelope(reply, contract);
      send(502, reply);
      return;
    }
    const headers = streamHeaders(reply);
    const start = () => {
      if (signal.aborted || response.destroyed) throw new BridgeError('CANCELLED');
      if (!response.headersSent) {
        response.strictContentLength = Object.hasOwn(headers, 'content-length');
        response.writeHead(200, { ...headers, 'x-meow-request-id': requestId });
      }
    };
    if (headers['content-type'].toLowerCase().startsWith('text/event-stream')) {
      start();
      response.flushHeaders();
      // Let clients admit an idle subscription even when no newer snapshot exists.
      response.write(':\n\n');
    }
    // The sink keeps pre-header source failures available for a JSON error.
    // ServerResponse write callbacks retain real downstream backpressure.
    const destination = new Writable({
      highWaterMark: response.writableHighWaterMark,
      write(chunk, encoding, done) {
        try { start(); response.write(chunk, encoding, done); }
        catch (error) { done(error); }
      },
      final(done) {
        let settled = false;
        const complete = error => { if (!settled) { settled = true; done(error); } };
        // end() may queue its callback before throwing a content-length error.
        try { start(); response.end(complete); }
        catch (error) { complete(error); }
      },
    });
    await pipeline(body, destination, { signal });
  } catch (error) {
    if (response.headersSent) response.destroy();
    throw error;
  } finally {
    try { await release(); }
    finally {
      signal.removeEventListener('abort', releaseInBackground);
      body?.off('end', releaseInBackground);
      body?.off('error', releaseInBackground);
    }
  }
}

function readBody(stream, { signal, maximum = MAX_REQUEST_BODY_BYTES } = {}) {
  return new Promise((resolve, reject) => {
    let chunks = [], length = 0, settled = false;
    function finish(error) {
      if (settled) return;
      settled = true;
      stream.removeListener('data', data);
      stream.removeListener('end', end);
      stream.removeListener('error', errorEvent);
      stream.removeListener('aborted', aborted);
      signal?.removeEventListener('abort', aborted);
      if (error) { chunks = []; stream.resume(); reject(error); }
      else { const bytes = Buffer.concat(chunks, length); chunks = []; resolve(bytes); }
    }
    const data = bytes => {
      length += bytes.length;
      if (length > maximum) { finish(new BridgeError('PAYLOAD_TOO_LARGE')); return; }
      chunks.push(bytes);
    };
    const end = () => finish();
    const aborted = () => finish(new BridgeError('CANCELLED'));
    const errorEvent = () => finish(new BridgeError('CLOSED'));
    stream.on('data', data);
    stream.once('end', end);
    stream.once('error', errorEvent);
    stream.once('aborted', aborted);
    signal?.addEventListener('abort', aborted, { once: true });
    if (signal?.aborted) aborted();
  });
}

/** One session listener. Handlers remain owned until they really settle. */
export function createHttpServer({ sessionId = randomUUID(), sessionToken, resolve: resolveRoute, onClose } = {}) {
  validateSession({ sessionId });
  if (sessionToken !== undefined && (typeof sessionToken !== 'string' || !sessionToken)) invalid();
  if (typeof resolveRoute !== 'function' || onClose !== undefined && typeof onClose !== 'function') invalid();
  const active = new Map(), sockets = new Set();
  let baseUrl, starting, rebinding, closing, closed = false, sequence = 0;
  let cleanupFailed = false;
  const closingListeners = new Set();
  const handleRequest = (request, response) => {
    const rawRequestId = request.headers['x-meow-request-id'];
    const requestId = typeof rawRequestId === 'string' && rawRequestId && !active.has(rawRequestId)
      ? rawRequestId : randomUUID();
    const controller = new AbortController();
    const abort = () => { if (!response.writableFinished) controller.abort(); };
    const send = (status, value) => {
      if (controller.signal.aborted || response.destroyed) return;
      if (response.headersSent) { response.destroy(); return; }
      const body = Buffer.from(stringifyJSONValue(value));
      response.writeHead(status, {
        'content-type': 'application/json',
        'content-length': String(body.byteLength),
        'x-meow-request-id': requestId,
      });
      response.end(body);
    };
    request.on('aborted', abort);
    response.on('close', abort);
    response.on('error', () => { abort(); response.destroy(); });
    // An error after readBody removes its temporary listener must remain handled.
    request.on('error', abort);
    const handle = async () => {
      let route;
      try {
        if (closed) { send(403, failed('CLOSED')); request.resume(); return; }
        const expectedHost = `127.0.0.1:${new URL(baseUrl).port}`;
        if (request.headers.host !== expectedHost) { send(403, failed('PERMISSION_DENIED')); request.resume(); return; }
        if (sessionToken !== undefined) {
          const supplied = request.headers['x-meow-session-token'];
          const expected = Buffer.from(sessionToken), actual = typeof supplied === 'string' ? Buffer.from(supplied) : Buffer.alloc(0);
          if (actual.length !== expected.length || !timingSafeEqual(actual, expected)) { send(401, failed('PERMISSION_DENIED')); request.resume(); return; }
        }
        if (!request.url.startsWith('/') || request.url.startsWith('//')) invalid();
        const url = new URL(request.url, baseUrl);
        if (url.pathname + url.search !== request.url || url.hash) invalid();
        route = resolveRoute({ method: request.method, url, headers: request.headers });
        if (!route) { send(404, failed('METHOD_NOT_FOUND')); request.resume(); return; }
        if (route.contentType && request.headers['content-type'] !== route.contentType) {
          send(415, failed('INVALID_REQUEST')); request.resume(); return;
        }
        const owner = { controller, response, current: true, sequence: ++sequence, promise: undefined };
        active.set(requestId, owner);
        owner.promise = (async () => {
          let admitted = false;
          try {
            const bytes = await readBody(request, { signal: controller.signal });
            if (controller.signal.aborted) return;
            let input;
            if (!route.contentType) { if (bytes.length) invalid(); input = null; }
            else input = route.contentType === 'application/json' ? decodeJSONValue(bytes) : bytes;
            route.validate?.(input);
            admitted = true;
            const debugOpId = typeof request.headers['x-meow-debug-op'] === 'string' && request.headers['x-meow-debug-op']
              ? request.headers['x-meow-debug-op'] : undefined;
            const debugTraceId = typeof request.headers['x-meow-debug-trace'] === 'string' && request.headers['x-meow-debug-trace']
              ? request.headers['x-meow-debug-trace'] : undefined;
            const result = await route.handler(input, { signal: controller.signal, sessionId,
              requestId, sequence: owner.sequence,
              ...(debugOpId ? { debugOpId } : {}),
              ...(debugTraceId ? { debugTraceId } : {}),
              isCurrent: () => owner.current && !closed && !controller.signal.aborted });
            if (route.responseType === 'stream') {
              await streamResponse(result, response, { signal: controller.signal, requestId,
                contract: route.contract,
                onCleanupFailure: () => { cleanupFailed = true; } }, send);
              return;
            }
            if (controller.signal.aborted) return;
            envelope(result, route.contract);
            send(route.status?.(result) ?? 200, result);
          } catch (error) {
            if (controller.signal.aborted) return;
            send(!admitted && error?.code === 'PAYLOAD_TOO_LARGE' ? 413 : !admitted && error?.code === 'INVALID_REQUEST' ? 400 : route.responseType === 'stream' ? 502 : 200,
              failed(admitted && error?.code === 'INVALID_REQUEST' ? 'INVALID_RESPONSE'
                : error instanceof BridgeError ? error.code : 'INVALID_RESPONSE'));
          } finally {
            // A failed error response has no pending finish to wait for.
            if (!response.writableEnded && !response.destroyed) response.destroy();
            // Response backpressure has physical ownership after the handler returns.
            if (!response.writableFinished && !response.destroyed) await new Promise(done => {
              const finish = () => { response.off('finish', finish); response.off('close', finish); done(); };
              response.once('finish', finish); response.once('close', finish);
            });
            owner.current = false;
            active.delete(requestId);
          }
        })();
        await owner.promise;
      } catch { send(400, failed('INVALID_REQUEST')); request.resume(); }
    };
    void handle();
  };
  const createListener = () => {
    const instance = http.createServer({ requestTimeout: 0, keepAliveTimeout: 0 }, handleRequest);
    const ownedSockets = new Set();
    instance.on('connection', socket => {
      sockets.add(socket);
      ownedSockets.add(socket);
      socket.on('error', () => socket.destroy());
      socket.once('close', () => {
        sockets.delete(socket);
        ownedSockets.delete(socket);
      });
    });
    instance.on('clientError', (_error, socket) => {
      if (socket && !socket.destroyed) socket.destroy();
    });
    return { instance, ownedSockets };
  };
  const listenOnLoopback = ({ instance }) => new Promise((resolve, reject) => {
    const failure = () => { instance.off('listening', listening); reject(new BridgeError('CLOSED')); };
    const listening = () => {
      instance.off('error', failure);
      // Keep a post-listen error handler so OS socket reclamation during iOS background
      // suspension cannot escalate into an uncaughtException and tear down the session.
      instance.on('error', () => {});
      resolve(`http://127.0.0.1:${instance.address().port}`);
    };
    instance.once('error', failure);
    instance.once('listening', listening);
    instance.listen(0, '127.0.0.1');
  });
  let current = createListener();
  return Object.freeze({
    get baseUrl() { return baseUrl; },
    get state() { return { closed, active: active.size }; },
    start() {
      if (closed) return Promise.reject(new BridgeError('CLOSED'));
      return starting ??= listenOnLoopback(current).then(address => {
        baseUrl = address;
        return address;
      });
    },
    rebind() {
      if (closed) return Promise.reject(new BridgeError('CLOSED'));
      return rebinding ??= (async () => {
        try {
          if (starting) await starting.catch(() => {});
          if (closed) throw new BridgeError('CLOSED');
          const next = createListener();
          const nextBaseUrl = await listenOnLoopback(next);
          if (closed) {
            for (const socket of next.ownedSockets) socket.destroy();
            await new Promise(resolve => next.instance.close(() => resolve()));
            throw new BridgeError('CLOSED');
          }
          const previous = current;
          current = next;
          baseUrl = nextBaseUrl;
          for (const socket of previous.ownedSockets) socket.destroy();
          const stopped = new Promise(resolve => previous.instance.close(resolve));
          closingListeners.add(stopped);
          stopped.finally(() => closingListeners.delete(stopped));
          await stopped;
          return nextBaseUrl;
        } finally {
          rebinding = undefined;
        }
      })();
    },
    close() {
      return closing ??= (async () => {
        closed = true;
        if (starting) await starting.catch(() => {});
        if (rebinding) await rebinding.catch(() => {});
        for (const owner of active.values()) { owner.controller.abort(); owner.response.destroy(); }
        const drained = [...active.values()].map(owner => owner.promise);
        const stopped = new Promise(resolve => current.instance.close(() => resolve()));
        for (const socket of sockets) socket.destroy();
        const results = await Promise.allSettled([stopped, ...closingListeners, ...drained]);
        try { await onClose?.(); }
        finally {
          if (cleanupFailed || results.some(result => result.status === 'rejected')) {
            throw new BridgeError('INVALID_RESPONSE');
          }
        }
      })();
    },
  });
}
