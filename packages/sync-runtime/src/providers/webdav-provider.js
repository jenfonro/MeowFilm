import { randomBytes, scryptSync, timingSafeEqual } from 'node:crypto';
import { posix } from 'node:path';
import { createTransport } from '@meowfilm/runtime-bridge/transport';
import { FILE_PULL_CONCURRENCY, mapBounded } from '../concurrency.js';
import { SyncError, fail, requireValue } from '../errors.js';
import {
  canonicalSha256,
  compareVersionStamp,
  joinRemotePath,
  normalizeEndpoint,
  normalizeRemotePath,
  validateMusicPlatform,
  validatePassword,
  validateQueuePlatform,
  validateSharedKey,
  validateUsername,
} from '../canonical-json.js';
import { singleLayout, webdavServerLayout } from '../file-engine/layout.js';
import {
  checkFileRemoteHasData,
  findMaxTrackEventSeq,
  pullTrackEvents,
  pushTrackEvents,
  readPlainJSON,
  writeDeviceCursor,
  writePlainJSON,
} from '../file-engine/events.js';
import { compactSnapshots, writeAuthoritativeSnapshot } from '../file-engine/compaction.js';
import {
  ensureSharedManifestIfMissing,
  writeSharedConfigWithCas,
} from '../file-engine/shared-cas.js';
import { inspectMigrationLock } from '../file-engine/migration-guard.js';
import { migrateWebDAVSubdir } from '../file-engine/migration.js';

const SCRYPT_N = 16384;
const SCRYPT_R = 8;
const SCRYPT_P = 1;
const SCRYPT_KEYLEN = 32;

function hashPasswordScrypt(password) {
  const salt = randomBytes(16);
  const derived = scryptSync(password, salt, SCRYPT_KEYLEN, { N: SCRYPT_N, r: SCRYPT_R, p: SCRYPT_P });
  return `scrypt$${SCRYPT_N}$${SCRYPT_R}$${SCRYPT_P}$${salt.toString('base64url')}$${derived.toString('base64url')}`;
}

function verifyPasswordScrypt(password, storedHash) {
  if (typeof storedHash !== 'string') return false;
  const parts = storedHash.split('$');
  if (parts.length !== 6 || parts[0] !== 'scrypt') return false;
  const N = Number(parts[1]), r = Number(parts[2]), p = Number(parts[3]);
  if (!Number.isSafeInteger(N) || !Number.isSafeInteger(r) || !Number.isSafeInteger(p)) return false;
  const salt = Buffer.from(parts[4], 'base64url');
  const expected = Buffer.from(parts[5], 'base64url');
  const actual = scryptSync(password, salt, expected.length, { N, r, p });
  return actual.length === expected.length && timingSafeEqual(actual, expected);
}

function unescapeXml(value) {
  return value.replace(/&(?:amp|lt|gt|quot|apos|#(\d+)|#x([0-9a-fA-F]+));/g, (raw, dec, hex) => {
    if (dec) return String.fromCodePoint(Number(dec));
    if (hex) return String.fromCodePoint(parseInt(hex, 16));
    return ({ '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&apos;': "'" })[raw] ?? raw;
  });
}

function parsePropfindXml(xmlText, requestPathname) {
  const entries = [];
  const normReqPath = requestPathname.replace(/\/+$/, '') || '/';
  const responseRe = /<(?:[a-zA-Z0-9_-]+:)?response\b[^>]*>([\s\S]*?)<\/(?:[a-zA-Z0-9_-]+:)?response>/gi;
  let match;
  while ((match = responseRe.exec(xmlText)) !== null) {
    const block = match[1];
    const hrefMatch = /<(?:[a-zA-Z0-9_-]+:)?href\b[^>]*>([\s\S]*?)<\/(?:[a-zA-Z0-9_-]+:)?href>/i.exec(block);
    if (!hrefMatch) continue;
    let href = unescapeXml(hrefMatch[1].trim());
    try {
      if (/^https?:\/\//i.test(href)) href = new URL(href).pathname;
    } catch { /* ignore */ }
    let decoded;
    try { decoded = decodeURIComponent(href); } catch { decoded = href; }
    const normHref = decoded.replace(/\/+$/, '') || '/';
    const isSelf = normHref === normReqPath;
    const isCollection = /<(?:[a-zA-Z0-9_-]+:)?collection\b/i.test(block);
    const sizeMatch = /<(?:[a-zA-Z0-9_-]+:)?getcontentlength\b[^>]*>(\d+)<\/(?:[a-zA-Z0-9_-]+:)?getcontentlength>/i.exec(block);
    const etagMatch = /<(?:[a-zA-Z0-9_-]+:)?getetag\b[^>]*>([\s\S]*?)<\/(?:[a-zA-Z0-9_-]+:)?getetag>/i.exec(block);
    const modMatch = /<(?:[a-zA-Z0-9_-]+:)?getlastmodified\b[^>]*>([\s\S]*?)<\/(?:[a-zA-Z0-9_-]+:)?getlastmodified>/i.exec(block);
    const name = posix.basename(normHref);
    entries.push({
      isSelf,
      name,
      isDir: isCollection,
      size: sizeMatch ? Number(sizeMatch[1]) : 0,
      etag: etagMatch ? unescapeXml(etagMatch[1].trim()) : '',
      modifiedMs: modMatch ? Date.parse(unescapeXml(modMatch[1].trim())) || 0 : 0,
    });
  }
  return entries;
}

function encodePathSegments(remotePath) {
  const normalized = normalizeRemotePath(remotePath);
  if (normalized === '/') return '/';
  return '/' + normalized.slice(1).split('/').map(seg => encodeURIComponent(seg)).join('/');
}

export function createWebDAVProvider({
  getProfile,
  saveProfile,
  getDomainCursor,
  setDomainCursor,
  listPeerCursors,
}) {
  const transport = createTransport({
    timeoutMs: 30_000,
    keepAlive: true,
    error: (code, meta) => new SyncError(code, { cause: meta?.cause }),
  });

  let lastCursorWriteMs = 0;
  let draining = false;
  let sharedOpTail = Promise.resolve();

  function serializeSharedOp(fn) {
    const work = sharedOpTail.then(fn, fn);
    sharedOpTail = work.catch(() => {});
    return work;
  }

  async function davConfig() {
    const profile = await getProfile();
    const endpoint = normalizeEndpoint(profile.endpoint);
    const authHeader = (profile.username || profile.password)
      ? `Basic ${Buffer.from(`${profile.username}:${profile.password}`, 'utf8').toString('base64')}`
      : '';
    return { profile, endpoint, authHeader };
  }

  async function davUrl(remotePath) {
    const { endpoint } = await davConfig();
    const encoded = encodePathSegments(remotePath);
    const url = new URL(`${endpoint}${encoded === '/' ? '/' : encoded}`);
    return { href: url.href, pathname: decodeURIComponent(url.pathname) };
  }

  async function davRequest(method, remotePath, { headers = {}, body, allowNotFound = false } = {}) {
    const { authHeader } = await davConfig();
    const { href, pathname } = await davUrl(remotePath);
    const reqHeaders = {
      ...(authHeader ? { Authorization: authHeader } : {}),
      ...headers,
    };
    const res = await transport.request({ url: href, method, headers: reqHeaders, body });
    if (res.status === 401) fail('AUTH_FAILED', { status: 401 });
    if (res.status === 403) fail('PERMISSION_DENIED', { status: 403 });
    if (res.status === 404) {
      if (allowNotFound) return { status: 404, headers: res.headers, body: Buffer.alloc(0), pathname };
      fail('NOT_FOUND', { status: 404 });
    }
    if (res.status === 412) fail('CAS_MISMATCH', { status: 412 });
    return { status: res.status, headers: res.headers, body: res.body, pathname };
  }

  const adapter = {
    async stat(remotePath) {
      const res = await davRequest('PROPFIND', remotePath, {
        headers: { Depth: '0', 'Content-Type': 'application/xml; charset=utf-8' },
        body: '<?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/><D:getetag/><D:getlastmodified/></D:prop></D:propfind>',
        allowNotFound: true,
      });
      if (res.status === 404) return { exists: false, isDir: false, size: 0, etag: '', modifiedMs: 0 };
      if (res.status < 200 || res.status >= 300) fail('UPSTREAM_ERROR', { status: res.status });
      const entries = parsePropfindXml(res.body.toString('utf8'), res.pathname);
      const self = entries.find(e => e.isSelf) ?? entries[0];
      if (!self) return { exists: true, isDir: false, size: 0, etag: '', modifiedMs: 0 };
      return { exists: true, isDir: self.isDir, size: self.size, etag: self.etag, modifiedMs: self.modifiedMs };
    },

    async listDir(remotePath) {
      const res = await davRequest('PROPFIND', remotePath, {
        headers: { Depth: '1', 'Content-Type': 'application/xml; charset=utf-8' },
        body: '<?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/><D:getetag/><D:getlastmodified/></D:prop></D:propfind>',
        allowNotFound: true,
      });
      if (res.status === 404) return [];
      if (res.status < 200 || res.status >= 300) fail('UPSTREAM_ERROR', { status: res.status });
      return parsePropfindXml(res.body.toString('utf8'), res.pathname)
        .filter(e => !e.isSelf && e.name.length > 0)
        .map(({ name, isDir, size, etag, modifiedMs }) => ({ name, isDir, size, etag, modifiedMs }));
    },

    async mkdir(remotePath) {
      const normalized = normalizeRemotePath(remotePath);
      if (normalized === '/') return;
      const parts = normalized.split('/').filter(Boolean);
      if (parts.length > 1) {
        const res = await davRequest('MKCOL', normalized, { allowNotFound: true });
        if ([200, 201, 204, 301, 405].includes(res.status)) return;
        if (res.status !== 409 && res.status !== 404) {
          const st = await this.stat(normalized).catch(() => null);
          if (st?.exists && st.isDir) return;
          fail('UPSTREAM_ERROR', { status: res.status });
        }
      }
      let cur = '';
      for (const part of parts) {
        cur += '/' + part;
        const res = await davRequest('MKCOL', cur);
        if (![200, 201, 204, 301, 405].includes(res.status)) {
          const st = await this.stat(cur).catch(() => null);
          if (!st?.exists || !st.isDir) fail('UPSTREAM_ERROR', { status: res.status });
        }
      }
    },

    async readBytes(remotePath) {
      const res = await davRequest('GET', remotePath, { allowNotFound: true });
      if (res.status === 404) return null;
      if (res.status < 200 || res.status >= 300) fail('UPSTREAM_ERROR', { status: res.status });
      return {
        bytes: res.body,
        etag: typeof res.headers?.etag === 'string' ? res.headers.etag : '',
      };
    },

    async writeBytes(remotePath, bytes, options = {}) {
      const normalized = normalizeRemotePath(remotePath);
      const dir = posix.dirname(normalized);
      if (dir && dir !== '/' && dir !== '.') {
        const st = await this.stat(dir).catch(() => null);
        if (!st?.exists) await this.mkdir(dir);
      }
      const headers = {
        'Content-Type': 'application/octet-stream',
        ...(options?.ifMatch ? { 'If-Match': options.ifMatch } : {}),
      };
      const res = await davRequest('PUT', normalized, { headers, body: bytes });
      if (res.status < 200 || res.status >= 300) fail('UPSTREAM_ERROR', { status: res.status });
      return { etag: typeof res.headers?.etag === 'string' ? res.headers.etag : '' };
    },

    async deletePath(remotePath) {
      const normalized = normalizeRemotePath(remotePath);
      if (normalized === '/') return;
      const res = await davRequest('DELETE', normalized, { allowNotFound: true });
      if (res.status !== 404 && (res.status < 200 || res.status >= 300)) {
        fail('UPSTREAM_ERROR', { status: res.status });
      }
    },
  };

  async function resolveContext() {
    const profile = await getProfile();
    if (profile.mode === 'single') {
      const layout = singleLayout(profile.basePath);
      return { profile, isServer: false, isAdmin: false, layout, personalRoot: layout.personalRoot };
    }
    // WebDAV server mode binds identity strictly to serverUsername (F6).
    const layout = webdavServerLayout(profile.basePath, profile.serverUsername);
    const isAdmin = profile.serverRole === 'admin';
    return { profile, isServer: true, isAdmin, layout, personalRoot: layout.personalRoot };
  }

  async function loadUsersDoc(layout) {
    const res = await readPlainJSON(adapter, layout.usersFile);
    requireValue(res?.value && typeof res.value === 'object' && typeof res.value.users === 'object', 'NOT_INITIALIZED');
    return { doc: res.value, etag: res.etag };
  }

  async function saveUsersDoc(layout, doc, etag) {
    await writePlainJSON(adapter, layout.usersFile, doc, etag ? { ifMatch: etag } : undefined);
  }

  /**
   * R1-13: Re-verify current WebDAV server user against remote users.json (existence, password hash, and live role).
   * Prevents deleted or demoted users from continuing to read/write or execute admin actions with stale local serverRole.
   */
  async function verifyServerUser({ requireAdmin = false } = {}) {
    const profile = await getProfile();
    if (profile.mode !== 'server') {
      if (requireAdmin) fail('FORBIDDEN');
      return { role: 'none', username: '' };
    }
    const layout = webdavServerLayout(profile.basePath, profile.serverUsername);
    const { doc, etag } = await loadUsersDoc(layout);
    const record = Object.hasOwn(doc.users, profile.serverUsername) ? doc.users[profile.serverUsername] : null;
    if (!record) {
      fail('ACCOUNT_IDENTITY_CHANGED', { message: 'WebDAV server user was deleted' });
    }
    if (!verifyPasswordScrypt(profile.serverPassword, record.passwordHash)) {
      fail('AUTH_FAILED', { message: 'WebDAV server user credentials are no longer valid' });
    }
    const liveRole = record.role === 'admin' ? 'admin' : 'user';
    if (liveRole !== profile.serverRole) {
      await saveProfile({ serverRole: liveRole });
    }
    if (requireAdmin && liveRole !== 'admin') {
      fail('FORBIDDEN');
    }
    return { username: record.username, role: liveRole, layout, doc, etag };
  }

  return Object.freeze({
    kind: 'webdav',
    beginDrain() { draining = true; },
    isDraining() { return draining; },
    clearCache() {},
    getClockSkewMs() { return 0; },

    async probeServer() {
      const profile = await getProfile();
      // Verify WebDAV connectivity first
      const rootStat = await adapter.stat(normalizeRemotePath(profile.basePath || '/'));
      if (profile.mode === 'single') {
        const layout = singleLayout(profile.basePath);
        const st = await adapter.stat(layout.root);
        return { initialized: st.exists, mode: 'single', rootReachable: rootStat.exists };
      }
      const layout = webdavServerLayout(profile.basePath);
      // S1-06 (#9): Propagate non-404 I/O and parse errors (404 returns null cleanly).
      const meta = await readPlainJSON(adapter, layout.serverMeta);
      const users = await readPlainJSON(adapter, layout.usersFile);
      return { initialized: Boolean(meta?.value && users?.value), mode: 'server', rootReachable: rootStat.exists };
    },

    async initializeServer({ mode = 'server', username, password }) {
      const profile = await getProfile();
      if (mode === 'single') {
        const layout = singleLayout(profile.basePath);
        await adapter.mkdir(layout.eventsDir);
        await adapter.mkdir(layout.snapshotsDir);
        await adapter.mkdir(layout.cursorsDir);
        await adapter.mkdir(layout.queuesDir);
        await saveProfile({ mode: 'single', serverRole: 'none' });
        return { initialized: true, mode: 'single' };
      }
      validateUsername(username);
      validatePassword(password);
      const layout = webdavServerLayout(profile.basePath, username);
      // S1-06 (#9): Propagate non-404 read errors instead of treating them as uninitialized!
      const existing = await readPlainJSON(adapter, layout.serverMeta);
      if (existing?.value) fail('ALREADY_INITIALIZED');

      const nowMs = Date.now();
      await adapter.mkdir(layout.sharedDir);
      await adapter.mkdir(layout.sharedCookiesDir);
      await adapter.mkdir(layout.userDir(username));
      await ensureSharedManifestIfMissing(adapter, layout.sharedDir, layout.sharedManifest);

      const usersDoc = {
        version: 1,
        users: {
          [username]: {
            username,
            role: 'admin',
            passwordHash: hashPasswordScrypt(password),
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
          },
        },
      };
      await writePlainJSON(adapter, layout.usersFile, usersDoc);
      await writePlainJSON(adapter, layout.serverMeta, {
        version: 1,
        mode: 'server',
        createdAtMs: nowMs,
      });
      await saveProfile({
        mode: 'server',
        serverUsername: username,
        serverPassword: password,
        serverRole: 'admin',
      });
      return { initialized: true, mode: 'server', role: 'admin', user: { username, role: 'admin' } };
    },

    async authenticate({ serverUsername, serverPassword } = {}) {
      const profile = await getProfile();
      // Confirm WebDAV endpoint & credentials work
      await adapter.stat(normalizeRemotePath(profile.basePath || '/'));
      if (profile.mode === 'single') {
        return { mode: 'single', role: 'none' };
      }
      const userKey = serverUsername ?? profile.serverUsername;
      const pwd = serverPassword ?? profile.serverPassword;
      validateUsername(userKey);
      validatePassword(pwd);
      const layout = webdavServerLayout(profile.basePath, userKey);
      const { doc } = await loadUsersDoc(layout);
      const record = Object.hasOwn(doc.users, userKey) ? doc.users[userKey] : null;
      if (!record || !verifyPasswordScrypt(pwd, record.passwordHash)) {
        fail('INVALID_CREDENTIALS');
      }
      const role = record.role === 'admin' ? 'admin' : 'user';
      await saveProfile({ serverRole: role });
      return { mode: 'server', role, user: { username: record.username, role } };
    },

    async changeOwnPassword({ oldPassword, newPassword }) {
      const { profile, isServer, layout } = await resolveContext();
      requireValue(isServer, 'UNSUPPORTED_OPERATION');
      validatePassword(oldPassword);
      validatePassword(newPassword);
      const { doc, etag } = await loadUsersDoc(layout);
      const record = Object.hasOwn(doc.users, profile.serverUsername) ? doc.users[profile.serverUsername] : null;
      if (!record || !verifyPasswordScrypt(oldPassword, record.passwordHash)) {
        fail('INVALID_CREDENTIALS');
      }
      const nowMs = Date.now();
      doc.users[profile.serverUsername] = {
        ...record,
        passwordHash: hashPasswordScrypt(newPassword),
        updatedAtMs: nowMs,
      };
      await saveUsersDoc(layout, doc, etag);
      await saveProfile({ serverPassword: newPassword });
      return { updated: true, updatedAtMs: nowMs };
    },

    async verifySession() {
      const res = await verifyServerUser({ requireAdmin: false });
      return { username: res.username, role: res.role };
    },

    async listUsers() {
      const { doc } = await verifyServerUser({ requireAdmin: true });
      return Object.values(doc.users)
        .map(u => ({
          username: u.username,
          role: u.role === 'admin' ? 'admin' : 'user',
          createdAtMs: u.createdAtMs ?? 0,
          updatedAtMs: u.updatedAtMs ?? 0,
        }))
        .sort((a, b) => a.username.localeCompare(b.username));
    },

    async createUser({ username, password, role = 'user' }) {
      const { layout, doc, etag } = await verifyServerUser({ requireAdmin: true });
      validateUsername(username);
      validatePassword(password);
      requireValue(role === 'admin' || role === 'user', 'INVALID_REQUEST');

      const lower = username.toLowerCase();
      if (Object.keys(doc.users).some(k => k.toLowerCase() === lower)) {
        fail('USER_ALREADY_EXISTS', { details: { username } });
      }
      // G5: Clean any residual user directory before creating fresh empty directory.
      const userDir = layout.userDir(username);
      const existingDir = await adapter.stat(userDir);
      if (existingDir?.exists) {
        await adapter.deletePath(userDir);
      }
      await adapter.mkdir(userDir);

      const nowMs = Date.now();
      doc.users[username] = {
        username,
        role,
        passwordHash: hashPasswordScrypt(password),
        createdAtMs: nowMs,
        updatedAtMs: nowMs,
      };
      await saveUsersDoc(layout, doc, etag);
      return { username, role, createdAtMs: nowMs, updatedAtMs: nowMs };
    },

    async updateUser(username, { password, role }) {
      const { layout, doc, etag } = await verifyServerUser({ requireAdmin: true });
      validateUsername(username);
      const existing = Object.hasOwn(doc.users, username) ? doc.users[username] : null;
      requireValue(existing, 'NOT_FOUND');

      const hasRole = role !== undefined && role !== null;
      const hasPassword = password !== undefined && password !== null;
      if (hasRole) {
        requireValue(role === 'admin' || role === 'user', 'INVALID_REQUEST');
        if (existing.role === 'admin' && role !== 'admin') {
          const adminCount = Object.values(doc.users).filter(u => u.role === 'admin').length;
          if (adminCount <= 1) fail('LAST_ADMIN');
        }
      }
      if (hasPassword) validatePassword(password);
      requireValue(hasPassword || hasRole, 'INVALID_REQUEST');

      const nowMs = Date.now();
      doc.users[username] = {
        ...existing,
        ...(hasRole ? { role } : {}),
        ...(hasPassword ? { passwordHash: hashPasswordScrypt(password) } : {}),
        updatedAtMs: nowMs,
      };
      await saveUsersDoc(layout, doc, etag);
      return { username, role: doc.users[username].role, createdAtMs: existing.createdAtMs, updatedAtMs: nowMs };
    },

    async deleteUser(username) {
      const { username: selfUsername, layout, doc, etag } = await verifyServerUser({ requireAdmin: true });
      validateUsername(username);
      if (username === selfUsername) fail('CANNOT_DELETE_SELF');
      const existing = Object.hasOwn(doc.users, username) ? doc.users[username] : null;
      requireValue(existing, 'NOT_FOUND');
      if (existing.role === 'admin') {
        const adminCount = Object.values(doc.users).filter(u => u.role === 'admin').length;
        if (adminCount <= 1) fail('LAST_ADMIN');
      }

      delete doc.users[username];
      await saveUsersDoc(layout, doc, etag);

      // G5: Recursively delete target user's directory and shared music-cookies file.
      await adapter.deletePath(layout.userDir(username));
      await adapter.deletePath(layout.userMusicCookiesPath(username));
      return { deleted: true, username };
    },

    async checkRemoteHasData() {
      if (draining) fail('CANCELLED');
      const { personalRoot } = await resolveContext();
      return checkFileRemoteHasData(adapter, personalRoot, { shouldStop: () => draining });
    },

    async pushEvents({ deviceId, events = [] }) {
      const { isServer, personalRoot } = await resolveContext();
      // S1-06 (#9): Re-verify server user existence & password against users.json before writing!
      if (isServer) await verifyServerUser({ requireAdmin: false });
      if (!events.length) {
        return { pushedCount: 0, lastSeq: 0, cursorWrittenAtMs: lastCursorWriteMs };
      }
      const storedSeq = (await getDomainCursor('file.local_event_seq'))?.remoteCursor;
      let lastSeq = storedSeq && /^\d+$/.test(storedSeq) ? Number(storedSeq) : 0;
      // S1-04 (#11): When local event cursor is 0, scan own track max seqTo to avoid range collision.
      if (lastSeq === 0) {
        lastSeq = await findMaxTrackEventSeq(adapter, personalRoot, deviceId);
        if (lastSeq > 0) {
          await setDomainCursor('file.local_event_seq', String(lastSeq));
        }
      }
      const startSeq = lastSeq + 1;
      // R1-06: Write real local peerCursors to cursors/<deviceId>.json.
      const peerCursors = listPeerCursors ? await listPeerCursors() : {};
      const result = await pushTrackEvents(adapter, personalRoot, {
        deviceId,
        events,
        startSeq,
        peerCursors,
        lastCursorWriteMs,
      });
      lastCursorWriteMs = result.cursorWrittenAtMs;
      if (result.pushedCount > 0) {
        await setDomainCursor('file.local_event_seq', String(result.lastSeq));
      }
      return result;
    },

    async writeAuthoritativeUseLocal({ deviceId, records = [] }) {
      const { isServer, personalRoot } = await resolveContext();
      if (isServer) await verifyServerUser({ requireAdmin: false });
      return writeAuthoritativeSnapshot(adapter, personalRoot, { deviceId, records });
    },

    async pullEvents({ deviceId, peerCursors = {}, localReplaceEpoch = 0, includeSelf = false }) {
      if (draining) fail('CANCELLED');
      const { personalRoot } = await resolveContext();
      const result = await pullTrackEvents(adapter, personalRoot, {
        deviceId,
        peerCursors,
        localReplaceEpoch,
        includeSelf,
        shouldStop: () => draining,
      });
      if (draining) fail('CANCELLED');
      // R1-06: Read-only devices also report their throttled cursor watermark so compaction respects active readers.
      const storedSeq = (await getDomainCursor('file.local_event_seq'))?.remoteCursor;
      const lastEventSeq = storedSeq && /^\d+$/.test(storedSeq) ? Number(storedSeq) : 0;
      lastCursorWriteMs = await writeDeviceCursor(adapter, personalRoot, {
        deviceId,
        peerCursors,
        lastEventSeq,
        lastCursorWriteMs,
      }).catch(() => lastCursorWriteMs);
      if (result.totalEventFiles >= 20) {
        await compactSnapshots(adapter, personalRoot, { deviceId }).catch(() => {});
      }
      return result;
    },

    async readSharedManifest() {
      const { layout } = await resolveContext();
      const res = await readPlainJSON(adapter, layout.sharedManifest);
      return { notModified: false, etag: res?.etag ?? '', manifest: res?.value ?? null };
    },

    async readSharedConfig(key) {
      validateSharedKey(key);
      const { layout } = await resolveContext();
      const res = await readPlainJSON(adapter, layout.sharedConfigPath(key));
      return { notModified: false, etag: res?.etag ?? '', config: res?.value ?? null };
    },

    async writeSharedConfig(key, { expectedSha256 = null, data }) {
      validateSharedKey(key);
      await verifyServerUser({ requireAdmin: true });
      const { profile, layout } = await resolveContext();
      return serializeSharedOp(() => writeSharedConfigWithCas(adapter, {
        sharedDir: layout.sharedDir,
        manifestPath: layout.sharedManifest,
        lockPath: layout.sharedLock,
        configPath: layout.sharedConfigPath(key),
        key,
        expectedSha256,
        data,
        updatedBy: profile.serverUsername,
        deviceId: profile.deviceId,
      }));
    },

    async readSharedMusicCookies() {
      if (draining) fail('CANCELLED');
      const { isServer, layout } = await resolveContext();
      if (!isServer) return { notModified: false, etag: '', serverTimeMs: Date.now(), cookies: [] };
      const nowMs = Date.now();
      const entries = await adapter.listDir(layout.sharedCookiesDir);
      const jsonEntries = entries.filter(entry => !entry.isDir && entry.name.endsWith('.json'));
      const loadedDocs = await mapBounded(jsonEntries, FILE_PULL_CONCURRENCY, async entry =>
        readPlainJSON(adapter, joinRemotePath(layout.sharedCookiesDir, entry.name)),
      { shouldStop: () => draining });
      const cookies = [];
      for (let i = 0; i < jsonEntries.length; i++) {
        const entry = jsonEntries[i];
        const snap = loadedDocs[i]?.value;
        if (!snap || !Array.isArray(snap.accounts)) continue;
        const ownerUsername = snap.ownerUsername || entry.name.replace(/\.json$/, '');
        for (const acc of snap.accounts) {
          if ((acc.vipExpiresAtMs ?? 0) > nowMs) {
            cookies.push({
              ownerUsername,
              platform: acc.platform,
              accountId: acc.accountId,
              label: acc.label ?? '',
              cookie: acc.cookie,
              vipExpiresAtMs: acc.vipExpiresAtMs,
              updatedAtMs: acc.updatedAtMs ?? snap.updatedAtMs ?? nowMs,
            });
          }
        }
      }
      cookies.sort((a, b) =>
        a.platform.localeCompare(b.platform) ||
        (b.vipExpiresAtMs - a.vipExpiresAtMs) ||
        (b.updatedAtMs - a.updatedAtMs) ||
        a.ownerUsername.localeCompare(b.ownerUsername));
      return {
        notModified: false,
        etag: canonicalSha256(cookies),
        serverTimeMs: nowMs,
        cookies,
      };
    },

    async writeOwnMusicCookies({ deviceId, updatedAtMs, accounts }) {
      requireValue(Array.isArray(accounts), 'INVALID_REQUEST');
      for (const acc of accounts) validateMusicPlatform(acc?.platform);
      const { profile, isServer, layout } = await resolveContext();
      requireValue(isServer && profile.serverUsername, 'INVALID_REQUEST');
      // S1-06 (#9): Re-verify server user existence & password against users.json before writing!
      await verifyServerUser({ requireAdmin: false });
      const nowMs = Date.now();
      const filePath = layout.userMusicCookiesPath(profile.serverUsername);
      const nextSnap = {
        ownerUsername: profile.serverUsername,
        updatedAtMs: updatedAtMs ?? nowMs,
        deviceId,
        accounts: accounts.filter(a => (a.vipExpiresAtMs ?? 0) > nowMs),
      };
      // F8: skip overwriting if remote snapshot has a strictly newer (updatedAtMs, deviceId).
      const existing = await readPlainJSON(adapter, filePath);
      if (existing?.value && compareVersionStamp(nextSnap, existing.value) < 0) {
        return { appliedCount: 0, unchanged: true, stale: true };
      }
      await adapter.mkdir(layout.sharedCookiesDir);
      await writePlainJSON(adapter, filePath, nextSnap, existing?.etag ? { ifMatch: existing.etag } : undefined);
      return { appliedCount: nextSnap.accounts.length, unchanged: false, stale: false };
    },

    async readQueues({ summaryOnly = false } = {}) {
      const { layout } = await resolveContext();
      const platforms = ['ios', 'windows'];
      const loaded = await mapBounded(platforms, 2, async platform =>
        readPlainJSON(adapter, joinRemotePath(layout.queuesDir, `${platform}.json`)),
      { shouldStop: () => draining });
      const queues = { ios: null, windows: null };
      for (let i = 0; i < platforms.length; i++) {
        const res = loaded[i];
        if (!res?.value || typeof res.value !== 'object') continue;
        if (summaryOnly) {
          const { payload: _omit, ...summary } = res.value;
          queues[platforms[i]] = summary;
        } else {
          queues[platforms[i]] = res.value;
        }
      }
      return { notModified: false, etag: '', serverTimeMs: Date.now(), queues };
    },

    async writeQueue(platform, payload) {
      validateQueuePlatform(platform);
      const { isServer, layout } = await resolveContext();
      // S1-06 (#9): Re-verify server user existence & password against users.json before writing!
      if (isServer) await verifyServerUser({ requireAdmin: false });
      await adapter.mkdir(layout.queuesDir);
      const sha256 = canonicalSha256(payload);
      const doc = { ...payload, platform, sha256 };
      await writePlainJSON(adapter, joinRemotePath(layout.queuesDir, `${platform}.json`), doc);
      return { platform, sha256, updatedAtMs: payload.updatedAtMs ?? Date.now(), unchanged: false };
    },

    async checkMigrationLock() {
      const { profile, isServer, layout } = await resolveContext();
      if (!isServer) return { status: 'none', lock: null };
      return inspectMigrationLock(adapter, layout.migrationLock, profile.deviceId);
    },

    async migrateServerSubdir({ newBasePath }) {
      await verifyServerUser({ requireAdmin: true });
      const { profile } = await resolveContext();
      const result = await migrateWebDAVSubdir({
        adapter,
        oldBasePath: profile.basePath,
        newBasePath,
        deviceId: profile.deviceId,
      });
      await saveProfile({ basePath: normalizeRemotePath(newBasePath) });
      return result;
    },

    async close() {
      await transport.close();
    },
  });
}
