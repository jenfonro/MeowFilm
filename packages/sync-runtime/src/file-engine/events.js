import { gzipSync, gunzipSync } from 'node:zlib';
import { compareLwwTuple, joinRemotePath, payloadDigest } from '../canonical-json.js';
import { FILE_PULL_CONCURRENCY, mapBounded } from '../concurrency.js';
import { SyncError } from '../errors.js';
import { personalSubPaths } from './layout.js';

const EVENT_FILE_RE = /^(\d+)-(\d+)\.json\.gz$/;
const CURSOR_THROTTLE_MS = 60_000;

export function parseEventFilename(name) {
  const m = EVENT_FILE_RE.exec(name);
  if (!m) return null;
  const seqFrom = Number(m[1]);
  const seqTo = Number(m[2]);
  if (!Number.isSafeInteger(seqFrom) || !Number.isSafeInteger(seqTo) || seqFrom < 1 || seqTo < seqFrom) return null;
  return { name, seqFrom, seqTo };
}

export async function readGzipJSON(adapter, path) {
  const res = await adapter.readBytes(path);
  if (!res) return null;
  try {
    const raw = gunzipSync(res.bytes);
    return { value: JSON.parse(raw.toString('utf8')), etag: res.etag ?? '' };
  } catch (cause) {
    throw new SyncError('UPSTREAM_FORMAT', { message: `Invalid gzip JSON at ${path}`, cause });
  }
}

export async function writeGzipJSON(adapter, path, value, options) {
  const compressed = gzipSync(Buffer.from(JSON.stringify(value), 'utf8'));
  return adapter.writeBytes(path, compressed, options);
}

export async function readPlainJSON(adapter, path) {
  const res = await adapter.readBytes(path);
  if (!res) return null;
  try {
    return { value: JSON.parse(res.bytes.toString('utf8')), etag: res.etag ?? '' };
  } catch (cause) {
    throw new SyncError('UPSTREAM_FORMAT', { message: `Invalid JSON at ${path}`, cause });
  }
}

export async function writePlainJSON(adapter, path, value, options) {
  return adapter.writeBytes(path, Buffer.from(JSON.stringify(value), 'utf8'), options);
}

export async function writeDeviceCursor(adapter, personalRoot, {
  deviceId,
  peerCursors = {},
  lastEventSeq = 0,
  nowMs = Date.now(),
  lastCursorWriteMs = 0,
  force = false,
}) {
  if (!force && lastCursorWriteMs > 0 && nowMs - lastCursorWriteMs < CURSOR_THROTTLE_MS) {
    return lastCursorWriteMs;
  }
  const paths = personalSubPaths(personalRoot);
  await adapter.mkdir(paths.cursorsDir);
  await writePlainJSON(adapter, joinRemotePath(paths.cursorsDir, `${deviceId}.json`), {
    version: 1,
    deviceId,
    lastSeenAtMs: nowMs,
    lastEventSeq,
    peerCursors,
  });
  return nowMs;
}

/** S1-04 (#11): Scan own track directory max seqTo when local file.local_event_seq is 0 to prevent range reuse. */
export async function findMaxTrackEventSeq(adapter, personalRoot, deviceId) {
  const paths = personalSubPaths(personalRoot);
  const trackDir = joinRemotePath(paths.eventsDir, deviceId);
  const entries = await adapter.listDir(trackDir);
  let maxSeq = 0;
  for (const entry of entries) {
    if (entry.isDir) continue;
    const parsed = parseEventFilename(entry.name);
    if (parsed && parsed.seqTo > maxSeq) maxSeq = parsed.seqTo;
  }
  return maxSeq;
}

export async function pushTrackEvents(adapter, personalRoot, { deviceId, events, startSeq, peerCursors = {}, nowMs = Date.now(), lastCursorWriteMs = 0 }) {
  const paths = personalSubPaths(personalRoot);
  if (!events.length) {
    return { pushedCount: 0, lastSeq: startSeq - 1, cursorWrittenAtMs: lastCursorWriteMs };
  }
  const trackDir = joinRemotePath(paths.eventsDir, deviceId);
  await adapter.mkdir(trackDir);

  let seq = startSeq;
  const enriched = events.map(ev => {
    const currentSeq = seq++;
    return {
      seq: currentSeq,
      domain: ev.domain,
      entityKey: ev.entityKey,
      op: ev.op,
      payload: ev.op === 'delete' ? null : ev.payload,
      payloadSha256: payloadDigest(ev.op, ev.payload),
      clientUpdatedAtMs: ev.clientUpdatedAtMs ?? nowMs,
      deviceId,
    };
  });
  const seqFrom = enriched[0].seq;
  const seqTo = enriched[enriched.length - 1].seq;
  const filePath = joinRemotePath(trackDir, `${seqFrom}-${seqTo}.json.gz`);
  await writeGzipJSON(adapter, filePath, { version: 1, deviceId, seqFrom, seqTo, createdAtMs: nowMs, events: enriched });

  // S1-04 (#11): Device cursor write is advisory; failure must NOT block persisting file.local_event_seq.
  const cursorWrittenAtMs = await writeDeviceCursor(adapter, personalRoot, {
    deviceId,
    peerCursors,
    lastEventSeq: seqTo,
    nowMs,
    lastCursorWriteMs,
  }).catch(() => lastCursorWriteMs);

  return { pushedCount: enriched.length, seqFrom, seqTo, lastSeq: seqTo, cursorWrittenAtMs };
}

async function loadSnapshotRecords(adapter, paths, manifest, { shouldStop } = {}) {
  if (manifest.files !== undefined && (manifest.files === null || typeof manifest.files !== 'object' || Array.isArray(manifest.files))) {
    throw new SyncError('UPSTREAM_FORMAT', { message: 'Invalid snapshot manifest.files' });
  }
  const files = manifest?.files ?? {};
  const entries = [];
  for (const [domain, info] of Object.entries(files)) {
    const filename = typeof info === 'string' ? info : info?.file;
    if (!filename || typeof filename !== 'string') {
      throw new SyncError('UPSTREAM_FORMAT', { message: `Invalid snapshot manifest entry for domain ${domain}` });
    }
    entries.push({ domain, filename });
  }

  const shardRecordLists = await mapBounded(entries, FILE_PULL_CONCURRENCY, async ({ domain, filename }) => {
    // S1-04 (#6): Missing or malformed referenced shard MUST abort pull (never skip and advance watermark!).
    const snap = await readGzipJSON(adapter, joinRemotePath(paths.snapshotsDir, filename));
    if (!snap) {
      throw new SyncError('SNAPSHOT_INCOMPLETE', { message: `Missing snapshot shard referenced by manifest: ${filename}` });
    }
    if (!snap.value || typeof snap.value !== 'object' || !Array.isArray(snap.value.records)) {
      throw new SyncError('UPSTREAM_FORMAT', { message: `Malformed snapshot shard: ${filename}` });
    }
    return snap.value.records.map(rec => ({
      domain: rec.domain ?? domain,
      entityKey: rec.entityKey,
      deleted: Boolean(rec.deleted),
      op: rec.deleted ? 'delete' : 'upsert',
      payload: rec.deleted ? null : rec.payload,
      payloadSha256: rec.deleted ? '' : (rec.payloadSha256 ?? payloadDigest('upsert', rec.payload)),
      clientUpdatedAtMs: rec.clientUpdatedAtMs ?? 0,
      deviceId: rec.deviceId ?? '',
    }));
  }, { shouldStop });

  const records = [];
  for (const list of shardRecordLists) {
    for (const rec of list) records.push(rec);
  }
  return records;
}

/**
 * Pull events from file backend with F5 + G4 + R1-06 + R1-07 + R1-08:
 * - Propagates non-NOT_FOUND I/O and parse errors.
 * - On replaceEpoch bump, resets nextPeerCursors cleanly to manifest.coveredPeerSeqs (resetPeerCursors: true).
 * - Folds delta events by (domain, entityKey) via compareLwwTuple before returning.
 * - NEVER commits peerCursors or file.replace_epoch directly; returns candidate watermarks for sync.pull.ack.
 */
export async function pullTrackEvents(adapter, personalRoot, { deviceId, peerCursors = {}, localReplaceEpoch = 0, includeSelf = false, shouldStop }) {
  if (shouldStop?.()) throw new SyncError('CANCELLED');
  const paths = personalSubPaths(personalRoot);
  // adapter.listDir returns [] on missing directory (404) and throws on network/auth/5xx errors.
  const [manifestRes, peerDirs] = await Promise.all([
    readPlainJSON(adapter, paths.snapshotsManifest),
    adapter.listDir(paths.eventsDir),
  ]);
  if (shouldStop?.()) throw new SyncError('CANCELLED');

  const manifest = manifestRes?.value ?? null;
  const remoteReplaceEpoch = Number.isSafeInteger(manifest?.replaceEpoch) ? manifest.replaceEpoch : 0;
  const coveredPeerSeqs = (manifest?.coveredPeerSeqs && typeof manifest.coveredPeerSeqs === 'object')
    ? manifest.coveredPeerSeqs : {};

  const peerIds = peerDirs
    .filter(entry => entry.isDir && (includeSelf || entry.name !== deviceId))
    .map(entry => entry.name)
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));

  const peerEntriesList = await mapBounded(peerIds, FILE_PULL_CONCURRENCY, async peerId => {
    const entries = await adapter.listDir(joinRemotePath(paths.eventsDir, peerId));
    return entries
      .filter(e => !e.isDir)
      .map(e => parseEventFilename(e.name))
      .filter(Boolean)
      .sort((a, b) => a.seqFrom - b.seqFrom || a.seqTo - b.seqTo);
  }, { shouldStop });

  const peerFileMap = new Map();
  for (let i = 0; i < peerIds.length; i++) {
    peerFileMap.set(peerIds[i], peerEntriesList[i]);
  }

  let needsSnapshot = false;
  let fullReplace = false;
  let resetPeerCursors = false;
  if (manifest && remoteReplaceEpoch > localReplaceEpoch) {
    needsSnapshot = true;
    fullReplace = true;
    resetPeerCursors = true;
  } else if (manifest) {
    for (const [peerId, coveredSeq] of Object.entries(coveredPeerSeqs)) {
      if (!includeSelf && peerId === deviceId) continue;
      if (!Number.isSafeInteger(coveredSeq) || coveredSeq <= 0) continue;
      const applied = peerCursors[peerId] ?? 0;
      if (coveredSeq > applied) {
        const files = peerFileMap.get(peerId) ?? [];
        const targetSeq = applied + 1;
        const hasCoveringFile = files.some(f => f.seqFrom <= targetSeq && f.seqTo >= targetSeq);
        if (!hasCoveringFile) {
          needsSnapshot = true;
          break;
        }
      }
    }
  }

  let snapshotRecords = [];
  // R1-06: On replaceEpoch bump (fullReplace), discard stale local peerCursors and start from coveredPeerSeqs.
  const nextPeerCursors = resetPeerCursors ? {} : { ...peerCursors };
  if (needsSnapshot && manifest) {
    snapshotRecords = await loadSnapshotRecords(adapter, paths, manifest, { shouldStop });
    for (const [peerId, coveredSeq] of Object.entries(coveredPeerSeqs)) {
      if (!includeSelf && peerId === deviceId) continue;
      if (Number.isSafeInteger(coveredSeq) && coveredSeq > (nextPeerCursors[peerId] ?? 0)) {
        nextPeerCursors[peerId] = coveredSeq;
      }
    }
  }

  // Collect all pending incremental event files in deterministic (peerId, seqFrom, seqTo) order.
  const pendingFiles = [];
  const appliedByPeer = new Map();
  for (const [peerId, files] of peerFileMap.entries()) {
    const applied = nextPeerCursors[peerId] ?? 0;
    appliedByPeer.set(peerId, applied);
    for (const file of files) {
      if (file.seqTo <= applied) continue;
      pendingFiles.push({ peerId, applied, file });
    }
  }

  const loadedFiles = await mapBounded(pendingFiles, FILE_PULL_CONCURRENCY, async ({ peerId, file }) => {
    // S1-04 (#6): Missing or malformed listed event file MUST abort pull (never skip and advance watermark!).
    const loaded = await readGzipJSON(adapter, joinRemotePath(paths.eventsDir, peerId, file.name));
    if (!loaded) {
      throw new SyncError('SNAPSHOT_INCOMPLETE', { message: `Listed event file missing during pull: ${peerId}/${file.name}` });
    }
    if (!loaded.value || typeof loaded.value !== 'object' || !Array.isArray(loaded.value.events)) {
      throw new SyncError('UPSTREAM_FORMAT', { message: `Malformed event file: ${peerId}/${file.name}` });
    }
    return loaded.value.events;
  }, { shouldStop });

  // Fold downloaded incremental events deterministically using pre-pull applied watermark per peer.
  const foldedEvents = new Map();
  const maxSeqByPeer = new Map(appliedByPeer);
  for (let i = 0; i < pendingFiles.length; i++) {
    const { peerId, applied } = pendingFiles[i];
    let maxSeq = maxSeqByPeer.get(peerId) ?? applied;
    for (const ev of loadedFiles[i]) {
      if (!Number.isSafeInteger(ev.seq) || ev.seq <= applied) continue;
      if (ev.seq > maxSeq) maxSeq = ev.seq;
      const isDelete = ev.op === 'delete';
      const candidate = {
        seq: ev.seq,
        domain: ev.domain,
        entityKey: ev.entityKey,
        deleted: isDelete,
        op: isDelete ? 'delete' : 'upsert',
        payload: isDelete ? null : ev.payload,
        payloadSha256: isDelete ? '' : payloadDigest('upsert', ev.payload),
        clientUpdatedAtMs: ev.clientUpdatedAtMs ?? 0,
        deviceId: ev.deviceId ?? peerId,
      };
      const mapKey = `${candidate.domain}\0${candidate.entityKey}`;
      const prev = foldedEvents.get(mapKey);
      if (!prev) {
        foldedEvents.set(mapKey, candidate);
      } else {
        const cmp = compareLwwTuple(candidate, prev);
        if (cmp > 0 || (cmp === 0 && candidate.seq > prev.seq)) {
          foldedEvents.set(mapKey, candidate);
        }
      }
    }
    maxSeqByPeer.set(peerId, maxSeq);
  }
  for (const [peerId, maxSeq] of maxSeqByPeer.entries()) {
    const applied = appliedByPeer.get(peerId) ?? 0;
    if (maxSeq > applied) {
      nextPeerCursors[peerId] = maxSeq;
    }
  }

  // S1-04 (#7): When needsSnapshot, merge snapshotRecords + incremental foldedEvents via compareLwwTuple
  // so older incremental events can NEVER overwrite newer snapshot records.
  if (needsSnapshot) {
    const mergedRecords = new Map();
    const mergeInto = rec => {
      const mapKey = `${rec.domain}\0${rec.entityKey}`;
      const prev = mergedRecords.get(mapKey);
      if (!prev) {
        mergedRecords.set(mapKey, rec);
        return;
      }
      const cmp = compareLwwTuple(rec, prev);
      if (cmp > 0 || (cmp === 0 && (rec.seq ?? 0) >= (prev.seq ?? 0))) {
        mergedRecords.set(mapKey, rec);
      }
    };
    for (const rec of snapshotRecords) mergeInto(rec);
    for (const ev of foldedEvents.values()) mergeInto(ev);

    return {
      mode: 'snapshot',
      fullReplace,
      resetPeerCursors,
      records: [...mergedRecords.values()],
      events: [],
      nextPeerCursors,
      nextReplaceEpoch: manifest ? remoteReplaceEpoch : localReplaceEpoch,
      totalEventFiles: [...peerFileMap.values()].reduce((sum, list) => sum + list.length, 0),
    };
  }

  const events = [...foldedEvents.values()].sort(
    (a, b) => (a.clientUpdatedAtMs - b.clientUpdatedAtMs) || (a.deviceId < b.deviceId ? -1 : a.deviceId > b.deviceId ? 1 : 0) || (a.seq - b.seq),
  );

  return {
    mode: 'delta',
    fullReplace,
    resetPeerCursors,
    records: [],
    events,
    nextPeerCursors,
    nextReplaceEpoch: manifest ? remoteReplaceEpoch : localReplaceEpoch,
    totalEventFiles: [...peerFileMap.values()].reduce((sum, list) => sum + list.length, 0),
  };
}

/**
 * R1-08: Fold snapshots + all peer event tracks by (domain, entityKey) via compareLwwTuple.
 * Only live (!deleted) records count as hasRecords; non-NOT_FOUND errors propagate.
 */
export async function checkFileRemoteHasData(adapter, personalRoot, { shouldStop } = {}) {
  if (shouldStop?.()) throw new SyncError('CANCELLED');
  const paths = personalSubPaths(personalRoot);
  const [manifestRes, peerDirs, iosQueueRes, windowsQueueRes] = await Promise.all([
    readPlainJSON(adapter, paths.snapshotsManifest),
    adapter.listDir(paths.eventsDir),
    readPlainJSON(adapter, joinRemotePath(paths.queuesDir, 'ios.json')),
    readPlainJSON(adapter, joinRemotePath(paths.queuesDir, 'windows.json')),
  ]);
  if (shouldStop?.()) throw new SyncError('CANCELLED');

  const folded = new Map();
  const mergeRecord = incoming => {
    const key = `${incoming.domain}\0${incoming.entityKey}`;
    const existing = folded.get(key);
    if (!existing) {
      folded.set(key, incoming);
      return;
    }
    const cmp = compareLwwTuple(incoming, existing);
    if (cmp > 0 || (cmp === 0 && (incoming.seq ?? 0) > (existing.seq ?? 0))) {
      folded.set(key, incoming);
    }
  };

  const manifest = manifestRes?.value ?? null;
  if (manifest?.files && typeof manifest.files === 'object') {
    const snapRecords = await loadSnapshotRecords(adapter, paths, manifest, { shouldStop });
    for (const rec of snapRecords) mergeRecord(rec);
  }

  const peerIds = peerDirs
    .filter(entry => entry.isDir)
    .map(entry => entry.name)
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));

  const peerFilesList = await mapBounded(peerIds, FILE_PULL_CONCURRENCY, async peerId => {
    const entries = await adapter.listDir(joinRemotePath(paths.eventsDir, peerId));
    return entries
      .filter(f => !f.isDir)
      .map(f => parseEventFilename(f.name))
      .filter(Boolean)
      .sort((a, b) => a.seqFrom - b.seqFrom || a.seqTo - b.seqTo);
  }, { shouldStop });

  const allEventFiles = [];
  for (let i = 0; i < peerIds.length; i++) {
    const peerId = peerIds[i];
    for (const file of peerFilesList[i]) {
      allEventFiles.push({ peerId, file });
    }
  }

  const loadedEventFiles = await mapBounded(allEventFiles, FILE_PULL_CONCURRENCY, async ({ peerId, file }) => {
    const loaded = await readGzipJSON(adapter, joinRemotePath(paths.eventsDir, peerId, file.name));
    if (!loaded) {
      throw new SyncError('SNAPSHOT_INCOMPLETE', { message: `Listed event file missing during remote check: ${peerId}/${file.name}` });
    }
    if (!loaded.value || typeof loaded.value !== 'object' || !Array.isArray(loaded.value.events)) {
      throw new SyncError('UPSTREAM_FORMAT', { message: `Malformed event file during remote check: ${peerId}/${file.name}` });
    }
    return loaded.value.events;
  }, { shouldStop });

  for (let i = 0; i < allEventFiles.length; i++) {
    const { peerId } = allEventFiles[i];
    for (const ev of loadedEventFiles[i]) {
      const isDelete = ev.op === 'delete';
      mergeRecord({
        seq: ev.seq ?? 0,
        domain: ev.domain,
        entityKey: ev.entityKey,
        deleted: isDelete,
        op: isDelete ? 'delete' : 'upsert',
        payload: isDelete ? null : ev.payload,
        payloadSha256: isDelete ? '' : payloadDigest('upsert', ev.payload),
        clientUpdatedAtMs: ev.clientUpdatedAtMs ?? 0,
        deviceId: ev.deviceId ?? peerId,
      });
    }
  }

  let hasRecords = false;
  for (const rec of folded.values()) {
    if (!rec.deleted) {
      hasRecords = true;
      break;
    }
  }

  const queues = {
    ios: (iosQueueRes?.value && typeof iosQueueRes.value === 'object') ? iosQueueRes.value : null,
    windows: (windowsQueueRes?.value && typeof windowsQueueRes.value === 'object') ? windowsQueueRes.value : null,
  };
  const hasNonEmptyQueue = (queues.ios != null && queues.ios.trackCount > 0) ||
    (queues.windows != null && queues.windows.trackCount > 0);

  return {
    hasData: hasRecords || hasNonEmptyQueue,
    hasRecords,
    hasNonEmptyQueue,
    queues,
    replaceEpoch: Number.isSafeInteger(manifest?.replaceEpoch) ? manifest.replaceEpoch : 0,
  };
}
