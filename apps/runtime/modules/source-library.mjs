import { randomUUID, createHash } from 'node:crypto';
import { Readable } from 'node:stream';
import { ScriptHostError } from '@meowfilm/script-host';
import { normalizeSourceDefinition } from '@meowfilm/source-runtime';
import { stringifyJSONValue, cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { parseCookieHeader } from '@meowfilm/runtime-bridge/cookies';
import { InstallationOperations } from './source-candidates.mjs';
import { SourceStorage } from './storage/source-storage.mjs';

const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const emptyPrivate = () => ({ cookies: [], storage: [] });
const profile = (id, generation) => `source:${id}:${generation}:`;
const hash = value => createHash('sha256').update(value).digest('hex');
const MAX_IDLE_ENGINES = 16;
const LIBRARY_LOCK = Symbol('library');
const STORAGE_LOCK = Symbol('library:storage');
const EVICTION_LOCK = Symbol('library:eviction');
const PNG_MAGIC = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const isCorruptStorage = error => ['STORAGE_CORRUPT', 'STORAGE_SCHEMA', 'CORRUPT_STORAGE'].includes(error?.code);

/** Lazy shared native source definitions, sessions, and runtime-owned private state. */
export function createSourceLibrary({ dataRoot, openDatabase, host, owner, web,
  fail, errorCode, guard, lifetime }) {
  if (dataRoot !== undefined && typeof openDatabase !== 'function') throw new TypeError('openDatabase must be a function');
  const disk = dataRoot === undefined ? null : new SourceStorage(dataRoot, openDatabase);
  const records = new Map(), states = new Map(), images = new Map(), streams = new Set();
  const operations = new InstallationOperations();
  const memoryReaderValues = disk ? null : new Map();
  let privateRecords = new Map();
  let usageClock = 0, pendingWakeSlots = 0;
  let readFailure, imageBytes = 0;

  const require = (value, code = 'INVALID_REQUEST') => { if (!value) throw fail(code); };
  const live = id => host.list().find(item => item.installationId === id);
  function record(id, revision) {
    const item = records.get(id);
    require(item, 'SOURCE_NOT_FOUND');
    if (revision !== undefined) require(item.revision === revision, 'STALE_SOURCE');
    return item;
  }
  function persist(next = records, removed = [], basePrivate = undefined) {
    return operations.run(STORAGE_LOCK, () => persistPrivate(next, removed, basePrivate ?? privateRecords));
  }
  async function persistPrivate(next, removed, basePrivate) {
    if (readFailure) throw readFailure;
    if (!disk) return;
    const nextPrivate = new Map(basePrivate);
    {
      for (const id of removed) nextPrivate.delete(id);
      for (const item of next.values()) nextPrivate.set(item.installationId, item.private);
    }
    try {
      for (const id of removed) await disk.removeInstallationState(id);
      for (const id of nextPrivate.keys()) {
        const before = privateRecords.get(id), after = nextPrivate.get(id);
        if (same(before, after)) continue;
        const oldCookies = new Map(before?.cookies ?? []), newCookies = new Map(after.cookies ?? []);
        const oldStorage = new Map(before?.storage ?? []), newStorage = new Map(after.storage ?? []);
        for (const suffix of new Set([...oldCookies.keys(), ...newCookies.keys(), ...oldStorage.keys(), ...newStorage.keys()])) {
          const a = new Map(oldCookies.get(suffix) ?? []), b = new Map(newCookies.get(suffix) ?? []);
          await disk.savePrivateProfile({ installationId: id, suffix,
            cookieUpserts: [...b.values()].filter(cookie => !same(a.get(`${cookie.domain}\0${cookie.path}\0${cookie.name}`), cookie)),
            cookieRemovals: [...a.values()].filter(cookie => !b.has(`${cookie.domain}\0${cookie.path}\0${cookie.name}`)),
            kvUpserts: (newStorage.get(suffix) ?? []).map((entry, position) => ({ entry, position }))
              .filter(({ entry }) => entry.length >= 2)
              .map(({ entry: [key, value], position }) => ({ key, value, position })),
            kvRemovals: (oldStorage.get(suffix) ?? []).map(([key]) => key).filter(key => !new Map(newStorage.get(suffix) ?? []).has(key)),
          });
        }
      }
    }
    catch (error) {
      if (error.code === 'STORAGE_CONFLICT') readFailure = fail('STORAGE_ERROR');
      throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
    }
    privateRecords = nextPrivate;
  }
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  async function runtimeDefinition(item) {
    let definition;
    try { definition = await disk.definition(item.installationId, item.revision); }
    catch (error) {
      if (error.code === 'STALE_SOURCE') throw fail('STALE_SOURCE');
      throw fail(isCorruptStorage(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
    }
    try {
      const normalized = normalizeSourceDefinition(stringifyJSONValue(definition), item.protocol);
      require(normalized.importedProtocol === item.protocol, 'CORRUPT_STORAGE');
      if (object(definition)) normalized.source = definition;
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
  function releaseImages(id) {
    for (const [reference, item] of [...images]) {
      if (item.installationId !== id) continue;
      dropImage(reference);
    }
    for (const stream of streams) if (stream.installationId === id) stream.dispose();
  }
  function retire(id) {
    const state = states.get(id);
    state?.controller.abort();
    if (state) state.accepting = false;
    web.retire(`source:${id}:`);
    releaseImages(id);
  }
  function stage(item) {
    retire(item.installationId);
    const state = { controller: new AbortController(), accepting: false, trial: true,
      revision: item.revision, hibernated: false, waking: false, activeCalls: 0, lastUsedAt: ++usageClock,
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
      metadata: { importedProtocol: normalized.importedProtocol, persistentSource: true },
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
      const saved = await disk?.load();
      for (const [id, item] of saved ?? []) privateRecords.set(id, item.private);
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
  async function refreshCatalog() {
    if (!disk) return;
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
    const removed = [...privateRecords.keys()].filter(id => !next.has(id));
    for (const id of removed) {
      await operations.run(STORAGE_LOCK, () => disk.removeInstallationState(id));
      privateRecords.delete(id);
      memoryReaderValues?.delete(id);
    }
    for (const id of records.keys()) if (!next.has(id)) records.delete(id);
    for (const [id, input] of next) {
      const prior = records.get(id);
      if (prior?.revision === input.revision && prior.enabled === input.enabled) {
        Object.assign(prior, input);
      } else records.set(id, { ...input, private: privateRecords.get(id) ?? emptyPrivate() });
    }
  }
  async function hibernate(id) {
    return operations.run(`library:${id}`, async () => {
      const state = states.get(id), item = records.get(id);
      if (!state || !item || !state.accepting || state.hibernated || state.trial || state.waking ||
          state.activeCalls > 0 || state.controller.signal.aborted || lifetime.signal.aborted) return false;
      const current = live(id);
      if (current) {
        if (current.resources.invocations > 0 || current.resources.networkRequests > 0 ||
            current.resources.pendingAdapterTasks > 0) return false;
        const prevGeneration = state.generation;
        try {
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
  async function evictIdleEnginesUnlocked(excludeId = '', limit = MAX_IDLE_ENGINES) {
    const idle = () => [...states.entries()].filter(([id, s]) => id !== excludeId && s.accepting &&
      !s.hibernated && !s.trial && !s.waking && s.activeCalls === 0 && !s.controller.signal.aborted);
    const candidates = idle();
    if (candidates.length <= limit) return;
    candidates.sort((a, b) => a[1].lastUsedAt - b[1].lastUsedAt);
    for (const [victimId] of candidates) {
      if (idle().length <= limit) break;
      await hibernate(victimId);
    }
  }
  function evictIdleEngines(excludeId = '', targetMax = MAX_IDLE_ENGINES) {
    if (lifetime.signal.aborted) return Promise.resolve();
    return operations.run(EVICTION_LOCK, () =>
      evictIdleEnginesUnlocked(excludeId, Math.max(0, targetMax - pendingWakeSlots)));
  }
  async function admitted(id, revision, signal) {
    await manage(signal, refreshCatalog);
    let reservedWakeSlot = false;
    await operations.run(EVICTION_LOCK, async () => {
      if (lifetime.signal.aborted) return;
      const existing = states.get(id);
      if (existing && !existing.hibernated) return;
      reservedWakeSlot = true;
      pendingWakeSlots += 1;
      try {
        await evictIdleEnginesUnlocked(id, Math.max(0, MAX_IDLE_ENGINES - pendingWakeSlots));
      } catch (error) {
        pendingWakeSlots = Math.max(0, pendingWakeSlots - 1);
        reservedWakeSlot = false;
        throw error;
      }
    });
    try {
      return await operations.run(`library:${id}`, async () => {
        await access(signal);
        const item = record(id, revision);
        require(item.enabled, 'SOURCE_DISABLED');
        let state = states.get(id);
        if (!state) {
          state = stage(item);
          try {
            await operations.run(STORAGE_LOCK, () => disk?.ensureReader(id));
            await execute(item, state, AbortSignal.any([state.controller.signal, lifetime.signal]));
            require(records.get(id) === item && states.get(id) === state, 'STALE_SOURCE');
            await release(id, state.generation);
            await persist();
            require(records.get(id) === item && states.get(id) === state && !state.controller.signal.aborted, 'STALE_SOURCE');
            state.trial = false;
            state.accepting = true;
            state.hibernated = false;
            state.waking = false;
          } catch (error) {
            retire(id);
            state.trial = false;
            const code = errorCode(error);
            state.errorCode = ['INVALID_REQUEST', 'INVALID_RESPONSE', 'UNSUPPORTED_PROTOCOL', 'UNSUPPORTED_RULE', 'SOURCE_FAILURE'].includes(code)
              ? 'CORRUPT_STORAGE' : code;
            if (live(id)) await host.uninstall(id);
            await release(id);
            throw fail(state.errorCode);
          }
        } else if (state.hibernated) {
          require(state.accepting && !state.controller.signal.aborted, state.errorCode ?? 'STALE_SOURCE');
          state.waking = true;
          state.generation = undefined;
          state.private = item.private === undefined ? emptyPrivate() : cloneJSONValue(item.private);
          try {
            await execute(item, state, AbortSignal.any([state.controller.signal, lifetime.signal]));
            require(records.get(id) === item && states.get(id) === state && !state.controller.signal.aborted, 'STALE_SOURCE');
            await owner.releaseProfiles(`source:${id}:`, `source:${id}:${state.generation}`);
            await persist();
            require(records.get(id) === item && states.get(id) === state && !state.controller.signal.aborted, 'STALE_SOURCE');
            state.waking = false;
            state.hibernated = false;
          } catch (error) {
            retire(id);
            state.waking = false;
            state.hibernated = false;
            const code = errorCode(error);
            state.errorCode = ['INVALID_REQUEST', 'INVALID_RESPONSE', 'UNSUPPORTED_PROTOCOL', 'UNSUPPORTED_RULE', 'SOURCE_FAILURE'].includes(code)
              ? 'CORRUPT_STORAGE' : code;
            if (live(id)) await host.uninstall(id);
            await release(id);
            throw fail(state.errorCode);
          }
        }
        const current = live(id);
        require(state?.accepting && !state.hibernated && current?.state === 'ready' &&
          state.generation === current.generation, state?.errorCode ?? 'STALE_SOURCE');
        state.activeCalls += 1;
        state.lastUsedAt = ++usageClock;
        let released = false;
        const releaseCall = async () => {
          if (released) return;
          released = true;
          state.activeCalls = Math.max(0, state.activeCalls - 1);
          state.lastUsedAt = ++usageClock;
          if (!lifetime.signal.aborted) await evictIdleEngines('', MAX_IDLE_ENGINES);
        };
        return { item, state, generation: current.generation, releaseCall,
          signal: AbortSignal.any([state.controller.signal, lifetime.signal]) };
      });
    } finally {
      if (reservedWakeSlot) {
        await operations.run(EVICTION_LOCK, async () => {
          pendingWakeSlots = Math.max(0, pendingWakeSlots - 1);
          if (!lifetime.signal.aborted) {
            await evictIdleEnginesUnlocked('', Math.max(0, MAX_IDLE_ENGINES - pendingWakeSlots));
          }
        });
      }
    }
  }
  async function invoke(params, signal, admittedCall = undefined) {
    const ownsCall = admittedCall === undefined;
    const call = admittedCall ?? await admitted(params.installationId, params.revision, signal);
    try {
      const { item, state, generation, signal: active } = call;
      const value = await host.invoke({ installationId: item.installationId, generation,
        siteId: 'source', operation: params.action, payload: params.payload }, { signal: active });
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
        emit(id, typeof item.sourceUrl === 'string' ? item.sourceUrl : '', item.private);
      }
      return { items };
    }),
    'library.replaceCookies': (params, signal) => manage(signal, async () => {
      await refreshCatalog();
      const byUrl = new Map();
      for (const item of records.values()) {
        if (typeof item.sourceUrl === 'string' && item.sourceUrl.length > 0) byUrl.set(item.sourceUrl, item);
      }
      const grouped = new Map();
      let nextSeq = 1, applied = 0;
      const addCookie = (targetId, suffix, cookie) => {
        let suffixes = grouped.get(targetId);
        if (!suffixes) grouped.set(targetId, suffixes = new Map());
        let map = suffixes.get(suffix);
        if (!map) suffixes.set(suffix, map = new Map());
        map.set(`${cookie.domain}\0${cookie.path}\0${cookie.name}`, cookie);
        applied++;
      };
      for (const entry of params.items) {
        if (!object(entry) || !Array.isArray(entry.cookies)) continue;
        const target = typeof entry.installationId === 'string' && records.has(entry.installationId)
          ? records.get(entry.installationId)
          : typeof entry.sourceUrl === 'string' ? byUrl.get(entry.sourceUrl.trim()) : undefined;
        if (!target) continue;
        const suffix = typeof entry.profileSuffix === 'string' && entry.profileSuffix.length > 0 &&
          !entry.profileSuffix.includes(':') && !/[\u0000-\u001f\u007f]/.test(entry.profileSuffix)
          ? entry.profileSuffix : 'http';
        let defaultDomain = '';
        try {
          defaultDomain = new URL(target.sourceUrl).hostname.toLowerCase();
        } catch { /* Source URL may be a non-HTTP QYSG origin. */ }
        for (const raw of entry.cookies) {
          if (!object(raw)) continue;
          const [cookie] = parseCookieHeader(`${typeof raw.name === 'string' ? raw.name.trim() : ''}=${typeof raw.value === 'string' ? raw.value : ''}`);
          if (!cookie) continue;
          const { name, value } = cookie;
          const domain = (typeof raw.domain === 'string' ? raw.domain.trim().replace(/^\./, '').toLowerCase() : '') ||
            defaultDomain;
          if (!domain || /[\u0000-\u001f\u007f/;:\s]/.test(domain)) continue;
          const path = typeof raw.path === 'string' && raw.path.startsWith('/') &&
            !/[\u0000-\u001f\u007f;]/.test(raw.path) ? raw.path : '/';
          const hostOnly = typeof raw.hostOnly === 'boolean' ? raw.hostOnly : true;
          const secure = typeof raw.secure === 'boolean' ? raw.secure : false;
          const httpOnly = typeof raw.httpOnly === 'boolean' ? raw.httpOnly : false;
          const normalizedSameSite = typeof raw.sameSite === 'string' ? raw.sameSite.trim().toLowerCase() : '';
          const sameSite = ['lax', 'strict', 'none'].includes(normalizedSameSite) ? normalizedSameSite : null;
          const expires = typeof raw.expires === 'number' && Number.isSafeInteger(raw.expires) ? raw.expires : null;
          const sequence = typeof raw.sequence === 'number' && Number.isSafeInteger(raw.sequence) && raw.sequence >= 0
            ? raw.sequence : nextSeq++;
          if (sequence >= nextSeq) nextSeq = sequence + 1;
          addCookie(target.installationId, suffix, {
            name, value, domain, path, hostOnly, secure, httpOnly, sameSite, expires, sequence,
          });
        }
      }
      const mergePrivate = (id, prevPrivate) => {
        const storage = cloneJSONValue(prevPrivate?.storage ?? []);
        const suffixes = grouped.get(id);
        const allSuffixes = new Set([
          ...storage.map(([suffix]) => suffix),
          ...(suffixes ? suffixes.keys() : []),
        ]);
        const cookies = [...allSuffixes].map(suffix => [suffix, [...(suffixes?.get(suffix) ?? [])]]);
        const storageMap = new Map(storage);
        const nextStorage = [...allSuffixes].map(suffix => [suffix, storageMap.get(suffix) ?? []]);
        return { cookies, storage: nextStorage };
      };
      const nextRecords = new Map();
      for (const [id, item] of records) {
        nextRecords.set(id, { ...item, private: mergePrivate(id, item.private) });
      }
      const basePrivate = new Map();
      await persist(nextRecords, [], basePrivate);
      for (const [id, item] of records) {
        item.private = nextRecords.get(id).private;
        const state = states.get(id);
        if (!state) continue;
        if (state.private !== undefined) state.private = cloneJSONValue(item.private);
        if (state.generation !== undefined && (state.accepting || state.trial)) {
          owner.restoreProfiles(profile(id, state.generation), item.private);
        }
      }
      return { applied };
    }),
    'library.invoke': invoke,
    async 'library.image'(params, signal) {
      const call = await admitted(params.installationId, params.revision, signal);
      try {
        const value = await invoke({ ...params, action: 'image',
          payload: { url: params.url, bookUrl: params.bookUrl, kind: params.kind } }, call.signal, call);
        let body = value?.body;
        if (typeof body === 'string') {
          const data = /^data:(image\/[A-Za-z0-9.+-]+);base64,([\s\S]*)$/.exec(body);
          if (data) body = Buffer.from(data[2], 'base64');
          else if (/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(body)) {
            body = Buffer.from(body, 'base64');
          }
          else throw fail('INVALID_RESPONSE');
        }
        require(body instanceof Uint8Array && body.byteLength > 0, 'INVALID_RESPONSE');
        const bytes = Buffer.from(body);
        const type = imageContentType(bytes);
        require(type, 'INVALID_RESPONSE');
        guard(call.signal);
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
          return reading ? await disk.readReader(id)
            : await operations.run(STORAGE_LOCK, () => disk.applyReader(id, input, signal));
        }
        catch (error) {
          throw new ScriptHostError(error?.code === 'CANCELLED' ? 'CANCELLED'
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
        const nextItem = { ...item, private: { ...item.private, ...owner.snapshotProfiles(prefix) } };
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
      return { clearedImages, freedBytes, remainingImages: images.size };
    },
    async close() {
      await Promise.allSettled([ready]);
      while (operations.has(LIBRARY_LOCK) || operations.has(STORAGE_LOCK) || operations.has(EVICTION_LOCK) ||
        [...records.keys(), ...states.keys()].some(id => operations.has(`library:${id}`))) {
        await operations.drain();
      }
      await operations.drain();
      await Promise.allSettled([...streams].map(stream => stream.dispose()));
      const results = await Promise.allSettled([...states.keys()].map(id => release(id)));
      await disk?.close();
      memoryReaderValues?.clear();
      states.clear(); images.clear(); imageBytes = 0;
      records.clear(); privateRecords.clear();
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
