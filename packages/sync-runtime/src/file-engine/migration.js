import { joinRemotePath, normalizeRemotePath } from '../canonical-json.js';
import { SyncError } from '../errors.js';
import { openlistAdminLayout, webdavServerLayout } from './layout.js';
import { readPlainJSON, writePlainJSON } from './events.js';

const MIGRATION_BUFFER_MS = 2500;

function delay(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

async function isEmptyDirectoryTree(adapter, dirPath) {
  const entries = await adapter.listDir(dirPath);
  for (const entry of entries) {
    if (!entry.isDir) return false;
    if (!(await isEmptyDirectoryTree(adapter, joinRemotePath(dirPath, entry.name)))) {
      return false;
    }
  }
  return true;
}

async function verifyTreeCopied(adapter, srcDir, dstDir) {
  const [srcEntries, dstEntries] = await Promise.all([
    adapter.listDir(srcDir),
    adapter.listDir(dstDir),
  ]);
  const dstMap = new Map(dstEntries.map(e => [e.name, e]));
  for (const srcEntry of srcEntries) {
    const srcChild = joinRemotePath(srcDir, srcEntry.name);
    const dstChild = joinRemotePath(dstDir, srcEntry.name);
    const dstEntry = dstMap.get(srcEntry.name);
    if (!dstEntry) {
      // BUG-06: Real OpenList /api/fs/copy skips empty subdirectories (e.g. drained events/).
      // Only auto-create dstChild when the missing source subtree contains zero files; abort on any missing file!
      if (srcEntry.isDir && await isEmptyDirectoryTree(adapter, srcChild)) {
        await adapter.mkdir(dstChild);
        await verifyTreeCopied(adapter, srcChild, dstChild);
        continue;
      }
      throw new SyncError('MIGRATION_FAILED', {
        message: `Incomplete migration copy: missing ${dstChild}`,
      });
    }
    if (dstEntry.isDir !== srcEntry.isDir) {
      throw new SyncError('MIGRATION_FAILED', {
        message: `Incomplete migration copy: type mismatch at ${dstChild}`,
      });
    }
    if (srcEntry.isDir) {
      await verifyTreeCopied(adapter, srcChild, dstChild);
    }
  }
}

async function copyTreeRecursive(adapter, srcDir, dstDir) {
  await adapter.mkdir(dstDir);
  // R1-10: Never swallow listDir or readBytes errors during migration copy!
  const entries = await adapter.listDir(srcDir);
  for (const entry of entries) {
    const srcChild = joinRemotePath(srcDir, entry.name);
    const dstChild = joinRemotePath(dstDir, entry.name);
    if (entry.isDir) {
      await copyTreeRecursive(adapter, srcChild, dstChild);
    } else {
      const loaded = await adapter.readBytes(srcChild);
      if (!loaded) {
        throw new SyncError('MIGRATION_FAILED', { message: `Missing source file during migration copy: ${srcChild}` });
      }
      await adapter.writeBytes(dstChild, loaded.bytes);
    }
  }
}

/**
 * OpenList safe server subdirectory migration (F5 + R1-09 + R1-10):
 * 0. Check existing lock: reject if another device holds an active in_progress lock.
 * 1. Write _migration_lock.json (status: in_progress) to <oldRoot>/_admin/, _shared/, and ALL users/<username>/.
 * 2. Readback verify initiatorDeviceId == selfDeviceId.
 * 3. Buffer 2.5s -> copy _admin, _shared, users to <newRoot> via /api/fs/copy & verify completeness
 *    (KEEP <newRoot> locks in place! NEVER delete <oldRoot>!).
 * 4. Switch ALL managed users' base_path to <newRoot>/users/<username>.
 * 5. If ANY user switch fails: mark BOTH <oldRoot> and <newRoot> locks as 'failed', best-effort rollback switched users, throw.
 * 6. ONLY after ALL users switched: delete ALL <newRoot> locks (failing if ANY lock delete fails — NEVER mark completed!),
 *    then mark <oldRoot> locks 'completed' with toRoot=<newRoot>.
 */
export async function migrateOpenListSubdir({
  adapter,
  oldBasePath,
  newBasePath,
  deviceId,
  listManagedUsers,
  updateUserBasePath,
  copyDir,
  nowMs = Date.now(),
}) {
  const oldLayout = openlistAdminLayout(oldBasePath);
  const newLayout = openlistAdminLayout(newBasePath);
  if (oldLayout.serverRoot === newLayout.serverRoot) {
    throw new SyncError('INVALID_REQUEST', { message: 'Target subdirectory is identical to current subdirectory' });
  }
  if (newLayout.serverRoot.startsWith(oldLayout.serverRoot + '/') || oldLayout.serverRoot.startsWith(newLayout.serverRoot + '/')) {
    throw new SyncError('INVALID_REQUEST', { message: 'Target subdirectory cannot be nested inside or parent of current subdirectory' });
  }

  // R1-09: Never overwrite another device's active in_progress migration lock.
  const existingLock = await readPlainJSON(adapter, oldLayout.adminMigrationLock);
  if (existingLock?.value?.status === 'in_progress' && existingLock.value.initiatorDeviceId !== deviceId) {
    throw new SyncError('MIGRATION_IN_PROGRESS', { message: 'Another device is already migrating the server directory' });
  }

  // S1-05 (#12): Refuse migration if target root already contains _admin, _shared, or users.
  for (const dirName of ['_admin', '_shared', 'users']) {
    const existingTarget = await adapter.stat(joinRemotePath(newLayout.serverRoot, dirName));
    if (existingTarget?.exists) {
      throw new SyncError('CONFLICT', { message: `Target subdirectory already contains ${dirName}` });
    }
  }

  const managedUsers = await listManagedUsers();
  const inProgressLock = {
    version: 1,
    status: 'in_progress',
    initiatorDeviceId: deviceId,
    fromRoot: oldLayout.serverRoot,
    toRoot: newLayout.serverRoot,
    startedAtMs: nowMs,
  };

  const oldLockPaths = [
    oldLayout.adminMigrationLock,
    oldLayout.sharedMigrationLock,
    ...managedUsers.map(u => oldLayout.userMigrationLock(u.username)),
  ];
  const newLockPaths = [
    newLayout.adminMigrationLock,
    newLayout.sharedMigrationLock,
    ...managedUsers.map(u => newLayout.userMigrationLock(u.username)),
  ];

  const markBothFailed = async (errorCode, pathsToMark = [...oldLockPaths, ...newLockPaths]) => {
    const failedLock = {
      version: 1,
      status: 'failed',
      initiatorDeviceId: deviceId,
      fromRoot: oldLayout.serverRoot,
      toRoot: newLayout.serverRoot,
      error: errorCode,
      failedAtMs: Date.now(),
    };
    for (const p of pathsToMark) {
      await writePlainJSON(adapter, p, failedLock).catch(() => {});
    }
  };

  // S1-05 (#12): Wrap writing oldLockPaths so partial failure transitions already-written locks to failed instead of leaving stale in_progress locks.
  const writtenOldLocks = [];
  try {
    for (const lockPath of oldLockPaths) {
      await writePlainJSON(adapter, lockPath, inProgressLock);
      writtenOldLocks.push(lockPath);
    }
  } catch (error) {
    if (writtenOldLocks.length > 0) {
      await markBothFailed(error?.code ?? 'MIGRATION_LOCK_FAILED', writtenOldLocks);
    }
    throw error;
  }

  // Readback arbitration (if another device won the race, do NOT markBothFailed!).
  const verified = await readPlainJSON(adapter, oldLayout.adminMigrationLock);
  if (verified?.value?.initiatorDeviceId !== deviceId) {
    throw new SyncError('MIGRATION_IN_PROGRESS', { message: 'Another device initiated migration first' });
  }

  await delay(MIGRATION_BUFFER_MS);

  try {
    await adapter.mkdir(newLayout.serverRoot);
    await copyDir(oldLayout.serverRoot, newLayout.serverRoot, ['_admin', '_shared', 'users']);

    // Verify top-level copied dirs, critical metadata, and full directory entry completeness before touching user base_paths (S1-05 #12).
    for (const dirName of ['_admin', '_shared', 'users']) {
      const dirStat = await adapter.stat(joinRemotePath(newLayout.serverRoot, dirName));
      if (!dirStat?.exists || !dirStat.isDir) {
        throw new SyncError('MIGRATION_FAILED', { message: `Missing copied directory in new root: ${dirName}` });
      }
    }
    const newServerMeta = await readPlainJSON(adapter, newLayout.serverMeta);
    const newSharedManifest = await readPlainJSON(adapter, newLayout.sharedManifest);
    if (!newServerMeta?.value || !newSharedManifest?.value) {
      throw new SyncError('MIGRATION_FAILED', { message: 'Verification failed after copy to new root' });
    }
    await verifyTreeCopied(adapter, oldLayout.adminDir, newLayout.adminDir);
    await verifyTreeCopied(adapter, oldLayout.sharedDir, newLayout.sharedDir);
    for (const user of managedUsers) {
      const st = await adapter.stat(newLayout.userDir(user.username));
      if (!st?.exists || !st.isDir) {
        throw new SyncError('MIGRATION_FAILED', { message: `Missing copied user directory: ${user.username}` });
      }
      await verifyTreeCopied(adapter, oldLayout.userDir(user.username), newLayout.userDir(user.username));
    }
    for (const lockPath of newLockPaths) {
      await writePlainJSON(adapter, lockPath, inProgressLock);
    }
  } catch (error) {
    await markBothFailed(error?.code ?? 'MIGRATION_FAILED');
    throw error;
  }

  const switchedUsers = [];
  try {
    for (const user of managedUsers) {
      const nextUserRoot = normalizeRemotePath(newLayout.userDir(user.username));
      await updateUserBasePath(user, nextUserRoot);
      switchedUsers.push(user);
    }
  } catch (error) {
    await markBothFailed(error?.code ?? 'MIGRATION_USER_SWITCH_FAILED');
    for (const user of switchedUsers) {
      const prevUserRoot = normalizeRemotePath(oldLayout.userDir(user.username));
      await updateUserBasePath(user, prevUserRoot).catch(() => {});
    }
    throw error;
  }

  // R1-10: Delete ALL <newRoot> locks without swallowing errors; if ANY delete fails, mark failed and NEVER write completed!
  try {
    for (const lockPath of newLockPaths) {
      await adapter.deletePath(lockPath);
    }
  } catch (error) {
    await markBothFailed(error?.code ?? 'MIGRATION_UNLOCK_FAILED');
    throw new SyncError('MIGRATION_FAILED', { message: 'Failed to remove new root migration locks', cause: error });
  }

  const completedLock = {
    version: 1,
    status: 'completed',
    initiatorDeviceId: deviceId,
    fromRoot: oldLayout.serverRoot,
    toRoot: newLayout.serverRoot,
    completedAtMs: Date.now(),
  };
  await writePlainJSON(adapter, oldLayout.adminMigrationLock, completedLock);
  await writePlainJSON(adapter, oldLayout.sharedMigrationLock, completedLock);

  return {
    migrated: true,
    fromRoot: oldLayout.serverRoot,
    toRoot: newLayout.serverRoot,
    switchedUserCount: switchedUsers.length,
  };
}

/**
 * WebDAV safe server subdirectory migration (F5 + R1-09 + R1-10):
 * Checks existing lock before overwriting; propagates copy/delete errors; never deletes <oldRoot>.
 */
export async function migrateWebDAVSubdir({
  adapter,
  oldBasePath,
  newBasePath,
  deviceId,
  nowMs = Date.now(),
}) {
  const oldLayout = webdavServerLayout(oldBasePath);
  const newLayout = webdavServerLayout(newBasePath);
  if (oldLayout.serverRoot === newLayout.serverRoot) {
    throw new SyncError('INVALID_REQUEST', { message: 'Target subdirectory is identical to current subdirectory' });
  }
  if (newLayout.serverRoot.startsWith(oldLayout.serverRoot + '/') || oldLayout.serverRoot.startsWith(newLayout.serverRoot + '/')) {
    throw new SyncError('INVALID_REQUEST', { message: 'Target subdirectory cannot be nested inside or parent of current subdirectory' });
  }

  // R1-09: Never overwrite another device's active in_progress migration lock.
  const existingLock = await readPlainJSON(adapter, oldLayout.migrationLock);
  if (existingLock?.value?.status === 'in_progress' && existingLock.value.initiatorDeviceId !== deviceId) {
    throw new SyncError('MIGRATION_IN_PROGRESS', { message: 'Another device is already migrating the server directory' });
  }

  // S1-05 (#12): Refuse migration if target root already contains server data.
  for (const name of ['server.json', 'users.json', 'shared', 'users']) {
    const existingTarget = await adapter.stat(joinRemotePath(newLayout.serverRoot, name));
    if (existingTarget?.exists) {
      throw new SyncError('CONFLICT', { message: `Target subdirectory already contains ${name}` });
    }
  }

  const inProgressLock = {
    version: 1,
    status: 'in_progress',
    initiatorDeviceId: deviceId,
    fromRoot: oldLayout.serverRoot,
    toRoot: newLayout.serverRoot,
    startedAtMs: nowMs,
  };
  await writePlainJSON(adapter, oldLayout.migrationLock, inProgressLock);
  const verified = await readPlainJSON(adapter, oldLayout.migrationLock);
  if (verified?.value?.initiatorDeviceId !== deviceId) {
    throw new SyncError('MIGRATION_IN_PROGRESS', { message: 'Another device initiated migration first' });
  }

  const markBothFailed = async errorCode => {
    const failedLock = {
      version: 1,
      status: 'failed',
      initiatorDeviceId: deviceId,
      fromRoot: oldLayout.serverRoot,
      toRoot: newLayout.serverRoot,
      error: errorCode,
      failedAtMs: Date.now(),
    };
    await writePlainJSON(adapter, oldLayout.migrationLock, failedLock).catch(() => {});
    await writePlainJSON(adapter, newLayout.migrationLock, failedLock).catch(() => {});
  };

  await delay(MIGRATION_BUFFER_MS);
  try {
    await copyTreeRecursive(adapter, oldLayout.serverRoot, newLayout.serverRoot);
    await writePlainJSON(adapter, newLayout.migrationLock, inProgressLock);

    const newServerMeta = await readPlainJSON(adapter, newLayout.serverMeta);
    const newUsers = await readPlainJSON(adapter, newLayout.usersFile);
    if (!newServerMeta?.value || !newUsers?.value) {
      throw new SyncError('MIGRATION_FAILED', { message: 'Verification failed after copy to new root' });
    }
    await verifyTreeCopied(adapter, oldLayout.serverRoot, newLayout.serverRoot);
  } catch (error) {
    await markBothFailed(error?.code ?? 'MIGRATION_FAILED');
    throw error;
  }

  // R1-10: Do not swallow delete error on <newRoot> lock; fail and mark failed instead of writing completed.
  try {
    await adapter.deletePath(newLayout.migrationLock);
  } catch (error) {
    await markBothFailed(error?.code ?? 'MIGRATION_UNLOCK_FAILED');
    throw new SyncError('MIGRATION_FAILED', { message: 'Failed to remove new root migration lock', cause: error });
  }

  const completedLock = {
    version: 1,
    status: 'completed',
    initiatorDeviceId: deviceId,
    fromRoot: oldLayout.serverRoot,
    toRoot: newLayout.serverRoot,
    completedAtMs: Date.now(),
  };
  await writePlainJSON(adapter, oldLayout.migrationLock, completedLock);

  return {
    migrated: true,
    fromRoot: oldLayout.serverRoot,
    toRoot: newLayout.serverRoot,
  };
}
