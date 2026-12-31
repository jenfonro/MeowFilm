import { isUtf8 } from 'node:buffer';
import { parseLXHeader, PrivateSources, ScriptHostError } from '@meowfilm/script-host';
import { BridgeError } from '@meowfilm/runtime-bridge';
import { canonicalJSON as canonical } from '../json-canonical.mjs';
import { createMusicStorage } from '../storage/music-storage.mjs';
import {
  control, digest, errorCode, Failure, musicPlatforms, requireValue,
} from './invoke.mjs';

export function decodeSource(bytes) {
  requireValue(isUtf8(bytes), 'SCRIPT_ENCODING');
  const source = bytes.toString('utf8');
  requireValue(source.trim().length > 0, 'SCRIPT_ENCODING');
  return source;
}

function cleanText(value) {
  const trimmed = value.trim();
  if (!trimmed || control.test(trimmed)) return '';
  return trimmed;
}

/** Leading LX comment metadata. It describes the file; it never authorizes anything. */
export function describeSource(source, basename) {
  const header = parseLXHeader(source);
  const fallback = cleanText(basename.replace(/\.js$/i, ''));
  return {
    name: cleanText(header.name) || fallback || 'LX 音源',
    version: cleanText(header.version) || '1',
    author: cleanText(header.author),
    description: cleanText(header.description),
    homepage: cleanText(header.homepage),
  };
}

function summary(check) {
  if (check.failure) return 'abnormal';
  const sites = Object.values(check.sites).filter(site => site.state !== 'unsupported');
  const passed = sites.filter(site => site.state === 'ok').length;
  return passed === 0 ? 'abnormal' : passed === sites.length ? 'normal' : 'partial';
}

function platformSites(capabilities) {
  const sites = {};
  for (const platform of musicPlatforms) {
    const capability = capabilities[platform];
    if (capability) sites[platform] = { actions: [...capability.actions], qualitys: [...(capability.qualitys ?? [])] };
  }
  return sites;
}

export function createMusicCatalog({
  dataRoot,
  openDatabase,
  debug,
  proposals,
  failures,
  observations,
  active,
  live,
  syncOutbox = false,
}) {
  let sourceFiles;
  try { sourceFiles = new PrivateSources(dataRoot, 'music'); }
  catch (error) {
    const code = errorCode(error);
    debug?.emit({
      level: 'error',
      cat: 'runtime-node',
      sub: 'music.script',
      event: 'private_sources.init.error',
      data: { code },
      error,
    });
    throw new Failure(code);
  }
  const persistence = createMusicStorage(dataRoot, openDatabase);
  let cached = null;
  let catalogWrites = Promise.resolve();
  const ready = persistence.load().then(value => { cached = value; });
  ready.catch(() => {});

  function catalog() { requireValue(cached, 'STORAGE_ERROR'); return cached; }

  function find(id) {
    const matches = catalog().installations.filter(entry => entry?.id === id);
    requireValue(matches.length > 0, 'SOURCE_NOT_FOUND');
    requireValue(matches.length === 1, 'CORRUPT_STORAGE');
    return matches[0];
  }

  /** Serialize catalog changes and publish only after the typed transaction commits. */
  function commit(change, { suppressOutbox = false } = {}) {
    const work = catalogWrites.then(async () => {
      await ready;
      // Nested installation snapshots are replaced as units; keep unconsumed declarations intact.
      const current = catalog();
      const next = { ...current, installations: current.installations.map(item => ({ ...item })) };
      if (change(next) === false) return;
      const emitOutbox = Boolean(syncOutbox) && !suppressOutbox;
      const nowMs = Date.now();
      const before = new Map(current.installations.map((item, index) => [item.id, { item, index }]));
      const after = new Map(next.installations.map((item, index) => [item.id, { item, index }]));
      const removed = [...before.keys()].filter(id => !after.has(id));
      const mutations = [];
      for (const id of removed) {
        const oldItem = before.get(id)?.item;
        mutations.push(persistence.statements.removeInstallation(id, {
          syncOutbox: emitOutbox,
          originKind: oldItem?.origin?.kind ?? null,
          nowMs,
        }));
      }
      const reordered = removed.length === 0 && before.size === after.size &&
        [...before.keys()].some(id => before.get(id).index !== after.get(id).index);
      if (reordered) mutations.push(persistence.statements.reorderInstallations([...after.keys()]));
      for (const [id, value] of after) {
        const old = before.get(id);
        if (!old) {
          mutations.push(persistence.statements.upsertInstallation(value.item, value.index, {
            syncOutbox: emitOutbox,
            nowMs,
          }));
        } else if (old.item !== value.item) {
          const previous = old.item, updated = value.item;
          const headerChanged = previous.name !== updated.name || previous.enabled !== updated.enabled ||
            canonical(previous.origin) !== canonical(updated.origin) ||
            canonical(previous.current) !== canonical(updated.current) ||
            canonical(previous.previous) !== canonical(updated.previous) || (!reordered && old.index !== value.index);
          const syncChanged = previous.name !== updated.name || previous.enabled !== updated.enabled ||
            canonical(previous.origin) !== canonical(updated.origin) ||
            previous.current?.contentHash !== updated.current?.contentHash;
          const declarationChanged = canonical(previous.declared) !== canonical(updated.declared);
          const checkChanged = canonical(previous.check) !== canonical(updated.check);
          if (headerChanged) {
            mutations.push(persistence.statements.updateHeader(id, updated, value.index, {
              syncOutbox: emitOutbox && syncChanged,
              nowMs,
            }));
          }
          if (declarationChanged) mutations.push(persistence.statements.upsertInstallation(updated, value.index, {
            updateDeclared: true, updateChecks: false,
          }));
          if (checkChanged) mutations.push(persistence.statements.updateCheck(id, updated.check));
          if (!headerChanged && !declarationChanged && !checkChanged) continue;
        } else if (!reordered && old.index !== value.index) {
          mutations.push(persistence.statements.updateHeader(id, value.item, value.index));
        }
      }
      if (mutations.length) await persistence.applyMutations(mutations);
      next.revision = current.revision + 1;
      cached = next;
    });
    catalogWrites = work.catch(() => {});
    return work;
  }

  function edit(id, change, options) {
    return commit(next => {
      const target = next.installations.find(entry => entry?.id === id);
      requireValue(target, 'SOURCE_NOT_FOUND');
      return change(target);
    }, options);
  }

  /** Source files no installation references any more. An orphan grants nothing. */
  function collect() {
    try {
      const referenced = new Set([...proposals.keys()].map(hash => `sources/${hash}.js`));
      for (const item of catalog().installations) {
        for (const version of [item.current, item.previous]) {
          if (version) referenced.add(`sources/${version.contentHash}.js`);
        }
      }
      for (const name of sourceFiles.list('sources')) {
        if (!referenced.has(name)) sourceFiles.remove(name);
      }
    } catch (error) {
      debug?.emit({
        level: 'warn',
        cat: 'runtime-node',
        sub: 'music.script.gc',
        event: 'orphan_cleanup.error',
        data: { code: errorCode(error) },
        error,
      });
    }
  }

  function prepare(bytes, basename, trustedHash) {
    requireValue(bytes.length > 0, 'SCRIPT_ENCODING');
    const header = describeSource(decodeSource(bytes), basename);
    const contentHash = trustedHash ?? digest(bytes), name = `sources/${contentHash}.js`;
    const existing = sourceFiles.read(name);
    if (!existing?.equals(bytes)) sourceFiles.write(name, bytes);
    proposals.set(contentHash, (proposals.get(contentHash) ?? 0) + 1);
    return {
      name: header.name,
      version: {
        contentHash, bytes: bytes.length, version: header.version,
        author: header.author, description: header.description, homepage: header.homepage,
      },
    };
  }

  function releaseSource(version) {
    const count = proposals.get(version.contentHash);
    if (count > 1) proposals.set(version.contentHash, count - 1);
    else proposals.delete(version.contentHash);
    collect();
  }

  function readSource(version) {
    const bytes = sourceFiles.read(`sources/${version.contentHash}.js`);
    return decodeSource(bytes);
  }

  function declaredOf(record) {
    return { contentHash: record.contentHash, capabilities: record.capabilities };
  }

  function sameDeclaration(previous, next) {
    try { return canonical(persistence.readDeclaration(previous) ?? null) === canonical(next); }
    catch (error) {
      // An unreadable old declaration is replaced by the live one, not required for its admission.
      if (error?.code === 'STORAGE_CORRUPT' || error instanceof BridgeError) return false;
      throw error;
    }
  }

  function view(item, { isolateCorrupt = false } = {}) {
    const record = observations.get(item.id)?.() ?? live(item.id);
    const isReady = item.enabled && record?.state === 'ready' && record.contentHash === item.current.contentHash;
    const failure = failures.get(item.id);
    const failed = record?.state === 'failed' ? errorCode(new ScriptHostError(record.lastFailure ?? 'DISABLED'))
      : failure?.contentHash === item.current.contentHash ? failure.code : null;
    const liveCapabilities = record?.contentHash === item.current.contentHash && record.state === 'ready';
    let corrupt = false;
    let declaration = null;
    if (!liveCapabilities && item.declared?.contentHash === item.current.contentHash) {
      try {
        declaration = persistence.readDeclaration(item.declared);
      } catch (error) {
        if (isolateCorrupt && ['CORRUPT_STORAGE', 'STORAGE_CORRUPT', 'STORAGE_SCHEMA'].includes(error?.code)) {
          corrupt = true;
        } else throw error;
      }
    }
    const check = item.check?.contentHash === item.current.contentHash ? item.check : null;
    const capabilities = liveCapabilities ? record.capabilities : declaration?.capabilities ?? null;
    return {
      installationId: item.id, name: item.name, version: item.current.version,
      author: item.current.author, description: item.current.description, homepage: item.current.homepage,
      origin: item.origin.kind === 'network'
        ? { kind: 'network', host: new URL(item.origin.url).hostname, url: item.origin.url } : { kind: 'file' },
      enabled: item.enabled,
      state: !item.enabled ? 'disabled' : isReady ? 'ready' : failed ? 'failed' : active.has(item.id) ? 'starting' : 'idle',
      generation: isReady ? record.generation : 0,
      contentHash: item.current.contentHash,
      executionHash: digest(canonical({ id: item.id, contentHash: item.current.contentHash,
        version: item.current.version })),
      rollbackAvailable: item.previous != null,
      // null: never declared for this content. Execution re-checks the live declaration.
      capabilities,
      sites: capabilities === null ? null : platformSites(capabilities),
      check: check && { checkedAt: check.checkedAt, failure: check.failure, summary: summary(check),
        sites: check.sites },
      lastFailure: item.enabled ? failed : null,
      ...(corrupt ? { errorCode: 'CORRUPT_STORAGE' } : {}),
    };
  }

  async function add(id, prepared, origin, options) {
    await commit(next => {
      requireValue(!next.installations.some(item => item?.id === id), 'STALE_SOURCE');
      next.installations.push({ id, name: prepared.name, origin, enabled: false,
        current: prepared.version, previous: null, declared: null, check: null });
    }, options);
    return { item: view(find(id)) };
  }

  return {
    ready,
    persistence,
    catalog,
    find,
    commit,
    edit,
    add,
    collect,
    prepare,
    releaseSource,
    readSource,
    declaredOf,
    sameDeclaration,
    view,
    count: () => cached?.installations?.length ?? 0,
    async drainAndClose() {
      await Promise.allSettled([ready, catalogWrites]);
      await persistence.close();
    },
  };
}
