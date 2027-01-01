import http from 'node:http';
import https from 'node:https';
import { randomBytes } from 'node:crypto';
import { pipeline } from 'node:stream/promises';
import { createCencResourceReader, importCencBoxes } from './stream-cleaner-cenc.js';
import { readManifestText, rewriteManifestDocument } from './stream-cleaner-manifest.js';
import {
  compileDASHTemplate,
  decodeManifest,
  elements,
  localName,
  manifestFormat,
  parseXML,
} from '@meowfilm/runtime-bridge/media-manifest';
import * as runtimeTransport from '@meowfilm/runtime-bridge/transport';
import { stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import {
  cencTrexSampleSizes,
  decryptCencMediaSegment,
  decryptProgressiveCencMp4,
  parseClearKeys,
  transformCencInitSegment,
} from './cenc-decrypt.js';

const redirectStatuses = new Set([301, 302, 303, 307, 308]);
const transportHeaders = new Set(['connection', 'content-length', 'host', 'keep-alive', 'te', 'trailer',
  'transfer-encoding', 'upgrade', 'expect', 'range', 'accept-encoding', 'if-range', 'proxy-authenticate', 'proxy-authorization', 'proxy-connection']);
const responseHeaders = ['accept-ranges', 'content-encoding', 'content-length', 'content-range',
  'content-type', 'date', 'etag', 'expires', 'last-modified'];
const forwardedRequestHeaders = ['if-modified-since', 'if-none-match', 'if-range', 'range'];
const maxRedirects = 10;

function failure(code) { return Object.assign(new Error(code), { code }); }

let isProtectedUrl = url => runtimeTransport.isProtectedSelfUrl(url);

function parseAddress(value, base, protectedUrl = isProtectedUrl) {
  let url;
  try { url = new URL(value, base); } catch { throw failure('MEDIA_INVALID_URL'); }
  if (!['http:', 'https:'].includes(url.protocol)) throw failure(base === undefined ? 'MEDIA_INVALID_URL' : 'MEDIA_REDIRECT_ERROR');
  if (protectedUrl(url)) throw failure(base === undefined ? 'MEDIA_INVALID_URL' : 'MEDIA_REDIRECT_ERROR');
  url.hash = '';
  return url;
}

function normalizeHeaders(...sources) {
  const result = Object.create(null);
  for (const source of sources) {
    if (source === undefined || source === null || source === '') continue;
    if (!source || typeof source !== 'object' || Array.isArray(source)) throw failure('MEDIA_INVALID_HEADERS');
    for (const [rawName, rawValue] of Object.entries(source)) {
      if (rawValue === undefined || rawValue === null) continue;
      if (typeof rawValue !== 'string' && typeof rawValue !== 'number' && typeof rawValue !== 'boolean') {
        throw failure('MEDIA_INVALID_HEADERS');
      }
      if (typeof rawValue === 'number' && !Number.isFinite(rawValue)) throw failure('MEDIA_INVALID_HEADERS');
      const value = String(rawValue);
      const name = rawName.trim().toLowerCase();
      if (!name || /[\r\n\u0000-\u001f\u007f]/.test(rawName) || /[\r\n\u0000]/.test(value)) {
        throw failure('MEDIA_INVALID_HEADERS');
      }
      try {
        http.validateHeaderName(name);
        http.validateHeaderValue(name, value);
      } catch { throw failure('MEDIA_INVALID_HEADERS'); }
      if (!transportHeaders.has(name)) result[name] = value;
    }
  }
  return result;
}

function clearKeyType(drm) {
  return String(drm?.type ?? '').trim().toLowerCase() === 'clearkey' ||
    String(drm?.keySystem ?? '').trim().toLowerCase() === 'org.w3.clearkey';
}

function normalizedCandidates(play, topHeaders) {
  const value = play.url ?? play.playUrl ?? play.play_url;
  const candidates = [];
  let fromObjects = false;
  const add = (name, rawUrl, ...headerSources) => {
    if (typeof rawUrl !== 'string' || !/^https?:\/\//i.test(rawUrl) || /[\u0000-\u0020\u007f]/.test(rawUrl)) return;
    const url = parseAddress(rawUrl).href;
    candidates.push({ name: typeof name === 'string' ? name : '', url,
      headers: normalizeHeaders(topHeaders, ...headerSources) });
  };
  if (typeof value === 'string') add('', value, play.header, play.headers);
  else if (Array.isArray(value)) {
    if (value.every(item => typeof item === 'string')) {
      const alternating = value.length > 0 && value.length % 2 === 0 && value.every((item, index) =>
        index % 2 === 0 ? !/^https?:\/\//i.test(item) : /^https?:\/\//i.test(item));
      if (alternating) {
        for (let index = 0; index < value.length; index += 2) add(value[index], value[index + 1], play.header, play.headers);
      } else value.forEach(item => add('', item, play.header, play.headers));
    } else {
      fromObjects = true;
      for (const item of value) {
        if (item && typeof item === 'object' && !Array.isArray(item))
          add(item.name ?? item.label, item.url ?? item.playUrl, item.header, item.headers);
      }
    }
  }
  if (!candidates.length) throw failure('MEDIA_UNAVAILABLE');
  return { candidates, fromObjects };
}

function formatOf(url, format) { return manifestFormat(url, '', typeof format === 'string' ? format : ''); }

function classifyMediaFormat(url, formatHint) {
  const format = formatOf(url, formatHint);
  if (format === 'hls' || format === 'dash') return format;
  const directFormats = new Set(['mp4', 'm4v', 'mkv', 'webm', 'flv', 'mov', 'avi', 'wmv', 'ts', 'm2ts', 'mpg', 'mpeg', '3gp', 'mp3', 'aac', 'm4a', 'flac', 'ogg', 'opus', 'wav', 'wma']);
  const hint = String(formatHint ?? '').replace(/^\./, '').toLowerCase();
  const pathname = new URL(url).pathname;
  const extension = /\.([^.\/]+)$/.exec(pathname)?.[1]?.toLowerCase();
  return directFormats.has(hint) || directFormats.has(extension) ? 'direct' : 'unknown';
}

function recordFor(record, resource) { return { ...record, headers: resource?.headers ?? record.headers }; }
function canonicalHeadersKey(headers) {
  return stringifyJSONValue(Object.keys(headers ?? {}).sort().map(key => [key, headers[key]]));
}


function hlsContentType(value) {
  return ['application/vnd.apple.mpegurl', 'application/x-mpegurl', 'audio/mpegurl']
    .includes(String(value ?? '').split(';', 1)[0].trim().toLowerCase());
}

function responseValues(incoming, rewritten = false) {
  const values = { 'cache-control': 'private, no-store' };
  for (const name of responseHeaders) {
    if (incoming.headers[name] === undefined) continue;
    if (rewritten && ['content-encoding', 'content-length', 'content-range', 'etag', 'last-modified'].includes(name)) continue;
    values[name] = incoming.headers[name];
  }
  return values;
}

function playableHeaders(headers) {
  return Object.fromEntries(Object.entries(headers).filter(([name]) => name !== 'host' && name !== 'content-length'));
}

function writeError(response, status, code) {
  if (response.destroyed) return;
  if (response.headersSent) { response.destroy(); return; }
  response.writeHead(status, { 'cache-control': 'no-store', 'content-type': 'text/plain; charset=utf-8',
    'content-length': Buffer.byteLength(code) });
  response.end(code);
}

function signalError(signal, fallback = 'MEDIA_CANCELLED') {
  return signal?.reason ?? failure(fallback);
}

function requestUpstream(record, source, method, forwarded = {}) {
  return new Promise((resolve, reject) => {
    const client = source.protocol === 'https:' ? https : http;
    const request = client.request(source, { method, agent: record.owner.agents[source.protocol],
      headers: { ...record.headers, 'accept-encoding': 'identity', ...forwarded } });
    let attachedSocket, onLookup;
    const removeLookup = () => attachedSocket?.removeListener('lookup', onLookup);
    request.once('socket', socket => {
      attachedSocket = socket;
      const port = Number(source.port || (source.protocol === 'https:' ? 443 : 80));
      onLookup = (error, address) => {
        if (!error && record.owner.isProtectedAddress(address, port)) request.destroy(failure('MEDIA_REDIRECT_ERROR'));
      };
      if (!socket.connecting) {
        if (socket.remoteAddress && record.owner.isProtectedAddress(socket.remoteAddress, port))
          request.destroy(failure('MEDIA_REDIRECT_ERROR'));
      } else socket.once('lookup', onLookup);
    });
    request.once('close', removeLookup);
    const timer = setTimeout(() => request.destroy(failure('MEDIA_UPSTREAM_TIMEOUT')), 30_000);
    timer.unref?.();
    const cancel = () => request.destroy(signalError(record.controller.signal));
    if (record.controller.signal.aborted) cancel();
    else record.controller.signal.addEventListener('abort', cancel, { once: true });
    request.once('response', incoming => {
      clearTimeout(timer);
      removeLookup();
      const removeAbort = () => { record.controller.signal.removeEventListener('abort', cancel); removeLookup(); };
      incoming.once('close', removeAbort);
      incoming.once('end', removeAbort);
      resolve(incoming);
    });
    request.once('error', error => {
      clearTimeout(timer);
      removeLookup();
      record.controller.signal.removeEventListener('abort', cancel);
      reject(record.controller.signal.reason ?? (error?.code?.startsWith('MEDIA_') ? error : failure('MEDIA_UPSTREAM_ERROR')));
    });
    request.end();
  });
}

async function upstream(record, rawUrl, method, forwarded = {}) {
  const protectedUrl = record.owner?.isProtectedUrl ?? isProtectedUrl;
  const requestHeaders = { ...record.headers };
  let url = parseAddress(rawUrl, undefined, protectedUrl);
  const seen = new Set();
  for (let redirects = 0; ; redirects++) {
    if (seen.has(url.href) || redirects > maxRedirects) throw failure('MEDIA_REDIRECT_ERROR');
    seen.add(url.href);
    const headers = { ...requestHeaders, 'accept-encoding': 'identity', ...forwarded };
    const incoming = await requestUpstream({ ...record, headers }, url, method);
    if (!redirectStatuses.has(incoming.statusCode)) return { incoming, url: url.href };
    const location = incoming.headers.location;
    incoming.destroy();
    if (!location) throw failure('MEDIA_REDIRECT_ERROR');
    const next = parseAddress(location, url, protectedUrl);
    if (next.origin !== url.origin) {
      for (const name of ['authorization', 'cookie', 'referer', 'origin']) delete requestHeaders[name];
      for (const name of ['authorization', 'cookie', 'referer', 'origin']) delete forwarded[name];
    }
    url = next;
  }
}

function clientForwarded(request) {
  return Object.fromEntries(forwardedRequestHeaders.filter(name => request.headers[name] !== undefined)
    .map(name => [name, request.headers[name]]));
}

async function readBody(record, incoming, limit = Infinity) {
  const chunks = [];
  let size = 0;
  for await (const chunk of incoming) {
    if (record.controller.signal.aborted) throw signalError(record.controller.signal);
    size += chunk.length;
    if (size > limit) throw failure(limit === 128 * 1024 * 1024 || limit === 512 * 1024 * 1024 ? 'MEDIA_RESOURCE_TOO_LARGE' : 'MEDIA_BODY_LIMIT');
    chunks.push(chunk);
  }
  if (!incoming.complete) throw failure('MEDIA_UPSTREAM_ERROR');
  return Buffer.concat(chunks, size);
}

async function readErrorBodyBounded(ownerRecord, incoming, limitBytes = 1024 * 1024) {
  const chunks = [];
  let total = 0;
  let truncated = false;
  for await (const rawChunk of incoming) {
    if (ownerRecord.controller.signal.aborted) throw signalError(ownerRecord.controller.signal);
    const chunk = Buffer.from(rawChunk);
    if (total + chunk.length > limitBytes) {
      chunks.push(chunk.subarray(0, limitBytes - total));
      truncated = true;
      break;
    }
    chunks.push(chunk);
    total += chunk.length;
  }
  if (truncated && !incoming.destroyed) incoming.destroy();
  return Buffer.concat(chunks);
}

async function awaitWithSignal(promise, signal) {
  if (signal.aborted) throw signalError(signal);
  let listener;
  const aborted = new Promise((_, reject) => {
    listener = () => reject(signalError(signal));
    signal.addEventListener('abort', listener, { once: true });
  });
  try { return await Promise.race([promise, aborted]); }
  finally { signal.removeEventListener('abort', listener); }
}


function cleanHlsSegment(bytes) {
  const image = bytes.length >= 4 && (bytes.subarray(0, 4).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47])) ||
    bytes.toString('ascii', 0, 3) === 'GIF' || bytes.toString('ascii', 0, 2) === 'BM' ||
    bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff);
  if (!image) return null;
  const ftyp = typeAtSafe(bytes, 4);
  const boxLength = bytes.length >= 8 ? bytes.readUInt32BE(0) : 0;
  const firstBox = ['ftyp', 'styp', 'moof', 'mdat', 'emsg', 'sidx', 'free'].includes(ftyp) &&
    (boxLength === 0 || boxLength === 1 && bytes.length >= 16 || boxLength >= 8);
  if (firstBox || bytes.length >= 3 && bytes.toString('ascii', 0, 3) === 'ID3' || isTransportStream(bytes, 0)) return null;
  for (let offset = 1; offset + 376 < bytes.length; offset++) {
    if (isTransportStream(bytes, offset)) return offset;
  }
  return -1;
}

function typeAtSafe(bytes, offset) {
  return offset >= 0 && offset + 4 <= bytes.length ? bytes.toString('latin1', offset, offset + 4) : '';
}

function isTransportStream(bytes, offset) {
  return offset + 376 < bytes.length && bytes[offset] === 0x47 &&
    bytes[offset + 188] === 0x47 && bytes[offset + 376] === 0x47;
}

async function writeStream(response, source, signal) {
  await pipeline(source, response, { signal });
}

function writeChunk(response, chunk, signal) {
  if (response.destroyed) return Promise.reject(failure('MEDIA_CANCELLED'));
  if (signal.aborted) return Promise.reject(signalError(signal));
  if (response.write(chunk)) return Promise.resolve();
  return new Promise((resolve, reject) => {
    const cleanup = () => { response.removeListener('drain', drained); response.removeListener('close', closed); response.removeListener('error', errored); signal.removeEventListener('abort', aborted); };
    const done = error => { cleanup(); error ? reject(error) : resolve(); };
    const drained = () => done();
    const closed = () => done(failure('MEDIA_CANCELLED'));
    const errored = error => done(error);
    const aborted = () => done(signalError(signal));
    response.once('drain', drained); response.once('close', closed); response.once('error', errored); signal.addEventListener('abort', aborted, { once: true });
    if (response.destroyed) closed();
    else if (signal.aborted) aborted();
  });
}

async function writeHlsSegment(record, request, response, resource) {
  const range = request.headers.range;
  const nonzeroRange = typeof range === 'string' && (/^bytes=\d+-/.test(range) && !/^bytes=0-/.test(range) || /^bytes=-\d+$/.test(range));
  if (request.method === 'GET' && resource.stripOffset > 0 && range) {
    const { incoming } = await upstream(recordFor(record, resource), resource.url, 'GET', {});
    const bytes = await readBody(record, incoming, 64 * 1024 * 1024);
    sendBuffer(request, response, bytes.subarray(resource.stripOffset), 'video/mp2t');
    return;
  }
  const directRange = request.method === 'GET' && Boolean(range) && (resource.stripOffset === 0 || nonzeroRange && resource.stripOffset === undefined);
  const incoming = await upstream(recordFor(record, resource), resource.url,
    request.method === 'HEAD' && resource.stripOffset === 0 || directRange ? request.method : 'GET',
    directRange ? clientForwarded(request) : request.method === 'HEAD' && resource.stripOffset === 0 ? {} : range && resource.stripOffset === undefined ? clientForwarded(request) : {});
  if (directRange) {
    response.writeHead(incoming.incoming.statusCode, responseValues(incoming.incoming));
    await writeStream(response, incoming.incoming, record.controller.signal); return;
  }
  if (request.method === 'HEAD' && resource.stripOffset === 0) {
    response.writeHead(incoming.incoming.statusCode, responseValues(incoming.incoming));
    incoming.incoming.destroy(); response.end(); return;
  }
  if (request.method === 'HEAD' && resource.stripOffset > 0) {
    const length = Number(incoming.incoming.headers['content-length']);
    incoming.incoming.destroy();
    const known = Number.isSafeInteger(length) && length >= resource.stripOffset && !incoming.incoming.headers['content-encoding'];
    response.writeHead(200, { 'cache-control': 'private, no-store', 'content-type': 'video/mp2t',
      ...(known ? { 'content-length': String(length - resource.stripOffset), 'accept-ranges': 'bytes' } : { 'accept-ranges': 'none' }) });
    response.end(); return;
  }
  if (request.method === 'HEAD') {
    // Probe a segment once; the same body inspection is used by GET below.
  }
  if (incoming.incoming.statusCode < 200 || incoming.incoming.statusCode >= 300) {
    response.writeHead(incoming.incoming.statusCode, responseValues(incoming.incoming));
    await writeStream(response, incoming.incoming, record.controller.signal);
    return;
  }
  const iterator = incoming.incoming[Symbol.asyncIterator]();
  const probe = Buffer.allocUnsafe(64 * 1024);
  let length = 0, offset = null, decided = false, ended = false, overflow = Buffer.alloc(0);
  while (!decided && length < 64 * 1024) {
    if (record.controller.signal.aborted) throw signalError(record.controller.signal);
    const row = await iterator.next();
    if (row.done) { ended = true; break; }
    const chunk = row.value;
    const copyLength = Math.min(chunk.length, probe.length - length);
    chunk.copy(probe, length, 0, copyLength);
    if (copyLength < chunk.length) overflow = chunk.subarray(copyLength);
    length += copyLength;
    const bytes = probe.subarray(0, length);
    if (length >= 8) {
      const firstType = typeAtSafe(bytes, 4), firstSize = bytes.readUInt32BE(0);
      if (['ftyp', 'styp', 'moof', 'mdat', 'emsg', 'sidx', 'free'].includes(firstType) &&
          (firstSize === 0 || firstSize === 1 && length >= 16 || firstSize >= 8)) { decided = true; offset = null; }
    }
    if (length >= 377 && isTransportStream(bytes, 0)) { decided = true; offset = null; }
    if (length >= 64 * 1024) {
      offset = cleanHlsSegment(bytes);
      decided = true;
    }
  }
  const prefix = overflow.length ? Buffer.concat([probe.subarray(0, length), overflow]) : probe.subarray(0, length);
  if (!decided) offset = cleanHlsSegment(prefix);
  const stripped = Number.isInteger(offset) && offset > 0;
  if (resource.stripOffset === undefined) resource.stripOffset = stripped ? offset : 0;
  if (request.method === 'HEAD') {
    incoming.incoming.destroy();
    if (!stripped) response.writeHead(incoming.incoming.statusCode, responseValues(incoming.incoming));
    else {
      const length = Number(incoming.incoming.headers['content-length']);
      const known = Number.isSafeInteger(length) && length >= offset && !incoming.incoming.headers['content-encoding'];
      response.writeHead(200, { 'cache-control': 'private, no-store', 'content-type': 'video/mp2t',
        ...(known ? { 'content-length': String(length - offset), 'accept-ranges': 'bytes' } : { 'accept-ranges': 'none' }) });
    }
    response.end(); return;
  }
  if (stripped && request.headers.range && incoming.incoming.statusCode === 206) {
    incoming.incoming.destroy();
    const full = await upstream(recordFor(record, resource), resource.url, 'GET', {});
    const bytes = await readBody(record, full.incoming, 64 * 1024 * 1024);
    sendBuffer(request, response, bytes.subarray(offset), 'video/mp2t'); return;
  }
  let outputHeaders = responseValues(incoming.incoming, stripped);
  if (stripped) {
    delete outputHeaders['content-range']; delete outputHeaders['content-length'];
    delete outputHeaders['content-encoding']; delete outputHeaders['accept-ranges'];
    outputHeaders['content-type'] = 'video/mp2t';
    const upstreamLength = Number(incoming.incoming.headers['content-length']);
    if (Number.isSafeInteger(upstreamLength) && upstreamLength >= offset && !incoming.incoming.headers['content-encoding']) {
      outputHeaders['content-length'] = String(upstreamLength - offset);
      outputHeaders['accept-ranges'] = 'bytes';
    } else outputHeaders['accept-ranges'] = 'none';
  }
  response.writeHead(stripped ? 200 : incoming.incoming.statusCode, outputHeaders);
  const bodyPrefix = stripped ? prefix.subarray(offset) : prefix;
  if (request.method !== 'HEAD' && bodyPrefix.length) await writeChunk(response, bodyPrefix, record.controller.signal);
  if (!ended) {
    for (;;) {
      if (record.controller.signal.aborted) throw signalError(record.controller.signal);
      const row = await iterator.next();
      if (row.done) break;
      if (request.method !== 'HEAD') await writeChunk(response, row.value, record.controller.signal);
    }
  }
  if (!incoming.incoming.complete) throw failure('MEDIA_UPSTREAM_ERROR');
  response.end();
}

function parseRange(value, total) {
  if (value === undefined) return null;
  const match = /^bytes=(\d*)-(\d*)$/.exec(value);
  if (!match || (!match[1] && !match[2])) return false;
  let start = match[1] ? Number(match[1]) : Math.max(0, total - Number(match[2]));
  let end = match[1] && match[2] ? Number(match[2]) : total - 1;
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || start >= total || end < start) return false;
  end = Math.min(end, total - 1);
  return { start, end };
}

function sendBuffer(request, response, bytes, type) {
  const range = parseRange(request.headers.range, bytes.length);
  const headers = { 'cache-control': 'private, no-store', 'content-type': type, 'accept-ranges': 'bytes' };
  if (range === false) {
    response.writeHead(416, { ...headers, 'content-range': `bytes */${bytes.length}`, 'content-length': 0 });
    response.end();
    return;
  }
  const start = range?.start ?? 0, end = range?.end ?? bytes.length - 1;
  response.writeHead(range ? 206 : 200, { ...headers, 'content-length': end - start + 1,
    ...(range ? { 'content-range': `bytes ${start}-${end}/${bytes.length}` } : {}) });
  if (request.method === 'HEAD') response.end();
  else response.end(bytes.subarray(start, end + 1));
}

function sendCencBytes(request, response, result) {
  if (result.incoming.statusCode !== 206) {
    sendBuffer(request, response, result.bytes, result.type);
    return;
  }
  response.writeHead(206, {
    ...responseValues(result.incoming, true),
    'content-range': result.incoming.headers['content-range'],
    'content-type': result.type,
    'content-length': result.bytes.length,
    'accept-ranges': 'bytes',
  });
  response.end(result.bytes);
}

function sendDocument(request, response, bytes, headers) {
  const range = parseRange(request.headers.range, bytes.length);
  if (range === false) {
    response.writeHead(416, { ...headers, 'content-range': `bytes */${bytes.length}`, 'content-length': 0 });
    response.end();
    return;
  }
  const start = range?.start ?? 0, end = range?.end ?? bytes.length - 1;
  response.writeHead(range ? 206 : 200, { ...headers, 'content-length': end - start + 1,
    ...(range ? { 'content-range': `bytes ${start}-${end}/${bytes.length}` } : {}) });
  if (request.method === 'HEAD') response.end();
  else response.end(bytes.subarray(start, end + 1));
}

function createOwner(input) {
  return { ...input, id: randomBytes(24).toString('base64url'), resources: new Map(), routes: new Map(), hlsIndex: new Map(), dashIndex: new Map(),
    operations: new Set(), isProtectedAddress: input.isProtectedAddress, isProtectedUrl: input.isProtectedUrl, lastErrorCode: null, controller: new AbortController(), tracksByRoute: new Map(), streamInflight: new Map(),
    revoked: false, revoking: null };
}

export function createStreamCleaner({ debug, isProtectedUrl: protectedUrl = url => runtimeTransport.isProtectedSelfUrl(url), isProtectedAddress = (ip, port) => runtimeTransport.isProtectedSelfAddress(ip, port) } = {}) {

  const probes = new Map(), progressive = new Map();
  let retainedBytes = 0;
  const owners = new Map(), sockets = new Set(), active = new Set();
  const agents = { 'http:': new http.Agent({ keepAlive: true }), 'https:': new https.Agent({ keepAlive: true }) };
  let server, starting, closing, rebinding, closed = false, origin;

  function trackOperation(owner, response) {
    const controller = new AbortController();
    const linked = () => controller.abort(owner.controller.signal.reason ?? failure('MEDIA_CANCELLED'));
    if (owner.controller.signal.aborted) linked();
    else owner.controller.signal.addEventListener('abort', linked, { once: true });
    let resolveDone;
    const work = { ...owner, controller, response, owner, done: new Promise(resolve => { resolveDone = resolve; }) };
    active.add(work); owner.operations.add(work);
    response.once('close', () => {
      if (!response.writableFinished && !controller.signal.aborted) controller.abort(failure('MEDIA_CANCELLED'));
    });
    work.finish = () => {
      owner.controller.signal.removeEventListener('abort', linked);
      active.delete(work);
      owner.operations.delete(work);
      resolveDone();
    };
    return work;
  }

  async function start(rebindingOwner = false) {
    if (rebinding && !rebindingOwner) await rebinding;
    if (closed) throw failure('MEDIA_CLOSED');
    if (!starting) {
      const instance = http.createServer({ requestTimeout: 0, keepAliveTimeout: 0, headersTimeout: 0 }, (request, response) => { void handle(request, response); });
      instance.on('connection', socket => { sockets.add(socket); socket.once('close', () => sockets.delete(socket)); });
      instance.on('clientError', (_error, socket) => socket.destroy());
      server = instance;
      starting = new Promise((resolve, reject) => {
        instance.once('error', error => { server = undefined; starting = undefined; reject(error); });
        instance.listen(0, '127.0.0.1', () => {
          instance.removeAllListeners('error');
          instance.on('error', () => {});
          origin = `http://127.0.0.1:${instance.address().port}`;
          resolve();
        });
      });
    }
    await starting;
    if (closed) throw failure('MEDIA_CLOSED');
  }

  async function rebind() {
    if (closed) throw failure('MEDIA_CLOSED');
    if (rebinding) return rebinding;
    rebinding = (async () => {
      const shouldListen = Boolean(server || starting);
      if (starting) await starting.catch(() => {});
      const previous = server;
      server = undefined;
      starting = undefined;
      origin = undefined;
      await Promise.all([...owners.values()].map(revoke));
      for (const socket of sockets) socket.destroy();
      if (previous?.listening) {
        await new Promise(resolve => previous.close(() => resolve())).catch(() => {});
      }
      if (shouldListen && !closed) await start(true);
    })();
    try { await rebinding; }
    finally { rebinding = undefined; }
  }

  // Only indexed child URLs rotate. Root playback routes stay valid until release.
  function indexResource(owner, index, key, id) {
    index.delete(key);
    index.set(key, id);
    if (index.size > 16_384) {
      const [oldKey, oldId] = index.entries().next().value;
      index.delete(oldKey);
      owner.resources.delete(oldId);
      owner.routes.delete(oldId);
      owner.tracksByRoute.delete(oldId);
    }
  }

  function releaseProgressive(resource) {
    retainedBytes -= progressive.get(resource) ?? 0;
    progressive.delete(resource);
    resource.progressiveStream = null;
  }

  function token(owner) { return randomBytes(24).toString('base64url'); }

  function addResource(owner, spec, kind, route) {
    const id = token(owner);
    owner.resources.set(id, { ...spec, kind, route });
    return id;
  }

  function hlsUrl(owner, spec) {
    const state = owner.owner ?? owner;
    const route = spec.format === 'hls' ? 'pl' : spec.format === 'binary' ? 'binary' : 'seg';
    const headers = spec.headers ?? state.headers;
    const key = `${route}\0${spec.url}\0${spec.hlsVariables ? stringifyJSONValue(spec.hlsVariables) : ''}\0${canonicalHeadersKey(headers)}`;
    const existing = state.hlsIndex.get(key);
    const id = existing && state.resources.has(existing) ? existing : addResource(state, { ...spec, headers }, 'hls', route);
    indexResource(state, state.hlsIndex, key, id);
    return `${origin}/hls/${state.id}/${id}/${route}`;
  }

  function dashUrl(owner, spec) {
    owner = owner.owner ?? owner;
    if (spec.resources) {
      const headers = spec.headers ?? owner.headers;
      const key = `group\0${stringifyJSONValue(spec.resources.map(row => [row.path, row.url, Boolean(row.template)]))}\0${canonicalHeadersKey(headers)}`;
      const existing = owner.dashIndex.get(key);
      if (existing && owner.routes.has(existing)) return `${origin}/cenc/${owner.id}/${existing}/`;
      const id = token(owner), resources = new Map(), templates = [];
      const rendition = { group: true, resources, templates, initPromise: null, initResource: null };
      for (const row of spec.resources) {
        if (resources.has(row.path)) throw failure('MEDIA_MANIFEST_INVALID');
        const resource = { url: row.url, headers, kind: 'cenc', route: 'resource', renditionId: id, rendition };
        if (/(?:^|[\/. _-])(?:init|initialization)(?:[\/. _-]|$)/i.test(new URL(row.url).pathname))
          rendition.initResource = resource;
        if (row.template) templates.push({ resolve: compileDASHTemplate(row.url, row.path), path: row.path, resource });
        else resources.set(row.path, resource);
      }
      owner.routes.set(id, rendition); indexResource(owner, owner.dashIndex, key, id);
      return `${origin}/cenc/${owner.id}/${id}/`;
    }
    const kind = spec.format === 'dash' ? 'cenc-manifest' : spec.format === 'binary' ? 'binary' : 'cenc';
    const headers = spec.headers ?? owner.headers;
    const route = kind === 'cenc' ? 'segment' : kind;
    const key = `${kind}\0${spec.url}\0${canonicalHeadersKey(headers)}`;
    const existing = owner.dashIndex.get(key);
    const id = existing && owner.resources.has(existing) ? existing : addResource(owner,
      { ...spec, headers, ...(kind === 'cenc' ? { renditionId: null } : {}) }, kind, route);
    const resource = owner.resources.get(id);
    if (kind === 'cenc') resource.renditionId = id;
    indexResource(owner, owner.dashIndex, key, id);
    return `${origin}/cenc/${owner.id}/${id}`;
  }


  async function rewriteManifest(owner, resource, incoming, url, format) {
    const text = await readManifestText(owner, incoming, readBody);
    const body = Buffer.from(rewriteManifestDocument(text, url, format, resource, { owner, clearKeys: owner.clearKeys, hlsUrl: (target, spec) => hlsUrl(target, { ...spec, headers: spec.headers ?? resource.headers }), dashUrl: (target, spec) => dashUrl(target, { ...spec, headers: spec.headers ?? resource.headers }) }));
    const headers = { 'cache-control': 'private, no-store',
      'content-type': format === 'hls' ? 'application/vnd.apple.mpegurl' : 'application/dash+xml',
      'accept-ranges': 'bytes' };
    if (format === 'hls') return { body, headers };
    return { body, headers };
  }

  function resolveCencResource(owner, routeId, suffix) {
    const row = owner.resources.get(routeId);
    if (row) {
      const allowed = row.route === 'mpd' ? suffix === 'manifest.mpd'
        : row.route === 'stream' ? suffix === 'stream.mp4' : suffix === undefined;
      return allowed ? row : null;
    }
    const group = owner.routes.get(routeId);
    if (!group?.group || suffix === undefined) return null;
    const direct = group.resources.get(suffix);
    if (direct) return direct;
    for (const template of group.templates) {
      const url = template.resolve(suffix);
      if (url) return { ...template.resource, url, entry: template.resource };
    }
    return null;
  }

  const readCencResource = createCencResourceReader({ failure, upstream, clientForwarded, readBody,
    decryptProgressiveCencMp4, transformCencInitSegment, cencTrexSampleSizes, decryptCencMediaSegment });

  function loadProgressiveStream(owner, resource) {
    if (resource.progressiveStream) return resource.progressiveStream;
    const ownerRecord = recordFor({ ...owner, owner, controller: owner.controller }, resource);
    const promise = (async () => {
      const { incoming } = await upstream(ownerRecord, resource.url, 'GET', {});
      if (incoming.statusCode < 200 || incoming.statusCode >= 300) {
        if (resource.progressiveStream === promise) resource.progressiveStream = null;
        const errorBody = await readErrorBodyBounded(ownerRecord, incoming);
        return { statusCode: incoming.statusCode,
          headers: { ...responseValues(incoming, true), 'content-length': String(errorBody.length) }, errorBody };
      }
      const bytes = await readBody(ownerRecord, incoming, 512 * 1024 * 1024);
      const atomList = importCencBoxes(bytes, failure);
      const hasMoov = atomList.some(box => box.type === 'moov');
      const hasFtyp = atomList.some(box => box.type === 'ftyp');
      const hasMdat = atomList.some(box => box.type === 'mdat');
      const hasMoof = atomList.some(box => box.type === 'moof');
      if (hasFtyp && hasMoov && hasMdat && !hasMoof) {
        return { statusCode: 200, type: 'video/mp4',
          bytes: await decryptProgressiveCencMp4(bytes, owner.clearKeys,
            { signal: ownerRecord.controller.signal, inPlace: true }) };
      }
      const transformed = transformCencInitSegment(bytes, { inPlace: true });
      const trexSizes = cencTrexSampleSizes(bytes);
      return { statusCode: 200, type: 'video/mp4',
        bytes: decryptCencMediaSegment(transformed.bytes, transformed.tracks, owner.clearKeys,
          { signal: ownerRecord.controller.signal, trexSizes }) };
    })();
    resource.progressiveStream = promise;
    promise.then(result => {
      if (resource.progressiveStream !== promise || !result.bytes) return;
      progressive.set(resource, result.bytes.length);
      retainedBytes += result.bytes.length;
      while (retainedBytes > 64 * 1024 * 1024) releaseProgressive(progressive.keys().next().value);
    }, () => { if (resource.progressiveStream === promise) releaseProgressive(resource); });
    return promise;
  }

  async function serveResource(owner, work, request, response, resource) {
    if (resource.route === 'seg') {
      await writeHlsSegment(work, request, response, resource);
      return;
    }
    if (resource.kind === 'cenc' && resource.route === 'stream') {
      if (work.controller.signal.aborted) throw signalError(work.controller.signal);
      const cached = await awaitWithSignal(loadProgressiveStream(owner, resource), work.controller.signal);
      if (cached.statusCode < 200 || cached.statusCode >= 300) {
        response.writeHead(cached.statusCode, cached.headers);
        if (request.method === 'HEAD') response.end();
        else response.end(cached.errorBody);
        return;
      }
      sendBuffer(request, response, cached.bytes, cached.type);
      return;
    }
    if (resource.kind === 'cenc') {
      let result;
      const entry = resource.entry ?? resource;
      const rangeHeaders = clientForwarded(request);
      const inflightKey = `${resource.url}\n${canonicalHeadersKey(resource.headers ?? owner.headers)}\n${String(rangeHeaders.range ?? '')}\n${String(rangeHeaders['if-range'] ?? '')}`;
      const rendition = resource.rendition;
      if (request.method === 'GET' && rendition?.initResource && resource !== rendition.initResource) {
        if (!rendition.initPromise) {
          const initEntry = rendition.initResource;
          const sharedWork = { ...work, controller: owner.controller };
          let resolveDone;
          sharedWork.done = new Promise(resolve => { resolveDone = resolve; });
          owner.operations.add(sharedWork);
          const initOperation = (async () => {
            try {
              const value = await readCencResource(recordFor(sharedWork, initEntry), initEntry, 'GET', { headers: {} });
              initEntry.cachedResult = value;
              return value;
            } finally { owner.operations.delete(sharedWork); resolveDone(); }
          })();
          rendition.initPromise = initOperation.catch(error => { rendition.initPromise = null; throw error; });
        }
        await awaitWithSignal(rendition.initPromise, work.controller.signal);
      }
      if (request.method === 'GET' && resource === rendition?.initResource && entry.cachedResult) result = entry.cachedResult;
      else if (request.method === 'GET' && owner.streamInflight.has(inflightKey))
        result = await awaitWithSignal(owner.streamInflight.get(inflightKey), work.controller.signal);
      else {
        if (request.method === 'GET') {
          const sharedWork = { ...work, controller: owner.controller };
          const operation = readCencResource(recordFor(sharedWork, resource), resource, request.method, request);
          owner.streamInflight.set(inflightKey, operation);
          try {
            result = await awaitWithSignal(operation, work.controller.signal);
            if (resource === rendition?.initResource) entry.cachedResult = result;
          }
          finally { if (owner.streamInflight.get(inflightKey) === operation) owner.streamInflight.delete(inflightKey); }
        } else result = await readCencResource(recordFor(work, resource), resource, request.method, request);
      }
      if (result.incoming.statusCode < 200 || result.incoming.statusCode >= 300) {
        response.writeHead(result.incoming.statusCode, responseValues(result.incoming));
        if (request.method === 'HEAD') { result.incoming.resume(); response.end(); }
        else await pipeline(result.incoming, response, { signal: work.controller.signal });
        return;
      }
      if (request.method === 'HEAD') {
        result.incoming.resume();
        const headers = responseValues(result.incoming, true);
        // Rewritten CENC sizes are not the encrypted upstream sizes.
        response.writeHead(result.incoming.statusCode, { ...headers, 'accept-ranges': 'bytes',
          'content-type': result.incoming.headers['content-type'] ?? 'video/mp4' });
        response.end();
      } else sendCencBytes(request, response, result);
      return;
    }
    const format = resource.format ?? formatOf(resource.url);
    const unknown = resource.route === 'probe' || !format;
    const range = request.headers.range;
    const nonzeroRange = typeof range === 'string' && (/^bytes=\d+-/.test(range) && !/^bytes=0-/.test(range) || /^bytes=-\d+$/.test(range));
    if (unknown && ['GET', 'HEAD'].includes(request.method) && resource.detectedFormat === 'hls') {
      const { incoming, url } = await upstream(recordFor(work, resource), resource.url, 'GET', {});
      const result = await rewriteManifest(work, resource, incoming, url, 'hls');
      sendDocument(request, response, result.body, result.headers);
      return;
    }
    if (unknown && request.method === 'GET' && resource.detectedFormat === 'direct') {
      const { incoming } = await upstream(recordFor(work, resource), resource.url, 'GET', clientForwarded(request));
      response.writeHead(incoming.statusCode, responseValues(incoming));
      await writeStream(response, incoming, work.controller.signal);
      return;
    }
    const upstreamMethod = format === 'hls' && request.method === 'HEAD' ? 'GET' : request.method;
    const forwarded = unknown && request.method === 'GET' && !nonzeroRange ? clientForwarded(request)
      : format === 'hls' ? {} : clientForwarded(request);
    let { incoming, url } = await upstream(recordFor(work, resource), resource.url, upstreamMethod, forwarded);
    const contentType = incoming.headers['content-type'] ?? '';
    const detected = manifestFormat(url, contentType, format ?? '') || (hlsContentType(contentType) ? 'hls' : '');
    if (request.method === 'HEAD') {
      if (detected === 'hls') resource.detectedFormat = 'hls';
      else if (/^(?:video|audio)\//i.test(contentType)) resource.detectedFormat = 'direct';
      incoming.destroy();
      response.writeHead(incoming.statusCode, responseValues(incoming, detected === 'hls'));
      response.end();
      return;
    }
    if (detected === 'hls' && (incoming.statusCode === 200 || incoming.statusCode === 206)) {
      resource.detectedFormat = 'hls';
      const contentRange = /^bytes 0-(\d+)\/(\d+)$/.exec(String(incoming.headers['content-range'] ?? ''));
      const full206 = incoming.statusCode === 206 && contentRange && Number(contentRange[1]) + 1 === Number(contentRange[2]);
      if (incoming.statusCode === 200 || full206) {
        const result = await rewriteManifest(work, resource, incoming, url, 'hls');
        sendDocument(request, response, result.body, result.headers);
        return;
      }
      incoming.destroy();
      ({ incoming, url } = await upstream(recordFor(work, resource), resource.url, 'GET', {}));
      const result = await rewriteManifest(work, resource, incoming, url, 'hls');
      sendDocument(request, response, result.body, result.headers);
      return;
    }
    if (unknown && /^(?:video|audio)\//i.test(contentType) && !detected) resource.detectedFormat = 'direct';
    if (!unknown && detected && incoming.statusCode === 200) {
      const result = await rewriteManifest(work, resource, incoming, url, detected);
      sendDocument(request, response, result.body, result.headers);
      return;
    }
    if (unknown && !nonzeroRange && (incoming.statusCode === 200 || incoming.statusCode === 206) &&
        !/^(?:video|audio)\//i.test(contentType)) {
      const contentRange = /^bytes 0-(\d+)\/(\d+)$/.exec(String(incoming.headers['content-range'] ?? ''));
      const iterator = incoming[Symbol.asyncIterator]();
      const prefix = [];
      let prefixLength = 0;
      while (prefixLength < 10) {
        const row = await iterator.next();
        if (row.done) break;
        const chunk = Buffer.from(row.value);
        prefix.push(chunk); prefixLength += chunk.length;
      }
      const first = Buffer.concat(prefix, prefixLength);
      if (first.toString('utf8').replace(/^\uFEFF/, '').trimStart().startsWith('#EXTM3U')) {
        resource.detectedFormat = 'hls';
        const full = incoming.statusCode === 200 || contentRange && Number(contentRange[1]) + 1 === Number(contentRange[2]);
        if (!full) {
          incoming.destroy();
          ({ incoming, url } = await upstream(recordFor(work, resource), resource.url, 'GET', {}));
          const result = await rewriteManifest(work, resource, incoming, url, 'hls');
          sendDocument(request, response, result.body, result.headers);
          return;
        }
        const chunks = [...prefix]; let size = prefixLength;
        for (;;) {
          const row = await iterator.next(); if (row.done) break;
          const chunk = Buffer.from(row.value); size += chunk.length;
          if (size > 8 * 1024 * 1024) throw failure('MEDIA_BODY_LIMIT');
          chunks.push(chunk);
        }
        if (!incoming.complete) throw failure('MEDIA_UPSTREAM_ERROR');
        const body = Buffer.from(rewriteManifestDocument(decodeManifest(Buffer.concat(chunks, size)), url, 'hls', resource,
          { owner: work, clearKeys: work.clearKeys,
            hlsUrl: (target, spec) => hlsUrl(target, { ...spec, headers: spec.headers ?? resource.headers }),
            dashUrl: (target, spec) => dashUrl(target, { ...spec, headers: spec.headers ?? resource.headers }) }));
        sendDocument(request, response, body, { 'cache-control': 'private, no-store',
          'content-type': 'application/vnd.apple.mpegurl', 'accept-ranges': 'bytes' });
        return;
      }
      resource.detectedFormat = 'direct';
      response.writeHead(incoming.statusCode, responseValues(incoming));
      if (first.length) await writeChunk(response, first, work.controller.signal);
      for (;;) { const row = await iterator.next(); if (row.done) break; await writeChunk(response, row.value, work.controller.signal); }
      if (!incoming.complete) throw failure('MEDIA_UPSTREAM_ERROR');
      response.end();
      return;
    }
    response.writeHead(incoming.statusCode, responseValues(incoming));
    await pipeline(incoming, response, { signal: work.controller.signal });
  }

  async function handle(request, response) {
    if (closed) { writeError(response, 410, 'MEDIA_CLOSED'); return; }
    if (!['GET', 'HEAD'].includes(request.method) || request.headers['transfer-encoding'] ||
        Number(request.headers['content-length'] ?? 0) !== 0) {
      response.setHeader('allow', 'GET, HEAD'); writeError(response, 405, 'MEDIA_METHOD_NOT_ALLOWED'); return;
    }
    const path = String(request.url ?? '').split('?', 1)[0];
    const hls = /^\/hls\/([A-Za-z0-9_-]{32})\/([A-Za-z0-9_-]{32})\/(?:index\.m3u8|pl|seg|binary|probe)$/.exec(path);
    const cenc = /^\/cenc\/([A-Za-z0-9_-]{32})\/([A-Za-z0-9_-]{32})(?:\/(.*))?$/.exec(path);
    const owner = owners.get(hls?.[1] ?? cenc?.[1]);
    if (!owner || owner.revoked) { writeError(response, 404, 'MEDIA_NOT_FOUND'); return; }

    const resource = hls ? owner.resources.get(hls[2]) : resolveCencResource(owner, cenc[2], cenc[3]);
    if (hls && (!resource || !['pl', 'seg', 'binary', 'probe'].includes(resource.route))) { writeError(response, 404, 'MEDIA_NOT_FOUND'); return; }
    if (!resource) { writeError(response, 404, 'MEDIA_NOT_FOUND'); return; }
    const work = trackOperation(owner, response);
    try {
      if (resource.kind === 'cenc-manifest') {
        const { incoming, url } = await upstream(recordFor(work, resource), resource.url, request.method);
        if (incoming.statusCode < 200 || incoming.statusCode >= 300) {
          response.writeHead(incoming.statusCode, responseValues(incoming));
          if (request.method === 'HEAD') { incoming.resume(); response.end(); }
          else await pipeline(incoming, response, { signal: work.controller.signal });
          return;
        }
        if (request.method === 'HEAD') {
          incoming.resume();
          response.writeHead(incoming.statusCode, { ...responseValues(incoming, true), 'content-type': 'application/dash+xml' });
          response.end(); return;
        }
        const result = await rewriteManifest(work, resource, incoming, url, 'dash');
        sendDocument(request, response, result.body, result.headers);
      } else await serveResource(owner, work, request, response, resource);
    } catch (error) {
      const code = typeof error?.code === 'string' && error.code.startsWith('MEDIA_') ? error.code : 'MEDIA_UPSTREAM_ERROR';
      if (code !== 'MEDIA_CANCELLED' && code !== 'MEDIA_CLOSED') owner.lastErrorCode = code;
      writeError(response, code === 'MEDIA_UPSTREAM_TIMEOUT' ? 504 : 502, code);
    } finally { work.finish(); }
  }

  async function revoke(owner) {
    if (!owner.revoking) {
      owner.revoked = true;
      const streamWorks = [...owner.resources.values()].map(resource => {
        const promise = resource.progressiveStream;
        releaseProgressive(resource);
        return promise;
      }).filter(Boolean);
      owner.controller.abort(failure('MEDIA_CANCELLED'));
      for (const operation of owner.operations) {
        operation.controller.abort(failure('MEDIA_CANCELLED'));
        if (!operation.response.destroyed) operation.response.destroy();
      }
      owner.revoking = (async () => {
        await Promise.all([...owner.operations].map(operation => operation.done));
        await Promise.allSettled([...streamWorks, ...owner.streamInflight.values()]);
        owner.streamInflight.clear();
        for (const resource of owner.resources.values()) { resource.inFlight = null; resource.cachedResult = null; }
        for (const group of owner.routes.values()) {
          group.initPromise = null;
          for (const resource of group.resources.values()) { resource.inFlight = null; resource.cachedResult = null; }
          for (const template of group.templates) { template.resource.inFlight = null; template.resource.cachedResult = null; }
        }
        owner.resources.clear(); owner.routes.clear(); owner.tracksByRoute.clear(); owner.hlsIndex.clear(); owner.dashIndex.clear();
        owners.delete(owner.id);
      })();
    }
    await owner.revoking;
  }

  async function probeUnknownCandidate(candidate, scope) {
    if (closed) throw failure('MEDIA_CLOSED');
    const owner = { agents, scope, isProtectedAddress, isProtectedUrl: protectedUrl, controller: new AbortController() };
    const work = readProbe(candidate, owner);
    probes.set(owner, work);
    try { return await work; }
    finally { probes.delete(owner); }
  }

  async function readProbe(candidate, owner) {
    const first = await upstream({ owner, controller: owner.controller, headers: candidate.headers }, candidate.url, 'GET', { range: 'bytes=0-511' });
    let incoming = first.incoming, finalUrl = first.url, responseMethod = 'GET';
    if (incoming.statusCode === 405 || incoming.statusCode === 416) {
      incoming.destroy();
      const head = await upstream({ owner, controller: owner.controller, headers: candidate.headers }, candidate.url, 'HEAD', {});
      incoming = head.incoming; finalUrl = head.url; responseMethod = 'HEAD';
      if ([405, 416, 501].includes(incoming.statusCode)) {
        incoming.destroy();
        const fallback = await upstream({ owner, controller: owner.controller, headers: candidate.headers }, candidate.url, 'GET', {});
        incoming = fallback.incoming; finalUrl = fallback.url; responseMethod = 'GET';
      }
    }
    const status = incoming.statusCode;
    const contentType = String(incoming.headers['content-type'] ?? '').split(';', 1)[0].trim().toLowerCase();
    const contentRange = /^bytes\s+\d+-\d+\/(\d+)$/i.exec(String(incoming.headers['content-range'] ?? ''));
    const unsatisfiedRange = /^bytes\s+\*\/(\d+)$/i.exec(String(incoming.headers['content-range'] ?? ''));
    const totalBytes = contentRange ? Number(contentRange[1]) : unsatisfiedRange ? Number(unsatisfiedRange[1]) : Number(incoming.headers['content-length']);
    const acceptRanges = String(incoming.headers['accept-ranges'] ?? '').toLowerCase() === 'bytes' || Boolean(contentRange);
    const chunks = [];
    if (status !== 405 && status !== 416 && status !== 501 && status !== 304 && responseMethod !== 'HEAD') {
      let size = 0;
      for await (const chunk of incoming) {
        const part = Buffer.from(chunk.subarray(0, Math.max(0, 512 - size)));
        chunks.push(part); size += part.length;
        if (size >= 512) break;
      }
      incoming.destroy();
    } else incoming.destroy();
    const prefix = Buffer.concat(chunks).subarray(0, 512).toString('utf8').replace(/^\uFEFF/, '').trimStart();
    const hls = hlsContentType(contentType) || /^#EXTM3U/i.test(prefix);
    const dash = /<MPD(?:\s|>)/i.test(prefix) || /dash\+xml/i.test(contentType) && /<MPD/i.test(prefix);
    const direct = /^(?:video|audio)\//i.test(contentType) ||
      Boolean(Number.isSafeInteger(totalBytes) && totalBytes > 0 && status >= 200 && status < 300);
    return { format: hls ? 'hls' : dash ? 'dash' : direct ? 'direct' : 'unknown',
      probeMeta: { contentType, totalBytes: Number.isSafeInteger(totalBytes) && totalBytes >= 0 ? totalBytes : null,
        acceptRanges, finalUrl, statusCode: status } };
  }

  async function cleanPlayPayload(play, { scope } = {}) {
    if (!play || typeof play !== 'object' || Array.isArray(play)) throw failure('MEDIA_INVALID_PLAY');
    const topHeaders = normalizeHeaders(play.header, play.headers);
    const { candidates, fromObjects } = normalizedCandidates(play, topHeaders);
    const drm = play.drm;
    const isClearKey = clearKeyType(drm);
    if (drm != null && !isClearKey) {
      const passthrough = fromObjects ? candidates.map(c => ({ name: c.name, url: c.url, headers: playableHeaders(c.headers) }))
        : { ...play, url: play.url, header: {}, headers: playableHeaders(topHeaders) };
      return { play: fromObjects ? { ...play, url: passthrough, header: {}, headers: {} } : passthrough, ownerId: null, lastError: () => null,
        format: classifyMediaFormat(candidates[0]?.url ?? '', play.format), probeMeta: null, release() {} };
    }
    const classified = await Promise.all(candidates.map(async candidate => {
      const hinted = classifyMediaFormat(candidate.url, play.format);
      if (isClearKey || hinted !== 'unknown') return { ...candidate, format: hinted, probeMeta: null };
      const probe = await probeUnknownCandidate(candidate, scope && typeof scope === 'object' ? scope : {});
      return { ...candidate, ...probe };
    }));
    const needsOwner = classified.some(c => isClearKey || c.format === 'hls');
    if (!needsOwner) {
      const payload = fromObjects ? classified.map(c => ({ name: c.name, url: c.url, headers: playableHeaders(c.headers) }))
        : { ...play, url: play.url, header: {}, headers: playableHeaders(topHeaders) };
      return { play: fromObjects ? { ...play, url: payload, header: {}, headers: {} } : payload, ownerId: null, lastError: () => null,
        format: classified[0]?.format ?? 'direct', probeMeta: classified[0]?.probeMeta ?? null, release() {} };
    }
    const clearKeys = isClearKey ? parseClearKeys(drm) : undefined;
    await start();
    if (closed) throw failure('MEDIA_CLOSED');
    const owner = createOwner({ headers: topHeaders, isProtectedAddress, isProtectedUrl: protectedUrl,
      scope: scope && typeof scope === 'object' ? Object.freeze({ ...scope }) : Object.freeze({}), drm, clearKeys,
      format: play.format });
    owner.agents = agents;
    owners.set(owner.id, owner);
    const outputEntries = [];
    for (const candidate of classified) {
      const { name, url, headers, format } = candidate;
      if (!isClearKey && (format === 'direct' || format === 'dash')) {
        outputEntries.push({ name, url, headers: playableHeaders(headers) });
      } else if (!isClearKey && format === 'hls') {
        const id = addResource(owner, { url, format: 'hls', headers }, 'hls', 'pl');
        outputEntries.push({ name: name || '清洗m3u8', url: `${origin}/hls/${owner.id}/${id}/index.m3u8`, upstreamUrl: url, headers: {} },
          { name: 'raw', url, headers: playableHeaders(headers) });
      } else if (!isClearKey && format === 'unknown') {
        outputEntries.push({ name: name || '未知流', url, headers: playableHeaders(headers) });
      } else if (isClearKey && format === 'dash') {
        const id = addResource(owner, { url, format: 'dash', headers }, 'cenc-manifest', 'mpd');
        outputEntries.push({ name: name || '解密流', url: `${origin}/cenc/${owner.id}/${id}/manifest.mpd`, upstreamUrl: url, headers: {} },
          { name: 'raw', url, headers: playableHeaders(headers) });
      } else {
        const id = addResource(owner, { url, headers, progressiveStream: null }, 'cenc', 'stream');
        owner.resources.get(id).renditionId = id;
        outputEntries.push({ name: name || '解密流', url: `${origin}/cenc/${owner.id}/${id}/stream.mp4`, upstreamUrl: url, headers: {} },
          { name: 'raw', url, headers: playableHeaders(headers) });
      }
    }
    let released = false;
    return { play: { ...play, url: outputEntries, header: {}, headers: {} }, ownerId: owner.id,
      format: classified.some(item => item.format === 'hls') ? 'hls' : classified[0]?.format ?? 'unknown',
      probeMeta: classified[0]?.probeMeta ?? null, lastError: () => owner.lastErrorCode, release() {
      if (released) return Promise.resolve();
      released = true;
      return revoke(owner);
    } };
  }

  return {
    cleanPlayPayload,
    rebind,
    diagnostics() { return { closed, listening: Boolean(server?.listening), activeOwners: owners.size, activeStreams: active.size }; },
    async invalidate(predicate) {
      if (typeof predicate !== 'function') throw failure('MEDIA_INVALID_PREDICATE');
      const matching = [...probes].filter(([owner]) => predicate(owner.scope));
      for (const [owner] of matching) owner.controller.abort(failure('MEDIA_CANCELLED'));
      await Promise.allSettled(matching.map(([, work]) => work));
      await Promise.all([...owners.values()].filter(owner => predicate(owner.scope)).map(revoke));
    },
    close() {
      if (!closing) closing = (async () => {
        closed = true;
        for (const owner of probes.keys()) owner.controller.abort(failure('MEDIA_CLOSED'));
        await Promise.allSettled([...probes.values()]);
        if (rebinding) await rebinding.catch(() => {});
        if (starting) await starting.catch(() => {});
        await Promise.all([...owners.values()].map(revoke));
        for (const agent of Object.values(agents)) agent.destroy();
        if (server?.listening) {
          const done = new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
          for (const socket of sockets) socket.destroy();
          await done;
        }
      })();
      return closing;
    },
  };
}
