import { upsert, readOwnerRevision, commitOwnerRevision } from '@meowfilm/storage/statements';
import { defaultPreferences } from './policy.js';
import { manualIdentity } from './session-helpers.js';
import { normalizeDoubanImageURL } from './douban-image.js';
import { identity, fields, freeze, isIdentifier, normalizeWorkKey, object, requireValue, text, fail, workTargetId } from './identity.js';

const OWNER = 'film.playback.session';
const parseURL = value => { try { return new URL(value); } catch { return null; } };
const optional = value => value ?? null;
const safePosterURL = value => {
  const raw = typeof value === 'string' ? value.trim() : '';
  if (!raw) return '';
  const url = parseURL(raw.startsWith('//') ? `https:${raw}` : raw);
  if (raw.startsWith('/v1/douban/images/') || url &&
      /^img[a-z0-9-]*\.(?:(?:doubanio|douban)\.com|doubanio\.(?:cmliussss\.(?:net|com)|ee))$/i.test(url.hostname)) {
    try { return normalizeDoubanImageURL(raw); }
    catch (error) { if (error?.code === 'UPSTREAM_FORMAT') return ''; throw error; }
  }
  return raw;
};
export function normalizeSafePoster(value) { return safePosterURL(value); }

const detailKind = value => typeof value === 'number' ? 'integer' : value == null ? null : 'text';
const detailText = value => value == null ? null : String(value);
const detailValue = (kind, value) => {
  requireValue(kind === null && value === null || kind === 'text' && typeof value === 'string' ||
    kind === 'integer' && /^-?(?:0|[1-9][0-9]*)$/.test(value) && Number.isSafeInteger(Number(value)), 'CORRUPT_STORAGE');
  return kind === 'integer' ? Number(value) : value;
};
const failure = error => fail(error?.code === 'STORAGE_CONFLICT' ? 'STORAGE_CHANGED' :
  error?.code === 'STORAGE_CLOSED' ? 'CLOSED' :
    ['CORRUPT_STORAGE', 'STORAGE_SCHEMA', 'STORAGE_CORRUPT'].includes(error?.code) ? 'CORRUPT_STORAGE' :
      ['STORAGE_BUSY', 'STORAGE_FULL', 'STORAGE_READONLY', 'STORAGE_IO',
        'STORAGE_ERROR', 'STORAGE_RESULT_LIMIT'].includes(error?.code) ? 'STORAGE_ERROR' :
        ['INVALID_REQUEST', 'INVALID_PREFERENCES', 'PERMISSION_DENIED', 'STORAGE_CHANGED'].includes(error?.code)
          ? error.code : 'LIBRARY_UPDATE_FAILED');

const preferenceLists = ['ruleOrder', 'panOrder', 'keywords', 'siteCleanKeywords'];
const historyColumns = [
  'target_id', 'keyword', 'title', 'poster', 'content_kind', 'year',
  'tmdb_kind', 'tmdb_id', 'douban_kind', 'douban_id',
  'source_key', 'detail_id_kind', 'detail_id_text', 'line_id_kind', 'line_id_text', 'line_label',
  'share_provider', 'share_url', 'share_password',
  'candidate_id', 'file_name',
  'season', 'episode', 'global_episode', 'has_episode',
  'position_sec', 'duration_sec', 'paused', 'ended', 'played_at_ms', 'updated_at_ms', 'row_revision',
];

function historyInput(value) {
  requireValue(object(value));
  const keyword = text(value.keyword) || text(value.title);
  const targetId = text(value.targetId) || workTargetId(keyword);
  const result = {
    targetId,
    keyword,
    title: text(value.title) || keyword,
    poster: typeof value.poster === 'string' ? value.poster.trim() : '',
    ...(value.kind === 'movie' || value.kind === 'tv' ? { kind: value.kind } : {}),
    ...(Number.isSafeInteger(value.year) && value.year > 0 ? { year: value.year } : {}),
    ...(object(value.tmdb) && ['movie', 'tv'].includes(value.tmdb.kind) && Number.isSafeInteger(value.tmdb.id) && value.tmdb.id > 0
      ? { tmdb: { kind: value.tmdb.kind, id: value.tmdb.id } } : {}),
    ...(object(value.douban) && ['movie', 'tv'].includes(value.douban.kind) && text(value.douban.id)
      ? { douban: { kind: value.douban.kind, id: text(value.douban.id) } } : {}),
    sourceKey: text(value.sourceKey),
    detailId: value.detailId,
    lineId: value.lineId,
    lineLabel: typeof value.lineLabel === 'string' ? value.lineLabel.trim() : '',
    ...(object(value.share) && text(value.share.provider) && text(value.share.url)
      ? { share: { provider: text(value.share.provider), url: text(value.share.url),
        ...(typeof value.share.password === 'string' && value.share.password ? { password: value.share.password } : {}) } } : {}),
    candidateId: text(value.candidateId),
    fileName: typeof value.fileName === 'string' ? value.fileName.trim() : '',
    ...(object(value.episode) ? { episode: fields(value.episode, ['season', 'episode', 'globalEpisode']) } : {}),
    position: value.position,
    duration: value.duration,
    paused: value.paused,
    ended: value.ended,
    ...(value.playedAt === undefined ? {} : { playedAt: value.playedAt }),
    updatedAt: value.updatedAt,
  };
  return result;
}

function validateHistory(value) {
  requireValue(text(value.targetId) && text(value.keyword) && text(value.title) &&
    text(value.sourceKey) && isIdentifier(value.detailId) && isIdentifier(value.lineId) &&
    text(value.candidateId) && Number.isFinite(value.position) && value.position >= 0 &&
    Number.isFinite(value.duration) && value.duration >= 0 &&
    typeof value.paused === 'boolean' && typeof value.ended === 'boolean' &&
    Number.isSafeInteger(value.updatedAt) &&
    (value.playedAt === undefined || Number.isSafeInteger(value.playedAt)));
  if (value.episode !== undefined) {
    requireValue(object(value.episode) && ['season', 'episode', 'globalEpisode'].every(key =>
      value.episode[key] === undefined || Number.isSafeInteger(value.episode[key]) && value.episode[key] >= 0));
  }
}

function historyValues(value, revision) {
  const episode = value.episode ?? {};
  return [
    value.targetId, value.keyword, value.title, value.poster ?? '',
    optional(value.kind), optional(value.year),
    optional(value.tmdb?.kind), optional(value.tmdb?.id),
    optional(value.douban?.kind), optional(value.douban?.id),
    value.sourceKey, detailKind(value.detailId), detailText(value.detailId),
    detailKind(value.lineId), detailText(value.lineId), value.lineLabel ?? '',
    optional(value.share?.provider), optional(value.share?.url), optional(value.share?.password),
    value.candidateId, value.fileName ?? '',
    optional(episode.season), optional(episode.episode), optional(episode.globalEpisode),
    Number(value.episode !== undefined && Object.keys(episode).length > 0),
    value.position, value.duration, Number(value.paused), Number(value.ended),
    optional(value.playedAt), value.updatedAt, revision,
  ];
}

function historyProjection(row) {
  const episode = {};
  for (const [field, column] of [['season', 'season'], ['episode', 'episode'], ['globalEpisode', 'global_episode']]) {
    if (row[column] !== null) episode[field] = row[column];
  }
  return {
    targetId: row.target_id,
    keyword: row.keyword,
    title: row.title,
    poster: row.poster ?? '',
    ...(row.content_kind === null ? {} : { kind: row.content_kind }),
    ...(row.year === null ? {} : { year: row.year }),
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
        ...(row.share_password === null ? {} : { password: row.share_password }),
      },
    } : {}),
    candidateId: row.candidate_id,
    fileName: row.file_name ?? '',
    ...(row.has_episode ? { episode } : {}),
    position: row.position_sec,
    duration: row.duration_sec,
    paused: !!row.paused,
    ended: !!row.ended,
    ...(row.played_at_ms === null ? {} : { playedAt: row.played_at_ms }),
    updatedAt: row.updated_at_ms,
  };
}

const manualColumns = ['match_id', 'position_order', 'target_id', 'match_kind', 'title', 'name', 'source_key',
  'detail_id_kind', 'detail_id_text', 'provider', 'share_url', 'share_password', 'season_hint', 'enabled',
  'auto_disable', 'failure_count'];
const manualRowValues = (row, position) => [
  row.id, position, row.targetId, optional(row.kind), optional(row.title),
  optional(row.name), optional(row.sourceKey), detailKind(row.detailId), detailText(row.detailId), optional(row.provider),
  optional(row.share?.url), optional(row.share?.password), optional(row.seasonHint),
  row.enabled === undefined ? null : Number(row.enabled),
  row.autoDisable === undefined ? null : Number(row.autoDisable), row.failureCount,
];
const blockColumns = ['block_id', 'position_order', 'target_id', 'source_key', 'detail_id_kind', 'detail_id_text', 'line_id_kind', 'line_id_text'];
const blockRowValues = (row, position) => [
  identity(fields(row, ['targetId', 'sourceKey', 'detailId', 'lineId'])), position, row.targetId, row.sourceKey,
  detailKind(row.detailId), detailText(row.detailId), detailKind(row.lineId), detailText(row.lineId),
];
const manualFields = ['id', 'targetId', 'kind', 'title', 'name', 'sourceKey', 'detailId', 'provider', 'share',
  'seasonHint', 'enabled', 'autoDisable', 'failureCount'];

export function validateManual(row, code = 'INVALID_REQUEST') {
  requireValue(object(row) && text(row.id) && text(row.targetId) && !row.errorCode &&
    Number.isSafeInteger(row.failureCount) && row.failureCount >= 0 &&
    (text(row.sourceKey) && isIdentifier(row.detailId) || text(row.provider) && object(row.share)), code);
  if (row.share !== undefined) {
    requireValue(object(row.share) && typeof row.share.url === 'string' &&
      (row.share.password === undefined || typeof row.share.password === 'string'), code);
    let url;
    try { url = new URL(row.share.url); } catch { throw fail(code); }
    requireValue(['http:', 'https:'].includes(url.protocol) && !url.username && !url.password, code);
  }
  for (const key of ['enabled', 'autoDisable']) requireValue(row[key] === undefined || typeof row[key] === 'boolean', code);
  requireValue(row.seasonHint === undefined || Number.isSafeInteger(row.seasonHint) && row.seasonHint >= 0, code);
}

export function validateBlock(row, code = 'INVALID_REQUEST') {
  requireValue(object(row) && !row.errorCode && text(row.targetId) && text(row.sourceKey) &&
    isIdentifier(row.detailId) && (row.lineId === undefined || row.lineId === null || isIdentifier(row.lineId)), code);
}

/** Playback library uses owner-revision CAS for each targeted mutation. */
export function createPlaybackLibrary({ dataRoot, openDatabase, debug, syncHooks = null } = {}) {
  requireValue(typeof dataRoot === 'string' && dataRoot.length > 0 && typeof openDatabase === 'function', 'INVALID_REQUEST');
  const database = openDatabase(dataRoot);
  let closed = false, disposal, tail = Promise.resolve(), revision = 0;
  let committed = freeze({ version: 1, manual: [], blocks: [], previewTargets: [], preferences: defaultPreferences() });
  async function reload() {
    const [state, prefState, manual, blocks, preview, prefs, items] = await database.snapshot([
      readOwnerRevision(OWNER),
      readOwnerRevision('film.preferences'),
      { sql: `SELECT ${manualColumns.join(',')} FROM film_manual_matches ORDER BY position_order`, rows: true },
      { sql: `SELECT ${blockColumns.join(',')} FROM film_blocked_sources ORDER BY position_order`, rows: true },
      { sql: 'SELECT position_order,target_id FROM film_preview_targets ORDER BY position_order', rows: true },
      { sql: 'SELECT metadata_view_provider,history_fast_start FROM film_preferences WHERE singleton=1', rows: true },
      { sql: 'SELECT list_kind,position,item_value FROM film_preference_items ORDER BY list_kind,position', rows: true },
    ]);
    revision = state[0]?.revision ?? 0;
    const value = {
      version: 1,
      manual: manual.map(row => {
        const item = { id: row.match_id, targetId: row.target_id, failureCount: row.failure_count };
        for (const [key, column] of [['kind', 'match_kind'], ['title', 'title'], ['name', 'name'], ['sourceKey', 'source_key'], ['provider', 'provider'], ['seasonHint', 'season_hint']])
          if (row[column] !== null) item[key] = row[column];
        if (row.detail_id_kind !== null) {
          try { item.detailId = detailValue(row.detail_id_kind, row.detail_id_text); }
          catch { item.errorCode = 'CORRUPT_STORAGE'; }
        }
        if (row.share_url !== null) item.share = { url: row.share_url, ...(row.share_password === null ? {} : { password: row.share_password }) };
        if (row.enabled !== null) item.enabled = !!row.enabled;
        if (row.auto_disable !== null) item.autoDisable = !!row.auto_disable;
        return item;
      }),
      blocks: blocks.map(row => {
        const item = { id: row.block_id, targetId: row.target_id, sourceKey: row.source_key };
        try {
          item.detailId = detailValue(row.detail_id_kind, row.detail_id_text);
          const lineId = detailValue(row.line_id_kind, row.line_id_text);
          if (lineId !== null) item.lineId = lineId;
        } catch {
          item.errorCode = 'CORRUPT_STORAGE';
        }
        return item;
      }),
      previewTargets: preview.map(row => row.target_id),
    };
    value.preferences = defaultPreferences();
    if ((prefState[0]?.revision ?? 0) > 0) {
      if (prefs[0]) {
        value.preferences.metadataViewProvider = prefs[0].metadata_view_provider;
        value.preferences.historyFastStart = prefs[0].history_fast_start === 1;
        for (const key of preferenceLists) {
          value.preferences[key] = items.filter(row => row.list_kind === key).map(row => row.item_value);
        }
      }
    }
    committed = freeze(value);
  }
  const ready = reload();
  ready.catch(() => {});

  function open() { if (closed) throw Object.assign(new Error('CLOSED'), { code: 'CLOSED' }); }
  function serialize(action) {
    open();
    const work = tail.then(async () => { await ready; return action(); }).catch(error => { throw failure(error); });
    tail = work.catch(() => {});
    return work;
  }
  function snapshot() { return freeze({ preferences: committed.preferences, manual: committed.manual, blocks: committed.blocks, previewTargets: committed.previewTargets }); }
  async function readTargetMetadata(targetIds) {
    await ready;
    const ids = [...new Set(targetIds ?? [])].filter(value => typeof value === 'string' && value.length > 0);
    if (!ids.length) return {};
    const historyById = new Map();
    const favoriteById = new Map();
    const chunkSize = 400;
    for (let offset = 0; offset < ids.length; offset += chunkSize) {
      const chunk = ids.slice(offset, offset + chunkSize);
      const placeholders = chunk.map(() => '?').join(',');
      const [historyRows, favoriteRows] = await database.snapshot([
        { sql: `SELECT target_id,title,poster,content_kind,year,tmdb_kind,tmdb_id FROM film_history WHERE target_id IN (${placeholders})`, params: chunk, rows: true },
        { sql: `SELECT target_id,title,poster,content_kind,year,tmdb_kind,tmdb_id FROM film_favorites WHERE target_id IN (${placeholders})`, params: chunk, rows: true },
      ]);
      for (const row of historyRows) historyById.set(row.target_id, row);
      for (const row of favoriteRows) favoriteById.set(row.target_id, row);
    }
    const manualById = new Map();
    for (const value of committed.manual) {
      if (!manualById.has(value.targetId) && text(value.title)) manualById.set(value.targetId, value);
    }
    const result = {};
    for (const id of ids) {
      const historyRow = historyById.get(id);
      const favoriteRow = favoriteById.get(id);
      const manual = manualById.get(id);
      const title = text(historyRow?.title) || text(favoriteRow?.title) || text(manual?.title) || id.replace(/^work:/, '');
      const meta = { targetId: id, title, poster: normalizeSafePoster(text(historyRow?.poster) || favoriteRow?.poster) };
      const kind = historyRow?.content_kind ?? favoriteRow?.content_kind;
      if (kind === 'movie' || kind === 'tv') meta.kind = kind;
      const year = historyRow?.year ?? favoriteRow?.year;
      if (Number.isSafeInteger(year) && year > 0) meta.year = year;
      const tmdbKind = historyRow?.tmdb_kind ?? favoriteRow?.tmdb_kind;
      const tmdbId = historyRow?.tmdb_id ?? favoriteRow?.tmdb_id;
      if (['movie', 'tv'].includes(tmdbKind) && Number.isSafeInteger(tmdbId) && tmdbId > 0) meta.tmdb = { kind: tmdbKind, id: tmdbId };
      result[id] = meta;
    }
    return result;
  }
  function read(input = {}) {
    open();
    requireValue(object(input));
    if (input.historyTargetLimit === undefined) return snapshot();
    requireValue(Number.isSafeInteger(input.historyTargetLimit) && input.historyTargetLimit >= 1 && input.historyTargetLimit <= 500);
    return ready.then(async () => {
      const rows = await database.query(
        'SELECT target_id,title FROM film_history ORDER BY updated_at_ms DESC,target_id DESC LIMIT ?',
        [input.historyTargetLimit]);
      const historyTargets = rows.map(row => ({ targetId: row.target_id, title: row.title }));
      if (input.includeFavorites === true) {
        const favorites = await database.query('SELECT target_id,title FROM film_favorites ORDER BY position');
        const seen = new Set(historyTargets.map(row => row.targetId));
        for (const row of favorites) if (!seen.has(row.target_id)) historyTargets.push({ targetId: row.target_id, title: row.title });
      }
      return { ...snapshot(), historyTargets };
    }).catch(error => { throw failure(error); });
  }
  function history(targetId) {
    const id = text(targetId).startsWith('work:') ? text(targetId) : workTargetId(targetId);
    open();
    return ready.then(async () => { const [row] = await database.query(`SELECT ${historyColumns.join(',')} FROM film_history WHERE target_id=?`, [id]); return row ? historyProjection(row) : undefined; }).catch(error => { throw failure(error); });
  }
  async function mutate(statements, updater) {
    await ready;
    const gate = commitOwnerRevision(OWNER, revision);
    let txResults;
    try { txResults = await database.transaction([gate, ...statements]); }
    catch (error) {
      if (error?.code === 'STORAGE_CONFLICT') {
        await reload();
        throw fail('STORAGE_CHANGED');
      }
      throw error;
    }
    revision += 1;
    if (typeof updater === 'function') {
      committed = freeze(updater(committed));
    } else {
      await reload();
    }
    return txResults;
  }
  const targetId = value => { const raw = text(value); requireValue(raw.length > 0); return raw.startsWith('work:') ? `work:${normalizeWorkKey(raw.slice(5))}` : workTargetId(raw); };
  const preferencesOutboxStatements = nowMs => syncHooks ? [{
    sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
          SELECT 'film_preferences', 'singleton', 'upsert', 'pending', 0, ?
          WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)`,
    params: [nowMs],
  }] : [];
  function removeBlock({ id = null, block = null }) {
    id ??= block?.id;
    const nowMs = Date.now();
    if (id == null && block == null) {
      return mutate([{ sql: 'DELETE FROM film_blocked_sources' }, ...preferencesOutboxStatements(nowMs)],
        current => ({ ...current, blocks: [] }));
    }
    const blockId = id ?? identity(fields(block, ['targetId', 'sourceKey', 'detailId', 'lineId']));
    return mutate([{ sql: 'DELETE FROM film_blocked_sources WHERE block_id=?', params: [blockId] }, ...preferencesOutboxStatements(nowMs)],
      current => ({ ...current, blocks: current.blocks.filter(row => row.id !== blockId) }));
  }
  return {
    ready, read, history, readTargetMetadata,
    async reloadPreferences() { await reload(); },
    normalizeTargetId: targetId,
    saveHistory(value, syncOptions = {}) {
      return serialize(async () => {
        value = historyInput(value);
        value.poster = normalizeSafePoster(value.poster);
        validateHistory(value);
        const nowMs = value.updatedAt;
        const immediate = syncOptions.immediate === true || value.ended === true;
        const availableAtMs = Number.isSafeInteger(syncOptions.availableAtMs) && syncOptions.availableAtMs >= 0
          ? syncOptions.availableAtMs : 0;
        const values = historyValues(value, 1);
        const updateSet = historyColumns.slice(1, -1).map(col => `${col}=excluded.${col}`).join(',');
        const upsertSql = `INSERT INTO film_history(${historyColumns.join(',')}) VALUES(${values.map(() => '?').join(',')}) ` +
          `ON CONFLICT(target_id) DO UPDATE SET ${updateSet}, row_revision=film_history.row_revision+1`;
        const syncActive = Boolean(syncHooks?.isEnabled());
        if (!syncActive) {
          await database.execute(upsertSql, values, { expectChanges: 1 });
          return { targetId: value.targetId };
        }
        if (immediate) {
          await database.transaction([
            {
              sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
                    SELECT 'film_history', ?, 'upsert', 'pending', 0, ?
                    WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)`,
              params: [value.targetId, nowMs],
            },
            { sql: upsertSql, params: values, expectChanges: 1 },
          ]);
          syncHooks.onHistoryOutboxReady(value.targetId);
          return { targetId: value.targetId };
        }
        const statements = [
          { sql: 'SELECT row_revision FROM film_history WHERE target_id=?', params: [value.targetId], rows: true },
        ];
        // F7 + G6-fix2: Insert typed dirty-pointer outbox row in the exact same SQLite transaction BEFORE upserting film_history
        // so NOT EXISTS accurately detects isNew === true atomically.
        if (value.paused === true) {
          // Paused update: isNew -> 0; existing -> ALWAYS currentCycleEndMs (never inherits 0).
          statements.push({
            sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
                  SELECT 'film_history', ?, 'upsert', 'pending',
                    CASE WHEN NOT EXISTS (SELECT 1 FROM film_history WHERE target_id = ?) THEN 0 ELSE ? END,
                    ?
                  WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)`,
            params: [value.targetId, value.targetId, availableAtMs, nowMs],
          });
        } else {
          // Playing update: isNew -> 0; existing inherits 0 ONLY if latest pending row has available_at_ms = 0, else currentCycleEndMs.
          statements.push({
            sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
                  SELECT 'film_history', ?, 'upsert', 'pending',
                    CASE
                      WHEN NOT EXISTS (SELECT 1 FROM film_history WHERE target_id = ?) THEN 0
                      WHEN (SELECT available_at_ms FROM sync_outbox_events
                            WHERE domain = 'film_history' AND entity_key = ? AND state = 'pending'
                            ORDER BY seq DESC LIMIT 1) = 0 THEN 0
                      ELSE ?
                    END,
                    ?
                  WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)`,
            params: [value.targetId, value.targetId, value.targetId, availableAtMs, nowMs],
          });
        }
        statements.push({ sql: upsertSql, params: values, expectChanges: 1 });
        const [existingRows] = await database.transaction(statements);
        if (existingRows.length === 0) {
          syncHooks.onHistoryOutboxReady(value.targetId);
        }
        return { targetId: value.targetId };
      });
    },
    removeLibraryEntries(input) { return serialize(async () => {
      requireValue(['history', 'blocks'].includes(input.kind));
      const nowMs = Date.now();
      if (input.kind === 'blocks') {
        const target = text(input.targetId) ? targetId(input.targetId) : '';
        if (input.id == null && input.block == null && target) {
          await mutate(
            [{ sql: 'DELETE FROM film_blocked_sources WHERE target_id=?', params: [target] }, ...preferencesOutboxStatements(nowMs)],
            current => ({ ...current, blocks: current.blocks.filter(row => row.targetId !== target) }),
          );
          syncHooks?.onPreferencesOutboxReady?.();
          return;
        }
        let id = input.id ?? input.block?.id ?? null;
        if (id == null && input.block == null) {
          await mutate(
            [{ sql: 'DELETE FROM film_blocked_sources' }, ...preferencesOutboxStatements(nowMs)],
            current => ({ ...current, blocks: [] }),
          );
        } else {
          const blockId = id ?? identity(fields(input.block, ['targetId', 'sourceKey', 'detailId', 'lineId']));
          await mutate(
            [{ sql: 'DELETE FROM film_blocked_sources WHERE block_id=?', params: [blockId] }, ...preferencesOutboxStatements(nowMs)],
            current => ({ ...current, blocks: current.blocks.filter(row => row.id !== blockId) }),
          );
        }
        syncHooks?.onPreferencesOutboxReady?.();
        return;
      }
      const syncDeleteStatements = [];
      if (syncHooks) {
        if (input.id == null) {
          syncDeleteStatements.push(
            {
              sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
                    SELECT 'film_history', target_id, 'delete', 'pending', 0, ?
                    FROM film_history
                    WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)`,
              params: [nowMs],
            },
            {
              sql: `INSERT INTO sync_tombstones(domain, record_key, deleted_at_ms)
                    SELECT 'film_history', target_id, ?
                    FROM film_history
                    WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
                    ON CONFLICT(domain, record_key) DO UPDATE SET deleted_at_ms = excluded.deleted_at_ms`,
              params: [nowMs],
            },
          );
        } else {
          syncDeleteStatements.push(
            {
              sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
                    SELECT 'film_history', ?, 'delete', 'pending', 0, ?
                    WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)`,
              params: [input.id, nowMs],
            },
            {
              sql: `INSERT INTO sync_tombstones(domain, record_key, deleted_at_ms)
                    SELECT 'film_history', ?, ?
                    WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
                    ON CONFLICT(domain, record_key) DO UPDATE SET deleted_at_ms = excluded.deleted_at_ms`,
              params: [input.id, nowMs],
            },
          );
        }
      }
      await database.transaction([
        ...syncDeleteStatements,
        { sql: input.id == null ? 'DELETE FROM film_history' : 'DELETE FROM film_history WHERE target_id=?', params: input.id == null ? [] : [input.id] },
      ]);
      if (syncHooks) syncHooks.onHistoryOutboxReady(input.id ?? null);
      return { removed: true };
    }); },
    upsertManual(item) { return serialize(async () => {
      validateManual(item);
      const value = manualRowValues(item, 0);
      const positionIndex = manualColumns.indexOf('position_order');
      const placeholders = manualColumns.map((column, index) => index === positionIndex ? '(SELECT COALESCE(MAX(position_order),-1)+1 FROM film_manual_matches)' : '?');
      const stored = fields(item, manualFields);
      await mutate([{
        sql: `INSERT INTO film_manual_matches (${manualColumns.join(',')}) VALUES (${placeholders.join(',')}) ON CONFLICT(match_id) DO UPDATE SET ${manualColumns.filter(column => column !== 'match_id' && column !== 'position_order').map(column => `${column}=excluded.${column}`).join(',')}`,
        params: value.filter((_, index) => index !== positionIndex),
      }, ...preferencesOutboxStatements(Date.now())], current => {
        const index = current.manual.findIndex(row => row.id === stored.id);
        const manual = [...current.manual];
        if (index >= 0) manual[index] = stored;
        else manual.push(stored);
        return { ...current, manual };
      });
      syncHooks?.onPreferencesOutboxReady?.();
      return { updated: item };
    }); },
    removeManual(id) { return serialize(async () => {
      await mutate(
        [{ sql: 'DELETE FROM film_manual_matches WHERE match_id=?', params: [id] }, ...preferencesOutboxStatements(Date.now())],
        current => ({ ...current, manual: current.manual.filter(row => row.id !== id) }),
      );
      syncHooks?.onPreferencesOutboxReady?.();
    }); },
    removeManualByTarget(value) { return serialize(async () => {
      const id = targetId(value);
      await mutate(
        [{ sql: 'DELETE FROM film_manual_matches WHERE target_id=?', params: [id] }, ...preferencesOutboxStatements(Date.now())],
        current => ({ ...current, manual: current.manual.filter(row => row.targetId !== id) }),
      );
      syncHooks?.onPreferencesOutboxReady?.();
    }); },
    recordManualOutcome(row, error) {
      if (error?.code === 'CANCELLED') return Promise.resolve();
      return serialize(async () => {
        const current = committed.manual.find(item => item.id === row.id);
        if (!current || current.enabled === false || manualIdentity(current) !== manualIdentity(row)) return;
        await mutate([{ sql: error
          ? 'UPDATE film_manual_matches SET failure_count=failure_count+1, enabled=CASE WHEN auto_disable=1 AND failure_count+1>=3 THEN 0 ELSE enabled END WHERE match_id=?'
          : 'UPDATE film_manual_matches SET failure_count=0 WHERE match_id=?', params: [row.id] }], state => ({
          ...state,
          manual: state.manual.map(item => {
            if (item.id !== row.id) return item;
            if (!error) return { ...item, failureCount: 0 };
            const failureCount = item.failureCount + 1;
            const enabled = item.autoDisable === true && failureCount >= 3 ? false : item.enabled;
            return { ...item, failureCount, ...(enabled === undefined ? {} : { enabled }) };
          }),
        }));
      });
    },
    addBlock(block) { return serialize(async () => {
      validateBlock(block);
      const nowMs = Date.now();
      const values = blockRowValues(block, 0);
      const blockId = values[0];
      const placeholders = blockColumns.map((_, index) => index === 1 ? '(SELECT COALESCE(MAX(position_order),-1)+1 FROM film_blocked_sources)' : '?');
      const hasLine = block.lineId !== undefined && block.lineId !== null;
      const matchWhere = hasLine
        ? 'target_id=? AND source_key=? AND detail_id_kind=? AND detail_id_text=? AND line_id_kind=? AND line_id_text=?'
        : 'target_id=? AND source_key=? AND detail_id_kind=? AND detail_id_text=?';
      const matchParams = hasLine
        ? [block.targetId, block.sourceKey, detailKind(block.detailId), detailText(block.detailId), detailKind(block.lineId), detailText(block.lineId)]
        : [block.targetId, block.sourceKey, detailKind(block.detailId), detailText(block.detailId)];
      const statements = [
        { sql: `SELECT 1 FROM film_history WHERE ${matchWhere}`, params: matchParams, rows: true },
        { sql: `INSERT INTO film_blocked_sources (${blockColumns.join(',')}) VALUES (${placeholders.join(',')}) ON CONFLICT(block_id) DO NOTHING`, params: values.filter((_, index) => index !== 1) },
        ...(syncHooks ? [{
          sql: `INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
                SELECT 'film_history', ?, 'upsert', 'pending', 0, ?
                WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
                  AND EXISTS (SELECT 1 FROM film_history WHERE ${matchWhere})`,
          params: [block.targetId, nowMs, ...matchParams],
        }] : []),
        {
          sql: `UPDATE film_history
                SET source_key='', detail_id_kind='text', detail_id_text='', line_id_kind='text', line_id_text='',
                    line_label='', share_provider=NULL, share_url=NULL, share_password=NULL,
                    candidate_id='', file_name='', updated_at_ms=?, row_revision=row_revision+1
                WHERE ${matchWhere}`,
          params: [nowMs, ...matchParams],
        },
        ...preferencesOutboxStatements(nowMs),
      ];
      const storedBlock = {
        id: blockId,
        targetId: block.targetId,
        sourceKey: block.sourceKey,
        detailId: block.detailId,
        ...(hasLine ? { lineId: block.lineId } : {}),
      };
      const txResults = await mutate(statements, current => {
        if (current.blocks.some(row => row.id === blockId)) return current;
        return { ...current, blocks: [...current.blocks, storedBlock] };
      });
      const historyUnbound = Array.isArray(txResults?.[1]) && txResults[1].length > 0;
      syncHooks?.onPreferencesOutboxReady?.();
      if (historyUnbound) syncHooks?.onHistoryOutboxReady?.(block.targetId);
      return { historyUnbound };
    }); },
    removeBlock(input) { return serialize(async () => { const res = await removeBlock(input); syncHooks?.onPreferencesOutboxReady?.(); return res; }); },
    setPreviewTarget(id, enabled) { return serialize(async () => {
      const key = targetId(id);
      await mutate(
        [enabled
          ? { sql: 'INSERT INTO film_preview_targets(position_order,target_id) SELECT COALESCE(MAX(position_order),-1)+1,? FROM film_preview_targets WHERE true ON CONFLICT(target_id) DO NOTHING', params: [key] }
          : { sql: 'DELETE FROM film_preview_targets WHERE target_id=?', params: [key] }],
        current => {
          if (enabled) {
            if (current.previewTargets.includes(key)) return current;
            return { ...current, previewTargets: [...current.previewTargets, key] };
          }
          return { ...current, previewTargets: current.previewTargets.filter(item => item !== key) };
        },
      );
    }); },
    listHistory({ limit = 100, historyAfter } = {}) {
      open();
      return ready.then(async () => {
        requireValue(Number.isSafeInteger(limit) && limit >= 1 && limit <= 500 &&
          (historyAfter == null || object(historyAfter) && Number.isSafeInteger(historyAfter.updatedAt) && typeof historyAfter.targetId === 'string'));
        const cursor = historyAfter ? ' WHERE (updated_at_ms,target_id)<(?,?)' : '';
        const params = historyAfter ? [historyAfter.updatedAt, historyAfter.targetId] : [];
        const rows = await database.query(`SELECT ${historyColumns.join(',')} FROM film_history${cursor} ORDER BY updated_at_ms DESC,target_id DESC LIMIT ?`, [...params, limit + 1]);
        const selected = rows.slice(0, limit), last = selected.at(-1);
        const history = selected.map(row => historyProjection(row));
        return { history, historyAfter: rows.length > limit ? { updatedAt: last.updated_at_ms, targetId: last.target_id } : null };
      }).catch(error => { throw failure(error); });
    },
    close() {
      return disposal ??= (async () => {
        closed = true;
        await Promise.allSettled([ready, tail]);
        await database.close();
      })();
    },
  };
}
