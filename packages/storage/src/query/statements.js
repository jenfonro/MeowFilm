import { storageError } from '../engine/errors.js';

const IDENTIFIER = /^[a-z][a-z0-9_]*$/;
// Stays below SQLite's 32766 variable limit and the iOS binding's 32768 per-statement parameter cap.
const MAX_PARAMETERS = 30000;
const NODE_COLUMNS = ['node_id', 'parent_id', 'prop_key', 'item_index', 'kind',
  'bool_value', 'int_value', 'real_value', 'text_value'];

/** Repositories supply fixed identifiers; the guard rejects anything that is not a plain snake_case name. */
function identifier(name) {
  if (typeof name !== 'string' || !IDENTIFIER.test(name)) throw storageError('INVALID_REQUEST');
  return name;
}

export function upsert(table, columns, values, keys) {
  identifier(table); columns.forEach(identifier); keys.forEach(identifier);
  const changed = columns.filter(column => !keys.includes(column));
  return {
    sql: `INSERT INTO ${table}(${columns.join(',')}) VALUES(${columns.map(() => '?').join(',')}) ` +
      `ON CONFLICT(${keys.join(',')}) ${changed.length ? 'DO UPDATE SET ' +
        changed.map(column => `${column}=excluded.${column}`).join(',') + ' WHERE ' +
        changed.map(column => `${table}.${column} IS NOT excluded.${column}`).join(' OR ') : 'DO NOTHING'}`,
    params: values,
  };
}

/** Multi-row INSERT split so no statement exceeds MAX_PARAMETERS bindings; `rows` is an array of param arrays. */
export function insertRows(table, columns, rows) {
  identifier(table); columns.forEach(identifier);
  const head = `INSERT INTO ${table}(${columns.join(',')}) VALUES`;
  const group = `(${columns.map(() => '?').join(',')})`;
  const perStatement = Math.floor(MAX_PARAMETERS / columns.length);
  const statements = [];
  for (let at = 0; at < rows.length; at += perStatement) {
    const batch = rows.slice(at, at + perStatement);
    statements.push({ sql: head + batch.map(() => group).join(','), params: batch.flat() });
  }
  return statements;
}

export function nodeInserts(table, scopeColumns, scopeValues, nodes) {
  return insertRows(table, [...scopeColumns, ...NODE_COLUMNS], nodes.map(row => [...scopeValues,
    row.nodeId, row.parentId, row.propKey, row.itemIndex, row.kind,
    row.boolValue, row.intValue, row.realValue, row.textValue]));
}

export function readOwnerRevision(owner) {
  return { sql: 'SELECT revision FROM owner_revisions WHERE owner=?', params: [owner], rows: true };
}

/** CAS gate: `expected` 0/undefined inserts revision 1; otherwise bumps `expected` to `expected + 1`. Pair with `readOwnerRevision`. */
export function commitOwnerRevision(owner, expected) {
  return expected
    ? { sql: 'UPDATE owner_revisions SET revision=revision+1 WHERE owner=? AND revision=?', params: [owner, expected], expectChanges: 1 }
    : { sql: 'INSERT INTO owner_revisions(owner,revision) VALUES(?,1) ON CONFLICT(owner) DO NOTHING', params: [owner], expectChanges: 1 };
}
