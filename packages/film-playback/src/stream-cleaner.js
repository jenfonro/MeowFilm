import http from 'node:http';
import https from 'node:https';
import { randomBytes } from 'node:crypto';
import { pipeline } from 'node:stream/promises';
import { brotliDecompress, gunzip, inflate } from 'node:zlib';
import { promisify } from 'node:util';
import {
  compileDASHTemplate,
  decodeManifest,
  elements,
  localName,
  manifestFormat,
  parseXML,
  rewriteDASH,
  rewriteHLS,
  serializeXMLChunks,
} from '@meowfilm/runtime-bridge/media-manifest';
import {
  cencTrexSampleSizes,
  decryptCencMediaSegment,
  decryptProgressiveCencMp4,
  parseClearKeys,
  transformCencInitSegment,
} from './cenc-decrypt.js';

const decompress = {
  br: promisify(brotliDecompress),
  deflate: promisify(inflate),
  gzip: promisify(gunzip),
};
const redirectStatuses = new Set([301, 302, 303, 307, 308]);
const transportHeaders = new Set(['connection', 'content-length', 'host', 'keep-alive', 'te', 'trailer',
  'transfer-encoding', 'upgrade']);
const responseHeaders = ['accept-ranges', 'content-encoding', 'content-length', 'content-range',
  'content-type', 'date', 'etag', 'expires', 'last-modified'];
const forwardedRequestHeaders = ['if-modified-since', 'if-none-match', 'if-range', 'range'];
const maxRedirects = 10;

function failure(code) { return Object.assign(new Error(code), { code }); }

function parseAddress(value, base) {
  let url;
  try { url = new URL(value, base); } catch { throw failure('MEDIA_INVALID_URL'); }
  if (!['http:', 'https:'].includes(url.protocol)) throw failure('MEDIA_INVALID_URL');
  url.hash = '';
  return url;
}

function normalizeHeaders(...sources) {
  const result = Object.create(null);
  for (const source of sources) {
    if (source === undefined || source === null) continue;
    if (!source || typeof source !== 'object' || Array.isArray(source)) throw failure('MEDIA_INVALID_HEADERS');
    for (const [rawName, value] of Object.entries(source)) {
      const name = rawName.toLowerCase();
      if (typeof value !== 'string') {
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

function normalizedCandidates(play) {
  let value = play.url ?? play.playUrl ?? play.play_url;
  const candidates = [];
  const add = (name, rawUrl) => {
    if (typeof rawUrl !== 'string' || !/^https?:\/\//i.test(rawUrl) || /[\u0000-\u0020\u007f]/.test(rawUrl)) return;
    const url = parseAddress(rawUrl).href;
    candidates.push({ name: typeof name === 'string' ? name : '', url });
  };
  if (typeof value === 'string') add('', value);
  else if (Array.isArray(value)) {
    if (value.every(item => typeof item === 'string')) {
      const alternating = value.length > 0 && value.length % 2 === 0 && value.every((item, index) =>
        index % 2 === 0 ? !/^https?:\/\//i.test(item) : /^https?:\/\//i.test(item));
      if (alternating) {
        for (let index = 0; index < value.length; index += 2) add(value[index], value[index + 1]);
      } else value.forEach(item => add('', item));
    } else {
      for (const item of value) {
        if (item && typeof item === 'object' && !Array.isArray(item)) add(item.name ?? item.label, item.url ?? item.playUrl);
      }
    }
  }
  if (!candidates.length) throw failure('MEDIA_UNAVAILABLE');
  return candidates;
}

function formatOf(url, format) { return manifestFormat(url, '', typeof format === 'string' ? format : ''); }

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
    const timer = setTimeout(() => request.destroy(failure('MEDIA_UPSTREAM_TIMEOUT')), 30_000);
    timer.unref?.();
    const cancel = () => request.destroy(signalError(record.controller.signal));
    if (record.controller.signal.aborted) cancel();
    else record.controller.signal.addEventListener('abort', cancel, { once: true });
    request.once('response', incoming => {
      clearTimeout(timer);
      const removeAbort = () => record.controller.signal.removeEventListener('abort', cancel);
      incoming.once('close', removeAbort);
      incoming.once('end', removeAbort);
      resolve(incoming);
    });
    request.once('error', error => {
      clearTimeout(timer);
      record.controller.signal.removeEventListener('abort', cancel);
      reject(record.controller.signal.reason ?? (error?.code?.startsWith('MEDIA_') ? error : failure('MEDIA_UPSTREAM_ERROR')));
    });
    request.end();
  });
}

async function upstream(record, rawUrl, method, forwarded = {}) {
  let url = parseAddress(rawUrl);
  const seen = new Set();
  for (let redirects = 0; ; redirects++) {
    if (seen.has(url.href) || redirects > maxRedirects) throw failure('MEDIA_REDIRECT_ERROR');
    seen.add(url.href);
    const headers = { ...record.headers, 'accept-encoding': 'identity', ...forwarded };
    const incoming = await requestUpstream({ ...record, headers }, url, method);
    if (!redirectStatuses.has(incoming.statusCode)) return { incoming, url: url.href };
    const location = incoming.headers.location;
    incoming.destroy();
    if (!location) throw failure('MEDIA_REDIRECT_ERROR');
    url = parseAddress(location, url);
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
    if (size > limit) throw failure('MEDIA_BODY_LIMIT');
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

async function manifestText(record, incoming) {
  let bytes = await readBody(record, incoming, 8 * 1024 * 1024);
  const encoding = String(incoming.headers['content-encoding'] ?? '').trim().toLowerCase();
  if (encoding && encoding !== 'identity') {
    if (!Object.hasOwn(decompress, encoding)) throw failure('MEDIA_MANIFEST_UNSUPPORTED');
    bytes = await decompress[encoding](bytes);
  }
  try { return decodeManifest(bytes); } catch { throw failure('MEDIA_MANIFEST_INVALID'); }
}

function removeDashContentProtection(document) {
  const visit = node => {
    if (!Array.isArray(node.children)) return;
    node.children = node.children.filter(child => !child.name || localName(child) !== 'ContentProtection');
    for (const child of elements(node)) visit(child);
  };
  visit(document);
  return [...serializeXMLChunks(document)].join('');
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

async function writeHlsSegment(record, request, response, resource) {
  const incoming = await upstream(record, resource.url, request.method, clientForwarded(request));
  if (request.method === 'HEAD') {
    response.writeHead(incoming.incoming.statusCode, responseValues(incoming.incoming));
    response.end();
    return;
  }
  if (incoming.incoming.statusCode < 200 || incoming.incoming.statusCode >= 300) {
    response.writeHead(incoming.incoming.statusCode, responseValues(incoming.incoming));
    await writeStream(response, incoming.incoming, record.controller.signal);
    return;
  }
  const iterator = incoming.incoming[Symbol.asyncIterator]();
  const chunks = [];
  let length = 0, offset = null, decided = false, ended = false;
  while (!decided && length < 64 * 1024) {
    if (record.controller.signal.aborted) throw signalError(record.controller.signal);
    const row = await iterator.next();
    if (row.done) { ended = true; break; }
    const chunk = Buffer.from(row.value);
    chunks.push(chunk); length += chunk.length;
    const bytes = Buffer.concat(chunks, length);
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
  const prefix = Buffer.concat(chunks, length);
  if (!decided) offset = cleanHlsSegment(prefix);
  const stripped = Number.isInteger(offset) && offset > 0;
  let outputHeaders = responseValues(incoming.incoming, stripped);
  if (stripped) {
    delete outputHeaders['content-range']; delete outputHeaders['content-length'];
    delete outputHeaders['content-encoding']; delete outputHeaders['accept-ranges'];
    outputHeaders['content-type'] = 'video/mp2t';
  }
  response.writeHead(stripped ? 200 : incoming.incoming.statusCode, outputHeaders);
  const bodyPrefix = stripped ? prefix.subarray(offset) : prefix;
  if (request.method !== 'HEAD' && bodyPrefix.length) response.write(bodyPrefix);
  if (!ended) {
    for (;;) {
      if (record.controller.signal.aborted) throw signalError(record.controller.signal);
      const row = await iterator.next();
      if (row.done) break;
      if (request.method !== 'HEAD' && !response.write(row.value)) await new Promise(resolve => response.once('drain', resolve));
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
  return { ...input, id: randomBytes(24).toString('base64url'), resources: new Map(), routes: new Map(),
    operations: new Set(), controller: new AbortController(), tracksByRoute: new Map(), streamInflight: new Map(),
    revoked: false, revoking: null, progressiveStream: null };
}

export function createStreamCleaner({ debug } = {}) {
  const owners = new Map(), sockets = new Set(), active = new Set();
  const agents = { 'http:': new http.Agent({ keepAlive: true }), 'https:': new https.Agent({ keepAlive: true }) };
  let server, starting, closing, closed = false, origin;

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

  async function start() {
    if (closed) throw failure('MEDIA_CLOSED');
    if (!starting) {
      const instance = http.createServer((request, response) => { void handle(request, response); });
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

  function refresh(_owner) {}

  function token(owner) { return randomBytes(24).toString('base64url'); }

  function addResource(owner, spec, kind, route) {
    const id = token(owner);
    owner.resources.set(id, { ...spec, kind, route });
    refresh(owner);
    return id;
  }

  function hlsUrl(owner, spec) {
    const state = owner.owner ?? owner;
    const id = addResource(state, spec, 'hls', spec.format === 'hls' ? 'pl' : spec.format === 'binary' ? 'binary' : 'seg');
    const resource = state.resources.get(id);
    return `${origin}/hls/${state.id}/${id}/${resource.route}`;
  }

  function dashUrl(owner, spec) {
    owner = owner.owner ?? owner;
    if (spec.resources) {
      const id = token(owner), resources = new Map(), templates = [];
      const rendition = { group: true, resources, templates, initPromise: null, initResource: null };
      for (const row of spec.resources) {
        if (resources.has(row.path)) throw failure('MEDIA_MANIFEST_INVALID');
        const resource = { url: row.url, kind: 'cenc', route: 'resource', renditionId: id, rendition };
        if (/(?:^|[\/. _-])(?:init|initialization)(?:[\/. _-]|$)/i.test(new URL(row.url).pathname))
          rendition.initResource = resource;
        if (row.template) templates.push({ resolve: compileDASHTemplate(row.url, row.path), path: row.path, resource });
        else resources.set(row.path, resource);
      }
      owner.routes.set(id, rendition);
      refresh(owner);
      return `${origin}/cenc/${owner.id}/${id}/`;
    }
    const kind = spec.format === 'dash' ? 'cenc-manifest' : spec.format === 'binary' ? 'binary' : 'cenc';
    const id = addResource(owner, spec, kind, kind === 'cenc' ? 'segment' : kind);
    return `${origin}/cenc/${owner.id}/${id}`;
  }

  function rewriteDocument(owner, manifest, url, format, resource) {
    if (format === 'hls') return rewriteHLS(manifest, url, spec => hlsUrl(owner, spec), resource.hlsVariables);
    if (owner.clearKeys) return rewriteDASH(removeDashContentProtection(parseXML(manifest)), url, spec => dashUrl(owner, spec));
    return rewriteDASH(manifest, url, spec => dashUrl(owner, spec));
  }

  async function rewriteManifest(owner, resource, incoming, url, format) {
    const text = await manifestText(owner, incoming);
    const body = Buffer.from(rewriteDocument(owner, text, url, format, resource));
    const headers = { 'cache-control': 'private, no-store',
      'content-type': format === 'hls' ? 'application/vnd.apple.mpegurl' : 'application/dash+xml',
      'accept-ranges': 'bytes' };
    if (format === 'hls') return { body, headers };
    return { body, headers };
  }

  function resolveResource(owner, routeId, suffix) {
    const row = owner.resources.get(routeId);
    if (row) return row;
    const group = owner.routes.get(routeId);
    if (!group || !group.group || suffix === undefined) return null;
    const direct = group.resources.get(suffix);
    if (direct) return direct;
    for (const template of group.templates) {
      const url = template.resolve(suffix);
      if (url) return { ...template.resource, url, entry: template.resource };
    }
    return null;
  }

  async function readCencResource(work, resource, method, request) {
    const owner = work.owner;
    const headers = {};
    if (resource.route !== 'stream') Object.assign(headers, clientForwarded(request));
    const { incoming, url } = await upstream(work, resource.url, method, headers);
    if (method === 'HEAD') return { incoming, url };
    if (incoming.statusCode < 200 || incoming.statusCode >= 300) return { incoming, url };
    const bytes = await readBody(work, incoming);
    let resourceOffset = 0;
    if (incoming.statusCode === 206) {
      const range = /^bytes (\d+)-(\d+)\/(\d+|\*)$/.exec(String(incoming.headers['content-range'] ?? ''));
      if (!range || !Number.isSafeInteger(Number(range[1])) ||
          Number(range[2]) - Number(range[1]) + 1 !== bytes.length) throw failure('MEDIA_INVALID_RANGE');
      resourceOffset = Number(range[1]);
    }
    const atomList = importBoxes(bytes);
    const hasMoov = atomList.some(box => box.type === 'moov');
    const hasFtyp = atomList.some(box => box.type === 'ftyp');
    const hasMdat = atomList.some(box => box.type === 'mdat');
    const hasMoof = atomList.some(box => box.type === 'moof');
    if (hasFtyp && hasMoov && hasMdat && !hasMoof) {
      const clear = await decryptProgressiveCencMp4(bytes, owner.clearKeys,
        { signal: owner.controller.signal, inPlace: true });
      return { incoming, bytes: clear, url, type: 'video/mp4' };
    }
    let rendition = owner.tracksByRoute.get(resource.renditionId ?? resource.route);
    if (hasMoov) {
      const transformed = transformCencInitSegment(bytes);
      rendition = {
        tracks: transformed.tracks, trexSizes: cencTrexSampleSizes(bytes),
      };
      owner.tracksByRoute.set(resource.renditionId ?? resource.route, rendition);
      if (!hasMoof) return { incoming, bytes: transformed.bytes, url, type: 'video/mp4' };
      return { incoming, bytes: decryptCencMediaSegment(transformed.bytes, rendition.tracks, owner.clearKeys,
        { signal: owner.controller.signal, trexSizes: rendition.trexSizes, resourceOffset }), url, type: 'video/mp4' };
    }
    if (!hasMoof) {
      if (hasMdat) throw failure('MEDIA_CENC_INIT_UNAVAILABLE');
      return { incoming, bytes, url, type: incoming.headers['content-type'] ?? 'video/mp4' };
    }
    if (!rendition) throw failure('MEDIA_CENC_INIT_UNAVAILABLE');
    return { incoming, bytes: decryptCencMediaSegment(bytes, rendition.tracks, owner.clearKeys,
      { signal: owner.controller.signal, trexSizes: rendition.trexSizes, resourceOffset }), url, type: 'video/iso.segment' };
  }

  function importBoxes(bytes) {
    const result = [];
    for (let offset = 0; offset < bytes.length;) {
      if (offset + 8 > bytes.length) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
      const short = bytes.readUInt32BE(offset), header = short === 1 ? 16 : 8;
      if (short === 1 && offset + 16 > bytes.length) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
      const wideSize = short === 1 ? bytes.readBigUInt64BE(offset + 8) : null;
      if (wideSize !== null && wideSize > BigInt(Number.MAX_SAFE_INTEGER)) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
      const size = short === 1 ? Number(wideSize) : short === 0 ? bytes.length - offset : short;
      if (size < header || offset + size > bytes.length) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
      result.push({ type: bytes.toString('latin1', offset + 4, offset + 8) });
      offset += size;
    }
    return result;
  }

  function loadProgressiveStream(owner, resource) {
    if (owner.progressiveStream) return owner.progressiveStream;
    const ownerRecord = { ...owner, owner, controller: owner.controller };
    const promise = (async () => {
      const { incoming } = await upstream(ownerRecord, resource.url, 'GET', {});
      if (incoming.statusCode < 200 || incoming.statusCode >= 300) {
        if (owner.progressiveStream === promise) owner.progressiveStream = null;
        const errorBody = await readErrorBodyBounded(ownerRecord, incoming);
        return { statusCode: incoming.statusCode,
          headers: { ...responseValues(incoming, true), 'content-length': String(errorBody.length) }, errorBody };
      }
      const bytes = await readBody(ownerRecord, incoming);
      const atomList = importBoxes(bytes);
      const hasMoov = atomList.some(box => box.type === 'moov');
      const hasFtyp = atomList.some(box => box.type === 'ftyp');
      const hasMdat = atomList.some(box => box.type === 'mdat');
      const hasMoof = atomList.some(box => box.type === 'moof');
      if (hasFtyp && hasMoov && hasMdat && !hasMoof) {
        return { statusCode: 200, type: 'video/mp4',
          bytes: await decryptProgressiveCencMp4(bytes, owner.clearKeys,
            { signal: ownerRecord.controller.signal, inPlace: true }) };
      }
      const transformed = transformCencInitSegment(bytes);
      const trexSizes = cencTrexSampleSizes(bytes);
      return { statusCode: 200, type: 'video/mp4',
        bytes: decryptCencMediaSegment(transformed.bytes, transformed.tracks, owner.clearKeys,
          { signal: ownerRecord.controller.signal, trexSizes }) };
    })();
    owner.progressiveStream = promise;
    promise.catch(() => { if (owner.progressiveStream === promise) owner.progressiveStream = null; });
    return promise;
  }

  async function serveResource(owner, work, request, response, resource) {
    refresh(owner);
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
      const inflightKey = resource.url;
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
              const value = await readCencResource(sharedWork, initEntry, 'GET', { headers: {} });
              initEntry.cachedResult = value;
              return value;
            } finally { owner.operations.delete(sharedWork); resolveDone(); }
          })();
          rendition.initPromise = initOperation.catch(error => { rendition.initPromise = null; throw error; });
        }
        await rendition.initPromise;
      }
      if (request.method === 'GET' && resource === rendition?.initResource && entry.cachedResult) result = entry.cachedResult;
      else if (request.method === 'GET' && owner.streamInflight.has(inflightKey)) result = await owner.streamInflight.get(inflightKey);
      else {
        const operation = readCencResource(work, resource, request.method, request);
        if (request.method === 'GET') {
          owner.streamInflight.set(inflightKey, operation);
          try {
            result = await operation;
            if (resource === rendition?.initResource) entry.cachedResult = result;
          }
          finally { if (owner.streamInflight.get(inflightKey) === operation) owner.streamInflight.delete(inflightKey); }
        } else result = await operation;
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
        for (const name of ['content-length', 'content-range'])
          if (result.incoming.headers[name] !== undefined) headers[name] = result.incoming.headers[name];
        response.writeHead(result.incoming.statusCode, { ...headers, 'accept-ranges': 'bytes',
          'content-type': result.incoming.headers['content-type'] ?? 'video/mp4' });
        response.end();
      } else sendCencBytes(request, response, result);
      return;
    }
    const format = resource.format ?? formatOf(resource.url);
    const { incoming, url } = await upstream(work, resource.url, request.method,
      format === 'hls' ? {} : clientForwarded(request));
    const contentType = incoming.headers['content-type'] ?? '';
    const detected = manifestFormat(url, contentType, format ?? '') ||
      (hlsContentType(contentType) ? 'hls' : '');
    if (request.method === 'HEAD') {
      response.writeHead(incoming.statusCode, responseValues(incoming, Boolean(detected)));
      response.end();
      return;
    }
    if (detected && incoming.statusCode === 200) {
      const result = await rewriteManifest(work, resource, incoming, url, detected);
      sendDocument(request, response, result.body, result.headers);
      return;
    }
    if (!format && incoming.statusCode === 200 && request.method === 'GET') {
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
        const chunks = [...prefix];
        let size = prefixLength;
        for (;;) {
          const row = await iterator.next();
          if (row.done) break;
          const chunk = Buffer.from(row.value); size += chunk.length;
          if (size > 8 * 1024 * 1024) throw failure('MEDIA_BODY_LIMIT');
          chunks.push(chunk);
        }
        if (!incoming.complete) throw failure('MEDIA_UPSTREAM_ERROR');
        const manifest = decodeManifest(Buffer.concat(chunks, size));
        const body = Buffer.from(rewriteDocument(work, manifest, url, 'hls', resource));
        sendDocument(request, response, body, { 'cache-control': 'private, no-store',
          'content-type': 'application/vnd.apple.mpegurl', 'accept-ranges': 'bytes' });
        return;
      }
      response.writeHead(incoming.statusCode, responseValues(incoming));
      if (first.length) response.write(first);
      for (;;) {
        const row = await iterator.next();
        if (row.done) break;
        if (!response.write(row.value)) await new Promise((resolve, reject) => {
          const done = () => { response.removeListener('drain', onDrain); response.removeListener('close', onClose); response.removeListener('error', onError); resolve(); };
          const onDrain = () => done();
          const onClose = () => { done(); reject(failure('MEDIA_CANCELLED')); };
          const onError = error => { done(); reject(error); };
          response.once('drain', onDrain); response.once('close', onClose); response.once('error', onError);
          if (response.destroyed) onClose();
        });
      }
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
    const hls = /^\/hls\/([A-Za-z0-9_-]{32})\/([A-Za-z0-9_-]{32})\/(?:index\.m3u8|pl|seg|binary)$/.exec(path);
    const cencRoot = /^\/cenc\/([A-Za-z0-9_-]{32})\/manifest\.mpd$/.exec(path);
    const cencStream = /^\/cenc\/([A-Za-z0-9_-]{32})\/stream\.mp4$/.exec(path);
    const cencChild = /^\/cenc\/([A-Za-z0-9_-]{32})\/([A-Za-z0-9_-]{32})(?:\/(.*))?$/.exec(path);
    const owner = owners.get(hls?.[1] ?? cencRoot?.[1] ?? cencStream?.[1] ?? cencChild?.[1]);
    if (!owner || owner.revoked) { writeError(response, 404, 'MEDIA_NOT_FOUND'); return; }
    refresh(owner);
    const resource = hls ? resolveResource(owner, hls[2]) : cencRoot
      ? { url: owner.root.url, format: 'dash', kind: 'cenc-manifest', route: 'mpd' }
      : cencStream ? { url: owner.root.url, kind: 'cenc', route: 'stream' }
      : resolveResource(owner, cencChild[2], cencChild[3]);
    if (!resource) { writeError(response, 404, 'MEDIA_NOT_FOUND'); return; }
    const work = trackOperation(owner, response);
    try {
      if (resource.kind === 'cenc-manifest') {
        const { incoming, url } = await upstream(work, resource.url, request.method);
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
      writeError(response, code === 'MEDIA_UPSTREAM_TIMEOUT' ? 504 : 502, code);
    } finally { work.finish(); }
  }

  async function revoke(owner) {
    if (!owner.revoking) {
      owner.revoked = true;
      const streamWork = owner.progressiveStream;
      owner.progressiveStream = null;
      owner.controller.abort(failure('MEDIA_CANCELLED'));
      for (const operation of owner.operations) {
        operation.controller.abort(failure('MEDIA_CANCELLED'));
        if (!operation.response.destroyed) operation.response.destroy();
      }
      owner.revoking = (async () => {
        await Promise.all([...owner.operations].map(operation => operation.done));
        await streamWork?.catch(() => {});
        owner.streamInflight.clear();
        for (const resource of owner.resources.values()) { resource.inFlight = null; resource.cachedResult = null; }
        for (const group of owner.routes.values()) {
          group.initPromise = null;
          for (const resource of group.resources.values()) { resource.inFlight = null; resource.cachedResult = null; }
          for (const template of group.templates) { template.resource.inFlight = null; template.resource.cachedResult = null; }
        }
        owner.resources.clear(); owner.routes.clear(); owner.tracksByRoute.clear();
        owners.delete(owner.id);
      })();
    }
    await owner.revoking;
  }

  async function cleanPlayPayload(play, { scope } = {}) {
    if (!play || typeof play !== 'object' || Array.isArray(play)) throw failure('MEDIA_INVALID_PLAY');
    const headers = normalizeHeaders(play.header, play.headers);
    const candidates = normalizedCandidates(play);
    const drm = play.drm;
    const isClearKey = clearKeyType(drm);
    if (drm != null && !isClearKey) return { play: { ...play, headers: playableHeaders(headers) }, release() {} };
    const rootIndex = candidates.findIndex(candidate => {
      const format = formatOf(candidate.url, play.format);
      return format === 'hls' ? !isClearKey : isClearKey;
    });
    if (rootIndex < 0) return { play: { ...play, url: play.url, headers: playableHeaders(headers) }, release() {} };
    const clearKeys = isClearKey ? parseClearKeys(drm) : undefined;
    await start();
    if (closed) throw failure('MEDIA_CLOSED');
    const selected = candidates[rootIndex];
    const owner = createOwner({ headers, scope: scope && typeof scope === 'object' ? Object.freeze({ ...scope }) : Object.freeze({ }),
      drm, url: selected.url, root: { url: selected.url, format: play.format }, format: play.format, clearKeys });
    owner.agents = agents;
    owners.set(owner.id, owner);
    refresh(owner);
    let localUrl;
    const format = formatOf(selected.url, play.format);
    if (format === 'hls') {
      const id = addResource(owner, { url: selected.url, format: 'hls' }, 'hls', 'pl');
      localUrl = `${origin}/hls/${owner.id}/${id}/index.m3u8`;
    } else if (format === 'dash') localUrl = `${origin}/cenc/${owner.id}/manifest.mpd`;
    else localUrl = `${origin}/cenc/${owner.id}/stream.mp4`;
    const remaining = candidates.filter((_, index) => index !== rootIndex);
    const url = [selected.name || (format === 'hls' ? '清洗m3u8' : '解密流'), localUrl,
      'raw', selected.url, ...remaining.flatMap((row, index) => [row.name || `原始${index + 2}`, row.url])];
    let released = false;
    return { play: { ...play, url, header: {}, headers: {} }, release() {
      if (released) return Promise.resolve();
      released = true;
      return revoke(owner);
    } };
  }

  return {
    cleanPlayPayload,
    diagnostics() { return { closed, listening: Boolean(server?.listening), activeOwners: owners.size, activeStreams: active.size }; },
    async invalidate(predicate) {
      if (typeof predicate !== 'function') throw failure('MEDIA_INVALID_PREDICATE');
      await Promise.all([...owners.values()].filter(owner => predicate(owner.scope)).map(revoke));
    },
    close() {
      if (!closing) closing = (async () => {
        closed = true;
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
