import { canonicalSha256, joinRemotePath } from '../canonical-json.js';
import { FILE_WRITE_CONCURRENCY, mapBounded } from '../concurrency.js';
import { SyncError } from '../errors.js';
import { readPlainJSON, writePlainJSON } from './events.js';

const SHARED_LOCK_TTL_MS = 60_000;

export function emptySharedManifest() {
  return { version: 1, items: {}, musicCookiesSha256: '' };
}

/**
 * Only creates empty manifest if missing (cold init). NEVER overwrites an existing manifest (F6).
 */
export async function ensureSharedManifestIfMissing(adapter, sharedDir, manifestPath) {
  await adapter.mkdir(sharedDir);
  const existing = await readPlainJSON(adapter, manifestPath);
  if (existing?.value && typeof existing.value === 'object') {
    return existing.value;
  }
  const initial = emptySharedManifest();
  await writePlainJSON(adapter, manifestPath, initial);
  return initial;
}

export async function acquireSharedLock(adapter, lockPath, deviceId, nowMs = Date.now()) {
  const existing = await readPlainJSON(adapter, lockPath);
  if (existing?.value && existing.value.ownerDeviceId !== deviceId && (existing.value.expiresAtMs ?? 0) > nowMs) {
    throw new SyncError('CAS_MISMATCH', { message: 'Shared config lock held by another device' });
  }
  await writePlainJSON(adapter, lockPath, {
    version: 1,
    ownerDeviceId: deviceId,
    acquiredAtMs: nowMs,
    expiresAtMs: nowMs + SHARED_LOCK_TTL_MS,
  });
  const verify = await readPlainJSON(adapter, lockPath);
  if (verify?.value?.ownerDeviceId !== deviceId) {
    throw new SyncError('CAS_MISMATCH', { message: 'Shared config lock contention' });
  }
}

export async function releaseSharedLock(adapter, lockPath) {
  await adapter.deletePath(lockPath).catch(() => {});
}

export async function withSharedLock(adapter, { sharedDir, lockPath, deviceId, nowMs = Date.now() }, fn) {
  await adapter.mkdir(sharedDir);
  await acquireSharedLock(adapter, lockPath, deviceId, nowMs);
  try {
    return await fn();
  } finally {
    await releaseSharedLock(adapter, lockPath);
  }
}

/**
 * Write a shared config key with SHA-256 CAS protection (F5):
 * - WebDAV: uses If-Match if ETag is returned, falling back to lease + readback.
 * - OpenList: uses short lease + read-compare-write + readback.
 */
export async function writeSharedConfigWithCas(adapter, {
  sharedDir,
  manifestPath,
  lockPath,
  configPath,
  key,
  expectedSha256 = null,
  data,
  updatedBy,
  deviceId,
  nowMs = Date.now(),
  afterCommit,
}) {
  return withSharedLock(adapter, { sharedDir, lockPath, deviceId, nowMs }, async () => {
    const manifestRes = await readPlainJSON(adapter, manifestPath);
    const manifest = (manifestRes?.value && typeof manifestRes.value === 'object')
      ? { version: 1, items: { ...(manifestRes.value.items ?? {}) }, musicCookiesSha256: manifestRes.value.musicCookiesSha256 ?? '' }
      : emptySharedManifest();

    const currentEntry = manifest.items[key] ?? null;
    const currentSha256 = currentEntry?.sha256 ?? null;
    if (expectedSha256 !== currentSha256) {
      throw new SyncError('CAS_MISMATCH', {
        details: { currentSha256, updatedAtMs: currentEntry?.updatedAtMs ?? null },
      });
    }

    const nextSha256 = canonicalSha256(data);
    if (currentEntry && currentSha256 === nextSha256) {
      return { key, sha256: nextSha256, updatedAtMs: currentEntry.updatedAtMs, updatedBy: currentEntry.updatedBy, unchanged: true };
    }

    const payloadDoc = {
      key,
      sha256: nextSha256,
      updatedAtMs: nowMs,
      updatedBy,
      data,
    };
    const existingConfig = await adapter.stat(configPath);
    const writeOpts = existingConfig?.etag ? { ifMatch: existingConfig.etag } : undefined;
    await writePlainJSON(adapter, configPath, payloadDoc, writeOpts);

    // Readback verification
    const verifyConfig = await readPlainJSON(adapter, configPath);
    if (verifyConfig?.value?.sha256 !== nextSha256) {
      throw new SyncError('CAS_MISMATCH', { message: 'Concurrent overwrite detected on shared config readback' });
    }

    manifest.items[key] = { sha256: nextSha256, updatedAtMs: nowMs, updatedBy };
    await writePlainJSON(adapter, manifestPath, manifest, manifestRes?.etag ? { ifMatch: manifestRes.etag } : undefined);

    if (typeof afterCommit === 'function') {
      await afterCommit({ key, configPath, manifestPath, manifest });
    }
    return { key, sha256: nextSha256, updatedAtMs: nowMs, updatedBy, unchanged: false };
  });
}

/** Update manifest.json musicCookiesSha256 assuming caller ALREADY holds _shared_lock.json (R1-12). */
export async function updateSharedManifestMusicCookiesUnlocked(adapter, {
  manifestPath,
  musicCookiesSha256,
}) {
  const manifestRes = await readPlainJSON(adapter, manifestPath);
  const manifest = (manifestRes?.value && typeof manifestRes.value === 'object')
    ? { version: 1, items: { ...(manifestRes.value.items ?? {}) }, musicCookiesSha256: manifestRes.value.musicCookiesSha256 ?? '' }
    : emptySharedManifest();
  if (manifest.musicCookiesSha256 === musicCookiesSha256) return manifest;
  manifest.musicCookiesSha256 = musicCookiesSha256;
  await writePlainJSON(adapter, manifestPath, manifest, manifestRes?.etag ? { ifMatch: manifestRes.etag } : undefined);
  return manifest;
}

export async function copySharedDirContents(adapter, srcSharedDir, dstSharedDir) {
  await adapter.mkdir(dstSharedDir);
  const entries = await adapter.listDir(srcSharedDir);
  const files = entries.filter(e => !e.isDir && e.name !== '_shared_lock.json' && e.name !== '_migration_lock.json');
  if (!files.length) return;
  if (typeof adapter.copyFiles === 'function') {
    await adapter.copyFiles(srcSharedDir, dstSharedDir, files.map(f => f.name));
    return;
  }
  const nonManifestFiles = files.filter(f => f.name !== 'manifest.json');
  const manifestFile = files.find(f => f.name === 'manifest.json') ?? null;
  await mapBounded(nonManifestFiles, FILE_WRITE_CONCURRENCY, async file => {
    const loaded = await adapter.readBytes(joinRemotePath(srcSharedDir, file.name));
    if (loaded) {
      await adapter.writeBytes(joinRemotePath(dstSharedDir, file.name), loaded.bytes);
    }
  });
  if (manifestFile) {
    const loaded = await adapter.readBytes(joinRemotePath(srcSharedDir, manifestFile.name));
    if (loaded) {
      await adapter.writeBytes(joinRemotePath(dstSharedDir, manifestFile.name), loaded.bytes);
    }
  }
}
