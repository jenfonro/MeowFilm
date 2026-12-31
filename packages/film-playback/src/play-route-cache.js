import { reusableDanmaku } from './danmaku.js';
import { stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { isAbsolute } from 'node:path';

const fault = code => Object.assign(new Error(code), { code });
const now = () => Date.now();

const MAX_SHARED_ROUTES = 128;

/** Durable upstream playback routes, deliberately separate from process-local loopback URLs. */
export function createPlayRouteCache(dataRoot, openDatabase) {
  const sharedRoutes = new Map();
  function readShared(routeKey, sharedRevision, at = now()) {
    if (!Number.isSafeInteger(sharedRevision) || sharedRevision <= 0) return undefined;
    const key = `${sharedRevision}\0${routeKey}`;
    const entry = sharedRoutes.get(key);
    if (!entry) return undefined;
    if (entry.expiresAt <= at) {
      sharedRoutes.delete(key);
      return undefined;
    }
    entry.updatedAt = at;
    sharedRoutes.delete(key);
    sharedRoutes.set(key, entry);
    return entry;
  }
  function saveShared(route, sharedRevision) {
    if (!Number.isSafeInteger(sharedRevision) || sharedRevision <= 0) return route;
    const at = now();
    const key = `${sharedRevision}\0${route.routeKey}`;
    const stored = { ...route, sharedRevision, createdAt: route.createdAt ?? at, updatedAt: at };
    sharedRoutes.delete(key);
    sharedRoutes.set(key, stored);
    while (sharedRoutes.size > MAX_SHARED_ROUTES) {
      sharedRoutes.delete(sharedRoutes.keys().next().value);
    }
    return stored;
  }
  function invalidateShared() { sharedRoutes.clear(); }

  if (dataRoot === undefined) return { read: async () => undefined, save: async route => route, readShared, saveShared, invalidateShared, updateIdentity: async () => {},
    invalidate: async () => { invalidateShared(); }, invalidateSource: async () => { invalidateShared(); }, invalidateAccount: async () => { invalidateShared(); }, invalidateScope: async () => { invalidateShared(); }, close: async () => { invalidateShared(); } };
  if (typeof dataRoot !== 'string' || !isAbsolute(dataRoot)) throw fault('STORAGE_ERROR');
  const database = openDatabase(dataRoot, { role: 'cache' });
  const ready = database.execute('DELETE FROM film_play_routes WHERE expires_at_ms<=?', [now()]);
  let closed = false, closing;
  const check = () => { if (closed || closing) throw fault('CLOSED'); };
  async function read(routeKey, at = now()) {
    check();
    await ready;
    const [,, [route], urls, headers, comments] = await database.transaction([
      { sql: 'DELETE FROM film_play_routes WHERE route_key=? AND expires_at_ms<=?', params: [routeKey, at] },
      { sql: 'UPDATE film_play_routes SET updated_at_ms=? WHERE route_key=?', params: [at, routeKey] },
      { sql: 'SELECT * FROM film_play_routes WHERE route_key=?', params: [routeKey], rows: true },
      { sql: 'SELECT position,url,label,format FROM film_play_route_urls WHERE route_key=? ORDER BY position', params: [routeKey], rows: true },
      { sql: 'SELECT url_position,header_name,header_value FROM film_play_route_headers WHERE route_key=? ORDER BY url_position,header_name', params: [routeKey], rows: true },
      { sql: 'SELECT header_name,header_value FROM film_play_route_danmaku_headers WHERE route_key=?', params: [routeKey], rows: true },
    ]);
    if (!route) return undefined;
    const grouped = new Map();
    for (const row of headers) {
      let value = grouped.get(row.url_position); if (!value) grouped.set(row.url_position, value = {});
      value[row.header_name] = row.header_value;
    }
    return { routeKey, sourceKey: route.source_key, siteKey: route.site_key, accountRevision: route.account_revision,
      danmaku: { disabled: Boolean(route.danmaku_disabled), ...(route.danmaku_url ? {
        url: route.danmaku_url, format: route.danmaku_format,
        headers: Object.fromEntries(comments.map(row => [row.header_name, row.header_value])),
      } : {}) },
      format: route.format, needsCleaner: Boolean(route.needs_cleaner), entityId: route.entity_id,
      probeMeta: { contentType: route.probe_content_type, totalBytes: route.probe_total_bytes,
        acceptRanges: Boolean(route.probe_accept_ranges) },
      urls: urls.map(row => ({ name: row.label, url: row.url, format: row.format, headers: grouped.get(row.position) ?? {} })),
      createdAt: route.created_at_ms, updatedAt: route.updated_at_ms, expiresAt: route.expires_at_ms };
  }
  async function save(route) {
    check();
    await ready;
    const at = now();
    const comments = reusableDanmaku(route.danmaku);
    const statements = [
      { sql: 'DELETE FROM film_play_routes WHERE expires_at_ms<=?', params: [at] },
      { sql: 'DELETE FROM film_play_routes WHERE route_key=?', params: [route.routeKey] },
      { sql: 'INSERT INTO film_play_routes(route_key,source_engine,installation_id,danmaku_disabled,danmaku_url,danmaku_format,source_key,site_key,account_revision,format,needs_cleaner,entity_id,probe_content_type,probe_total_bytes,probe_accept_ranges,created_at_ms,updated_at_ms,expires_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
        params: [route.routeKey, route.sourceEngine, route.installationId, route.danmaku?.disabled ? 1 : 0,
          comments?.url ?? null, comments?.format ?? null, route.sourceKey, route.siteKey ?? '', route.accountRevision ?? '', route.format,
          route.needsCleaner ? 1 : 0, route.entityId ?? null, route.probeMeta?.contentType ?? '', route.probeMeta?.totalBytes ?? null,
          route.probeMeta?.acceptRanges ? 1 : 0, route.createdAt ?? at, at, route.expiresAt] },
      ...Object.entries(comments?.headers ?? {}).map(([name, value]) => ({
        sql: 'INSERT INTO film_play_route_danmaku_headers(route_key,header_name,header_value) VALUES(?,?,?)',
        params: [route.routeKey, name, String(value)],
      })),
      ...route.urls.flatMap((item, position) => [
        { sql: 'INSERT INTO film_play_route_urls(route_key,position,url,label,format) VALUES(?,?,?,?,?)',
          params: [route.routeKey, position, item.url, item.name ?? '', item.format ?? route.format] },
        ...Object.entries(item.headers ?? {}).map(([name, value]) => ({
          sql: 'INSERT INTO film_play_route_headers(route_key,url_position,header_name,header_value) VALUES(?,?,?,?)',
          params: [route.routeKey, position, name.toLowerCase(), String(value)],
        })),
      ]),
      { sql: `DELETE FROM film_play_routes WHERE route_key IN
          (SELECT route_key FROM film_play_routes ORDER BY updated_at_ms DESC,route_key DESC LIMIT -1 OFFSET 512)` },
    ];
    await database.transaction(statements);
    return { ...route, createdAt: route.createdAt ?? at, updatedAt: at };
  }
  async function updateIdentity(routeKey, entityId, probeMeta) {
    check();
    await database.execute('UPDATE film_play_routes SET entity_id=?,probe_content_type=?,probe_total_bytes=?,probe_accept_ranges=?,updated_at_ms=? WHERE route_key=?',
      [entityId, probeMeta?.contentType ?? '', probeMeta?.totalBytes ?? null, probeMeta?.acceptRanges ? 1 : 0, now(), routeKey]);
  }
  async function invalidate(routeKey) {
    check();
    for (const key of [...sharedRoutes.keys()]) {
      if (key.endsWith(`\0${routeKey}`)) sharedRoutes.delete(key);
    }
    await database.execute('DELETE FROM film_play_routes WHERE route_key=?', [routeKey]);
  }
  async function invalidateSource(sourceKey) {
    check();
    for (const [key, entry] of [...sharedRoutes.entries()]) {
      if (entry.sourceKey === sourceKey) sharedRoutes.delete(key);
    }
    await database.execute('DELETE FROM film_play_routes WHERE source_key=?', [sourceKey]);
  }
  async function invalidateScope(scope) {
    check();
    if (typeof scope === 'string') {
      if (['pan', 'baidu', 'quark', 'uc', 'tianyi', 'yidong'].includes(scope)) return invalidateAccount();
      if (scope === 'source') { invalidateShared(); return database.execute("DELETE FROM film_play_routes WHERE source_engine='cat'", []); }
      return invalidateSource(scope);
    }
    if (!['source', 'script-account'].includes(scope?.kind)) return;
    invalidateShared();
    const columns = [
      ['source_engine', scope.kind === 'script-account' ? 'cat' : scope.engine],
      ['installation_id', scope.installationId],
      ['source_key', scope.sourceKey],
    ].filter(([, value]) => value !== undefined);
    const where = columns.map(([column]) => column + '=?').join(' AND ');
    await database.execute('DELETE FROM film_play_routes' + (where ? ' WHERE ' + where : ''), columns.map(([, value]) => value));
  }
  async function invalidateAccount() {
    check();
    invalidateShared();
    await database.execute("DELETE FROM film_play_routes WHERE account_revision<>''", []);
  }
  async function close() {
    if (closing) return closing;
    invalidateShared();
    closing = Promise.resolve().then(() => database.close()).finally(() => { closed = true; });
    return closing;
  }
  return { ready, read, save, readShared, saveShared, invalidateShared, updateIdentity, invalidate, invalidateSource, invalidateAccount, invalidateScope, close };
}

export function playRouteKey(source, candidate, accountRevision = '') {
  return stringifyJSONValue({ source: source.key, engine: source.engine ?? 'cat', site: source.siteId ?? source.detailId ?? '',
    installation: source.installationId ?? '', revision: source.revision ?? source.contentHash ?? source.sourceHash ?? source.key, accountRevision: String(accountRevision), candidate: candidate.id ?? candidate.playId,
    file: candidate.fileIdentity ?? candidate.playId ?? candidate.path ?? candidate.name ?? '' });
}
