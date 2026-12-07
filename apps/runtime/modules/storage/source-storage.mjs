import { encodeValueNodes, decodeValueNodes } from '@meowfilm/storage/values';
import { upsert, nodeInserts, readOwnerRevision, commitOwnerRevision } from '@meowfilm/storage/statements';
import { isRawJSON, rawJSON } from '@meowfilm/runtime-bridge/json';
import { readReaderValues, applyReaderValues } from './source-reader-values.mjs';

const numbers = { isRawJSON, rawJSON };

const nodeCols = ['node_id', 'parent_id', 'prop_key', 'item_index', 'kind',
  'bool_value', 'int_value', 'real_value', 'text_value'];
const cookieColumns = ['installation_id', 'profile_suffix', 'domain', 'path', 'name', 'value',
  'host_only', 'secure', 'http_only', 'same_site', 'expires_at_ms', 'sequence'];

export class SourceStorage {
  constructor(root, openDatabase) {
    this.db = openDatabase(root);
    this.owner = 'source.private';
    this.revision = 0;
    this.items = new Map();
  }
  async load() {
    await this.db.ready;
    const queries = [
      readOwnerRevision(this.owner),
      { sql: 'SELECT installation_id,profile_suffix FROM source_private_profiles', rows: true, maxRows: Number.MAX_SAFE_INTEGER },
      { sql: `SELECT ${cookieColumns.join(',')} FROM source_private_cookies`, rows: true, maxRows: Number.MAX_SAFE_INTEGER },
      { sql: 'SELECT installation_id,profile_suffix,entry_key,position FROM source_private_kv_entries ORDER BY installation_id,profile_suffix,position', rows: true, maxRows: Number.MAX_SAFE_INTEGER },
      { sql: `SELECT installation_id,profile_suffix,entry_key,${nodeCols.join(',')} FROM source_private_kv_nodes ORDER BY installation_id,profile_suffix,entry_key,node_id`, rows: true, maxRows: Number.MAX_SAFE_INTEGER },
      { sql: 'SELECT installation_id FROM source_reader_state', rows: true, maxRows: Number.MAX_SAFE_INTEGER },
    ];
    const snapshot = await this.db.snapshot(queries);
    this.revision = snapshot[0][0]?.revision ?? 0;
    const [, profiles, cookies, kvEntries, kvNodes, readerStates] = snapshot;
    const records = new Map();
    const get = id => {
      if (!records.has(id)) records.set(id, { installationId: id, private: { cookies: [], storage: [] } });
      return records.get(id);
    };
    for (const row of profiles) {
      const item = get(row.installation_id);
      item.private.cookies.push([row.profile_suffix, []]);
      item.private.storage.push([row.profile_suffix, []]);
    }
    for (const row of cookies) {
      const bucket = get(row.installation_id).private.cookies.find(([suffix]) => suffix === row.profile_suffix);
      if (!bucket) throw Object.assign(new Error('STORAGE_CORRUPT'), { code: 'STORAGE_CORRUPT' });
      bucket[1].push([`${row.domain}\0${row.path}\0${row.name}`, {
        name: row.name, value: row.value, domain: row.domain, path: row.path,
        hostOnly: Boolean(row.host_only), secure: Boolean(row.secure), httpOnly: Boolean(row.http_only),
        sameSite: row.same_site, expires: row.expires_at_ms, sequence: row.sequence,
      }]);
    }
    for (const row of kvEntries) {
      const bucket = get(row.installation_id).private.storage.find(([suffix]) => suffix === row.profile_suffix);
      if (!bucket) throw Object.assign(new Error('STORAGE_CORRUPT'), { code: 'STORAGE_CORRUPT' });
      bucket[1].push([row.entry_key]);
    }
    for (const row of readerStates) get(row.installation_id);

    const kvByKey = new Map();
    for (const row of kvNodes) {
      let byProfile = kvByKey.get(row.installation_id);
      if (!byProfile) kvByKey.set(row.installation_id, byProfile = new Map());
      const k = `${row.profile_suffix}\0${row.entry_key}`;
      let list = byProfile.get(k);
      if (!list) byProfile.set(k, list = []);
      list.push(row);
    }

    this.items.clear();
    for (const id of records.keys()) {
      this.items.set(id, {
        kvNodes: kvByKey.get(id) ?? new Map(),
      });
    }
    return records;
  }

  async catalog() {
    const [rows] = await this.db.snapshot([{
      sql: `SELECT installation_id,position,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,protocol
        FROM novel_sources ORDER BY position,installation_id`,
      rows: true, maxRows: Number.MAX_SAFE_INTEGER,
    }]);
    return new Map(rows.map(row => [row.installation_id, {
      installationId: row.installation_id, position: row.position, revision: row.revision,
      name: row.name, sourceUrl: row.source_url, group: row.source_group, order: row.sort_order,
      enabled: Boolean(row.enabled), enabledExplore: Boolean(row.enabled_explore), protocol: row.protocol,
    }]));
  }

  async definition(id, revision) {
    const [metadata, rows] = await this.db.snapshot([
      { sql: 'SELECT revision FROM novel_sources WHERE installation_id=?', params: [id], rows: true },
      { sql: `SELECT ${nodeCols.join(',')} FROM novel_source_definition_nodes WHERE installation_id=? ORDER BY node_id`,
        params: [id], rows: true, maxRows: Number.MAX_SAFE_INTEGER },
    ]);
    if (metadata[0]?.revision !== revision)
      throw Object.assign(new Error('STALE_SOURCE'), { code: 'STALE_SOURCE' });
    try {
      const value = decodeValueNodes(rows, { numbers });
      if (value === undefined) throw new Error('STORAGE_CORRUPT');
      return value;
    } catch { throw Object.assign(new Error('STORAGE_CORRUPT'), { code: 'STORAGE_CORRUPT' }); }
  }

  async ensureReader(id) {
    await this.commit([{ sql: 'INSERT INTO source_reader_state(installation_id) VALUES(?) ON CONFLICT DO NOTHING', params: [id] }]);
  }

  privateValue(id, suffix, key) {
    const rows = this.items.get(id)?.kvNodes.get(`${suffix}\0${key}`) ?? [];
    const value = decodeValueNodes(rows, { numbers });
    if (value === undefined) throw Object.assign(new Error('STORAGE_CORRUPT'), { code: 'STORAGE_CORRUPT' });
    return value;
  }

  async savePrivateProfile({ installationId, suffix, cookieUpserts = [], cookieRemovals = [], kvUpserts = [], kvRemovals = [] }) {
    const statements = [], previous = this.items.get(installationId), kvNodes = new Map(previous?.kvNodes ?? []);
    statements.push({ sql: 'INSERT INTO source_private_profiles(installation_id,profile_suffix) VALUES(?,?) ON CONFLICT DO NOTHING', params: [installationId, suffix] });
    for (const cookie of cookieRemovals) statements.push({ sql: 'DELETE FROM source_private_cookies WHERE installation_id=? AND profile_suffix=? AND domain=? AND path=? AND name=?', params: [installationId, suffix, cookie.domain, cookie.path, cookie.name] });
    for (const cookie of cookieUpserts) statements.push(upsert('source_private_cookies', cookieColumns,
      [installationId, suffix, cookie.domain, cookie.path, cookie.name, cookie.value, Number(cookie.hostOnly), Number(cookie.secure), Number(cookie.httpOnly), cookie.sameSite, cookie.expires, cookie.sequence], ['installation_id', 'profile_suffix', 'domain', 'path', 'name']));
    for (const { key, position, value, removed } of kvUpserts) {
      const k = `${suffix}\0${key}`;
      statements.push({ sql: 'INSERT INTO source_private_kv_entries(installation_id,profile_suffix,entry_key,position) VALUES(?,?,?,?) ON CONFLICT(installation_id,profile_suffix,entry_key) DO UPDATE SET position=excluded.position', params: [installationId, suffix, key, position] });
      statements.push({ sql: 'DELETE FROM source_private_kv_nodes WHERE installation_id=? AND profile_suffix=? AND entry_key=?', params: [installationId, suffix, key] });
      const encoded = encodeValueNodes(value, { numbers });
      statements.push(...nodeInserts('source_private_kv_nodes', ['installation_id', 'profile_suffix', 'entry_key'], [installationId, suffix, key], encoded));
      kvNodes.set(k, encoded.map(node => ({ installation_id: installationId, profile_suffix: suffix, entry_key: key,
        node_id: node.nodeId, parent_id: node.parentId, prop_key: node.propKey, item_index: node.itemIndex,
        kind: node.kind, bool_value: node.boolValue, int_value: node.intValue, real_value: node.realValue, text_value: node.textValue })));
    }
    for (const key of kvRemovals) {
      statements.push({ sql: 'DELETE FROM source_private_kv_entries WHERE installation_id=? AND profile_suffix=? AND entry_key=?', params: [installationId, suffix, key] });
      kvNodes.delete(`${suffix}\0${key}`);
    }
    await this.commit(statements);
    if (previous) previous.kvNodes = kvNodes;
    else this.items.set(installationId, { kvNodes });
  }

  async removeInstallationState(installationId) {
    await this.commit([
      { sql: 'DELETE FROM source_private_profiles WHERE installation_id=?', params: [installationId] },
      { sql: 'DELETE FROM source_reader_state WHERE installation_id=?', params: [installationId] },
    ]);
    this.items.delete(installationId);
  }

  async commit(statements) {
    if (!statements.length) return;
    statements.unshift(commitOwnerRevision(this.owner, this.revision));
    await this.db.transaction(statements);
    ++this.revision;
  }

  readReader(id) { return readReaderValues(this.db, id); }
  applyReader(id, patch, signal) { return applyReaderValues(this.db, id, patch, this.owner, this.revision, signal); }
  close() { return this.db.close(); }
}
