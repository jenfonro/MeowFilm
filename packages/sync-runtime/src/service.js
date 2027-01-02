import { cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { mapBounded } from './concurrency.js';
import { fail, object, requireValue } from './errors.js';
import {
  PROVIDER_ORDER,
  SHARED_CONFIG_KEYS,
  canonicalSha256,
  normalizeEndpoint,
  normalizeRemotePath,
  validateQueuePlatform,
  validateSharedKey,
} from './canonical-json.js';
import { exportConnectPackage, importConnectPackage } from './package-codec.js';
import { SyncStore } from './store.js';
import { createSyncProvider } from './provider.js';
import { splitPushBatches } from './providers/http-provider.js';
import { extractBasePathFromServerRoot } from './file-engine/layout.js';
import { MigrationBackoffPoller } from './file-engine/migration-guard.js';

const PAN_PROVIDERS = new Set(['baidu', 'quark', 'uc', 'tianyi', 'yidong']);

// R1-01 + S1-01 (#1): Lifecycle & migration RPCs serialize on lifecycleTail holding lifecycleBarrier and NEVER enter activeOps.
const LIFECYCLE_METHODS = new Set([
  'profile.save',
  'server.setup',
  'package.import',
  'connect.cancelPending',
  'connect.resolveInitial',
  'subdir.migrate',
  'disconnect',
]);

function effectiveUsernameOf(profile) {
  if (!profile) return '';
  if (profile.providerKind === 'webdav' && profile.mode === 'server') {
    return profile.serverUsername || '';
  }
  return profile.username || '';
}

/** R1-15 + S1-07 (#13): Filter remote personal-stream records/events according to current mode, role & sub-options. */
function isPersonalDomainAllowed(domain, profile) {
  if (profile.mode !== 'server') return true;
  if (domain === 'film_scraper' || domain === 'film_cat_sources') return false;
  // Server admin film_pan_accounts uses shared/film_pan_accounts exclusively (single source of truth).
  if (domain === 'film_pan_accounts' && profile.serverRole === 'admin') return false;
  if (domain === 'music_sources' && profile.musicSyncMode === 'server') return false;
  if (domain === 'novel_sources' && profile.novelFollowServer) return false;
  return true;
}

export function createSyncService({ dataRoot, openDatabase, platform = 'windows', debug = null } = {}) {
  const ownQueuePlatform = platform === 'ios' ? 'ios' : 'windows';
  const store = new SyncStore(dataRoot, openDatabase, platform);

  let activeProvider = null;
  let activeProviderKind = null;
  // R1-01 / B1-1: Separate stopping (rejects new external RPCs) from closed (set ONLY after draining completes).
  let stopping = false;
  let closed = false;
  let closing = null;
  let pendingInitial = null; // { probeLatestSeq, remoteInfo, emptyRemote?, awaitingMigrationResume?, resolvingUseRemote? }
  let lifecycleTail = Promise.resolve();
  let lifecycleBarrier = null;
  let lifecycleBarrierDepth = 0;
  let releaseLifecycleBarrier = null;
  let lifecycleDisconnectCounter = 0;
  let pushTail = Promise.resolve();
  let syncInFlight = null;
  const activeOps = new Set();

  function enterLifecycleBarrier() {
    lifecycleBarrierDepth++;
    if (lifecycleBarrierDepth === 1) {
      lifecycleBarrier = new Promise(resolve => { releaseLifecycleBarrier = resolve; });
    }
    return () => {
      lifecycleBarrierDepth = Math.max(0, lifecycleBarrierDepth - 1);
      if (lifecycleBarrierDepth === 0) {
        const release = releaseLifecycleBarrier;
        lifecycleBarrier = null;
        releaseLifecycleBarrier = null;
        release?.();
      }
    };
  }

  // In-memory shared pan accounts pool (NEVER written to user's pan_accounts or SQLite play routes!).
  let sharedPanRevision = 0;
  const sharedPanAccounts = new Map(); // providerId -> { provider, revision, credentials }
  const sharedPanListeners = new Set();

  // In-memory shared VIP music cookies pool summary
  let sharedMusicCookiesCache = { etag: '', serverTimeMs: 0, cookies: [] };

  function emitDebug(level, event, data = {}, error = null) {
    if (!debug) return;
    debug.emit({
      level,
      cat: 'runtime-node',
      sub: 'sync.service',
      event,
      data,
      ...(error ? { error } : {}),
    });
  }

  function assertOpenForRpc() {
    if (stopping || closed) fail('CLOSED');
  }

  function assertNotClosed() {
    if (closed) fail('CLOSED');
  }

  function notifySharedPanChanged(reason) {
    const rev = ++sharedPanRevision;
    for (const [id, entry] of sharedPanAccounts.entries()) {
      sharedPanAccounts.set(id, Object.freeze({ ...entry, revision: rev }));
    }
    emitDebug('info', 'sync.shared_pan.updated', { reason, revision: rev, providers: [...sharedPanAccounts.keys()] });
    for (const listener of sharedPanListeners) {
      try { listener({ revision: rev, reason }); } catch { /* ignore listener errors */ }
    }
  }

  function clearSharedPanPool(reason) {
    const hadAny = sharedPanAccounts.size > 0;
    sharedPanAccounts.clear();
    if (hadAny || sharedPanRevision > 0) {
      notifySharedPanChanged(reason);
    }
  }

  function updateSharedPanPoolFromConfig(data) {
    const nextMap = new Map();
    const accountsObj = object(data?.accounts) ? data.accounts : (object(data) ? data : {});
    for (const [providerId, rawCreds] of Object.entries(accountsObj)) {
      if (!PAN_PROVIDERS.has(providerId) || !object(rawCreds)) continue;
      const creds = object(rawCreds.credentials) ? rawCreds.credentials : rawCreds;
      const hasNonEmpty = Object.values(creds).some(v =>
        (typeof v === 'string' && v.trim().length > 0) || (typeof v === 'number' && v > 0));
      if (!hasNonEmpty) continue;
      nextMap.set(providerId, cloneJSONValue(creds));
    }

    const prevSig = canonicalSha256(Object.fromEntries([...sharedPanAccounts.entries()].map(([k, v]) => [k, v.credentials])));
    const nextSig = canonicalSha256(Object.fromEntries([...nextMap.entries()]));
    if (prevSig === nextSig) return false;

    const rev = ++sharedPanRevision;
    sharedPanAccounts.clear();
    for (const [providerId, credentials] of nextMap.entries()) {
      sharedPanAccounts.set(providerId, Object.freeze({
        provider: providerId,
        revision: rev,
        credentials: Object.freeze(credentials),
      }));
    }
    emitDebug('info', 'sync.shared_pan.updated', { reason: 'config_pull', revision: rev, providers: [...sharedPanAccounts.keys()] });
    for (const listener of sharedPanListeners) {
      try { listener({ revision: rev, reason: 'config_pull' }); } catch { /* ignore */ }
    }
    return true;
  }

  const storeBridge = Object.freeze({
    getProfile: () => store.getProfile(),
    saveProfile: patch => store.saveProfile(patch),
    getDomainCursor: domain => store.getDomainCursor(domain),
    setDomainCursor: (domain, cursor, ts) => store.setDomainCursor(domain, cursor, ts),
    deleteDomainCursor: domain => store.deleteDomainCursor(domain),
    listPeerCursors: () => store.listPeerCursors(),
  });

  async function ensureProvider(kindOverride) {
    const profile = await store.getProfile();
    const kind = kindOverride ?? profile.providerKind;
    if (activeProvider && activeProviderKind === kind) return activeProvider;
    if (activeProvider) {
      await activeProvider.close().catch(() => {});
      activeProvider = null;
      activeProviderKind = null;
    }
    activeProvider = createSyncProvider(kind, storeBridge);
    activeProviderKind = kind;
    return activeProvider;
  }

  async function disconnectInternal({ disable = true, preserveMigration = false } = {}) {
    const exitBarrier = enterLifecycleBarrier();
    lifecycleDisconnectCounter++;
    try {
      pendingInitial = null;
      migrationPoller.stop();
      activeProvider?.beginDrain?.();
      // R1-01 + S1-01: lifecycleBarrier blocks new normal RPCs BEFORE activeOps; drain ONLY existing activeOps/pushTail/syncInFlight.
      await Promise.allSettled([pushTail, syncInFlight, ...activeOps]);
      activeProvider?.clearCache?.();
      if (activeProvider) {
        await activeProvider.close().catch(() => {});
        activeProvider = null;
        activeProviderKind = null;
      }
      clearSharedPanPool('disconnect');
      sharedMusicCookiesCache = { etag: '', serverTimeMs: 0, cookies: [] };
      const profile = await store.resetSyncState({ disable, preserveMigration });
      emitDebug('info', 'sync.disconnected', { disable });
      return profile;
    } finally {
      exitBarrier();
    }
  }

  function runLifecycle(fn) {
    const exitBarrier = enterLifecycleBarrier();
    const work = lifecycleTail.then(fn, fn);
    const settled = work.finally(exitBarrier);
    lifecycleTail = settled.catch(() => {});
    return settled;
  }

  const migrationPoller = new MigrationBackoffPoller({
    onProbe: async () => {
      if (stopping || closed || lifecycleBarrier) return false;
      const snapCounter = lifecycleDisconnectCounter;
      const profile = await store.getProfile();
      if (!profile.migrationPaused) return true;
      const provider = await ensureProvider(profile.providerKind);
      const lockRes = await provider.checkMigrationLock();
      if (stopping || closed || snapCounter !== lifecycleDisconnectCounter) return true;
      if (lockRes.status === 'in_progress' && !lockRes.isInitiator) {
        return false;
      }
      if (lockRes.status === 'completed' && lockRes.toRoot) {
        const nextBasePath = extractBasePathFromServerRoot(lockRes.toRoot);
        await store.saveProfile({ basePath: nextBasePath, migrationPaused: false, migrationStatusText: '' });
        emitDebug('info', 'sync.migration.followed', { nextBasePath });
        // S1-02 (#2): Clear awaitingMigrationResume so frontend re-runs first-connect confirmation;
        // NEVER invoke headless methods.trigger({}) (would drop pendingNativeApply). Only wake Node film push for enabled sessions.
        if (pendingInitial?.awaitingMigrationResume) {
          pendingInitial = null;
        } else if (profile.enabled && !pendingInitial) {
          scheduleNodeFilmPush();
        }
        return true;
      }
      if (lockRes.status === 'failed') {
        await store.saveProfile({ migrationPaused: true, migrationStatusText: `迁移失败: ${lockRes.error || 'MIGRATION_FAILED'}` });
        emitDebug('warn', 'sync.migration.failed', { errorCode: lockRes.error || 'MIGRATION_FAILED' });
        return true;
      }
      // status === 'none' (e.g. OpenList standard user switched cleanly and /shared/manifest.json is readable)
      await store.saveProfile({ migrationPaused: false, migrationStatusText: '' });
      emitDebug('info', 'sync.migration.resumed');
      if (pendingInitial?.awaitingMigrationResume) {
        pendingInitial = null;
      } else if (profile.enabled && !pendingInitial) {
        scheduleNodeFilmPush();
      }
      return true;
    },
    onTimeout: async () => {
      if (stopping || closed) return;
      await store.saveProfile({ migrationPaused: true, migrationStatusText: '服务器目录迁移等待超时，请检查后重试' }).catch(() => {});
      emitDebug('warn', 'sync.migration.timeout');
    },
  });

  function sanitizeProfile(profile) {
    if (!profile) return null;
    const hidden = Boolean(profile.credentialsHidden);
    const effectiveUsername = effectiveUsernameOf(profile);
    return {
      enabled: profile.enabled,
      providerKind: profile.providerKind,
      providerOrder: [...PROVIDER_ORDER],
      mode: profile.mode,
      endpoint: hidden ? '' : profile.endpoint,
      basePath: profile.providerKind === 'http' ? '' : profile.basePath,
      username: hidden ? '' : profile.username,
      hasPassword: Boolean(profile.password),
      serverUsername: profile.serverUsername,
      hasServerPassword: Boolean(profile.serverPassword),
      serverRole: profile.serverRole,
      credentialsHidden: hidden,
      musicSyncMode: profile.musicSyncMode,
      novelFollowServer: profile.novelFollowServer,
      deviceId: profile.deviceId,
      lastServerSeq: profile.lastServerSeq,
      migrationPaused: profile.migrationPaused,
      migrationStatusText: profile.migrationStatusText,
      lastSyncedAtMs: profile.lastSyncedAtMs,
      updatedAtMs: profile.updatedAtMs,
      effectiveUsername,
      isServerStandardUser: Boolean(profile.enabled && profile.mode === 'server' && profile.serverRole === 'user'),
      isServerAdmin: Boolean(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin'),
      pendingInitialConnection: Boolean(pendingInitial),
      pendingRemoteInfo: pendingInitial?.remoteInfo ? {
        hasData: Boolean(pendingInitial.remoteInfo.hasData),
        hasRecords: Boolean(pendingInitial.remoteInfo.hasRecords),
        hasNonEmptyQueue: Boolean(pendingInitial.remoteInfo.hasNonEmptyQueue),
      } : null,
      clockSkewMs: activeProvider?.getClockSkewMs?.() ?? 0,
    };
  }

  /**
   * R1-09 + BUG-07: When profile.migrationPaused is ALREADY true, automatic operations reject immediately
   * with MIGRATION_IN_PROGRESS without hitting the remote server; explicit sync.trigger passes forceProbe: true
   * to re-check remote lock status so a retried/completed migration recovers immediately.
   */
  async function guardMigrationBeforeOp(profile, provider, { throwOnPaused = false, forceProbe = false } = {}) {
    if (profile.providerKind === 'http' || profile.mode !== 'server') {
      return { paused: false, profile };
    }
    if (profile.migrationPaused && !forceProbe) {
      migrationPoller.start();
      if (throwOnPaused) fail('MIGRATION_IN_PROGRESS');
      return { paused: true, profile };
    }
    const lockRes = await provider.checkMigrationLock();
    if (lockRes.status === 'completed' && lockRes.toRoot) {
      const nextBasePath = extractBasePathFromServerRoot(lockRes.toRoot);
      const updated = await store.saveProfile({ basePath: nextBasePath, migrationPaused: false, migrationStatusText: '' });
      migrationPoller.stop();
      emitDebug('info', 'sync.migration.auto_switched', { nextBasePath });
      return { paused: false, profile: updated };
    }
    if (lockRes.status === 'in_progress' && !lockRes.isInitiator) {
      const updated = await store.saveProfile({
        migrationPaused: true,
        migrationStatusText: '管理员正在迁移服务器目录，同步已暂停等待完成',
      });
      migrationPoller.start();
      emitDebug('info', 'sync.migration.paused');
      if (throwOnPaused) fail('MIGRATION_IN_PROGRESS');
      return { paused: true, profile: updated };
    }
    if (lockRes.status === 'failed') {
      const updated = await store.saveProfile({
        migrationPaused: true,
        migrationStatusText: `服务器目录迁移失败: ${lockRes.error || 'MIGRATION_FAILED'}`,
      });
      migrationPoller.stop();
      if (throwOnPaused) fail('MIGRATION_IN_PROGRESS');
      return { paused: true, profile: updated };
    }
    if (profile.migrationPaused) {
      const updated = await store.saveProfile({ migrationPaused: false, migrationStatusText: '' });
      migrationPoller.stop();
      emitDebug('info', 'sync.migration.resumed');
      return { paused: false, profile: updated };
    }
    return { paused: false, profile };
  }

  function serializePush(run) {
    const work = pushTail.then(run, run);
    pushTail = work.catch(() => {});
    return work;
  }

  /**
   * R1-04:
   * - Revert callerClaimedMeta on ANY early exit (!enabled / pendingInitial / migrationPaused).
   * - Wrap claimNodeFilmHistory + splitPushBatches + remote push in unified try/catch reverting all undelivered claimed keys.
   * - On HTTP multi-batch push failure after >=1 batch already ACKed with rejectedNative, return partialError + rejectedNative
   *   so the client can apply winning snapshots from already-ACKed batches before surfacing the error.
   */
  async function executePushInternal({ events = [], includeNodeOutbox = true } = {}) {
    assertNotClosed();
    const nowMs = Date.now();
    const allEvents = [];
    const claimedMeta = [];

    for (const ev of events) {
      if (!object(ev) || typeof ev.domain !== 'string' || typeof ev.entityKey !== 'string') continue;
      allEvents.push({
        domain: ev.domain,
        entityKey: ev.entityKey,
        op: ev.op === 'delete' ? 'delete' : 'upsert',
        payload: ev.op === 'delete' ? null : ev.payload,
        clientUpdatedAtMs: ev.clientUpdatedAtMs ?? nowMs,
        clientSeq: ev.maxSeqIncluded ?? ev.clientSeq ?? 0,
      });
      if (Number.isSafeInteger(ev.maxSeqIncluded) && ev.maxSeqIncluded > 0) {
        claimedMeta.push({ domain: ev.domain, entityKey: ev.entityKey, maxSeqIncluded: ev.maxSeqIncluded });
      }
    }

    let profile = await store.getProfile();
    if (!profile.enabled || pendingInitial) {
      await store.revertInflightKeys(claimedMeta).catch(() => {});
      return { pushedCount: 0, ackedCount: 0, rejectedNative: [], skippedReason: 'not_enabled' };
    }
    if (profile.migrationPaused) {
      await store.revertInflightKeys(claimedMeta).catch(() => {});
      fail('MIGRATION_IN_PROGRESS');
    }

    const provider = await ensureProvider(profile.providerKind);
    const guard = await guardMigrationBeforeOp(profile, provider);
    if (guard.paused) {
      await store.revertInflightKeys(claimedMeta).catch(() => {});
      fail('MIGRATION_IN_PROGRESS');
    }
    profile = guard.profile;

    const rejectedNative = [];
    let pushedCount = 0;
    let ackedCount = 0;
    let latestSeq = profile.lastServerSeq;
    let serverTimeMs = nowMs;

    // Unified try/catch covering Node claim, batch splitting, and remote push (R1-04).
    let batches = null;
    let deliveredBatches = 0;
    let metaByKey = null;

    try {
      if (includeNodeOutbox) {
        const candidates = await store.prepareOutboxCandidates(nowMs);
        for (const cand of candidates) {
          if (cand.domain !== 'film_history') continue;
          if (allEvents.some(e => e.domain === 'film_history' && e.entityKey === cand.entityKey)) continue;
          const claimed = await store.claimFilmHistoryKey(cand.entityKey, nowMs);
          if (!claimed) continue;
          allEvents.push({
            domain: claimed.domain,
            entityKey: claimed.entityKey,
            op: claimed.op,
            payload: claimed.payload,
            clientUpdatedAtMs: claimed.clientUpdatedAtMs,
            clientSeq: claimed.clientSeq,
          });
          claimedMeta.push({
            domain: claimed.domain,
            entityKey: claimed.entityKey,
            maxSeqIncluded: claimed.maxSeqIncluded,
          });
        }
      }

      if (!allEvents.length) {
        return { pushedCount: 0, ackedCount: 0, rejectedNative: [], latestSeq: profile.lastServerSeq };
      }

      metaByKey = new Map(claimedMeta.map(m => [`${m.domain}\0${m.entityKey}`, m]));

      if (profile.providerKind === 'http') {
        batches = splitPushBatches(profile.deviceId, allEvents);
        for (const batch of batches) {
          const res = await provider.pushEvents({
            deviceId: profile.deviceId,
            events: batch,
            replaceAll: false,
            forceOverwrite: false,
            pruneMissingBeforeSeq: null,
          });
          const batchMeta = batch
            .map(ev => metaByKey.get(`${ev.domain}\0${ev.entityKey}`))
            .filter(Boolean);
          // S1-03 (#4): Advance deliveredBatches ONLY AFTER ackOutboxKeys succeeds so an ACK failure reverts this batch too!
          await store.ackOutboxKeys(batchMeta);
          deliveredBatches++;
          pushedCount += batch.length;
          ackedCount += batchMeta.length;
          latestSeq = res.latestSeq ?? latestSeq;
          serverTimeMs = res.serverTimeMs ?? serverTimeMs;

          if (Array.isArray(res.rejected) && res.rejected.length > 0) {
            const nodeRejected = [];
            const afterSeqMap = new Map();
            for (const rej of res.rejected) {
              const meta = metaByKey.get(`${rej.domain}\0${rej.entityKey}`);
              const maxSeq = meta?.maxSeqIncluded ?? 0;
              if (await store.hasNewerOutbox(rej.domain, rej.entityKey, maxSeq)) continue;
              if (rej.domain === 'film_history') {
                nodeRejected.push(rej);
                afterSeqMap.set(rej.entityKey, maxSeq);
              } else {
                rejectedNative.push({ ...rej, maxSeqIncluded: maxSeq });
              }
            }
            if (nodeRejected.length) {
              await store.applyRemoteFilmHistory(nodeRejected, { fullReplace: false, afterSeqMap });
            }
          }
        }
      } else {
        const res = await provider.pushEvents({ deviceId: profile.deviceId, events: allEvents });
        pushedCount = res.pushedCount ?? allEvents.length;
        await store.ackOutboxKeys(claimedMeta);
        ackedCount = claimedMeta.length;
      }
    } catch (error) {
      if (batches && metaByKey && deliveredBatches > 0) {
        const undeliveredMeta = batches.slice(deliveredBatches)
          .flat()
          .map(ev => metaByKey.get(`${ev.domain}\0${ev.entityKey}`))
          .filter(Boolean);
        await store.revertInflightKeys(undeliveredMeta).catch(() => {});
        // S1-03 (#4): NEVER downgrade ACCOUNT_IDENTITY_CHANGED into partialError; rethrow to trigger auto-disconnect!
        if (error?.code === 'ACCOUNT_IDENTITY_CHANGED') {
          throw error;
        }
        if (rejectedNative.length > 0) {
          emitDebug('warn', 'sync.push.partial_error', { code: error?.code ?? 'SYNC_FAILURE', pushedCount, ackedCount, rejectedCount: rejectedNative.length });
          return {
            pushedCount,
            ackedCount,
            rejectedNative,
            latestSeq,
            serverTimeMs,
            partialError: typeof error?.code === 'string' ? error.code : 'SYNC_FAILURE',
          };
        }
      } else {
        await store.revertInflightKeys(claimedMeta).catch(() => {});
      }
      throw error;
    }

    emitDebug('info', 'sync.push.done', { providerKind: profile.providerKind, pushedCount, ackedCount, rejectedCount: rejectedNative.length });
    return { pushedCount, ackedCount, rejectedNative, latestSeq, serverTimeMs };
  }

  function scheduleNodeFilmPush() {
    // R1-01 / B1-1 + S1-01: Check closed (not stopping) so Stage 1 film stop flush can still finish during Stage 2 drain;
    // if lifecycleBarrier is active (e.g. during subdir.migrate or disconnect), defer until barrier releases!
    if (closed) return;
    const launch = () => {
      if (closed || !store.cachedProfile?.enabled || store.cachedProfile?.migrationPaused || pendingInitial) return;
      void serializePush(() => executePushInternal({ events: [], includeNodeOutbox: true })).catch(error => {
        if (error?.code === 'ACCOUNT_IDENTITY_CHANGED') {
          void runLifecycle(() => disconnectInternal({ disable: true, preserveMigration: false })).catch(() => {});
        }
        emitDebug('warn', 'sync.push.background_error', { code: error?.code ?? 'SYNC_FAILURE' });
      });
    };
    if (lifecycleBarrier) {
      void lifecycleBarrier.then(launch);
      return;
    }
    launch();
  }

  async function pullSharedConfigsForServer(profile, provider) {
    if (profile.mode !== 'server') {
      return { pendingSharedApply: [], sharedCursors: {} };
    }
    if (provider.isDraining?.()) fail('CANCELLED');
    const manifestRes = await provider.readSharedManifest();
    const manifest = manifestRes?.manifest;
    if (!manifest || typeof manifest.items !== 'object') {
      return { pendingSharedApply: [], sharedCursors: {} };
    }

    const storedCursors = await store.listDomainCursors();
    if (provider.isDraining?.()) fail('CANCELLED');

    const isAdmin = profile.serverRole === 'admin';
    const targets = [];
    for (const key of SHARED_CONFIG_KEYS) {
      const entry = manifest.items[key];
      if (!entry || typeof entry.sha256 !== 'string') continue;

      if (!isAdmin) {
        if (key === 'music_sources' && profile.musicSyncMode !== 'server') continue;
        if (key === 'novel_sources' && !profile.novelFollowServer) continue;
      }

      const cursorKey = `shared.${key}`;
      const localSha = storedCursors[cursorKey]?.remoteCursor ?? '';
      const needsHydratePan = key === 'film_pan_accounts' && sharedPanAccounts.size === 0;
      if (localSha === entry.sha256 && !needsHydratePan) continue;

      targets.push({ key, entry, cursorKey, localSha });
    }

    if (!targets.length) {
      return { pendingSharedApply: [], sharedCursors: {} };
    }

    const configResults = await mapBounded(
      targets,
      SHARED_CONFIG_KEYS.length,
      item => provider.readSharedConfig(item.key),
      { shouldStop: () => Boolean(provider.isDraining?.()) },
    );

    const pendingSharedApply = [];
    const sharedCursors = {};
    for (let i = 0; i < targets.length; i++) {
      const { key, entry, cursorKey, localSha } = targets[i];
      const configRes = configResults[i];
      if (!configRes?.config) continue;

      const resolvedSha = configRes.config.sha256 ?? entry.sha256;

      if (key === 'film_pan_accounts') {
        // S1-07 (#13): Always update Node in-memory shared pan pool.
        updateSharedPanPoolFromConfig(configRes.config.data);
        if (!isAdmin) {
          // Standard user: NEVER expose shared film_pan_accounts to native layer; commit cursor and skip.
          await store.setDomainCursor(cursorKey, resolvedSha);
          continue;
        }
        // Admin cold-start memory hydration when native DB is already on the same sha256: skip redundant native write.
        if (localSha === resolvedSha) {
          continue;
        }
      }

      pendingSharedApply.push({
        key,
        sha256: resolvedSha,
        updatedAtMs: configRes.config.updatedAtMs ?? entry.updatedAtMs ?? 0,
        updatedBy: configRes.config.updatedBy ?? entry.updatedBy ?? '',
        data: configRes.config.data,
      });
      sharedCursors[cursorKey] = resolvedSha;
    }

    return { pendingSharedApply, sharedCursors };
  }

  // Public RPC methods (1:1 with apps/runtime/modules/sync.mjs)
  const methods = {
    async 'profile.get'() {
      assertOpenForRpc();
      const profile = await store.getProfile();
      return { profile: sanitizeProfile(profile) };
    },

    async 'profile.save'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const current = await store.getProfile();

      const nextProviderKind = input.providerKind !== undefined ? input.providerKind : current.providerKind;
      requireValue(PROVIDER_ORDER.includes(nextProviderKind), 'INVALID_REQUEST', { details: { field: 'providerKind' } });
      const nextMode = input.mode !== undefined ? input.mode : current.mode;
      requireValue(nextMode === 'single' || nextMode === 'server', 'INVALID_REQUEST', { details: { field: 'mode' } });

      const nextMusicSyncMode = input.musicSyncMode !== undefined ? input.musicSyncMode : current.musicSyncMode;
      requireValue(nextMusicSyncMode === 'server' || nextMusicSyncMode === 'shared', 'INVALID_REQUEST', { details: { field: 'musicSyncMode' } });
      const nextNovelFollowServer = input.novelFollowServer !== undefined ? Boolean(input.novelFollowServer) : current.novelFollowServer;

      // S1-06 (#10): Staying on the same hidden WebDAV server package preserves hidden DAV credentials & credentialsHidden = true
      // even when changing serverUsername / serverPassword / basePath / sub-options.
      // Truly switching providerKind / mode / endpoint / DAV username clears credentialsHidden and forbids inheriting old DAV password.
      const stayingOnHiddenWebdavServer =
        current.credentialsHidden &&
        current.providerKind === 'webdav' &&
        current.mode === 'server' &&
        nextProviderKind === 'webdav' &&
        nextMode === 'server' &&
        (!input.endpoint || normalizeEndpoint(input.endpoint) === current.endpoint) &&
        (!input.username || String(input.username).trim() === current.username);

      const rawEndpoint = (stayingOnHiddenWebdavServer && !input.endpoint)
        ? current.endpoint
        : (input.endpoint ?? current.endpoint);
      const nextEndpoint = normalizeEndpoint(rawEndpoint);
      const nextBasePath = nextProviderKind === 'http'
        ? ''
        : normalizeRemotePath(input.basePath !== undefined ? input.basePath : current.basePath);
      const nextUsername = (stayingOnHiddenWebdavServer && !input.username)
        ? current.username
        : String(input.username ?? current.username).trim();
      const nextServerUsername = input.serverUsername !== undefined ? String(input.serverUsername).trim() : current.serverUsername;

      const davIdentityChanged =
        nextProviderKind !== current.providerKind ||
        nextMode !== current.mode ||
        nextEndpoint !== current.endpoint ||
        nextUsername !== current.username;

      const connectionChanged =
        davIdentityChanged ||
        nextBasePath !== current.basePath ||
        nextServerUsername !== current.serverUsername;

      // R1-16 + S1-06 (#10): Inherit hidden DAV password ONLY while staying on the same hidden WebDAV package;
      // NEVER inherit old password/serverPassword across a genuine connection change.
      const nextPassword = (!connectionChanged || stayingOnHiddenWebdavServer)
        ? ((input.password === undefined || input.password === '') ? current.password : String(input.password))
        : String(input.password ?? '');
      const nextServerPassword = (!connectionChanged)
        ? ((input.serverPassword === undefined || input.serverPassword === '') ? current.serverPassword : String(input.serverPassword))
        : String(input.serverPassword ?? '');
      // BUG-08: credentialsHidden is ONLY valid for WebDAV server mode; switching to any other providerKind or mode forces false!
      const canHideCredentials = nextProviderKind === 'webdav' && nextMode === 'server';
      const nextCredentialsHidden = canHideCredentials
        ? (input.credentialsHidden !== undefined
          ? Boolean(input.credentialsHidden)
          : Boolean(stayingOnHiddenWebdavServer && !davIdentityChanged))
        : false;

      // Sub-options-only save while already connected: NEVER re-trigger initial connect confirmation (F6 + R1-15).
      if (current.enabled && !connectionChanged && input.reconnect !== true &&
          (input.password === undefined || input.password === '' || input.password === current.password) &&
          (input.serverPassword === undefined || input.serverPassword === '' || input.serverPassword === current.serverPassword)) {
        // R1-15: Switching back to server music sources or novel follow clears cached shared cursor so next sync re-applies.
        if (current.musicSyncMode !== 'server' && nextMusicSyncMode === 'server') {
          await store.deleteDomainCursor('shared.music_sources');
        }
        if (!current.novelFollowServer && nextNovelFollowServer) {
          await store.deleteDomainCursor('shared.novel_sources');
        }
        const updated = await store.saveProfile({
          musicSyncMode: nextMusicSyncMode,
          novelFollowServer: nextNovelFollowServer,
        });
        emitDebug('info', 'sync.profile.suboptions_saved', { musicSyncMode: nextMusicSyncMode, novelFollowServer: nextNovelFollowServer });
        return {
          saved: true,
          enabled: true,
          needsInitialResolution: false,
          needsInitialUpload: false,
          needsServerSetup: false,
          profile: sanitizeProfile(updated),
        };
      }

      if (current.enabled || connectionChanged) {
        await disconnectInternal({ disable: true, preserveMigration: false });
      }

      const savedDraft = await store.saveProfile({
        enabled: false,
        providerKind: nextProviderKind,
        mode: nextMode,
        endpoint: nextEndpoint,
        basePath: nextBasePath,
        username: nextUsername,
        password: nextPassword,
        cachedToken: '',
        serverUsername: nextMode === 'server' && nextProviderKind === 'webdav' ? nextServerUsername : '',
        serverPassword: nextMode === 'server' && nextProviderKind === 'webdav' ? nextServerPassword : '',
        serverRole: 'none',
        credentialsHidden: nextCredentialsHidden,
        musicSyncMode: nextMusicSyncMode,
        novelFollowServer: nextNovelFollowServer,
        lastServerSeq: 0,
      });

      const provider = await ensureProvider(nextProviderKind);

      if (nextProviderKind === 'http') {
        const health = await provider.probeServer();
        if (!health.initialized) {
          return {
            saved: true,
            enabled: false,
            needsServerSetup: true,
            needsInitialResolution: false,
            needsInitialUpload: false,
            profile: sanitizeProfile(savedDraft),
          };
        }
        await provider.authenticate({ username: nextUsername, password: nextPassword });
      } else if (nextProviderKind === 'openlist') {
        const authRes = await provider.authenticate({ username: nextUsername, password: nextPassword });
        const probe = await provider.probeServer();
        if (!probe.initialized) {
          if (nextMode === 'server') {
            return {
              saved: true,
              enabled: false,
              needsServerSetup: true,
              canInitializeServer: authRes.user.role === 'admin',
              needsInitialResolution: false,
              needsInitialUpload: false,
              profile: sanitizeProfile(await store.getProfile()),
            };
          }
          await provider.initializeServer({ mode: 'single' });
        }
      } else if (nextProviderKind === 'webdav') {
        const probe = await provider.probeServer();
        if (!probe.initialized) {
          if (nextMode === 'server') {
            return {
              saved: true,
              enabled: false,
              needsServerSetup: true,
              needsInitialResolution: false,
              needsInitialUpload: false,
              profile: sanitizeProfile(savedDraft),
            };
          }
          await provider.initializeServer({ mode: 'single' });
        }
        await provider.authenticate({ serverUsername: nextServerUsername, serverPassword: nextServerPassword });
      }

      let profileAfterAuth = await store.getProfile();
      const guard = await guardMigrationBeforeOp(profileAfterAuth, provider);
      profileAfterAuth = guard.profile;
      // R1-02: If migration is in progress during initial connect, keep pendingInitial & enabled=false so first-connect check is never skipped!
      if (guard.paused) {
        pendingInitial = { awaitingMigrationResume: true, probeLatestSeq: 0, remoteInfo: null };
        return {
          saved: true,
          enabled: false,
          needsServerSetup: false,
          needsInitialResolution: false,
          needsInitialUpload: false,
          migrationPaused: true,
          profile: sanitizeProfile(profileAfterAuth),
        };
      }

      const remoteInfo = await provider.checkRemoteHasData({ deviceId: profileAfterAuth.deviceId });
      if (remoteInfo.hasData) {
        pendingInitial = {
          probeLatestSeq: remoteInfo.latestSeq ?? 0,
          remoteInfo,
          emptyRemote: false,
        };
        emitDebug('info', 'sync.connect.pending_initial', {
          providerKind: nextProviderKind,
          hasRecords: remoteInfo.hasRecords,
          hasNonEmptyQueue: remoteInfo.hasNonEmptyQueue,
        });
        return {
          saved: true,
          enabled: false,
          needsServerSetup: false,
          needsInitialResolution: true,
          needsInitialUpload: false,
          remoteInfo: {
            hasData: true,
            hasRecords: remoteInfo.hasRecords,
            hasNonEmptyQueue: remoteInfo.hasNonEmptyQueue,
          },
          profile: sanitizeProfile(profileAfterAuth),
        };
      }

      // R1-02: Remote is empty -> return needsInitialUpload: true so client calls connect.resolveInitial('use_local') to upload existing local data!
      pendingInitial = {
        probeLatestSeq: remoteInfo.latestSeq ?? 0,
        remoteInfo,
        emptyRemote: true,
      };
      emitDebug('info', 'sync.connect.needs_initial_upload', { providerKind: nextProviderKind, mode: nextMode });
      return {
        saved: true,
        enabled: false,
        needsServerSetup: false,
        needsInitialResolution: false,
        needsInitialUpload: true,
        profile: sanitizeProfile(profileAfterAuth),
      };
    },

    async 'server.setup'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      const provider = await ensureProvider(profile.providerKind);
      const mode = input.mode === 'single' ? 'single' : 'server';
      const username = input.username ?? (profile.providerKind === 'webdav' ? profile.serverUsername : profile.username);
      const password = input.password ?? (profile.providerKind === 'webdav' ? profile.serverPassword : profile.password);

      const res = await provider.initializeServer({ mode, username, password });
      // R1-02: Cold server setup returns needsInitialUpload: true so client uploads existing local data via connect.resolveInitial('use_local')!
      pendingInitial = {
        probeLatestSeq: 0,
        remoteInfo: { hasData: false, hasRecords: false, hasNonEmptyQueue: false },
        emptyRemote: true,
      };
      const updatedProfile = await store.getProfile();
      emitDebug('info', 'sync.server.initialized', { providerKind: profile.providerKind, mode });
      return {
        initialized: true,
        enabled: false,
        needsInitialUpload: true,
        result: res,
        profile: sanitizeProfile(updatedProfile),
      };
    },

    async 'connect.resolveInitial'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const strategy = input.strategy;
      requireValue(strategy === 'use_remote' || strategy === 'use_local', 'INVALID_REQUEST', { details: { field: 'strategy' } });
      let profile = await store.getProfile();
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      const guard = await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      profile = guard.profile;

      if (strategy === 'use_remote') {
        // R1-02: Perform ALL remote reads (pullEvents + readQueues without swallowing + shared configs + cookies)
        // BEFORE mutating enabled=true, clearing outbox, or clearing pendingInitial!
        const pullResult = profile.providerKind === 'http'
          ? await provider.pullEvents({ deviceId: profile.deviceId, sinceSeq: 0, excludeSelf: false })
          : await provider.pullEvents({ deviceId: profile.deviceId, peerCursors: {}, localReplaceEpoch: -1, includeSelf: true });

        // Propagate readQueues failure (do NOT swallow!).
        const queuesRes = await provider.readQueues({ summaryOnly: false });
        const remoteOwnQueue = queuesRes?.queues?.[ownQueuePlatform] ?? null;

        const { pendingSharedApply, sharedCursors } = await pullSharedConfigsForServer(profile, provider);
        const cookiesRes = profile.mode === 'server'
          ? await provider.readSharedMusicCookies()
          : { cookies: [], etag: '', serverTimeMs: Date.now() };
        sharedMusicCookiesCache = cookiesRes;

        const allRecords = pullResult.records ?? [];
        const allEvents = pullResult.events ?? [];
        // S1-02 (#3): Authoritative use_remote overwrites Node film_history (forceOverwrite: true),
        // but keeps enabled=false, pendingInitial, and local outbox intact until native records + shared + queue
        // all succeed and call pull.ack({ ..., finalizeInitial: true })!
        await store.applyRemoteFilmHistory(allRecords.filter(r => r.domain === 'film_history'), { fullReplace: true, forceOverwrite: true });
        const nodeFilmEvents = allEvents.filter(e => e.domain === 'film_history');
        if (nodeFilmEvents.length) {
          await store.applyRemoteFilmHistory(nodeFilmEvents, { fullReplace: false, forceOverwrite: true });
        }

        pendingInitial = { ...(pendingInitial ?? {}), resolvingUseRemote: true };

        // R1-15 + S1-07 (#13): Filter personal stream records/events by current mode, role & sub-options.
        const nativeRecords = allRecords.filter(r => r.domain !== 'film_history' && isPersonalDomainAllowed(r.domain, profile));
        const nativeEvents = allEvents.filter(e => e.domain !== 'film_history' && isPersonalDomainAllowed(e.domain, profile));

        emitDebug('info', 'sync.initial.use_remote', {
          providerKind: profile.providerKind,
          recordCount: allRecords.length,
          eventCount: allEvents.length,
          hasOwnQueue: Boolean(remoteOwnQueue),
        });

        return {
          resolved: true,
          strategy: 'use_remote',
          pendingNativeApply: {
            mode: pullResult.mode,
            fullReplace: true,
            resetPeerCursors: Boolean(pullResult.resetPeerCursors),
            records: nativeRecords,
            events: nativeEvents,
            snapshotBaseSeq: pullResult.snapshotBaseSeq ?? null,
            nextSeq: pullResult.nextSeq ?? null,
            nextPeerCursors: pullResult.nextPeerCursors ?? null,
            nextReplaceEpoch: pullResult.nextReplaceEpoch ?? null,
          },
          pendingSharedApply,
          sharedCursors,
          remoteOwnQueue,
          sharedMusicCookies: cookiesRes,
          profile: sanitizeProfile(profile),
        };
      }

      // strategy === 'use_local' (R1-02 + R1-03)
      const capturedOutboxMaxSeq = await store.getMaxOutboxSeq();
      const localNativeRecords = Array.isArray(input.localRecords) ? input.localRecords : [];
      const nodeFilmRecords = await store.listAllFilmHistoryRecords();
      const combinedRecords = [...localNativeRecords, ...nodeFilmRecords];
      const nowMs = Date.now();
      let latestSeq = 0;
      let nextLastServerSeq = 0;
      let replaceEpoch = 0;
      let httpMultiBatch = false;

      if (profile.providerKind === 'http') {
        const events = combinedRecords.map((rec, idx) => ({
          domain: rec.domain,
          entityKey: rec.entityKey,
          op: 'upsert',
          payload: rec.payload,
          clientUpdatedAtMs: rec.clientUpdatedAtMs ?? nowMs,
          clientSeq: idx + 1,
        }));
        const res = await provider.pushUseLocalBatches({
          deviceId: profile.deviceId,
          events,
          probeLatestSeq: pendingInitial?.probeLatestSeq,
        });
        latestSeq = res.latestSeq ?? 0;
        httpMultiBatch = Boolean(res.multiBatch);
        // R1-03: On multi-batch overwrite, set lastServerSeq = Math.max(0, anchorSeq - 1) so concurrent writes >= anchorSeq are pulled!
        nextLastServerSeq = (httpMultiBatch && Number.isSafeInteger(res.anchorSeq))
          ? Math.max(0, res.anchorSeq - 1)
          : latestSeq;
      } else {
        const res = await provider.writeAuthoritativeUseLocal({
          deviceId: profile.deviceId,
          records: combinedRecords,
        });
        replaceEpoch = res.replaceEpoch ?? 1;
      }

      // Push own-platform queue slot ONLY BEFORE finalizing enabled=true or deleting http.replace_anchor_seq (R1-02 + R1-03)!
      const localQueue = object(input.localQueue) ? input.localQueue : null;
      await provider.writeQueue(ownQueuePlatform, {
        deviceId: profile.deviceId,
        isPlaying: Boolean(localQueue?.isPlaying),
        currentEntryId: String(localQueue?.currentEntryId ?? ''),
        currentTrackTitle: String(localQueue?.currentTrackTitle ?? ''),
        currentTrackArtist: String(localQueue?.currentTrackArtist ?? ''),
        trackCount: Number.isSafeInteger(localQueue?.trackCount) && localQueue.trackCount >= 0 ? localQueue.trackCount : 0,
        updatedAtMs: localQueue?.updatedAtMs ?? nowMs,
        payload: object(localQueue?.payload) ? localQueue.payload : { currentId: null, entries: [] },
      });

      // Both records AND queue succeeded -> finalize state, then remove anchor cursor & clear ONLY seq <= capturedOutboxMaxSeq!
      let finalProfile;
      if (profile.providerKind === 'http') {
        finalProfile = await store.saveProfile({ enabled: true, lastServerSeq: nextLastServerSeq, lastSyncedAtMs: nowMs });
        await store.deleteDomainCursor('http.replace_anchor_seq');
      } else {
        await store.setDomainCursor('file.replace_epoch', String(replaceEpoch), nowMs);
        finalProfile = await store.saveProfile({ enabled: true, lastSyncedAtMs: nowMs });
      }
      await store.clearOutboxUpTo(capturedOutboxMaxSeq);
      pendingInitial = null;

      emitDebug('info', 'sync.initial.use_local', {
        providerKind: profile.providerKind,
        recordCount: combinedRecords.length,
        latestSeq,
        nextLastServerSeq,
        replaceEpoch,
      });

      return {
        resolved: true,
        strategy: 'use_local',
        latestSeq,
        lastServerSeq: nextLastServerSeq,
        replaceEpoch,
        profile: sanitizeProfile(finalProfile),
      };
    },

    async 'connect.cancelPending'() {
      assertOpenForRpc();
      const profile = await disconnectInternal({ disable: true, preserveMigration: false });
      return { cancelled: true, profile: sanitizeProfile(profile) };
    },

    async 'password.change'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      requireValue(profile.enabled, 'NOT_INITIALIZED');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const res = await provider.changeOwnPassword({
        oldPassword: input.oldPassword,
        newPassword: input.newPassword,
      });
      emitDebug('info', 'sync.password.changed', { providerKind: profile.providerKind });
      return { updated: true, ...res };
    },

    async 'users.list'() {
      assertOpenForRpc();
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin', 'FORBIDDEN');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const users = await provider.listUsers();
      return { users };
    },

    async 'users.create'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin', 'FORBIDDEN');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const user = await provider.createUser({
        username: input.username,
        password: input.password,
        role: input.role ?? 'user',
      });
      emitDebug('info', 'sync.users.created', { providerKind: profile.providerKind, role: user.role ?? 'user' });
      return { user };
    },

    async 'users.update'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin', 'FORBIDDEN');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const patch = {};
      if (input.password !== undefined && input.password !== null) patch.password = input.password;
      if (input.role !== undefined && input.role !== null) patch.role = input.role;
      const user = await provider.updateUser(input.username, patch);
      emitDebug('info', 'sync.users.updated', { providerKind: profile.providerKind });
      return { user };
    },

    async 'users.delete'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin', 'FORBIDDEN');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const res = await provider.deleteUser(input.username);
      emitDebug('info', 'sync.users.deleted', { providerKind: profile.providerKind });
      return res;
    },

    async 'package.export'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin', 'FORBIDDEN');
      const targetUsername = typeof input.username === 'string' && input.username.trim() ? input.username.trim() : '';
      requireValue(targetUsername.length > 0, 'INVALID_REQUEST', { details: { field: 'username' } });
      const targetPassword = typeof input.password === 'string' ? input.password : '';
      const presets = {
        musicSyncMode: input.presets?.musicSyncMode === 'shared' ? 'shared' : 'server',
        novelFollowServer: input.presets?.novelFollowServer !== false,
      };

      if (profile.providerKind === 'webdav') {
        return exportConnectPackage({
          provider: 'webdav',
          mode: 'server',
          endpoint: profile.endpoint,
          basePath: profile.basePath,
          webdavUsername: profile.username,
          webdavPassword: profile.password,
          serverUsername: targetUsername,
          serverPassword: targetPassword,
          presets,
        });
      }
      return exportConnectPackage({
        provider: profile.providerKind,
        mode: 'server',
        endpoint: profile.endpoint,
        basePath: profile.providerKind === 'openlist' ? '' : undefined,
        username: targetUsername,
        password: targetPassword,
        presets,
      });
    },

    async 'package.import'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const raw = input.text ?? input.package;
      const decoded = importConnectPackage(raw);
      return {
        imported: {
          providerKind: decoded.provider,
          mode: decoded.mode,
          endpoint: decoded.credentialsHidden ? '' : decoded.endpoint,
          basePath: decoded.basePath,
          username: decoded.credentialsHidden ? '' : decoded.username,
          serverUsername: decoded.serverUsername,
          credentialsHidden: decoded.credentialsHidden,
          needsPasswordInput: decoded.needsPasswordInput,
          presets: decoded.presets,
        },
        draftApplied: await (async () => {
          if (input.applyDraft === false) return false;
          await disconnectInternal({ disable: true, preserveMigration: false });
          await store.saveProfile({
            enabled: false,
            providerKind: decoded.provider,
            mode: decoded.mode,
            endpoint: decoded.endpoint,
            basePath: decoded.basePath,
            username: decoded.username,
            password: decoded.password,
            serverUsername: decoded.serverUsername,
            serverPassword: decoded.serverPassword,
            credentialsHidden: decoded.credentialsHidden,
            musicSyncMode: decoded.presets.musicSyncMode,
            novelFollowServer: decoded.presets.novelFollowServer,
          });
          return true;
        })(),
      };
    },

    async 'subdir.migrate'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input) && typeof input.newBasePath === 'string', 'INVALID_REQUEST');
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin', 'FORBIDDEN');
      requireValue(profile.providerKind === 'openlist' || profile.providerKind === 'webdav', 'UNSUPPORTED_OPERATION');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      // S1-01 (#1): lifecycleBarrier is held for this lifecycle method; drain ALL in-flight ops before migrating!
      await Promise.allSettled([pushTail, syncInFlight, ...activeOps]);
      const result = await provider.migrateServerSubdir({ newBasePath: normalizeRemotePath(input.newBasePath) });
      const updated = await store.getProfile();
      emitDebug('info', 'sync.subdir.migrated', { providerKind: profile.providerKind, toRoot: result.toRoot });
      return { ...result, profile: sanitizeProfile(updated) };
    },

    async 'push.prepare'() {
      assertOpenForRpc();
      const candidates = await store.prepareOutboxCandidates(Date.now());
      return {
        candidates,
        nodeDomains: ['film_history'],
      };
    },

    async 'push.execute'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      return serializePush(() => executePushInternal({
        events: Array.isArray(input.events) ? input.events : [],
        includeNodeOutbox: input.includeNodeOutbox !== false,
      }));
    },

    async trigger(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      if (syncInFlight) return syncInFlight;
      const run = (async () => {
        let profile = await store.getProfile();
        if (!profile.enabled || pendingInitial) {
          return {
            enabled: false,
            pendingInitialConnection: Boolean(pendingInitial),
            pendingNativeApply: null,
            pendingSharedApply: [],
            sharedCursors: {},
            sharedMusicCookies: sharedMusicCookiesCache,
            pendingOutboxCandidates: [],
            migrationPaused: false,
            migrationStatusText: '',
            clockSkewMs: 0,
            profile: sanitizeProfile(profile),
          };
        }
        const provider = await ensureProvider(profile.providerKind);
        // BUG-07: Re-probe remote migration lock on explicit sync.trigger even when migrationPaused is true,
        // so a migration retried to 'completed' (or cleared lock) automatically switches root and resumes sync.
        const guard = await guardMigrationBeforeOp(profile, provider, { forceProbe: true });
        profile = guard.profile;
        if (guard.paused) {
          fail('MIGRATION_IN_PROGRESS');
        }

        // R1-13 & R1-17: Verify live session identity & refresh serverRole (HTTP /v1/auth/me, WebDAV users.json, OpenList /api/me).
        await (provider.verifySession?.() ?? Promise.resolve());
        profile = await store.getProfile();

        // 1. Push any ready Node-owned film_history outbox first.
        await serializePush(() => executePushInternal({ events: [], includeNodeOutbox: true })).catch(error => {
          if (error?.code === 'ACCOUNT_IDENTITY_CHANGED') throw error;
          emitDebug('warn', 'sync.trigger.node_push_error', { code: error?.code ?? 'SYNC_FAILURE' });
        });

        // 2. Pull remote personal records / delta events.
        let pullResult;
        if (profile.providerKind === 'http') {
          pullResult = await provider.pullEvents({
            deviceId: profile.deviceId,
            sinceSeq: profile.lastServerSeq,
            excludeSelf: true,
          });
        } else {
          const peerCursors = await store.listPeerCursors();
          const epochStr = (await store.getDomainCursor('file.replace_epoch'))?.remoteCursor;
          const localReplaceEpoch = epochStr && /^\d+$/.test(epochStr) ? Number(epochStr) : 0;
          pullResult = await provider.pullEvents({
            deviceId: profile.deviceId,
            peerCursors,
            localReplaceEpoch,
            includeSelf: false,
          });
        }

        if (provider.isDraining?.()) fail('CANCELLED');

        const allRecords = pullResult.records ?? [];
        const allEvents = pullResult.events ?? [];
        if (pullResult.mode === 'snapshot') {
          await store.applyRemoteFilmHistory(
            allRecords.filter(r => r.domain === 'film_history'),
            { fullReplace: Boolean(pullResult.fullReplace) },
          );
        }
        const nodeDeltaEvents = allEvents.filter(e => e.domain === 'film_history');
        if (nodeDeltaEvents.length) {
          await store.applyRemoteFilmHistory(nodeDeltaEvents, { fullReplace: false });
        }

        // 3. Pull shared configs & VIP music cookies if server mode.
        const includeShared = input.includeShared !== false;
        const includeCookies = input.includeCookies !== false;
        const { pendingSharedApply, sharedCursors } = includeShared
          ? await pullSharedConfigsForServer(profile, provider)
          : { pendingSharedApply: [], sharedCursors: {} };

        if (profile.mode === 'server' && includeCookies) {
          const cookiesRes = await provider.readSharedMusicCookies();
          if (!cookiesRes.notModified) {
            sharedMusicCookiesCache = cookiesRes;
          }
        }

        await store.pruneOldTombstones().catch(() => {});

        // R1-15: Filter personal stream records & events according to current mode & sub-options!
        const pendingOutboxCandidates = await store.prepareOutboxCandidates(Date.now());
        const nativeRecords = allRecords.filter(r => r.domain !== 'film_history' && isPersonalDomainAllowed(r.domain, profile));
        const nativeEvents = allEvents.filter(e => e.domain !== 'film_history' && isPersonalDomainAllowed(e.domain, profile));

        emitDebug('info', 'sync.trigger.done', {
          providerKind: profile.providerKind,
          mode: pullResult.mode,
          nativeRecordCount: nativeRecords.length,
          nativeEventCount: nativeEvents.length,
          sharedCount: pendingSharedApply.length,
          outboxCount: pendingOutboxCandidates.length,
        });

        return {
          enabled: true,
          migrationPaused: false,
          migrationStatusText: '',
          pendingNativeApply: {
            mode: pullResult.mode,
            fullReplace: Boolean(pullResult.fullReplace),
            resetPeerCursors: Boolean(pullResult.resetPeerCursors),
            records: nativeRecords,
            events: nativeEvents,
            snapshotBaseSeq: pullResult.snapshotBaseSeq ?? null,
            nextSeq: pullResult.nextSeq ?? null,
            nextPeerCursors: pullResult.nextPeerCursors ?? null,
            nextReplaceEpoch: pullResult.nextReplaceEpoch ?? null,
          },
          pendingSharedApply,
          sharedCursors,
          sharedMusicCookies: sharedMusicCookiesCache,
          pendingOutboxCandidates,
          serverTimeMs: pullResult.serverTimeMs ?? Date.now(),
          clockSkewMs: provider.getClockSkewMs?.() ?? 0,
          profile: sanitizeProfile(profile),
        };
      })();
      syncInFlight = run.then(
        value => { syncInFlight = null; return value; },
        error => { syncInFlight = null; throw error; },
      );
      return syncInFlight;
    },

    async 'pull.ack'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const finalizeInitial = input.finalizeInitial === true;
      if (finalizeInitial) {
        requireValue(pendingInitial !== null, 'NOT_INITIALIZED');
      }
      const profile = await store.commitPullAck({
        nextSeq: input.nextSeq,
        nextPeerCursors: input.nextPeerCursors,
        resetPeerCursors: input.resetPeerCursors === true,
        nextReplaceEpoch: input.nextReplaceEpoch,
        sharedCursors: input.sharedCursors,
        finalizeInitial,
      });
      if (finalizeInitial) {
        pendingInitial = null;
        emitDebug('info', 'sync.initial.use_remote.finalized', {
          providerKind: profile.providerKind,
          lastServerSeq: profile.lastServerSeq,
        });
      }
      return {
        acked: true,
        ...(finalizeInitial ? { finalizedInitial: true, profile: sanitizeProfile(profile) } : {}),
      };
    },

    async 'shared.config.get'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const key = validateSharedKey(input.key);
      requireValue(key !== 'film_pan_accounts', 'PERMISSION_DENIED');
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server', 'NOT_INITIALIZED');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      return provider.readSharedConfig(key);
    },

    async 'shared.config.publish'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const key = validateSharedKey(input.key);
      const profile = await store.getProfile();
      requireValue(profile.enabled && profile.mode === 'server' && profile.serverRole === 'admin', 'FORBIDDEN');
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const res = await provider.writeSharedConfig(key, {
        expectedSha256: input.expectedSha256 ?? null,
        data: input.data,
      });
      if (key === 'film_pan_accounts') {
        updateSharedPanPoolFromConfig(input.data);
      }
      if (res?.sha256) {
        await store.setDomainCursor(`shared.${key}`, res.sha256);
      }
      emitDebug('info', 'sync.shared_config.published', { key, unchanged: Boolean(res?.unchanged) });
      return res;
    },

    async 'shared.musicCookies.get'() {
      assertOpenForRpc();
      const profile = await store.getProfile();
      if (!profile.enabled || profile.mode !== 'server') {
        return { etag: '', serverTimeMs: Date.now(), cookies: [] };
      }
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      const res = await provider.readSharedMusicCookies();
      if (!res.notModified) {
        sharedMusicCookiesCache = res;
      }
      return sharedMusicCookiesCache;
    },

    async 'shared.musicCookies.publish'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input) && Array.isArray(input.accounts), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      if (!profile.enabled || profile.mode !== 'server') {
        return { appliedCount: 0, unchanged: true, stale: false };
      }
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const res = await provider.writeOwnMusicCookies({
        deviceId: profile.deviceId,
        updatedAtMs: Number.isSafeInteger(input.updatedAtMs) ? input.updatedAtMs : Date.now(),
        accounts: input.accounts,
      });
      emitDebug('info', 'sync.music_cookies.published', { count: input.accounts.length, unchanged: Boolean(res?.unchanged) });
      return res;
    },

    async 'queues.get'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const profile = await store.getProfile();
      if (!profile.enabled) {
        return { notModified: false, etag: '', serverTimeMs: Date.now(), clockSkewMs: 0, queues: { ios: null, windows: null } };
      }
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      const res = await provider.readQueues({ summaryOnly: input.summaryOnly === true });
      return {
        ...res,
        clockSkewMs: provider.getClockSkewMs?.() ?? 0,
      };
    },

    async 'queues.put'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input), 'INVALID_REQUEST');
      const targetPlatform = input.platform ? validateQueuePlatform(input.platform) : ownQueuePlatform;
      requireValue(targetPlatform === ownQueuePlatform, 'PERMISSION_DENIED');
      const profile = await store.getProfile();
      if (!profile.enabled || pendingInitial) {
        return { platform: targetPlatform, unchanged: true, skipped: true };
      }
      if (profile.migrationPaused) fail('MIGRATION_IN_PROGRESS');
      const provider = await ensureProvider(profile.providerKind);
      await guardMigrationBeforeOp(profile, provider, { throwOnPaused: true });
      const nowMs = Date.now();
      return provider.writeQueue(targetPlatform, {
        deviceId: profile.deviceId,
        isPlaying: Boolean(input.isPlaying),
        currentEntryId: String(input.currentEntryId ?? ''),
        currentTrackTitle: String(input.currentTrackTitle ?? ''),
        currentTrackArtist: String(input.currentTrackArtist ?? ''),
        trackCount: Number.isSafeInteger(input.trackCount) && input.trackCount >= 0 ? input.trackCount : 0,
        updatedAtMs: Number.isSafeInteger(input.updatedAtMs) ? input.updatedAtMs : nowMs,
        payload: object(input.payload) ? input.payload : { currentId: null, entries: [] },
      });
    },

    async 'app.foreground'(input = {}) {
      assertOpenForRpc();
      requireValue(object(input) && typeof input.foreground === 'boolean', 'INVALID_REQUEST');
      migrationPoller.setForeground(input.foreground);
      return { foreground: input.foreground, migrationPolling: migrationPoller.active };
    },

    async disconnect() {
      assertOpenForRpc();
      const profile = await disconnectInternal({ disable: true, preserveMigration: false });
      return { disconnected: true, profile: sanitizeProfile(profile) };
    },
  };

  // Read-only context injected into @meowfilm/pan-runtime (M8 + F9)
  const panContext = Object.freeze({
    getSavePathSegments() {
      const profile = store.cachedProfile;
      if (!profile?.enabled) return ['MeowFilm'];
      if (profile.mode === 'single') return ['meowfilm-sync'];
      const user = effectiveUsernameOf(profile);
      return user ? ['meowfilm-server', user] : ['meowfilm-server'];
    },
    getSharedAccount(providerId) {
      const profile = store.cachedProfile;
      if (!profile?.enabled || profile.mode !== 'server') return null;
      return sharedPanAccounts.get(providerId) ?? null;
    },
    getSharedRevision() {
      return sharedPanRevision;
    },
    subscribeSharedPan(listener) {
      if (typeof listener !== 'function') return () => {};
      sharedPanListeners.add(listener);
      return () => sharedPanListeners.delete(listener);
    },
  });

  // Hooks injected into @meowfilm/film-playback (F7 + F9 + G6-fix2)
  const filmHooks = Object.freeze({
    isEnabled() {
      return store.cachedProfile === null ? true : Boolean(store.cachedProfile.enabled);
    },
    onHistoryOutboxReady() {
      scheduleNodeFilmPush();
    },
    async releaseHistoryOutbox(targetId) {
      if (closed || (store.cachedProfile !== null && !store.cachedProfile.enabled)) return;
      await store.releaseOutboxKey('film_history', targetId).catch(() => {});
      scheduleNodeFilmPush();
    },
    onPreferencesOutboxReady() {
      // Native SyncCoordinator reads pending film_preferences outbox.
    },
    subscribeSharedPan(listener) {
      return panContext.subscribeSharedPan(listener);
    },
  });

  const ready = store.ready.then(profile => {
    if (profile?.migrationPaused) {
      migrationPoller.start();
    }
    return true;
  });
  ready.catch(() => {});

  return Object.freeze({
    ready,
    panContext,
    filmHooks,
    invoke(method, input = {}) {
      const handler = Object.hasOwn(methods, method) ? methods[method] : undefined;
      if (!handler) fail('METHOD_NOT_FOUND');
      assertOpenForRpc();
      // R1-01 + R1-17 + S1-01 (#1): Lifecycle/migration methods (and finalizeInitial pull.ack) serialize on lifecycleTail
      // holding lifecycleBarrier and NEVER enter activeOps; ACCOUNT_IDENTITY_CHANGED auto-disconnects BEFORE rethrowing!
      if (LIFECYCLE_METHODS.has(method) || (method === 'pull.ack' && input?.finalizeInitial === true)) {
        return runLifecycle(() => ready.then(() => handler(input)).catch(async error => {
          if (error?.code === 'ACCOUNT_IDENTITY_CHANGED') {
            await disconnectInternal({ disable: true, preserveMigration: false }).catch(() => {});
          }
          throw error;
        }));
      }
      // app.foreground only toggles migrationPoller foreground flag; never block UI foreground notifications on lifecycleBarrier.
      if (method === 'app.foreground') {
        return ready.then(() => handler(input));
      }
      // Normal RPCs await lifecycleBarrier BEFORE entering activeOps (zero deadlock, zero interleaving with disconnect/migrate!).
      return (async () => {
        await ready;
        while (lifecycleBarrier) {
          await lifecycleBarrier;
        }
        assertOpenForRpc();
        const op = Promise.resolve().then(() => handler(input));
        activeOps.add(op);
        try {
          return await op;
        } catch (error) {
          // Remove from activeOps BEFORE entering lifecycle disconnectInternal -> zero deadlock!
          activeOps.delete(op);
          if (error?.code === 'ACCOUNT_IDENTITY_CHANGED') {
            await runLifecycle(() => disconnectInternal({ disable: true, preserveMigration: false })).catch(() => {});
          }
          throw error;
        } finally {
          activeOps.delete(op);
        }
      })();
    },
    methodNames: Object.freeze(Object.keys(methods)),
    diagnostics() {
      const p = store.cachedProfile;
      return {
        stopping,
        closed,
        enabled: Boolean(p?.enabled),
        providerKind: p?.providerKind ?? 'http',
        mode: p?.mode ?? 'single',
        serverRole: p?.serverRole ?? 'none',
        migrationPaused: Boolean(p?.migrationPaused),
        migrationPolling: migrationPoller.active,
        sharedPanProviders: [...sharedPanAccounts.keys()],
        sharedPanRevision,
        activeOperations: activeOps.size,
      };
    },
    close() {
      return closing ??= (async () => {
        // R1-01 / B1-1 + S1-01: Reject new RPCs via stopping, drain Stage 1 film flushes & active ops BEFORE marking closed=true!
        stopping = true;
        migrationPoller.stop();
        activeProvider?.beginDrain?.();
        await Promise.allSettled([lifecycleTail, pushTail, syncInFlight, ...activeOps]);
        await Promise.allSettled([lifecycleTail, pushTail, syncInFlight, ...activeOps]);
        closed = true;
        sharedPanListeners.clear();
        sharedPanAccounts.clear();
        if (activeProvider) {
          await activeProvider.close().catch(() => {});
          activeProvider = null;
          activeProviderKind = null;
        }
        await store.close();
      })();
    },
  });
}
