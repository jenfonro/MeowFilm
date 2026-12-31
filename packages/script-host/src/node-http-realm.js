import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import * as runtimeTransport from '@meowfilm/runtime-bridge/transport';
import { fault, requireValue } from './errors.js';
import { loadCatWebValues } from './native-loader.js';
import {
  CONTENT_ENCODING_METHODS,
  REDIRECT_STATUSES,
  parseContentEncodings,
  redirectShouldResetToGet,
} from './http-transport.js';

const { Headers, FormData } = loadCatWebValues();
const REDIRECT_ENTITY_HEADERS = new Set([
  'content-length', 'content-type', 'content-encoding',
  'content-language', 'content-location', 'transfer-encoding',
]);

function knownBodyLength(rawBody) {
  if (rawBody == null) return null;
  if (typeof rawBody === 'string') return Buffer.byteLength(rawBody, 'utf8');
  if (Buffer.isBuffer(rawBody) || ArrayBuffer.isView(rawBody)) return rawBody.byteLength;
  if (rawBody instanceof ArrayBuffer) return rawBody.byteLength;
  if (rawBody instanceof URLSearchParams) return Buffer.byteLength(rawBody.toString(), 'utf8');
  if (typeof rawBody === 'object' && typeof rawBody.size === 'number' &&
    typeof rawBody.arrayBuffer === 'function' &&
    !(typeof FormData === 'function' && rawBody instanceof FormData)) return rawBody.size;
  return null;
}

/** Native Web request/response values over the instance's managed HTTP
 * transport, so fetch shares listener mapping, adapters and cancellation. */
export function createFetch(node) {
  const send = async (request, hops = 0, bodyLength = null) => {
    node.ownerScope().assertOpen();
    const target = new URL(request.url);
    requireValue(['http:', 'https:'].includes(target.protocol), 'PERMISSION_DENIED');
    requireValue(!runtimeTransport.isProtectedSelfUrl(target.href), 'PERMISSION_DENIED');
    const transport = node.services[target.protocol === 'https:' ? 'https' : 'http'];
    const headers = Object.fromEntries(request.headers);
    if (request.body && bodyLength !== null && !request.headers.has('content-length') &&
      !request.headers.has('transfer-encoding')) headers['content-length'] = String(bodyLength);
    if (!request.headers.has('accept-encoding')) headers['accept-encoding'] = 'gzip, deflate, br';
    // Keep a native tee branch only while a redirect may need to replay the
    // upload. The active branch still streams with transport backpressure.
    let replay = request.body && request.redirect === 'follow' ? request.clone() : null;
    let client, incoming, body, detached = false;
    const discardReplay = () => {
      if (replay?.body) replay.body.cancel().catch(() => {});
      replay = null;
    };
    const detach = () => {
      if (detached) return;
      detached = true;
      request.signal.removeEventListener('abort', abort);
    };
    const abort = () => {
      const error = request.signal.reason ?? fault('CANCELLED');
      body?.destroy(error); incoming?.destroy(error); client?.destroy(error);
      discardReplay();
    };
    try {
      incoming = await new Promise((resolve, reject) => {
        let responded = false;
        client = transport.request(target, { method: request.method, headers }, response => {
          responded = true; resolve(response);
        });
        client.once('error', reject);
        client.once('close', () => { if (!responded) reject(fault('NETWORK_ERROR')); });
        request.signal.addEventListener('abort', abort, { once: true });
        if (request.signal.aborted) { abort(); reject(request.signal.reason); return; }
        if (request.body) {
          pipeline(Readable.fromWeb(request.body), client).catch(reject);
        } else client.end();
      });
      const location = incoming.headers.location;
      if (REDIRECT_STATUSES.has(incoming.statusCode) && location && request.redirect !== 'manual') {
        requireValue(request.redirect !== 'error' && hops < 20, 'NETWORK_ERROR');
        const next = new URL(location, target);
        requireValue(['http:', 'https:'].includes(next.protocol), 'PERMISSION_DENIED');
        requireValue(!runtimeTransport.isProtectedSelfUrl(next.href), 'PERMISSION_DENIED');
        const resetToGet = redirectShouldResetToGet(incoming.statusCode, request.method);
        const method = resetToGet ? 'GET' : request.method;
        const redirectedHeaders = new Headers(request.headers);
        const hostHeader = redirectedHeaders.get('host');
        if (hostHeader && hostHeader.trim().toLowerCase() === target.host.toLowerCase()) {
          redirectedHeaders.delete('host');
        }
        if (resetToGet) {
          for (const name of REDIRECT_ENTITY_HEADERS) redirectedHeaders.delete(name);
        }
        const redirected = new node.web.Request(next, { method, headers: redirectedHeaders,
          signal: request.signal, redirect: request.redirect,
          ...(method !== 'GET' && method !== 'HEAD' && replay?.body
            ? { body: replay.body, duplex: 'half' } : {}) });
        if (!redirected.body) discardReplay();
        else replay = null;
        incoming.destroy(); client.destroy(); detach();
        return send(redirected, hops + 1, redirected.body ? bodyLength : null);
      }
      discardReplay();
      body = incoming;
      const empty = request.method === 'HEAD' || [204, 205, 304].includes(incoming.statusCode);
      const encodings = parseContentEncodings(
        incoming.headers['content-encoding'], request.method, incoming.statusCode, { strict: false },
      ).filter(encoding => encoding !== 'identity');
      const decoders = encodings.map(encoding =>
        node.builtins.zlib[CONTENT_ENCODING_METHODS[encoding]]());
      const decompressed = decoders.length > 0;
      if (decompressed) {
        body = decoders[decoders.length - 1];
        pipeline([incoming, ...decoders]).catch(error => body.destroy(error));
      }
      const closed = () => {
        detach();
        if (!incoming.complete) {
          const error = fault('NETWORK_ERROR');
          body.destroy(error); incoming.destroy(error); client.destroy(error);
        }
      };
      incoming.once('aborted', () => body.destroy(fault('NETWORK_ERROR')));
      body.once('end', detach);
      body.once('close', closed);
      const responseHeaders = new Headers();
      for (const [key, value] of Object.entries(incoming.headers)) {
        const lower = key.toLowerCase();
        if (decompressed && (lower === 'content-encoding' || lower === 'content-length')) continue;
        for (const part of Array.isArray(value) ? value : [value])
          if (part !== undefined) responseHeaders.append(key, part);
      }
      const response = new node.web.Response(empty ? null : node.ownWeb(Readable.toWeb(body), 'readableWeb'), {
        status: incoming.statusCode, statusText: incoming.statusMessage,
        headers: responseHeaders,
      });
      Object.defineProperties(response, { url: { value: target.href }, redirected: { value: hops > 0 } });
      if (empty) { incoming.resume(); detach(); }
      return response;
    } catch (error) {
      detach(); discardReplay(); body?.destroy(); incoming?.destroy(); client?.destroy(); throw error;
    }
  };
  return async (input, options) => {
    const request = new node.web.Request(input, options);
    const length = options && Object.hasOwn(options, 'body') ? knownBodyLength(options.body) : null;
    return send(request, 0, length);
  };
}
