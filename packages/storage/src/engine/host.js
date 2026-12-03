import { mkdir, stat } from 'node:fs/promises';
import { resolve, join, isAbsolute } from 'node:path';
import { performance } from 'node:perf_hooks';
import { storageError } from './errors.js';
export { storageError } from './errors.js';
import { createLane } from './lane.js';
import { loadSchemaIdentity, resolveDatabaseRole, resolveSchemaTarget, roleMetadata } from '../schema/loader.js';

function summarizeStatement(input) {
  if (input.kind === 'query' || input.kind === 'execute') {
    return { kind: input.kind, sql: input.sql, params: input.params, maxRows: input.maxRows, expectChanges: input.expectChanges };
  }
  return { kind: input.kind, statementCount: input.statements.length, statements: input.statements };
}

async function ensureDirectory(path, create) {
  if (create) await mkdir(path, { recursive: true, mode: 0o700 });
  let info;
  try { info = await stat(path); }
  catch (error) {
    if (error.code === 'ENOENT' && !create) throw storageError('STORAGE_SCHEMA');
    throw error;
  }
  if (!info.isDirectory()) throw storageError('UNSAFE_PATH');
}

const isReadRequest = input => input.kind === 'query' || input.kind === 'snapshot';

/** One host per runner session: owns the driver, schema identities, observer and every (root, role) connection. */
export function createStorageHost({ driver: factory, initialize = true, target = 'standalone', observer = null } = {}) {
  if (typeof factory !== 'function') throw storageError('STORAGE_CONFIGURATION');
  const schemaTarget = resolveSchemaTarget(target);
  const owners = new Map();
  const identities = new Map();
  let closed = false, disposal;

  const now = () => observer ? performance.now() : 0;
  const elapsed = startedAt => observer ? performance.now() - startedAt : undefined;
  const log = (level, event, data, { durationMs, error } = {}) => {
    if (!observer || observer.isEnabled?.('storage') === false) return;
    observer.emit({ level, cat: 'storage', sub: 'sqlite', event, durationMs, data, error });
  };

  function schemaIdentity(role) {
    let pending = identities.get(role);
    if (!pending) {
      pending = loadSchemaIdentity(schemaTarget, role);
      identities.set(role, pending);
      pending.catch(() => identities.delete(role));
    }
    return pending;
  }

  function createOwner(key, root, role, after) {
    const directory = join(root, 'storage-v1');
    const file = join(directory, roleMetadata(role).filename);
    let database, closing = false, ownerDisposal;
    const read = createLane(input => execute(read, 'read', input));
    const write = createLane(input => execute(write, 'write', input));
    const logged = { root, role, file, initialize, target: schemaTarget };
    const ready = (async () => {
      await after?.catch(() => {});
      const startedAt = now();
      try {
        await ensureDirectory(directory, initialize);
        database = await factory(file, await schemaIdentity(role), initialize);
        await database.ready;
        log('info', 'database.open', logged, { durationMs: elapsed(startedAt) });
      } catch (error) {
        log('error', 'database.open.error', logged, { durationMs: elapsed(startedAt), error });
        throw error;
      }
    })();
    async function execute(lane, name, input) {
      await ready;
      const startedAt = now();
      try {
        const value = await database.request(input);
        if (observer) {
          const rowCount = Array.isArray(value) ? value.length : Array.isArray(value?.rows) ? value.rows.length : undefined;
          log('debug', `database.${input.kind}`, {
            root, role, lane: name, ...summarizeStatement(input),
            ...(rowCount !== undefined ? { rowCount } : {}),
            ...(typeof value?.changes === 'number' ? { changes: value.changes } : {}),
            pendingCount: lane.size,
          }, { durationMs: elapsed(startedAt) });
        }
        return value;
      } catch (error) {
        log('error', `database.${input.kind}.error`, {
          root, role, lane: name, ...summarizeStatement(input), pendingCount: lane.size,
        }, { durationMs: elapsed(startedAt), error });
        throw error;
      }
    }
    async function release() {
      const startedAt = now();
      await Promise.all([read.idle(), write.idle()]);
      try { await ready; } catch { /* Open failure was delivered to queued requests and to ready. */ }
      try { await database?.close(); }
      finally {
        if (owners.get(key) === owner) owners.delete(key);
        log('info', 'database.close', { root, role, target: schemaTarget }, { durationMs: elapsed(startedAt) });
      }
    }
    const owner = {
      root, role, target: schemaTarget, references: 0, ready,
      get releasing() { return ownerDisposal !== undefined; },
      get disposal() { return ownerDisposal; },
      pending: () => read.size + write.size,
      request(input) {
        if (closing) return Promise.reject(storageError('STORAGE_CLOSED'));
        return (isReadRequest(input) ? read : write).admit(input);
      },
      close() { closing = true; return ownerDisposal ??= release(); },
    };
    // A failed open leaves the pool at once: nobody reuses it and its driver is released.
    ready.catch(() => { ownerDisposal ??= release(); ownerDisposal.catch(() => {}); });
    return owner;
  }

  function openDatabase(dataRoot, { role } = {}) {
    if (closed) throw storageError('STORAGE_CLOSED');
    if (typeof dataRoot !== 'string' || !isAbsolute(dataRoot) || dataRoot.includes('\0') || dataRoot.split(/[\\/]/).includes('..'))
      throw storageError('INVALID_REQUEST');
    const root = resolve(dataRoot);
    const databaseRole = resolveDatabaseRole(role);
    const key = `${root}\0${databaseRole}`;
    let owner = owners.get(key);
    // A releasing owner (failed open or last reference closed) is never reused; its replacement opens after it drains.
    if (!owner || owner.releasing) { owner = createOwner(key, root, databaseRole, owner?.disposal); owners.set(key, owner); }
    ++owner.references;
    let handleClosed = false, handleDisposal;
    const outstanding = new Set();
    const request = input => {
      if (handleClosed) return Promise.reject(storageError('STORAGE_CLOSED'));
      const result = owner.request(input);
      const settled = result.then(() => {}, () => {});
      outstanding.add(settled);
      settled.then(() => outstanding.delete(settled));
      return result;
    };
    return {
      role: databaseRole,
      ready: owner.ready,
      query: (sql, params = [], { maxRows = Number.MAX_SAFE_INTEGER } = {}) =>
        request({ kind: 'query', sql, params, maxRows }),
      execute: (sql, params = [], { expectChanges } = {}) =>
        request({ kind: 'execute', sql, params, expectChanges }),
      transaction: statements => request({ kind: 'transaction', statements }),
      snapshot: statements => request({ kind: 'snapshot', statements }),
      close() {
        return handleDisposal ??= (async () => {
          handleClosed = true;
          if (--owner.references === 0) await owner.close();
          else await Promise.all(outstanding);
        })();
      },
    };
  }

  function diagnostics() {
    let pendingCount = 0;
    const roots = [];
    for (const owner of owners.values()) {
      const pending = owner.pending();
      pendingCount += pending;
      roots.push({ root: owner.root, role: owner.role, target: owner.target,
        references: owner.references, closing: owner.releasing, pendingCount: pending });
    }
    return { openDatabases: owners.size, pendingCount, roots };
  }

  function close() {
    return disposal ??= (async () => {
      closed = true;
      const results = await Promise.allSettled([...owners.values()].map(owner => owner.close()));
      const failed = results.find(result => result.status === 'rejected');
      if (failed) throw failed.reason;
    })();
  }

  return Object.freeze({ openDatabase, diagnostics, close });
}
