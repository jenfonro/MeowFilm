import { joinRemotePath, normalizeRemotePath } from '../canonical-json.js';

export function resolveSingleRoot(basePath = '/') {
  const base = normalizeRemotePath(basePath);
  if (base === '/meowfilm-sync' || base.endsWith('/meowfilm-sync')) return base;
  return joinRemotePath(base, 'meowfilm-sync');
}

export function resolveServerRoot(basePath = '/') {
  const base = normalizeRemotePath(basePath);
  if (base === '/meowfilm-server' || base.endsWith('/meowfilm-server')) return base;
  return joinRemotePath(base, 'meowfilm-server');
}

export function extractBasePathFromServerRoot(serverRoot) {
  const normalized = normalizeRemotePath(serverRoot);
  if (normalized === '/meowfilm-server') return '/';
  if (normalized.endsWith('/meowfilm-server')) {
    return normalized.slice(0, -'/meowfilm-server'.length) || '/';
  }
  return normalized;
}

export function singleLayout(basePath = '/') {
  const root = resolveSingleRoot(basePath);
  return {
    root,
    personalRoot: root,
    eventsDir: joinRemotePath(root, 'events'),
    snapshotsDir: joinRemotePath(root, 'snapshots'),
    snapshotsManifest: joinRemotePath(root, 'snapshots/manifest.json'),
    cursorsDir: joinRemotePath(root, 'cursors'),
    queuesDir: joinRemotePath(root, 'queues'),
    compactLock: joinRemotePath(root, '_compact_lock.json'),
  };
}

export function personalSubPaths(personalRoot) {
  const root = normalizeRemotePath(personalRoot);
  return {
    personalRoot: root,
    eventsDir: joinRemotePath(root, 'events'),
    snapshotsDir: joinRemotePath(root, 'snapshots'),
    snapshotsManifest: joinRemotePath(root, 'snapshots/manifest.json'),
    cursorsDir: joinRemotePath(root, 'cursors'),
    queuesDir: joinRemotePath(root, 'queues'),
    compactLock: joinRemotePath(root, '_compact_lock.json'),
  };
}

export function openlistAdminLayout(basePath = '/') {
  const serverRoot = resolveServerRoot(basePath);
  const adminDir = joinRemotePath(serverRoot, '_admin');
  const sharedDir = joinRemotePath(serverRoot, '_shared');
  const usersDir = joinRemotePath(serverRoot, 'users');
  const personal = personalSubPaths(joinRemotePath(adminDir, 'self'));
  return {
    serverRoot,
    adminDir,
    serverMeta: joinRemotePath(adminDir, 'server.json'),
    usersMeta: joinRemotePath(adminDir, 'users-meta.json'),
    sharedDir,
    sharedManifest: joinRemotePath(sharedDir, 'manifest.json'),
    sharedLock: joinRemotePath(sharedDir, '_shared_lock.json'),
    sharedMusicCookies: joinRemotePath(sharedDir, 'music-cookies.json'),
    sharedConfigPath: key => joinRemotePath(sharedDir, `${key}.json`),
    usersDir,
    userDir: username => joinRemotePath(usersDir, username),
    userSelfDir: username => joinRemotePath(usersDir, username, 'self'),
    userSharedDir: username => joinRemotePath(usersDir, username, 'shared'),
    userEventsDir: username => joinRemotePath(usersDir, username, 'events'),
    adminMigrationLock: joinRemotePath(adminDir, '_migration_lock.json'),
    sharedMigrationLock: joinRemotePath(sharedDir, '_migration_lock.json'),
    userMigrationLock: username => joinRemotePath(usersDir, username, '_migration_lock.json'),
    ...personal,
  };
}

export function openlistUserLayout() {
  // Standard OpenList user has base_path locked to <serverRoot>/users/<username>.
  // Every /api/fs/* operation uses paths relative to '/'.
  const personal = personalSubPaths('/self');
  return {
    serverRoot: '/',
    sharedDir: '/shared',
    sharedManifest: '/shared/manifest.json',
    sharedMusicCookies: '/shared/music-cookies.json',
    sharedConfigPath: key => `/shared/${key}.json`,
    inboxDir: '/events',
    inboxCookiePath: (deviceId, updatedAtMs) => `/events/music-cookies-${deviceId}-${updatedAtMs}.json`,
    migrationLock: '/_migration_lock.json',
    ...personal,
  };
}

export function webdavServerLayout(basePath = '/', serverUsername = '') {
  const serverRoot = resolveServerRoot(basePath);
  const sharedDir = joinRemotePath(serverRoot, 'admin');
  const sharedCookiesDir = joinRemotePath(serverRoot, 'shared/music-cookies');
  const usersDir = joinRemotePath(serverRoot, 'users');
  const personal = serverUsername ? personalSubPaths(joinRemotePath(usersDir, serverUsername)) : null;
  return {
    serverRoot,
    serverMeta: joinRemotePath(serverRoot, 'server.json'),
    usersFile: joinRemotePath(serverRoot, 'users.json'),
    sharedDir,
    sharedManifest: joinRemotePath(sharedDir, 'manifest.json'),
    sharedLock: joinRemotePath(sharedDir, '_shared_lock.json'),
    sharedConfigPath: key => joinRemotePath(sharedDir, `${key}.json`),
    sharedCookiesDir,
    userMusicCookiesPath: username => joinRemotePath(sharedCookiesDir, `${username}.json`),
    usersDir,
    userDir: username => joinRemotePath(usersDir, username),
    migrationLock: joinRemotePath(serverRoot, '_migration_lock.json'),
    ...(personal ?? {}),
  };
}
