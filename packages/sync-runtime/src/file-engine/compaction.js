import { canonicalSha256, compareLwwTuple, joinRemotePath, payloadDigest } from '../canonical-json.js';
import { SyncError } from '../errors.js';
import { personalSubPaths } from './layout.js';
import { parseEventFilename, readGzipJSON, readPlainJSON, writeGzipJSON, writePlainJSON } from './events.js';

const LOCK_TTL_MS = 60_000;
const ACTIVE_DEVICE_WINDOW_MS = 30 * 86400 * 1000;
const TOMBSTONE_RETENTION_MS = 90 * 86400 * 1000;
const SNAPSHOT_FILE_RE = /^([a-z0-9_]+)-(\d+)\.json\.gz$/;

async function acquireCompactLock(adapter, lockPath, deviceId, nowMs) {
  const existing = await readPlainJSON(adapter, lockPath);
  if (existing?.value && existing.value.ownerDeviceId !== deviceId && (existing.value.expiresAtMs ?? 0) > nowMs) {
    return false;
  }
  const lock = { version: 1, ownerDeviceId: deviceId, acquiredAtMs: nowMs, expiresAtMs: nowMs + LOCK_TTL_MS };
  await writePlainJSON(adapter, lockPath, lock);
  const verify = await readPlainJSON(adapter, lockPath);
  return verify?.value?.ownerDeviceId === deviceId;
}

async function releaseCompactLock(adapter, lockPath) {
  await adapter.deletePath(lockPath).catch(() => {});
}

async function deleteOldSnapshots(adapter, snapshotsDir, keepRev) {
  const entries = await adapter.listDir(snapshotsDir).catch(() => []);
  for (const entry of entries) {
    if (entry.isDir) continue;
    const m = SNAPSHOT_FILE_RE.exec(entry.name);
    if (!m) continue;
    const rev = Number(m[2]);
    if (Number.isSafeInteger(rev) && rev < keepRev) {
      await adapter.deletePath(joinRemotePath(snapshotsDir, entry.name)).catch(() => {});
    }
  }
}

/**
 * Normal compaction (F5 + R1-06 + R1-07):
 * - Propagates non-NOT_FOUND read/parse errors (never turns failed reads into deletions).
 * - Writes immutable snapshots/<domain>-<nextRev>.json.gz -> writes manifest.json (with If-Match if ETag exists) -> readback verifies rev.
 * - Prunes old event files strictly by min(activeDevices(<=30d), coveredPeerSeqs) without any files.length <= 50 bypass.
 */
export async function compactSnapshots(adapter, personalRoot, { deviceId, nowMs = Date.now() }) {
  const paths = personalSubPaths(personalRoot);
  await adapter.mkdir(paths.snapshotsDir);

  const locked = await acquireCompactLock(adapter, paths.compactLock, deviceId, nowMs);
  if (!locked) return { compacted: false, reason: 'lock_busy' };

  try {
    const prevManifestRes = await readPlainJSON(adapter, paths.snapshotsManifest);
    const prevManifest = prevManifestRes?.value ?? null;
    const prevRev = Number.isSafeInteger(prevManifest?.rev) ? prevManifest.rev : 0;
    const replaceEpoch = Number.isSafeInteger(prevManifest?.replaceEpoch) ? prevManifest.replaceEpoch : 0;
    const nextRev = prevRev + 1;

    const merged = new Map(); // `${domain}\0${entityKey}` -> record
    const mergeRecord = incoming => {
      const key = `${incoming.domain}\0${incoming.entityKey}`;
      const existing = merged.get(key);
      if (!existing) {
        merged.set(key, incoming);
        return;
      }
      const cmp = compareLwwTuple(incoming, existing);
      if (cmp > 0 || (cmp === 0 && (incoming.seq ?? 0) >= (existing.seq ?? 0))) {
        merged.set(key, incoming);
      }
    };

    // Load previous snapshot records (S1-04 #6: abort compaction on missing/malformed shard, never drop data!).
    if (prevManifest?.files !== undefined && (prevManifest.files === null || typeof prevManifest.files !== 'object' || Array.isArray(prevManifest.files))) {
      throw new SyncError('UPSTREAM_FORMAT', { message: 'Invalid snapshot manifest.files' });
    }
    if (prevManifest?.files) {
      for (const [domain, info] of Object.entries(prevManifest.files)) {
        const filename = typeof info === 'string' ? info : info?.file;
        if (!filename || typeof filename !== 'string') {
          throw new SyncError('UPSTREAM_FORMAT', { message: `Invalid snapshot manifest entry for domain ${domain}` });
        }
        const snap = await readGzipJSON(adapter, joinRemotePath(paths.snapshotsDir, filename));
        if (!snap) {
          throw new SyncError('SNAPSHOT_INCOMPLETE', { message: `Missing snapshot shard during compaction: ${filename}` });
        }
        if (!snap.value || typeof snap.value !== 'object' || !Array.isArray(snap.value.records)) {
          throw new SyncError('UPSTREAM_FORMAT', { message: `Malformed snapshot shard during compaction: ${filename}` });
        }
        for (const rec of snap.value.records) {
          mergeRecord({
            domain: rec.domain ?? domain,
            entityKey: rec.entityKey,
            deleted: Boolean(rec.deleted),
            op: rec.deleted ? 'delete' : 'upsert',
            payload: rec.deleted ? null : rec.payload,
            payloadSha256: rec.deleted ? '' : (rec.payloadSha256 ?? payloadDigest('upsert', rec.payload)),
            clientUpdatedAtMs: rec.clientUpdatedAtMs ?? 0,
            deviceId: rec.deviceId ?? '',
            updatedAtMs: rec.updatedAtMs ?? rec.clientUpdatedAtMs ?? nowMs,
          });
        }
      }
    }

    // Load all event files from all peer tracks (S1-04 #6: abort compaction on missing/malformed listed event file).
    const coveredPeerSeqs = { ...(prevManifest?.coveredPeerSeqs ?? {}) };
    const eventFilesByPeer = new Map();
    const peerDirs = await adapter.listDir(paths.eventsDir);
    for (const dir of peerDirs) {
      if (!dir.isDir) continue;
      const peerId = dir.name;
      const files = (await adapter.listDir(joinRemotePath(paths.eventsDir, peerId)))
        .filter(e => !e.isDir)
        .map(e => parseEventFilename(e.name))
        .filter(Boolean)
        .sort((a, b) => a.seqFrom - b.seqFrom);
      eventFilesByPeer.set(peerId, files);
      for (const file of files) {
        const loaded = await readGzipJSON(adapter, joinRemotePath(paths.eventsDir, peerId, file.name));
        if (!loaded) {
          throw new SyncError('SNAPSHOT_INCOMPLETE', { message: `Listed event file missing during compaction: ${peerId}/${file.name}` });
        }
        if (!loaded.value || typeof loaded.value !== 'object' || !Array.isArray(loaded.value.events)) {
          throw new SyncError('UPSTREAM_FORMAT', { message: `Malformed event file during compaction: ${peerId}/${file.name}` });
        }
        for (const ev of loaded.value.events) {
          if (Number.isSafeInteger(ev.seq) && ev.seq > (coveredPeerSeqs[peerId] ?? 0)) {
            coveredPeerSeqs[peerId] = ev.seq;
          }
          const isDel = ev.op === 'delete';
          mergeRecord({
            seq: ev.seq ?? 0,
            domain: ev.domain,
            entityKey: ev.entityKey,
            deleted: isDel,
            op: isDel ? 'delete' : 'upsert',
            payload: isDel ? null : ev.payload,
            payloadSha256: isDel ? '' : payloadDigest('upsert', ev.payload),
            clientUpdatedAtMs: ev.clientUpdatedAtMs ?? 0,
            deviceId: ev.deviceId ?? peerId,
            updatedAtMs: loaded.value.createdAtMs ?? nowMs,
          });
        }
      }
    }

    // Prune tombstones older than 90 days and group records by domain.
    const tombstoneCutoff = nowMs - TOMBSTONE_RETENTION_MS;
    const byDomain = new Map();
    let prunedTombstones = 0;
    for (const rec of merged.values()) {
      if (rec.deleted && (rec.updatedAtMs ?? rec.clientUpdatedAtMs) < tombstoneCutoff) {
        prunedTombstones++;
        continue;
      }
      let list = byDomain.get(rec.domain);
      if (!list) byDomain.set(rec.domain, list = []);
      list.push({
        domain: rec.domain,
        entityKey: rec.entityKey,
        deleted: rec.deleted,
        payload: rec.deleted ? null : rec.payload,
        clientUpdatedAtMs: rec.clientUpdatedAtMs,
        deviceId: rec.deviceId,
        updatedAtMs: rec.updatedAtMs,
      });
    }

    // Write immutable new snapshot files snapshots/<domain>-<nextRev>.json.gz.
    const manifestFiles = {};
    for (const [domain, records] of [...byDomain.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
      records.sort((a, b) => (a.entityKey < b.entityKey ? -1 : a.entityKey > b.entityKey ? 1 : 0));
      const filename = `${domain}-${nextRev}.json.gz`;
      const doc = { version: 1, rev: nextRev, domain, updatedAtMs: nowMs, records };
      await writeGzipJSON(adapter, joinRemotePath(paths.snapshotsDir, filename), doc);
      manifestFiles[domain] = { file: filename, sha256: canonicalSha256(doc) };
    }

    // Commit manifest.json with If-Match (when previous ETag exists) and readback verify rev.
    const nextManifest = {
      version: 1,
      rev: nextRev,
      replaceEpoch,
      updatedAtMs: nowMs,
      files: manifestFiles,
      coveredPeerSeqs,
    };
    await writePlainJSON(
      adapter,
      paths.snapshotsManifest,
      nextManifest,
      prevManifestRes?.etag ? { ifMatch: prevManifestRes.etag } : undefined,
    );
    const verifyManifest = await readPlainJSON(adapter, paths.snapshotsManifest);
    if (verifyManifest?.value?.rev !== nextRev) {
      throw new SyncError('CAS_MISMATCH', { message: 'Snapshot manifest overwritten concurrently' });
    }

    // R1-06: Strictly prune covered old event files using active device watermarks (<=30d) without files.length<=50 bypass.
    const activeCutoff = nowMs - ACTIVE_DEVICE_WINDOW_MS;
    const cursorEntries = await adapter.listDir(paths.cursorsDir);
    const activeDeviceCursors = [];
    for (const entry of cursorEntries) {
      if (entry.isDir || !entry.name.endsWith('.json')) continue;
      const doc = await readPlainJSON(adapter, joinRemotePath(paths.cursorsDir, entry.name));
      if (doc?.value && (doc.value.lastSeenAtMs ?? 0) >= activeCutoff) {
        activeDeviceCursors.push(doc.value);
      }
    }

    let prunedEvents = 0;
    for (const [peerId, files] of eventFilesByPeer.entries()) {
      const covered = coveredPeerSeqs[peerId] ?? 0;
      if (covered <= 0 || !files.length) continue;
      let pruneUpTo = covered;
      let minActive = Infinity;
      for (const cursor of activeDeviceCursors) {
        if (cursor.deviceId === peerId) continue;
        const seen = cursor.peerCursors?.[peerId] ?? 0;
        if (seen < minActive) minActive = seen;
      }
      if (Number.isFinite(minActive)) {
        pruneUpTo = Math.min(covered, minActive);
      }
      for (const file of files) {
        if (file.seqTo <= pruneUpTo) {
          await adapter.deletePath(joinRemotePath(paths.eventsDir, peerId, file.name)).catch(() => {});
          prunedEvents++;
        }
      }
    }

    await deleteOldSnapshots(adapter, paths.snapshotsDir, nextRev);
    return { compacted: true, rev: nextRev, replaceEpoch, prunedEvents, prunedTombstones };
  } finally {
    await releaseCompactLock(adapter, paths.compactLock);
  }
}

/**
 * Authoritative overwrite for `use_local` on file backends (F5 + G4 + R1-07):
 * - Enumerates pre-existing event files BEFORE writing manifest.json.
 * - Writes immutable snapshots/<domain>-<nextRev>.json.gz + manifest.json (If-Match if ETag exists + readback verify).
 * - Deletes ONLY the pre-enumerated old event files (preserving any concurrent new events).
 */
export async function writeAuthoritativeSnapshot(adapter, personalRoot, { deviceId, records = [], nowMs = Date.now() }) {
  const paths = personalSubPaths(personalRoot);
  await adapter.mkdir(paths.snapshotsDir);

  const locked = await acquireCompactLock(adapter, paths.compactLock, deviceId, nowMs);
  if (!locked) {
    await new Promise(resolve => setTimeout(resolve, 1000));
    const retryLocked = await acquireCompactLock(adapter, paths.compactLock, deviceId, Date.now());
    if (!retryLocked) throw new SyncError('CONFLICT', { message: 'COMPACT_LOCK_BUSY' });
  }

  try {
    const prevManifestRes = await readPlainJSON(adapter, paths.snapshotsManifest);
    const prevManifest = prevManifestRes?.value ?? null;
    const prevRev = Number.isSafeInteger(prevManifest?.rev) ? prevManifest.rev : 0;
    const prevReplaceEpoch = Number.isSafeInteger(prevManifest?.replaceEpoch) ? prevManifest.replaceEpoch : 0;
    const nextRev = prevRev + 1;
    const nextReplaceEpoch = prevReplaceEpoch + 1;

    // R1-07 + S1-04 (#5): Enumerate exact pre-existing event files & capture max seqTo per peer track
    // into coveredPeerSeqs BEFORE writing manifest.json so even if old file deletion fails, old events are NEVER replayed!
    const existingEventFilePaths = [];
    const coveredPeerSeqs = {
      ...(prevManifest?.coveredPeerSeqs && typeof prevManifest.coveredPeerSeqs === 'object'
        ? prevManifest.coveredPeerSeqs
        : {}),
    };
    const peerDirs = await adapter.listDir(paths.eventsDir);
    for (const dir of peerDirs) {
      if (!dir.isDir) continue;
      const peerId = dir.name;
      const peerPath = joinRemotePath(paths.eventsDir, peerId);
      const files = await adapter.listDir(peerPath);
      for (const file of files) {
        if (file.isDir) continue;
        const parsed = parseEventFilename(file.name);
        if (!parsed) continue;
        existingEventFilePaths.push(joinRemotePath(peerPath, file.name));
        if (parsed.seqTo > (coveredPeerSeqs[peerId] ?? 0)) {
          coveredPeerSeqs[peerId] = parsed.seqTo;
        }
      }
    }

    const byDomain = new Map();
    for (const rec of records) {
      if (!rec || rec.op === 'delete' || rec.deleted === true) continue;
      let list = byDomain.get(rec.domain);
      if (!list) byDomain.set(rec.domain, list = []);
      list.push({
        domain: rec.domain,
        entityKey: rec.entityKey,
        deleted: false,
        payload: rec.payload,
        clientUpdatedAtMs: rec.clientUpdatedAtMs ?? nowMs,
        deviceId,
        updatedAtMs: nowMs,
      });
    }

    const manifestFiles = {};
    for (const [domain, list] of [...byDomain.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
      list.sort((a, b) => (a.entityKey < b.entityKey ? -1 : a.entityKey > b.entityKey ? 1 : 0));
      const filename = `${domain}-${nextRev}.json.gz`;
      const doc = { version: 1, rev: nextRev, domain, updatedAtMs: nowMs, records: list };
      await writeGzipJSON(adapter, joinRemotePath(paths.snapshotsDir, filename), doc);
      manifestFiles[domain] = { file: filename, sha256: canonicalSha256(doc) };
    }

    const nextManifest = {
      version: 1,
      rev: nextRev,
      replaceEpoch: nextReplaceEpoch,
      updatedAtMs: nowMs,
      files: manifestFiles,
      coveredPeerSeqs,
    };
    await writePlainJSON(
      adapter,
      paths.snapshotsManifest,
      nextManifest,
      prevManifestRes?.etag ? { ifMatch: prevManifestRes.etag } : undefined,
    );
    const verifyManifest = await readPlainJSON(adapter, paths.snapshotsManifest);
    if (verifyManifest?.value?.rev !== nextRev || verifyManifest?.value?.replaceEpoch !== nextReplaceEpoch) {
      throw new SyncError('CAS_MISMATCH', { message: 'Authoritative snapshot manifest overwritten concurrently' });
    }

    // Delete ONLY the pre-enumerated old event files (never blindly wipe peer directories).
    for (const filePath of existingEventFilePaths) {
      await adapter.deletePath(filePath).catch(() => {});
    }
    await deleteOldSnapshots(adapter, paths.snapshotsDir, nextRev);

    return { rev: nextRev, replaceEpoch: nextReplaceEpoch };
  } finally {
    await releaseCompactLock(adapter, paths.compactLock);
  }
}
