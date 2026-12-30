import { fault, requireValue, safeError } from './errors.js';
import { REDIRECT_STATUSES, redirectShouldResetToGet } from './http-transport.js';
import { createNodeNetwork } from './node-network.js';
import { ResourceScope } from './scope.js';
import { cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { CookieJar } from '@meowfilm/runtime-bridge/cookies';
import iconv from 'iconv-lite';
import { createCipheriv, createDecipheriv, createHash, createHmac, randomBytes } from 'node:crypto';
const version = 2;
const nativeEncodings = new Set([
  'utf8', 'utf-8', 'utf16le', 'utf-16le', 'ucs2', 'ucs-2', 'hex', 'base64',
  'base64url', 'latin1', 'binary', 'ascii',
]);

export function sourceCapabilitySync(operation, args) {
  requireValue(operation === 'source.utility' && Array.isArray(args) && args.length === 2 &&
    Array.isArray(args[1]) && args[1].length >= 2,
    'CAPABILITY_UNAVAILABLE');
  const [kind, values] = args;
  const [value, rawEncoding = 'utf8', start = 0, end] = values;
  requireValue(kind === 'encode' || kind === 'decode', 'CAPABILITY_UNAVAILABLE');
  const encoding = String(rawEncoding).toLowerCase();
  requireValue(!nativeEncodings.has(encoding), 'INVALID_ARGUMENT');
  requireValue(iconv.encodingExists(encoding), 'UNSUPPORTED_OPTION');
  if (kind === 'encode') return iconv.encode(String(value), encoding);
  requireValue(value instanceof Uint8Array, 'INVALID_ARGUMENT');
  const bytes = Buffer.from(value.buffer, value.byteOffset, value.byteLength);
  const bound = (index, fallback) => index === null || index === undefined ? fallback
    : Math.max(0, Math.min(bytes.length, Math.trunc(Number(index))));
  return iconv.decode(bytes.subarray(bound(start, 0), bound(end, bytes.length)), encoding);
}
function shouldReleaseProfile(name, prefix, except = '') {
  const kept = except && (name === except || name.startsWith(`${except}:`));
  return name.startsWith(prefix) && !kept;
}
function headerObject(value) {
  requireValue(value && typeof value === 'object' && !Array.isArray(value));
  const result = {};
  for (const [key, values] of Object.entries(value)) {
    requireValue(Array.isArray(values) && values.length > 0);
    result[key] = values.length === 1 ? values[0]
      : key.toLowerCase() === 'cookie' ? values.join('; ') : values.join(', ');
  }
  return result;
}

function responseHeaders(value) {
  const result = {};
  for (const [key, raw] of Object.entries(value ?? {})) {
    const values = Array.isArray(raw) ? raw : [raw];
    result[key.toLowerCase()] = values.filter(item => item !== undefined).map(String);
  }
  return result;
}

function sourceCapabilityLocal(name, input) {
  switch (name) {
    case 'encoding.encode': {
      const encoding = input.encoding.toLowerCase();
      return nativeEncodings.has(encoding) ? Buffer.from(String(input.text), encoding)
        : iconv.encodingExists(encoding) ? iconv.encode(String(input.text), encoding)
          : (() => { throw fault('UNSUPPORTED_OPTION'); })();
    }
    case 'encoding.decode': {
      const encoding = input.encoding.toLowerCase();
      const bytes = Buffer.from(input.body.buffer, input.body.byteOffset, input.body.byteLength);
      return nativeEncodings.has(encoding) ? bytes.toString(encoding)
        : iconv.encodingExists(encoding) ? iconv.decode(bytes, encoding)
          : (() => { throw fault('UNSUPPORTED_OPTION'); })();
    }
    case 'crypto.digest':
      return createHash(input.algorithm).update(input.data).digest();
    case 'crypto.hmac':
      return createHmac(input.algorithm, input.key).update(input.data).digest();
    case 'crypto.random':
      return randomBytes(input.length);
    case 'crypto.aes': {
      const method = input.operation === 'encrypt' ? createCipheriv : createDecipheriv;
      const cipher = method(input.algorithm, input.key, input.iv.length ? input.iv : null);
      return Buffer.concat([cipher.update(input.data), cipher.final()]);
    }
    default: return undefined;
  }
}

function webRequestURL(mode, request) {
  if (request.url) return request.url;
  const args = request.arguments ?? [];
  if (['webview', 'webViewGetSource'].includes(mode) &&
      !(typeof args[0] === 'string' && /^https?:\/\//i.test(args[0]))) return args[1];
  return args[0];
}

class ScopedCookieJar {
  #jars = new Map();

  #jar(name) {
    if (!this.#jars.has(name)) this.#jars.set(name, new CookieJar());
    return this.#jars.get(name);
  }

  get(profile, input) {
    const jar = this.#jar(profile);
    return jar.header(input);
  }

  forWeb(profile, input, headers) {
    const jar = this.#jar(profile);
    if (!input) return jar.entries();
    const requestJar = new CookieJar();
    requestJar.restore(jar.entries());
    for (const [name, raw] of Object.entries(headers ?? {})) {
      if (name.toLowerCase() === 'cookie') requestJar.seed(input, Array.isArray(raw) ? raw.join('; ') : String(raw));
    }
    return requestJar.entries();
  }

  set(profile, input, values) {
    this.#jar(profile).set(input, values);
  }

  clear(profile, input) {
    const jar = this.#jar(profile);
    const before = jar.entries().length;
    jar.clear(input);
    return jar.entries().length !== before;
  }

  release(prefix, except = '') {
    for (const name of this.#jars.keys()) {
      if (shouldReleaseProfile(name, prefix, except)) {
        this.#jars.delete(name);
      }
    }
  }

  snapshot(prefix) {
    return [...this.#jars].filter(([name]) => name.startsWith(prefix))
      .map(([name, jar]) => [name.slice(prefix.length), jar.entries().map(cookie => [
        `${cookie.domain}\0${cookie.path}\0${cookie.name}`, { ...cookie, expires: Number.isFinite(cookie.expires) ? cookie.expires : null,
          secure: Boolean(cookie.secure), httpOnly: Boolean(cookie.httpOnly) },
      ])]);
  }

  restore(prefix, values) {
    this.release(prefix);
    for (const [suffix, entries] of values) {
      const name = prefix + suffix;
      const jar = this.#jar(name);
      jar.restore(cloneJSONValue(entries).map(([, cookie]) => ({ ...cookie,
        expires: cookie.expires ?? null,
      })));
    }
  }
}

function memoryStorage(readStorage) {
  const profiles = new Map();
  const map = profile => {
    if (!profiles.has(profile)) profiles.set(profile, new Map());
    return profiles.get(profile);
  };
  return {
    get: ({ profile, key }) => {
      const values = map(profile);
      return cloneJSONValue(values.has(key) && values.get(key) === undefined
        ? readStorage({ profile, key }) : values.get(key) ?? null);
    },
    set: ({ profile, key, value }) => {
      map(profile).set(key, cloneJSONValue(value));
      return true;
    },
    delete: ({ profile, key }) => map(profile).delete(key),
    snapshot: prefix => [...profiles].filter(([name]) => name.startsWith(prefix))
      .map(([name, values]) => [name.slice(prefix.length), [...values].map(([key, value]) =>
        value === undefined ? [key] : [key, value])]),
    restore(prefix, values) {
      this.releaseProfiles(prefix);
      for (const [suffix, entries] of values) profiles.set(prefix + suffix, new Map(cloneJSONValue(entries)));
    },
    releaseProfiles(prefix, except = '') {
      for (const name of profiles.keys()) {
        if (shouldReleaseProfile(name, prefix, except)) profiles.delete(name);
      }
    },
  };
}

/**
 * Shared asynchronous I/O and profile owner. Encoding and crypto execute in
 * the source's native runtime before reaching this adapter.
 */
export function createNodeSourceCapabilities({
  network = createNodeNetwork(),
  storage,
  readStorage,
  web,
  onDiagnostic,
  onProfileChange,
} = {}) {
  storage ??= memoryStorage(readStorage);
  const cookies = new ScopedCookieJar();
  const mutations = new Map();
  const validateURL = value => {
    const url = new URL(value);
    requireValue(['http:', 'https:'].includes(url.protocol));
    return url.href;
  };
  const profilePrefix = profile => {
    const match = /^(source:[^:]+:[1-9][0-9]*):/.exec(profile);
    return match ? `${match[1]}:` : profile;
  };
  const capture = prefix => ({
    cookies: cookies.snapshot(prefix),
    storage: storage.snapshot?.(prefix) ?? [],
  });
  const restore = (prefix, state) => {
    cookies.restore(prefix, state.cookies);
    storage.restore?.(prefix, state.storage);
  };
  function mutate(profile, signal, body) {
    const prefix = profilePrefix(profile);
    const work = (mutations.get(prefix) ?? Promise.resolve()).catch(() => {}).then(async () => {
      if (signal.aborted) throw safeError(signal.reason, 'CANCELLED');
      const previous = onProfileChange ? capture(prefix) : null;
      try {
        const result = await body();
        if (signal.aborted) throw safeError(signal.reason, 'CANCELLED');
        await onProfileChange?.(prefix);
        return result;
      } catch (error) {
        if (previous) restore(prefix, previous);
        if (error?.code === 'STALE_SOURCE') throw fault('STALE_SESSION');
        throw error instanceof Error && typeof error.code === 'string' ? fault(error.code) : error;
      }
    });
    mutations.set(prefix, work);
    work.finally(() => { if (mutations.get(prefix) === work) mutations.delete(prefix); }).catch(() => {});
    return work;
  }

  async function httpRequest(input, activeSignal, scope) {
    requireValue(activeSignal instanceof AbortSignal &&
      Number.isSafeInteger(input.timeoutMs) && input.timeoutMs > 0);
    const deadline = new ResourceScope(activeSignal, input.timeoutMs);
    try {
      let url = validateURL(input.url);
      let method = input.method;
      requireValue(input.body === undefined || input.body instanceof Uint8Array);
      let body = input.body === undefined ? undefined : Buffer.from(input.body);
      let headers = headerObject(input.headers);
      for (let hop = 0; ; hop++) {
        const outbound = { ...headers };
        if (input.cookieProfile && !Object.keys(outbound).some(key => key.toLowerCase() === 'cookie')) {
          const cookie = cookies.get(input.cookieProfile, url);
          if (cookie) outbound.cookie = cookie;
        }
        deadline.assertOpen();
        const response = await network({
          url,
          options: {
            method,
            headers: outbound,
            body,
            follow_max: 0,
            followRedirect: false,
          },
          signal: deadline.signal,
          scope,
          validateURL,
        });
        deadline.assertOpen();
        const responseUrl = validateURL(response.url ?? url);
        const outputHeaders = responseHeaders(response.headers);
        if (input.cookieProfile && outputHeaders['set-cookie']) {
          await mutate(input.cookieProfile, deadline.signal, () =>
            cookies.set(input.cookieProfile, responseUrl, outputHeaders['set-cookie']));
        }
        const location = outputHeaders.location?.[0];
        if (!location || !REDIRECT_STATUSES.has(response.statusCode) || input.redirects === 0) {
          return {
            version,
            status: response.statusCode,
            statusText: response.statusMessage ?? '',
            headers: outputHeaders,
            url: responseUrl,
            body: Buffer.from(response.body ?? []),
          };
        }
        requireValue(hop < input.redirects, 'RESOURCE_LIMIT');
        const next = validateURL(new URL(location, responseUrl).href);
        if (redirectShouldResetToGet(response.statusCode, method)) {
          method = 'GET';
          body = undefined;
          headers = { ...headers };
          for (const key of Object.keys(headers)) {
            const lower = key.toLowerCase();
            if (lower === 'content-length' || lower === 'content-type') delete headers[key];
          }
        }
        url = next;
      }
    } catch (error) {
      deadline.assertOpen();
      throw error;
    } finally {
      deadline.close();
    }
  }

  return Object.freeze({
    async invoke(name, input, { signal, scope } = {}) {
      requireValue(input?.version === version &&
        (signal === undefined || signal instanceof AbortSignal));
      const activeSignal = signal ?? new AbortController().signal;
      if (activeSignal.aborted) throw safeError(activeSignal.reason, 'CANCELLED');
      try {
        switch (name) {
          case 'encoding.encode':
          case 'encoding.decode':
          case 'crypto.digest':
          case 'crypto.hmac':
          case 'crypto.random':
          case 'crypto.aes': return sourceCapabilityLocal(name, input);
          case 'http.request': return await httpRequest(input, activeSignal, scope);
          case 'cookie.get': return cookies.get(input.profile, input.url);
          case 'cookie.set': return await mutate(input.profile, activeSignal, () => {
            cookies.set(input.profile, input.url, input.values); return true;
          });
          case 'cookie.clear': return await mutate(input.profile, activeSignal, () =>
            cookies.clear(input.profile, input.url));
          case 'storage.get': return await storage.get({ ...input, signal: activeSignal, scope });
          case 'storage.set': return await mutate(input.profile, activeSignal, () =>
            storage.set({ ...input, signal: activeSignal, scope }));
          case 'storage.delete': return await mutate(input.profile, activeSignal, () =>
            storage.delete({ ...input, signal: activeSignal, scope }));
          case 'web.interact': {
            if (!web) throw fault('CAPABILITY_UNAVAILABLE');
            const request = structuredClone(input.request);
            const target = webRequestURL(input.mode, request);
            const url = typeof target === 'string' && /^https?:\/\//i.test(target)
              ? validateURL(target) : undefined;
            const httpProfile = input.profile.replace(/:web$/, ':http');
            request.cookies = cookies.forWeb(httpProfile, url, request.headers);
            if (url) {
              const cookie = cookies.get(httpProfile, url);
              request.headers = { ...(request.headers ?? {}) };
              if (cookie && !Object.keys(request.headers).some(key => key.toLowerCase() === 'cookie')) {
                request.headers.Cookie = cookie;
              }
            }
            const result = await web({ ...input, request, signal: activeSignal, scope });
            if (activeSignal.aborted) throw safeError(activeSignal.reason, 'CANCELLED');
            const envelope = result && typeof result === 'object' && Object.hasOwn(result, 'value') &&
              Object.hasOwn(result, 'url') && Object.hasOwn(result, 'headers');
            const changes = [];
            if (result && typeof result === 'object' && result.headers) {
              const headers = responseHeaders(result.headers);
              if (headers['set-cookie']?.length && (result.url || url)) {
                changes.push({ url: validateURL(result.url || url), values: headers['set-cookie'] });
              }
            }
            if (envelope && Array.isArray(result.cookieChanges)) {
              for (const change of result.cookieChanges) {
                changes.push({ url: validateURL(change.url), values: [change.setCookie] });
              }
            }
            if (changes.length) await mutate(httpProfile, activeSignal, () => {
              for (const change of changes) cookies.set(httpProfile, change.url, change.values);
            });
            return envelope ? result.value : result;
          }
          default: throw fault('CAPABILITY_UNAVAILABLE');
        }
      } catch (error) {
        if (onDiagnostic) {
          try { onDiagnostic({ name, code: safeError(error, 'CAPABILITY_UNAVAILABLE').code }); }
          catch { /* Diagnostics do not affect capability results. */ }
        }
        throw safeError(error, name === 'http.request' ? 'NETWORK_ERROR' : 'CAPABILITY_UNAVAILABLE');
      }
    },
    snapshotProfiles(prefix) { return cloneJSONValue(capture(prefix)); },
    restoreProfiles(prefix, state) {
      requireValue(typeof storage.restore === 'function', 'CAPABILITY_UNAVAILABLE');
      restore(prefix, cloneJSONValue(state));
    },
    async releaseProfiles(prefix, except = '') {
      requireValue(typeof prefix === 'string' && prefix.length > 0 &&
        typeof except === 'string');
      await Promise.allSettled([...mutations]
        .filter(([name]) => shouldReleaseProfile(name, prefix, except))
        .map(([, work]) => work));
      cookies.release(prefix, except);
      await storage.releaseProfiles(prefix, except);
    },
  });
}
