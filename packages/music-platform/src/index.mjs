import { performance } from 'node:perf_hooks';
import { createClientContexts } from './clients.mjs';
import { cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { createMusicTransport } from './protocols.mjs';
import { fail, errorCode, MusicPlatformError } from './errors.mjs';
import { input, object, scalar } from './model.mjs';
import { encryptedWyResponse, kgRequest, kgSuccess, wyRequest, wySuccess, txRequest, txSuccess } from './protocols.mjs';
import { createXeapiClient } from './xeapi.mjs';
import { wyProvider } from './providers/wy/index.mjs';
import { txProvider } from './providers/tx.mjs';
import { kgProvider } from './providers/kg.mjs';
import { kwProvider } from './providers/kw.mjs';
import { mgProvider } from './providers/mg.mjs';
import { createAccountOperations } from './accounts/index.mjs';
import { createPlatformCache } from './cache.mjs';
import { createMutations } from './mutations.mjs';

export { MusicPlatformError };
function estimateBytes(value) {
  if (value === null || value === undefined) return 4;
  if (typeof value === 'string') return value.length * 2 + 2;
  if (typeof value !== 'object') return 8;
  if (Array.isArray(value)) return value.reduce((sum, item) => sum + estimateBytes(item), 2);
  let sum = 2;
  for (const key of Object.keys(value)) sum += key.length * 2 + estimateBytes(value[key]) + 4;
  return sum;
}
const providers = { wy: wyProvider, tx: txProvider, kg: kgProvider, kw: kwProvider, mg: mgProvider };
const writes = new Set(['dailyStyle.save', 'sync.write', 'feedback.send', 'feedback.upload', 'vip.checkIn', 'sms.send']);
const isAccountOperation = operation => typeof operation === 'string' &&
  (operation.startsWith('account.') || operation.startsWith('qr.') ||
    operation.startsWith('sms.') || operation.startsWith('vip.'));

const sessionCacheable = new Set([
  'daily', 'channels', 'channel-directory', 'channel', 'home',
  'cube-protocol', 'cube-feed-tags', 'fm', 'charts', 'tags', 'ranks',
]);

/** Shared request/parse owner. Only anonymous client state and recoverable API results live here.
 * The native account owner publishes an authorized session after its durable save. */
export function createMusicPlatform({ dataRoot, openDatabase, debug, tokenProvider } = {}) {
  const transport = createMusicTransport({ debug });
  const clients = createClientContexts({ dataRoot, openDatabase, transport });
  const accounts = createAccountOperations(), mutations = createMutations();
  const sessions = new Map(), active = new Set(), flightEntries = new Set(), platformCache = createPlatformCache();
  const xeapi = createXeapiClient({ transport, clients });
  let closed = false, closing;
  function invalidate(platform) {
    platformCache.clear(key => !platform || JSON.parse(key)[0] === platform);
  }
  function guardPlatform(platform) {
    if (!Object.hasOwn(providers, platform)) fail('UNSUPPORTED');
  }
  async function sessionUpdate(payload) {
    if (closed) fail('CLOSED');
    object(payload, 'INVALID_REQUEST');
    const { platform, session = null } = payload;
    guardPlatform(platform);
    if (session !== null) object(session, 'INVALID_REQUEST');
    debug?.emit({
      level: 'info',
      cat: 'music-account',
      sub: `${platform}.session`,
      event: 'session.update',
      data: { platform, hasSession: session !== null, session },
    });
    const previous = sessions.get(platform);
    const next = session === null ? null : { scope: input(session.scope),
      userId: input(session.userId), cookie: input(session.cookie) };
    if (!previous && !next) return { published: true };
    if (next && previous?.scope === next.scope &&
        previous?.cookie === next.cookie && previous?.userId === next.userId) return { published: true };
    if (next) sessions.set(platform, Object.freeze(next)); else sessions.delete(platform);
    if (platform === 'wy') await xeapi.invalidate();
    await accounts.invalidate(platform);
    mutations.invalidate(platform);
    invalidate(platform);
    const retired = [...active, ...flightEntries].filter(entry => entry.platform === platform && !entry.candidate && (!entry.committed || entry.readback));
    for (const entry of retired) entry.controller.abort(new MusicPlatformError('STALE_SESSION'));
    // A native invalidation/close acknowledgement must include physical settlement,
    // not just the HTTP subscribers which may already have relinquished their reads.
    await Promise.allSettled(retired.map(entry => entry.work));
    return { published: true };
  }
  function context(entry, params) {
    const { platform, session, controller } = entry, signal = controller.signal;
    const assertCurrent = () => {
      signal.throwIfAborted();
      if (!entry.candidate && (!entry.committed || entry.readback) && session !== sessions.get(platform)) fail('STALE_SESSION');
    };
    const c = {
      platform, account: entry.account, signal, transport,
      client: () => { assertCurrent(); return clients.get(platform); }, errorCode,
      cancel() { controller.abort(new MusicPlatformError('CANCELLED')); },
      drain() { return entry.work.catch(() => {}); },
      isCurrent() { return !signal.aborted && (entry.candidate || session === sessions.get(platform)); },
      async readback(receipt, action) {
        // The write receipt stays committed; only the optional read resumes
        // ordinary session/close ownership and physical draining.
        entry.readback = receipt;
        assertCurrent();
        const result = await action();
        assertCurrent();
        return result;
      },
      accountRequired() { if (!c.account) fail('AUTH_REQUIRED'); return c.account; },
      withAccount(nextAccount) {
        const bound = { ...c, account: nextAccount };
        bound.withAccount = c.withAccount;
        bound.accountRequired = () => { if (!nextAccount) fail('AUTH_REQUIRED'); return nextAccount; };
        bound.wy = async (path, data, weapi = false, options = {}) => {
          assertCurrent();
          const client = (!nextAccount && !clients.get('wy').cookies.MUSIC_A)
            ? await clients.prepare('wy', signal) : clients.get('wy');
          assertCurrent();
          const recipe = wyRequest(path, data, client, nextAccount, weapi, options.token, options.vip);
          const reply = await transport({ ...recipe, signal, dispatched: options.dispatched, json: !options.vip });
          assertCurrent();
          if (options.vip) reply.value = encryptedWyResponse(reply.value);
          if (!options.raw) try { wySuccess(reply.value, options); }
          catch (error) { if (error.code !== 'INVALID_RESPONSE') options.rejected?.(); throw error; }
          if (!entry.committed) await clients.acceptWy(reply.cookies, nextAccount, new URL(recipe.url).hostname);
          return options.response ? reply : reply.value;
        };
        bound.tx = async (module, method, data = {}, prepare = false, options = {}) => {
          assertCurrent();
          const client = prepare ? await clients.prepare('tx', signal) : clients.get('tx');
          const reply = await transport({ ...txRequest(module, method, data, client, nextAccount, options), signal, dispatched: options.dispatched });
          assertCurrent(); return txSuccess(reply.value);
        };
        bound.kg = async (path, data = {}, router, body, origin, salt, options = {}) => {
          assertCurrent();
          const request = kgRequest(path, data, clients.get('kg'), nextAccount, router, body, origin, salt);
          if (options.headers) Object.assign(request.headers, options.headers);
          const reply = await transport({ ...request, signal, dispatched: options.dispatched });
          assertCurrent(); if (reply.headers.get('ssa-code')) { options.rejected?.(); fail('VERIFICATION_REQUIRED'); }
          if (options.raw) return object(reply.value, 'INVALID_RESPONSE');
          return kgSuccess(reply.value);
        };
        bound.xeapi = async (path, data, options = {}) => {
          assertCurrent();
          const client = (!nextAccount && !clients.get('wy').cookies.MUSIC_A)
            ? await clients.prepare('wy', signal) : clients.get('wy');
          assertCurrent();
          const value = await xeapi.request(path, data, { transport, client, account: nextAccount, signal,
            ...options,
            dispatched: options.dispatched ? () => { c.dispatched(); options.dispatched(); } : undefined });
          assertCurrent(); return wySuccess(value, options);
        };
        return Object.freeze(bound);
      },
      verifyTxFeedback: () => accounts.verifyTxFeedback(c),
      dispatched() { assertCurrent(); entry.committed = true; },
      invalidateCache() { invalidate(platform); },
      async read(recipe) { assertCurrent(); const result = await transport({ ...recipe, signal }); assertCurrent(); return result.value; },
      async xeapi(path, data, options = {}) {
        assertCurrent();
        const client = (!c.account && !clients.get('wy').cookies.MUSIC_A)
          ? await clients.prepare('wy', signal) : clients.get('wy');
        assertCurrent();
        const value = await xeapi.request(path, data, { transport, client, account: c.account, signal,
          ...options, dispatched: options.dispatched ? () => { c.dispatched(); options.dispatched(); } : undefined });
        assertCurrent(); return wySuccess(value, options);
      },
      async response(recipe, options = {}) {
        assertCurrent();
        const result = await transport({ ...recipe, signal, dispatched: options.dispatched });
        assertCurrent(); return result;
      },
      async wy(path, data, weapi = false, options = {}) {
        assertCurrent();
        const client = (!c.account && !clients.get('wy').cookies.MUSIC_A)
          ? await clients.prepare('wy', signal) : clients.get('wy');
        assertCurrent();
        const recipe = wyRequest(path, data, client, c.account, weapi, options.token, options.vip);
        assertCurrent();
        const reply = await transport({ ...recipe,
          signal, dispatched: options.dispatched, json: !options.vip });
        assertCurrent();
        if (options.vip) reply.value = encryptedWyResponse(reply.value);
        if (!options.raw) try { wySuccess(reply.value, options); }
        catch (error) { if (error.code !== 'INVALID_RESPONSE') options.rejected?.(); throw error; }
        if (!entry.committed) await clients.acceptWy(reply.cookies, c.account, new URL(recipe.url).hostname);
        return options.response ? reply : reply.value;
      },
      async tx(module, method, data = {}, prepare = false, options = {}) {
        assertCurrent();
        const client = prepare ? await clients.prepare('tx', signal) : clients.get('tx');
        assertCurrent();
        const recipe = txRequest(module, method, data, client, c.account, options);
        const reply = await transport({ ...recipe, signal, dispatched: options.dispatched });
        assertCurrent();
        try { return txSuccess(reply.value); }
        catch (error) { if (error.code !== 'INVALID_RESPONSE') options.rejected?.(); throw error; }
      },
      async kg(path, data = {}, router, body, origin, salt, options = {}) {
        assertCurrent();
        const request = kgRequest(path, data, clients.get('kg'), c.account, router, body, origin, salt);
        if (options.headers) Object.assign(request.headers, options.headers);
        const reply = await transport({ ...request, signal, dispatched: options.dispatched });
        assertCurrent();
        if (reply.headers.get('ssa-code')) { options.rejected?.(); fail('VERIFICATION_REQUIRED'); }
        if (options.raw) return object(reply.value, 'INVALID_RESPONSE');
        try { return kgSuccess(reply.value); }
        catch (error) { if (error.code !== 'INVALID_RESPONSE') options.rejected?.(); throw error; }
      },
      async registerKg(device) { const client = await clients.registerKg(device, signal); assertCurrent(); return client; },
      async acceptKgAccount(before, device) { assertCurrent(); await clients.acceptKgAccount(before, device); assertCurrent(); },
      async acceptWyAccount(before, used, next) { assertCurrent(); await clients.acceptWyAccount(before, used, next); assertCurrent(); },
      async prepareTx() { const client = await clients.prepare('tx', signal); assertCurrent(); return client; },
      async token() {
        if (!tokenProvider) fail('SIGNATURE_REQUIRED');
        try { return await tokenProvider.get({ signal }); }
        catch (error) {
          if (signal.aborted) throw signal.reason;
          if (error.code === 'UPSTREAM_FORMAT') fail('INVALID_RESPONSE');
          if (['CLOSED', 'CANCELLED', 'TIMEOUT', 'NETWORK_ERROR', 'UPSTREAM_HTTP', 'INVALID_RESPONSE'].includes(error.code))
            fail(error.code);
          fail('SIGNATURE_REQUIRED');
        }
      },
      async cached(parts, action, ttl = 3600000, { shouldCache } = {}) {
        assertCurrent();
        const key = platformCache.key(platform, entry.account, parts);
        const value = await platformCache.run(key, {
          refresh: Boolean(params.refresh), signal, sessionCacheable: !entry.account || sessionCacheable.has(parts[0]),
          ttlMs: ttl, shouldCache,
        }, flightController => {
          const flightEntry = { ...entry, controller: flightController, committed: false, readback: null };
          flightEntries.add(flightEntry);
          flightEntry.work = Promise.resolve().then(() => action(context(flightEntry, { ...params, refresh: false })))
            .finally(() => flightEntries.delete(flightEntry));
          return flightEntry.work;
        });
        return cloneJSONValue(value);
      },
    };
    return c;
  }
  function request(payload, { signal } = {}) {
    if (closed) fail('CLOSED');
    object(payload, 'INVALID_REQUEST');
    const { platform, operation, params = {}, candidate } = payload;
    guardPlatform(platform); object(params, 'INVALID_REQUEST');
    if (candidate !== undefined && candidate !== null) object(candidate, 'INVALID_REQUEST');
    signal?.throwIfAborted();
    const startedAt = debug ? performance.now() : 0;
    const logCat = isAccountOperation(operation) ? 'music-account' : 'music-platform';
    const logSub = `${platform}.${operation}`;
    debug?.emit({
      level: 'debug',
      cat: logCat,
      sub: logSub,
      event: 'request.start',
      data: { platform, operation, params, candidate },
    });
    const action = Object.hasOwn(providers[platform], operation) ? providers[platform][operation] :
      Object.hasOwn(accounts.operations, operation) ? accounts.operations[operation] :
      Object.hasOwn(mutations.operations, operation) ? mutations.operations[operation] : undefined;
    if (typeof action !== 'function') fail('UNSUPPORTED');
    const controller = new AbortController(), session = sessions.get(platform);
    const entry = { platform, operation, controller, session, committed: false, readback: null,
      candidate: candidate !== undefined,
      account: candidate === undefined ? session : candidate === null ? null :
        { userId: scalar(candidate.userId), cookie: input(candidate.cookie) } };
    const timer = setTimeout(() => controller.abort(new MusicPlatformError('TIMEOUT')),
      platform === 'wy' && operation === 'sync.prepare' ? 60000 : 25000);
    const abort = () => {
      if (!entry.committed && (writes.has(operation) || false))
        controller.abort(new MusicPlatformError('CANCELLED'));
    };
    signal?.addEventListener('abort', abort, { once: true });
    active.add(entry);
    const work = Promise.resolve().then(async () => {
      await clients.ready;
      controller.signal.throwIfAborted();
      if (closed) fail('CLOSED');
      const c = context(entry, params);
      let value = await action(c, params);
      return value;
    })
      .then(value => {
        if (!entry.committed) controller.signal.throwIfAborted();
        if (entry.readback && (controller.signal.aborted || !entry.candidate && session !== sessions.get(platform))) {
          const readbackValue = controller.signal.reason?.code === 'TIMEOUT'
            ? { ...entry.readback, errorCode: entry.readback.errorCode ?? 'TIMEOUT' } : entry.readback;
          debug?.emit({
            level: 'debug',
            cat: logCat,
            sub: logSub,
            event: 'request.end',
            durationMs: debug ? performance.now() - startedAt : undefined,
            data: { platform, operation, readback: true, value: readbackValue },
          });
          return readbackValue;
        }
        debug?.emit({
          level: 'debug',
          cat: logCat,
          sub: logSub,
          event: 'request.end',
          durationMs: debug ? performance.now() - startedAt : undefined,
          data: { platform, operation, value },
        });
        return value;
      })
      .catch(error => {
        const failure = error instanceof MusicPlatformError ? error : new MusicPlatformError(errorCode(error));
        debug?.emit({
          level: 'warn',
          cat: logCat,
          sub: logSub,
          event: 'request.error',
          durationMs: debug ? performance.now() - startedAt : undefined,
          data: { platform, operation, code: failure.code, committed: entry.committed },
          error,
        });
        if (entry.readback) {
          const code = controller.signal.aborted ? errorCode(controller.signal.reason) : failure.code;
          return { ...entry.readback, errorCode: entry.readback.errorCode ??
            ((!entry.candidate && session !== sessions.get(platform)) || ['STALE_SESSION', 'CANCELLED', 'CLOSED'].includes(code)
              ? null : code) };
        }
        if (writes.has(operation) && operation !== 'sms.send')
          return { status: entry.committed ? 'unknown' : 'notSent', errorCode: failure.code };
        throw failure;
      })
      .finally(() => { clearTimeout(timer); signal?.removeEventListener('abort', abort); active.delete(entry); });
    entry.work = work;
    work.catch(() => {});
    if (!signal || writes.has(operation)) return work;
    // Catalog caller cancellation relinquishes only this subscriber, not admitted I/O.
    return new Promise((resolve, reject) => {
      const unsubscribe = () => reject(new MusicPlatformError('CANCELLED'));
      signal.addEventListener('abort', unsubscribe, { once: true });
      if (signal.aborted) unsubscribe();
      work.then(resolve, reject).finally(() => signal.removeEventListener('abort', unsubscribe)).catch(() => {});
    });
  }
  return Object.freeze({
    get ready() { return clients.ready; }, request, sessionUpdate,
    async clear(payload = {}) {
      if (closed) fail('CLOSED');
      object(payload, 'INVALID_REQUEST');
      const { platform } = payload;
      if (platform) guardPlatform(platform);
      if (platform) await accounts.invalidate(platform);
      else await Promise.all(Object.keys(providers).map(key => accounts.invalidate(key)));
      if (!platform || platform === 'wy') await xeapi.invalidate();
      invalidate(platform);
      debug?.emit({ level: 'info', cat: 'music-platform', sub: platform ?? 'all', event: 'cache.clear', data: { platform: platform ?? null } });
      return { cleared: true };
    },
    clearMemory() { return platformCache.clear(); },
    diagnostics() { const cache = platformCache.diagnostics(); return { closed, activeRequests: active.size, inFlightCacheReads: cache.inFlight, cacheEntries: cache.entries, cacheBytes: cache.bytes, cacheMaxEntries: 128, cacheCapacityBytes: 4 * 1024 * 1024, sessions: [...sessions.keys()] }; },
    close() {
      return closing ??= (async () => {
        closed = true; invalidate();
        // Dispatching an upstream mutation is not a local durable commit. Shutdown
        // cancels its transport too; the operation preserves its unknown receipt.
        const draining = [...active, ...flightEntries];
        for (const entry of draining) entry.controller.abort(new MusicPlatformError('CLOSED'));
        const subsystemResults = await Promise.allSettled([
          accounts.close(), xeapi.close(), clients.close(), transport.close(),
        ]);
        await Promise.allSettled(draining.map(entry => entry.work));
        mutations.close(); sessions.clear();
        const rejected = subsystemResults.find(item => item.status === 'rejected');
        if (rejected) throw rejected.reason;
      })();
    },
  });
}
