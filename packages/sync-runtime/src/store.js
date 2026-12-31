import { randomUUID } from 'node:crypto';
import { upsert } from '@meowfilm/storage/statements';
import { SyncError, requireValue } from './errors.js';

const PROFILE_COLUMNS = [
  'singleton', 'enabled', 'provider_kind', 'mode', 'endpoint', 'base_path',
  'username', 'password', 'cached_token', 'server_username', 'server_password',
  'server_role', 'credentials_hidden', 'music_sync_mode', 'novel_follow_server',
  'device_id', 'last_server_seq', 'migration_paused', 'migration_status_text',
  'last_synced_at_ms', 'updated_at_ms',
];

const PROFILE_PATCH_MAP = Object.freeze({
  enabled: { column: 'enabled', map: v => (v ? 1 : 0) },
  providerKind: { column: 'provider_kind', map: v => String(v) },
  mode: { column: 'mode', map: v => String(v) },
  endpoint: { column: 'endpoint', map: v => String(v) },
  basePath: { column: 'base_path', map: v => String(v) },
  username: { column: 'username', map: v => String(v) },
  password: { column: 'password', map: v => String(v) },
  cachedToken: { column: 'cached_token', map: v => String(v) },
  serverUsername: { column: 'server_username', map: v => String(v) },
  serverPassword: { column: 'server_password', map: v => String(v) },
  serverRole: { column: 'server_role', map: v => String(v) },
  credentialsHidden: { column: 'credentials_hidden', map: v => (v ? 1 : 0) },
  musicSyncMode: { column: 'music_sync_mode', map: v => String(v) },
  novelFollowServer: { column: 'novel_follow_server', map: v => (v ? 1 : 0) },
  deviceId: { column: 'device_id', map: v => String(v) },
  lastServerSeq: { column: 'last_server_seq', map: v => Number(v) },
  migrationPaused: { column: 'migration_paused', map: v => (v ? 1 : 0) },
  migrationStatusText: { column: 'migration_status_text', map: v => String(v) },
  lastSyncedAtMs: { column: 'last_synced_at_ms', map: v => Number(v) },
});

const HISTORY_COLUMNS = [
  'target_id', 'keyword', 'title', 'poster', 'content_kind', 'year',
  'tmdb_kind', 'tmdb_id', 'douban_kind', 'douban_id',
  'source_key', 'detail_id_kind', 'detail_id_text', 'line_id_kind', 'line_id_text', 'line_label',
  'share_provider', 'share_url', 'share_password',
  'candidate_id', 'file_name',
  'season', 'episode', 'global_episode', 'has_episode',
  'position_sec', 'duration_sec', 'paused', 'ended', 'played_at_ms', 'updated_at_ms', 'row_revision',
];

function detailValue(kind, textValue) {
  if (kind === null || textValue === null) return null;
  if (kind === 'integer') return Number(textValue);
  return textValue;
}

function detailKind(value) {
  return typeof value === 'number' ? 'integer' : value == null ? null : 'text';
}

function detailText(value) {
  return value == null ? null : String(value);
}

export function projectFilmHistoryRow(row) {
  const episode = {};
  if (row.season !== null) episode.season = row.season;
  if (row.episode !== null) episode.episode = row.episode;
  if (row.global_episode !== null) episode.globalEpisode = row.global_episode;
  return {
    targetId: row.target_id,
    keyword: row.keyword,
    title: row.title,
    poster: row.poster ?? '',
    ...(row.content_kind !== null ? { kind: row.content_kind } : {}),
    ...(row.year !== null ? { year: row.year } : {}),
    ...(row.tmdb_kind !== null && row.tmdb_id !== null ? { tmdb: { kind: row.tmdb_kind, id: row.tmdb_id } } : {}),
    ...(row.douban_kind !== null && row.douban_id !== null ? { douban: { kind: row.douban_kind, id: row.douban_id } } : {}),
    sourceKey: row.source_key,
    detailId: detailValue(row.detail_id_kind, row.detail_id_text),
    lineId: detailValue(row.line_id_kind, row.line_id_text),
    lineLabel: row.line_label ?? '',
    ...(row.share_provider !== null && row.share_url !== null ? {
      share: {
        provider: row.share_provider,
        url: row.share_url,
        ...(row.share_password !== null ? { password: row.share_password } : {}),
      },
    } : {}),
    candidateId: row.candidate_id,
    fileName: row.file_name ?? '',
    ...(row.has_episode ? { episode } : {}),
    position: row.position_sec,
    duration: row.duration_sec,
    paused: Boolean(row.paused),
    ended: Boolean(row.ended),
    ...(row.played_at_ms !== null ? { playedAt: row.played_at_ms } : {}),
    updatedAt: row.updated_at_ms,
  };
}

function rowToProfile(row) {
  if (!row) return null;
  return {
    enabled: Boolean(row.enabled),
    providerKind: row.provider_kind,
    mode: row.mode,
    endpoint: row.endpoint,
    basePath: row.base_path,
    username: row.username,
    password: row.password,
    cachedToken: row.cached_token,
    serverUsername: row.server_username,
    serverPassword: row.server_password,
    serverRole: row.server_role,
    credentialsHidden: Boolean(row.credentials_hidden),
    musicSyncMode: row.music_sync_mode,
    novelFollowServer: Boolean(row.novel_follow_server),
    deviceId: row.device_id,
    lastServerSeq: row.last_server_seq,
    migrationPaused: Boolean(row.migration_paused),
    migrationStatusText: row.migration_status_text,
    lastSyncedAtMs: row.last_synced_at_ms,
    updatedAtMs: row.updated_at_ms,
  };
}

function profileToValues(profile) {
  return [
    1,
    profile.enabled ? 1 : 0,
    profile.providerKind,
    profile.mode,
    profile.endpoint,
    profile.basePath,
    profile.username,
    profile.password,
    profile.cachedToken,
    profile.serverUsername,
    profile.serverPassword,
    profile.serverRole,
    profile.credentialsHidden ? 1 : 0,
    profile.musicSyncMode,
    profile.novelFollowServer ? 1 : 0,
    profile.deviceId,
    profile.lastServerSeq,
    profile.migrationPaused ? 1 : 0,
    profile.migrationStatusText,
    profile.lastSyncedAtMs,
    profile.updatedAtMs,
  ];
}

function defaultDeviceId(platform) {
  const prefix = platform === 'ios' ? 'ios' : platform === 'windows' ? 'win' : 'node';
  return `${prefix}-${randomUUID()}`;
}

export class SyncStore {
  #database;
  #platform;
  #closed = false;
  #closing;
  #ready;
  #cachedProfile = null;

  constructor(dataRoot, openDatabase, platform = 'node') {
    requireValue(typeof dataRoot === 'string' && dataRoot.length > 0 && typeof openDatabase === 'function', 'INVALID_REQUEST');
    this.#database = openDatabase(dataRoot, { role: 'data' });
    this.#platform = platform;
    this.#ready = this.#initialize();
    this.#ready.catch(() => {});
  }

  get ready() { return this.#ready; }
  get cachedProfile() { return this.#cachedProfile; }

  #assertOpen() {
    if (this.#closed) throw new SyncError('CLOSED');
  }

  async #initialize() {
    const nowMs = Date.now();
    const deviceId = defaultDeviceId(this.#platform);
    // G6-fix2: recover any orphaned 'inflight' outbox rows back to 'pending' on startup,
    // and ensure singleton sync_profile exists with a stable device_id.
    const [, [row]] = await this.#database.transaction([
      { sql: "UPDATE sync_outbox_events SET state = 'pending' WHERE state = 'inflight'", params: [] },
      { sql: `SELECT ${PROFILE_COLUMNS.join(',')} FROM sync_profile WHERE singleton = 1`, params: [], rows: true },
    ]);
    if (row) {
      this.#cachedProfile = rowToProfile(row);
      return this.#cachedProfile;
    }
    const initial = {
      enabled: false,
      providerKind: 'http',
      mode: 'single',
      endpoint: '',
      basePath: '',
      username: '',
      password: '',
      cachedToken: '',
      serverUsername: '',
      serverPassword: '',
      serverRole: 'none',
      credentialsHidden: false,
      musicSyncMode: 'server',
      novelFollowServer: true,
      deviceId,
      lastServerSeq: 0,
      migrationPaused: false,
      migrationStatusText: '',
      lastSyncedAtMs: 0,
      updatedAtMs: nowMs,
    };
    await this.#database.execute(
      `INSERT INTO sync_profile(${PROFILE_COLUMNS.join(',')}) VALUES(${PROFILE_COLUMNS.map(() => '?').join(',')}) ON CONFLICT(singleton) DO NOTHING`,
      profileToValues(initial),
    );
    const [stored] = await this.#database.query(`SELECT ${PROFILE_COLUMNS.join(',')} FROM sync_profile WHERE singleton = 1`);
    this.#cachedProfile = rowToProfile(stored) ?? initial;
    return this.#cachedProfile;
  }

  async getProfile() {
    this.#assertOpen();
    await this.#ready;
    const [row] = await this.#database.query(`SELECT ${PROFILE_COLUMNS.join(',')} FROM sync_profile WHERE singleton = 1`);
    this.#cachedProfile = rowToProfile(row);
    return this.#cachedProfile;
  }

  /** R1-05: Column-level atomic UPDATE inside a single transaction (no read-modify-write overwrite). */
  async saveProfile(patch) {
    this.#assertOpen();
    await this.#ready;
    const setClauses = [];
    const params = [];
    for (const [key, spec] of Object.entries(PROFILE_PATCH_MAP)) {
      if (Object.hasOwn(patch, key) && patch[key] !== undefined) {
        setClauses.push(`${spec.column} = ?`);
        params.push(spec.map(patch[key]));
      }
    }
    const updatedAtMs = patch.updatedAtMs ?? Date.now();
    setClauses.push('updated_at_ms = ?');
    params.push(updatedAtMs);
    const [, [row]] = await this.#database.transaction([
      { sql: `UPDATE sync_profile SET ${setClauses.join(', ')} WHERE singleton = 1`, params },
      { sql: `SELECT ${PROFILE_COLUMNS.join(',')} FROM sync_profile WHERE singleton = 1`, params: [], rows: true },
    ]);
    this.#cachedProfile = rowToProfile(row);
    return this.#cachedProfile;
  }

  async getDomainCursor(domain) {
    this.#assertOpen();
    await this.#ready;
    const [row] = await this.#database.query('SELECT remote_cursor, synced_at_ms FROM sync_domain_cursors WHERE domain = ?', [domain]);
    return row ? { remoteCursor: row.remote_cursor, syncedAtMs: row.synced_at_ms } : null;
  }

  async listDomainCursors() {
    this.#assertOpen();
    await this.#ready;
    const rows = await this.#database.query('SELECT domain, remote_cursor, synced_at_ms FROM sync_domain_cursors');
    return Object.fromEntries(rows.map(r => [r.domain, { remoteCursor: r.remote_cursor, syncedAtMs: r.synced_at_ms }]));
  }

  async setDomainCursor(domain, remoteCursor, syncedAtMs = Date.now()) {
    this.#assertOpen();
    await this.#ready;
    const stmt = upsert('sync_domain_cursors', ['domain', 'remote_cursor', 'synced_at_ms'], [domain, String(remoteCursor), syncedAtMs], ['domain']);
    await this.#database.execute(stmt.sql, stmt.params);
  }

  async deleteDomainCursor(domain) {
    this.#assertOpen();
    await this.#ready;
    await this.#database.execute('DELETE FROM sync_domain_cursors WHERE domain = ?', [domain]);
  }

  async listPeerCursors() {
    this.#assertOpen();
    await this.#ready;
    const rows = await this.#database.query('SELECT peer_device_id, last_applied_seq, updated_at_ms FROM sync_peer_cursors');
    return Object.fromEntries(rows.map(r => [r.peer_device_id, r.last_applied_seq]));
  }

  async commitPullAck({ nextSeq, nextPeerCursors, resetPeerCursors = false, nextReplaceEpoch, sharedCursors, finalizeInitial = false, nowMs = Date.now() }) {
    this.#assertOpen();
    await this.#ready;
    const statements = [];
    if (Number.isSafeInteger(nextSeq) && nextSeq >= 0) {
      statements.push({
        sql: 'UPDATE sync_profile SET last_server_seq = MAX(last_server_seq, ?), enabled = CASE WHEN ? = 1 THEN 1 ELSE enabled END, last_synced_at_ms = ?, updated_at_ms = ? WHERE singleton = 1',
        params: [nextSeq, finalizeInitial ? 1 : 0, nowMs, nowMs],
      });
    } else {
      statements.push({
        sql: 'UPDATE sync_profile SET enabled = CASE WHEN ? = 1 THEN 1 ELSE enabled END, last_synced_at_ms = ?, updated_at_ms = ? WHERE singleton = 1',
        params: [finalizeInitial ? 1 : 0, nowMs, nowMs],
      });
    }
    // R1-06: On replaceEpoch bump (fullReplace), replace peer cursors baseline cleanly instead of MAXing stale watermarks.
    if (resetPeerCursors) {
      statements.push({ sql: 'DELETE FROM sync_peer_cursors', params: [] });
    }
    if (nextPeerCursors && typeof nextPeerCursors === 'object') {
      for (const [peerDeviceId, seq] of Object.entries(nextPeerCursors)) {
        if (!Number.isSafeInteger(seq) || seq < 0) continue;
        statements.push({
          sql: resetPeerCursors
            ? 'INSERT INTO sync_peer_cursors(peer_device_id, last_applied_seq, updated_at_ms) VALUES(?, ?, ?) ON CONFLICT(peer_device_id) DO UPDATE SET last_applied_seq = excluded.last_applied_seq, updated_at_ms = excluded.updated_at_ms'
            : 'INSERT INTO sync_peer_cursors(peer_device_id, last_applied_seq, updated_at_ms) VALUES(?, ?, ?) ON CONFLICT(peer_device_id) DO UPDATE SET last_applied_seq = MAX(sync_peer_cursors.last_applied_seq, excluded.last_applied_seq), updated_at_ms = excluded.updated_at_ms',
          params: [peerDeviceId, seq, nowMs],
        });
      }
    }
    if (Number.isSafeInteger(nextReplaceEpoch) && nextReplaceEpoch >= 0) {
      statements.push(upsert('sync_domain_cursors', ['domain', 'remote_cursor', 'synced_at_ms'], ['file.replace_epoch', String(nextReplaceEpoch), nowMs], ['domain']));
    }
    if (sharedCursors && typeof sharedCursors === 'object') {
      for (const [domain, cursor] of Object.entries(sharedCursors)) {
        if (typeof cursor !== 'string') continue;
        statements.push(upsert('sync_domain_cursors', ['domain', 'remote_cursor', 'synced_at_ms'], [domain, cursor, nowMs], ['domain']));
      }
    }
    // S1-02 (#3): Finalizing use_remote atomically clears local outbox in the same transaction that commits enabled=1 and cursors.
    if (finalizeInitial) {
      statements.push({ sql: 'DELETE FROM sync_outbox_events', params: [] });
    }
    if (statements.length) {
      await this.#database.transaction(statements);
      return this.getProfile();
    }
    return this.getProfile();
  }

  /**
   * G6-fix2: Group by (domain, entity_key) FIRST taking latest = argmax(seq),
   * and ONLY include keys whose latest row has state == 'pending' && available_at_ms <= nowMs.
   */
  async prepareOutboxCandidates(nowMs = Date.now()) {
    this.#assertOpen();
    await this.#ready;
    const rows = await this.#database.query(
      'SELECT seq, domain, entity_key, op, state, available_at_ms, updated_at_ms FROM sync_outbox_events ORDER BY seq ASC',
    );
    const latestByKey = new Map();
    for (const row of rows) {
      latestByKey.set(`${row.domain}\0${row.entity_key}`, row);
    }
    const candidates = [];
    for (const latest of latestByKey.values()) {
      if (latest.state === 'pending' && latest.available_at_ms <= nowMs) {
        candidates.push({
          domain: latest.domain,
          entityKey: latest.entity_key,
          op: latest.op,
          seq: latest.seq,
          availableAtMs: latest.available_at_ms,
          updatedAtMs: latest.updated_at_ms,
        });
      }
    }
    return candidates;
  }

  /**
   * G6-fix2 atomic claim & projection for Node-owned film_history inside a single short BEGIN IMMEDIATE transaction.
   * Re-checks latest row (state == 'pending' && available_at_ms <= nowMs), reads authoritative film_history,
   * and marks seq <= latest.seq as 'inflight' in the same transaction.
   */
  async claimFilmHistoryKey(entityKey, nowMs = Date.now()) {
    this.#assertOpen();
    await this.#ready;
    const [[latest], [historyRow]] = await this.#database.transaction([
      {
        sql: "SELECT seq, op, state, available_at_ms, updated_at_ms FROM sync_outbox_events WHERE domain = 'film_history' AND entity_key = ? ORDER BY seq DESC LIMIT 1",
        params: [entityKey],
        rows: true,
      },
      {
        sql: `SELECT ${HISTORY_COLUMNS.join(',')} FROM film_history WHERE target_id = ?`,
        params: [entityKey],
        rows: true,
      },
      {
        sql: `UPDATE sync_outbox_events
              SET state = 'inflight'
              WHERE domain = 'film_history' AND entity_key = ?
                AND EXISTS (
                  SELECT 1 FROM (
                    SELECT state, available_at_ms FROM sync_outbox_events
                    WHERE domain = 'film_history' AND entity_key = ?
                    ORDER BY seq DESC LIMIT 1
                  ) latest
                  WHERE latest.state = 'pending' AND latest.available_at_ms <= ?
                )
                AND seq <= (
                  SELECT seq FROM sync_outbox_events
                  WHERE domain = 'film_history' AND entity_key = ?
                  ORDER BY seq DESC LIMIT 1
                )`,
        params: [entityKey, entityKey, nowMs, entityKey],
      },
    ]);
    if (!latest || latest.state !== 'pending' || latest.available_at_ms > nowMs) {
      return null;
    }
    if (latest.op === 'delete' || !historyRow) {
      return {
        domain: 'film_history',
        entityKey,
        op: 'delete',
        payload: null,
        clientUpdatedAtMs: latest.updated_at_ms,
        clientSeq: latest.seq,
        maxSeqIncluded: latest.seq,
      };
    }
    return {
      domain: 'film_history',
      entityKey,
      op: 'upsert',
      payload: projectFilmHistoryRow(historyRow),
      clientUpdatedAtMs: latest.updated_at_ms,
      clientSeq: latest.seq,
      maxSeqIncluded: latest.seq,
    };
  }

  /** G6-fix2 explicit release: only pending rows with available_at_ms > 0 are zeroed. */
  async releaseOutboxKey(domain, entityKey) {
    this.#assertOpen();
    await this.#ready;
    await this.#database.execute(
      "UPDATE sync_outbox_events SET available_at_ms = 0 WHERE domain = ? AND entity_key = ? AND state = 'pending' AND available_at_ms > 0",
      [domain, entityKey],
    );
  }

  /** F7 + G6-fix2: per-key exact ACK deletion preserving newer seq > maxSeqIncluded. */
  async ackOutboxKeys(items) {
    this.#assertOpen();
    await this.#ready;
    const valid = items.filter(i => i && typeof i.domain === 'string' && typeof i.entityKey === 'string' && Number.isSafeInteger(i.maxSeqIncluded) && i.maxSeqIncluded > 0);
    if (!valid.length) return;
    await this.#database.transaction(valid.map(item => ({
      sql: 'DELETE FROM sync_outbox_events WHERE domain = ? AND entity_key = ? AND seq <= ?',
      params: [item.domain, item.entityKey, item.maxSeqIncluded],
    })));
  }

  /** G6-fix2: revert inflight rows back to pending on push failure / undelivered batch. */
  async revertInflightKeys(items) {
    this.#assertOpen();
    await this.#ready;
    const valid = items.filter(i => i && typeof i.domain === 'string' && typeof i.entityKey === 'string' && Number.isSafeInteger(i.maxSeqIncluded) && i.maxSeqIncluded > 0);
    if (!valid.length) return;
    await this.#database.transaction(valid.map(item => ({
      sql: "UPDATE sync_outbox_events SET state = 'pending' WHERE domain = ? AND entity_key = ? AND seq <= ? AND state = 'inflight'",
      params: [item.domain, item.entityKey, item.maxSeqIncluded],
    })));
  }

  async clearOutbox() {
    this.#assertOpen();
    await this.#ready;
    await this.#database.execute('DELETE FROM sync_outbox_events');
  }

  /** R1-02: Capture highest outbox seq before use_local upload so edits during upload are preserved. */
  async getMaxOutboxSeq() {
    this.#assertOpen();
    await this.#ready;
    const [row] = await this.#database.query('SELECT COALESCE(MAX(seq), 0) AS max_seq FROM sync_outbox_events');
    return row?.max_seq ?? 0;
  }

  async clearOutboxUpTo(maxSeq) {
    this.#assertOpen();
    await this.#ready;
    if (!Number.isSafeInteger(maxSeq) || maxSeq <= 0) return;
    await this.#database.execute('DELETE FROM sync_outbox_events WHERE seq <= ?', [maxSeq]);
  }

  async hasNewerOutbox(domain, entityKey, afterSeq = 0) {
    this.#assertOpen();
    await this.#ready;
    const rows = await this.#database.query(
      'SELECT 1 AS hit FROM sync_outbox_events WHERE domain = ? AND entity_key = ? AND seq > ? LIMIT 1',
      [domain, entityKey, afterSeq],
    );
    return rows.length > 0;
  }

  async listAllFilmHistoryRecords() {
    this.#assertOpen();
    await this.#ready;
    const rows = await this.#database.query(`SELECT ${HISTORY_COLUMNS.join(',')} FROM film_history ORDER BY updated_at_ms DESC, target_id DESC`);
    return rows.map(row => ({
      domain: 'film_history',
      entityKey: row.target_id,
      op: 'upsert',
      payload: projectFilmHistoryRow(row),
      clientUpdatedAtMs: row.updated_at_ms,
    }));
  }

  /**
   * R1-05 + S1-02 (#3) + S1-04 (#7): Apply remote film_history inside a single BEGIN IMMEDIATE transaction
   * with conditional SQL checking sync_outbox_events dirty keys (bypassed only on explicit use_remote forceOverwrite)
   * and LWW updated_at_ms on BOTH upsert and delete (zero TOCTOU race, zero outbox feedback).
   */
  async applyRemoteFilmHistory(items, { fullReplace = false, forceOverwrite = false, afterSeqMap = null } = {}) {
    this.#assertOpen();
    await this.#ready;
    const statements = [];
    const remoteKeys = new Set();
    const updateCols = HISTORY_COLUMNS.slice(1, -1).map(col => `${col} = excluded.${col}`).join(', ');
    const placeholders = HISTORY_COLUMNS.map(() => '?').join(', ');
    const skipLwwFlag = (fullReplace || forceOverwrite) ? 1 : 0;
    const forceFlag = forceOverwrite ? 1 : 0;

    for (const item of items) {
      if (!item || item.domain !== 'film_history' || typeof item.entityKey !== 'string' || !item.entityKey.startsWith('work:')) continue;
      const key = item.entityKey;
      const minSeq = afterSeqMap?.get(key) ?? 0;
      const isDelete = item.op === 'delete' || item.deleted === true || item.payload === null;
      if (isDelete) {
        const incomingDeletedAt = Number.isSafeInteger(item.clientUpdatedAtMs)
          ? item.clientUpdatedAtMs
          : (Number.isSafeInteger(item.updatedAtMs) ? item.updatedAtMs : 0);
        statements.push({
          sql: `DELETE FROM film_history
                WHERE target_id = ?
                  AND (? = 1 OR updated_at_ms <= ?)
                  AND (? = 1 OR NOT EXISTS (
                    SELECT 1 FROM sync_outbox_events
                    WHERE domain = 'film_history' AND entity_key = ? AND seq > ?
                  ))`,
          params: [key, skipLwwFlag, incomingDeletedAt, forceFlag, key, minSeq],
        });
        continue;
      }
      const p = item.payload;
      if (!p || typeof p !== 'object') continue;
      remoteKeys.add(key);
      const incomingUpdatedAt = Number.isSafeInteger(p.updatedAt) ? p.updatedAt : (item.clientUpdatedAtMs ?? Date.now());
      const ep = p.episode && typeof p.episode === 'object' ? p.episode : {};
      const hasEpisode = Boolean(p.episode && Object.keys(ep).length > 0);
      const values = [
        key,
        String(p.keyword ?? p.title ?? key.slice(5)),
        String(p.title ?? p.keyword ?? key.slice(5)),
        typeof p.poster === 'string' ? p.poster : '',
        p.kind === 'movie' || p.kind === 'tv' ? p.kind : null,
        Number.isSafeInteger(p.year) && p.year > 0 ? p.year : null,
        p.tmdb?.kind === 'movie' || p.tmdb?.kind === 'tv' ? p.tmdb.kind : null,
        Number.isSafeInteger(p.tmdb?.id) && p.tmdb.id > 0 ? p.tmdb.id : null,
        p.douban?.kind === 'movie' || p.douban?.kind === 'tv' ? p.douban.kind : null,
        typeof p.douban?.id === 'string' && p.douban.id ? p.douban.id : null,
        String(p.sourceKey ?? ''),
        detailKind(p.detailId ?? '') ?? 'text',
        detailText(p.detailId ?? '') ?? '',
        detailKind(p.lineId ?? '') ?? 'text',
        detailText(p.lineId ?? '') ?? '',
        typeof p.lineLabel === 'string' ? p.lineLabel : '',
        typeof p.share?.provider === 'string' && typeof p.share?.url === 'string' ? p.share.provider : null,
        typeof p.share?.provider === 'string' && typeof p.share?.url === 'string' ? p.share.url : null,
        typeof p.share?.provider === 'string' && typeof p.share?.url === 'string' && typeof p.share?.password === 'string' ? p.share.password : null,
        String(p.candidateId ?? ''),
        typeof p.fileName === 'string' ? p.fileName : '',
        Number.isSafeInteger(ep.season) && ep.season >= 0 ? ep.season : null,
        Number.isSafeInteger(ep.episode) && ep.episode >= 0 ? ep.episode : null,
        Number.isSafeInteger(ep.globalEpisode) && ep.globalEpisode >= 0 ? ep.globalEpisode : null,
        hasEpisode ? 1 : 0,
        Number.isFinite(p.position) && p.position >= 0 ? p.position : 0,
        Number.isFinite(p.duration) && p.duration >= 0 ? p.duration : 0,
        p.paused ? 1 : 0,
        p.ended ? 1 : 0,
        Number.isSafeInteger(p.playedAt) ? p.playedAt : null,
        incomingUpdatedAt,
        1,
      ];
      statements.push({
        sql: `INSERT INTO film_history(${HISTORY_COLUMNS.join(',')})
              SELECT ${placeholders}
              WHERE (? = 1 OR NOT EXISTS (
                SELECT 1 FROM sync_outbox_events
                WHERE domain = 'film_history' AND entity_key = ? AND seq > ?
              ))
              ON CONFLICT(target_id) DO UPDATE SET
                ${updateCols},
                row_revision = film_history.row_revision + 1
              WHERE (? = 1 OR film_history.updated_at_ms <= excluded.updated_at_ms)
                AND (? = 1 OR NOT EXISTS (
                  SELECT 1 FROM sync_outbox_events
                  WHERE domain = 'film_history' AND entity_key = excluded.target_id AND seq > ?
                ))`,
        params: [...values, forceFlag, key, minSeq, skipLwwFlag, forceFlag, minSeq],
      });
    }

    if (fullReplace) {
      if (remoteKeys.size === 0) {
        statements.push({
          sql: `DELETE FROM film_history
                WHERE (? = 1 OR NOT EXISTS (
                  SELECT 1 FROM sync_outbox_events
                  WHERE domain = 'film_history' AND entity_key = film_history.target_id
                ))`,
          params: [forceFlag],
        });
      } else {
        const keyList = [...remoteKeys];
        statements.push({
          sql: `DELETE FROM film_history
                WHERE target_id NOT IN (${keyList.map(() => '?').join(',')})
                  AND (? = 1 OR NOT EXISTS (
                    SELECT 1 FROM sync_outbox_events
                    WHERE domain = 'film_history' AND entity_key = film_history.target_id
                  ))`,
          params: [...keyList, forceFlag],
        });
      }
    }

    if (statements.length) {
      await this.#database.transaction(statements);
    }
    return statements.length;
  }

  async pruneOldTombstones(nowMs = Date.now()) {
    this.#assertOpen();
    await this.#ready;
    const cutoff = nowMs - 90 * 86400 * 1000;
    await this.#database.execute('DELETE FROM sync_tombstones WHERE deleted_at_ms < ?', [cutoff]);
  }

  async resetSyncState({ disable = true, preserveMigration = false } = {}) {
    this.#assertOpen();
    await this.#ready;
    const nowMs = Date.now();
    // R1-06 + BUG-08: Regenerate a fresh device_id on reset; always reset credentials_hidden = 0
    // and wipe previously hidden WebDAV endpoint/username/password so hidden secrets can never leak after disconnect.
    const freshDeviceId = defaultDeviceId(this.#platform);
    const hiddenResetClause = "endpoint = CASE WHEN credentials_hidden = 1 THEN '' ELSE endpoint END, username = CASE WHEN credentials_hidden = 1 THEN '' ELSE username END, password = CASE WHEN credentials_hidden = 1 THEN '' ELSE password END, credentials_hidden = 0";
    const profileSql = preserveMigration
      ? `UPDATE sync_profile SET enabled = ?, cached_token = '', last_server_seq = 0, device_id = ?, server_role = CASE WHEN ? = 1 THEN 'none' ELSE server_role END, ${hiddenResetClause}, updated_at_ms = ? WHERE singleton = 1`
      : `UPDATE sync_profile SET enabled = ?, cached_token = '', last_server_seq = 0, device_id = ?, server_role = CASE WHEN ? = 1 THEN 'none' ELSE server_role END, ${hiddenResetClause}, migration_paused = 0, migration_status_text = '', updated_at_ms = ? WHERE singleton = 1`;
    await this.#database.transaction([
      { sql: profileSql, params: [disable ? 0 : 1, freshDeviceId, disable ? 1 : 0, nowMs] },
      { sql: 'DELETE FROM sync_outbox_events', params: [] },
      { sql: 'DELETE FROM sync_peer_cursors', params: [] },
      { sql: 'DELETE FROM sync_domain_cursors', params: [] },
      { sql: 'DELETE FROM sync_tombstones', params: [] },
    ]);
    return this.getProfile();
  }

  close() {
    return this.#closing ??= (async () => {
      this.#closed = true;
      await this.#ready.catch(() => {});
      await this.#database.close();
    })();
  }
}
