import { upsert, nodeInserts, readOwnerRevision, commitOwnerRevision } from '@meowfilm/storage/statements';
import { encodeValueNodes, decodeValueNodes } from '@meowfilm/storage/values';
import { isRawJSON, rawJSON } from '@meowfilm/runtime-bridge/json';

const OWNER = 'music.scripts';
const numbers = { isRawJSON, rawJSON };
const versionKeys = ['contentHash', 'bytes', 'version', 'author', 'description', 'homepage'];
const versionColumns = ['hash', 'bytes', 'version', 'author', 'description', 'homepage'];
const catalogColumns = [
  'installation_id', 'position', 'name', 'enabled', 'origin_kind', 'origin_url',
  ...['current', 'previous'].flatMap(prefix => versionColumns.map(key => prefix + '_' + key)),
  'declared_hash', 'check_hash', 'checked_at_ms', 'check_failure',
];

function installationRow(row, position) {
  return [
    row.id, position, row.name, Number(row.enabled), row.origin.kind, row.origin.url ?? null,
    ...['current', 'previous'].flatMap(prefix => versionKeys.map(key => row[prefix]?.[key] ?? null)),
    row.declared?.contentHash ?? null,
    row.check?.contentHash ?? null,
    row.check?.checkedAt ?? null,
    row.check?.failure ?? null,
  ];
}

function declarationStatements(id, declared) {
  const statements = [{ sql: 'DELETE FROM music_script_declared_sites WHERE installation_id=?', params: [id] }];
  const capabilities = declared?.capabilities;
  if (!capabilities) return statements;
  for (const [index, [site, value]] of Object.entries(capabilities).entries()) {
    statements.push({
      sql: 'INSERT INTO music_script_declared_sites(installation_id,site_id,position,has_qualities) VALUES(?,?,?,?)',
      params: [id, site, index, Number(value.qualitys !== undefined)],
    });
    for (const [pos, action] of (value.actions ?? []).entries()) {
      statements.push({
        sql: 'INSERT INTO music_script_declared_actions(installation_id,site_id,position,action) VALUES(?,?,?,?)',
        params: [id, site, pos, action],
      });
    }
    for (const [pos, quality] of (value.qualitys ?? []).entries()) {
      statements.push({
        sql: 'INSERT INTO music_script_declared_qualities(installation_id,site_id,position,quality) VALUES(?,?,?,?)',
        params: [id, site, pos, quality],
      });
    }
    const extras = Object.fromEntries(Object.entries(value).filter(([key]) => !['actions', 'qualitys'].includes(key)));
    statements.push(...nodeInserts('music_script_declared_nodes', ['installation_id', 'site_id'], [id, site], encodeValueNodes(extras, { numbers })));
  }
  return statements;
}

function checkStatements(id, check) {
  const statements = [{ sql: 'DELETE FROM music_script_checks WHERE installation_id=?', params: [id] }];
  for (const [site, value] of Object.entries(check?.sites ?? {})) {
    statements.push({
      sql: 'INSERT INTO music_script_checks(installation_id,site_id,state,quality,sample,code) VALUES(?,?,?,?,?,?)',
      params: [id, site, value.state, value.quality ?? null, value.sample ?? null, value.code ?? null],
    });
  }
  return statements;
}

function musicSourceOutboxStatements(id, op, nowMs = Date.now()) {
  const statements = [{
    sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
          SELECT 'music_sources', ?, ?, 'pending', 0, ?
          WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)`,
    params: [id, op, nowMs],
  }];
  if (op === 'delete') {
    statements.push({
      sql: `INSERT INTO sync_tombstones(domain, record_key, deleted_at_ms)
            SELECT 'music_sources', ?, ?
            WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
            ON CONFLICT(domain, record_key) DO UPDATE SET deleted_at_ms = excluded.deleted_at_ms`,
      params: [id, nowMs],
    });
  }
  return statements;
}

function upsertInstallationStatements(entry, position, { updateDeclared = true, updateChecks = true, syncOutbox = false, nowMs = Date.now() } = {}) {
  const statements = [upsert('music_script_installations', catalogColumns, installationRow(entry, position), ['installation_id'])];
  if (updateDeclared) statements.push(...declarationStatements(entry.id, entry.declared));
  if (updateChecks) statements.push(...checkStatements(entry.id, entry.check));
  if (syncOutbox && entry.origin?.kind === 'network') {
    statements.push(...musicSourceOutboxStatements(entry.id, 'upsert', nowMs));
  }
  return statements;
}

function updateCheckStatements(id, check) {
  return [
    ...checkStatements(id, check),
    { sql: 'UPDATE music_script_installations SET check_hash=?,checked_at_ms=?,check_failure=? WHERE installation_id=?',
      params: [check?.contentHash ?? null, check?.checkedAt ?? null, check?.failure ?? null, id] },
  ];
}

function updateHeaderStatements(_id, row, position, { syncOutbox = false, nowMs = Date.now() } = {}) {
  const statements = [upsert('music_script_installations', catalogColumns, installationRow(row, position), ['installation_id'])];
  if (syncOutbox && row.origin?.kind === 'network') {
    statements.push(...musicSourceOutboxStatements(row.id, 'upsert', nowMs));
  }
  return statements;
}

function reorderInstallationsStatements(orderedIds) {
  return orderedIds.map((id, position) => ({
    sql: 'UPDATE music_script_installations SET position=? WHERE installation_id=?', params: [position, id],
  }));
}

function removeInstallationStatements(id, { syncOutbox = false, originKind = null, nowMs = Date.now() } = {}) {
  const statements = [
    { sql: 'DELETE FROM music_script_kv_entries WHERE installation_id=?', params: [id] },
    { sql: 'DELETE FROM music_script_installations WHERE installation_id=?', params: [id] },
  ];
  if (syncOutbox && originKind === 'network') {
    statements.push(...musicSourceOutboxStatements(id, 'delete', nowMs));
  }
  return statements;
}

export function createMusicStorage(dataRoot, openDatabase) {
  const database = openDatabase(dataRoot);
  const declarations = new WeakMap();
  let revision = 0;

  async function reloadRevision() {
    const [state] = await database.snapshot([readOwnerRevision(OWNER)]);
    revision = state?.[0]?.revision ?? 0;
    return revision;
  }

  async function load() {
    const [state, installations, sites, actions, qualities, checks, nodes] = await database.snapshot([
      readOwnerRevision(OWNER),
      { sql: `SELECT ${catalogColumns.join(',')} FROM music_script_installations ORDER BY position`, rows: true },
      { sql: 'SELECT installation_id,site_id,position,has_qualities FROM music_script_declared_sites ORDER BY installation_id,position', rows: true },
      { sql: 'SELECT installation_id,site_id,position,action FROM music_script_declared_actions ORDER BY installation_id,site_id,position', rows: true },
      { sql: 'SELECT installation_id,site_id,position,quality FROM music_script_declared_qualities ORDER BY installation_id,site_id,position', rows: true },
      { sql: 'SELECT installation_id,site_id,state,quality,sample,code FROM music_script_checks', rows: true },
      { sql: 'SELECT installation_id,site_id,node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value FROM music_script_declared_nodes ORDER BY installation_id,site_id,node_id', rows: true, maxRows: Number.MAX_SAFE_INTEGER },
    ]);
    revision = state[0]?.revision ?? 0;
    return {
      schema: 1,
      revision,
      installations: installations.map(row => {
        const version = prefix => Object.fromEntries(versionKeys.map((key, index) => [key, row[prefix + '_' + versionColumns[index]]]));
        const declared = row.declared_hash === null ? null : { contentHash: row.declared_hash };
        if (declared) {
          declarations.set(declared, {
            sites: sites.filter(item => item.installation_id === row.installation_id),
            actions: actions.filter(item => item.installation_id === row.installation_id),
            qualities: qualities.filter(item => item.installation_id === row.installation_id),
            nodes: nodes.filter(item => item.installation_id === row.installation_id),
          });
        }
        return {
          id: row.installation_id,
          name: row.name,
          enabled: !!row.enabled,
          origin: row.origin_kind === 'file' ? { kind: 'file' } : { kind: 'network', url: row.origin_url },
          current: version('current'),
          previous: row.previous_hash === null ? null : version('previous'),
          declared,
          check: row.check_hash === null ? null : {
            contentHash: row.check_hash,
            checkedAt: row.checked_at_ms,
            failure: row.check_failure,
            sites: Object.fromEntries(checks.filter(item => item.installation_id === row.installation_id).map(item => [
              item.site_id,
              { state: item.state, quality: item.quality, sample: item.sample, code: item.code },
            ])),
          },
        };
      }),
    };
  }

  function readDeclaration(declared) {
    const retained = declarations.get(declared);
    if (!retained) return declared;
    const { sites, actions, qualities, nodes } = retained;
    const capabilities = Object.fromEntries(sites.map(site => [site.site_id, {
      actions: actions.filter(item => item.site_id === site.site_id).map(item => item.action),
      ...(site.has_qualities ? { qualitys: qualities.filter(item => item.site_id === site.site_id).map(item => item.quality) } : {}),
      ...decodeValueNodes(nodes.filter(item => item.site_id === site.site_id), { numbers }),
    }]));
    return { contentHash: declared.contentHash, capabilities };
  }

  async function transact(statements) {
    if (statements.length === 0) return;
    try {
      await database.transaction([commitOwnerRevision(OWNER, revision), ...statements]);
      revision += 1;
    } catch (error) {
      if (error?.code === 'STORAGE_CONFLICT') {
        await reloadRevision();
      }
      throw error;
    }
  }

  const upsertInstallation = (entry, position, options) => transact(upsertInstallationStatements(entry, position, options));
  const updateCheck = (id, check) => transact(updateCheckStatements(id, check));
  const updateHeader = (id, row, position) => transact(updateHeaderStatements(id, row, position));
  const reorderInstallations = orderedIds => transact(reorderInstallationsStatements(orderedIds));
  const removeInstallation = id => transact(removeInstallationStatements(id));

  const queues = new Map();
  function kv(operation, input, check) {
    const id = input.installationId;
    const work = (queues.get(id) ?? Promise.resolve()).then(async () => {
      check();
      const scope = [id, input.siteId, input.key];
      const where = 'installation_id=? AND site_id=? AND entry_key=?';
      if (operation === 'get') {
        const nodes = await database.query(
          'SELECT node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value FROM music_script_kv_nodes WHERE ' + where + ' ORDER BY node_id',
          scope,
          { signal: input.signal, maxRows: Number.MAX_SAFE_INTEGER },
        );
        check();
        return decodeValueNodes(nodes, { numbers }) ?? null;
      }
      const changes = [{ sql: 'DELETE FROM music_script_kv_entries WHERE ' + where, params: scope }];
      if (operation === 'set') {
        changes.push({ sql: 'INSERT INTO music_script_kv_entries(installation_id,site_id,entry_key) VALUES(?,?,?)', params: scope });
        changes.push(...nodeInserts('music_script_kv_nodes', ['installation_id', 'site_id', 'entry_key'], scope, encodeValueNodes(input.value, { numbers })));
      }
      check();
      await database.transaction(changes);
      return null;
    });
    const observed = work.catch(() => {});
    queues.set(id, observed);
    observed.finally(() => { if (queues.get(id) === observed) queues.delete(id); });
    return work;
  }

  async function applyMutations(mutations) {
    if (mutations.length === 0) return;
    const collected = [];
    for (const mutation of mutations) {
      const statements = typeof mutation === 'function' ? await mutation() : mutation;
      if (Array.isArray(statements) && statements.length > 0) collected.push(...statements);
    }
    await transact(collected);
  }

  const statements = Object.freeze({
    upsertInstallation: upsertInstallationStatements,
    updateCheck: updateCheckStatements,
    updateHeader: updateHeaderStatements,
    reorderInstallations: reorderInstallationsStatements,
    removeInstallation: removeInstallationStatements,
  });

  return {
    load,
    reloadRevision,
    statements,
    upsertInstallation,
    updateCheck,
    updateHeader,
    reorderInstallations,
    removeInstallation,
    applyMutations,
    readDeclaration,
    kv,
    async close() { await Promise.allSettled([...queues.values()]); await database.close(); },
  };
}
