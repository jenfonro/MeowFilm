import { randomUUID } from 'node:crypto';
import { performance } from 'node:perf_hooks';
import { cloneJSONValue, stringifyJSONValue, isRawJSON } from '@meowfilm/runtime-bridge/json';
import { PanError, isAccountAuthError, requireValue } from './errors.js';
import { createTransport } from '@meowfilm/runtime-bridge/transport';
import { PanStore } from './store.js';
import { object } from './values.js';
import { baidu } from './providers/baidu.js';
import { tianyi } from './providers/tianyi.js';
import { yidong } from './providers/yidong.js';
import { quark, uc } from './providers/quark-uc.js';

const providers = new Map([baidu, quark, uc, tianyi, yidong].map(value => [value.id, value]));
const PROVIDER_NAMES = { baidu: '百度', quark: '夸克', uc: 'UC', tianyi: '天翼', yidong: '移动' };
const clone = value => value === undefined ? undefined : cloneJSONValue(value);
const integer = value => Number.isSafeInteger(value) && value >= 0;
function stable(value) {
  const ordered = item => Array.isArray(item) ? item.map(ordered)
    : object(item)
      ? Object.fromEntries(Object.keys(item).sort().map(key => [key, ordered(item[key])])) : item;
  return stringifyJSONValue(ordered(value));
}
function sameAccount(left, right) {
  return left.present === right.present && left.revision === right.revision &&
    left.rowRevision === right.rowRevision && stable(left.credentials) === stable(right.credentials);
}
function credentialField(provider, key, item, code) {
  requireValue(provider.credentialFields[key] === 'number'
    ? integer(item) : typeof item === 'string' && !item.includes('\0'), code);
  // Passwords keep their exact text; header credentials cannot contain newlines.
  if (key !== 'password' && typeof item === 'string') requireValue(!/[\r\n]/.test(item), code);
  return item;
}
function credentialInput(provider, value) {
  requireValue(object(value));
  return Object.fromEntries(Object.keys(provider.credentialFields)
    .filter(key => Object.hasOwn(value, key))
    .map(key => [key, credentialField(provider, key, value[key], 'INVALID_REQUEST')]));
}
function credentialView(provider, value) {
  requireValue(object(value), 'CORRUPT_STORAGE');
  // Only fields actually read by this provider are checked; extensions never reach it.
  return Object.defineProperties({}, Object.fromEntries(Object.keys(provider.credentialFields)
    .filter(key => Object.hasOwn(value, key))
    .map(key => [key, { enumerable: true,
      get: () => credentialField(provider, key, value[key], 'CORRUPT_STORAGE') }])));
}
function hasConfiguredCredential(provider, credentials) {
  if (!object(credentials)) return false;
  for (const [key, type] of Object.entries(provider.credentialFields)) {
    if (!Object.hasOwn(credentials, key)) continue;
    const value = credentials[key];
    if (type === 'number') {
      if (integer(value) && value !== 0) return true;
    } else if (typeof value === 'string' && (key === 'password' ? value !== '' : value.trim() !== '')) {
      return true;
    }
  }
  return false;
}
function select(id) {
  requireValue(typeof id === 'string' && providers.has(id));
  return providers.get(id);
}
function failure(error) {
  return error instanceof PanError || error?.code === 'PERMISSION_DENIED' ? error : new PanError('PAN_FAILURE');
}
function capabilities(provider) {
  return {
    provider: provider.id, credentialFields: Object.keys(provider.credentialFields),
    list: typeof provider.list === 'function', login: typeof provider.loginStart === 'function',
    refresh: typeof provider.refresh === 'function',
  };
}
function readDocument(value) {
  try {
    const document = value ?? { version: 1, accounts: {} };
    requireValue(object(document) && document.version === 1 && object(document.accounts));
    return clone(document);
  } catch { throw new PanError('CORRUPT_STORAGE'); }
}
function accountValue(document, id) {
  const present = Object.hasOwn(document.accounts, id);
  const record = present ? document.accounts[id] : { revision: 0, rowRevision: 0, credentials: {} };
  return freezeAccount({ present, revision: record?.revision, rowRevision: record?.rowRevision, credentials: record?.credentials, status: record?.status });
}
function freezeAccount(account) {
  return Object.freeze({ ...account, credentials: Object.freeze({ ...account.credentials }) });
}
function accountRevision(account) {
  requireValue(integer(account.revision) && (account.present ? account.revision > 0 : account.revision === 0),
    'CORRUPT_STORAGE');
  requireValue(integer(account.rowRevision), 'CORRUPT_STORAGE');
}

const NON_FALLBACK_ERRORS = new Set([
  'CANCELLED', 'CLOSED', 'STALE_ACCOUNT', 'INVALID_REQUEST', 'STORAGE_ERROR', 'CORRUPT_STORAGE',
  'SHARE_EXPIRED', 'SHARE_NOT_FOUND', 'SHARE_PASSWORD_REQUIRED', 'SHARE_PASSWORD_INVALID',
  'PERMISSION_DENIED', 'CHALLENGE_REQUIRED', 'RATE_LIMITED', 'NOT_FOUND',
]);

/** One in-process owner. Neither script engines nor platform credential bridges are required. */
export function createPanService({ dataRoot, openDatabase, debug, syncContext = null } = {}) {
  const store = new PanStore(dataRoot, openDatabase);
  const now = Date.now;
  const transport = createTransport({ timeoutMs: 30_000, debug, debugCat: 'film-playback', debugSub: 'pan.http',
    error: (code, meta) => { const err = new PanError(code); if (debug && meta?.cause !== undefined) err.cause = meta.cause; return err; } });
  const accounts = new Map([...providers.keys()].map(id => [id, freezeAccount({ present: false, revision: 0, rowRevision: 0, credentials: {} })]));
  const pending = new Set(), controllers = new Set(), shared = new Map(), logins = new Map(), loginStarts = new Map();
  const accountListeners = new Set();
  const providerErrors = new Map(), pendingDrains = new Map();
  let closed = false, closing, changes = Promise.resolve();
  const ready = Promise.resolve().then(async () => {
    const document = readDocument(await store.read());
    for (const id of providers.keys()) accounts.set(id, accountValue(document, id));
    debug?.emit({ level: 'debug', cat: 'film-playback', sub: 'pan', event: 'pan.ready' });
  }).catch(error => {
    throw error instanceof PanError ? error : new PanError(error?.code === 'CLOSED' ? 'CLOSED' : 'STORAGE_ERROR');
  });
  ready.catch(() => {});
  function accountChanged(provider, kind) {
    const current = accounts.get(provider);
    const event = Object.freeze({ kind, provider, accountRevision: current.revision, rowRevision: current.rowRevision });
    for (const listener of accountListeners) {
      try { const work = listener(event); if (work && typeof work.then === 'function') { let drains = pendingDrains.get(provider); if (!drains) pendingDrains.set(provider, drains = new Set()); drains.add(work); work.then(() => drains.delete(work), () => drains.delete(work)); } } catch { /* Observation cannot undo an already committed account. */ }
    }
  }

  function markExpired(id, account) {
    const current = accounts.get(id);
    if (!current?.present || current.revision !== account.revision || current.status === 'expired') return;
    accounts.set(id, freezeAccount({ ...current, status: 'expired' }));
    accountChanged(id, 'status-expired');
  }

  function assertCurrent(id, account, signal) {
    requireValue(!closed, 'CLOSED');
    if (providerErrors.has(id)) throw providerErrors.get(id);
    const current = accounts.get(id);
    requireValue(Boolean(current) && current.present === account.present && current.revision === account.revision, 'STALE_ACCOUNT');
    requireValue(!signal?.aborted, 'CANCELLED');
    accountRevision(account);
  }
  function accountStatus(id) {
    const account = accounts.get(id);
    const sharedConfigured = Boolean(syncContext?.getSharedAccount?.(id));
    if (providerErrors.has(id)) return { provider: id, errorCode: providerErrors.get(id).code, sharedConfigured };
    try {
      accountRevision(account);
      const configured = Object.entries(credentialView(providers.get(id), account.credentials))
        .filter(([name, value]) => name === 'password' ? value !== '' :
          typeof value === 'string' ? value.trim() !== '' : value !== 0).map(([name]) => name);
      return { provider: id, revision: account.revision, configured: configured.length > 0, fields: configured,
        status: configured.length ? account.status ?? 'signedIn' : 'signedOut', sharedConfigured };
    } catch (error) {
      if (error?.code !== 'CORRUPT_STORAGE') throw error;
      return { provider: id, errorCode: 'CORRUPT_STORAGE', sharedConfigured };
    }
  }
  function invalidate(id, old, completedLogin) {
    const draining = [];
    for (const owner of controllers) {
      if (owner.id === id && owner.account.present === old.present && owner.account.revision === old.revision && (!completedLogin || owner.login !== completedLogin)) {
        owner.controller.abort();
        draining.push(owner.done);
      }
    }
    for (const login of logins.values()) {
      if (login !== completedLogin && login.provider.id === id && login.account.revision === old.revision)
        draining.push(terminateLogin(login, 'cancelled'));
    }
    debug?.emit({ level: 'debug', cat: 'film-playback', sub: `pan.${id}`, event: 'pan.invalidate', data: { provider: id } });
    return draining;
  }
  async function reload(change = {}, { includeListenerDrains = true } = {}) {
    const draining = [];
    const targetProviders = change.providers?.length ? change.providers : [...providers.keys()];
    let latest;
    try { latest = readDocument(change.providers?.length ? await store.readProviders(change.providers) : await store.read()); }
    catch (error) {
      const err = error instanceof PanError ? error : new PanError(error?.code === 'CLOSED' ? 'CLOSED' : 'STORAGE_ERROR');
      for (const id of targetProviders) providerErrors.set(id, err);
      for (const owner of controllers) if (targetProviders.includes(owner.id)) owner.controller.abort();
      await Promise.allSettled([...logins.values()].filter(login => targetProviders.includes(login.provider.id)).map(login => terminateLogin(login, 'cancelled')));
      throw err;
    }
    for (const id of targetProviders) providerErrors.delete(id);
    for (const id of targetProviders) {
      const next = accountValue(latest, id);
      const old = accounts.get(id);
      if (sameAccount(old, next)) { if (includeListenerDrains) draining.push(...(pendingDrains.get(id) ?? [])); continue; }
      accounts.set(id, next);
      draining.push(...invalidate(id, old));
      accountChanged(id, next.revision !== old.revision ? 'account-changed' : 'credentials-rotated');
    }
    debug?.emit({ level: 'debug', cat: 'film-playback', sub: 'pan', event: 'pan.reload' });
    if (includeListenerDrains) for (const id of targetProviders) draining.push(...(pendingDrains.get(id) ?? []));
    return draining;
  }
  function change(run) {
    const work = changes.then(async () => {
      requireValue(!closed, 'CLOSED');
      const result = await run();
      return result;
    });
    changes = work.catch(() => {});
    return track(work);
  }
  const changeQueue = run => change(run);
  async function persist(id, next) {
    if (providerErrors.has(id)) throw providerErrors.get(id);
    const old = accounts.get(id);
    let saved;
    try {
      saved = await store.update({ provider: id, mode: next.revision === old.revision ? 'refresh' : 'replace',
        accountRevision: old.revision, rowRevision: old.rowRevision, credentials: clone(next.credentials) });
    }
    catch (error) {
      if (error?.code === 'STORAGE_CONFLICT') {
        const draining = await reload({ providers: [id] }, { includeListenerDrains: false });
        for (const work of draining) work.catch(error => debug?.emit({ level: 'error', cat: 'film-playback', sub: `pan.${id}`, event: 'pan.invalidation.error', error }));
        throw new PanError('STALE_ACCOUNT');
      }
      throw error instanceof PanError ? error : new PanError(error?.code === 'CLOSED' ? 'CLOSED' : 'STORAGE_ERROR');
    }
    const record = freezeAccount({ ...next, rowRevision: saved.rowRevision });
    accountRevision(record);
    return record;
  }
  function replace(id, credentials, signal, expected, completedLogin) {
    return change(async () => {
      const old = accounts.get(id);
      assertCurrent(id, expected ?? old, signal);
      requireValue(Number.isSafeInteger(old.revision + 1), 'STORAGE_ERROR');
      const next = { present: true, revision: old.revision + 1, credentials };
      const persisted = await persist(id, next);
      accounts.set(id, persisted);
      const draining = invalidate(id, old, completedLogin);
      accountChanged(id, 'account-changed');
      draining.push(...(pendingDrains.get(id) ?? []));
      return { status: accountStatus(id), draining };
    }).then(async ({ status, draining }) => { await Promise.allSettled(draining); return status; });
  }
  function track(promise) {
    pending.add(promise);
    promise.then(() => pending.delete(promise), () => pending.delete(promise));
    return promise;
  }
  function scope(id, account, external, login = null) {
    assertCurrent(id, account, external);
    const controller = new AbortController();
    const cancel = () => controller.abort();
    const owner = { id, account, controller, login };
    external?.addEventListener('abort', cancel, { once: true });
    if (external?.aborted || closed) controller.abort();
    controllers.add(owner);
    let finish;
    owner.done = new Promise(resolve => { finish = resolve; });
    return { signal: controller.signal, controller, done: owner.done, dispose() {
      external?.removeEventListener('abort', cancel);
      controllers.delete(owner);
      finish();
    } };
  }
  function context(provider, account, signal) {
    const id = provider.id;
    return {
      signal, http: transport, now,
      get savePathSegments() { return syncContext?.getSavePathSegments?.() ?? ['MeowFilm']; },
      get credentials() { assertCurrent(id, account, signal); return credentialView(provider, accounts.get(id).credentials); },
      async updateCredentials(patchOrTransform) {
        assertCurrent(id, account, signal);
        const work = change(async () => {
          requireValue(!signal?.aborted, 'CANCELLED');
          assertCurrent(id, account, signal);
          const latest = accounts.get(id);
          requireValue(object(latest.credentials) && !isRawJSON(latest.credentials), 'CORRUPT_STORAGE');
          const computed = typeof patchOrTransform === 'function' ? patchOrTransform(credentialView(provider, latest.credentials)) : patchOrTransform;
          if (computed === null) return [];
          const update = credentialInput(provider, computed);
          const projected = Object.fromEntries(
            Object.keys(provider.credentialFields)
              .filter(key => Object.hasOwn(latest.credentials, key))
              .map(key => [key, latest.credentials[key]]));
          const credentials = { ...projected, ...update };
          if (stable(credentials) === stable(latest.credentials)) return [];
          const persisted = await persist(id, { present: latest.present, revision: latest.revision, credentials });
          accounts.set(id, persisted);
          accountChanged(id, 'credentials-rotated');
          return [];
        });
        let cancel;
        const aborted = new Promise((_, reject) => { cancel = () => reject(new PanError('CANCELLED')); });
        signal?.addEventListener('abort', cancel, { once: true });
        let draining;
        try { draining = await Promise.race([work, aborted]); }
        finally { signal?.removeEventListener('abort', cancel); }
        await Promise.allSettled(draining);
        assertCurrent(id, account, signal);
      },
      async refresh(callerSignal = signal) {
        requireValue(typeof provider.refresh === 'function', 'UNSUPPORTED_OPERATION');
        await together(provider, account, 'refresh', callerSignal, async ctx => {
          try {
            const beforeRowRevision = accounts.get(id).rowRevision;
            await provider.refresh({}, ctx);
            assertCurrent(id, account, ctx.signal);
            accounts.set(id, freezeAccount({ ...accounts.get(id), status: 'signedIn' }));
            if (accounts.get(id).rowRevision === beforeRowRevision) accountChanged(id, 'credentials-rotated');
          } catch (error) {
            assertCurrent(id, account, ctx.signal);
            if (isAccountAuthError(error?.code)) {
              markExpired(id, account);
            }
            throw error;
          }
        });
        assertCurrent(id, account, callerSignal);
        return credentialView(provider, accounts.get(id).credentials);
      },
    };
  }
  function sharedContext(provider, sharedAccount, signal) {
    let localCredentials = clone(sharedAccount.credentials) ?? {};
    const assertSharedActive = () => {
      requireValue(!closed, 'CLOSED');
      requireValue(!signal?.aborted, 'CANCELLED');
    };
    const ctx = {
      signal, http: transport, now,
      get savePathSegments() { return syncContext?.getSavePathSegments?.() ?? ['MeowFilm']; },
      get credentials() { assertSharedActive(); return credentialView(provider, localCredentials); },
      async updateCredentials(patchOrTransform) {
        assertSharedActive();
        const computed = typeof patchOrTransform === 'function'
          ? patchOrTransform(credentialView(provider, localCredentials))
          : patchOrTransform;
        if (computed === null) return;
        const update = credentialInput(provider, computed);
        const projected = Object.fromEntries(
          Object.keys(provider.credentialFields)
            .filter(key => Object.hasOwn(localCredentials, key))
            .map(key => [key, localCredentials[key]]),
        );
        localCredentials = { ...projected, ...update };
      },
      async refresh(callerSignal = signal) {
        assertSharedActive();
        requireValue(typeof provider.refresh === 'function', 'UNSUPPORTED_OPERATION');
        requireValue(!callerSignal?.aborted, 'CANCELLED');
        await provider.refresh({}, ctx);
        assertSharedActive();
        return credentialView(provider, localCredentials);
      },
    };
    return ctx;
  }
  function formatListResult(provider, result) {
    requireValue(object(result?.share) && typeof result.share.url === 'string' && Array.isArray(result.files), 'UPSTREAM_FORMAT');
    const shareId = result.share.shareId ?? result.share.id;
    requireValue(typeof shareId === 'string' && shareId.length > 0, 'UPSTREAM_FORMAT');
    const share = {
      provider: provider.id,
      shareId,
      url: result.share.url,
      password: result.share.password ?? '',
    };
    const flag = `${PROVIDER_NAMES[provider.id]}-${shareId}`;
    const files = result.files;
    return { share, flag,
      vod_play_url: files.map(item => `${item.name}$${item.playId}`).join('#'), files };
  }
  function formatPlayResult(result) {
    if (Array.isArray(result?.url)) {
      requireValue(result.url.length >= 2 && result.url.length % 2 === 0 &&
        result.url.every(value => typeof value === 'string') &&
        result.url.filter((value, index) => index % 2 === 0).every(Boolean), 'UPSTREAM_FORMAT');
    }
    const addresses = Array.isArray(result?.url)
      ? result.url.filter((value, index) => index % 2 === 1) : [result?.url];
    requireValue(object(result) && addresses.length > 0 && addresses.every(value => {
      try {
        const url = new URL(value);
        return ['https:', 'http:'].includes(url.protocol);
      } catch { return false; }
    }), 'UPSTREAM_FORMAT');
    const headers = result.headers ?? result.header ?? {};
    requireValue(object(headers) && Object.entries(headers).every(([name, value]) =>
      /^[!#$%&'*+.^_`|~\w-]+$/.test(name) && typeof value === 'string' && !/[\r\n]/.test(value)),
    'UPSTREAM_FORMAT');
    return { parse: 0, url: Array.isArray(result.url) ? [...result.url] : result.url,
      header: { ...(result.header ?? headers) }, headers: { ...headers } };
  }
  function together(provider, account, key, signal, run, login = null) {
    assertCurrent(provider.id, account, signal);
    const identity = `${provider.id}:${account.revision}:${key}`;
    let work = shared.get(identity);
    // QR polls mutate one temporary cookie session. Drain a cancelled poll before reusing that session.
    if (work?.task.signal.aborted) {
      return work.promise.catch(() => {}).then(() => together(provider, account, key, signal, run, login));
    }
    if (!work) {
      const task = scope(provider.id, account, undefined, login);
      work = { task, waiters: new Set() };
      shared.set(identity, work);
      work.promise = track(Promise.resolve().then(() => {
        assertCurrent(provider.id, account, task.signal);
        return run(context(provider, account, task.signal));
      }).finally(() => {
        task.dispose();
        if (shared.get(identity) === work) shared.delete(identity);
      }));
      work.promise.catch(() => {});
    }
    return new Promise((resolve, reject) => {
      const waiter = {};
      work.waiters.add(waiter);
      const finish = (error, value) => {
        if (!work.waiters.has(waiter)) return;
        signal?.removeEventListener('abort', cancel);
        work.waiters.delete(waiter);
        if (error) reject(error); else resolve(clone(value));
      };
      const cancel = () => {
        finish(new PanError(closed ? 'CLOSED' : accounts.get(provider.id).revision !== account.revision ? 'STALE_ACCOUNT' : 'CANCELLED'));
        if (!work.waiters.size && login) work.task.controller.abort();
      };
      signal?.addEventListener('abort', cancel, { once: true });
      work.promise.then(value => finish(null, value), error => finish(failure(error)));
      if (signal?.aborted) cancel();
    });
  }
  function confirmLogin(login, nextAccount) {
    login.account = nextAccount;
    login.status = 'confirmed';
    debug?.emit({ level: 'debug', cat: 'film-playback', sub: `pan.${login.provider.id}`, event: 'pan.login.confirmed', data: { provider: login.provider.id } });
  }
  function terminateLogin(login, status) {
    login.status = status;
    login.settled ??= (async () => {
      login.controller.abort();
      if (login.expiryTimer) clearTimeout(login.expiryTimer);
      login.expiryTimer = undefined;
      await login.activePoll?.catch(() => {});
      if (login.session) {
        await login.provider.loginCancel?.(login.session);
        login.session = undefined;
      }
      debug?.emit({ level: 'debug', cat: 'film-playback', sub: `pan.${login.provider.id}`, event: `pan.login.${status}`, data: { provider: login.provider.id } });
    })();
    return login.settled;
  }
  function pruneLogins() {
    for (const [id, login] of logins) if (now() >= login.expiresAt) {
      void terminateLogin(login, 'expired');
      logins.delete(id);
    }
  }
  async function startLogin(provider, account, ctx) {
    requireValue(typeof provider.loginStart === 'function', 'UNSUPPORTED_OPERATION');
    const previous = loginStarts.get(provider.id);
    previous?.controller.abort();
    if (previous) await previous.done;
    const startup = scope(provider.id, account, ctx.signal);
    loginStarts.set(provider.id, startup);
    for (const [id, old] of logins) if (old.provider.id === provider.id) {
      await terminateLogin(old, 'cancelled');
      logins.delete(id);
    }
    let value;
    try {
      value = await provider.loginStart({}, context(provider, account, startup.signal));
      assertCurrent(provider.id, account, startup.signal);
      requireValue(object(value) && object(value.challenge) && Number.isSafeInteger(value.expiresAt) &&
        value.expiresAt > now() && value.session, 'UPSTREAM_FORMAT');
      const sessionId = randomUUID();
      const login = { provider, account, session: value.session, expiresAt: value.expiresAt,
        status: 'pending', controller: new AbortController() };
      // The upstream challenge lifetime is a real resource boundary, not a polling loop.
      const expire = () => {
        const remaining = value.expiresAt - now();
        if (remaining > 0) {
          login.expiryTimer = setTimeout(expire, Math.min(remaining, 2147483647));
          login.expiryTimer.unref?.();
          return;
        }
        void terminateLogin(login, 'expired');
        logins.delete(sessionId);
      };
      login.expiryTimer = setTimeout(expire, Math.min(value.expiresAt - now(), 2147483647));
      login.expiryTimer.unref?.();
      logins.set(sessionId, login);
      debug?.emit({ level: 'debug', cat: 'film-playback', sub: `pan.${provider.id}`, event: 'pan.login.started', data: { provider: provider.id } });
      return { sessionId, provider: provider.id, challenge: clone(value.challenge), expiresAt: value.expiresAt,
        status: 'pending' };
    } catch (error) {
      if (value?.session) provider.loginCancel?.(value.session);
      assertCurrent(provider.id, account, startup.signal);
      throw error;
    }
    finally {
      startup.dispose();
      if (loginStarts.get(provider.id) === startup) loginStarts.delete(provider.id);
    }
  }
  async function pollLogin(login, sessionId, signal) {
    if (login.status === 'confirmed') return { sessionId, provider: login.provider.id,
      status: accounts.get(login.provider.id).revision === login.account.revision ? 'confirmed' : 'cancelled',
      ...(accounts.get(login.provider.id).revision === login.account.revision ? { account: accountStatus(login.provider.id) } : {}) };
    if (['cancelled', 'expired'].includes(login.status)) return { sessionId, status: login.status };
    assertCurrent(login.provider.id, login.account, signal);
    const result = await together(login.provider, login.account, 'login:' + sessionId, signal, async ctx => {
      if (['cancelled', 'expired'].includes(login.status)) return { sessionId, status: login.status };
      const operation = scope(login.provider.id, login.account, ctx.signal, login);
      const cancel = () => operation.controller.abort();
      login.controller.signal.addEventListener('abort', cancel, { once: true });
      if (login.controller.signal.aborted) operation.controller.abort();
      try {
        const poll = Promise.resolve(login.provider.loginPoll(login.session,
          context(login.provider, login.account, operation.signal)));
        login.activePoll = poll.then(() => {}, () => {});
        const response = await poll;
        assertCurrent(login.provider.id, login.account, operation.signal);
        requireValue(object(response) &&
          ['pending', 'scanned', 'confirmed', 'expired'].includes(response.status), 'UPSTREAM_FORMAT');
        if (response.status === 'confirmed') {
          const credentials = credentialInput(login.provider, response.credentials);
          // The completed session remains queryable; replacement revokes all *other* unfinished sessions.
          await replace(login.provider.id, credentials, operation.signal, login.account, login);
          confirmLogin(login, accounts.get(login.provider.id));
          login.controller.signal.removeEventListener('abort', cancel);
          await terminateLogin(login, 'confirmed');
        } else if (response.status === 'expired') await terminateLogin(login, 'expired');
        else login.status = response.status;
        return { sessionId, provider: login.provider.id, status: login.status,
          ...(login.status === 'confirmed' ? { account: accountStatus(login.provider.id) } : {}) };
      } finally {
        login.activePoll = undefined;
        operation.dispose();
        login.controller.signal.removeEventListener('abort', cancel);
        if (login.session && ['confirmed', 'cancelled', 'expired'].includes(login.status)) {
          await terminateLogin(login, login.status);
        }
      }
    }, login);
    requireValue(!closed, 'CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
    if (result.status === 'confirmed') requireValue(accounts.get(login.provider.id).revision === login.account.revision, 'STALE_ACCOUNT');
    else assertCurrent(login.provider.id, login.account, signal);
    return result;
  }
  async function runOwnWithRefresh(provider, account, ctx, signal, runOwn) {
    const startedRowRevision = account.rowRevision;
    try {
      return await runOwn();
    } catch (ownError) {
      if (!isAccountAuthError(ownError?.code)) throw ownError;
      const current = accounts.get(provider.id);
      if (!current?.present || current.revision !== account.revision || current.status === 'expired') {
        throw ownError;
      }
      if (current.rowRevision !== startedRowRevision) {
        return await runOwn();
      }
      if (typeof provider.refresh !== 'function') {
        markExpired(provider.id, account);
        throw ownError;
      }
      try {
        await ctx.refresh(signal);
      } catch (refreshError) {
        if (['CANCELLED', 'CLOSED', 'STALE_ACCOUNT'].includes(refreshError?.code)) throw refreshError;
        throw isAccountAuthError(refreshError?.code) ? refreshError : ownError;
      }
      if (accounts.get(provider.id)?.rowRevision !== startedRowRevision) {
        return await runOwn();
      }
      throw ownError;
    }
  }
  async function dispatch(operation, params, signal) {
    requireValue(!closed, 'CLOSED');
    requireValue(!signal?.aborted, 'CANCELLED');
    requireValue(object(params));
    pruneLogins();
    if (operation === 'login.poll' || operation === 'login.cancel') {
      requireValue(typeof params.sessionId === 'string');
      const login = logins.get(params.sessionId);
      requireValue(login, 'LOGIN_EXPIRED');
      if (operation === 'login.cancel') {
        if (login.status !== 'confirmed') await terminateLogin(login, 'cancelled');
        return { sessionId: params.sessionId, status: login.status };
      }
      return pollLogin(login, params.sessionId, signal);
    }
    if (operation === 'settings.get') return { accounts: [...providers.keys()].map(accountStatus) };
    requireValue(['list', 'play', 'refresh', 'login.start'].includes(operation), 'UNSUPPORTED_OPERATION');
    const provider = select(params.provider), account = accounts.get(provider.id);
    assertCurrent(provider.id, account, signal);
    const owner = scope(provider.id, account);
    try {
      const ctx = context(provider, account, owner.signal);
      let result;
      // List, play and refresh do not transfer ownership of the underlying request to the caller's signal.
      if (operation === 'list') {
        requireValue(typeof provider.list === 'function', 'UNSUPPORTED_OPERATION');
        requireValue(object(params.share) && typeof params.share.url === 'string' && params.share.url.length > 0 &&
          (params.share.password === undefined || typeof params.share.password === 'string'));
        const shareParams = { share: { url: params.share.url,
          ...(params.share.password === undefined ? {} : { password: params.share.password }) } };
        const runOwnList = async () => {
          const raw = await together(provider, account, 'list:' + stable(params.share), signal,
            listContext => provider.list(shareParams, listContext));
          return { ...formatListResult(provider, raw), credentialSource: 'own' };
        };
        const runSharedList = async sharedAccount => {
          const sCtx = sharedContext(provider, sharedAccount, signal);
          const raw = await provider.list(shareParams, sCtx);
          return { ...formatListResult(provider, raw), credentialSource: 'shared', sharedRevision: sharedAccount.revision };
        };
        if (hasConfiguredCredential(provider, account.credentials)) {
          try {
            result = await runOwnWithRefresh(provider, account, ctx, signal, runOwnList);
          } catch (ownError) {
            const sharedAccount = !NON_FALLBACK_ERRORS.has(ownError?.code)
              ? syncContext?.getSharedAccount?.(provider.id) : null;
            if (!sharedAccount) throw ownError;
            result = await runSharedList(sharedAccount);
          }
        } else {
          const sharedAccount = syncContext?.getSharedAccount?.(provider.id);
          result = sharedAccount ? await runSharedList(sharedAccount) : await runOwnList();
        }
      } else if (operation === 'refresh') {
        await ctx.refresh(signal);
        result = { refreshed: true, account: accountStatus(provider.id) };
      } else if (operation === 'login.start') {
        const loginOwner = scope(provider.id, account, signal);
        try { result = await startLogin(provider, account, context(provider, account, loginOwner.signal)); }
        finally { loginOwner.dispose(); }
      }
      else {
        requireValue(typeof params.id === 'string' && params.id.length > 0 &&
          (params.flag === undefined || typeof params.flag === 'string'), 'INVALID_REQUEST');
        const identity = { id: params.id,
          ...(params.flag === undefined ? {} : { flag: params.flag }) };
        const runOwnPlay = async () => {
          const raw = await together(provider, account, 'play:' + stable(identity), signal,
            playContext => provider.play({ id: params.id, flag: params.flag }, playContext));
          return { ...formatPlayResult(raw), credentialSource: 'own' };
        };
        const runSharedPlay = async sharedAccount => {
          const sCtx = sharedContext(provider, sharedAccount, signal);
          const raw = await provider.play({ id: params.id, flag: params.flag }, sCtx);
          return { ...formatPlayResult(raw), credentialSource: 'shared', sharedRevision: sharedAccount.revision };
        };
        if (hasConfiguredCredential(provider, account.credentials)) {
          try {
            result = await runOwnWithRefresh(provider, account, ctx, signal, runOwnPlay);
          } catch (ownError) {
            const sharedAccount = !NON_FALLBACK_ERRORS.has(ownError?.code)
              ? syncContext?.getSharedAccount?.(provider.id) : null;
            if (!sharedAccount) throw ownError;
            result = await runSharedPlay(sharedAccount);
          }
        } else {
          const sharedAccount = syncContext?.getSharedAccount?.(provider.id);
          result = sharedAccount ? await runSharedPlay(sharedAccount) : await runOwnPlay();
        }
      }
      assertCurrent(provider.id, account, owner.signal);
      return result;
    } finally {
      owner.dispose();
    }
  }
  return Object.freeze({
    ready,
    sharedRevision: () => syncContext?.getSharedRevision?.() ?? 0,
    // Trusted in-process assembly only; this capability is never an HTTP method.
    accounts: Object.freeze({
      providers: Object.freeze([...providers.keys()]),
      async read(id) {
        await ready;
        requireValue(!closed, 'CLOSED');
        const provider = select(id);
        if (providerErrors.has(id)) throw providerErrors.get(id);
        const account = accounts.get(id);
        accountRevision(account);
        return { provider: id, revision: account.revision, rowRevision: account.rowRevision,
          credentials: clone({ ...credentialView(provider, account.credentials) }) };
      },
      subscribe(listener) {
        requireValue(typeof listener === 'function');
        accountListeners.add(listener);
        return () => accountListeners.delete(listener);
      },
    }),
    settingsChanged: change => ready.then(() => changeQueue(() => reload(change))).then(async draining => { const results = await Promise.allSettled(draining ?? []); const rejected = results.find(result => result.status === 'rejected'); if (rejected) throw rejected.reason; }),
    rebind: () => ready.then(() => changeQueue(() => reload({}, { includeListenerDrains: true }))).then(async draining => { const results = await Promise.allSettled(draining ?? []); const rejected = results.find(result => result.status === 'rejected'); if (rejected) throw rejected.reason; }),
    diagnostics() {
      return {
        closed,
        pendingOperations: pending.size,
        activeLogins: logins.size,
        providers: [...providers.keys()],
        transport: transport.diagnostics(),
      };
    },
    invoke(operation, params = {}, { signal } = {}) {
      const startedAt = debug ? performance.now() : 0;
      const loginProvider = (operation === 'login.poll' || operation === 'login.cancel')
        ? logins.get(params?.sessionId)?.provider?.id : undefined;
      const providerId = typeof params?.provider === 'string' ? params.provider : loginProvider;
      const sub = providerId ? `pan.${providerId}` : 'pan';
      debug?.emit({ level: 'debug', cat: 'film-playback', sub, event: `pan.${operation}.start`, data: { operation, params } });
      return track(ready.then(() => {
        requireValue(signal === undefined || signal instanceof AbortSignal);
        return dispatch(operation, params, signal);
      }).then(value => {
        debug?.emit({
          level: 'debug',
          cat: 'film-playback',
          sub,
          event: `pan.${operation}.end`,
          durationMs: debug ? performance.now() - startedAt : undefined,
          data: { operation, value },
        });
        return value;
      }).catch(error => {
        const wrapped = failure(error);
        debug?.emit({
          level: 'warn',
          cat: 'film-playback',
          sub,
          event: `pan.${operation}.error`,
          durationMs: debug ? performance.now() - startedAt : undefined,
          data: { operation, params, code: wrapped.code },
          error,
        });
        throw wrapped;
      }));
    },
    close() {
      return closing ??= (async () => {
        debug?.emit({ level: 'debug', cat: 'film-playback', sub: 'pan', event: 'pan.close.begin' });
        closed = true;
        accountListeners.clear();
        for (const owner of controllers) owner.controller.abort();
        const loginResults = await Promise.allSettled([...logins.values()].map(login => terminateLogin(login, 'cancelled')));
        const loginFailure = loginResults.find(result => result.status === 'rejected');
        const results = await Promise.allSettled([Promise.resolve().then(() => transport.close()), ready, ...pending, ...[...pendingDrains.values()].flatMap(set => [...set])]);
        logins.clear();
        shared.clear();
        try { await store.close(); }
        catch { throw new PanError('STORAGE_ERROR'); }
        if (results[0].status === 'rejected') throw new PanError('PAN_FAILURE');
        if (loginFailure) throw loginFailure.reason;
        debug?.emit({ level: 'debug', cat: 'film-playback', sub: 'pan', event: 'pan.close.end' });
      })();
    },
  });
}
