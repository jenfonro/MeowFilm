import { createHash } from 'node:crypto';
import { ScriptHostError } from '@meowfilm/script-host';
import { BridgeError } from '@meowfilm/runtime-bridge';
import { isRawJSON } from '@meowfilm/runtime-bridge/json';

/** Platforms an LX source can resolve for the native music catalog. */
export const musicPlatforms = Object.freeze(['wy', 'tx', 'kw', 'kg', 'mg']);
export const checkTimeout = 15000;
// Public catalog identifiers of one well-known recording per platform. A pass
// means "this sample resolved", never "every song or quality is playable".
const checkSamples = Object.freeze({
  wy: Object.freeze({ name: '海阔天空', singer: 'Beyond', songmid: '347230' }),
  tx: Object.freeze({ name: '晴天', singer: '周杰伦', songmid: '0039MnYb0qxYhV' }),
  kw: Object.freeze({ name: '晴天', singer: '周杰伦', songmid: '838607' }),
  kg: Object.freeze({ name: '晴天', singer: '周杰伦', hash: '30ece05c17d4e9ec8ba0ef9f96e7a07c' }),
  mg: Object.freeze({ name: '晴天', singer: '周杰伦', songmid: '69984639', copyrightId: '69984639' }),
});
const checkQualities = ['128k', '192k', '320k', 'flac', 'flac24bit', 'master'];
const restrictedMedia = ['freeTrialInfo', 'trial', 'preview', 'drm', 'encrypted', 'requiresLicense', 'licenseRequired'];
const forbiddenHeaders = new Set(['host', 'range', 'accept-encoding', 'connection', 'keep-alive', 'te',
  'trailer', 'transfer-encoding', 'upgrade', 'expect', 'content-length']);
export const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export const sitePattern = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
export const control = /[\u0000-\u001f\u007f]/;

export class Failure extends Error {
  constructor(code) {
    super(typeof code === 'string' && /^[A-Z][A-Z0-9_]{0,63}$/.test(code) ? code : 'SCRIPT_FAILURE');
    this.code = this.message;
  }
}

export const requireValue = (condition, code = 'INVALID_REQUEST') => { if (!condition) throw new Failure(code); };
export const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
export const digest = value => createHash('sha256').update(value).digest('hex');
const scalars = value => [...value].length;
export function fields(value, required) {
  requireValue(object(value) && required.every(key => Object.hasOwn(value, key)));
}
export function integer(value, min = 0) {
  requireValue(Number.isSafeInteger(value) && value >= min);
}
export function installation(value) {
  requireValue(typeof value === 'string' && uuidPattern.test(value));
}
export const plainText = (value, max, empty = true) => typeof value === 'string' &&
  (empty || value.length > 0) && (max === undefined || scalars(value) <= max) && !control.test(value);

// LX consumes JavaScript Numbers; never replace the exact stored JSON with this projection.
export function lxValue(value) {
  if (value === null || typeof value !== 'object') return value;
  if (isRawJSON(value)) return Number(value.rawJSON);
  let copy;
  for (const key of Object.keys(value)) {
    const child = value[key], next = lxValue(child);
    if (next !== child) {
      copy ??= Array.isArray(value) ? [...value] : { ...value };
      Object.defineProperty(copy, key, { value: next, enumerable: true, configurable: true, writable: true });
    }
  }
  return copy ?? value;
}

export function errorCode(error) {
  if (error instanceof Failure) return error.code;
  if (error instanceof BridgeError) return 'INVALID_REQUEST';
  if (error instanceof ScriptHostError) return ({
    INVALID_ARGUMENT: 'INVALID_REQUEST', HOST_CLOSED: 'CLOSED', CANCELLED: 'CANCELLED',
    TIMEOUT: 'TIMEOUT', STALE_SESSION: 'STALE_SOURCE', DISABLED: 'SOURCE_DISABLED',
    NOT_FOUND: 'SOURCE_NOT_FOUND', ALREADY_EXISTS: 'STALE_SOURCE',
    CAPABILITY_UNAVAILABLE: 'CAPABILITY_UNAVAILABLE', PERMISSION_DENIED: 'PERMISSION_DENIED',
    NATIVE_ARTIFACT_INVALID: 'CAPABILITY_UNAVAILABLE', NATIVE_ABI_MISMATCH: 'CAPABILITY_UNAVAILABLE',
    RESOURCE_LIMIT: 'LIMIT', NETWORK_ERROR: 'NETWORK_ERROR', STORAGE_ERROR: 'STORAGE_ERROR',
    STORAGE_CONFLICT: 'STORAGE_ERROR', CORRUPT_STORAGE: 'CORRUPT_STORAGE', SCRIPT_CLEANUP: 'SCRIPT_CLEANUP',
    UPSTREAM_HTTP_ERROR: 'UPSTREAM_HTTP', HTTP_ERROR: 'UPSTREAM_HTTP', INVALID_JSON: 'UPSTREAM_FORMAT',
    SCRIPT_PROTOCOL_ERROR: 'SCRIPT_PROTOCOL_ERROR', ROLLBACK_UNAVAILABLE: 'ROLLBACK_UNAVAILABLE',
  })[error.code] ?? 'SCRIPT_FAILURE';
  if (['STORAGE_CORRUPT', 'STORAGE_SCHEMA'].includes(error?.code)) return 'CORRUPT_STORAGE';
  if (['STORAGE_BUSY', 'STORAGE_CLOSED', 'STORAGE_CONFIGURATION', 'STORAGE_CONFLICT',
    'STORAGE_CONSTRAINT', 'STORAGE_DRIVER_REQUIRED', 'STORAGE_ERROR', 'STORAGE_FULL',
    'STORAGE_IO', 'STORAGE_READONLY', 'STORAGE_RESULT_LIMIT', 'UNSAFE_PATH'].includes(error?.code))
    return 'STORAGE_ERROR';
  return error?.name === 'AbortError' ? 'CANCELLED' : 'SCRIPT_FAILURE';
}

export function storageError(code) {
  return new ScriptHostError(({
    PERMISSION_DENIED: 'PERMISSION_DENIED', STALE_SOURCE: 'STALE_SESSION',
    CANCELLED: 'CANCELLED', CLOSED: 'HOST_CLOSED', TIMEOUT: 'TIMEOUT',
    LIMIT: 'RESOURCE_LIMIT', INVALID_REQUEST: 'INVALID_ARGUMENT', CORRUPT_STORAGE: 'CORRUPT_STORAGE',
  })[code] ?? 'STORAGE_ERROR');
}

const truthy = value => value !== null && value !== undefined &&
  (typeof value === 'object' || Boolean(value));

export function mediaHeaders(value) {
  if (value === undefined || value === null) return {};
  requireValue(object(value), 'INVALID_MEDIA_CANDIDATE');
  const seen = new Set(), headers = {};
  for (const [name, item] of Object.entries(value)) {
    const lower = name.toLowerCase();
    if (!/^[A-Za-z0-9!#$%&'*+.^_`|~-]+$/.test(name) || typeof item !== 'string' ||
        !/^[\u0020-\u007e]*$/.test(item)) throw new Failure('INVALID_MEDIA_CANDIDATE');
    if (seen.has(lower) || forbiddenHeaders.has(lower) || lower.startsWith('proxy-')) continue;
    seen.add(lower);
    headers[name] = item;
  }
  return headers;
}

/** The one musicUrl result contract shared by playback and checks. */
export function mediaCandidate(raw, expected) {
  requireValue(raw !== null && raw !== undefined && !(typeof raw === 'string' && raw.trim().length === 0),
    'MEDIA_UNAVAILABLE');
  const candidate = typeof raw === 'string' ? { url: raw } : raw;
  requireValue(object(candidate), 'INVALID_MEDIA_CANDIDATE');
  const url = candidate.url;
  requireValue(typeof url === 'string' && url.length > 0 &&
    !/[\u0000-\u0020\u007f]/.test(url), 'INVALID_MEDIA_CANDIDATE');
  let parsed;
  try { parsed = new URL(url); } catch { throw new Failure('INVALID_MEDIA_CANDIDATE'); }
  requireValue(['http:', 'https:'].includes(parsed.protocol) && parsed.hostname.length > 0 &&
    !parsed.username && !parsed.password, 'INVALID_MEDIA_CANDIDATE');
  requireValue(!restrictedMedia.some(flag => truthy(candidate[flag])), 'INVALID_MEDIA_CANDIDATE');
  let expiresAt = null;
  if (candidate.expiresAt !== undefined && candidate.expiresAt !== null) {
    requireValue(typeof candidate.expiresAt === 'number' && Number.isFinite(candidate.expiresAt),
      'INVALID_MEDIA_CANDIDATE');
    requireValue(candidate.expiresAt > Date.now(), 'EXPIRED_MEDIA_CANDIDATE');
    expiresAt = Math.floor(candidate.expiresAt);
  }
  for (const [field, value] of Object.entries(expected))
    requireValue(candidate[field] === undefined || candidate[field] === value, 'TARGET_CHANGED');
  const candidateDuration = typeof candidate.duration === 'number' && Number.isFinite(candidate.duration) && candidate.duration > 0
    ? candidate.duration : null;
  return { url, headers: mediaHeaders(candidate.headers), expiresAt, duration: candidateDuration };
}

/** LX musicInfo with the conventional mm:ss interval derived from a known duration. */
export function lxInfo(musicInfo) {
  const info = { ...musicInfo };
  if (typeof info.duration === 'number' && Number.isFinite(info.duration) && info.duration >= 0) {
    const pad = value => String(Math.floor(value)).padStart(2, '0');
    info.interval = `${pad(info.duration / 60)}:${pad(info.duration % 60)}`;
  }
  return info;
}

export function createMusicInvoker({
  host,
  catalogApi,
  operations,
  failures,
  temporaryUse,
  observations,
  live,
  retire,
  cleanup,
  locked,
  guard,
  isClosed,
}) {
  /** Cold startup is lazy; only an explicit management command may retry a failed owner. */
  async function ensureLoaded(item, signal, explicit = false) {
    const current = live(item.id);
    if (current?.state === 'ready' && current.contentHash === item.current.contentHash) return current;
    const failed = failures.get(item.id);
    if (!explicit) {
      requireValue(!current, 'SOURCE_DISABLED');
      if (failed?.contentHash === item.current.contentHash) throw new Failure(failed.code);
    }
    try {
      guard(signal);
      cleanup(item.id, current?.generation);
      const spec = { installationId: item.id, protocol: 'lx', enabled: true, source: catalogApi.readSource(item.current),
        contentHash: item.current.contentHash, version: item.current.version,
        config: {}, permissions: { storage: ['read', 'write'] } };
      if (current?.state === 'ready') await host.update(item.id, spec, { signal });
      else {
        if (current) await retire(item.id);
        cleanup(item.id);
        await host.install(spec, { signal });
      }
      guard(signal);
      const next = live(item.id);
      requireValue(next?.state === 'ready' && next.contentHash === item.current.contentHash &&
        next.version === item.current.version && next.protocol === 'lx', 'SCRIPT_INTEGRITY');
      cleanup(item.id, next.generation);
      failures.delete(item.id);
      return next;
    } catch (error) {
      if (!isClosed()) {
        const owner = catalogApi.catalog().installations.find(entry => entry?.id === item.id);
        const remaining = live(item.id);
        const retained = current?.state === 'ready' && remaining?.state === 'ready' &&
          remaining.generation === current.generation && remaining.contentHash === owner?.current.contentHash;
        if (!retained) {
          observations.delete(item.id);
          // Keep a failure marker against the attempted version: never poison an unrelated previous version.
          failures.set(item.id, { contentHash: item.current.contentHash, code: errorCode(error) });
          if (remaining) await retire(item.id);
        }
        cleanup(item.id, retained ? remaining.generation : undefined);
      }
      throw error;
    }
  }

  async function remember(item, record) {
    const declared = catalogApi.declaredOf(record);
    await catalogApi.edit(item.id, target => {
      if (target.current.contentHash !== record.contentHash ||
          catalogApi.sameDeclaration(target.declared, declared)) return false;
      target.declared = declared;
    });
    observations.set(item.id, host.observe(item.id));
  }

  /** Caller owns this installation's operation; catalog publication is synchronous. */
  async function replace(id, current, previous, signal, { origin, enabled } = {}) {
    const finalEnabled = enabled === undefined ? catalogApi.find(id).enabled : enabled;
    guard(signal);
    const item = catalogApi.find(id);
    if (item.current.contentHash === current.contentHash) {
      if (finalEnabled === false && (item.enabled || live(id))) {
        temporaryUse.delete(id); observations.delete(id); await retire(id); cleanup(id); failures.delete(id);
      } else if (finalEnabled === true && !item.enabled) {
        await ensureLoaded(item, signal, true);
        observations.set(id, host.observe(id));
      }
      if ((origin && (item.origin.kind !== origin.kind || item.origin.url !== origin.url)) || finalEnabled !== item.enabled) {
        await catalogApi.edit(id, target => { if (origin) target.origin = origin; target.enabled = finalEnabled; });
      }
      return { item: catalogApi.view(catalogApi.find(id)) };
    }
    const priorLive = live(id);
    const hadHealthyPrevious = priorLive?.state === 'ready' && priorLive.contentHash === item.current.contentHash;
    const candidate = { ...item, current, previous, enabled: finalEnabled, ...(origin ? { origin } : {}) };
    let record;
    try {
      if (finalEnabled === true) record = await ensureLoaded(candidate, signal, true);
      else {
        temporaryUse.delete(id); observations.delete(id);
        await retire(id); cleanup(id); failures.delete(id);
      }
      guard(signal);
      await catalogApi.edit(id, target => {
        Object.assign(target, {
          current,
          previous,
          declared: record ? catalogApi.declaredOf(record) : null,
          check: null,
          enabled: finalEnabled,
          ...(origin ? { origin } : {}),
        });
      });
      if (record) observations.set(id, host.observe(id));
    } catch (error) {
      if (record && !isClosed()) {
        failures.set(id, { contentHash: current.contentHash, code: errorCode(error) });
        const remaining = live(id);
        if (hadHealthyPrevious && remaining?.contentHash === current.contentHash) {
          let restored = null;
          try {
            await host.rollback(id);
            restored = live(id);
          } catch { restored = null; }
          if (restored?.state === 'ready' && restored.contentHash === item.current.contentHash) {
            observations.set(id, host.observe(id));
            cleanup(id, restored.generation);
          } else {
            observations.delete(id);
            await retire(id);
            cleanup(id);
          }
        } else if (remaining && remaining.contentHash !== item.current.contentHash) {
          observations.delete(id);
          await retire(id);
          cleanup(id);
        }
      }
      throw error;
    }
    failures.delete(id);
    return { item: catalogApi.view(catalogApi.find(id)) };
  }

  async function run(id, siteId, operation, payload, signal, accept) {
    const record = await locked(id, signal, async scoped => {
      const item = catalogApi.find(id);
      requireValue(item.enabled, 'SOURCE_DISABLED');
      const loaded = await ensureLoaded(item, scoped);
      await remember(item, loaded);
      return loaded;
    });
    const invocation = host.invoke({ installationId: id, generation: record.generation, siteId, operation, payload });
    invocation.catch(() => {});
    let onAbort, value;
    try {
      value = signal ? await Promise.race([invocation, new Promise((_, reject) => {
        onAbort = () => reject(new Failure('CANCELLED'));
        if (signal.aborted) onAbort();
        else signal.addEventListener('abort', onAbort, { once: true });
      })]) : await invocation;
    } finally {
      if (onAbort) signal.removeEventListener('abort', onAbort);
    }
    guard(signal);
    const now = live(id), item = catalogApi.find(id);
    requireValue(item.enabled && now?.state === 'ready' && now.generation === record.generation &&
      item.current.contentHash === record.contentHash, 'STALE_SOURCE');
    return accept(value ?? null, record);
  }

  function releaseTemporary(id, generation) {
    const use = temporaryUse.get(id);
    if (use?.generation !== generation) return false;
    if (use.count > 1) { use.count--; return false; }
    return temporaryUse.delete(id);
  }

  /** Light check: one public sample per declared platform, its basic declared quality,
   * the musicUrl result contract only. Never downloads audio or changes enablement. */
  async function check(id, signal) {
    let loaded;
    try {
      loaded = await locked(id, signal, async scoped => {
        guard(scoped);
        const item = catalogApi.find(id);
        const record = await ensureLoaded(item, scoped);
        try { await remember(item, record); }
        catch (error) {
          if (!item.enabled && !temporaryUse.has(id)) {
            await retire(id);
            cleanup(id);
          }
          throw error;
        }
        if (!item.enabled) {
          const use = temporaryUse.get(id);
          temporaryUse.set(id, { generation: record.generation,
            count: use?.generation === record.generation ? use.count + 1 : 1 });
        }
        return { item, record };
      });
    } catch (error) {
      const code = errorCode(error);
      if (['CANCELLED', 'CLOSED', 'STALE_SOURCE', 'SOURCE_NOT_FOUND', 'CORRUPT_STORAGE', 'STORAGE_ERROR', 'SCRIPT_CLEANUP'].includes(code)) throw error;
      const item = catalogApi.find(id);
      const outcome = { contentHash: item.current.contentHash, checkedAt: Date.now(), failure: code, sites: {} };
      await catalogApi.edit(id, target => {
        if (target.current.contentHash !== outcome.contentHash) return false;
        target.check = outcome;
      });
      return { item: catalogApi.view(catalogApi.find(id)) };
    }
    const { item, record } = loaded;
    const checkedAt = Date.now();
    let results;
    try {
      results = await Promise.all(musicPlatforms.map(async platform => {
        const capability = record.capabilities[platform];
        const qualitys = Array.isArray(capability?.qualitys) ? capability.qualitys : [];
        const quality = capability?.actions?.includes('musicUrl') && qualitys.length > 0
          ? checkQualities.find(type => qualitys.includes(type)) ?? qualitys[0] ?? null : null;
        if (!quality) return [platform, { state: 'unsupported', quality: null, sample: null, code: null }];
        const { name, singer, ...locator } = checkSamples[platform];
        const sample = `${platform}:${locator.songmid ?? locator.hash}`;
        try {
          const invocation = host.invoke({ installationId: id, generation: record.generation, siteId: platform,
            operation: 'musicUrl', payload: { type: quality, musicInfo: { name, singer, ...locator } } });
          invocation.catch(() => {});
          let timer, onAbort;
          const value = await Promise.race([
            invocation,
            new Promise((_, reject) => {
              timer = setTimeout(() => reject(new Failure('TIMEOUT')), checkTimeout);
              onAbort = () => reject(signal.reason ?? new Failure('CANCELLED'));
              signal?.addEventListener('abort', onAbort, { once: true });
              if (signal?.aborted) onAbort();
            }),
          ]).finally(() => {
            clearTimeout(timer);
            signal?.removeEventListener('abort', onAbort);
          });
          mediaCandidate(value ?? null, { installationId: id, siteKey: platform, requestedQuality: quality });
          return [platform, { state: 'ok', quality, sample, code: null }];
        } catch (error) {
          if (signal.aborted || isClosed()) throw error;
          return [platform, { state: 'failed', quality, sample, code: errorCode(error) }];
        }
      }));
    } finally {
      if (!isClosed()) await operations.run(id, async () => {
        const now = live(id);
        const owner = catalogApi.catalog().installations.find(entry => entry?.id === id);
        if (releaseTemporary(id, record.generation) && now?.generation === record.generation && !owner?.enabled) {
          observations.delete(id);
          await retire(id);
          cleanup(id);
        }
        // Another lifecycle command replaced this generation: its results are not this content's facts.
        if (results) requireValue(now?.state === 'ready' && now.generation === record.generation, 'STALE_SOURCE');
      });
    }
    guard(signal);
    const outcome = { contentHash: record.contentHash, checkedAt, failure: null, sites: Object.fromEntries(results) };
    await catalogApi.edit(id, target => {
      if (target.current.contentHash !== outcome.contentHash) return false;
      target.check = outcome;
      if (target.declared?.contentHash !== record.contentHash) target.declared = catalogApi.declaredOf(record);
    });
    return { item: catalogApi.view(catalogApi.find(item.id)) };
  }

  return { ensureLoaded, remember, replace, run, check };
}
