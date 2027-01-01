import { encodeValueNodes, decodeValueNodes } from '@meowfilm/storage/values';
import { upsert, nodeInserts, readOwnerRevision, commitOwnerRevision } from '@meowfilm/storage/statements';
import { isRawJSON, rawJSON } from '@meowfilm/runtime-bridge/json';
import { readReaderValues, applyReaderValues } from './source-reader-values.mjs';

const numbers = { isRawJSON, rawJSON };

const nodeCols = ['node_id', 'parent_id', 'prop_key', 'item_index', 'kind',
  'bool_value', 'int_value', 'real_value', 'text_value'];
const cookieColumns = ['installation_id', 'profile_suffix', 'domain', 'path', 'name', 'value',
  'host_only', 'secure', 'http_only', 'same_site', 'expires_at_ms', 'sequence'];
const corruptError = () => Object.assign(new Error('STORAGE_CORRUPT'), { code: 'STORAGE_CORRUPT' });

export class SourceStorage {
  constructor(root, openDatabase) {
    this.db = openDatabase(root);
    this.owner = 'source.private';
    this.revision = 0;
    this.knownIds = new Set();
    this.items = new Map();
    this.loading = new Map();
  }

  async reloadRevision() {
    const [ownerRows] = await this.db.snapshot([readOwnerRevision(this.owner)]);
    this.revision = ownerRows?.[0]?.revision ?? 0;
    return this.revision;
  }

  async load() {
    await this.db.ready;
    const [ownerRows, profileIds, readerIds] = await this.db.snapshot([
      readOwnerRevision(this.owner),
      { sql: 'SELECT DISTINCT installation_id FROM source_private_profiles', rows: true, maxRows: Number.MAX_SAFE_INTEGER },
      { sql: 'SELECT installation_id FROM source_reader_state', rows: true, maxRows: Number.MAX_SAFE_INTEGER },
    ]);
    this.revision = ownerRows?.[0]?.revision ?? 0;
    this.knownIds.clear();
    this.items.clear();
    for (const row of profileIds) this.knownIds.add(row.installation_id);
    for (const row of readerIds) this.knownIds.add(row.installation_id);
    return new Set(this.knownIds);
  }

  loadInstallation(id) {
    const cached = this.items.get(id);
    if (cached) return Promise.resolve(cached);
    const active = this.loading.get(id);
    if (active) return active;
    const task = (async () => {
      const [profiles, cookies, kvEntries, kvNodes] = await this.db.snapshot([
        { sql: 'SELECT profile_suffix FROM source_private_profiles WHERE installation_id=?',
          params: [id], rows: true, maxRows: Number.MAX_SAFE_INTEGER },
        { sql: `SELECT ${cookieColumns.join(',')} FROM source_private_cookies WHERE installation_id=?`,
          params: [id], rows: true, maxRows: Number.MAX_SAFE_INTEGER },
        { sql: 'SELECT profile_suffix,entry_key,position FROM source_private_kv_entries WHERE installation_id=? ORDER BY profile_suffix,position',
          params: [id], rows: true, maxRows: Number.MAX_SAFE_INTEGER },
        { sql: `SELECT profile_suffix,entry_key,${nodeCols.join(',')} FROM source_private_kv_nodes WHERE installation_id=? ORDER BY profile_suffix,entry_key,node_id`,
          params: [id], rows: true, maxRows: Number.MAX_SAFE_INTEGER },
      ]);
      const privateState = { cookies: [], storage: [] };
      const cookieBuckets = new Map();
      const storageBuckets = new Map();
      for (const row of profiles) {
        const cookieBucket = [row.profile_suffix, []];
        const storageBucket = [row.profile_suffix, []];
        cookieBuckets.set(row.profile_suffix, cookieBucket);
        storageBuckets.set(row.profile_suffix, storageBucket);
        privateState.cookies.push(cookieBucket);
        privateState.storage.push(storageBucket);
      }
      for (const row of cookies) {
        const bucket = cookieBuckets.get(row.profile_suffix);
        if (!bucket) throw corruptError();
        bucket[1].push([`${row.domain}\0${row.path}\0${row.name}`, {
          name: row.name, value: row.value, domain: row.domain, path: row.path,
          hostOnly: Boolean(row.host_only), secure: Boolean(row.secure), httpOnly: Boolean(row.http_only),
          sameSite: row.same_site, expires: row.expires_at_ms, sequence: row.sequence,
        }]);
      }
      for (const row of kvEntries) {
        const bucket = storageBuckets.get(row.profile_suffix);
        if (!bucket) throw corruptError();
        bucket[1].push([row.entry_key]);
      }
      const nodeMap = new Map();
      for (const row of kvNodes) {
        const key = `${row.profile_suffix}\0${row.entry_key}`;
        let list = nodeMap.get(key);
        if (!list) nodeMap.set(key, list = []);
        list.push(row);
      }
      const entry = { private: privateState, kvNodes: nodeMap };
      this.items.set(id, entry);
      if (profiles.length > 0) this.knownIds.add(id);
      return entry;
    })();
    this.loading.set(id, task);
    task.finally(() => { if (this.loading.get(id) === task) this.loading.delete(id); }).catch(() => {});
    return task;
  }

  invalidateInstallations(ids) {
    for (const id of ids) this.items.delete(id);
  }

  async catalog() {
    const [rows] = await this.db.snapshot([{
      sql: `SELECT installation_id,position,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,enabled_search,protocol
        FROM novel_sources ORDER BY position,installation_id`,
      rows: true, maxRows: Number.MAX_SAFE_INTEGER,
    }]);
    return new Map(rows.map(row => [row.installation_id, {
      installationId: row.installation_id, position: row.position, revision: row.revision,
      name: row.name, sourceUrl: row.source_url, group: row.source_group, order: row.sort_order,
      enabled: Boolean(row.enabled), enabledExplore: Boolean(row.enabled_explore), enabledSearch: Boolean(row.enabled_search), protocol: row.protocol,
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
      if (value === undefined) throw corruptError();
      return value;
    } catch { throw corruptError(); }
  }

  async checkKeyword(id, revision) {
    const [metadata, rows] = await this.db.snapshot([
      { sql: 'SELECT revision FROM novel_sources WHERE installation_id=?', params: [id], rows: true },
      {
        sql: `SELECT child.text_value
          FROM novel_source_definition_nodes parent
          JOIN novel_source_definition_nodes child
            ON child.installation_id=parent.installation_id AND child.parent_id=parent.node_id
          WHERE parent.installation_id=? AND parent.parent_id=0 AND parent.prop_key='ruleSearch'
            AND parent.kind='object' AND child.prop_key='checkKeyWord' AND child.kind='text'`,
        params: [id], rows: true,
      },
    ]);
    if (metadata[0]?.revision !== revision)
      throw Object.assign(new Error('STALE_SOURCE'), { code: 'STALE_SOURCE' });
    const raw = rows[0]?.text_value;
    return typeof raw === 'string' ? raw.split('::')[0].trim() : '';
  }

  privateValue(id, suffix, key) {
    const rows = this.items.get(id)?.kvNodes.get(`${suffix}\0${key}`) ?? [];
    const value = decodeValueNodes(rows, { numbers });
    if (value === undefined) throw corruptError();
    return value;
  }

  async savePrivateBatch({ removedIds = [], profileUpdates = [] }) {
    const statements = [];
    const kvDeltas = [];
    const updatedIds = new Set();
    for (const installationId of removedIds) {
      statements.push(
        { sql: 'DELETE FROM source_private_profiles WHERE installation_id=?', params: [installationId] },
        { sql: 'DELETE FROM source_reader_state WHERE installation_id=?', params: [installationId] },
      );
    }
    for (const { installationId, suffix, cookieUpserts = [], cookieRemovals = [], kvUpserts = [], kvRemovals = [] } of profileUpdates) {
      updatedIds.add(installationId);
      statements.push({ sql: 'INSERT INTO source_private_profiles(installation_id,profile_suffix) VALUES(?,?) ON CONFLICT DO NOTHING', params: [installationId, suffix] });
      for (const cookie of cookieRemovals) {
        statements.push({
          sql: 'DELETE FROM source_private_cookies WHERE installation_id=? AND profile_suffix=? AND domain=? AND path=? AND name=?',
          params: [installationId, suffix, cookie.domain, cookie.path, cookie.name],
        });
      }
      for (const cookie of cookieUpserts) {
        statements.push(upsert('source_private_cookies', cookieColumns,
          [installationId, suffix, cookie.domain, cookie.path, cookie.name, cookie.value, Number(cookie.hostOnly), Number(cookie.secure), Number(cookie.httpOnly), cookie.sameSite, cookie.expires, cookie.sequence],
          ['installation_id', 'profile_suffix', 'domain', 'path', 'name']));
      }
      for (const { key, position, value } of kvUpserts) {
        statements.push(
          { sql: 'INSERT INTO source_private_kv_entries(installation_id,profile_suffix,entry_key,position) VALUES(?,?,?,?) ON CONFLICT(installation_id,profile_suffix,entry_key) DO UPDATE SET position=excluded.position', params: [installationId, suffix, key, position] },
          { sql: 'DELETE FROM source_private_kv_nodes WHERE installation_id=? AND profile_suffix=? AND entry_key=?', params: [installationId, suffix, key] },
        );
        const encoded = encodeValueNodes(value, { numbers });
        statements.push(...nodeInserts('source_private_kv_nodes', ['installation_id', 'profile_suffix', 'entry_key'], [installationId, suffix, key], encoded));
        kvDeltas.push({
          installationId,
          key: `${suffix}\0${key}`,
          rows: encoded.map(node => ({
            installation_id: installationId, profile_suffix: suffix, entry_key: key,
            node_id: node.nodeId, parent_id: node.parentId, prop_key: node.propKey, item_index: node.itemIndex,
            kind: node.kind, bool_value: node.boolValue, int_value: node.intValue, real_value: node.realValue, text_value: node.textValue,
          })),
        });
      }
      for (const key of kvRemovals) {
        statements.push({ sql: 'DELETE FROM source_private_kv_entries WHERE installation_id=? AND profile_suffix=? AND entry_key=?', params: [installationId, suffix, key] });
        kvDeltas.push({ installationId, key: `${suffix}\0${key}`, rows: null });
      }
    }
    if (!statements.length) return;
    await this.commit(statements);
    for (const id of removedIds) {
      this.items.delete(id);
      this.knownIds.delete(id);
    }
    for (const id of updatedIds) this.knownIds.add(id);
    for (const delta of kvDeltas) {
      let entry = this.items.get(delta.installationId);
      if (!entry) {
        entry = { private: { cookies: [], storage: [] }, kvNodes: new Map() };
        this.items.set(delta.installationId, entry);
      }
      if (delta.rows === null) entry.kvNodes.delete(delta.key);
      else entry.kvNodes.set(delta.key, delta.rows);
    }
  }

  async commit(statements) {
    if (!statements.length) return;
    statements.unshift(commitOwnerRevision(this.owner, this.revision));
    try {
      await this.db.transaction(statements);
      ++this.revision;
    } catch (error) {
      if (error?.code === 'STORAGE_CONFLICT') {
        await this.reloadRevision();
      }
      throw error;
    }
  }

  readReader(id) { return readReaderValues(this.db, id); }
  async applyReader(id, patch) {
    const bumpsOwner = patch.revision === 0 && this.revision === 0;
    try {
      const nextRevision = await applyReaderValues(this.db, id, patch, this.owner, this.revision);
      if (bumpsOwner) ++this.revision;
      this.knownIds.add(id);
      return nextRevision;
    } catch (error) {
      if (error?.code === 'STORAGE_CONFLICT') {
        await this.reloadRevision();
      }
      throw error;
    }
  }
  close() { return this.db.close(); }
}
