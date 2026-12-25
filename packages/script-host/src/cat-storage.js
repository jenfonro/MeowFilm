import { encodeValueNodes, decodeValueNodes } from '@meowfilm/storage/values';
import { upsert, nodeInserts, readOwnerRevision, commitOwnerRevision } from '@meowfilm/storage/statements';
import { isRawJSON, rawJSON, stringifyJSONValue, cloneJSONValue as clone } from '@meowfilm/runtime-bridge/json';
import { fault, requireValue } from './errors.js';

const nodeCols = ['node_id', 'parent_id', 'prop_key', 'item_index', 'kind',
  'bool_value', 'int_value', 'real_value', 'text_value'];
const numbers = { isRawJSON, rawJSON };
const installColumns = ['installation_id', 'position',
  'source_hash', 'version', 'loaded_identity', 'imported_at_ms', 'updated_at_ms', 'update_state', 'update_error'];
const scriptColumns = ['installation_id', 'position', 'name', 'source_type', 'source_url', 'local_path', 'local_hash', 'enabled', 'input_revision'];
const scriptFields = ['sourceHash', 'version', 'loadedIdentity', 'importedAt', 'updatedAt',
  'updateState', 'updateError'];
const empty = () => ({ version: 1, port: 0, providers: {}, mappings: [], scripts: [] });
const DEFAULT_PAN_PROVIDERS = Object.freeze({ baidu: true, quark: true, uc: true, tianyi: true, yidong: true });
const identityPart = value => typeof value === 'string' ? value : stringifyJSONValue(value);
const inputIdentity = script => `${script.sourceType}:${identityPart(script.inputRevision)}:${identityPart(
  script.sourceType === 'network' ? script.sourceUrl : script.localHash)}`;
const inputKeys = ['installationId', 'name', 'sourceType', 'sourceUrl', 'localPath', 'localHash', 'enabled', 'inputRevision'];
const sameInput = (a, b) => inputKeys.filter(key => a.sourceType === 'network'
  ? !['localPath', 'localHash'].includes(key) : key !== 'sourceUrl')
  .every(key => stringifyJSONValue(a[key]) === stringifyJSONValue(b[key]));
const SCRIPT_ID_CHUNK_SIZE = 200;
const chunkIds = ids => {
  const unique = [...new Set(ids)];
  const chunks = [];
  for (let i = 0; i < unique.length; i += SCRIPT_ID_CHUNK_SIZE) {
    chunks.push(unique.slice(i, i + SCRIPT_ID_CHUNK_SIZE));
  }
  return chunks;
};
const nativeScriptQueries = ids => {
  const installationTarget = ids?.length ? ` WHERE installation_id IN (${ids.map(() => '?').join(',')})` : '';
  const params = ids ?? [];
  return [
    { sql: `SELECT ${scriptColumns.join(',')} FROM cat_scripts${installationTarget} ORDER BY position,installation_id`, params, rows: true },
    { sql: `SELECT ${installColumns.join(',')} FROM cat_installations${installationTarget}`, params, rows: true },
    { sql: `SELECT installation_id,${nodeCols.join(',')} FROM cat_installation_config_nodes${installationTarget} ORDER BY installation_id,node_id`, params, rows: true },
    { sql: `SELECT installation_id,position,site_key,site_name,site_api,discovery FROM cat_installation_sites${installationTarget} ORDER BY installation_id,position`, params, rows: true },
    { sql: `SELECT installation_id,site_key,position,action FROM cat_site_actions${installationTarget} ORDER BY installation_id,site_key,position`, params, rows: true },
    { sql: `SELECT installation_id,site_key,method_key,method_name FROM cat_site_methods${installationTarget}`, params, rows: true },
  ];
};
function installationFacts(installations, configNodes, sites, actions, methods) {
  return new Map(installations.map(row => {
    const id = row.installation_id, script = { installationId: id, sites: [] };
    const fields = installColumns.slice(2);
    for (const [index, field] of fields.entries())
      script[scriptFields[index]] = row[field];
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
    return [id, script];
  }));
}
function mergeScripts([intents, installations, configNodes, sites, actions, methods]) {
  const facts = installationFacts(installations, configNodes, sites, actions, methods);
  return intents.map(row => {
    const script = { sourceHash: null, version: '0.0.0', loadedIdentity: null, importedAt: null,
      updatedAt: null, updateState: 'idle', updateError: null, sites: [], ...facts.get(row.installation_id),
      installationId: row.installation_id, name: row.name, sourceType: row.source_type,
      sourceUrl: row.source_url, localPath: row.local_path, localHash: row.local_hash,
      enabled: Boolean(row.enabled), inputRevision: row.input_revision };
    script.inputIdentity = inputIdentity(script);
    return script;
  });
}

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

function installationRow(script, position) {
  return [script.installationId, position, ...scriptFields.map(field => {
    const value = script[field] ?? (field === 'version' ? '0.0.0' : field === 'updateState' ? 'idle' : null);
    return value;
  })];
}

function installationStatements(upserts, removedIds, orderedIds) {
  const statements = [];
  for (const id of removedIds) {
    statements.push({ sql: 'DELETE FROM cat_installations WHERE installation_id=?', params: [id] });
  }
  for (const [i, id] of orderedIds.entries()) {
    const script = upserts.find(item => item.installationId === id);
    if (!script) {
      statements.push({ sql: 'UPDATE cat_installations SET position=? WHERE installation_id=?', params: [i, id] });
      continue;
    }
    statements.push(upsert('cat_installations', installColumns, installationRow(script, i), ['installation_id']));
    const nextNodes = catConfigNodes(script);
    statements.push({ sql: 'DELETE FROM cat_installation_config_nodes WHERE installation_id=?', params: [id] });
    const encoded = nextNodes.map(n => ({
        nodeId: n.node_id, parentId: n.parent_id, propKey: n.prop_key, itemIndex: n.item_index,
        kind: n.kind, boolValue: n.bool_value, intValue: n.int_value, realValue: n.real_value, textValue: n.text_value,
      }));
    statements.push(...nodeInserts('cat_installation_config_nodes', ['installation_id'], [id], encoded));
    statements.push({ sql: 'DELETE FROM cat_installation_sites WHERE installation_id=?', params: [id] });
      for (const [sIdx, site] of (script.sites ?? []).entries()) {
        statements.push({
          sql: 'INSERT INTO cat_installation_sites(installation_id,position,site_key,site_name,site_api,discovery) VALUES(?,?,?,?,?,?)',
          params: [id, sIdx, site.key, site.name, site.api, site.discovery ?? 'opaque-http'],
        });
        for (const [aIdx, action] of (site.actions ?? []).entries()) {
          statements.push({
            sql: 'INSERT INTO cat_site_actions(installation_id,site_key,position,action) VALUES(?,?,?,?)',
            params: [id, site.key, aIdx, action],
          });
        }
        for (const [mKey, mName] of Object.entries(site.methods ?? {})) {
          statements.push({
            sql: 'INSERT INTO cat_site_methods(installation_id,site_key,method_key,method_name) VALUES(?,?,?,?)',
            params: [id, site.key, mKey, mName],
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
    this.disk = empty();
    this.initialized = false;
    this.tail = Promise.resolve();
    this.ready = this.reload();
    this.ready.catch(() => {});
  }
  async _reload() {
    await this.db.ready;
    const queries = [
      readOwnerRevision(this.owner),
      { sql: `SELECT ${installColumns.join(',')} FROM cat_installations ORDER BY position`, rows: true },
      { sql: `SELECT installation_id,${nodeCols.join(',')} FROM cat_installation_config_nodes ORDER BY installation_id,node_id`, rows: true },
      { sql: 'SELECT installation_id,position,site_key,site_name,site_api,discovery FROM cat_installation_sites ORDER BY installation_id,position', rows: true },
      { sql: 'SELECT installation_id,site_key,position,action FROM cat_site_actions ORDER BY installation_id,site_key,position', rows: true },
      { sql: 'SELECT installation_id,site_key,method_key,method_name FROM cat_site_methods', rows: true },
    ];
    if (this.mode === 'standalone') {
      queries.push(
        { sql: 'SELECT port FROM cat_settings WHERE singleton=1', rows: true },
        { sql: 'SELECT provider,enabled FROM cat_providers ORDER BY position', rows: true },
        { sql: 'SELECT position,provider FROM cat_mappings ORDER BY position', rows: true },
        { sql: 'SELECT mapping_position,alias FROM cat_mapping_aliases ORDER BY mapping_position,position', rows: true },
        { sql: `SELECT ${scriptColumns.join(',')} FROM cat_scripts ORDER BY position,installation_id`, rows: true },
      );
    }
    else queries.push(readOwnerRevision('cat.sources'),
      { sql: 'SELECT port FROM cat_settings WHERE singleton=1', rows: true },
      { sql: 'SELECT provider,enabled FROM cat_providers ORDER BY position', rows: true },
      { sql: 'SELECT position,provider FROM cat_mappings ORDER BY position', rows: true },
      { sql: 'SELECT mapping_position,alias FROM cat_mapping_aliases ORDER BY mapping_position,position', rows: true },
      { sql: 'SELECT installation_id,position,name,source_type,source_url,local_path,local_hash,enabled,input_revision FROM cat_scripts ORDER BY position,installation_id', rows: true });
    const results = await this.db.snapshot(queries);
    this.revision = results[0][0]?.revision ?? 0;
    if (this.mode === 'native' && (results[6][0]?.revision ?? 0) === 0) {
      this.disk = { version: 1, port: 0, providers: { ...DEFAULT_PAN_PROVIDERS }, mappings: [], scripts: [] };
      if (!this.initialized) this.value = clone(this.disk);
      this.initialized = true;
      return this.read();
    }
    const value = empty();
    const offset = this.mode === 'native' ? 7 : 6;
    const [settings, providers, mappings, aliases] = results.slice(offset, offset + 4);
    value.port = settings[0]?.port ?? 0;
    value.providers = { ...(this.mode === 'native' ? DEFAULT_PAN_PROVIDERS : {}), ...Object.fromEntries(providers.map(row => [row.provider, Boolean(row.enabled)])) };
    value.mappings = mappings.map(row => ({
      provider: row.provider,
      aliases: aliases.filter(alias => alias.mapping_position === row.position).map(alias => alias.alias),
    }));
    value.scripts = mergeScripts([results[this.mode === 'native' ? 11 : 10], ...results.slice(1, 6)]);
    this.disk = value;
    if (!this.initialized) this.value = clone(value);
    this.initialized = true;
    return clone(value);
  }
  reload() {
    const work = this.tail.then(() => this._reload());
    this.tail = work.catch(() => {});
    return work;
  }
  read() { return clone(this.disk); }
  publish(value) { this.value = clone(value); }
  async reloadSlice(change = {}) {
    const work = this.tail.then(async () => {
      await this.ready;
      if (!Array.isArray(change.sections) || change.sections.length === 0) return this._reload();
      const sections = new Set(change.sections);
      const queries = [];
      if (this.mode === 'native') queries.push(readOwnerRevision('cat.sources'));
      const indices = {};
      if (sections.has('port')) { indices.port = queries.length; queries.push({ sql: 'SELECT port FROM cat_settings WHERE singleton=1', rows: true }); }
      if (sections.has('providers')) { indices.providers = queries.length; queries.push({ sql: 'SELECT provider,enabled FROM cat_providers ORDER BY position', rows: true }); }
      if (sections.has('mappings')) {
        indices.mappings = queries.length;
        queries.push({ sql: 'SELECT position,provider FROM cat_mappings ORDER BY position', rows: true },
          { sql: 'SELECT mapping_position,alias FROM cat_mapping_aliases ORDER BY mapping_position,position', rows: true });
      }
      let scriptChunks = null;
      if (sections.has('scripts') && this.mode === 'native') {
        indices.scripts = queries.length;
        const targeted = Array.isArray(change.scripts) && change.scripts.length > 0;
        if (targeted) {
          scriptChunks = chunkIds(change.scripts);
          queries.push(readOwnerRevision(this.owner), { sql: 'SELECT installation_id FROM cat_scripts ORDER BY position,installation_id', rows: true });
          for (const chunk of scriptChunks) queries.push(...nativeScriptQueries(chunk));
        } else queries.push(readOwnerRevision(this.owner), ...nativeScriptQueries());
      }
      const results = await this.db.snapshot(queries);
      if (this.mode === 'native' && (results[0][0]?.revision ?? 0) === 0) {
        this.disk = { version: 1, port: 0, providers: { ...DEFAULT_PAN_PROVIDERS }, mappings: [], scripts: [] };
        return this.read();
      }
      if (indices.port !== undefined) this.disk.port = results[indices.port][0]?.port ?? 0;
      if (indices.providers !== undefined) this.disk.providers = { ...(this.mode === 'native' ? DEFAULT_PAN_PROVIDERS : {}), ...Object.fromEntries(results[indices.providers].map(row => [row.provider, Boolean(row.enabled)])) };
      if (indices.mappings !== undefined) {
        const mappings = results[indices.mappings], aliases = results[indices.mappings + 1];
        this.disk.mappings = mappings.map(row => ({ provider: row.provider, aliases: aliases.filter(alias => alias.mapping_position === row.position).map(alias => alias.alias) }));
      }
      if (indices.scripts !== undefined) {
        const i = indices.scripts;
        this.revision = results[i][0]?.revision ?? 0;
        if (scriptChunks) {
          const ids = results[i + 1].map(row => row.installation_id);
          const merged = [[], [], [], [], [], []];
          for (let c = 0; c < scriptChunks.length; c++) {
            const base = i + 2 + c * 6;
            for (let t = 0; t < 6; t++) merged[t].push(...results[base + t]);
          }
          const updated = mergeScripts(merged);
          const byId = new Map(this.disk.scripts.map(script => [script.installationId, script]));
          for (const id of change.scripts) byId.delete(id);
          for (const script of updated) byId.set(script.installationId, script);
          this.disk.scripts = ids.map(id => byId.get(id)).filter(Boolean);
        } else this.disk.scripts = mergeScripts(results.slice(i + 1, i + 7));
      }
      return this.read();
    });
    this.tail = work.catch(() => {});
    return work;
  }
  async write(build, apply) {
    const work = this.tail.then(async () => {
      await this.ready;
      {
        const operation = build(this.value);
        const statements = operation.statements;
        statements.unshift(commitOwnerRevision(this.owner, this.revision));
        try { await this.db.transaction(statements); }
        catch (error) {
          if (error.code !== 'STORAGE_CONFLICT') throw fault('STORAGE_ERROR');
          await this._reload();
          throw fault('STORAGE_CONFLICT');
        }
        ++this.revision;
        this.value = apply(this.value, operation);
        this.disk = clone(this.value);
        return this.value;
      }
    });
    this.tail = work.catch(() => {});
    return work;
  }
  saveInstallations({ upserts = [], removedIds = [], orderedIds }) {
    if (this.mode === 'native') return this.saveNativeInstallations({ upserts, removedIds, orderedIds });
    return this.write(() => {
      const statements = installationStatements(upserts, removedIds, orderedIds);
      for (const id of removedIds) statements.push({ sql: 'DELETE FROM cat_scripts WHERE installation_id=?', params: [id] });
      for (const [position, id] of orderedIds.entries()) {
        const script = upserts.find(item => item.installationId === id);
        if (script) statements.push(upsert('cat_scripts', scriptColumns,
          [id, position, script.name, script.sourceType, script.sourceUrl ?? null, script.localPath ?? null,
            script.localHash ?? null, Number(script.enabled), script.inputRevision ?? 1], ['installation_id']));
        else statements.push({ sql: 'UPDATE cat_scripts SET position=? WHERE installation_id=?', params: [position, id] });
      }
      return { statements, upserts, removedIds, orderedIds };
    },
      (current, operation) => {
        const byId = new Map(current.scripts.map(script => [script.installationId, script]));
        for (const id of operation.removedIds) byId.delete(id);
        for (const script of operation.upserts) byId.set(script.installationId, { ...script, configNodes: catConfigNodes(script) });
        return { ...current, scripts: operation.orderedIds.map(id => byId.get(id)) };
      });
  }
  async saveNativeInstallations({ upserts = [], removedIds = [], orderedIds }) {
    const work = this.tail.then(async () => {
      await this.ready;
      requireValue(upserts.every(script => this.disk.scripts.some(input => sameInput(input, script))), 'PERMISSION_DENIED');
      const factsKeys = ['installationId', 'sourceHash', 'version', 'config', 'configNodes', 'loadedIdentity', 'importedAt', 'updatedAt', 'updateState', 'updateError', 'sites'];
      const facts = upserts.map(script => ({ ...Object.fromEntries(factsKeys.filter(key => script[key] !== undefined).map(key => [key, script[key]])), configNodes: catConfigNodes(script) }));
      const factIds = [...new Set([...this.disk.scripts.map(script => script.installationId).filter(id => !removedIds.includes(id)), ...facts.map(script => script.installationId)])];
      const statements = installationStatements(facts, removedIds, factIds);
      const inputGuards = upserts.map(script => ({
        sql: `UPDATE cat_scripts SET input_revision=input_revision WHERE installation_id=? AND name=? AND source_type=? AND ${
          script.sourceType === 'network' ? 'source_url IS ?' : 'local_path IS ? AND local_hash IS ?'
        } AND enabled=? AND input_revision=?`,
        params: script.sourceType === 'network'
          ? [script.installationId, script.name, script.sourceType, script.sourceUrl ?? null, Number(script.enabled), script.inputRevision]
          : [script.installationId, script.name, script.sourceType, script.localPath ?? null, script.localHash ?? null, Number(script.enabled), script.inputRevision],
        expectChanges: 1,
      }));
      statements.unshift(commitOwnerRevision(this.owner, this.revision), ...inputGuards);
      statements.push({
        sql: 'DELETE FROM cat_installations WHERE installation_id NOT IN (SELECT installation_id FROM cat_scripts)',
        params: [],
      });
      try { await this.db.transaction(statements); } catch (error) { if (error.code === 'STORAGE_CONFLICT') { await this._reload(); throw fault('STORAGE_CONFLICT'); } throw fault('STORAGE_ERROR'); }
      ++this.revision;
      const byId = new Map(this.disk.scripts.map(script => [script.installationId, script]));
      for (const id of removedIds) byId.delete(id);
      for (const script of facts) byId.set(script.installationId, { ...byId.get(script.installationId), ...script });
      this.disk = { ...this.disk, scripts: this.disk.scripts.map(script => byId.get(script.installationId)).filter(Boolean) };
      return this.read();
    });
    this.tail = work.catch(() => {});
    return work;
  }
  async prune(installationId) {
    const work = this.tail.then(async () => {
      await this.ready;
      requireValue(!this.disk.scripts.some(script => script.installationId === installationId), 'STORAGE_CONFLICT');
      if (this.mode === 'native') {
        try { await this.db.transaction([commitOwnerRevision(this.owner, this.revision), { sql: 'DELETE FROM cat_installations WHERE installation_id=?', params: [installationId] }]); ++this.revision; } catch (error) { if (error.code === 'STORAGE_CONFLICT') { await this._reload(); throw fault('STORAGE_CONFLICT'); } throw fault('STORAGE_ERROR'); }
      }
      this.disk = { ...this.disk, scripts: this.disk.scripts.filter(script => script.installationId !== installationId) };
      return this.read();
    });
    this.tail = work.catch(() => {});
    return work;
  }
  async close() { await this.tail; await this.db.close(); }
}
