import { gzipSync } from 'node:zlib';
import { createTransport } from '@meowfilm/runtime-bridge/transport';
import { SyncError, fail, object, requireValue } from '../errors.js';
import {
  canonicalJSONString,
  normalizeEndpoint,
  validateMusicPlatform,
  validatePassword,
  validateQueuePlatform,
  validateSharedKey,
  validateUsername,
} from '../canonical-json.js';

const MAX_REQUEST_BYTES = 4 * 1024 * 1024;
const MAX_BATCH_UNCOMPRESSED_BYTES = 3 * 1024 * 1024;
const MAX_BATCH_EVENTS = 500;
const GZIP_MIN_BYTES = 1024;

const HTTP_ERROR_CODES = new Set([
  'INVALID_REQUEST',
  'INVALID_SHARED_KEY',
  'INVALID_PLATFORM',
  'INVALID_CREDENTIALS',
  'UNAUTHORIZED',
  'TOKEN_EXPIRED',
  'FORBIDDEN',
  'NOT_FOUND',
  'NOT_INITIALIZED',
  'ALREADY_INITIALIZED',
  'USER_ALREADY_EXISTS',
  'CANNOT_DELETE_SELF',
  'LAST_ADMIN',
  'CAS_MISMATCH',
  'PAYLOAD_TOO_LARGE',
  'INTERNAL_ERROR',
]);

function mapStatusToFallbackCode(status) {
  if (status === 400) return 'INVALID_REQUEST';
  if (status === 401) return 'UNAUTHORIZED';
  if (status === 403) return 'FORBIDDEN';
  if (status === 404) return 'NOT_FOUND';
  if (status === 409) return 'CONFLICT';
  if (status === 413) return 'PAYLOAD_TOO_LARGE';
  return 'UPSTREAM_ERROR';
}

function parseErrorBody(body, status) {
  try {
    const parsed = JSON.parse(body.toString('utf8'));
    const err = parsed?.error;
    if (object(err) && typeof err.code === 'string' && HTTP_ERROR_CODES.has(err.code)) {
      return new SyncError(err.code, {
        message: typeof err.message === 'string' ? err.message : err.code,
        details: object(err.details) ? err.details : undefined,
        status,
      });
    }
  } catch { /* fall through */ }
  return new SyncError(mapStatusToFallbackCode(status), { status });
}

function parseJsonResponse(body) {
  if (!body || body.length === 0) return null;
  try {
    return JSON.parse(body.toString('utf8'));
  } catch {
    fail('UPSTREAM_FORMAT', { message: 'Invalid JSON response from HTTP sync server' });
  }
}

export function splitPushBatches(deviceId, events, baseFlags = {}) {
  if (!events.length) return [];
  const batches = [];
  let current = [];
  const overheadBytes = Buffer.byteLength(JSON.stringify({ deviceId, ...baseFlags, events: [] }), 'utf8');
  let currentBytes = overheadBytes;

  for (const ev of events) {
    const evBytes = Buffer.byteLength(JSON.stringify(ev), 'utf8') + 1;
    if (evBytes + overheadBytes > MAX_BATCH_UNCOMPRESSED_BYTES) {
      fail('PAYLOAD_TOO_LARGE', { details: { maxBytes: MAX_BATCH_UNCOMPRESSED_BYTES } });
    }
    if (current.length >= MAX_BATCH_EVENTS || (current.length > 0 && currentBytes + evBytes > MAX_BATCH_UNCOMPRESSED_BYTES)) {
      batches.push(current);
      current = [];
      currentBytes = overheadBytes;
    }
    current.push(ev);
    currentBytes += evBytes;
  }
  if (current.length) batches.push(current);
  return batches;
}

export function createHttpProvider({
  getProfile,
  saveProfile,
  getDomainCursor,
  setDomainCursor,
  deleteDomainCursor,
}) {
  // Never pass debug logger directly to transport so passwords/tokens/cookies never leak to logs.
  const transport = createTransport({
    timeoutMs: 30_000,
    keepAlive: true,
    error: (code, meta) => new SyncError(code, { cause: meta?.cause }),
  });

  // In-memory ETag cache keyed by full path + query string (e.g. "/v1/sync/queues?summaryOnly=1").
  const etagCache = new Map();
  let clockSkewMs = 0;
  let reloginInFlight = null;
  let draining = false;

  function clearCache() {
    etagCache.clear();
  }

  function getClockSkewMs() {
    return clockSkewMs;
  }

  function updateClockSkew(status, data) {
    // G8: ONLY update clockSkewMs from HTTP 200 responses carrying integer serverTimeMs.
    if (status === 200 && object(data) && Number.isSafeInteger(data.serverTimeMs)) {
      clockSkewMs = data.serverTimeMs - Date.now();
    }
  }

  async function baseUrl() {
    const profile = await getProfile();
    return normalizeEndpoint(profile.endpoint);
  }

  async function rawRequest({ method = 'GET', pathAndQuery, bodyObj, auth = true, useEtag = false, tokenOverride, signal }) {
    const endpoint = await baseUrl();
    const url = `${endpoint}${pathAndQuery}`;
    const headers = {
      Accept: 'application/json',
      'Accept-Encoding': 'gzip',
    };

    if (auth) {
      const profile = await getProfile();
      const token = tokenOverride ?? profile.cachedToken;
      if (token) headers.Authorization = `Bearer ${token}`;
    }

    const cached = useEtag ? etagCache.get(pathAndQuery) : undefined;
    if (useEtag && cached?.etag) {
      headers['If-None-Match'] = cached.etag;
    }

    let bodyBytes;
    if (bodyObj !== undefined) {
      const rawJson = Buffer.from(canonicalJSONString(bodyObj), 'utf8');
      if (rawJson.byteLength > MAX_REQUEST_BYTES) {
        fail('PAYLOAD_TOO_LARGE', { details: { maxBytes: MAX_REQUEST_BYTES } });
      }
      headers['Content-Type'] = 'application/json; charset=utf-8';
      if (rawJson.byteLength >= GZIP_MIN_BYTES) {
        const compressed = gzipSync(rawJson);
        if (compressed.byteLength < rawJson.byteLength && compressed.byteLength <= MAX_REQUEST_BYTES) {
          headers['Content-Encoding'] = 'gzip';
          bodyBytes = compressed;
        } else {
          bodyBytes = rawJson;
        }
      } else {
        bodyBytes = rawJson;
      }
    }

    const res = await transport.request({
      url,
      method,
      headers,
      body: bodyBytes,
      signal,
    });

    if (res.status === 304) {
      const resEtag = typeof res.headers?.etag === 'string' ? res.headers.etag : (cached?.etag ?? '');
      return {
        status: 304,
        notModified: true,
        etag: resEtag,
        data: cached?.data ?? null,
      };
    }

    if (res.status === 204) {
      return { status: 204, notModified: false, etag: '', data: null };
    }

    if (res.status < 200 || res.status >= 300) {
      throw parseErrorBody(res.body, res.status);
    }

    const data = parseJsonResponse(res.body);
    const resEtag = typeof res.headers?.etag === 'string' ? res.headers.etag : '';
    updateClockSkew(res.status, data);
    if (useEtag && resEtag) {
      etagCache.set(pathAndQuery, { etag: resEtag, data });
    }
    return { status: res.status, notModified: false, etag: resEtag, data };
  }

  async function reloginSingleFlight(failedToken) {
    if (reloginInFlight) return reloginInFlight;
    reloginInFlight = (async () => {
      const profile = await getProfile();
      if (failedToken !== undefined && profile.cachedToken && profile.cachedToken !== failedToken) {
        return profile.cachedToken;
      }
      if (!profile.username || !profile.password) {
        await saveProfile({ cachedToken: '' });
        fail('AUTH_FAILED', { message: 'Missing credentials for HTTP re-login' });
      }
      let res;
      try {
        res = await rawRequest({
          method: 'POST',
          pathAndQuery: '/v1/auth/login',
          bodyObj: { username: profile.username, password: profile.password },
          auth: false,
        });
      } catch (error) {
        if (error?.code === 'INVALID_CREDENTIALS') {
          await saveProfile({ cachedToken: '' });
          fail('AUTH_FAILED', { message: 'Invalid credentials on HTTP re-login' });
        }
        throw error;
      }
      const loginData = res.data;
      requireValue(object(loginData) && typeof loginData.token === 'string' && object(loginData.user) && typeof loginData.user.userId === 'string', 'UPSTREAM_FORMAT');
      const storedUserId = (await getDomainCursor('http.user_id'))?.remoteCursor ?? '';
      // R1-17: On an enabled profile, missing or mismatched http.user_id is treated as ACCOUNT_IDENTITY_CHANGED!
      if ((profile.enabled && !storedUserId) || (storedUserId && storedUserId !== loginData.user.userId)) {
        await saveProfile({ cachedToken: '' });
        fail('ACCOUNT_IDENTITY_CHANGED', { message: 'Account userId missing or changed on server' });
      }
      await setDomainCursor('http.user_id', loginData.user.userId);
      await saveProfile({
        cachedToken: loginData.token,
        serverRole: loginData.user.role === 'admin' ? 'admin' : 'user',
      });
      return loginData.token;
    })().finally(() => {
      reloginInFlight = null;
    });
    return reloginInFlight;
  }

  async function authedRequest(options) {
    let token = '';
    try {
      const profile = await getProfile();
      token = profile.cachedToken || '';
      if (!token) {
        token = await reloginSingleFlight('');
      }
      return await rawRequest({ ...options, auth: true, tokenOverride: token });
    } catch (error) {
      if (error?.status === 401 && (error.code === 'TOKEN_EXPIRED' || error.code === 'UNAUTHORIZED')) {
        const nextToken = await reloginSingleFlight(token);
        return rawRequest({ ...options, auth: true, tokenOverride: nextToken });
      }
      throw error;
    }
  }

  return Object.freeze({
    kind: 'http',
    beginDrain() { draining = true; },
    isDraining() { return draining; },
    clearCache,
    getClockSkewMs,

    // 1. GET /v1/health
    async probeServer() {
      const res = await rawRequest({ method: 'GET', pathAndQuery: '/v1/health', auth: false });
      requireValue(object(res.data), 'UPSTREAM_FORMAT');
      return {
        status: res.data.status ?? 'ok',
        version: String(res.data.version ?? '1'),
        initialized: Boolean(res.data.initialized),
        mode: res.data.mode ?? null,
        serverTimeMs: res.data.serverTimeMs ?? Date.now(),
      };
    },

    // 2. POST /v1/setup
    async initializeServer({ mode = 'server', username, password }) {
      requireValue(mode === 'single' || mode === 'server', 'INVALID_REQUEST');
      validateUsername(username);
      validatePassword(password);
      const res = await rawRequest({
        method: 'POST',
        pathAndQuery: '/v1/setup',
        bodyObj: { mode, username, password },
        auth: false,
      });
      const data = res.data;
      requireValue(object(data) && typeof data.token === 'string' && object(data.user) && typeof data.user.userId === 'string', 'UPSTREAM_FORMAT');
      await setDomainCursor('http.user_id', data.user.userId);
      await saveProfile({
        mode: data.mode === 'single' ? 'single' : 'server',
        username,
        password,
        cachedToken: data.token,
        serverRole: data.user.role === 'admin' ? 'admin' : 'user',
      });
      return data;
    },

    // 3. POST /v1/auth/login
    async authenticate({ username, password }) {
      validateUsername(username);
      validatePassword(password);
      const res = await rawRequest({
        method: 'POST',
        pathAndQuery: '/v1/auth/login',
        bodyObj: { username, password },
        auth: false,
      });
      const data = res.data;
      requireValue(object(data) && typeof data.token === 'string' && object(data.user) && typeof data.user.userId === 'string', 'UPSTREAM_FORMAT');
      await setDomainCursor('http.user_id', data.user.userId);
      await saveProfile({
        cachedToken: data.token,
        serverRole: data.user.role === 'admin' ? 'admin' : 'user',
      });
      return data;
    },

    // 4. GET /v1/auth/me
    async getMe() {
      const res = await authedRequest({ method: 'GET', pathAndQuery: '/v1/auth/me' });
      return res.data;
    },

    // R1-17: Verify live session identity (http.user_id) and refresh serverRole from GET /v1/auth/me.
    async verifySession() {
      const profile = await getProfile();
      const storedUserId = (await getDomainCursor('http.user_id'))?.remoteCursor ?? '';
      if (profile.enabled && !storedUserId) {
        await saveProfile({ cachedToken: '' });
        fail('ACCOUNT_IDENTITY_CHANGED', { message: 'Missing persisted http.user_id for enabled profile' });
      }
      const data = await this.getMe();
      requireValue(object(data) && object(data.user) && typeof data.user.userId === 'string', 'UPSTREAM_FORMAT');
      if (storedUserId && storedUserId !== data.user.userId) {
        await saveProfile({ cachedToken: '' });
        fail('ACCOUNT_IDENTITY_CHANGED', { message: 'Account userId changed on server' });
      }
      const nextRole = data.user.role === 'admin' ? 'admin' : 'user';
      if (nextRole !== profile.serverRole) {
        await saveProfile({ serverRole: nextRole });
      }
      return { userId: data.user.userId, username: data.user.username, role: nextRole };
    },

    // 5. POST /v1/auth/password (token remains valid!)
    async changeOwnPassword({ oldPassword, newPassword }) {
      validatePassword(oldPassword);
      validatePassword(newPassword);
      const res = await authedRequest({
        method: 'POST',
        pathAndQuery: '/v1/auth/password',
        bodyObj: { oldPassword, newPassword },
      });
      await saveProfile({ password: newPassword });
      return res.data;
    },

    // 6. GET /v1/admin/users
    async listUsers() {
      const res = await authedRequest({ method: 'GET', pathAndQuery: '/v1/admin/users' });
      requireValue(object(res.data) && Array.isArray(res.data.users), 'UPSTREAM_FORMAT');
      return res.data.users;
    },

    // 7. POST /v1/admin/users
    async createUser({ username, password, role = 'user' }) {
      validateUsername(username);
      validatePassword(password);
      requireValue(role === 'admin' || role === 'user', 'INVALID_REQUEST');
      const res = await authedRequest({
        method: 'POST',
        pathAndQuery: '/v1/admin/users',
        bodyObj: { username, password, role },
      });
      return res.data?.user ?? res.data;
    },

    // 8. PUT /v1/admin/users/{username}
    async updateUser(username, { password, role }) {
      validateUsername(username);
      const bodyObj = {};
      if (password !== undefined && password !== null) {
        validatePassword(password);
        bodyObj.password = password;
      }
      if (role !== undefined && role !== null) {
        requireValue(role === 'admin' || role === 'user', 'INVALID_REQUEST');
        bodyObj.role = role;
      }
      requireValue(Object.keys(bodyObj).length > 0, 'INVALID_REQUEST');
      const res = await authedRequest({
        method: 'PUT',
        pathAndQuery: `/v1/admin/users/${encodeURIComponent(username)}`,
        bodyObj,
      });
      return res.data?.user ?? res.data;
    },

    // 9. DELETE /v1/admin/users/{username}
    async deleteUser(username) {
      validateUsername(username);
      const res = await authedRequest({
        method: 'DELETE',
        pathAndQuery: `/v1/admin/users/${encodeURIComponent(username)}`,
      });
      etagCache.delete('/v1/shared/manifest');
      etagCache.delete('/v1/shared/music-cookies');
      return res.data;
    },

    // 10. GET /v1/shared/manifest
    async readSharedManifest() {
      const res = await authedRequest({ method: 'GET', pathAndQuery: '/v1/shared/manifest', useEtag: true });
      return { notModified: res.notModified, etag: res.etag, manifest: res.data };
    },

    // 11. GET /v1/shared/{key}
    async readSharedConfig(key) {
      validateSharedKey(key);
      try {
        const res = await authedRequest({
          method: 'GET',
          pathAndQuery: `/v1/shared/${encodeURIComponent(key)}`,
          useEtag: true,
        });
        return { notModified: res.notModified, etag: res.etag, config: res.data };
      } catch (error) {
        if (error?.code === 'NOT_FOUND') return { notModified: false, etag: '', config: null };
        throw error;
      }
    },

    // 12. PUT /v1/shared/{key}
    async writeSharedConfig(key, { expectedSha256 = null, data }) {
      validateSharedKey(key);
      const res = await authedRequest({
        method: 'PUT',
        pathAndQuery: `/v1/shared/${encodeURIComponent(key)}`,
        bodyObj: { expectedSha256, data },
      });
      etagCache.delete('/v1/shared/manifest');
      etagCache.delete(`/v1/shared/${encodeURIComponent(key)}`);
      return res.data;
    },

    // 13. GET /v1/shared/music-cookies
    async readSharedMusicCookies() {
      if (draining) fail('CANCELLED');
      const res = await authedRequest({
        method: 'GET',
        pathAndQuery: '/v1/shared/music-cookies',
        useEtag: true,
      });
      return {
        notModified: res.notModified,
        etag: res.etag,
        serverTimeMs: res.data?.serverTimeMs ?? (Date.now() + clockSkewMs),
        cookies: Array.isArray(res.data?.cookies) ? res.data.cookies : [],
      };
    },

    // 14. PUT /v1/me/music-cookies
    async writeOwnMusicCookies({ deviceId, updatedAtMs, accounts }) {
      requireValue(Array.isArray(accounts), 'INVALID_REQUEST');
      for (const acc of accounts) {
        validateMusicPlatform(acc?.platform);
      }
      const res = await authedRequest({
        method: 'PUT',
        pathAndQuery: '/v1/me/music-cookies',
        bodyObj: { deviceId, updatedAtMs, accounts },
      });
      etagCache.delete('/v1/shared/manifest');
      etagCache.delete('/v1/shared/music-cookies');
      return res.data;
    },

    // 15. POST /v1/sync/push
    async pushEvents({ deviceId, events = [], replaceAll = false, forceOverwrite = false, pruneMissingBeforeSeq = null }) {
      requireValue(Array.isArray(events) && events.length <= MAX_BATCH_EVENTS, 'INVALID_REQUEST');
      const bodyObj = {
        deviceId,
        replaceAll: Boolean(replaceAll),
        forceOverwrite: Boolean(forceOverwrite),
        pruneMissingBeforeSeq: Number.isSafeInteger(pruneMissingBeforeSeq) && pruneMissingBeforeSeq > 0 ? pruneMissingBeforeSeq : null,
        events,
      };
      const res = await authedRequest({ method: 'POST', pathAndQuery: '/v1/sync/push', bodyObj });
      return res.data;
    },

    /**
     * G3 + R1-03 multi-batch authoritative use_local overwrite:
     * - N <= 1: single push with replaceAll=true, forceOverwrite=true.
     * - N > 1: pre-persists http.replace_anchor_seq = probeLatestSeq + 1 BEFORE batch 1,
     *   reuses the same fixed anchorSeq on retry, sends pruneMissingBeforeSeq after all batches succeed,
     *   and returns anchorSeq so caller sets lastServerSeq = Math.max(0, anchorSeq - 1) and deletes
     *   http.replace_anchor_seq ONLY AFTER writeQueue + final saveProfile succeed!
     */
    async pushUseLocalBatches({ deviceId, events = [], probeLatestSeq }) {
      const batches = splitPushBatches(deviceId, events, { replaceAll: false, forceOverwrite: true, pruneMissingBeforeSeq: null });
      if (batches.length <= 1) {
        const res = await this.pushEvents({
          deviceId,
          events: batches[0] ?? [],
          replaceAll: true,
          forceOverwrite: true,
          pruneMissingBeforeSeq: null,
        });
        return {
          latestSeq: res.latestSeq ?? 0,
          anchorSeq: null,
          multiBatch: false,
          serverTimeMs: res.serverTimeMs ?? Date.now(),
        };
      }

      // Multi-batch (N > 1): reuse existing persisted anchorSeq if retrying, else pre-persist BEFORE batch 1.
      const storedAnchor = (await getDomainCursor('http.replace_anchor_seq'))?.remoteCursor;
      let anchorSeq = storedAnchor && /^\d+$/.test(storedAnchor) ? Number(storedAnchor) : 0;
      if (anchorSeq <= 0) {
        requireValue(
          Number.isSafeInteger(probeLatestSeq) && probeLatestSeq >= 0,
          'INITIAL_PROBE_REQUIRED',
          { message: 'Valid probeLatestSeq required before multi-batch overwrite' },
        );
        anchorSeq = probeLatestSeq + 1;
        await setDomainCursor('http.replace_anchor_seq', String(anchorSeq));
      }

      let latestSeq = 0;
      let serverTimeMs = Date.now();
      for (const batch of batches) {
        const res = await this.pushEvents({
          deviceId,
          events: batch,
          replaceAll: false,
          forceOverwrite: true,
          pruneMissingBeforeSeq: null,
        });
        latestSeq = res.latestSeq ?? latestSeq;
        serverTimeMs = res.serverTimeMs ?? serverTimeMs;
      }

      const pruneRes = await this.pushEvents({
        deviceId,
        events: [],
        replaceAll: false,
        forceOverwrite: false,
        pruneMissingBeforeSeq: anchorSeq,
      });
      latestSeq = pruneRes.latestSeq ?? latestSeq;
      serverTimeMs = pruneRes.serverTimeMs ?? serverTimeMs;
      return { latestSeq, anchorSeq, multiBatch: true, serverTimeMs };
    },

    // 16. GET /v1/sync/pull (single page)
    async pullPage({ deviceId, sinceSeq = 0, limit = 200, excludeSelf = true, cursorKey = null }) {
      const params = new URLSearchParams({
        deviceId,
        sinceSeq: String(sinceSeq),
        limit: String(limit),
        excludeSelf: excludeSelf ? '1' : '0',
      });
      if (cursorKey) params.set('cursorKey', cursorKey);
      const res = await authedRequest({ method: 'GET', pathAndQuery: `/v1/sync/pull?${params.toString()}` });
      return res.data;
    },

    /**
     * Full pull helper:
     * - If snapshot triggers, anchors page 1 latestSeq as snapshotBaseSeq, fetches all snapshot pages,
     *   then immediately follows up with delta from snapshotBaseSeq!
     * - If delta, loops until hasMore === false advancing nextSeq (handles empty events with hasMore=true).
     */
    async pullEvents({ deviceId, sinceSeq = 0, limit = 200, excludeSelf = true }) {
      const first = await this.pullPage({ deviceId, sinceSeq, limit, excludeSelf });
      if (first.mode === 'snapshot') {
        const snapshotBaseSeq = first.latestSeq ?? 0;
        const records = [...(first.records ?? [])];
        let cursorKey = first.nextCursorKey ?? null;
        let hasMore = Boolean(first.hasMore);
        let serverTimeMs = first.serverTimeMs ?? Date.now();
        while (hasMore && cursorKey) {
          const page = await this.pullPage({ deviceId, sinceSeq, limit, excludeSelf, cursorKey });
          records.push(...(page.records ?? []));
          cursorKey = page.nextCursorKey ?? null;
          hasMore = Boolean(page.hasMore);
          serverTimeMs = page.serverTimeMs ?? serverTimeMs;
        }
        // Immediately follow with delta starting at snapshotBaseSeq.
        const deltaEvents = [];
        let nextSeq = snapshotBaseSeq;
        let latestSeq = snapshotBaseSeq;
        let deltaHasMore = true;
        while (deltaHasMore) {
          const page = await this.pullPage({ deviceId, sinceSeq: nextSeq, limit, excludeSelf });
          if (page.mode !== 'delta') break;
          deltaEvents.push(...(page.events ?? []));
          nextSeq = page.nextSeq ?? nextSeq;
          latestSeq = page.latestSeq ?? latestSeq;
          serverTimeMs = page.serverTimeMs ?? serverTimeMs;
          deltaHasMore = Boolean(page.hasMore);
          if (!deltaHasMore) break;
        }
        return {
          mode: 'snapshot',
          fullReplace: true,
          snapshotBaseSeq,
          records,
          events: deltaEvents,
          nextSeq,
          latestSeq,
          serverTimeMs,
        };
      }

      const events = [...(first.events ?? [])];
      let nextSeq = first.nextSeq ?? sinceSeq;
      let latestSeq = first.latestSeq ?? nextSeq;
      let hasMore = Boolean(first.hasMore);
      let serverTimeMs = first.serverTimeMs ?? Date.now();
      while (hasMore) {
        const page = await this.pullPage({ deviceId, sinceSeq: nextSeq, limit, excludeSelf });
        if (page.mode === 'snapshot') {
          // Rare mid-pull pruning escalation -> restart full pull from current nextSeq.
          return this.pullEvents({ deviceId, sinceSeq: nextSeq, limit, excludeSelf });
        }
        events.push(...(page.events ?? []));
        const advanced = page.nextSeq ?? nextSeq;
        if (advanced <= nextSeq && !page.events?.length) break;
        nextSeq = advanced;
        latestSeq = page.latestSeq ?? latestSeq;
        serverTimeMs = page.serverTimeMs ?? serverTimeMs;
        hasMore = Boolean(page.hasMore);
      }
      return {
        mode: 'delta',
        fullReplace: false,
        records: [],
        events,
        nextSeq,
        latestSeq,
        serverTimeMs,
      };
    },

    // First-connect remote data check (zero cursor side-effect: sinceSeq=0 & limit=1)
    async checkRemoteHasData({ deviceId }) {
      const [pull, queuesRes] = await Promise.all([
        this.pullPage({ deviceId, sinceSeq: 0, limit: 1, excludeSelf: false }),
        this.readQueues({ summaryOnly: true }),
      ]);
      const queues = queuesRes.queues ?? { ios: null, windows: null };
      const hasNonEmptyQueue = (queues.ios != null && queues.ios.trackCount > 0) ||
        (queues.windows != null && queues.windows.trackCount > 0);
      const hasRecords = pull.mode === 'snapshot' && Array.isArray(pull.records) && pull.records.length > 0;
      return {
        hasData: hasRecords || hasNonEmptyQueue,
        hasRecords,
        hasNonEmptyQueue,
        latestSeq: pull.latestSeq ?? 0,
        queues,
      };
    },

    // 17. GET /v1/sync/queues
    async readQueues({ summaryOnly = false } = {}) {
      const pathAndQuery = `/v1/sync/queues?summaryOnly=${summaryOnly ? '1' : '0'}`;
      const res = await authedRequest({ method: 'GET', pathAndQuery, useEtag: true });
      return {
        notModified: res.notModified,
        etag: res.etag,
        serverTimeMs: res.data?.serverTimeMs ?? (Date.now() + clockSkewMs),
        queues: res.data?.queues ?? { ios: null, windows: null },
      };
    },

    // 18. PUT /v1/sync/queues/{platform}
    async writeQueue(platform, payload) {
      validateQueuePlatform(platform);
      const res = await authedRequest({
        method: 'PUT',
        pathAndQuery: `/v1/sync/queues/${platform}`,
        bodyObj: payload,
      });
      etagCache.delete('/v1/sync/queues?summaryOnly=1');
      etagCache.delete('/v1/sync/queues?summaryOnly=0');
      return res.data;
    },

    async checkMigrationLock() {
      return { status: 'none', lock: null };
    },

    async close() {
      clearCache();
      await transport.close();
    },
  });
}
