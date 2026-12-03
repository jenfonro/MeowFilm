import { encodeValueNodes, decodeValueNodes } from '@meowfilm/storage/values';
import { upsert, nodeInserts, readOwnerRevision, commitOwnerRevision } from '@meowfilm/storage/statements';
import { isRawJSON, rawJSON } from '@meowfilm/runtime-bridge/json';
import { fault, requireValue } from './errors.js';

const nodeCols = ['node_id', 'parent_id', 'prop_key', 'item_index', 'kind',
  'bool_value', 'int_value', 'real_value', 'text_value'];
const numbers = { isRawJSON, rawJSON };
const installColumns = ['mode', 'installation_id', 'position',
  'name', 'source_type', 'source_url', 'local_path', 'local_hash', 'enabled', 'input_revision',
  'source_hash', 'version', 'loaded_identity', 'imported_at_ms', 'updated_at_ms', 'update_state', 'update_error'];
const scriptFields = ['name', 'sourceType', 'sourceUrl', 'localPath', 'localHash', 'enabled',
  'inputRevision', 'sourceHash', 'version', 'loadedIdentity', 'importedAt', 'updatedAt',
  'updateState', 'updateError'];
const empty = () => ({ version: 1, port: 0, providers: {}, mappings: [], scripts: [] });

export function catConfig(script) {
  if (script.config !== undefined) return script.config;
  if (!script.configNodes) return {};
  try {
    const value = decodeValueNodes(script.configNodes, { numbers });
    if (value === undefined) throw fault('CORRUPT_STORAGE');
    return value;
  } catch { throw fault('CORRUPT_STORAGE'); }
}

export function catConfigNodes(script) {
  if (script.config === undefined && script.configNodes) return script.configNodes;
  return encodeValueNodes(script.config ?? {}, { numbers }).map(node => ({
    node_id: node.nodeId, parent_id: node.parentId, prop_key: node.propKey, item_index: node.itemIndex,
    kind: node.kind, bool_value: node.boolValue, int_value: node.intValue,
    real_value: node.realValue, text_value: node.textValue,
  }));
}

function installationRow(mode, script, position) {
  return [mode, script.installationId, position, ...scriptFields.map((field, index) => {
    if (mode === 'native' && index < 7) return null;
    const value = script[field] ?? (field === 'version' ? '0.0.0' : field === 'updateState' ? 'idle' : null);
    return field === 'enabled' && value !== null ? Number(value) : value;
  })];
}

function installationStatements(mode, upserts, removedIds, orderedIds) {
  const statements = [];
  for (const id of removedIds) {
    statements.push({ sql: 'DELETE FROM cat_installations WHERE mode=? AND installation_id=?', params: [mode, id] });
  }
  for (const [i, id] of orderedIds.entries()) {
    const script = upserts.find(item => item.installationId === id);
    if (!script) {
      statements.push({ sql: 'UPDATE cat_installations SET position=? WHERE mode=? AND installation_id=?', params: [i, mode, id] });
      continue;
    }
    statements.push(upsert('cat_installations', installColumns, installationRow(mode, script, i), ['mode', 'installation_id']));
    const nextNodes = catConfigNodes(script);
    statements.push({ sql: 'DELETE FROM cat_installation_config_nodes WHERE mode=? AND installation_id=?', params: [mode, id] });
    const encoded = nextNodes.map(n => ({
        nodeId: n.node_id, parentId: n.parent_id, propKey: n.prop_key, itemIndex: n.item_index,
        kind: n.kind, boolValue: n.bool_value, intValue: n.int_value, realValue: n.real_value, textValue: n.text_value,
      }));
    statements.push(...nodeInserts('cat_installation_config_nodes', ['mode', 'installation_id'], [mode, id], encoded));
    statements.push({ sql: 'DELETE FROM cat_installation_sites WHERE mode=? AND installation_id=?', params: [mode, id] });
      for (const [sIdx, site] of (script.sites ?? []).entries()) {
        statements.push({
          sql: 'INSERT INTO cat_installation_sites(mode,installation_id,position,site_key,site_name,site_api,discovery) VALUES(?,?,?,?,?,?,?)',
          params: [mode, id, sIdx, site.key, site.name, site.api, site.discovery ?? 'opaque-http'],
        });
        for (const [aIdx, action] of (site.actions ?? []).entries()) {
          statements.push({
            sql: 'INSERT INTO cat_site_actions(mode,installation_id,site_key,position,action) VALUES(?,?,?,?,?)',
            params: [mode, id, site.key, aIdx, action],
          });
        }
        for (const [mKey, mName] of Object.entries(site.methods ?? {})) {
          statements.push({
            sql: 'INSERT INTO cat_site_methods(mode,installation_id,site_key,method_key,method_name) VALUES(?,?,?,?,?)',
            params: [mode, id, site.key, mKey, mName],
          });
        }
      }
  }
  return statements;
}

/** Runtime installation facts, not a second copy of native source intent. */
export class CatStorage {
  constructor(root, mode, openDatabase) {
    this.db = openDatabase(root);
    this.mode = mode;
    this.owner = `cat.${mode}`;
    this.revision = 0;
    this.value = empty();
    this.tail = Promise.resolve();
    this.ready = this.reload();
    this.ready.catch(() => {});
  }
  async _reload() {
    await this.db.ready;
    const queries = [
      readOwnerRevision(this.owner),
      { sql: `SELECT ${installColumns.join(',')} FROM cat_installations WHERE mode=? ORDER BY position`, params: [this.mode], rows: true },
      { sql: `SELECT installation_id,${nodeCols.join(',')} FROM cat_installation_config_nodes WHERE mode=? ORDER BY installation_id,node_id`, params: [this.mode], rows: true },
      { sql: 'SELECT installation_id,position,site_key,site_name,site_api,discovery FROM cat_installation_sites WHERE mode=? ORDER BY installation_id,position', params: [this.mode], rows: true },
      { sql: 'SELECT installation_id,site_key,position,action FROM cat_site_actions WHERE mode=? ORDER BY installation_id,site_key,position', params: [this.mode], rows: true },
      { sql: 'SELECT installation_id,site_key,method_key,method_name FROM cat_site_methods WHERE mode=?', params: [this.mode], rows: true },
    ];
    if (this.mode === 'standalone') {
      queries.push(
        { sql: 'SELECT port FROM cat_settings WHERE singleton=1', rows: true },
        { sql: 'SELECT provider,enabled FROM cat_providers ORDER BY position', rows: true },
        { sql: 'SELECT position,provider FROM cat_mappings ORDER BY position', rows: true },
        { sql: 'SELECT mapping_position,alias FROM cat_mapping_aliases ORDER BY mapping_position,position', rows: true },
      );
    }
    const results = await this.db.snapshot(queries);
    this.revision = results[0][0]?.revision ?? 0;
    const [, installations, configNodes, sites, actions, methods] = results;
    const value = empty();
    if (this.mode === 'standalone') {
      const [settings, providers, mappings, aliases] = results.slice(6);
      value.port = settings[0]?.port ?? 0;
      value.providers = Object.fromEntries(providers.map(row => [row.provider, Boolean(row.enabled)]));
      value.mappings = mappings.map(row => ({
        provider: row.provider,
        aliases: aliases.filter(alias => alias.mapping_position === row.position).map(alias => alias.alias),
      }));
    }
    for (const row of installations) {
      const id = row.installation_id, script = { installationId: id, sites: [] };
      const fields = installColumns.slice(3);
      for (const [index, field] of fields.entries())
        if ((this.mode !== 'native' || index >= 7) &&
          (this.mode !== 'standalone' || !['localPath', 'localHash', 'inputRevision', 'loadedIdentity'].includes(scriptFields[index])))
          script[scriptFields[index]] = field === 'enabled' ? Boolean(row[field]) : row[field];
      script.configNodes = configNodes.filter(node => node.installation_id === id)
        .map(node => Object.fromEntries(nodeCols.map(field => [field, node[field]])));
      for (const site of sites.filter(site => site.installation_id === id)) {
        const match = member => member.installation_id === id && member.site_key === site.site_key;
        script.sites.push({
          key: site.site_key, name: site.site_name, api: site.site_api, discovery: site.discovery,
          actions: actions.filter(match).map(row => row.action),
          methods: Object.fromEntries(methods.filter(match).map(row => [row.method_key, row.method_name])),
        });
      }
      value.scripts.push(script);
    }
    this.value = value;
    return value;
  }
  reload() {
    const work = this.tail.then(() => this._reload());
    this.tail = work.catch(() => {});
    return work;
  }
  async write(build, apply) {
    const work = this.tail.then(async () => {
      await this.ready;
      for (;;) {
        const operation = build(this.value);
        const statements = operation.statements;
        statements.unshift(commitOwnerRevision(this.owner, this.revision));
        try { await this.db.transaction(statements); }
        catch (error) {
          if (error.code !== 'STORAGE_CONFLICT') throw fault('STORAGE_ERROR');
          const revision = this.revision;
          await this._reload();
          if (this.revision === revision) throw fault('STORAGE_CONFLICT');
          continue;
        }
        ++this.revision;
        this.value = apply(this.value, operation);
        return this.value;
      }
    });
    this.tail = work.catch(() => {});
    return work;
  }
  saveStandaloneConfig({ port, providers, mappings }) {
    requireValue(this.mode === 'standalone', 'INVALID_ARGUMENT');
    return this.write(() => {
      const statements = [upsert('cat_settings', ['singleton', 'port'], [1, port], ['singleton']),
        { sql: 'DELETE FROM cat_providers' }];
      for (const [position, [provider, enabled]] of Object.entries(providers).entries())
        statements.push(upsert('cat_providers', ['provider', 'position', 'enabled'], [provider, position, Number(enabled)], ['provider']));
      statements.push({ sql: 'DELETE FROM cat_mapping_aliases' }, { sql: 'DELETE FROM cat_mappings' });
      for (const [position, mapping] of mappings.entries()) {
        statements.push(upsert('cat_mappings', ['position', 'provider'], [position, mapping.provider], ['position']));
        for (const [aliasPosition, alias] of mapping.aliases.entries()) statements.push({
          sql: 'INSERT INTO cat_mapping_aliases(mapping_position,position,alias) VALUES(?,?,?)', params: [position, aliasPosition, alias],
        });
      }
      return { statements, config: { port, providers, mappings } };
    }, (current, operation) => ({ ...current, ...operation.config }));
  }
  saveInstallations({ upserts = [], removedIds = [], orderedIds }) {
    return this.write(current => ({ statements: installationStatements(this.mode, upserts, removedIds, orderedIds), upserts, removedIds, orderedIds }),
      (current, operation) => {
        const byId = new Map(current.scripts.map(script => [script.installationId, script]));
        for (const id of operation.removedIds) byId.delete(id);
        for (const script of operation.upserts) byId.set(script.installationId, { ...script, configNodes: catConfigNodes(script) });
        return { ...current, scripts: operation.orderedIds.map(id => byId.get(id)) };
      });
  }
  async close() { await this.tail; await this.db.close(); }
}
