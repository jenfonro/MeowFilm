import { afterCloseDispatch, closeResource, ignoreError } from './resource-close.js';
import { randomBytes } from 'node:crypto';
import { Readable } from 'node:stream';
import { fault, requireValue } from './errors.js';
import { createDecompressor, MAX_MANIFEST_BYTES } from './http-transport.js';

const MAX_MANIFEST_MAPPINGS = 256;
import { compileDASHTemplate, createHLSVariables, decodeManifest, hlsAttributes, hlsAttributeLine, manifestFormat, rewriteDASH,
  serializeXMLChunks } from '@meowfilm/runtime-bridge/media-manifest';

async function proxyChunk(stream, maximum) {
  for (;;) {
    const chunk = stream.read(Math.min(maximum, stream.readableLength) || maximum);
    if (chunk) return chunk;
    if (stream.readableEnded || stream.complete && !stream.readableLength) return null;
    requireValue(!stream.destroyed, 'NETWORK_ERROR');
    await new Promise((resolve, reject) => {
      const cleanup = () => {
        stream.off('readable', ready); stream.off('end', ready);
        stream.off('close', failed); stream.off('error', failed);
      };
      const ready = () => { cleanup(); resolve(); };
      const failed = () => { cleanup(); reject(fault('NETWORK_ERROR')); };
      stream.once('readable', ready); stream.once('end', ready);
      stream.once('close', failed); stream.once('error', failed);
    });
  }
}

// undefined needs more bytes; null means replay the wire response unchanged.
// Keep only split delimiters and the root name, not the whole XML prolog.
function createPlaylistProbe() {
  const utf8 = new TextDecoder();
  let remaining = 64 * 1024;
  let prefix = '', delimiter = '', name = '';
  return chunk => {
    const bytes = chunk.subarray(0, remaining);
    remaining -= bytes.length;
    for (const char of utf8.decode(bytes, { stream: true })) {
      if (delimiter) {
        prefix = (prefix + char).slice(-delimiter.length);
        if (prefix === delimiter) prefix = delimiter = '';
        continue;
      }
      if (name) {
        if (/[\s/>]/.test(char)) return /^(?:[A-Za-z_][\w.-]*:)?MPD$/.test(name) ? 'dash' : null;
        if (!/[\w.:-]/.test(char)) return null;
        name += char;
        continue;
      }
      if (!prefix && /\s/.test(char)) continue;
      if (prefix === '<' && /[A-Za-z_]/.test(char)) {
        name = char;
        continue;
      }
      prefix += char;
      if (prefix === '#EXTM3U') return 'hls';
      if (prefix === '<?' || prefix === '<!--') {
        delimiter = prefix === '<?' ? '?>' : '-->';
        prefix = '';
      } else if (!'#EXTM3U'.startsWith(prefix) && !'<!--'.startsWith(prefix)) {
        return null;
      }
    }
    return remaining ? undefined : null;
  };
}

function replayProxy(chunks, stream, resources) {
  const replay = Readable.from((async function* () {
    yield* chunks;
    yield* stream;
  })(), { objectMode: false });
  resources.track(replay);
  return replay;
}

// Inspect only a prefix before choosing the control-document path. For an
// encoded binary response, replay the original wire prefix, not decoded bytes.
export async function proxyPlaylistInput(upstream, target, resources) {
  let format = manifestFormat(target.href, String(upstream.headers['content-type'] ?? ''));
  const encoding = String(upstream.headers['content-encoding'] ?? 'identity').trim().toLowerCase();
  const decoder = encoding && encoding !== 'identity'
    ? createDecompressor(encoding, { maxOutputLength: MAX_MANIFEST_BYTES }) : null;
  if (encoding && encoding !== 'identity' && !decoder) return { stream: upstream, format: null };
  const probe = format ? null : createPlaylistProbe();
  if (!decoder) {
    if (format) return { stream: upstream, format };
    const chunks = [];
    let detected;
    do {
      const chunk = await proxyChunk(upstream, 512);
      if (!chunk) break;
      chunks.push(chunk);
      detected = probe(chunk);
    } while (detected === undefined);
    return { stream: replayProxy(chunks, upstream, resources), format: detected ?? null };
  }
  resources.track(decoder);
  upstream.once('error', error => decoder.destroy(error));
  if (format) {
    upstream.pipe(decoder);
    return { stream: decoder, format };
  }
  const wire = [], decoded = [];
  let wireBytes = 0, settled = false, resolve, reject;
  const decision = new Promise((yes, no) => { resolve = yes; reject = no; });
  decision.catch(() => {});
  const data = chunk => {
    decoded.push(chunk);
    const detected = probe(chunk);
    if (detected !== undefined) {
      format = detected; settled = true;
      decoder.pause();
      resolve();
    }
  };
  const ended = () => { settled = true; resolve(); };
  const failed = error => reject(error);
  decoder.on('data', data);
  decoder.once('end', ended); decoder.once('error', failed);
  try {
    while (!settled && wireBytes < MAX_MANIFEST_BYTES) {
      const chunk = await proxyChunk(upstream, Math.min(512, MAX_MANIFEST_BYTES - wireBytes));
      if (!chunk) { decoder.end(); await decision; break; }
      wire.push(chunk);
      wireBytes += chunk.length;
      await Promise.race([new Promise((yes, no) => decoder.write(chunk, error => error ? no(error) : yes())), decision]);
    }
  } finally {
    decoder.off('data', data); decoder.off('end', ended); decoder.off('error', failed);
  }
  if (!format) {
    decoder.destroy();
    return { stream: replayProxy(wire, upstream, resources), format: null };
  }
  if (!decoder.writableEnded) upstream.pipe(decoder);
  return { stream: replayProxy(decoded, decoder, resources), format };
}

export async function readProxyPlaylist(upstream, { maxBytes = MAX_MANIFEST_BYTES } = {}) {
  const chunks = [];
  let bytes = 0;
  for await (const chunk of upstream) {
    bytes += chunk.byteLength;
    requireValue(bytes <= maxBytes, 'RESOURCE_LIMIT');
    chunks.push(chunk);
  }
  try { return decodeManifest(Buffer.concat(chunks, bytes)); }
  catch (error) { throw manifestError(error); }
}

export function* proxyPlaylistLines(text, rewrite) {
  let start = 0, end;
  while ((end = text.indexOf('\n', start)) !== -1) {
    yield rewrite(text.slice(start, end)) + '\n';
    start = end + 1;
  }
  if (start < text.length) yield rewrite(text.slice(start));
}

function manifestError(error) {
  if (['MEDIA_MANIFEST_UNSUPPORTED', 'MEDIA_DRM_UNSUPPORTED'].includes(error?.code)) return fault('UNSUPPORTED_PROTOCOL');
  if (error?.code === 'MEDIA_MANIFEST_INVALID') return fault('INVALID_RESPONSE');
  return error;
}

export function clearProxyManifests(entry) {
  const mappings = entry?.manifestMappings;
  if (!mappings) return;
  mappings.keys.clear();
  mappings.contexts.clear();
  delete entry.manifestMappings;
}

function registerManifest(entry, resources, proxyRoot) {
  const mappings = entry.manifestMappings ??= {
    prefix: `/proxy/${randomBytes(24).toString('base64url')}/`, keys: new Map(), contexts: new Map(),
  };
  const key = JSON.stringify(resources);
  let id = mappings.keys.get(key);
  if (id) {
    const existing = mappings.contexts.get(id);
    if (existing) {
      mappings.keys.delete(key);
      mappings.keys.set(key, id);
      mappings.contexts.delete(id);
      mappings.contexts.set(id, existing);
    }
  } else {
    while (mappings.contexts.size >= MAX_MANIFEST_MAPPINGS) {
      const oldestId = mappings.contexts.keys().next().value;
      const oldest = mappings.contexts.get(oldestId);
      mappings.contexts.delete(oldestId);
      if (oldest) mappings.keys.delete(oldest.key);
    }
    id = randomBytes(24).toString('base64url');
    const context = {
      key,
      base: resources.find(resource => resource.path === '').url,
      exact: new Map(resources.filter(resource => !resource.template).map(resource => [resource.path, resource])),
      templates: resources.filter(resource => resource.template)
        .map(resource => compileDASHTemplate(resource.url, resource.path)),
    };
    mappings.keys.set(key, id);
    mappings.contexts.set(id, context);
  }
  return `${proxyRoot.replace(/\/$/, '')}${mappings.prefix}${id}/`;
}

// Tokens and DASH patterns translate the player's synthetic references back to
// original URLs. They are not an allowlist: other suffixes use the real base.
export function resolveProxyManifest(entry, path, search = '') {
  const mappings = entry.manifestMappings;
  if (!mappings || !path.startsWith(mappings.prefix)) return undefined;
  const rest = path.slice(mappings.prefix.length), slash = rest.indexOf('/');
  const id = slash < 0 ? undefined : rest.slice(0, slash);
  const context = id ? mappings.contexts.get(id) : undefined;
  requireValue(context, 'STALE_SESSION');
  mappings.contexts.delete(id);
  mappings.contexts.set(id, context);
  mappings.keys.delete(context.key);
  mappings.keys.set(context.key, id);
  const suffix = rest.slice(slash + 1), exact = context.exact.get(suffix);
  let target;
  try {
    let resolved = exact?.url;
    if (!resolved) for (const resolve of context.templates) {
      resolved = resolve(suffix);
      if (resolved) break;
    }
    target = new URL(resolved ?? new URL(suffix, context.base).href);
  } catch { throw fault('INVALID_ARGUMENT'); }
  requireValue(['http:', 'https:'].includes(target.protocol), 'UNSUPPORTED_PROTOCOL');
  if (search) {
    const query = search.slice(1), names = new Set(new URLSearchParams(query).keys());
    const original = target.search.slice(1).split('&').filter(part =>
      part && !names.has(new URLSearchParams(part).keys().next().value));
    target.search = [...original, query].filter(Boolean).join('&');
  }
  return { url: target.href, hlsVariables: exact?.hlsVariables };
}

export function proxyManifestLocation(entry, url, map, hlsVariables) {
  if (!hlsVariables) return map(url);
  return registerManifest(entry, [{ path: '', url, hlsVariables }],
    map(new URL('/', entry.origin).href)) + new URL(url).search;
}

export function proxyPlaylistBody(text, target, format, entry, map, inheritedVariables) {
  const proxyRoot = map(new URL('/', entry.origin).href);
  if (format === 'dash') {
    try {
      return rewriteDASH(text, target.href, specification => specification.resources
        ? registerManifest(entry, specification.resources, proxyRoot)
        : map(specification.url), serializeXMLChunks);
    } catch (error) {
      throw manifestError(error);
    }
  }
  requireValue(text.replace(/^\uFEFF/, '').startsWith('#EXTM3U'), 'INVALID_RESPONSE');
  const { values: variables, substitute, define } = createHLSVariables(target.href, inheritedVariables);
  let variant = false;
  function reference(value, child) {
    value = substitute(value);
    if (value.startsWith('data:')) return value;
    let url;
    try {
      const resolved = new URL(value, target);
      requireValue(['http:', 'https:'].includes(resolved.protocol), 'UNSUPPORTED_PROTOCOL');
      url = resolved.href;
    }
    catch (error) { throw manifestError(error); }
    if (!child || !variables.size) return map(url);
    return proxyManifestLocation(entry, url, map, Object.fromEntries(variables));
  }
  const lines = proxyPlaylistLines(text, line => {
    const trimmed = line.trim();
    try {
      if (trimmed && !trimmed.startsWith('#')) {
        const child = variant; variant = false;
        return reference(trimmed, child);
      }
      const tag = trimmed.split(':', 1)[0];
      if (tag === '#EXT-X-DEFINE') {
        define(trimmed);
        return line;
      }
      if (tag === '#EXT-X-STREAM-INF') variant = true;
      if (!hlsAttributeLine(trimmed) || !/[:,]\s*(?:URI|SERVER-URI)\s*=/.test(trimmed)) return line;
      const child = ['#EXT-X-MEDIA', '#EXT-X-I-FRAME-STREAM-INF', '#EXT-X-RENDITION-REPORT', '#EXT-X-IMAGE-STREAM-INF'].includes(tag);
      const rewritten = hlsAttributes(trimmed, value => reference(value, child));
      const start = line.indexOf(trimmed);
      return line.slice(0, start) + rewritten + line.slice(start + trimmed.length);
    } catch (error) { throw manifestError(error); }
  });
  return lines;
}

/** Track request/response streams; the runtime agent owns reusable sockets.
 * but only start the finite cleanup clock when the transfer is retired. */
export class CatProxyResources {
  constructor(timeoutMs) {
    this.timeoutMs = timeoutMs;
    this.resources = new Map();
    this.closing = false;
  }
  track(target) {
    if (this.resources.has(target)) return;
    const state = { target, closed: false, closing: null };
    const detach = afterCloseDispatch(target, () => { state.closed = true; });
    target.on('error', ignoreError);
    state.release = () => {
      detach();
      target.off('error', ignoreError);
    };
    this.resources.set(target, state);
    if (this.closing) this.retire(state);
  }
  retire(state) {
    return state.closing ??= closeResource(state.target, {
      stop: () => state.target.destroy(),
      closed: () => state.closed,
      release: state.release,
      timeoutMs: this.timeoutMs,
    });
  }
  unclosed() {
    return [...this.resources.values()].filter(state => !state.closed).map(state => state.target);
  }
  async close() {
    this.closing = true;
    let states, results;
    do {
      states = [...this.resources.values()];
      results = await Promise.all(states.map(state => this.retire(state)));
    } while (states.length !== this.resources.size);
    for (const [target, state] of this.resources) {
      if (state.closed) this.resources.delete(target);
    }
    const failure = results.find(result => result.error);
    if (failure) throw failure.error;
  }
}
