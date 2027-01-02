import { describeDanmaku } from './danmaku.js';
import { randomUUID } from 'node:crypto';
import { isRawJSON } from '@meowfilm/runtime-bridge/json';
import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';
import { normalizeTitleKey as sharedNormalizeTitleKey } from '@meowfilm/film-rules/text';
import { expandDetailNavigation } from './detail-navigation.js';
import { normalizeDetail } from './recognition.js';
import { createRecognitionRules } from './rules.js';
import { createMetadataCache } from './metadata-cache.js';
import { createPlayRouteCache, playRouteKey } from './play-route-cache.js';
import { checkSource, clone, fail, identity, isIdentifier, object, parseSourceValue, requireValue,
  sourceRevision, text } from './identity.js';

const HOUR = 3_600_000;
const ADDRESS = 3 * 60_000;
const providers = ['baidu', 'quark', 'uc', 'tianyi', 'yidong'];
const sourceErrorCodes = {
  INVALID_ARGUMENT: 'INVALID_REQUEST', HOST_CLOSED: 'CLOSED', SERVICE_CLOSED: 'CLOSED',
  STALE_SESSION: 'STALE_SOURCE', DISABLED: 'SOURCE_DISABLED', STARTING: 'CAPABILITY_UNAVAILABLE',
  LIMIT: 'RESOURCE_LIMIT', UPSTREAM_HTTP_ERROR: 'UPSTREAM_HTTP', HTTP_ERROR: 'UPSTREAM_HTTP',
  INVALID_JSON: 'UPSTREAM_FORMAT', INVALID_RESPONSE: 'UPSTREAM_FORMAT',
  SCRIPT_EXCEPTION: 'SCRIPT_FAILURE', SERVICE_ERROR: 'CAT_FAILURE',
  SOURCE_INTEGRITY: 'SOURCE_FAILURE', SOURCE_ENCODING: 'SOURCE_FAILURE',
  SOURCE_CLEANUP: 'SOURCE_FAILURE', SCRIPT_CLEANUP: 'SCRIPT_FAILURE',
  UNSUPPORTED_PROTOCOL: 'UNSUPPORTED_OPERATION', UNSUPPORTED_ACTION: 'UNSUPPORTED_OPERATION',
  UNSUPPORTED_RULE: 'UNSUPPORTED_OPERATION', UNSUPPORTED_DEPENDENCY: 'CAPABILITY_UNAVAILABLE',
  UNSUPPORTED_SCRIPT_ASYNC: 'SCRIPT_PROTOCOL_ERROR', UNSUPPORTED_OPTION: 'UNSUPPORTED_OPERATION',
  UNSUPPORTED_CRYPTO: 'CAPABILITY_UNAVAILABLE',
  UNMAPPED_LOCAL_URL: 'UPSTREAM_FORMAT', STORAGE_CONFLICT: 'STORAGE_ERROR',
  ALREADY_EXISTS: 'CAT_FAILURE', SERVICE_EXISTS: 'CAT_FAILURE', ROLLBACK_UNAVAILABLE: 'UNSUPPORTED_OPERATION',
};
const safeError = error => fail(error?.name === 'AbortError' ? 'CANCELLED'
  : error?.code === 'UPSTREAM_HTTP_ERROR' && error?.statusCode === 404 ? 'UNSUPPORTED_OPERATION'
    : Object.hasOwn(sourceErrorCodes, error?.code) ? sourceErrorCodes[error.code]
      : typeof error?.code === 'string' && /^[A-Z][A-Z0-9_]{0,63}$/.test(error.code) ? error.code : 'UPSTREAM_ERROR');
const accountDependency = (provider, revision) => ({ kind: 'account', domain: provider,
  ...(revision === undefined ? {} : { revision }) });

function sourceDependencies(source) {
  if (source.engine === 'pan') return [{ domain: source.key }];
  return [{ kind: 'source', domain: source.key, engine: source.engine,
    installationId: source.installationId, siteId: source.siteId,
    generation: source.generation, ...(source.revision === undefined ? {} : { revision: source.revision }),
    sourceRevision: sourceRevision(source) }];
}
function scriptDependencies(source) {
  return [...sourceDependencies(source), ...(source.engine === 'cat' ? [{ kind: 'script-account',
    installationId: source.installationId, generation: source.generation }] : [])];
}
function playbackSource(value) {
  if (value?.engine !== 'pan') return checkSource(value);
  requireValue(object(value) && text(value.key) && isIdentifier(value.detailId));
  return clone(value);
}
function scopeOf(source) {
  return { sourceKey: source.key, sourceRevision: sourceRevision(source),
    ...(source.engine === 'pan' ? {} : {
      sourceEngine: source.engine, sourceInstallationId: source.installationId, sourceGeneration: source.generation,
    }) };
}
function parsePositiveInt(...values) {
  for (const raw of values) {
    if (raw === undefined || raw === null || raw === '') continue;
    const textValue = isRawJSON(raw) ? raw.rawJSON.trim()
      : typeof raw === 'string' ? raw.trim()
      : typeof raw === 'number' && Number.isFinite(raw) ? String(raw) : '';
    if (!/^[1-9]\d*$/.test(textValue)) continue;
    const parsed = Number(textValue);
    if (Number.isSafeInteger(parsed) && parsed > 0) return parsed;
  }
  return undefined;
}
function extractPagedList(raw, page = 1) {
  if (raw === null || raw === undefined || typeof raw !== 'object') {
    return { items: [], page, hasMore: false, explicitPageCount: false, raw: { list: [] } };
  }
  const dataObj = object(raw) && object(raw.data) ? raw.data : null;
  let rows = null;
  if (Array.isArray(raw)) {
    rows = raw;
  } else {
    for (const candidate of [raw.list, raw.items, raw.vod_list, raw.data, dataObj?.list, dataObj?.items, dataObj?.vod_list]) {
      if (Array.isArray(candidate)) {
        rows = candidate;
        break;
      }
    }
  }
  const items = rows ? rows.filter(object) : [];
  const pageCount = parsePositiveInt(
    raw?.pagecount, raw?.pageCount, raw?.page_count,
    dataObj?.pagecount, dataObj?.pageCount, dataObj?.page_count,
  );
  const limit = parsePositiveInt(raw?.limit, dataObj?.limit);
  const total = parsePositiveInt(raw?.total, dataObj?.total);
  const explicitPageCount = pageCount !== undefined;
  const baseRaw = object(raw) ? { ...(dataObj ?? {}), ...raw } : {};
  const normalizedRaw = {
    ...baseRaw,
    list: items,
    ...(explicitPageCount ? { pagecount: pageCount, pageCount } : {}),
    ...(limit !== undefined ? { limit } : {}),
    ...(total !== undefined ? { total } : {}),
  };
  return {
    items,
    page,
    hasMore: explicitPageCount ? page < pageCount : items.length > 0,
    explicitPageCount,
    ...(explicitPageCount ? { pageCount } : {}),
    ...(limit !== undefined ? { limit } : {}),
    ...(total !== undefined ? { total } : {}),
    raw: normalizedRaw,
  };
}
function extractHomeCatalog(raw) {
  if (raw === null || raw === undefined || typeof raw !== 'object') {
    return { class: [], filters: {}, list: [] };
  }
  const dataObj = object(raw) && object(raw.data) ? raw.data : null;
  const paged = extractPagedList(raw, 1);
  let classes = [];
  if (!Array.isArray(raw)) {
    for (const candidate of [raw.class, raw.classes, raw.types, dataObj?.class, dataObj?.classes, dataObj?.types]) {
      if (Array.isArray(candidate)) {
        classes = candidate.filter(object);
        break;
      }
    }
  }
  const filtersCandidate = !Array.isArray(raw) ? (raw.filters ?? dataObj?.filters) : null;
  const filters = object(filtersCandidate) ? filtersCandidate : {};
  const baseRaw = object(raw) ? { ...(dataObj ?? {}), ...raw } : {};
  return {
    ...baseRaw,
    class: classes,
    filters,
    list: paged.items,
  };
}
function detailValue(raw, source, detailId, panSettings = { providers: {} }) {
  try {
    return normalizeDetail(raw, { source: { ...source, detailId }, panSettings });
  }
  catch (cause) { throw fail('UPSTREAM_FORMAT', { cause }); }
}
function metadataValue(provider, path, value, completeness) {
  requireValue(object(value) || Array.isArray(value), 'UPSTREAM_FORMAT');
  if (provider === 'douban' && path === 'search') {
    requireValue(Array.isArray(value.subjects?.items), 'UPSTREAM_FORMAT');
    const items = value.subjects.items.filter(row =>
      object(row) && object(row.target) && isIdentifier(row.target_id ?? row.target.id));
    return { ...value, subjects: { ...value.subjects, items } };
  } else if (provider === 'tmdb' && path === '/3/search/multi') {
    requireValue(Array.isArray(value.results), 'UPSTREAM_FORMAT');
    const results = value.results.filter(object);
    return { ...value, results };
  } else if (provider === 'tmdb' && /^\/3\/(?:search|discover|trending)\//.test(path)) {
    requireValue(Array.isArray(value.results), 'UPSTREAM_FORMAT');
    const results = value.results.filter(row => object(row) && isIdentifier(row.id));
    return { ...value, results };
  } else {
    const season = provider === 'tmdb' && /^\/3\/tv\/\d+\/season\/(\d+)$/.exec(path);
    const detail = /^(?:\/3|\/rexxar\/api\/v2)\/(movie|tv)\/(\d+)$/.exec(path);
    if (season) {
      requireValue(value.season_number === Number(season[1]) &&
        (value.episodes === undefined || Array.isArray(value.episodes)), 'UPSTREAM_FORMAT');
      if (Array.isArray(value.episodes)) {
        return {
          ...value,
          episodes: value.episodes.filter(row =>
            object(row) && Number.isSafeInteger(row.episode_number) && row.episode_number >= 0),
        };
      }
    } else if (detail) {
      requireValue(String(value.id) === detail[2] && text(value.title ?? value.name), 'UPSTREAM_FORMAT');
      if (completeness === 'complete' && provider === 'tmdb' && detail[1] === 'tv') {
        requireValue(Array.isArray(value.seasons), 'UPSTREAM_FORMAT');
      }
    } else requireValue(Array.isArray(value) || Object.keys(value).length > 0, 'UPSTREAM_FORMAT');
  }
  return value;
}

async function metadataSeason(record, recognition, signal) {
  return (await recognition.metadata(record, 'tv', { signal })).season ?? undefined;
}
function seasonEvidence(record, metadataId, season) {
  const count = typeof record.episodes_count === 'string' && /^\d+$/.test(record.episodes_count)
    ? Number(record.episodes_count) : record.episodes_count;
  if (!Number.isSafeInteger(count) || count <= 0) return undefined;
  const resolvedSeason = season !== undefined && season > 0 ? season : 1;
  return { season: resolvedSeason, episodeCount: count, metadataId, metadata: record };
}
async function doubanSeason(record, metadataId, recognition, signal) {
  return seasonEvidence(record, metadataId, await metadataSeason(record, recognition, signal));
}

function mediaValue(value) {
  if (typeof value === 'string') {
    const trimmed = value.trim();
    requireValue(trimmed.length > 0, 'MEDIA_UNAVAILABLE');
    value = { url: trimmed };
  } else if (Array.isArray(value)) {
    value = { url: value };
  }
  requireValue(object(value), 'UPSTREAM_FORMAT');
  if (value.url === undefined && value.playUrl === undefined && value.play_url === undefined && value.data !== undefined) {
    if (typeof value.data === 'string' || Array.isArray(value.data)) {
      value = { ...value, url: value.data };
    } else if (object(value.data)) {
      value = { ...value, ...value.data };
    }
  }
  const omitUndefinedEntries = record => Object.fromEntries(
    Object.entries(record).filter(([, item]) => item !== undefined),
  );
  const normalizeHeader = input => {
    if (input === undefined || input === null || input === '') return {};
    if (typeof input === 'string') {
      const cleaned = input.replace(/^\uFEFF/, '').trim();
      if (!cleaned) return {};
      try { input = JSON.parse(cleaned); } catch { requireValue(false, 'UPSTREAM_FORMAT'); }
    }
    if (input === null || input === undefined) return {};
    requireValue(object(input) && !Array.isArray(input), 'UPSTREAM_FORMAT');
    const proto = Object.getPrototypeOf(input);
    requireValue(proto === Object.prototype || proto === null, 'UPSTREAM_FORMAT');
    const entries = [];
    for (const [key, item] of Object.entries(input)) {
      if (item === undefined || item === null) continue;
      if (typeof item === 'string' || typeof item === 'number' || typeof item === 'boolean') {
        if (typeof item === 'number' && !Number.isFinite(item)) continue;
        entries.push([key, String(item)]);
      } else if (Array.isArray(item)) {
        const joined = item
          .filter(part => typeof part === 'string' || typeof part === 'number' || typeof part === 'boolean')
          .map(String)
          .join(', ');
        if (joined) entries.push([key, joined]);
      } else {
        requireValue(false, 'UPSTREAM_FORMAT');
      }
    }
    return Object.fromEntries(entries);
  };
  const mergeHeaders = (...inputs) => {
    const merged = new Map();
    for (const input of inputs) for (const [key, item] of Object.entries(normalizeHeader(input))) {
      merged.set(key.toLowerCase(), [key.toLowerCase(), item]);
    }
    return Object.fromEntries(merged.values());
  };
  let headers = mergeHeaders(value.header, value.headers);
  const tryNormalizeAddress = item => {
    if (typeof item !== 'string') return null;
    const trimmed = item.trim();
    if (!/^https?:\/\//i.test(trimmed) || /[\u0000-\u001f\u007f]/.test(trimmed)) return null;
    try { return new URL(trimmed).href; } catch { return null; }
  };
  const normalizeAddress = item => {
    const normalized = tryNormalizeAddress(item);
    requireValue(normalized, 'MEDIA_UNAVAILABLE');
    return normalized;
  };
  let url = value.url ?? value.playUrl ?? value.play_url;
  if (Array.isArray(url)) {
    if (url.some(object)) {
      const normalized = [];
      for (const item of url) {
        if (object(item)) {
          const addr = tryNormalizeAddress(item.url ?? item.playUrl ?? item.play_url);
          if (!addr) continue;
          const row = { ...omitUndefinedEntries(item), name: text(item.name ?? item.label), url: addr };
          delete row.header;
          row.headers = mergeHeaders(headers, item.header, item.headers);
          normalized.push(row);
        } else if (typeof item === 'string') {
          const addr = tryNormalizeAddress(item);
          if (addr) normalized.push({ name: '', url: addr, headers });
        }
      }
      requireValue(normalized.length > 0, 'MEDIA_UNAVAILABLE');
      url = normalized;
    } else if (url.length >= 2 && url.length % 2 === 0 &&
      url.every((item, index) => index % 2 !== 0 || (typeof item === 'string' && !/^https?:\/\//i.test(item.trim())))) {
      const normalized = [];
      for (let index = 0; index < url.length; index += 2) {
        const label = typeof url[index] === 'string' ? url[index].trim() : '';
        const addr = tryNormalizeAddress(url[index + 1]);
        if (addr) normalized.push({ name: label, url: addr, headers });
      }
      requireValue(normalized.length > 0, 'MEDIA_UNAVAILABLE');
      url = normalized;
    } else {
      const normalized = url.map(tryNormalizeAddress).filter(Boolean);
      requireValue(normalized.length > 0, 'MEDIA_UNAVAILABLE');
      url = normalized;
    }
  } else if (object(url)) {
    const singleRawUrl = url.url ?? url.playUrl ?? url.play_url;
    if (typeof singleRawUrl === 'string') {
      headers = mergeHeaders(headers, url.header, url.headers);
      url = normalizeAddress(singleRawUrl);
    } else {
      const entries = [];
      for (const [name, address] of Object.entries(url)) {
        if (typeof address === 'string') {
          const addr = tryNormalizeAddress(address);
          if (addr) entries.push({ name, url: addr, headers });
        } else if (object(address)) {
          const addr = tryNormalizeAddress(address.url ?? address.playUrl ?? address.play_url);
          if (addr) {
            entries.push({
              name: text(address.name ?? address.label) || name,
              url: addr,
              headers: mergeHeaders(headers, address.header, address.headers),
            });
          }
        }
      }
      requireValue(entries.length > 0, 'MEDIA_UNAVAILABLE');
      url = entries;
    }
  } else {
    url = normalizeAddress(url);
  }
  const format = value.format ?? value.type;
  const subs = value.subs ?? value.subt ?? value.subtitles ?? value.subtitle;
  return {
    ...omitUndefinedEntries(value),
    danmaku: describeDanmaku(value),
    url,
    header: headers,
    headers,
    ...(format === undefined ? {} : { format }),
    ...(subs === undefined ? {} : { subs }),
    ...(value.parse === undefined ? {} : { parse: value.parse }),
    ...(value.jx === undefined ? {} : { jx: value.jx }),
  };
}
function addressTTL(value, at) {
  if (value.expiresAt === undefined) return ADDRESS;
  requireValue(Number.isFinite(value.expiresAt) && value.expiresAt > at, 'MEDIA_UNAVAILABLE');
  return Math.min(ADDRESS, value.expiresAt - at);
}
function normalizeTitleKey(value, kind) {
  return sharedNormalizeTitleKey(text(value), kind);
}
function recordTitleKeys(record, kind) {
  const keys = [];
  for (const field of ['title', 'original_title', 'name', 'original_name']) {
    const key = normalizeTitleKey(record?.[field], kind);
    if (key) keys.push(key);
  }
  return keys;
}
function tmdbRecordYear(record, kind) {
  const field = kind === 'movie' ? 'release_date' : 'first_air_date';
  return typeof record?.[field] === 'string' && /^\d{4}/.test(record[field])
    ? Number(record[field].slice(0, 4)) : null;
}

/** All values, timestamps and completeness live in the one injected cache. */
export function createPlaybackData({ providerPorts, normalizeTmdbQuery, cache, dataRoot, openDatabase, debug, sourceRegistry }) {
  requireValue(object(providerPorts) && typeof normalizeTmdbQuery === 'function' && cache);
  const lifetime = new AbortController();
  const pending = new Set();
  const cacheOwner = { domain: 'film-data', owner: randomUUID() };
  let interceptionInfo = { providers: {}, revision: 'unavailable' };
  const interception = async options => {
    interceptionInfo = await (sourceRegistry?.panInterceptionInfo?.(options) ??
      { providers: {}, revision: 'unavailable' });
    return interceptionInfo;
  };
  const metadataCache = createMetadataCache({ dataRoot, openDatabase, cache, owner: cacheOwner, normalizeError: safeError,
    decodeValue: metadataValue, debug });
  const playRoutes = createPlayRouteCache(dataRoot, openDatabase);
  let closed = false, closing;

  function open(signal) {
    requireValue(!closed, 'CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
  }
  function time() {
    return Date.now();
  }
  function start(dependencies, run, parent) {
    open(parent);
    const controller = new AbortController();
    const signal = AbortSignal.any([lifetime.signal, controller.signal]);
    const work = { controller, signal, dependencies };
    pending.add(work);
    work.done = Promise.resolve().then(() => { open(signal); return run(signal); })
      .then(value => { open(signal); return value; })
      .catch(error => { throw safeError(error); })
      .finally(() => pending.delete(work));
    work.done.catch(() => {});
    return work;
  }
  function wait(work, signal) {
    if (signal?.aborted || work.signal.aborted) return Promise.reject(fail('CANCELLED'));
    return new Promise((resolve, reject) => {
      let settled = false;
      const finish = (settle, value) => {
        if (settled) return;
        settled = true;
        signal?.removeEventListener('abort', cancel);
        work.signal.removeEventListener('abort', cancel);
        settle(value);
      };
      const cancel = () => finish(reject, fail(closed ? 'CLOSED' : 'CANCELLED'));
      signal?.addEventListener('abort', cancel, { once: true });
      work.signal.addEventListener('abort', cancel, { once: true });
      work.done.then(value => finish(resolve, value), error => finish(reject, error));
    });
  }
  function execute(dependencies, { signal, canSchedule }, run) {
    requireValue(canSchedule === undefined || typeof canSchedule === 'function');
    open(signal);
    return wait(start(dependencies, ownedSignal => {
      const checkSchedule = () => {
        open(ownedSignal);
        open(signal);
        requireValue(canSchedule === undefined || canSchedule(), 'CANCELLED');
      };
      checkSchedule();
      return run(ownedSignal, checkSchedule);
    }), signal);
  }
  function call(id, operation, params, signal, dependencies, checkSchedule, context = {}) {
    checkSchedule?.();
    return start(dependencies, async ownedSignal => {
      const handler = providerPorts[id]?.[operation];
      requireValue(typeof handler === 'function', 'CAPABILITY_UNAVAILABLE');
      const reply = await handler(params, { ...context, signal: ownedSignal });
      open(ownedSignal);
      requireValue(object(reply) && typeof reply.ok === 'boolean', 'UPSTREAM_FORMAT');
      if (!reply.ok) throw safeError(reply);
      requireValue(Object.hasOwn(reply, 'value'), 'UPSTREAM_FORMAT');
      return reply.value;
    }, signal).done;
  }
  const cacheKey = request => identity('film-data', request);
  const record = (request, value, completeness, fetchedAt, expiresAt) =>
    ({ ...request, value, completeness, fetchedAt, expiresAt });
  async function load(request, producer, { ttl, completeness = 'complete', dependencies, signal, checkSchedule, refresh = false, onFlight }) {
    open(signal);
    checkSchedule?.();
    return cache.load(cacheKey(request), async producerSignal => {
      const value = await producer(producerSignal);
      const at = time();
      const duration = typeof ttl === 'function' ? ttl(value, at, completeness) : ttl;
      return record(request, value, completeness, at, at + duration);
    }, { ttl: (entry, at) => Math.max(0, entry.expiresAt - at), completeness, signal,
      dependencies: [cacheOwner, ...dependencies], refresh, ...(onFlight ? { onFlight } : {}) });
  }
  const sourceRequest = (kind, source, fields) => ({ kind,
    source: { key: source.key, engine: source.engine, installationId: source.installationId,
      siteId: source.siteId, generation: source.generation,
      ...(source.revision === undefined ? {} : { revision: source.revision }) }, ...fields });

  async function liveSource(source, signal, checkSchedule) {
    const status = await call(source.engine, 'status', {}, signal, sourceDependencies(source), checkSchedule);
    requireValue(Array.isArray(status?.instances), 'UPSTREAM_FORMAT');
    const instance = status.instances.find(row => row.installationId === source.installationId);
    requireValue(instance && instance.generation === source.generation &&
      !['closed', 'closing', 'stopped', 'unloaded', 'failed', 'error'].includes(instance.state), 'STALE_SOURCE');
    if (source.engine === 'cat') {
      requireValue(Array.isArray(instance.sites) &&
        instance.sites.some(site => site.key === source.siteId), 'STALE_SOURCE');
    } else {
      requireValue(instance.revision === source.revision, 'STALE_SOURCE');
      requireValue(instance.protocol === 'cat' && source.siteId === 'source', 'UNSUPPORTED_OPERATION');
    }
  }
  async function invoke(source, action, payload, signal, checkSchedule, timeoutMs) {
    const value = await call(source.engine, 'invoke', source.engine === 'cat' ? {
      installationId: source.installationId, generation: source.generation,
      siteId: source.siteId, operation: action, payload,
    } : {
      installationId: source.installationId, revision: source.revision,
      generation: source.generation, action, payload,
    }, signal, scriptDependencies(source), checkSchedule, timeoutMs === undefined ? {} : { timeoutMs });
    return parseSourceValue(value);
  }
  async function catalog(source, action, payload = {}, { signal, canSchedule, refresh = false } = {}) {
    source = checkSource(source);
    requireValue(['home', 'category'].includes(action) && object(payload));
    const deps = scriptDependencies(source);
    return execute(deps, { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      const entry = await load(sourceRequest(action, source, { payload: clone(payload) }),
        async producerSignal => {
          await liveSource(source, producerSignal);
          const raw = await invoke(source, action, payload, producerSignal);
          if (action === 'home') return extractHomeCatalog(raw);
          return extractPagedList(raw, parsePositiveInt(payload.page, payload.pg) ?? 1).raw;
        },
        { ttl: HOUR, dependencies: deps, signal: ownedSignal, checkSchedule, refresh });
      return clone(entry.value);
    });
  }
  async function search(source, query, page = 1, { signal, canSchedule, refresh = false, timeoutMs } = {}) {
    source = checkSource(source);
    requireValue(text(query) && Number.isSafeInteger(page) && page > 0);
    const deps = scriptDependencies(source);
    return execute(deps, { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      const entry = await load(sourceRequest('search', source, { query, page }), async producerSignal => {
        await liveSource(source, producerSignal);
        const raw = await invoke(source, 'search', {
          ...(source.engine === 'cat' ? { wd: query } : { keyword: query }), quick: false, page,
        }, producerSignal, undefined, timeoutMs);
        return extractPagedList(raw, page).raw;
      }, { ttl: HOUR, dependencies: deps, signal: ownedSignal, checkSchedule, refresh });
      return clone(extractPagedList(entry.value, page));
    });
  }
  async function detailEntry(source, detailId, { signal, canSchedule, refresh = false, timeoutMs } = {}) {
    source = checkSource(source);
    requireValue(isIdentifier(detailId));
    const panSettings = await interception({ signal });
    const deps = [...scriptDependencies(source), { kind: 'pan-interception', domain: 'cat.interception', revision: panSettings.revision }];
    return execute(deps, { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      const entry = await load(sourceRequest('detail', source, { detailId, panInterception: panSettings.revision }), async producerSignal => {
        await liveSource(source, producerSignal);
        const initialRaw = await invoke(source, 'detail', { id: detailId }, producerSignal, undefined, timeoutMs);
        let normalized = detailValue(initialRaw, source, detailId, panSettings);
        let raw = initialRaw;
        if (normalized.navigationItems.length > 0) {
          raw = await expandDetailNavigation({
            source,
            detailId,
            initialRaw,
            fetchAction: (action, payload, activeSignal) =>
              invoke(source, action, payload, activeSignal, undefined, timeoutMs),
            signal: producerSignal,
            panSettings,
          });
          normalized = detailValue(raw, source, detailId, panSettings);
        }
        const cachedNormalized = { ...normalized };
        delete cachedNormalized.raw;
        return { raw, normalized: cachedNormalized, panSettings };
      }, { ttl: HOUR, dependencies: deps, signal: ownedSignal, checkSchedule, refresh });
      return { ...entry, value: entry.value.raw, normalized: entry.value.normalized, panSettings: entry.value.panSettings };
    });
  }
  async function detail(source, detailId, options = {}) {
    const entry = await detailEntry(source, detailId, options);
    return clone(entry.normalized);
  }

  /** Synchronous memory-cache peek for a page-1 site search (zero network I/O). */
  function cachedSearch(source, query, page = 1) {
    if (closed) return null;
    source = checkSource(source);
    requireValue(text(query) && Number.isSafeInteger(page) && page > 0);
    const entry = cache.read(cacheKey(sourceRequest('search', source, { query, page })));
    return entry === undefined ? null : clone(extractPagedList(entry.value, page));
  }

  /** Synchronous latest pan-interception revision for zero-await recognition cache checks. */
  function cachedInterceptionRevision() {
    return interceptionInfo.revision;
  }

  async function interceptionSettings({ signal, checkSchedule } = {}) {
    open(signal);
    checkSchedule?.();
    return interception({ signal });
  }
  async function invalidateInterception({ signal, canSchedule } = {}) {
    return execute([{ domain: 'cat.interception' }], { signal, canSchedule }, async (_ownedSignal, checkSchedule) => {
      await cache.invalidate(entry => entry.dependencies?.some(dep => dep.kind === 'pan-interception'));
      interceptionInfo = await interception();
      checkSchedule();
    });
  }
  async function readAccounts(signal, deps = providers.map(provider => accountDependency(provider)), checkSchedule) {
    const value = await call('pan', 'settings.get', {}, signal, deps, checkSchedule);
    requireValue(Array.isArray(value?.accounts), 'UPSTREAM_FORMAT');
    return value.accounts;
  }
  const TERMINAL_SHARE_BUSINESS_CODES = new Set([
    'SHARE_EXPIRED', 'SHARE_NOT_FOUND', 'NOT_FOUND',
    'SHARE_PASSWORD_REQUIRED', 'SHARE_PASSWORD_INVALID',
    'INVALID_SHARE', 'INVALID_URL',
  ]);
  const NON_NETWORK_PAN_CODES = new Set([
    'CANCELLED', 'CLOSED', 'NOT_CONFIGURED',
    'CORRUPT_STORAGE', 'STORAGE_ERROR',
    'AUTH_REQUIRED', 'AUTH_FAILED', 'LOGIN_EXPIRED',
    ...TERMINAL_SHARE_BUSINESS_CODES,
  ]);

  function selectedAccount(rows, provider, missing = 'NOT_CONFIGURED') {
    const matches = rows.filter(row => row?.provider === provider);
    requireValue(matches.length, missing);
    requireValue(matches.length === 1, 'UPSTREAM_FORMAT');
    const account = matches[0];
    if (account.errorCode !== undefined) {
      requireValue(['CORRUPT_STORAGE', 'STORAGE_ERROR', 'CLOSED'].includes(account.errorCode), 'UPSTREAM_FORMAT');
      if (account.errorCode === 'CORRUPT_STORAGE') {
        return { provider, configured: true, lazyVerify: true, revision: null };
      }
      throw fail(account.errorCode);
    }
    requireValue(Number.isSafeInteger(account.revision) && account.revision >= 0 &&
      typeof account.configured === 'boolean', 'UPSTREAM_FORMAT');
    return account;
  }

  async function panAccounts({ signal, canSchedule } = {}) {
    const deps = providers.map(provider => accountDependency(provider));
    return execute(deps, { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      const rows = await readAccounts(ownedSignal, deps, checkSchedule);
      const map = new Map();
      for (const provider of providers) {
        try {
          map.set(provider, selectedAccount(rows, provider));
        } catch (error) {
          if (['STORAGE_ERROR', 'CLOSED', 'CANCELLED'].includes(error?.code)) throw error;
        }
      }
      return map;
    });
  }

  async function loadShareFiles(account, share, signal, checkSchedule, refresh = false, panHealth = null) {
    const shareReq = { url: share.url, password: share.password ?? '' };
    if (account.lazyVerify === true) {
      const dependency = [accountDependency(share.provider)];
      try {
        const value = await call('pan', 'list', { provider: share.provider, share: shareReq },
          signal, dependency, checkSchedule);
        requireValue(Array.isArray(value?.files) && value.files.every(item => object(item) &&
          typeof item.name === 'string' && typeof item.path === 'string' && typeof item.playId === 'string'), 'UPSTREAM_FORMAT');
        panHealth?.recordSuccess(share.provider);
        return value.files;
      } catch (error) {
        const normalized = safeError(error);
        if (TERMINAL_SHARE_BUSINESS_CODES.has(normalized.code)) {
          panHealth?.recordSuccess(share.provider);
        } else if (!NON_NETWORK_PAN_CODES.has(normalized.code)) {
          panHealth?.recordNetworkFailure(share.provider);
        }
        throw normalized;
      }
    }
    const dependency = [accountDependency(share.provider, account.revision)];
    const request = {
      kind: 'pan-list',
      provider: share.provider,
      revision: account.revision,
      share: shareReq,
    };
    let joined = false;
    try {
      const entry = await load(request, async producerSignal => {
        try {
          const value = await call('pan', 'list', { provider: share.provider, share: shareReq },
            producerSignal, dependency);
          requireValue(Array.isArray(value?.files) && value.files.every(item => object(item) &&
            typeof item.name === 'string' && typeof item.path === 'string' && typeof item.playId === 'string'), 'UPSTREAM_FORMAT');
          return value;
        } catch (error) {
          const normalized = safeError(error);
          if (TERMINAL_SHARE_BUSINESS_CODES.has(normalized.code)) {
            return { terminalErrorCode: normalized.code, files: [] };
          }
          throw normalized;
        }
      }, {
        ttl: 5 * 60_000,
        dependencies: dependency,
        signal,
        checkSchedule,
        refresh,
        onFlight: (_meta, isJoined) => { joined = isJoined; },
      });
      panHealth?.recordSuccess(share.provider);
      if (entry.value.terminalErrorCode) throw fail(entry.value.terminalErrorCode);
      return entry.value.files;
    } catch (error) {
      const normalized = safeError(error);
      if (!joined && !NON_NETWORK_PAN_CODES.has(normalized.code)) {
        panHealth?.recordNetworkFailure(share.provider);
      }
      throw normalized;
    }
  }

  async function expand(source, line, { signal, canSchedule, refresh = false, panSettings, panHealth } = {}) {
    source = playbackSource(source);
    requireValue(object(line) && isIdentifier(line.id) && Array.isArray(line.episodes));
    panSettings ??= await interception({ signal });
    const shares = new Map();
    const references = line.episodes.map(episode => {
      requireValue(object(episode));
      let share = episode.share;
      const value = episode.playId ?? episode.id ?? episode.url;
      if (!share && source.engine === 'pan' && typeof value === 'string') share = parseShare(value);
      if (!share && source.engine === 'cat' && typeof value === 'string') {
        const candidate = parseShare(value);
        if (candidate && panSettings.providers?.[candidate.provider] === true) share = candidate;
      }
      if (!share) return undefined;
      requireValue(object(share) && providers.includes(share.provider) && text(share.url));
      if (share.installationId !== undefined || share.siteId !== undefined) {
        requireValue(share.installationId === source.installationId && share.siteId === source.siteId, 'STALE_SOURCE');
      }
      const key = identity(share.provider, share.url, share.password ?? '');
      shares.set(key, share);
      return key;
    });
    const deps = [...sourceDependencies(source), ...[...shares.values()].map(share => accountDependency(share.provider))];
    return execute(deps, { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      if (source.engine !== 'pan') await liveSource(source, ownedSignal, checkSchedule);
      if (!shares.size) return line;
      const rows = await readAccounts(ownedSignal, deps, checkSchedule);
      const lists = new Map();
      let anySkipped = false;
      await Promise.all([...shares].map(async ([key, share]) => {
        open(ownedSignal);
        const account = selectedAccount(rows, share.provider);
        if ((account.configured === false && !account.lazyVerify) || panHealth?.shouldSkip(share.provider)) {
          anySkipped = true;
          lists.set(key, { files: [], share, skipped: true });
          return;
        }
        const files = await loadShareFiles(account, share, ownedSignal, checkSchedule, refresh, panHealth);
        lists.set(key, { files, share, skipped: false });
      }));
      const episodes = [];
      const expanded = new Set();
      for (let index = 0; index < line.episodes.length; index++) {
        const key = references[index];
        if (key === undefined) episodes.push({ ...line.episodes[index], index: episodes.length });
        else if (!expanded.has(key)) {
          expanded.add(key);
          const { files, share } = lists.get(key);
          for (const item of files) episodes.push({
            ...clone(item),
            id: identity(source.key, line.id, item.playId),
            provider: share.provider,
            share,
            index: episodes.length,
          });
        }
      }
      return { ...line, episodes, expanded: !anySkipped };
    });
  }

  function metadataRequest(provider, path, query, imageSize) {
    requireValue(['tmdb', 'douban'].includes(provider) && text(path) && object(query));
    requireValue(provider === 'tmdb' ? path.startsWith('/3/') :
      path === 'search' || path.startsWith('/rexxar/api/v2/'));
    requireValue(!/[?#\\\u0000-\u0020]/.test(path));
    if (provider === 'douban' && path === 'search') {
      requireValue(text(query.query));
      query = { query: query.query };
    }
    else requireValue(Object.values(query).every(value => {
      const scalar = item => typeof item === 'string' || typeof item === 'boolean' ||
        typeof item === 'number' && Number.isFinite(item);
      return provider === 'douban' && Array.isArray(value) ? value.every(scalar) : scalar(value);
    }));
    if (provider === 'tmdb' && imageSize !== undefined) requireValue(
      typeof imageSize === 'string' && /^(?:original|[wh][1-9]\d*)$/.test(imageSize));
    if (provider === 'tmdb' && query.append_to_response !== undefined)
      requireValue(typeof query.append_to_response === 'string');
    return { kind: 'metadata', provider, path, query: clone(query),
      ...(provider === 'tmdb' ? { imageSize: imageSize ?? 'original' } : {}) };
  }

  async function settings(provider, signal, checkSchedule) {
    const value = await call(provider, 'settings.get', {}, signal, [{ domain: provider }], checkSchedule);
    requireValue(object(value) && text(value.revision), 'UPSTREAM_FORMAT');
    return value;
  }

  async function isMetadataConfigured(provider, { signal, checkSchedule } = {}) {
    if (!Object.hasOwn(providerPorts, provider)) return false;
    const cfg = await settings(provider, signal, checkSchedule);
    if (provider === 'tmdb') {
      const token = text(cfg.accessToken) || text(cfg.apiKey);
      let customHost = false;
      try { customHost = new URL(cfg.apiBase).hostname !== 'api.themoviedb.org'; } catch { /* ignore */ }
      return Boolean(token || customHost);
    }
    return provider === 'douban';
  }

  async function hasDoubanCookie({ signal, checkSchedule } = {}) {
    if (!Object.hasOwn(providerPorts, 'douban')) return false;
    const cfg = await settings('douban', signal, checkSchedule);
    return Boolean(text(cfg.cookie));
  }

  function configuredMetadataRequest(request, configuration) {
    return { ...request,
      query: request.provider === 'tmdb' ? normalizeTmdbQuery(request.path, request.query, configuration) : request.query,
      settings: { revision: configuration.revision } };
  }
  async function getMetadata(request, { signal, completeness = 'complete', checkSchedule, refresh = false, requestedEpisode } = {}) {
    requireValue(['partial', 'complete'].includes(completeness));
    requireValue(typeof refresh === 'boolean' && (requestedEpisode === undefined ||
      Number.isSafeInteger(requestedEpisode) && requestedEpisode > 0));
    const configuration = await settings(request.provider, signal, checkSchedule);
    if (request.provider === 'douban' && request.path === 'search') {
      // Guest mode strictly forbids calling searchDouban.
      requireValue(Boolean(text(configuration.cookie)), 'NOT_CONFIGURED');
    }
    const keyed = configuredMetadataRequest(request, configuration);
    const deps = [{ kind: 'metadata', domain: request.provider, revision: configuration.revision }];
    checkSchedule?.();
    return metadataCache.get(keyed, async (selected, producerSignal) => {
      const { provider, path, query, imageSize } = selected;
      const raw = await call(provider, provider === 'douban' && path === 'search' ? 'search' : 'request',
        provider === 'douban' && path === 'search' ? query : {
          path, query, ...(imageSize === undefined ? {} : { imageSize }),
        }, producerSignal, deps);
      return metadataValue(provider, path, raw, 'partial');
    }, { completeness, signal, refresh, requestedEpisode, checkSchedule });
  }
  function rawMetadata(entry) {
    if (entry?.cache.status === 'stale') throw fail(entry.cache.error?.code ?? 'STALE_METADATA');
    return entry?.value ?? null;
  }
  async function metadataEntry(provider, path, query = {},
    { signal, canSchedule, completeness = 'complete', imageSize, refresh = false, requestedEpisode } = {}) {
    const request = metadataRequest(provider, path, query, imageSize);
    return execute([{ domain: provider }], { signal, canSchedule },
      (ownedSignal, checkSchedule) => getMetadata(request,
        { signal: ownedSignal, completeness, checkSchedule, refresh, requestedEpisode }));
  }
  async function metadata(provider, path, query = {}, options = {}) {
    return rawMetadata(await metadataEntry(provider, path, query, options));
  }
  function targetRequest(target) {
    requireValue(['movie', 'tv'].includes(target.kind) && /^[1-9]\d*$/.test(String(target.metadataId)));
    return metadataRequest(target.metadataProvider, target.metadataProvider === 'tmdb'
      ? `/3/${target.kind}/${target.metadataId}` : `/rexxar/api/v2/${target.kind}/${target.metadataId}`,
    target.metadataProvider === 'tmdb' ? { append_to_response: 'credits,similar,images', include_image_language: 'zh,cn,en,null' } : {});
  }
  async function cachedTargetMetadataEntry(target) {
    requireValue(['movie', 'tv'].includes(target.kind) && /^[1-9]\d*$/.test(String(target.metadataId)));
    const request = targetRequest(target);
    return metadataCache.entry(request, { minimumCompleteness: 'partial' });
  }
  async function targetMetadataEntry(target, { signal, canSchedule, rules, refresh = false } = {}) {
    if (!target?.metadataProvider) { open(signal); return null; }
    const request = targetRequest(target);
    return execute([{ domain: target.metadataProvider }], { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      if (target.metadataProvider === 'tmdb' && !await isMetadataConfigured('tmdb', { signal: ownedSignal, checkSchedule })) {
        return null;
      }
      const entry = await getMetadata(request, { signal: ownedSignal, checkSchedule, refresh });
      const { value } = entry;
      if (target.metadataProvider === 'douban' && target.kind === 'tv') {
        checkSchedule();
        const titleSeason = await metadataSeason(value, createRecognitionRules(rules), ownedSignal);
        const season = seasonEvidence(value, target.metadataId, titleSeason);
        if (season || (Number.isSafeInteger(titleSeason) && titleSeason > 0)) {
          return {
            ...entry,
            value: {
              ...value,
              ...(Number.isSafeInteger(titleSeason) && titleSeason > 0 ? { titleSeason } : {}),
              ...(season ? { doubanSeasons: [season] } : {}),
            },
          };
        }
      }
      return entry;
    });
  }

  async function tmdbTargetEntry(seed, { metadata: seedMeta, rules, signal, canSchedule, refresh = false } = {}) {
    return execute([{ domain: 'tmdb' }], { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      if (!await isMetadataConfigured('tmdb', { signal: ownedSignal, checkSchedule })) return null;
      const recognition = createRecognitionRules(rules);
      const record = { ...seedMeta, ...seed };
      const kind = seed.kind === 'movie' ? 'movie' : 'tv';
      const hint = await recognition.metadata(record, kind, { signal: ownedSignal });
      const response = rawMetadata(await getMetadata(metadataRequest('tmdb', '/3/search/multi',
        { query: hint.query, page: 1 }, 'w500'), { signal: ownedSignal, checkSchedule, refresh }));
      const allowedKinds = seed.kind ? [seed.kind] : ['tv', 'movie'];
      const sameKind = response.results.filter(row => allowedKinds.includes(row?.media_type));
      const candidates = sameKind.filter(row =>
        Number.isSafeInteger(row.id) && row.id > 0 && text(row.title ?? row.name));
      requireValue(!sameKind.length || candidates.length, 'UPSTREAM_FORMAT');
      const seedTitles = new Set([
        hint.query, hint.title, record.title, record.name, record.original_title, record.original_name,
        ...(Array.isArray(record.aka) ? record.aka : []),
      ].map(value => normalizeTitleKey(value, kind)).filter(Boolean));
      const titleMatched = candidates.filter(row =>
        recordTitleKeys(row, row.media_type).some(key => seedTitles.has(key)));
      let selected = null;
      if (hint.year !== null) {
        selected = titleMatched.find(row => tmdbRecordYear(row, row.media_type) === hint.year) ?? null;
        if (!selected && kind === 'tv' && hint.season > 1) {
          selected = titleMatched.find(row => {
            const year = tmdbRecordYear(row, row.media_type);
            return year !== null && year <= hint.year;
          }) ?? null;
        }
      } else {
        selected = titleMatched[0] ?? null;
      }
      if (!selected) return null;
      const resolvedKind = selected.media_type;
      const matchedYear = tmdbRecordYear(selected, resolvedKind);
      const resolved = {
        kind: resolvedKind,
        title: selected.title ?? selected.name,
        metadataProvider: 'tmdb',
        metadataId: selected.id,
        ...(matchedYear === null && hint.year === null ? {} : { year: matchedYear ?? hint.year }),
      };
      const entry = await getMetadata(targetRequest(resolved), { signal: ownedSignal, checkSchedule, refresh });
      return { target: resolved, entry };
    });
  }

  async function doubanTargetEntry(seed, { rules, signal, canSchedule, refresh = false } = {}) {
    return execute([{ domain: 'douban' }], { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      if (!await hasDoubanCookie({ signal: ownedSignal, checkSchedule })) return null;
      const recognition = createRecognitionRules(rules);
      const kind = seed.kind === 'movie' ? 'movie' : 'tv';
      const hint = await recognition.metadata(seed, kind, { signal: ownedSignal });
      if (!text(hint.query)) return null;
      const expectedSeason = kind === 'tv'
        ? (Number.isSafeInteger(seed.season) && seed.season > 0 ? seed.season : (hint.season > 0 ? hint.season : 1))
        : null;
      let response;
      try {
        response = rawMetadata(await getMetadata(metadataRequest('douban', 'search', { query: hint.query }),
          { signal: ownedSignal, checkSchedule, refresh }));
      } catch (error) { throw error; }
      const seedTitles = new Set([hint.query, hint.title, seed.title].map(v => normalizeTitleKey(v, kind)).filter(Boolean));
      const items = (response?.subjects?.items ?? []).filter(row =>
        object(row?.target) && isIdentifier(row.target_id ?? row.target.id) &&
        (!seed.kind || (row.target_type ?? row.target.type) === seed.kind));
      const titleMatched = items.filter(row => seedTitles.has(normalizeTitleKey(row.target.title, row.target_type ?? kind)));
      if (!titleMatched.length) return null;
      let matched = null;
      if (kind === 'tv') {
        checkSchedule();
        const candHints = await recognition.batch(titleMatched.map(row => ({
          kind: 'metadata', record: row.target, contentKind: 'tv',
        })), { signal: ownedSignal });
        const idx = candHints.findIndex(candHint => {
          const candSeason = candHint?.season > 0 ? candHint.season : 1;
          return candSeason === expectedSeason;
        });
        if (idx >= 0) matched = titleMatched[idx];
      } else {
        matched = titleMatched[0];
      }
      if (!matched) return null;
      const resolvedKind = matched.target_type ?? matched.target.type ?? kind;
      const resolvedId = String(matched.target_id ?? matched.target.id);
      const resolved = { kind: resolvedKind, title: matched.target.title, metadataProvider: 'douban', metadataId: resolvedId };
      const entry = await targetMetadataEntry(resolved, { rules, signal: ownedSignal, canSchedule, refresh });
      return entry ? { target: resolved, entry } : null;
    });
  }

  async function metadataSourcesValue(target, rules, signal, checkSchedule, { doubanOnly = false } = {}) {
    if (!target.metadataProvider) return [];
    if (target.metadataProvider === 'tmdb' && !await isMetadataConfigured('tmdb', { signal, checkSchedule })) return [];
    const primaryRequest = targetRequest(target);
    const primary = rawMetadata(await getMetadata(primaryRequest, { signal, checkSchedule }));
    metadataValue(target.metadataProvider, primaryRequest.path, primary, 'complete');
    const recognition = createRecognitionRules(rules);
    checkSchedule?.();
    const hint = await recognition.metadata(primary, target.kind, { signal });
    const { title, query } = hint;
    const primarySeason = target.kind === 'tv' && target.metadataProvider === 'douban' ? hint.season ?? undefined : undefined;
    const base = { ...target, ...primary, kind: target.kind, title: query, year: hint.year ?? target.year,
      metadataProvider: target.metadataProvider, metadataId: target.metadataId };
    delete base.season; delete base.seasonHint; delete base.season_number;
    delete base.episode; delete base.globalEpisode;
    const primaryMetadata = Number.isSafeInteger(primarySeason) && primarySeason > 0
      ? { ...primary, titleSeason: primarySeason } : primary;
    const primaryRow = { provider: target.metadataProvider, metadataId: target.metadataId,
      kind: target.kind, title, metadata: primaryMetadata, association: { kind: 'identity' } };
    const result = [primaryRow];
    const opposite = target.metadataProvider === 'tmdb' ? 'douban' : 'tmdb';
    const found = [];

    const canSearchDouban = await hasDoubanCookie({ signal, checkSchedule });
    if (canSearchDouban && (opposite === 'douban' || target.metadataProvider === 'douban' && target.kind === 'tv')) {
      try {
        const response = rawMetadata(await getMetadata(metadataRequest('douban', 'search', { query }), { signal, checkSchedule }));
        for (const row of response.subjects.items) found.push({ ...row.target,
          id: row.target_id ?? row.target.id, kind: row.target_type ?? row.target.type,
          metadataProvider: 'douban', metadataId: row.target_id ?? row.target.id });
      } catch (error) {
        if (['CANCELLED', 'CLOSED'].includes(error?.code)) throw error;
        debug?.emit({ level: 'info', cat: 'film-catalog', sub: 'film.metadata.match', event: 'douban.search.degraded',
          data: { code: error?.code ?? null } });
      }
    }

    const canSearchTmdb = !doubanOnly && opposite === 'tmdb' && await isMetadataConfigured('tmdb', { signal, checkSchedule });
    if (canSearchTmdb) {
      let page = 1, pages = 1;
      const seen = new Set();
      const baseTitles = new Set([
        query, title, primary.title, primary.name, primary.original_title, primary.original_name,
        ...(Array.isArray(primary.aka) ? primary.aka : []),
      ].map(value => normalizeTitleKey(value, target.kind)).filter(Boolean));
      const strongMatchOnPage = rows => rows.some(row => {
        if (!recordTitleKeys(row, target.kind).some(key => baseTitles.has(key))) return false;
        if (base.year === undefined) return true;
        return tmdbRecordYear(row, target.kind) === base.year;
      });
      do {
        const response = rawMetadata(await getMetadata(metadataRequest('tmdb', `/3/search/${target.kind}`,
          { query, page }), { signal, checkSchedule }));
        pages = Number(response.total_pages ?? 1);
        requireValue(Number.isSafeInteger(pages) && pages >= 0, 'UPSTREAM_FORMAT');
        if (!response.results.length) break;
        const key = identity(response.results);
        if (seen.has(key)) break;
        seen.add(key);
        for (const row of response.results) found.push({ ...row, title: row.title ?? row.name,
          kind: target.kind, metadataProvider: 'tmdb', metadataId: row.id });
        if (strongMatchOnPage(response.results)) break;
        page++;
      } while (page <= Math.min(pages, 3));
    }

    const doubanSeasons = [];
    if (target.metadataProvider === 'douban' && target.kind === 'tv') {
      const row = seasonEvidence(primary, target.metadataId, primarySeason);
      if (row) doubanSeasons.push(row);
    }

    if (found.length) {
      const candidates = new Map();
      const eligible = found.filter(row => row.kind === target.kind && isIdentifier(row.metadataId));
      checkSchedule?.();
      const hints = await recognition.batch(eligible.map(rec => ({
        kind: 'metadata', record: rec, contentKind: target.kind,
      })), { signal });
      const matches = [];
      for (const [index, row] of eligible.entries()) {
        const actualSeason = target.kind === 'tv' ? hints[index].season ?? undefined : undefined;
        const expected = { ...base };
        const sameIdentity = row.metadataProvider === target.metadataProvider &&
          String(row.metadataId) === String(target.metadataId);
        if (row.metadataProvider === 'douban' && actualSeason !== undefined) {
          if (!sameIdentity && target.metadataProvider === 'douban') {
            delete expected.metadataProvider; delete expected.metadataId;
          }
          if (primarySeason > 1 ? actualSeason !== primarySeason : actualSeason > 1) {
            for (const key of ['year', 'release_date', 'first_air_date', 'pubdate']) delete expected[key];
          }
        }
        const knownYear = hints[index].year !== null && base.year !== undefined;
        if (!sameIdentity && !knownYear && actualSeason === undefined) continue;
        matches.push({ row, actualSeason, sameIdentity, expected });
      }
      checkSchedule?.();
      const matched = matches.length ? await recognition.batch(matches.map(({ row, expected }) => ({
        kind: 'match', record: row, target: expected,
      })), { signal }) : [];
      for (const [index, { row, actualSeason, sameIdentity }] of matches.entries()) {
        if (!sameIdentity && !matched[index]) continue;
        const group = row.metadataProvider === 'douban' && actualSeason !== undefined
          ? identity(row.metadataProvider, actualSeason) : identity(row.metadataProvider, 'identity');
        if (!candidates.has(group)) candidates.set(group, new Map());
        candidates.get(group).set(String(row.metadataId), { row, actualSeason });
      }
      const uniqueCandidates = [...candidates.values()]
        .filter(group => group.size === 1)
        .map(group => group.values().next().value);
      const confirmed = await Promise.all(uniqueCandidates.map(async ({ row, actualSeason }) => {
          checkSchedule?.();
          if (signal?.aborted) throw signal.reason ?? fail('CANCELLED');
          const provider = row.metadataProvider;
          const existing = result.find(item => item.provider === provider && String(item.metadataId) === String(row.metadataId));
          const value = existing?.metadata ?? rawMetadata(await getMetadata(targetRequest({ ...target,
            metadataProvider: provider, metadataId: row.metadataId }), { signal, checkSchedule }));
          const verified = { ...value, kind: target.kind, title: value.title ?? value.name,
            metadataProvider: provider, metadataId: value.id };
          checkSchedule?.();
          if (signal?.aborted) throw signal.reason ?? fail('CANCELLED');
          return { row, actualSeason, provider, existing, value, verified };
        }));
      const doubanTvConfirmed = confirmed.filter(({ provider }) => provider === 'douban' && target.kind === 'tv');
      checkSchedule?.();
      const doubanHints = doubanTvConfirmed.length ? await recognition.batch(
        doubanTvConfirmed.map(({ verified }) => ({ kind: 'metadata', record: verified, contentKind: target.kind })),
        { signal },
      ) : [];
      const doubanHintByItem = new Map(doubanTvConfirmed.map((item, idx) => [item, doubanHints[idx]]));
      for (const item of confirmed) {
        const { row, actualSeason, provider, existing, value } = item;
        const verifiedTitleSeason = provider === 'douban' && target.kind === 'tv'
          ? doubanHintByItem.get(item)?.season : undefined;
        const rowMetadata = Number.isSafeInteger(verifiedTitleSeason) && verifiedTitleSeason > 0
          ? { ...value, titleSeason: verifiedTitleSeason } : value;
        if (!existing) result.push({ provider, metadataId: row.metadataId, kind: target.kind,
          title: value.title ?? value.name, metadata: rowMetadata, association: {
            kind: actualSeason === undefined ? 'title-year' : 'title-season',
            targetProvider: target.metadataProvider, targetMetadataId: target.metadataId,
          } });
        if (provider === 'douban' && actualSeason !== undefined) {
          const selected = seasonEvidence(value, row.metadataId, verifiedTitleSeason ?? undefined);
          if (selected) doubanSeasons.push(selected);
        }
      }
    }

    const uniqueSeasons = new Map();
    for (const row of doubanSeasons) {
      const prior = uniqueSeasons.get(row.season);
      if (!uniqueSeasons.has(row.season)) uniqueSeasons.set(row.season, row);
      else if (prior && String(prior.metadataId) !== String(row.metadataId)) uniqueSeasons.set(row.season, null);
    }
    const seasons = [...uniqueSeasons.values()].filter(Boolean).sort((a, b) => a.season - b.season);
    for (const row of result) {
      if (row.provider === 'tmdb' && Array.isArray(row.metadata.seasons)) row.seasons = row.metadata.seasons;
      else if (row.provider === 'douban' && seasons.length) row.seasons = seasons;
    }
    const douban = result.find(row => row.provider === 'douban' &&
      target.metadataProvider === 'douban' && String(row.metadataId) === String(target.metadataId)) ??
      result.find(row => row.provider === 'douban' && String(row.metadataId) === String(seasons[0]?.metadataId)) ??
      result.find(row => row.provider === 'douban');
    return result.filter(row => row.provider !== 'douban' || row === douban);
  }

  async function metadataSources(target, { rules, signal, canSchedule } = {}) {
    return execute([{ domain: 'tmdb' }, { domain: 'douban' }], { signal, canSchedule },
      (ownedSignal, checkSchedule) => metadataSourcesValue(target, rules, ownedSignal, checkSchedule));
  }

  async function seasonMetadataEntry(target, season, { signal, canSchedule, rules, refresh = false, requestedEpisode } = {}) {
    if (!target?.metadataProvider) { open(signal); return null; }
    requireValue(target.kind === 'tv' && Number.isSafeInteger(season) && season >= 0);
    return execute([{ domain: target.metadataProvider }], { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      if (target.metadataProvider === 'tmdb') {
        if (!await isMetadataConfigured('tmdb', { signal: ownedSignal, checkSchedule })) return null;
        return getMetadata(metadataRequest('tmdb',
          `/3/tv/${target.metadataId}/season/${season}`, {}),
        { signal: ownedSignal, checkSchedule, refresh, requestedEpisode });
      }
      requireValue(target.metadataProvider === 'douban');
      const entry = await getMetadata(targetRequest(target), { signal: ownedSignal, checkSchedule, refresh, requestedEpisode });
      const primary = entry.value;
      checkSchedule();
      const row = await doubanSeason(primary, target.metadataId, createRecognitionRules(rules), ownedSignal);
      if (row?.season === season) return { ...entry, value: { ...primary, season, episodeCount: row.episodeCount } };
      rawMetadata(entry);
      const sources = await metadataSourcesValue(target, rules, ownedSignal, checkSchedule, { doubanOnly: true });
      const rows = sources.find(item => item.provider === 'douban')?.seasons ?? [];
      const selected = rows.find(item => item.season === season);
      if (!selected) return null;
      const selectedEntry = await getMetadata(targetRequest({ ...target, metadataId: selected.metadataId }),
        { signal: ownedSignal, checkSchedule, refresh, requestedEpisode });
      return { ...selectedEntry, value: { ...selectedEntry.value, season, episodeCount: selected.episodeCount } };
    });
  }

  const addressIdentity = (candidate, source) => identity(scopeOf(source), candidate.playId, candidate.flag);

  async function resolveValue(candidate, source, signal, checkSchedule, { refresh = false, account: preloadedAccount } = {}) {
    if (source.engine !== 'pan') await liveSource(source, signal, checkSchedule);
    if (candidate.share) {
      const panDependencies = [...sourceDependencies(source), accountDependency(candidate.share.provider),
        { kind: 'address', identity: addressIdentity(candidate, source) }];
      const resolveFromFiles = async forceRefresh => {
        const account = preloadedAccount ?? selectedAccount(await readAccounts(signal, panDependencies, checkSchedule), candidate.share.provider);
        let filePlayId = null;
        if (!forceRefresh && typeof candidate.playId === 'string' && candidate.playId.length > 0 && parseShare(candidate.playId) === null) {
          filePlayId = candidate.playId;
        } else {
          const files = await loadShareFiles(account, candidate.share, signal, checkSchedule, forceRefresh);
          const file = files.find(value => value.playId === candidate.playId) ??
            files.find(value => value.path === candidate.path &&
              [candidate.fileName, candidate.rawName, candidate.name].some(name => name &&
                (value.name === name || value.rawName === name)));
          requireValue(file, 'NOT_FOUND');
          filePlayId = file.playId;
        }
        if (account.lazyVerify === true) {
          const dependency = [...sourceDependencies(source), accountDependency(candidate.share.provider),
            { kind: 'address', identity: addressIdentity(candidate, source) }];
          const rawValue = await call('pan', 'play', {
            provider: candidate.share.provider, flag: candidate.flag, id: filePlayId,
          }, signal, dependency, checkSchedule);
          const at = time();
          const credentialSource = rawValue?.credentialSource === 'shared' ? 'shared' : 'own';
          const sharedRevision = credentialSource === 'shared' ? (rawValue?.sharedRevision ?? 0) : 0;
          return {
            ...mediaValue(clone(rawValue)),
            credentialSource,
            ...(sharedRevision > 0 ? { sharedRevision } : {}),
            skipRouteCache: true,
            resolvedAt: at,
            expiresAt: at + addressTTL(rawValue, at),
            scope: { ...scopeOf(source), accountProvider: candidate.share.provider },
          };
        }
        const dependency = [...sourceDependencies(source), accountDependency(candidate.share.provider, account.revision),
          { kind: 'address', identity: addressIdentity(candidate, source) }];
        const request = { kind: 'pan-play', source: scopeOf(source), provider: candidate.share.provider,
          revision: account.revision, playId: filePlayId };
        const entry = await load(request, producerSignal => call('pan', 'play', {
          provider: candidate.share.provider, flag: candidate.flag, id: filePlayId,
        }, producerSignal, dependency), { ttl: addressTTL, dependencies: dependency, signal, checkSchedule, refresh: forceRefresh });
        const credentialSource = entry.value?.credentialSource === 'shared' ? 'shared' : 'own';
        const sharedRevision = credentialSource === 'shared' ? (entry.value?.sharedRevision ?? 0) : 0;
        return { ...mediaValue(clone(entry.value)), credentialSource, ...(sharedRevision > 0 ? { sharedRevision } : {}),
          resolvedAt: entry.fetchedAt, expiresAt: entry.expiresAt,
          scope: { ...scopeOf(source), accountProvider: candidate.share.provider, accountRevision: account.revision } };
      };
      return resolveFromFiles(refresh);
    }
    requireValue(typeof candidate.playId === 'string' && candidate.playId.length > 0 && isIdentifier(candidate.flag));
    const dependencies = [...scriptDependencies(source),
      { kind: 'address', identity: addressIdentity(candidate, source) }];
    const request = sourceRequest('play', source, { flag: candidate.flag, playId: candidate.playId });
    const entry = await load(request, async producerSignal => mediaValue(await invoke(source, 'play', {
      flag: candidate.flag, id: candidate.playId, flags: [],
    }, producerSignal)), { ttl: addressTTL, dependencies, signal, checkSchedule, refresh });
    return { ...clone(entry.value), resolvedAt: entry.fetchedAt, expiresAt: entry.expiresAt, scope: scopeOf(source) };
  }

  function candidateDependencies(candidate, source) {
    return candidate.share ? [...sourceDependencies(source), accountDependency(candidate.share.provider)] : scriptDependencies(source);
  }
  async function resolve(candidate, { signal, canSchedule, mode, refresh = false } = {}) {
    requireValue(object(candidate));
    requireValue(mode === undefined || ['streaming', 'download'].includes(mode));
    const source = playbackSource(candidate.source);
    const resolveInScope = async (ownedSignal, checkSchedule) => {
      let account = null;
      let accountRevision = '';
      let skipRouteCache = false;
      if (candidate.share) {
        const accounts = await readAccounts(ownedSignal, [accountDependency(candidate.share.provider)], checkSchedule);
        account = selectedAccount(accounts, candidate.share.provider);
        if (account.lazyVerify === true) {
          skipRouteCache = true;
        } else {
          accountRevision = String(account.revision);
        }
      }
      const routeKey = playRouteKey(source, candidate, accountRevision);
      const scope = {
        ...scopeOf(source),
        ...(candidate.share ? { accountProvider: candidate.share.provider, ...(skipRouteCache ? {} : { accountRevision }) } : {}),
      };
      if (!refresh && !skipRouteCache) {
        const saved = await playRoutes.read(routeKey);
        if (saved && saved.sourceKey === source.key && saved.siteKey === (source.siteId ?? source.detailId ?? '') &&
            saved.accountRevision === accountRevision) return { url: saved.urls.length === 1 ? saved.urls[0].url :
              saved.urls.map(item => ({ name: item.name, url: item.url, headers: item.headers })),
            headers: saved.urls[0]?.headers ?? {}, format: saved.format, routeKey, routeCacheHit: true,
            danmaku: saved.danmaku, probeMeta: saved.probeMeta, entityId: saved.entityId, needsCleaner: saved.needsCleaner, expiresAt: saved.expiresAt, scope };
        if (candidate.share) {
          const sharedRev = providerPorts.pan?.sharedRevision?.() ?? 0;
          const savedShared = sharedRev > 0 ? playRoutes.readShared(routeKey, sharedRev) : undefined;
          if (savedShared && savedShared.sourceKey === source.key && savedShared.siteKey === (source.siteId ?? source.detailId ?? '') &&
              savedShared.accountRevision === accountRevision) {
            return { url: savedShared.urls.length === 1 ? savedShared.urls[0].url :
                savedShared.urls.map(item => ({ name: item.name, url: item.url, headers: item.headers })),
              headers: savedShared.urls[0]?.headers ?? {}, format: savedShared.format, routeKey, routeCacheHit: true,
              credentialSource: 'shared', sharedRevision: sharedRev,
              danmaku: savedShared.danmaku, probeMeta: savedShared.probeMeta, entityId: savedShared.entityId, needsCleaner: savedShared.needsCleaner, expiresAt: savedShared.expiresAt, scope };
          }
        }
      }
      const resolved = await resolveValue(candidate, source, ownedSignal, checkSchedule, { refresh, account });
      const actualRevision = skipRouteCache ? '' : String(resolved.scope?.accountRevision ?? accountRevision);
      return { ...resolved, routeKey: playRouteKey(source, candidate, actualRevision), routeCacheHit: false,
        ...(skipRouteCache ? { skipRouteCache: true } : {}),
        accountRevision: actualRevision };
    };
    return execute(candidateDependencies(candidate, source), { signal, canSchedule }, resolveInScope);
  }
  async function savePlayRoute(candidate, descriptor, cleaned) {
    if (descriptor.routeCacheHit || descriptor.skipRouteCache || descriptor.drm != null) return;
    const source = playbackSource(candidate.source);
    const rawValue = descriptor.url ?? descriptor.playUrl ?? descriptor.play_url;
    const rawRows = Array.isArray(rawValue)
      ? rawValue.map(item => typeof item === 'string' ? { url: item, headers: descriptor.headers ?? descriptor.header ?? {} } : item)
      : typeof rawValue === 'string' ? [{ url: rawValue, headers: descriptor.headers ?? descriptor.header ?? {} }] : [];
    const urls = rawRows.filter(item => object(item) && typeof item.url === 'string' &&
      /^https?:\/\//i.test(item.url) && !item.url.startsWith('http://127.0.0.1:'))
      .map(item => ({ name: item.name ?? '', url: item.url, headers: item.headers ?? item.header ?? {},
        format: cleaned.format ?? descriptor.format ?? 'unknown' }));
    if (!urls.length) return;
    const routeRecord = { routeKey: playRouteKey(source, candidate, descriptor.scope?.accountRevision ?? descriptor.accountRevision ?? ''), sourceKey: source.key,
      sourceEngine: source.engine ?? 'cat', installationId: source.installationId ?? '', danmaku: descriptor.danmaku,
      siteKey: source.siteId ?? source.detailId ?? '', accountRevision: descriptor.scope?.accountRevision ?? descriptor.accountRevision ?? '',
      format: cleaned.format ?? descriptor.format ?? 'unknown', needsCleaner: Boolean(cleaned.ownerId),
      entityId: cleaned.entityId ?? descriptor.entityId ?? null, probeMeta: cleaned.probeMeta ?? descriptor.probeMeta, urls,
      expiresAt: descriptor.expiresAt ?? Date.now() + ADDRESS };
    // M8 + F9: Shared admin pan routes MUST NEVER be persisted to SQLite film_play_routes / film_play_route_headers!
    if (descriptor.credentialSource === 'shared') {
      playRoutes.saveShared(routeRecord, descriptor.sharedRevision ?? (providerPorts.pan?.sharedRevision?.() ?? 0));
      return;
    }
    await playRoutes.save(routeRecord);
  }

  async function updatePlayRouteIdentity(routeKey, entityId, probeMeta) {
    requireValue(text(routeKey) && text(entityId));
    await playRoutes.updateIdentity(routeKey, entityId, probeMeta);
  }
  async function invalidatePlayRoute(candidate, routeKey) {
    requireValue(object(candidate));
    const source = playbackSource(candidate.source);
    await playRoutes.invalidate(text(routeKey) || playRouteKey(source, candidate, candidate.share?.accountRevision ?? ''));
  }
  async function invalidateResolvedAddress(candidate, { signal, canSchedule } = {}) {
    requireValue(object(candidate));
    const source = playbackSource(candidate.source);
    return execute(candidateDependencies(candidate, source), { signal, canSchedule }, async (_ownedSignal, checkSchedule) => {
      const selected = addressIdentity(candidate, source);
      await cache.invalidate(entry => entry.dependencies?.some(dep => dep.kind === 'address' && dep.identity === selected));
      checkSchedule();
    });
  }
  async function refresh(candidate, { signal, canSchedule, mode } = {}) {
    requireValue(object(candidate));
    requireValue(mode === undefined || ['streaming', 'download'].includes(mode));
    const source = playbackSource(candidate.source);
    return execute(candidateDependencies(candidate, source), { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      const selected = addressIdentity(candidate, source);
      await cache.invalidate(entry => entry.dependencies?.some(dep => dep.kind === 'address' && dep.identity === selected));
      checkSchedule();
      return resolveValue(candidate, source, ownedSignal, checkSchedule, { refresh: true });
    });
  }
  async function invalidateAddress(candidate, { signal, canSchedule } = {}) {
    requireValue(object(candidate));
    const source = playbackSource(candidate.source);
    return execute(candidateDependencies(candidate, source), { signal, canSchedule }, async (_ownedSignal, checkSchedule) => {
      const selected = addressIdentity(candidate, source);
      await cache.invalidate(entry => entry.dependencies?.some(dep => dep.kind === 'address' && dep.identity === selected));
      checkSchedule();
    });
  }
  async function report(candidate, payload, { signal, canSchedule } = {}) {
    requireValue(object(candidate) && typeof candidate.playId === 'string' && candidate.playId.length > 0 && isIdentifier(candidate.flag));
    const source = checkSource(candidate.source);
    requireValue(object(payload) && text(payload.sessionId) && text(payload.event) &&
      Number.isFinite(payload.positionSeconds) && payload.positionSeconds >= 0 &&
      Number.isFinite(payload.durationSeconds) && payload.durationSeconds >= 0);
    return execute(scriptDependencies(source), { signal, canSchedule }, async (ownedSignal, checkSchedule) => {
      await liveSource(source, ownedSignal, checkSchedule);
      const value = await invoke(source, 'report', { id: candidate.playId, flag: candidate.flag,
        sessionId: payload.sessionId, positionSeconds: payload.positionSeconds,
        durationSeconds: payload.durationSeconds, event: payload.event }, ownedSignal, checkSchedule);
      requireValue(value?.ok === true, 'UPSTREAM_ERROR');
      return value;
    });
  }

  function selector(scope) {
    if (typeof scope === 'string') {
      requireValue(text(scope));
      return dep => dep.domain === scope || scope === 'source' && dep.kind === 'source' || scope === 'pan' && dep.kind === 'account';
    }
    if (object(scope) && scope.kind === 'script-account') {
      requireValue(text(scope.installationId) && Number.isSafeInteger(scope.generation));
      return dep => dep.kind === 'script-account' && dep.installationId === scope.installationId &&
        dep.generation === scope.generation;
    }
    requireValue(object(scope) && scope.kind === 'source' && ['cat', 'source'].includes(scope.engine) &&
      (scope.installationId === undefined || text(scope.installationId)) &&
      (scope.generation === undefined || Number.isSafeInteger(scope.generation) && scope.generation > 0));
    return dep => dep.kind === 'source' && dep.engine === scope.engine &&
      (scope.installationId === undefined || dep.installationId === scope.installationId) &&
      (scope.generation === undefined || dep.generation === scope.generation) ||
      scope.engine === 'cat' && dep.kind === 'pan-interception';
  }
  async function invalidate(scope) {
    open();
    if (scope === 'cat.interception') return invalidateInterception();
    const matches = selector(scope);
    const selected = [...pending].filter(work => work.dependencies.some(matches));
    debug?.emit({ level: 'info', cat: 'film-catalog', sub: 'film.data', event: 'data.invalidate',
      data: { scope, abortedJobs: selected.length } });
    const drained = cache.invalidate(entry => entry.dependencies?.some(matches));
    const disk = metadataCache.invalidate(matches);
    const routeInvalidation = playRoutes.invalidateScope(scope);
    for (const work of selected) work.controller.abort(fail('CANCELLED'));
    const results = await Promise.allSettled([drained, disk, routeInvalidation, ...selected.map(work => work.done)]);
    for (const result of results.slice(0, 3)) if (result.status === 'rejected') throw result.reason;
  }
  function close() {
    if (closing) return closing;
    closed = true;
    lifetime.abort();
    const selected = [...pending];
    let drained;
    try { drained = cache.invalidate(entry => entry.dependencies?.some(dep => dep.domain === cacheOwner.domain && dep.owner === cacheOwner.owner)); }
    catch (error) { if (error.code !== 'CLOSED') throw error; }
    closing = Promise.allSettled([...selected.map(work => work.done), drained])
      .then(async () => {
        const results = await Promise.allSettled([metadataCache.close(), playRoutes.close()]);
        const failed = results.find(result => result.status === 'rejected');
        if (failed) throw failed.reason;
      });
    return closing;
  }
  function diagnostics() {
    return {
      closed,
      pendingOperations: pending.size,
      metadataCache: metadataCache.diagnostics(),
    };
  }
  return {
    catalog, search, detail, detailEntry, expand, panAccounts, interceptionSettings, invalidateInterception,
    cachedSearch, cachedInterceptionRevision,
    metadata, metadataEntry, cachedTargetMetadataEntry, targetMetadataEntry, tmdbTargetEntry, doubanTargetEntry,
    seasonMetadataEntry, metadataSources, isMetadataConfigured, hasDoubanCookie,
    tmdbRevision: async () => (await settings('tmdb')).revision,
    resolve, refresh, invalidateAddress, invalidateResolvedAddress, savePlayRoute, updatePlayRouteIdentity, invalidatePlayRoute, playRoutes, report, invalidate, diagnostics, close,
  };
}
