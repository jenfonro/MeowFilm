import { createTransport } from '@meowfilm/runtime-bridge/transport';
import { isRawJSON } from '@meowfilm/runtime-bridge/json';
import { metadataFailure } from './settings.mjs';
import { Readable } from 'node:stream';
import { isUtf8 } from 'node:buffer';

export { metadataFailure };
export const metadataControlChars = /[\u0000-\u001f\u007f]/;
export const metadataStrictControlChars = /[\u0000-\u0020\u007f\\]/;
export const requireMetadataValue = (condition, code = 'INVALID_REQUEST') => {
  if (!condition) throw metadataFailure(code);
};
export const isPlainMetadataObject = value =>
  value !== null && typeof value === 'object' && !Array.isArray(value) && !isRawJSON(value);
export function parseHttpBaseURL(value) {
  requireMetadataValue(typeof value === 'string' && !/[\u0000-\u0020\u007f\\?#]/.test(value));
  let url;
  try { url = new URL(value); } catch { throw metadataFailure('INVALID_REQUEST'); }
  requireMetadataValue(['http:', 'https:'].includes(url.protocol) && Boolean(url.hostname));
  return url.href.replace(/\/+$/, '');
}
export function mapMetadataNetworkError(error, signal) {
  if (signal?.aborted || error?.name === 'AbortError' ||
      ['CANCELLED', 'ABORT_ERR'].includes(error?.code)) {
    return metadataFailure('CANCELLED', { cause: error });
  }
  if (['TIMEOUT', 'CLOSED', 'UPSTREAM_HTTP', 'UPSTREAM_FORMAT', 'NOT_CONFIGURED'].includes(error?.code)) {
    return metadataFailure(error.code, { cause: error });
  }
  return metadataFailure('NETWORK_ERROR', { cause: error });
}

function address(value) {
  let url;
  try { url = new URL(value); } catch { throw metadataFailure('INVALID_REQUEST'); }
  if (!['http:', 'https:'].includes(url.protocol) || url.hash) {
    throw metadataFailure('INVALID_REQUEST');
  }
  return url.href;
}

function validateImageURL(value) {
  let url;
  try { url = new URL(value); } catch { throw metadataFailure('UPSTREAM_FORMAT'); }
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) throw metadataFailure('UPSTREAM_FORMAT');
}

/** Use the shared buffered transport, including explicit headers on redirects.
 * Cookie-jar consumers request individual hops and select their own cookies. */
export function createMetadataRequest({ debug, provider = 'metadata' } = {}) {
  const transport = createTransport({ timeoutMs: 30_000, keepAlive: false, error: metadataFailure, debug, debugCat: 'film-catalog', debugSub: `${provider}.http` });
  return {
    request: (url, { followRedirect, method, headers, signal } = {}) =>
      transport.request({ url, method, headers, signal, follow: followRedirect === false ? 0 : 5 }),
    close: () => transport.close(),
  };
}

export function createMetadataImageTransport() {
  const transport = createTransport({ timeoutMs: 30_000, idleTimeoutMs: 15_000, error: metadataFailure });
  return { open: (target, signal) => openMetadataImage(transport, target, signal), close: () => transport.close() };
}

function imageSignature(bytes) {
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return true;
  if (bytes.length >= 8 && bytes.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) return true;
  if (bytes.length >= 6 && /^GIF8[79]a$/.test(bytes.toString('ascii', 0, 6))) return true;
  if (bytes.length >= 12 && bytes.toString('ascii', 0, 4) === 'RIFF' && bytes.toString('ascii', 8, 12) === 'WEBP') return true;
  if (bytes.length >= 2 && bytes[0] === 0x42 && bytes[1] === 0x4d) return true;
  if (bytes.length >= 12 && bytes.toString('ascii', 4, 8) === 'ftyp') return true;
  if (bytes.length >= 4 && bytes[0] === 0 && bytes[1] === 0 && bytes[2] === 1 && bytes[3] === 0) return true;
  if (isUtf8(bytes)) {
    const text = bytes.toString('utf8').trimStart();
    return /<(?:\?xml\b[^>]*>\s*)?(?:<!--[^]*?-->\s*)*<svg(?:\s|>)/i.test(text) &&
      !/<!doctype\s+html\b|<html(?:\s|>)/i.test(text);
  }
  return false;
}

async function openMetadataImage(transport, { url, headers }, signal) {
  let result;
  try {
    result = await transport.request({ url: address(url), headers: { ...headers, 'accept-encoding': 'identity' }, follow: 5, responseMode: 'stream', signal,
      validateURL: value => validateImageURL(value) });
    if (result.status !== 200) throw metadataFailure('UPSTREAM_HTTP');
    const stream = result.stream;
    const first = await readPrefix(stream, 4096, signal);
    const remainder = stream.read();
    if (!imageSignature(first) || !/^image\/[a-z0-9.+-]+(?:\s*;[^\r\n]*)?$/i.test(result.headers['content-type'] ?? '')) throw metadataFailure('UPSTREAM_FORMAT');
    const body = first.length || remainder ? Readable.from((async function* () {
      if (first.length) yield first;
      if (remainder) yield remainder;
      for await (const chunk of stream) yield chunk;
    })()) : stream;
    const output = { 'content-type': result.headers['content-type'], 'cache-control': 'no-store' };
    if (first.length && result.headers['content-length'] !== undefined) output['content-length'] = String(Number(result.headers['content-length']));
    for (const name of ['etag', 'last-modified']) if (result.headers[name] !== undefined) output[name] = result.headers[name];
    return { status: 200, headers: output, body, dispose: result.close };
  } catch (error) {
    await result?.close();
    throw error;
  }
}

async function readPrefix(stream, maximum, signal) {
  const chunks = [];
  let length = 0;
  while (length < maximum) {
    if (signal?.aborted) throw metadataFailure('CANCELLED');
    const needed = maximum - length;
    const chunk = stream.read(Math.min(needed, stream.readableLength) || needed);
    if (chunk !== null) { chunks.push(chunk); length += chunk.length; continue; }
    if (stream.readableEnded) break;
    if (stream.destroyed) throw metadataFailure(signal?.aborted ? 'CANCELLED' : 'NETWORK_ERROR');
    await new Promise((resolve, reject) => {
      const readable = () => { cleanup(); resolve(); };
      const end = () => { cleanup(); resolve(); };
      const error = cause => { cleanup(); reject(cause); };
      const close = () => {
        cleanup();
        if (stream.readableEnded) resolve();
        else reject(metadataFailure(signal?.aborted ? 'CANCELLED' : 'NETWORK_ERROR'));
      };
      const abort = () => { cleanup(); reject(metadataFailure(signal?.aborted ? 'CANCELLED' : 'NETWORK_ERROR')); };
      const cleanup = () => {
        stream.removeListener('readable', readable);
        stream.removeListener('end', end);
        stream.removeListener('error', error);
        stream.removeListener('close', close);
        signal?.removeEventListener('abort', abort);
      };
      stream.once('readable', readable); stream.once('end', end); stream.once('error', error); stream.once('close', close);
      signal?.addEventListener('abort', abort, { once: true });
      if (signal?.aborted) abort();
    });
  }
  if (signal?.aborted) throw metadataFailure('CANCELLED');
  if (stream.destroyed && !stream.readableEnded) throw metadataFailure(signal?.aborted ? 'CANCELLED' : 'NETWORK_ERROR');
  return Buffer.concat(chunks, length);
}
