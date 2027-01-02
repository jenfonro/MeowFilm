import { posix } from 'node:path';
import { createTransport } from '@meowfilm/runtime-bridge/transport';
import { FILE_WRITE_CONCURRENCY, mapBounded } from '../concurrency.js';
import { SyncError, fail, object, requireValue } from '../errors.js';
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
import { openlistAdminLayout, openlistUserLayout, singleLayout } from '../file-engine/layout.js';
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
  copySharedDirContents,
  ensureSharedManifestIfMissing,
  updateSharedManifestMusicCookiesUnlocked,
  withSharedLock,
  writeSharedConfigWithCas,
} from '../file-engine/shared-cas.js';
import { inspectMigrationLock } from '../file-engine/migration-guard.js';
import { migrateOpenListSubdir } from '../file-engine/migration.js';

// OpenList user permissions inside locked base_path: see_hides(1) | mkdir/upload(8) | rename(16) | move(32) | copy(64) | remove(128) = 249.
const MANAGED_USER_PERMISSION = 249;
const COPY_TASK_TIMEOUT_MS = 120_000;
const INBOX_COOKIE_FILE_RE = /^music-cookies-([a-zA-Z0-9._-]+)-(\d+)\.json$/;

function splitParentAndName(remotePath) {
  const normalized = normalizeRemotePath(remotePath);
  const dir = posix.dirname(normalized);
  const name = posix.basename(normalized);
  return { dir: dir === '.' ? '/' : dir, name };
}

function parseJson(body) {
  try {
    return JSON.parse(body.toString('utf8'));
  } catch {
    fail('UPSTREAM_FORMAT', { message: 'Invalid JSON response from OpenList' });
  }
}

export function createOpenListProvider({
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

  let reloginInFlight = null;
  let lastCursorWriteMs = 0;
  let draining = false;
  let sharedOpTail = Promise.resolve();

  function serializeSharedOp(fn) {
    const work = sharedOpTail.then(fn, fn);
    sharedOpTail = work.catch(() => {});
    return work;
  }

  async function endpointBase() {
    const profile = await getProfile();
    return normalizeEndpoint(profile.endpoint);
  }

  async function loginOnce(username, password) {
    const base = await endpointBase();
    const res = await transport.request({
      url: `${base}/api/auth/login`,
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username, password }),
    });
    if (res.status < 200 || res.status >= 300) {
      fail(res.status === 401 ? 'AUTH_FAILED' : 'UPSTREAM_ERROR', { status: res.status });
    }
    const parsed = parseJson(res.body);
    if (parsed?.code !== 200 || typeof parsed?.data?.token !== 'string' || !parsed.data.token) {
      const code = parsed?.code === 400 || parsed?.code === 401 || /password|user/i.test(String(parsed?.message ?? ''))
        ? 'INVALID_CREDENTIALS' : 'AUTH_FAILED';
      fail(code, { message: parsed?.message || 'OpenList login failed' });
    }
    return parsed.data.token;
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
        fail('AUTH_FAILED', { message: 'Missing OpenList credentials' });
      }
      try {
        const token = await loginOnce(profile.username, profile.password);
        await saveProfile({ cachedToken: token });
        return token;
      } catch (error) {
        if (error?.code === 'INVALID_CREDENTIALS' || error?.code === 'AUTH_FAILED') {
          await saveProfile({ cachedToken: '' });
        }
        throw error;
      }
    })().finally(() => {
      reloginInFlight = null;
    });
    return reloginInFlight;
  }

  async function apiRequest({ method = 'GET', path, bodyObj, rawBody, extraHeaders = {}, allowNotFound = false }) {
    const run = async token => {
      const base = await endpointBase();
      const headers = {
        Authorization: token,
        ...extraHeaders,
      };
      let body = rawBody;
      if (bodyObj !== undefined) {
        headers['Content-Type'] = 'application/json';
        body = JSON.stringify(bodyObj);
      }
      return transport.request({
        url: `${base}${path}`,
        method,
        headers,
        body,
      });
    };

    const profile = await getProfile();
    let token = profile.cachedToken || '';
    if (!token) token = await reloginSingleFlight('');

    let res = await run(token);
    let parsed = res.body?.length ? (() => { try { return JSON.parse(res.body.toString('utf8')); } catch { return null; } })() : null;
    if (res.status === 401 || parsed?.code === 401) {
      token = await reloginSingleFlight(token);
      res = await run(token);
      parsed = res.body?.length ? (() => { try { return JSON.parse(res.body.toString('utf8')); } catch { return null; } })() : null;
    }

    if (res.status === 404 || parsed?.code === 404 || parsed?.code === 500 && /object not found|not exist/i.test(String(parsed?.message ?? ''))) {
      if (allowNotFound) return null;
      fail('NOT_FOUND', { message: parsed?.message || 'Not found on OpenList' });
    }
    if (res.status === 403 || parsed?.code === 403) {
      fail('PERMISSION_DENIED', { message: parsed?.message || 'Forbidden on OpenList' });
    }
    if (res.status < 200 || res.status >= 300 || !object(parsed) || parsed.code !== 200) {
      fail('UPSTREAM_ERROR', { message: parsed?.message || `OpenList error ${parsed?.code ?? res.status}` });
    }
    return parsed.data;
  }

  async function getMeRaw() {
    const data = await apiRequest({ method: 'GET', path: '/api/me' });
    requireValue(object(data), 'UPSTREAM_FORMAT');
    // R1-11: Strictly accept only OpenList admin (role == 2) or standard user (role == 0).
    if (data.role !== 2 && data.role !== 0) {
      fail('FORBIDDEN', { message: `Unsupported OpenList user role: ${String(data.role)}` });
    }
    return data;
  }

  async function waitCopyTasksDone(srcDir, dstDir, names) {
    const normDst = normalizeRemotePath(dstDir);
    await apiRequest({
      method: 'POST',
      path: '/api/fs/copy',
      bodyObj: { src_dir: normalizeRemotePath(srcDir), dst_dir: normDst, names },
    });
    const deadline = Date.now() + COPY_TASK_TIMEOUT_MS;
    while (Date.now() < deadline) {
      // R1-10: Never swallow /api/task/copy/undone errors into "done"!
      const undone = await apiRequest({ method: 'GET', path: '/api/task/copy/undone' });
      const list = Array.isArray(undone) ? undone : [];
      const stillRunning = list.some(task => {
        const nameStr = String(task?.name ?? '');
        return names.some(n => nameStr.includes(n));
      });
      if (!stillRunning) {
        // Verify each copied top-level entry actually exists in dstDir (<= 4 entries).
        const stats = await Promise.all(names.map(name => adapter.stat(joinRemotePath(normDst, name))));
        for (let i = 0; i < names.length; i++) {
          if (!stats[i].exists) {
            fail('MIGRATION_FAILED', { message: `OpenList copy did not produce target entry: ${names[i]}` });
          }
        }
        return;
      }
      await new Promise(resolve => setTimeout(resolve, 400));
    }
    fail('TIMEOUT', { message: 'OpenList /api/fs/copy task timed out' });
  }

  // Low-level FileAdapter backed by OpenList REST /api/fs/*
  const adapter = {
    async stat(remotePath) {
      const data = await apiRequest({
        method: 'POST',
        path: '/api/fs/get',
        bodyObj: { path: normalizeRemotePath(remotePath) },
        allowNotFound: true,
      });
      if (!data) return { exists: false, isDir: false, size: 0, etag: '', modifiedMs: 0 };
      return {
        exists: true,
        isDir: Boolean(data.is_dir),
        size: Number(data.size ?? 0),
        etag: '',
        modifiedMs: data.modified ? Date.parse(data.modified) || 0 : 0,
        rawUrl: typeof data.raw_url === 'string' ? data.raw_url : '',
      };
    },

    async listDir(remotePath) {
      const data = await apiRequest({
        method: 'POST',
        path: '/api/fs/list',
        bodyObj: { path: normalizeRemotePath(remotePath), page: 1, per_page: 0, refresh: true },
        allowNotFound: true,
      });
      const content = Array.isArray(data?.content) ? data.content : [];
      return content.map(item => ({
        name: String(item.name ?? ''),
        isDir: Boolean(item.is_dir),
        size: Number(item.size ?? 0),
        modifiedMs: item.modified ? Date.parse(item.modified) || 0 : 0,
      })).filter(item => item.name.length > 0);
    },

    async mkdir(remotePath) {
      const normalized = normalizeRemotePath(remotePath);
      if (normalized === '/') return;
      const parts = normalized.split('/').filter(Boolean);
      if (parts.length > 1) {
        try {
          await apiRequest({ method: 'POST', path: '/api/fs/mkdir', bodyObj: { path: normalized } });
          return;
        } catch (error) {
          if (error?.code === 'UPSTREAM_ERROR' || error?.code === 'PERMISSION_DENIED') {
            const st = await this.stat(normalized).catch(() => null);
            if (st?.exists && st.isDir) return;
          }
          if (error?.code !== 'NOT_FOUND' && error?.code !== 'UPSTREAM_ERROR') {
            throw error;
          }
        }
      }
      let cur = '';
      for (const part of parts) {
        cur += '/' + part;
        try {
          await apiRequest({ method: 'POST', path: '/api/fs/mkdir', bodyObj: { path: cur } });
        } catch (error) {
          // Ignore already-exists errors during recursive mkdir.
          if (error?.code !== 'UPSTREAM_ERROR' && error?.code !== 'PERMISSION_DENIED') throw error;
          const st = await this.stat(cur).catch(() => null);
          if (!st?.exists || !st.isDir) throw error;
        }
      }
    },

    async readBytes(remotePath) {
      const info = await this.stat(remotePath);
      if (!info.exists || info.isDir) return null;
      const base = await endpointBase();
      const profile = await getProfile();
      const downloadUrl = info.rawUrl || `${base}/d${encodeURI(normalizeRemotePath(remotePath))}`;
      // R1-16: Only send OpenList Authorization token when downloadUrl is strictly same-origin with endpoint!
      let sameOrigin = false;
      try {
        sameOrigin = new URL(downloadUrl).origin === new URL(base).origin;
      } catch {
        sameOrigin = false;
      }
      const res = await transport.request({
        url: downloadUrl,
        method: 'GET',
        headers: (sameOrigin && profile.cachedToken) ? { Authorization: profile.cachedToken } : {},
        follow: 5,
      });
      if (res.status === 404) return null;
      if (res.status < 200 || res.status >= 300) {
        fail('UPSTREAM_ERROR', { status: res.status });
      }
      return { bytes: res.body, etag: '' };
    },

    async writeBytes(remotePath, bytes) {
      const normalized = normalizeRemotePath(remotePath);
      const { dir } = splitParentAndName(normalized);
      if (dir !== '/') {
        const dirStat = await this.stat(dir).catch(() => null);
        if (!dirStat?.exists) await this.mkdir(dir);
      }
      await apiRequest({
        method: 'PUT',
        path: '/api/fs/put',
        rawBody: bytes,
        extraHeaders: {
          'File-Path': encodeURIComponent(normalized),
          'Content-Type': 'application/octet-stream',
          'As-Task': 'false',
        },
      });
      return { etag: '' };
    },

    async deletePath(remotePath) {
      const normalized = normalizeRemotePath(remotePath);
      if (normalized === '/') return;
      const { dir, name } = splitParentAndName(normalized);
      await apiRequest({
        method: 'POST',
        path: '/api/fs/remove',
        bodyObj: { dir, names: [name] },
        allowNotFound: true,
      });
    },

    async copyFiles(srcDir, dstDir, names) {
      if (!names.length) return;
      // BUG-05: Real OpenList /api/fs/copy rejects existing target files with 403 ("file [...] exists").
      // Use direct read + overwrite PUT (/api/fs/put) for 100% idempotent updates with no missing-file window.
      const normSrc = normalizeRemotePath(srcDir);
      const normDst = normalizeRemotePath(dstDir);
      await this.mkdir(normDst);
      const dataNames = names.filter(name => name !== 'manifest.json');
      const hasManifest = names.includes('manifest.json');
      await mapBounded(dataNames, FILE_WRITE_CONCURRENCY, async name => {
        const srcPath = joinRemotePath(normSrc, name);
        const loaded = await this.readBytes(srcPath);
        if (!loaded) {
          fail('NOT_FOUND', { message: `Missing source file during copy: ${srcPath}` });
        }
        await this.writeBytes(joinRemotePath(normDst, name), loaded.bytes);
      });
      if (hasManifest) {
        const srcPath = joinRemotePath(normSrc, 'manifest.json');
        const loaded = await this.readBytes(srcPath);
        if (!loaded) {
          fail('NOT_FOUND', { message: `Missing source file during copy: ${srcPath}` });
        }
        await this.writeBytes(joinRemotePath(normDst, 'manifest.json'), loaded.bytes);
      }
    },
  };

  async function resolveContext() {
    const profile = await getProfile();
    if (profile.mode === 'single') {
      const layout = singleLayout(profile.basePath);
      return { profile, isServer: false, isAdmin: false, layout, personalRoot: layout.personalRoot };
    }
    const isAdmin = profile.serverRole === 'admin';
    const layout = isAdmin ? openlistAdminLayout(profile.basePath) : openlistUserLayout();
    return { profile, isServer: true, isAdmin, layout, personalRoot: layout.personalRoot };
  }

  /**
   * Managed user hard criterion (F6 + R1-11):
   * Jointly requires u.role === 0 AND user.base_path === normalizeRemotePath(<serverRoot>/users/<username>).
   */
  async function listAllOpenListUsersRaw() {
    const data = await apiRequest({ method: 'GET', path: '/api/admin/user/list' });
    // S1-05 (#8): Enforce array shape; never silently treat malformed response as empty user list.
    if (!Array.isArray(data?.content)) {
      fail('UPSTREAM_FORMAT', { message: 'OpenList /api/admin/user/list did not return content array' });
    }
    return data.content;
  }

  async function listManagedUsersInternal(basePath) {
    const layout = openlistAdminLayout(basePath);
    const content = await listAllOpenListUsersRaw();
    return content
      .filter(u => {
        if (!u || typeof u.username !== 'string' || typeof u.base_path !== 'string') return false;
        if (u.role !== 0) return false;
        return normalizeRemotePath(u.base_path) === normalizeRemotePath(layout.userDir(u.username));
      })
      .map(u => ({
        id: u.id,
        username: u.username,
        role: 'user',
        basePath: normalizeRemotePath(u.base_path),
        permission: u.permission,
        disabled: Boolean(u.disabled),
        raw: u,
      }));
  }

  async function distributeSharedToManagedUsers(layout, filenames) {
    const users = await listManagedUsersInternal(layout.serverRoot);
    if (!users.length) return;
    let targetNames;
    if (filenames && filenames.length) {
      targetNames = filenames;
    } else {
      const entries = await adapter.listDir(layout.sharedDir);
      targetNames = entries
        .filter(e => !e.isDir && e.name !== '_shared_lock.json' && e.name !== '_migration_lock.json')
        .map(e => e.name);
    }
    if (!targetNames.length) return;
    // BUG-05: Read each shared file once from _shared/ and overwrite PUT to every managed user's shared/ dir (manifest.json last).
    const dataNames = targetNames.filter(name => name !== 'manifest.json');
    const hasManifest = targetNames.includes('manifest.json');
    const orderedNames = hasManifest ? [...dataNames, 'manifest.json'] : dataNames;
    const blobs = await mapBounded(orderedNames, FILE_WRITE_CONCURRENCY, async name => {
      const srcPath = joinRemotePath(layout.sharedDir, name);
      const loaded = await adapter.readBytes(srcPath);
      if (!loaded) {
        fail('NOT_FOUND', { message: `Missing shared file during distribution: ${srcPath}` });
      }
      return { name, bytes: loaded.bytes };
    });
    await mapBounded(users, FILE_WRITE_CONCURRENCY, async user => {
      const dstDir = layout.userSharedDir(user.username);
      await adapter.mkdir(dstDir);
      for (const { name, bytes } of blobs) {
        await adapter.writeBytes(joinRemotePath(dstDir, name), bytes);
      }
    });
  }

  // R1-12: Propagate non-NOT_FOUND read/parse errors on music-cookies.json (only null means file missing).
  async function readAndMergeAdminCookies(layout) {
    const doc = await readPlainJSON(adapter, layout.sharedMusicCookies);
    const byOwner = (doc?.value?.byOwner && typeof doc.value.byOwner === 'object')
      ? { ...doc.value.byOwner }
      : {};
    return byOwner;
  }

  // Must be called inside withSharedLock(layout.sharedLock) (R1-12).
  async function writeAndDistributeAdminCookiesUnlocked(layout, byOwner, nowMs) {
    const flatCookies = [];
    for (const [ownerUsername, snap] of Object.entries(byOwner)) {
      const list = Array.isArray(snap?.accounts) ? snap.accounts : [];
      for (const acc of list) {
        if ((acc.vipExpiresAtMs ?? 0) > nowMs) {
          flatCookies.push({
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
    flatCookies.sort((a, b) =>
      a.platform.localeCompare(b.platform) ||
      (b.vipExpiresAtMs - a.vipExpiresAtMs) ||
      (b.updatedAtMs - a.updatedAtMs) ||
      a.ownerUsername.localeCompare(b.ownerUsername));
    const sha256 = canonicalSha256(flatCookies);
    await writePlainJSON(adapter, layout.sharedMusicCookies, {
      version: 1,
      sha256,
      updatedAtMs: nowMs,
      byOwner,
      cookies: flatCookies,
    });
    await updateSharedManifestMusicCookiesUnlocked(adapter, {
      manifestPath: layout.sharedManifest,
      musicCookiesSha256: sha256,
    });
    await distributeSharedToManagedUsers(layout, ['music-cookies.json', 'manifest.json']);
    return { sha256, cookies: flatCookies };
  }

  return Object.freeze({
    kind: 'openlist',
    beginDrain() { draining = true; },
    isDraining() { return draining; },
    clearCache() {},
    getClockSkewMs() { return 0; },

    async authenticate({ username, password }) {
      const token = await loginOnce(username, password);
      await saveProfile({ cachedToken: token });
      const me = await getMeRaw();
      const role = me.role === 2 ? 'admin' : 'user';
      await saveProfile({ serverRole: role });
      return { token, user: { username: me.username, role, basePath: me.base_path } };
    },

    async verifySession() {
      const profile = await getProfile();
      const me = await getMeRaw();
      const role = me.role === 2 ? 'admin' : 'user';
      if (role !== profile.serverRole) {
        await saveProfile({ serverRole: role });
      }
      return { username: me.username, role };
    },

    async probeServer() {
      const profile = await getProfile();
      const me = await getMeRaw();
      const role = me.role === 2 ? 'admin' : 'user';
      await saveProfile({ serverRole: role });
      if (profile.mode === 'single') {
        const layout = singleLayout(profile.basePath);
        const st = await adapter.stat(layout.root);
        return { initialized: st.exists, mode: 'single', role, user: me };
      }
      if (role === 'admin') {
        const layout = openlistAdminLayout(profile.basePath);
        const meta = await readPlainJSON(adapter, layout.serverMeta);
        return { initialized: Boolean(meta?.value), mode: 'server', role, user: me };
      }
      // Standard user probes relative '/' paths: /shared/manifest.json or /self/
      const userLayout = openlistUserLayout();
      const manifestStat = await adapter.stat(userLayout.sharedManifest);
      const selfStat = await adapter.stat(userLayout.personalRoot);
      return { initialized: Boolean(manifestStat?.exists || selfStat?.exists), mode: 'server', role, user: me };
    },

    async initializeServer({ mode = 'server' } = {}) {
      const profile = await getProfile();
      const me = await getMeRaw();
      if (mode === 'single') {
        const layout = singleLayout(profile.basePath);
        await adapter.mkdir(layout.eventsDir);
        await adapter.mkdir(layout.snapshotsDir);
        await adapter.mkdir(layout.cursorsDir);
        await adapter.mkdir(layout.queuesDir);
        await saveProfile({ mode: 'single', serverRole: me.role === 2 ? 'admin' : 'user' });
        return { initialized: true, mode: 'single' };
      }
      // Server mode requires real OpenList admin (role == 2).
      requireValue(me.role === 2, 'PERMISSION_DENIED', { message: 'OpenList admin role (role == 2) is required to initialize server mode' });
      const layout = openlistAdminLayout(profile.basePath);
      await adapter.mkdir(layout.adminDir);
      await adapter.mkdir(layout.sharedDir);
      await adapter.mkdir(layout.usersDir);
      await adapter.mkdir(layout.personalRoot);
      // Create empty _shared/manifest.json ONLY if missing (F6).
      await ensureSharedManifestIfMissing(adapter, layout.sharedDir, layout.sharedManifest);
      const existingMeta = await readPlainJSON(adapter, layout.serverMeta);
      if (!existingMeta?.value) {
        await writePlainJSON(adapter, layout.serverMeta, {
          version: 1,
          mode: 'server',
          adminUsername: me.username,
          createdAtMs: Date.now(),
        });
      }
      await saveProfile({ mode: 'server', serverRole: 'admin' });
      return { initialized: true, mode: 'server', role: 'admin' };
    },

    async changeOwnPassword({ newPassword }) {
      validatePassword(newPassword);
      const me = await getMeRaw();
      await apiRequest({
        method: 'POST',
        path: '/api/me/update',
        bodyObj: { username: me.username, password: newPassword },
      });
      await saveProfile({ password: newPassword });
      return { updated: true, updatedAtMs: Date.now() };
    },

    async listUsers() {
      const { profile, isAdmin } = await resolveContext();
      requireValue(isAdmin, 'FORBIDDEN');
      const users = await listManagedUsersInternal(profile.basePath);
      return users.map(({ username, role, basePath }) => ({ username, role, basePath }));
    },

    async createUser({ username, password }) {
      const { profile, isAdmin, layout } = await resolveContext();
      requireValue(isAdmin, 'FORBIDDEN');
      validateUsername(username);
      validatePassword(password);

      // R1-11: Check existing OpenList users FIRST (case-insensitive) BEFORE touching any directory!
      const allUsers = await listAllOpenListUsersRaw();
      const lower = username.toLowerCase();
      if (allUsers.some(u => typeof u?.username === 'string' && u.username.toLowerCase() === lower)) {
        fail('USER_ALREADY_EXISTS', { details: { username } });
      }

      // G5: Now that username is confirmed unused, clean any orphaned residual target directory.
      const userDir = layout.userDir(username);
      const existingDir = await adapter.stat(userDir);
      if (existingDir?.exists) {
        await adapter.deletePath(userDir);
      }

      // Create clean user dirs and copy EXISTING _shared/* and _shared/manifest.json (F6: never wipe _shared/manifest.json!).
      await adapter.mkdir(layout.userSelfDir(username));
      await adapter.mkdir(layout.userSharedDir(username));
      await adapter.mkdir(layout.userEventsDir(username));
      await copySharedDirContents(adapter, layout.sharedDir, layout.userSharedDir(username));

      await apiRequest({
        method: 'POST',
        path: '/api/admin/user/create',
        bodyObj: {
          username,
          password,
          base_path: normalizeRemotePath(userDir),
          role: 0,
          permission: MANAGED_USER_PERMISSION,
          disabled: false,
          sso_id: '',
        },
      });
      return { username, role: 'user', basePath: normalizeRemotePath(userDir) };
    },

    async updateUser(username, { password }) {
      const { profile, isAdmin } = await resolveContext();
      requireValue(isAdmin, 'FORBIDDEN');
      validateUsername(username);
      validatePassword(password);
      const managed = await listManagedUsersInternal(profile.basePath);
      const target = managed.find(u => u.username === username);
      requireValue(target, 'NOT_FOUND');
      await apiRequest({
        method: 'POST',
        path: '/api/admin/user/update',
        bodyObj: {
          ...target.raw,
          password,
        },
      });
      return { username, role: target.role, basePath: target.basePath };
    },

    async deleteUser(username) {
      const { profile, isAdmin, layout } = await resolveContext();
      requireValue(isAdmin, 'FORBIDDEN');
      validateUsername(username);
      if (username === profile.username) fail('CANNOT_DELETE_SELF');
      const managed = await listManagedUsersInternal(profile.basePath);
      const target = managed.find(u => u.username === username);
      requireValue(target, 'NOT_FOUND');

      await apiRequest({
        method: 'POST',
        path: `/api/admin/user/delete?id=${encodeURIComponent(String(target.id))}`,
      });
      // G5: remove <serverRoot>/users/<username>/ completely so future recreation cannot inherit old data.
      await adapter.deletePath(layout.userDir(username));

      // Remove deleted user's shared VIP cookies and redistribute under _shared_lock.json (R1-12).
      await serializeSharedOp(() => withSharedLock(adapter, { sharedDir: layout.sharedDir, lockPath: layout.sharedLock, deviceId: profile.deviceId }, async () => {
        const byOwner = await readAndMergeAdminCookies(layout);
        if (Object.hasOwn(byOwner, username)) {
          delete byOwner[username];
          await writeAndDistributeAdminCookiesUnlocked(layout, byOwner, Date.now());
        }
      }));
      return { deleted: true, username };
    },

    async checkRemoteHasData() {
      if (draining) fail('CANCELLED');
      const { personalRoot } = await resolveContext();
      return checkFileRemoteHasData(adapter, personalRoot, { shouldStop: () => draining });
    },

    async pushEvents({ deviceId, events = [] }) {
      const { personalRoot } = await resolveContext();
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
      const { personalRoot } = await resolveContext();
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
      return { notModified: false, etag: '', manifest: res?.value ?? null };
    },

    async readSharedConfig(key) {
      validateSharedKey(key);
      const { layout } = await resolveContext();
      const res = await readPlainJSON(adapter, layout.sharedConfigPath(key));
      return { notModified: false, etag: '', config: res?.value ?? null };
    },

    async writeSharedConfig(key, { expectedSha256 = null, data }) {
      validateSharedKey(key);
      const { profile, isAdmin, layout } = await resolveContext();
      requireValue(isAdmin, 'FORBIDDEN');
      return serializeSharedOp(() => writeSharedConfigWithCas(adapter, {
        sharedDir: layout.sharedDir,
        manifestPath: layout.sharedManifest,
        lockPath: layout.sharedLock,
        configPath: layout.sharedConfigPath(key),
        key,
        expectedSha256,
        data,
        updatedBy: profile.username,
        deviceId: profile.deviceId,
        afterCommit: async () => {
          await distributeSharedToManagedUsers(layout, [`${key}.json`, 'manifest.json']);
        },
      }));
    },

    /** R1-12: Entire read-merge-write-distribute chain wrapped in _shared_lock.json; only delete successfully parsed inbox files AFTER distribution succeeds! */
    async consumeAdminCookieInbox() {
      const { profile, isAdmin, layout } = await resolveContext();
      if (!isAdmin) return { consumedCount: 0 };
      const managed = await listManagedUsersInternal(profile.basePath);
      return serializeSharedOp(() => withSharedLock(adapter, { sharedDir: layout.sharedDir, lockPath: layout.sharedLock, deviceId: profile.deviceId }, async () => {
        const byOwner = await readAndMergeAdminCookies(layout);
        const consumedFiles = [];
        let changed = false;

        const perUserFiles = await mapBounded(managed, FILE_WRITE_CONCURRENCY, async user => {
          const eventsDir = layout.userEventsDir(user.username);
          const entries = await adapter.listDir(eventsDir);
          return entries
            .filter(e => !e.isDir && INBOX_COOKIE_FILE_RE.test(e.name))
            .map(e => ({ username: user.username, fullPath: joinRemotePath(eventsDir, e.name), name: e.name }))
            .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
        });

        const inboxFiles = perUserFiles.flat();
        const loadedSnaps = await mapBounded(inboxFiles, FILE_WRITE_CONCURRENCY, async item => {
          try {
            const loaded = await readPlainJSON(adapter, item.fullPath);
            if (!loaded?.value || typeof loaded.value !== 'object') return null;
            return {
              ownerUsername: item.username,
              updatedAtMs: Number(loaded.value.updatedAtMs ?? 0),
              deviceId: String(loaded.value.deviceId ?? ''),
              accounts: Array.isArray(loaded.value.accounts) ? loaded.value.accounts : [],
            };
          } catch {
            // R1-12: Do NOT add unread/unparsed files to consumedFiles so they are never silently deleted!
            return null;
          }
        });

        for (let i = 0; i < inboxFiles.length; i++) {
          const snap = loadedSnaps[i];
          if (!snap) continue;
          const item = inboxFiles[i];
          const latestSnap = byOwner[item.username] ?? null;
          if (!latestSnap || compareVersionStamp(snap, latestSnap) > 0) {
            byOwner[item.username] = snap;
            changed = true;
          }
          consumedFiles.push(item.fullPath);
        }

        // S1-05 (#8): Whenever consumedFiles > 0 (even if changed === false after a prior partial retry),
        // complete write + distribution BEFORE deleting inbox files!
        if (consumedFiles.length > 0) {
          await writeAndDistributeAdminCookiesUnlocked(layout, byOwner, Date.now());
          // Only reached if write + distribute succeeded completely!
          await mapBounded(consumedFiles, FILE_WRITE_CONCURRENCY, async path => {
            await adapter.deletePath(path).catch(() => {});
          });
        }
        return { consumedCount: consumedFiles.length, changed };
      }));
    },

    async readSharedMusicCookies() {
      if (draining) fail('CANCELLED');
      const { isAdmin, layout } = await resolveContext();
      if (isAdmin) {
        // S1-05 (#12): Only tolerate transient CAS_MISMATCH lock contention; propagate MIGRATION_IN_PROGRESS / AUTH_FAILED / I/O errors!
        try {
          await this.consumeAdminCookieInbox();
        } catch (error) {
          if (error?.code !== 'CAS_MISMATCH') throw error;
        }
      }
      const doc = await readPlainJSON(adapter, layout.sharedMusicCookies);
      const nowMs = Date.now();
      const rawCookies = Array.isArray(doc?.value?.cookies) ? doc.value.cookies : [];
      const valid = rawCookies.filter(c => (c.vipExpiresAtMs ?? 0) > nowMs);
      return {
        notModified: false,
        etag: doc?.value?.sha256 ?? '',
        serverTimeMs: nowMs,
        cookies: valid,
      };
    },

    async writeOwnMusicCookies({ deviceId, updatedAtMs, accounts }) {
      requireValue(Array.isArray(accounts), 'INVALID_REQUEST');
      for (const acc of accounts) validateMusicPlatform(acc?.platform);
      const { profile, isAdmin, layout } = await resolveContext();
      const nowMs = Date.now();
      const snapshot = {
        ownerUsername: profile.username,
        updatedAtMs: updatedAtMs ?? nowMs,
        deviceId,
        accounts: accounts.filter(a => (a.vipExpiresAtMs ?? 0) > nowMs),
      };

      if (isAdmin) {
        return serializeSharedOp(() => withSharedLock(adapter, { sharedDir: layout.sharedDir, lockPath: layout.sharedLock, deviceId }, async () => {
          const byOwner = await readAndMergeAdminCookies(layout);
          const existing = byOwner[profile.username];
          if (existing && compareVersionStamp(snapshot, existing) < 0) {
            return { appliedCount: 0, unchanged: true, stale: true };
          }
          byOwner[profile.username] = snapshot;
          const { sha256 } = await writeAndDistributeAdminCookiesUnlocked(layout, byOwner, nowMs);
          return { appliedCount: snapshot.accounts.length, unchanged: false, stale: false, musicCookiesEtag: sha256 };
        }));
      }

      // Standard user writes to relative path /events/music-cookies-<deviceId>-<updatedAtMs>.json (F6 + F8).
      await adapter.mkdir(layout.inboxDir);
      const inboxPath = layout.inboxCookiePath(deviceId, snapshot.updatedAtMs);
      await writePlainJSON(adapter, inboxPath, snapshot);
      return { appliedCount: snapshot.accounts.length, unchanged: false, stale: false };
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
      const { layout } = await resolveContext();
      await adapter.mkdir(layout.queuesDir);
      const sha256 = canonicalSha256(payload);
      const doc = { ...payload, platform, sha256 };
      await writePlainJSON(adapter, joinRemotePath(layout.queuesDir, `${platform}.json`), doc);
      return { platform, sha256, updatedAtMs: payload.updatedAtMs ?? Date.now(), unchanged: false };
    },

    async checkMigrationLock() {
      const { profile, isServer, isAdmin, layout } = await resolveContext();
      if (!isServer) return { status: 'none', lock: null };
      const lockPath = isAdmin ? layout.adminMigrationLock : layout.migrationLock;
      const result = await inspectMigrationLock(adapter, lockPath, profile.deviceId);
      if (!isAdmin && result.status === 'none' && profile.migrationPaused) {
        // Standard user verifies /shared/manifest.json is readable after base_path switch before resuming.
        const manifestStat = await adapter.stat(layout.sharedManifest).catch(() => null);
        if (!manifestStat?.exists) {
          return { status: 'in_progress', isInitiator: false, lock: null };
        }
      }
      return result;
    },

    async migrateServerSubdir({ newBasePath }) {
      const { profile, isServer, isAdmin } = await resolveContext();
      requireValue(isServer && isAdmin, 'FORBIDDEN');
      const result = await migrateOpenListSubdir({
        adapter,
        oldBasePath: profile.basePath,
        newBasePath,
        deviceId: profile.deviceId,
        listManagedUsers: () => listManagedUsersInternal(profile.basePath),
        updateUserBasePath: async (user, nextBasePath) => {
          await apiRequest({
            method: 'POST',
            path: '/api/admin/user/update',
            bodyObj: { ...user.raw, base_path: nextBasePath },
          });
        },
        copyDir: (srcDir, dstDir, names) => waitCopyTasksDone(srcDir, dstDir, names),
      });
      await saveProfile({ basePath: normalizeRemotePath(newBasePath) });
      return result;
    },

    async close() {
      await transport.close();
    },
  });
}
