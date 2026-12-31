import http from 'node:http';
import https from 'node:https';
import { Duplex, Transform } from 'node:stream';
import { performance } from 'node:perf_hooks';
import { createBrotliDecompress, createGunzip, createInflate, createInflateRaw } from 'node:zlib';

export const MAX_DECOMPRESSED_BYTES = 16 * 1024 * 1024;
export const MAX_REQUEST_BODY_BYTES = 4 * 1024 * 1024;
export const MAX_MANIFEST_BYTES = 8 * 1024 * 1024;
export const MAX_RESPONSE_BODY_BYTES = 64 * 1024 * 1024;
export const MAX_CONTENT_ENCODINGS = 3;
export const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
export const HOP_ONLY_HEADERS = new Set(['referer', 'origin', 'lt', 'reqid']);
export const CONTENT_ENCODING_METHODS = Object.freeze(Object.assign(Object.create(null), { gzip: 'createGunzip', 'x-gzip': 'createGunzip', deflate: 'createInflate', br: 'createBrotliDecompress' }));
const redirects = REDIRECT_STATUSES;
const hopOnlyHeaders = HOP_ONLY_HEADERS;
const decompressors = Object.freeze({ gzip: createGunzip, 'x-gzip': createGunzip, deflate: createDeflateDecoder, br: createBrotliDecompress });
const streamCompletions = new WeakMap();
const protectedPorts = new Map();

export function registerProtectedPort(port) {
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new TypeError('Invalid protected port');
  protectedPorts.set(port, (protectedPorts.get(port) ?? 0) + 1);
  let active = true;
  return () => { if (active) { active = false; unregisterProtectedPort(port); } };
}
export function unregisterProtectedPort(port) {
  const count = protectedPorts.get(port);
  if (count === 1) protectedPorts.delete(port); else if (count > 1) protectedPorts.set(port, count - 1);
}
export function loopbackHost(hostname) {
  const host = hostname.toLowerCase().replace(/^\[|\]$/g, '');
  return host === 'localhost' || host.endsWith('.localhost') || host === '::1' || host === '::' || host === '0.0.0.0' || /^127(?:\.\d{1,3}){3}$/.test(host) || /^::ffff:(?:7f00:|127\.)/i.test(host) || host === '::ffff:0:0' || host === '::ffff:0.0.0.0';
}
export function isProtectedSelfUrl(input) {
  const url = input instanceof URL ? input : new URL(input);
  const port = Number(url.port) || (url.protocol === 'https:' ? 443 : 80);
  return protectedPorts.has(port) && loopbackHost(url.hostname);
}
export function isProtectedSelfAddress(ip, port) { return protectedPorts.has(port) && loopbackHost(ip); }

// HTTP deflate can arrive as RFC 1950 or as a bare RFC 1951 stream. Wait for
// CMF and FLG even across chunks, then pass the entire prefix to one decoder.
function createDeflateDecoder(options) {
  let prefix, decoder;
  return new Duplex({
    read() { decoder?.resume(); },
    write(chunk, _encoding, callback) {
      if (!decoder) {
        if (prefix) chunk = Buffer.concat([prefix, chunk]);
        if (chunk.length < 2) {
          prefix = chunk;
          callback();
          return;
        }
        prefix = null;
        const wrapped = (chunk[0] & 15) === 8 && (chunk[0] >> 4) <= 7 && chunk.readUInt16BE(0) % 31 === 0;
        decoder = (wrapped ? createInflate : createInflateRaw)(options);
        decoder.on('data', bytes => { if (!this.push(bytes)) decoder.pause(); });
        decoder.once('end', () => this.push(null));
        decoder.once('error', error => this.destroy(error));
      }
      decoder.write(chunk, callback);
    },
    final(callback) {
      if (!decoder) return callback(new Error('Truncated deflate stream'));
      decoder.end(callback);
    },
    destroy(error, callback) {
      if (!decoder || decoder.closed) return callback(error);
      decoder.once('close', () => callback(error));
      decoder.destroy();
    },
  });
}

export function createDecompressor(encoding, { maxOutputLength = MAX_DECOMPRESSED_BYTES } = {}) {
  const method = CONTENT_ENCODING_METHODS[encoding];
  if (!method) throw new TypeError('Unsupported content encoding');
  return decompressors[encoding]({ maxOutputLength });
}
export function redirectShouldResetToGet(statusCode, method) { return statusCode === 303 && method !== 'HEAD' || [301, 302].includes(statusCode) && method === 'POST'; }
export function stripRedirectHeaders(headers, previousUrl, nextUrl, { resetToGet = false, stripCrossOriginCookie = false } = {}) {
  const isHeadersMap = headers !== null && typeof headers === 'object' &&
    typeof headers.entries === 'function' && typeof headers.delete === 'function';
  const entries = isHeadersMap ? [...headers.entries()] : Object.entries(headers);
  for (const [rawName] of entries) {
    const name = rawName.toLowerCase();
    if (HOP_ONLY_HEADERS.has(name) || previousUrl.origin !== nextUrl.origin && (name === 'authorization' || stripCrossOriginCookie && name === 'cookie') || resetToGet && (name === 'content-type' || name === 'content-length' || name.startsWith('content-') || name === 'transfer-encoding')) {
      if (isHeadersMap) headers.delete(rawName); else delete headers[rawName];
    }
  }
  return headers;
}
export function parseContentEncodings(headerValue, method, statusCode, { strict = true, maxEncodings = MAX_CONTENT_ENCODINGS, onUnsupported, onLimit } = {}) {
  if (headerValue === undefined || method === 'HEAD' || [204, 205, 304].includes(statusCode)) return [];
  const result = String(headerValue).split(',').map(value => value.trim().toLowerCase()).reverse();
  if (result.length > maxEncodings) { if (onLimit) return onLimit(); throw new TypeError('Content encoding chain limit exceeded'); }
  return result.filter(name => { if (name === 'identity' || Object.hasOwn(CONTENT_ENCODING_METHODS, name)) return true; if (strict) { if (onUnsupported) return onUnsupported(name); throw new TypeError('Unsupported content encoding'); } return false; });
}

export function createTransport({ error, timeoutMs = 0, keepAlive = true, idleTimeoutMs = 0, strictEncoding = true, debug, debugCat, debugSub }) {
  const sockets = new Map(), requests = new Set(), operations = new Set(), activeStreams = new Set();
  const idleHandlers = new WeakMap();
  let closed = false, closing;
  const fault = (code, cause) => error(code, cause === undefined ? {} : { cause });
  const address = (value, code = 'INVALID_REQUEST') => {
    let url;
    try { url = new URL(value); } catch (cause) { throw fault(code, cause); }
    if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) throw fault(code);
    url.hash = '';
    return url;
  };
  const headerObject = input => {
    try { return Object.fromEntries(Object.entries(input).map(([name, value]) => { http.validateHeaderName(name); http.validateHeaderValue(name, value); return [name.toLowerCase(), value]; })); }
    catch (cause) { throw fault('INVALID_REQUEST', cause); }
  };
  function track(socket) {
    if (socket.closed || sockets.has(socket)) return;
    sockets.set(socket, new Promise(resolve => socket.once('close', () => {
      const handler = idleHandlers.get(socket);
      if (handler) { socket.removeListener('timeout', handler); socket.setTimeout(0); idleHandlers.delete(socket); }
      sockets.delete(socket); resolve();
    })));
    if (closed) socket.destroy();
  }
  function agent(Type) {
    const instance = new Type({ keepAlive, maxFreeSockets: 64 });
    const create = instance.createConnection;
    const baseKeep = instance.keepSocketAlive.bind(instance);
    const baseReuse = instance.reuseSocket.bind(instance);
    instance.createConnection = function (...args) { const socket = create.apply(this, args); if (socket) track(socket); return socket; };
    instance.keepSocketAlive = function (socket) {
      const kept = baseKeep(socket);
      if (kept && idleTimeoutMs > 0) {
        const onIdleTimeout = () => socket.destroy();
        idleHandlers.set(socket, onIdleTimeout);
        socket.once('timeout', onIdleTimeout);
        socket.setTimeout(idleTimeoutMs);
      }
      return kept;
    };
    instance.reuseSocket = function (socket, req) {
      clearIdleTimeout(socket);
      return baseReuse(socket, req);
    };
    return instance;
  }
  const agents = { 'http:': agent(http.Agent), 'https:': agent(https.Agent) };
  function clearIdleTimeout(socket) {
    const handler = idleHandlers.get(socket);
    if (!handler) return;
    socket.removeListener('timeout', handler); socket.setTimeout(0); idleHandlers.delete(socket);
  }
  function exchange(url, method, headers, body, responseMode, signal, sentState, dispatched) {
    return new Promise((resolve, reject) => {
      let req, incoming, settled = false, reqClosed = false, responseClosed = true, ended = false, stopping = false;
      let failure, socket, socketClosed = true, connected = false, completed = false;
      let onLookup, onConnect, connectEvent;
      const decoders = new Set(); let chunks = [], length = 0;
      function markSent() { if (!sentState.sent && connected && (completed || incoming)) { sentState.sent = true; dispatched?.(); } }
      function finish() {
        if (settled || !reqClosed || !responseClosed || decoders.size || ((failure || stopping) && !socketClosed) || !failure && !ended) return;
        settled = true; socket?.removeListener('close', onSocketClose);
        if (onLookup) socket?.removeListener('lookup', onLookup);
        if (connectEvent && onConnect) socket?.removeListener(connectEvent, onConnect);
        requests.delete(req);
        chunks = []; if (failure) reject(failure); else resolve(ended.value);
      }
      function fail(problem) { failure ??= problem; chunks = []; for (const decoder of decoders) decoder.destroy(); incoming?.destroy(); req?.destroy(); socket?.destroy(); finish(); }
      function onSocketClose() { socketClosed = true; finish(); }
      const cancelled = () => signal?.reason?.code ? signal.reason : fault('CANCELLED');
      const abort = () => fail(cancelled());
      if (signal?.aborted) { reject(cancelled()); return; }
      try {
        req = (url.protocol === 'https:' ? https : http).request(url, { method, headers, agent: agents[url.protocol] });
        requests.add(req);
        req.on('socket', value => {
          track(value); socket = value; socketClosed = value.closed;
          const effectivePort = Number(url.port) || (url.protocol === 'https:' ? 443 : 80);
          if (!socketClosed) {
            value.once('close', onSocketClose);
            connectEvent = url.protocol === 'https:' ? 'secureConnect' : 'connect';
            onLookup = (lookupError, ip) => {
              if (!lookupError && isProtectedSelfAddress(ip, effectivePort)) fail(fault('PERMISSION_DENIED'));
            };
            onConnect = () => { connected = true; markSent(); };
            if (!value.connecting) {
              if (value.remoteAddress && isProtectedSelfAddress(value.remoteAddress, effectivePort)) fail(fault('PERMISSION_DENIED'));
              else { connected = true; markSent(); }
            } else { value.once('lookup', onLookup); value.once(connectEvent, onConnect); }
          }
          if (failure) value.destroy();
        });
        req.on('finish', () => { completed = true; markSent(); });
        req.on('error', cause => { if (!stopping) fail(fault('NETWORK_ERROR', cause)); });
        req.once('close', () => {
          reqClosed = true;
          if (onLookup) socket?.removeListener('lookup', onLookup);
          if (connectEvent && onConnect) socket?.removeListener(connectEvent, onConnect);
          if (!incoming && !failure && !stopping) fail(fault('NETWORK_ERROR'));
          finish();
        });
        req.once('response', response => {
          incoming = response; responseClosed = false; markSent();
          response.once('close', () => { responseClosed = true; if (!response.complete && !failure && !stopping) fail(fault('NETWORK_ERROR')); finish(); });
          response.on('error', cause => { if (!stopping) fail(fault('NETWORK_ERROR', cause)); });
          response.once('aborted', () => { if (!stopping) fail(fault('NETWORK_ERROR')); });
          const cookies = response.headers['set-cookie'] ?? [];
          if (responseMode === 'headers') {
            stopping = true; ended = { value: { status: response.statusCode, statusMessage: response.statusMessage, headers: response.headers, cookies, body: Buffer.alloc(0), url: url.href } };
            response.destroy(); req.destroy(); socket?.destroy(); socketClosed = socket?.closed ?? true; finish(); return;
          }
          let output = response; const encoding = response.headers['content-encoding'];
          try { const encodings = parseContentEncodings(encoding, method, response.statusCode, { strict: strictEncoding, onLimit: () => { throw fault('UPSTREAM_FORMAT'); }, onUnsupported: () => { throw fault('UPSTREAM_FORMAT'); } });
            for (const name of encodings) { if (name === 'identity') continue;
            const decoder = createDecompressor(name); decoders.add(decoder); decoder.on('error', cause => fail(fault('UPSTREAM_FORMAT', cause))); decoder.once('close', () => { decoders.delete(decoder); finish(); }); output = output.pipe(decoder); }
          } catch (cause) { fail(cause); return; }
          const responseHeaders = { ...response.headers };
          if (output !== response) { delete responseHeaders['content-encoding']; delete responseHeaders['content-length']; }
          const metadata = { status: response.statusCode, statusMessage: response.statusMessage, headers: responseHeaders, cookies, url: url.href };
          if (responseMode === 'stream') {
            let streamedBytes = 0;
            const limiter = new Transform({ transform(bytes, _encoding, callback) {
              streamedBytes += bytes.length;
              callback(streamedBytes > MAX_RESPONSE_BODY_BYTES ? fault('UPSTREAM_FORMAT') : null, streamedBytes > MAX_RESPONSE_BODY_BYTES ? undefined : bytes);
            } });
            decoders.add(limiter);
            limiter.once('error', cause => fail(cause?.code ? cause : fault('UPSTREAM_FORMAT', cause)));
            limiter.once('close', () => { decoders.delete(limiter); finish(); });
            output = output.pipe(limiter);
            let complete;
            const completion = new Promise(resolve => { complete = resolve; });
            const result = { ...metadata, stream: output, close: () => new Promise(resolveClose => {
              if (response.complete && output.readableEnded && decoders.size === 0) { complete(); resolveClose(); return; }
              stopping = true;
              const wait = () => { if (reqClosed && responseClosed && decoders.size === 0 && socketClosed) resolveClose(); };
              req.once('close', wait); response.once('close', wait);
              for (const decoder of decoders) decoder.once('close', wait);
              socket?.once('close', wait);
              output.destroy(); for (const decoder of decoders) decoder.destroy(); response.destroy(); req.destroy(); socket?.destroy();
              wait(); finish();
            }) };
            const entry = { completion, close: null };
            entry.close = result.close;
            activeStreams.add(entry);
            streamCompletions.set(result, completion);
            completion.then(() => activeStreams.delete(entry));
            output.once('end', () => { complete(); });
            output.once('close', () => { if (!output.readableEnded) { stopping = true; complete(); finish(); } });
            output.once('error', () => { complete(); });
            ended = { value: result };
            resolve(ended.value); return;
          }
          output.on('data', bytes => { length += bytes.length; if (length > MAX_RESPONSE_BODY_BYTES) { fail(fault('UPSTREAM_FORMAT')); return; } chunks.push(bytes); });
          output.once('end', () => { ended = { value: { ...metadata, body: chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, length) } }; finish(); });
        });
        signal?.addEventListener('abort', abort, { once: true });
        req.once('close', () => signal?.removeEventListener('abort', abort));
        req.end(body);
      } catch (cause) { fail(fault('NETWORK_ERROR', cause)); }
    });
  }
  async function requestUpstream(options) {
    let { url: input, method = 'GET', headers: inputHeaders = {}, body, follow = 0, responseMode = 'body', jar, signal, timeoutMs: perRequestTimeout, expiresAt, expiredCode = 'TIMEOUT', validateURL, dispatched, debugCat: callCat = debugCat, debugSub: callSub = debugSub, debugMeta } = options;
    if (!['body', 'headers', 'stream'].includes(responseMode)) throw fault('INVALID_REQUEST');
    const duration = perRequestTimeout ?? timeoutMs, deadline = expiresAt ?? (duration > 0 ? Date.now() + duration : Infinity);
    const controller = new AbortController(); let timer;
    const abort = () => controller.abort(signal?.reason ?? fault('CANCELLED'));
    signal?.addEventListener('abort', abort, { once: true });
    if (signal?.aborted) abort();
    const remaining = deadline - Date.now();
    if (remaining <= 0) controller.abort(fault(expiredCode)); else if (Number.isFinite(remaining)) timer = setTimeout(() => controller.abort(fault(expiredCode)), Math.min(remaining, 2147483647));
    let url = address(input), currentMethod = method.toUpperCase(), headers = headerObject(inputHeaders), currentBody = body;
    if (isProtectedSelfUrl(url)) throw fault('PERMISSION_DENIED');
    if (currentBody !== undefined && typeof currentBody !== 'string' && !(currentBody instanceof Uint8Array)) throw fault('INVALID_REQUEST');
    if (currentBody !== undefined && (typeof currentBody === 'string' ? Buffer.byteLength(currentBody) : currentBody.byteLength) > MAX_REQUEST_BODY_BYTES) throw fault('INVALID_REQUEST');
    if (currentBody !== undefined && headers['content-length'] === undefined && headers['transfer-encoding'] === undefined) headers['content-length'] = typeof currentBody === 'string' ? Buffer.byteLength(currentBody) : currentBody.byteLength;
    const visited = new Set(); let previous;
    try {
      for (let hop = 0; ; hop++) {
        if (controller.signal.aborted) throw controller.signal.reason;
        if (closed) throw fault('CLOSED');
        if (validateURL) await validateURL(url.href);
        if (visited.has(url.href)) throw fault('UPSTREAM_HTTP'); visited.add(url.href);
        if (previous) { for (const name of hopOnlyHeaders) delete headers[name]; if (previous.origin !== url.origin) delete headers.authorization; }
        if (jar) { const cookie = jar.header(url.href); if (cookie) headers.cookie = cookie; else delete headers.cookie; }
        const startedAt = debug ? performance.now() : 0;
        if (debug) debug.emit({ level: 'debug', cat: callCat, sub: callSub, event: 'http.request', data: { url: url.href, method: currentMethod, headers, body: currentBody ?? null, ...debugMeta } });
        const sentState = { sent: false };
        try {
          const result = await exchange(url, currentMethod, headers, currentBody, responseMode, controller.signal, sentState, dispatched);
          if (jar && result.cookies.length) jar.set(url.href, result.cookies);
          if (debug) debug.emit({ level: 'debug', cat: callCat, sub: callSub, event: 'http.response', durationMs: performance.now() - startedAt, data: { statusCode: result.status, url: result.url, body: responseMode === 'stream' ? null : result.body, ...debugMeta } });
          if (!follow || !redirects.has(result.status) || !result.headers.location) return result;
          if (responseMode === 'stream') await result.close();
          if (hop >= follow) throw fault('UPSTREAM_HTTP');
          previous = url; url = address(new URL(result.headers.location, url), 'UPSTREAM_FORMAT');
          if (isProtectedSelfUrl(url)) throw fault('PERMISSION_DENIED');
          const resetToGet = redirectShouldResetToGet(result.status, currentMethod);
          stripRedirectHeaders(headers, previous, url, { resetToGet });
          if (resetToGet) { currentMethod = 'GET'; currentBody = undefined; }
        } catch (problem) { if (problem && typeof problem === 'object' && Object.isExtensible(problem)) problem.beforeSend = !sentState.sent; if (debug) debug.emit({ level: 'warn', cat: callCat, sub: callSub, event: 'http.error', durationMs: performance.now() - startedAt, data: { url: url.href, code: problem.code, ...debugMeta }, error: problem }); throw problem; }
      }
    } finally { clearTimeout(timer); signal?.removeEventListener('abort', abort); }
  }
  function request(options = {}) {
    if (closed) return Promise.reject(fault('CLOSED'));
    let work;
    work = requestUpstream(options);
    const tracked = work.then(result => streamCompletions.get(result) ?? result, () => {});
    operations.add(tracked);
    tracked.then(() => operations.delete(tracked), () => operations.delete(tracked));
    return work;
  }
  function diagnostics() { return Object.freeze({ closed, activeOperations: operations.size, activeRequests: requests.size, activeSockets: sockets.size }); }
  function close() {
    if (closing) return closing; closed = true;
    closing = (async () => { for (const entry of [...activeStreams]) entry.close(); for (const req of requests) req.destroy(); for (const instance of Object.values(agents)) instance.destroy(); for (const socket of sockets.keys()) socket.destroy(); await Promise.allSettled([...operations, ...[...activeStreams].map(stream => stream.completion)]); while (sockets.size) await Promise.all(sockets.values()); })();
    return closing;
  }
  return Object.freeze({ request, diagnostics, close });
}
