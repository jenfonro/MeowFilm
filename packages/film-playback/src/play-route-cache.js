import { stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { isAbsolute } from 'node:path';

const fault = code => Object.assign(new Error(code), { code });
const now = () => Date.now();

/** Durable upstream playback routes, deliberately separate from process-local loopback URLs. */
export function createPlayRouteCache(dataRoot, openDatabase) {
  if (dataRoot === undefined) return { read: async () => undefined, save: async route => route, updateIdentity: async () => {},
    invalidate: async () => {}, invalidateSource: async () => {}, invalidateAccount: async () => {}, invalidateScope: async () => {}, close: async () => {} };
  if (typeof dataRoot !== 'string' || !isAbsolute(dataRoot)) throw fault('STORAGE_ERROR');
  const database = openDatabase(dataRoot, { role: 'cache' });
  let closed = false, closing;
  const check = () => { if (closed || closing) throw fault('CLOSED'); };
  async function read(routeKey, at = now()) {
    check();
    const [[route], urls, headers] = await database.snapshot([
      { sql: 'SELECT source_key,site_key,account_revision,format,needs_cleaner,entity_id,probe_content_type,probe_total_bytes,probe_accept_ranges,created_at_ms,updated_at_ms,expires_at_ms FROM film_play_routes WHERE route_key=?', params: [routeKey], rows: true },
      { sql: 'SELECT position,url,label,format FROM film_play_route_urls WHERE route_key=? ORDER BY position', params: [routeKey], rows: true },
      { sql: 'SELECT url_position,header_name,header_value FROM film_play_route_headers WHERE route_key=? ORDER BY url_position,header_name', params: [routeKey], rows: true },
    ]);
    if (!route || route.expires_at_ms <= at) return undefined;
    const grouped = new Map();
    for (const row of headers) {
      let value = grouped.get(row.url_position); if (!value) grouped.set(row.url_position, value = {});
      value[row.header_name] = row.header_value;
    }
    return { routeKey, sourceKey: route.source_key, siteKey: route.site_key, accountRevision: route.account_revision,
      format: route.format, needsCleaner: Boolean(route.needs_cleaner), entityId: route.entity_id,
      probeMeta: { contentType: route.probe_content_type, totalBytes: route.probe_total_bytes,
        acceptRanges: Boolean(route.probe_accept_ranges) },
      urls: urls.map(row => ({ name: row.label, url: row.url, format: row.format, headers: grouped.get(row.position) ?? {} })),
      createdAt: route.created_at_ms, updatedAt: route.updated_at_ms, expiresAt: route.expires_at_ms };
  }
  async function save(route) {
    check();
    const at = now();
    const statements = [
      { sql: 'DELETE FROM film_play_routes WHERE route_key=?', params: [route.routeKey] },
      { sql: 'INSERT INTO film_play_routes(route_key,source_key,site_key,account_revision,format,needs_cleaner,entity_id,probe_content_type,probe_total_bytes,probe_accept_ranges,created_at_ms,updated_at_ms,expires_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)',
        params: [route.routeKey, route.sourceKey, route.siteKey ?? '', route.accountRevision ?? '', route.format,
          route.needsCleaner ? 1 : 0, route.entityId ?? null, route.probeMeta?.contentType ?? '', route.probeMeta?.totalBytes ?? null,
          route.probeMeta?.acceptRanges ? 1 : 0, route.createdAt ?? at, at, route.expiresAt] },
      ...route.urls.flatMap((item, position) => [
        { sql: 'INSERT INTO film_play_route_urls(route_key,position,url,label,format) VALUES(?,?,?,?,?)',
          params: [route.routeKey, position, item.url, item.name ?? '', item.format ?? route.format] },
        ...Object.entries(item.headers ?? {}).map(([name, value]) => ({
          sql: 'INSERT INTO film_play_route_headers(route_key,url_position,header_name,header_value) VALUES(?,?,?,?)',
          params: [route.routeKey, position, name.toLowerCase(), String(value)],
        })),
      ]),
    ];
    await database.transaction(statements);
    return { ...route, createdAt: route.createdAt ?? at, updatedAt: at };
  }
  async function updateIdentity(routeKey, entityId, probeMeta) {
    check();
    await database.execute('UPDATE film_play_routes SET entity_id=?,probe_content_type=?,probe_total_bytes=?,probe_accept_ranges=?,updated_at_ms=? WHERE route_key=?',
      [entityId, probeMeta?.contentType ?? '', probeMeta?.totalBytes ?? null, probeMeta?.acceptRanges ? 1 : 0, now(), routeKey]);
  }
  async function invalidate(routeKey) { check(); await database.execute('DELETE FROM film_play_routes WHERE route_key=?', [routeKey]); }
  async function invalidateSource(sourceKey) { check(); await database.execute('DELETE FROM film_play_routes WHERE source_key=?', [sourceKey]); }
  async function invalidateScope(scope) {
    check();
    const [rows] = await database.snapshot([{ sql: 'SELECT route_key,source_key,account_revision FROM film_play_routes', rows: true }]);
    const keys = rows.filter(row => {
      if (typeof scope === 'string' && ['pan', 'baidu', 'quark', 'uc', 'tianyi', 'yidong'].includes(scope))
        return row.account_revision !== '';
      if (typeof scope === 'string' && scope === 'source') {
        const route = JSON.parse(row.route_key); return route.engine !== 'pan';
      }
      if (typeof scope === 'string') return row.source_key === scope;
      if (scope?.kind === 'script-account') {
        const route = JSON.parse(row.route_key);
        return route.engine === 'cat' && route.installation === scope.installationId;
      }
      if (scope?.kind === 'source') {
        const route = JSON.parse(row.route_key);
        return (scope.sourceKey === undefined || route.source === scope.sourceKey) &&
          (scope.engine === undefined || route.engine === scope.engine) &&
          (scope.installationId === undefined || route.installation === scope.installationId);
      }
      return false;
    }).map(row => row.route_key);
    if (keys.length) await database.transaction(keys.map(routeKey => ({
      sql: 'DELETE FROM film_play_routes WHERE route_key=?', params: [routeKey],
    })));
  }
  async function invalidateAccount() { check(); await database.execute("DELETE FROM film_play_routes WHERE account_revision<>''", []); }
  async function close() {
    if (closing) return closing;
    closing = Promise.resolve().then(() => database.close()).finally(() => { closed = true; });
    return closing;
  }
  return { read, save, updateIdentity, invalidate, invalidateSource, invalidateAccount, invalidateScope, close };
}

export function playRouteKey(source, candidate, accountRevision = '') {
  return stringifyJSONValue({ source: source.key, engine: source.engine ?? 'cat', site: source.siteId ?? source.detailId ?? '',
    installation: source.installationId ?? '', revision: source.revision ?? source.contentHash ?? source.sourceHash ?? source.key, accountRevision: String(accountRevision), candidate: candidate.id ?? candidate.playId,
    file: candidate.fileIdentity ?? candidate.playId ?? candidate.path ?? candidate.name ?? '' });
}
