import { randomUUID, createHash } from 'node:crypto';
import { Readable } from 'node:stream';
import { ScriptHostError } from '@meowfilm/script-host';
import { normalizeSourceDefinition } from '@meowfilm/source-runtime';
import { stringifyJSONValue, cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { parseCookieHeader } from '@meowfilm/runtime-bridge/cookies';
import { canonicalJSON } from './json-canonical.mjs';
import { InstallationOperations } from './source-candidates.mjs';
import { SourceStorage } from './storage/source-storage.mjs';
import { runNovelSourceProbe } from './source-probe.mjs';

const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const emptyPrivate = () => ({ cookies: [], storage: [] });
const profile = (id, generation) => `source:${id}:${generation}:`;
const hash = value => createHash('sha256').update(value).digest('hex');
const MAX_IMAGE_BYTES = 16 * 1024 * 1024;
const MAX_IMAGE_CACHE_BYTES = 64 * 1024 * 1024;
const MAX_IMAGE_BASE64_LENGTH = Math.ceil(MAX_IMAGE_BYTES / 3) * 4 + 128;
const MAX_STARTUP_CACHE_BYTES = 16 * 1024 * 1024;
const MAX_STARTUP_CACHE_ENTRIES = 256;
const LIBRARY_LOCK = Symbol('library');
const STORAGE_LOCK = Symbol('library:storage');
const PNG_MAGIC = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const isCorruptStorage = error => ['STORAGE_CORRUPT', 'STORAGE_SCHEMA', 'CORRUPT_STORAGE'].includes(error?.code);
const same = (a, b) => a === b || (a !== undefined && b !== undefined && canonicalJSON(a) === canonicalJSON(b));

/** Lazy shared native source definitions, sessions, and runtime-owned private state. */
export function createSourceLibrary({ dataRoot, openDatabase, host, owner, web, debug,
  fail, errorCode, guard, lifetime }) {
  if (dataRoot !== undefined && typeof openDatabase !== 'function') throw new TypeError('openDatabase must be a function');
  const disk = dataRoot === undefined ? null : new SourceStorage(dataRoot, openDatabase);
  const records = new Map(), states = new Map(), images = new Map(), streams = new Set();
  const startupResources = new Map();
  const operations = new InstallationOperations();
  const memoryReaderValues = disk ? null : new Map();
  let knownPrivateIds = new Set();
  let privateRecords = new Map();
  let catalogLoaded = false;
  let catalogLoading = null;

  let readFailure, imageBytes = 0, startupBytes = 0;

  const require = (value, code = 'INVALID_REQUEST') => { if (!value) throw fail(code); };
  const live = id => host.list().find(item => item.installationId === id);
  function record(id, revision) {
    const item = records.get(id);
    require(item, 'SOURCE_NOT_FOUND');
    if (revision !== undefined) require(item.revision === revision, 'STALE_SOURCE');
    return item;
  }
  async function ensurePrivateLoaded(id) {
    if (privateRecords.has(id)) return privateRecords.get(id);
    if (!disk) {
      const value = emptyPrivate();
      privateRecords.set(id, value);
      return value;
    }
    let loaded;
    try { loaded = await disk.loadInstallation(id); }
    catch (error) {
      throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
    }
    const value = loaded.private;
    privateRecords.set(id, value);
    const current = records.get(id);
    if (current && current.private === undefined) current.private = value;
    return value;
  }
  function persist(next = records, removed = [], basePrivate = undefined) {
    return operations.run(STORAGE_LOCK, () => persistPrivate(next, removed, basePrivate ?? privateRecords));
  }
  async function persistPrivate(next, removed, basePrivate) {
    if (readFailure) throw readFailure;
    if (!disk) return;
    const nextPrivate = new Map(basePrivate);
    const profileUpdates = [];
    for (const id of removed) nextPrivate.delete(id);
    for (const [id, item] of next) {
      if (item.private === undefined) continue;
      nextPrivate.set(id, item.private);
    }
    for (const id of nextPrivate.keys()) {
      const before = privateRecords.get(id), after = nextPrivate.get(id);
      if (same(before, after)) continue;
      const oldCookies = new Map(before?.cookies ?? []), newCookies = new Map(after.cookies ?? []);
      const oldStorage = new Map(before?.storage ?? []), newStorage = new Map(after.storage ?? []);
      for (const suffix of new Set([...oldCookies.keys(), ...newCookies.keys(), ...oldStorage.keys(), ...newStorage.keys()])) {
        const oldCookieMap = new Map(oldCookies.get(suffix) ?? []);
        const newCookieMap = new Map(newCookies.get(suffix) ?? []);
        const cookieUpserts = [...newCookieMap.values()].filter(cookie =>
          !same(oldCookieMap.get(`${cookie.domain}\0${cookie.path}\0${cookie.name}`), cookie));
        const cookieRemovals = [...oldCookieMap.values()].filter(cookie =>
          !newCookieMap.has(`${cookie.domain}\0${cookie.path}\0${cookie.name}`));

        const oldEntries = new Map();
        const oldList = oldStorage.get(suffix) ?? [];
        for (let position = 0; position < oldList.length; position++) {
          const entry = oldList[position];
          oldEntries.set(entry[0], { hasValue: entry.length >= 2, value: entry[1], position });
        }
        const newList = newStorage.get(suffix) ?? [];
        const newKeys = new Set();
        const kvUpserts = [];
        for (let position = 0; position < newList.length; position++) {
          const entry = newList[position];
          const key = entry[0];
          newKeys.add(key);
          if (entry.length < 2) continue;
          const value = entry[1];
          const prev = oldEntries.get(key);
          if (prev && prev.hasValue && prev.position === position && same(prev.value, value)) continue;
          kvUpserts.push({ key, value, position });
        }
        const kvRemovals = [];
        for (const key of oldEntries.keys()) {
          if (!newKeys.has(key)) kvRemovals.push(key);
        }
        if (cookieUpserts.length || cookieRemovals.length || kvUpserts.length || kvRemovals.length) {
          profileUpdates.push({ installationId: id, suffix, cookieUpserts, cookieRemovals, kvUpserts, kvRemovals });
        }
      }
    }
    try {
      await disk.savePrivateBatch({ removedIds: removed, profileUpdates });
    } catch (error) {
      if (error?.code === 'STORAGE_CONFLICT') {
        const affected = [...new Set([...removed, ...profileUpdates.map(item => item.installationId)])];
        disk.invalidateInstallations(affected);
        for (const id of affected) privateRecords.delete(id);
        for (const id of affected) {
          if (!records.has(id)) continue;
          try {
            const reloaded = await disk.loadInstallation(id);
            privateRecords.set(id, reloaded.private);
          } catch {
            // Next admission or read reloads and exposes any persistent storage error directly.
          }
        }
        throw fail('STORAGE_CONFLICT');
      }
      throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
    }
    privateRecords = nextPrivate;
    for (const id of removed) knownPrivateIds.delete(id);
    for (const update of profileUpdates) knownPrivateIds.add(update.installationId);
  }
  async function runtimeDefinition(item) {
    let definition;
    try { definition = await disk.definition(item.installationId, item.revision); }
    catch (error) {
      if (error.code === 'STALE_SOURCE') throw fail('STALE_SOURCE');
      throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
    }
    try {
      let normalized;
      if (object(definition) && (item.protocol === 'legado' || item.protocol === 'qysg')) {
        normalized = { protocol: item.protocol, source: definition, importedProtocol: item.protocol };
      } else {
        normalized = normalizeSourceDefinition(stringifyJSONValue(definition), item.protocol);
        require(normalized.importedProtocol === item.protocol, 'CORRUPT_STORAGE');
      }
      const rawKeyword = normalized.source?.ruleSearch?.checkKeyWord;
      item.checkKeyword = typeof rawKeyword === 'string' ? rawKeyword.split('::')[0].trim() : '';
      return normalized;
    } catch { throw fail('CORRUPT_STORAGE'); }
  }
  function assertOpen(signal) {
    guard(signal);
    if (readFailure) throw readFailure;
  }
  function dropImage(reference) {
    const item = images.get(reference);
    if (!item) return null;
    images.delete(reference);
    imageBytes = Math.max(0, imageBytes - item.body.byteLength);
    item.controller.abort();
    return item;
  }
  function evictImagesFor(neededBytes) {
    if (imageBytes + neededBytes <= MAX_IMAGE_CACHE_BYTES) return;
    const inUse = new Set([...streams].map(stream => stream.reference));
    for (const reference of [...images.keys()]) {
      if (imageBytes + neededBytes <= MAX_IMAGE_CACHE_BYTES) break;
      if (inUse.has(reference)) continue;
      dropImage(reference);
    }
    require(imageBytes + neededBytes <= MAX_IMAGE_CACHE_BYTES, 'LIMIT');
  }
  function releaseImages(id) {
    for (const [reference, item] of [...images]) {
      if (item.installationId !== id) continue;
      dropImage(reference);
    }
    for (const stream of streams) if (stream.installationId === id) stream.dispose();
  }
  function dropStartupResource(key, entry) {
    startupResources.delete(key);
    startupBytes -= entry.bytes;
  }
  function releaseStartupResources(installationId) {
    for (const [key, entry] of startupResources) {
      if (entry.installationId === installationId) dropStartupResource(key, entry);
    }
  }
  async function startupResource({ installationId, generation, signal }, kind, identity, load) {
    assertOpen(signal);
    const state = states.get(installationId);
    const isCurrent = () => states.get(installationId) === state && state.accepting &&
      state.generation === generation && !state.controller.signal.aborted;
    require(state && isCurrent(), 'STALE_SESSION');
    const key = JSON.stringify([installationId, state.revision, kind, identity]);
    const hit = startupResources.get(key);
    if (hit) {
      startupResources.delete(key);
      startupResources.set(key, hit);
      return hit.value;
    }
    const value = await load();
    assertOpen(signal);
    require(isCurrent(), 'STALE_SESSION');
    // Retain startup text only, not response bodies, headers, or parsed DOMs.
    const bytes = 2 * (key.length + Object.values(value).reduce((size, text) => size + text.length, 0));
    if (bytes > MAX_STARTUP_CACHE_BYTES) return value;
    const prior = startupResources.get(key);
    if (prior) dropStartupResource(key, prior);
    for (const [oldKey, entry] of startupResources) {
      if (startupBytes + bytes <= MAX_STARTUP_CACHE_BYTES && startupResources.size < MAX_STARTUP_CACHE_ENTRIES) break;
      dropStartupResource(oldKey, entry);
    }
    startupResources.set(key, { installationId, value, bytes });
    startupBytes += bytes;
    return value;
  }
  function retire(id) {
    const state = states.get(id);
    state?.controller.abort();
    if (state) state.accepting = false;
    web.retire(`source:${id}:`);
    releaseImages(id);
    releaseStartupResources(id);
  }
  function stage(item) {
    retire(item.installationId);
    const state = { controller: new AbortController(), accepting: false, trial: true,
      revision: item.revision, hibernated: false, waking: false, activeCalls: 0,
      generation: undefined, private: item.private === undefined ? undefined : cloneJSONValue(item.private) };
    states.set(item.installationId, state);
    return state;
  }
  function seed(id, generation, state) {
    if (state.generation === generation) return;
    require(state.generation === undefined, 'STALE_SOURCE');
    require(object(state.private), 'CORRUPT_STORAGE');
    owner.restoreProfiles(profile(id, generation), { cookies: state.private.cookies, storage: state.private.storage });
    state.generation = generation;
  }
  async function execute(item, state, signal) {
    const normalized = await runtimeDefinition(item);
    const source = stringifyJSONValue(normalized.source);
    const spec = { installationId: item.installationId, protocol: normalized.protocol,
      source, contentHash: hash(source), version: '1.0.0',
      metadata: { importedProtocol: normalized.importedProtocol, persistentSource: true, preNormalized: true },
      permissions: { storage: [] }, enabled: true };
    const prior = live(item.installationId);
    if (prior && prior.state !== 'ready') await host.uninstall(item.installationId);
    if (live(item.installationId)) {
      await host.update(item.installationId, spec, { signal });
    } else await host.install(spec, { signal });
    guard(signal);
    const current = live(item.installationId);
    require(current?.state === 'ready', 'SOURCE_FAILURE');
    if (state.generation === undefined) seed(item.installationId, current.generation, state);
    require(current.generation === state.generation, 'STALE_SOURCE');
    cleanup(item.installationId);
    item.private = { ...item.private, ...owner.snapshotProfiles(profile(item.installationId, current.generation)) };
  }
  async function release(id, generation) {
    try {
      await owner.releaseProfiles(`source:${id}:`, generation ? `source:${id}:${generation}` : '');
      await Promise.all([...streams].filter(stream => stream.installationId === id)
        .map(stream => stream.dispose()));
    }
    catch { throw fail('SOURCE_CLEANUP'); }
  }
  function cleanup(id) {
    require(!host.stats().cleanupIssues.some(issue => issue.installationId === id) &&
      host.cleanupPending(id) === 0, 'SOURCE_CLEANUP');
  }
  const ready = Promise.resolve().then(async () => {
    try {
      knownPrivateIds = (await disk?.load()) ?? new Set();
    } catch (error) {
      readFailure = fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
      throw readFailure;
    }
  });
  ready.catch(() => {});
  async function access(signal) { assertOpen(signal); await ready; assertOpen(signal); }
  function manage(signal, body) {
    return operations.run(LIBRARY_LOCK, async () => { await access(signal); return body(); });
  }
  async function ensureCatalogLoaded(signal) {
    assertOpen(signal);
    if (catalogLoaded) return;
    if (!catalogLoading) {
      catalogLoading = manage(lifetime.signal, async () => {
        if (!catalogLoaded) await refreshCatalog();
      }).finally(() => { catalogLoading = null; });
      catalogLoading.catch(() => {});
    }
    await catalogLoading;
    assertOpen(signal);
  }
  async function refreshCatalog() {
    if (!disk) {
      catalogLoaded = true;
      return;
    }
    let next;
    try { next = await disk.catalog(); }
    catch (error) { throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR'); }
    for (const [id, item] of records) {
      const current = next.get(id);
      if (current && current.enabled === item.enabled && current.revision === item.revision) continue;
      host.captureInitialization(id)?.();
      retire(id);
      await operations.run(`library:${id}`, async () => {
        if (live(id)) await host.uninstall(id);
        await release(id);
        cleanup(id);
        states.delete(id);
      });
    }
    const removed = [...new Set([...knownPrivateIds, ...privateRecords.keys()])].filter(id => !next.has(id));
    if (removed.length > 0) {
      await operations.run(STORAGE_LOCK, async () => {
        try {
          await disk.savePrivateBatch({ removedIds: removed });
        } catch (error) {
          if (error?.code === 'STORAGE_CONFLICT') throw fail('STORAGE_CONFLICT');
          throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
        }
        for (const id of removed) {
          knownPrivateIds.delete(id);
          privateRecords.delete(id);
          memoryReaderValues?.delete(id);
        }
      });
    }
    for (const id of records.keys()) if (!next.has(id)) records.delete(id);
    for (const [id, input] of next) {
      const prior = records.get(id);
      if (prior?.revision === input.revision && prior.enabled === input.enabled) {
        Object.assign(prior, input);
      } else {
        records.set(id, {
          ...input,
          private: privateRecords.get(id),
        });
      }
    }
    catalogLoaded = true;
  }
  async function hibernate(id) {
    return operations.run(`library:${id}`, async () => {
      const state = states.get(id), item = records.get(id);
      if (!state || !item || !state.accepting || state.hibernated || state.trial || state.waking ||
          state.activeCalls > 0 || state.controller.signal.aborted || lifetime.signal.aborted) return false;
      const current = live(id);
      if (current) {
        const prevGeneration = state.generation;
        try {
          if (current.state === 'failed') releaseStartupResources(id);
          await host.uninstall(id);
          if (records.get(id) !== item || states.get(id) !== state || state.controller.signal.aborted) return false;
          if (prevGeneration !== undefined) {
            item.private = { ...item.private, ...owner.snapshotProfiles(profile(id, prevGeneration)) };
            state.private = cloneJSONValue(item.private);
            await persist();
          }
          await owner.releaseProfiles(`source:${id}:`);
          cleanup(id);
        } catch (error) {
          const code = errorCode(error);
          if (records.get(id) === item && states.get(id) === state) {
            retire(id);
            state.hibernated = false;
            state.generation = undefined;
            state.errorCode = code;
          }
          if (live(id)) await host.uninstall(id);
          await release(id);
          throw fail(code);
        }
      }
      state.generation = undefined;
      state.hibernated = true;
      return true;
    });
  }
  async function teardownDisabled(id, item, state) {
    await operations.run(`library:${id}`, async () => {
      if (records.get(id) !== item || states.get(id) !== state || state.activeCalls !== 0 || item.enabled) return;
      retire(id);
      if (live(id)) await host.uninstall(id);
      await release(id);
      cleanup(id);
      states.delete(id);
    });
  }
  async function admitted(id, revision, signal, { allowDisabled = false } = {}) {
    if (!catalogLoaded) await ensureCatalogLoaded(signal);
    if (records.get(id)?.revision !== revision) {
      await manage(signal, async () => {
        if (!catalogLoaded || records.get(id)?.revision !== revision) await refreshCatalog();
      });
    }
    return operations.run(`library:${id}`, async () => {
      await access(signal);
      const item = record(id, revision);
      if (!allowDisabled) require(item.enabled, 'SOURCE_DISABLED');
      let state = states.get(id);
      if (!state) {
        item.private = await ensurePrivateLoaded(id);
        state = stage(item);
        try {
          await execute(item, state, AbortSignal.any([state.controller.signal, lifetime.signal]));
          require(records.get(id) === item && states.get(id) === state, 'STALE_SOURCE');
          await release(id, state.generation); await persist();
          require(records.get(id) === item && states.get(id) === state && !state.controller.signal.aborted, 'STALE_SOURCE');
          state.trial = false; state.accepting = true; state.hibernated = false; state.waking = false;
        } catch (error) {
          retire(id); state.trial = false; const code = errorCode(error);
          state.errorCode = ['INVALID_REQUEST', 'UNSUPPORTED_PROTOCOL'].includes(code) ? 'CORRUPT_STORAGE' : code;
          if (live(id)) await host.uninstall(id); await release(id); throw fail(state.errorCode);
        }
      } else if (state.hibernated) {
        require(state.accepting && !state.controller.signal.aborted, state.errorCode ?? 'STALE_SOURCE');
        item.private = await ensurePrivateLoaded(id); state.waking = true; state.generation = undefined; state.private = cloneJSONValue(item.private);
        try {
          await execute(item, state, AbortSignal.any([state.controller.signal, lifetime.signal]));
          require(records.get(id) === item && states.get(id) === state && !state.controller.signal.aborted, 'STALE_SOURCE');
          await owner.releaseProfiles(`source:${id}:`, `source:${id}:${state.generation}`); await persist();
          require(records.get(id) === item && states.get(id) === state && !state.controller.signal.aborted, 'STALE_SOURCE');
          state.waking = false; state.hibernated = false;
        } catch (error) {
          retire(id); state.waking = false; state.hibernated = false; const code = errorCode(error);
          state.errorCode = ['INVALID_REQUEST', 'UNSUPPORTED_PROTOCOL'].includes(code) ? 'CORRUPT_STORAGE' : code;
          if (live(id)) await host.uninstall(id); await release(id); throw fail(state.errorCode);
        }
      }
      const current = live(id);
      require(state?.accepting && !state.hibernated && current?.state === 'ready' && state.generation === current.generation, state?.errorCode ?? 'STALE_SOURCE');
      state.activeCalls += 1;
      let released = false;
      const releaseCall = async () => {
        if (released) return; released = true; state.activeCalls = Math.max(0, state.activeCalls - 1);
        if (state.activeCalls === 0 && !lifetime.signal.aborted) {
          if (!item.enabled) await teardownDisabled(id, item, state);
          else if (state.accepting) await hibernate(id);
        }
      };
      return { item, state, generation: current.generation, releaseCall, signal: AbortSignal.any([state.controller.signal, lifetime.signal]) };
    });
  }
  async function invoke(params, signal, admittedCall = undefined) {
    const ownsCall = admittedCall === undefined;
    const call = admittedCall ?? await admitted(params.installationId, params.revision, signal);
    try {
      const { item, state, generation, signal: active } = call;
      const value = await host.invoke({ installationId: item.installationId, generation,
        siteId: 'source', operation: params.action, payload: params.payload,
        ...(params.callId !== undefined ? { callId: params.callId } : {}) }, { signal: active });
      guard(active);
      require(records.get(item.installationId) === item && states.get(item.installationId) === state &&
        state.accepting && live(item.installationId)?.generation === generation, 'STALE_SOURCE');
      return value ?? null;
    } finally { if (ownsCall) await call.releaseCall(); }
  }
  const methods = {
    'library.exportCookies': (_params, signal) => manage(signal, async () => {
      await refreshCatalog();
      const items = [];
      const emit = (id, sourceUrl, privateState) => {
        for (const [profileSuffix, entries] of privateState?.cookies ?? []) {
          if (typeof profileSuffix !== 'string' || !Array.isArray(entries) || entries.length === 0) continue;
          const cookies = [];
          for (const entry of entries) {
            const cookie = Array.isArray(entry) ? entry[1] : null;
            if (!object(cookie) || typeof cookie.name !== 'string' || typeof cookie.value !== 'string' ||
                typeof cookie.domain !== 'string' || typeof cookie.path !== 'string') continue;
            cookies.push({
              name: cookie.name,
              value: cookie.value,
              domain: cookie.domain,
              path: cookie.path,
              hostOnly: Boolean(cookie.hostOnly),
              secure: Boolean(cookie.secure),
              httpOnly: Boolean(cookie.httpOnly),
              sameSite: cookie.sameSite ?? null,
              expires: cookie.expires ?? null,
              sequence: Number.isSafeInteger(cookie.sequence) && cookie.sequence >= 0 ? cookie.sequence : 0,
            });
          }
          if (cookies.length > 0) items.push({ installationId: id, sourceUrl, profileSuffix, cookies });
        }
      };
      for (const [id, item] of records) {
        const privateState = knownPrivateIds.has(id) || privateRecords.has(id)
          ? await ensurePrivateLoaded(id)
          : item.private;
        emit(id, typeof item.sourceUrl === 'string' ? item.sourceUrl : '', privateState);
      }
      return { items };
    }),
    'library.replaceCookies': (params, signal) => manage(signal, async () => {
      await refreshCatalog();
      const byUrl = new Map();
      for (const item of records.values()) if (typeof item.sourceUrl === 'string' && item.sourceUrl.length > 0) byUrl.set(item.sourceUrl, item);
      const grouped = new Map();
      let nextSeq = 1, skipped = 0, accepted = 0;
      const cookieEntries = (targetId, suffix) => {
        let suffixes = grouped.get(targetId); if (!suffixes) grouped.set(targetId, suffixes = new Map());
        let map = suffixes.get(suffix); if (!map) suffixes.set(suffix, map = new Map());
        return map;
      };
      for (const entry of params.items) {
        if (!object(entry) || !Array.isArray(entry.cookies)) { skipped++; continue; }
        const target = typeof entry.installationId === 'string' && records.has(entry.installationId)
          ? records.get(entry.installationId) : typeof entry.sourceUrl === 'string' ? byUrl.get(entry.sourceUrl.trim()) : undefined;
        if (!target) { skipped++; continue; }
        const suffix = typeof entry.profileSuffix === 'string' && entry.profileSuffix.length > 0 &&
          !entry.profileSuffix.includes(':') && !/[\u0000-\u001f\u007f]/.test(entry.profileSuffix) ? entry.profileSuffix : 'http';
        let defaultDomain = ''; try { defaultDomain = new URL(target.sourceUrl).hostname.toLowerCase(); } catch {}
        let entries = entry.cookies.length === 0 ? cookieEntries(target.installationId, suffix) : undefined;
        for (const raw of entry.cookies) {
          if (!object(raw)) { skipped++; continue; }
          const [cookie] = parseCookieHeader(`${typeof raw.name === 'string' ? raw.name.trim() : ''}=${typeof raw.value === 'string' ? raw.value : ''}`);
          if (!cookie) { skipped++; continue; }
          const { name, value } = cookie;
          const domain = (typeof raw.domain === 'string' ? raw.domain.trim().replace(/^\./, '').toLowerCase() : '') || defaultDomain;
          if (!domain || /[\u0000-\u001f\u007f/;:\s]/.test(domain)) { skipped++; continue; }
          const path = typeof raw.path === 'string' && raw.path.startsWith('/') && !/[\u0000-\u001f\u007f;]/.test(raw.path) ? raw.path : '/';
          const hostOnly = typeof raw.hostOnly === 'boolean' ? raw.hostOnly : true;
          const secure = typeof raw.secure === 'boolean' ? raw.secure : false;
          const httpOnly = typeof raw.httpOnly === 'boolean' ? raw.httpOnly : false;
          const normalizedSameSite = typeof raw.sameSite === 'string' ? raw.sameSite.trim().toLowerCase() : '';
          const sameSite = ['lax', 'strict', 'none'].includes(normalizedSameSite) ? normalizedSameSite : null;
          const expires = typeof raw.expires === 'number' && Number.isSafeInteger(raw.expires) ? raw.expires : null;
          const sequence = typeof raw.sequence === 'number' && Number.isSafeInteger(raw.sequence) && raw.sequence >= 0 ? raw.sequence : nextSeq++;
          if (sequence >= nextSeq) nextSeq = sequence + 1;
          entries ??= cookieEntries(target.installationId, suffix);
          entries.set(`${domain}\0${path}\0${name}`, { name, value, domain, path, hostOnly, secure, httpOnly, sameSite, expires, sequence });
        }
        if (entries) accepted++;
      }
      const explicitEmpty = params.items.length === 0;
      if (!explicitEmpty && accepted === 0) return { applied: 0, cleared: 0, unchanged: 0, skipped, mode: 'rejected' };
      const validTargets = new Set(grouped.keys());
      const fullReplacement = explicitEmpty || skipped === 0;
      const targets = fullReplacement ? new Set([...records.keys(), ...knownPrivateIds, ...privateRecords.keys()]) : validTargets;
      const nextRecords = new Map();
      let applied = 0, cleared = 0, unchanged = 0;
      for (const id of targets) {
        const item = records.get(id); if (!item) continue;
        const before = await ensurePrivateLoaded(id);
        const storage = cloneJSONValue(before?.storage ?? []);
        const oldCookies = new Map(before?.cookies ?? []), incoming = grouped.get(id);
        const suffixes = new Set([...oldCookies.keys(), ...(incoming?.keys() ?? [])]);
        const cookies = [...suffixes].map(suffix => {
          const old = oldCookies.get(suffix) ?? [];
          const next = incoming?.has(suffix) ? [...incoming.get(suffix)] : (fullReplacement ? [] : old);
          if (same(old, next)) { if (!explicitEmpty) unchanged++; } else if (next.length) applied++; else cleared++;
          return [suffix, next];
        });
        nextRecords.set(id, { ...item, private: { cookies, storage } });
      }
      if (nextRecords.size) {
        await persist(nextRecords, [], privateRecords);
        for (const [id, nextItem] of nextRecords) {
          const item = records.get(id); if (!item) continue;
          item.private = nextItem.private;
          const state = states.get(id);
          if (state?.private !== undefined) state.private = cloneJSONValue(item.private);
          if (state?.generation !== undefined && (state.accepting || state.trial)) owner.restoreProfiles(profile(id, state.generation), item.private);
        }
      }
      const mode = explicitEmpty ? 'cleared' : skipped ? 'partial' : 'replaced';
      return { applied, cleared, unchanged, skipped, mode };
    }),
    async 'library.probe'(params, signal) {
      const call = await admitted(params.installationId, params.revision, signal, { allowDisabled: true });
      const probeSignal = signal ? AbortSignal.any([signal, call.signal]) : call.signal;
      const probeCall = { ...call, signal: probeSignal };
      try {
        let checkKeyword = call.item.checkKeyword;
        if (checkKeyword === undefined) {
          if (disk) {
            try {
              checkKeyword = await disk.checkKeyword(call.item.installationId, call.item.revision);
              call.item.checkKeyword = checkKeyword;
            } catch (error) {
              if (error?.code === 'STALE_SOURCE') throw fail('STALE_SOURCE');
              throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
            }
          } else {
            checkKeyword = '';
          }
        }
        return await runNovelSourceProbe({
          invoke: (action, payload, activeSignal) => invoke({
            installationId: params.installationId, revision: params.revision, action, payload,
            ...(params.callId !== undefined ? { callId: params.callId } : {}),
          }, activeSignal, probeCall),
          actions: params.actions, checkKeyword, signal: probeSignal, debug,
        });
      } finally { await call.releaseCall(); }
    },
    'library.invoke': invoke,
    async 'library.image'(params, signal) {
      const call = await admitted(params.installationId, params.revision, signal);
      try {
        const value = await invoke({ ...params, action: 'image',
          payload: { url: params.url, bookUrl: params.bookUrl, kind: params.kind } }, call.signal, call);
        let body = value?.body;
        if (typeof body === 'string') {
          require(body.length <= MAX_IMAGE_BASE64_LENGTH, 'LIMIT');
          let base64;
          if (body.startsWith('data:')) {
            const comma = body.indexOf(',');
            require(comma > 0 && comma <= 128 && /^data:image\/[A-Za-z0-9.+-]+;base64$/.test(body.slice(0, comma)), 'INVALID_RESPONSE');
            base64 = body.slice(comma + 1);
          } else {
            base64 = body;
          }
          base64 = base64.replace(/\s+/g, '');
          require(base64.length > 0, 'INVALID_RESPONSE');
          require(base64.length <= MAX_IMAGE_BASE64_LENGTH, 'LIMIT');
          body = Buffer.from(base64, 'base64');
        }
        require(body instanceof Uint8Array && body.byteLength > 0, 'INVALID_RESPONSE');
        require(body.byteLength <= MAX_IMAGE_BYTES, 'LIMIT');
        const bytes = Buffer.isBuffer(body) ? body : Buffer.from(body);
        const type = imageContentType(bytes);
        require(type, 'INVALID_RESPONSE');
        guard(call.signal);
        evictImagesFor(bytes.byteLength);
        const reference = `/v1/source/images/${randomUUID()}`;
        images.set(reference, { installationId: params.installationId,
          state: call.state, body: bytes, type, controller: new AbortController() });
        imageBytes += bytes.byteLength;
        return { reference };
      } finally { await call.releaseCall(); }
    },
    async 'library.releaseImage'(params) {
      dropImage(params.reference);
      await Promise.all([...streams].filter(stream => stream.reference === params.reference)
        .map(stream => stream.dispose()));
      return { released: true };
    },
  };
  return {
    ready,
    startupResource,
    settingsChanged: (_change, signal = lifetime.signal) => manage(signal, refreshCatalog),
    methods,
    async readerValues(name, input, context) {
      const { installationId: id, generation, protocol, requestId } = context.scope;
      const state = states.get(id);
      require(protocol === 'legado' && state && input.profile === profile(id, generation) + 'reader', 'PERMISSION_DENIED');
      require(state.generation === generation && (state.trial || state.accepting), 'STALE_SOURCE');
      const signal = AbortSignal.any([context.signal, state.controller.signal, lifetime.signal]);
      assertOpen(signal);
      const reading = name === 'reader.values.read';
      if (!reading) require(state.accepting && !state.trial && requestId > 0, 'PERMISSION_DENIED');
      if (disk) {
        try {
          if (reading) return await disk.readReader(id);
          return await operations.run(STORAGE_LOCK, async () => {
            const nextRevision = await disk.applyReader(id, input);
            knownPrivateIds.add(id);
            return nextRevision;
          });
        }
        catch (error) {
          throw new ScriptHostError(error?.code === 'CANCELLED' ? 'CANCELLED'
            : error?.code === 'STORAGE_CONFLICT' ? 'STORAGE_CONFLICT'
            : isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
        }
      }
      // Data-root-free modules keep only this session's values.
      const current = memoryReaderValues.get(id) ?? { revision: 0, values: new Map() };
      if (reading) return { revision: current.revision, entries: [...current.values],
        ...(current.variable === undefined ? {} : { variable: current.variable }) };
      require(input.revision === current.revision && Number.isSafeInteger(current.revision + 1), 'STORAGE_ERROR');
      for (const [key, value] of input.entries) current.values.set(key, value);
      if (input.variable !== undefined) current.variable = input.variable;
      memoryReaderValues.set(id, current);
      return ++current.revision;
    },
    readStorage({ profile: name, key }) {
      const match = /^source:([^:]+):[1-9][0-9]*:([\s\S]*)$/.exec(name);
      require(match && disk, 'STORAGE_ERROR');
      try { return disk.privateValue(match[1], match[2], key); }
      catch (error) { throw new ScriptHostError(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR'); }
    },
    prepareCapability(_name, input, context) {
      const id = context.scope?.installationId, state = states.get(id);
      if (!state) return;
      const generation = context.scope.generation;
      require(!context.signal?.aborted && !lifetime.signal.aborted, 'CANCELLED');
      require(state.trial || state.accepting, 'STALE_SOURCE');
      if (state.generation === undefined && (state.trial || state.waking)) seed(id, generation, state);
      require(state.generation === generation, 'STALE_SOURCE');
      const allowedPrefix = profile(id, generation);
      if (input.profile !== undefined) {
        require(typeof input.profile === 'string' && input.profile.startsWith(allowedPrefix), 'PERMISSION_DENIED');
      }
      if (input.cookieProfile !== undefined) {
        require(typeof input.cookieProfile === 'string' && input.cookieProfile.startsWith(allowedPrefix), 'PERMISSION_DENIED');
      }
    },
    async profileChanged(prefix) {
      const match = /^source:([^:]+):([1-9][0-9]*):$/.exec(prefix);
      if (!match || !states.has(match[1])) return;
      const state = states.get(match[1]);
      require(state.generation === Number(match[2]) && (state.trial || state.accepting) &&
        !lifetime.signal.aborted, 'STALE_SOURCE');
      if (state.trial) return;
      await operations.run(STORAGE_LOCK, async () => {
        require(states.get(match[1]) === state && state.accepting && !lifetime.signal.aborted, 'STALE_SOURCE');
        const item = record(match[1]);
        const currentPrivate = await ensurePrivateLoaded(match[1]);
        const nextItem = { ...item, private: { ...currentPrivate, ...owner.snapshotProfiles(prefix) } };
        const next = new Map(records).set(item.installationId, nextItem);
        await persistPrivate(next, [], privateRecords);
        // Keep admitted calls' record identity stable during private writes.
        item.private = nextItem.private;
      });
    },
    async image(reference, { signal } = {}) {
      assertOpen(signal);
      const item = images.get(reference);
      require(item, 'SOURCE_NOT_FOUND');
      const state = states.get(item.installationId);
      require(state === item.state && state.accepting && !state.controller.signal.aborted, 'STALE_SOURCE');
      images.delete(reference);
      images.set(reference, item);
      const body = Readable.from([item.body]);
      const active = signal ? AbortSignal.any([lifetime.signal, signal, item.controller.signal])
        : AbortSignal.any([lifetime.signal, item.controller.signal]);
      let disposal;
      const stream = { installationId: item.installationId, reference,
        dispose: () => disposal ??= (async () => {
          active.removeEventListener('abort', abort);
          const finished = body.closed ? Promise.resolve()
            : new Promise(resolve => body.once('close', resolve));
          body.destroy();
          await finished;
          streams.delete(stream);
        })() };
      const abort = () => { void stream.dispose(); };
      streams.add(stream);
      active.addEventListener('abort', abort, { once: true });
      if (active.aborted) { await stream.dispose(); throw fail('CANCELLED'); }
      return { status: 200, headers: { 'content-type': item.type, 'content-length': item.body.length,
        'cache-control': 'no-store' }, body, dispose: stream.dispose };
    },
    diagnostics() {
      return {
        records: records.size,
        activeStates: states.size,
        hibernatedStates: [...states.values()].filter(s => s.hibernated).length,
        cachedImages: images.size,
        cachedImageBytes: imageBytes,
        cachedStartupResources: startupResources.size,
        cachedStartupBytes: startupBytes,
        activeImageStreams: streams.size,
      };
    },
    retireAll() { for (const id of states.keys()) retire(id); },
    clearMemoryCache() {
      const inUse = new Set([...streams].map(stream => stream.reference));
      let clearedImages = 0, freedBytes = 0;
      for (const [reference, item] of [...images]) {
        if (inUse.has(reference)) continue;
        freedBytes += item.body.byteLength;
        dropImage(reference);
        clearedImages++;
      }
      freedBytes += startupBytes;
      startupResources.clear(); startupBytes = 0;
      return { clearedImages, freedBytes, remainingImages: images.size };
    },
    async close() {
      await Promise.allSettled([ready]);
      await operations.drain();
      await Promise.allSettled([...streams].map(stream => stream.dispose()));
      const results = await Promise.allSettled([...states.keys()].map(id => release(id)));
      await disk?.close();
      memoryReaderValues?.clear();
      states.clear(); images.clear(); imageBytes = 0;
      startupResources.clear(); startupBytes = 0;
      records.clear(); privateRecords.clear(); knownPrivateIds.clear();
      catalogLoaded = false; catalogLoading = null;
      require(results.every(result => result.status === 'fulfilled'), 'SOURCE_CLEANUP');
    },
  };
}

function imageContentType(bytes) {
  if (bytes.length >= 8 && bytes.subarray(0, 8).equals(PNG_MAGIC)) return 'image/png';
  if (bytes[0] === 255 && bytes[1] === 216 && bytes[2] === 255) return 'image/jpeg';
  if (/^GIF8[79]a$/.test(bytes.subarray(0, 6).toString('ascii'))) return 'image/gif';
  if (bytes.subarray(0, 4).toString('ascii') === 'RIFF' &&
      bytes.subarray(8, 12).toString('ascii') === 'WEBP') return 'image/webp';
  if (bytes.subarray(4, 8).toString('ascii') === 'ftyp' &&
      /avif|avis/.test(bytes.subarray(8, 32).toString('ascii'))) return 'image/avif';
  if (bytes.subarray(0, 2).toString('ascii') === 'BM') return 'image/bmp';
  return '';
}
