import { stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { normalizeWorkKey } from './identity.js';
import { classifySiteContentKind, stripDisplaySeasonTitle } from './rules.js';

const ttl = 60 * 60_000;
const expire = at => ({ sql: 'DELETE FROM film_search_cache_sessions WHERE expires_at_ms<=?', params: [at] });
const remove = key => ({ sql: 'DELETE FROM film_search_cache_sessions WHERE cache_key=?', params: [key] });
const trim = {
  sql: `DELETE FROM film_search_cache_sessions WHERE cache_key IN (
    SELECT cache_key FROM (
      SELECT cache_key,row_number() OVER recent AS n,sum(estimated_bytes) OVER recent AS bytes
      FROM film_search_cache_sessions WINDOW recent AS (ORDER BY last_used_at_ms DESC,cache_key)
    ) WHERE n>64 OR bytes>16777216)`,
};

function contentKind(raw) { return classifySiteContentKind(raw); }

function failedEmptyRound({ firstRoundSettled, metadataState, siteItems, tmdbItems, cursors }) {
  return firstRoundSettled && metadataState !== 'completed' &&
    !siteItems.length && !tmdbItems.length && !cursors.some(c => c.confirmedPage > 0 || c.recovery) &&
    cursors.some(c => c.failed);
}

function statements(session) {
  const key = session.cacheKey, at = Date.now();
  if (failedEmptyRound(session)) return [expire(at), remove(key)];
  const children = [
    ...[['aggregate', session.order], ['raw', session.rawOrder]].flatMap(([kind, order]) =>
      order.map((displayKey, position) => ({
        sql: 'INSERT INTO film_search_cache_orders(cache_key,kind,position,display_key) VALUES(?,?,?,?)',
        params: [key, kind, position, displayKey],
      }))),
    ...session.cursors.map((c, index) => ({
      sql: `INSERT INTO film_search_cache_cursors
        (cache_key,position,source_key,confirmed_page,next_page,ended,failed,recovery) VALUES(?,?,?,?,?,?,?,?)`,
      params: [key, index, c.source.key, c.confirmedPage, c.page, +c.ended, +c.failed, +c.recovery],
    })),
    ...session.siteItems.map((item, index) => ({
      sql: `INSERT INTO film_search_cache_site_items
        (cache_key,site_key,detail_id_kind,detail_id_text,position,title,raw_title,keyword,aggregate_content_key,
        poster,text_badge,season_hint,content_kind,release_year,season_hint_label,group_key,score,site_page,seq)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
      params: [key, item.siteKey, typeof item.detailId === 'number' ? 'number' : 'text', String(item.detailId),
        index, item.title, item.rawTitle, item.keyword, item.aggregateContentKey, item.poster, item.textBadge,
        item.seasonHint || null, contentKind(item.raw),
        String(item.raw.vod_year ?? item.raw.year ?? ''), item.seasonHintLabel, item.groupKey, item.score, item.sitePage, item.seq],
    })),
    ...session.tmdbItems.map((item, index) => ({
      sql: `INSERT INTO film_search_cache_tmdb_items
        (cache_key,tmdb_type,tmdb_id,position,title,original_title,poster,backdrop,year,vote_average,
        text_badge,keyword,content_key,group_key,score,seq,detail_completed) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
      params: [key, item.tmdbType, item.tmdbId, index, item.title, item.originalTitle, item.poster, item.backdrop,
        item.year, item.voteAverage, item.textBadge, item.keyword, item.contentKey, item.groupKey, item.score, item.seq,
        +session.detailCompleted.has(`${item.tmdbType}:${item.tmdbId}`)],
    })),
  ];
  const params = [key, session.query, session.sourcesFingerprint, session.ruleSnapshot.revision, session.tmdbFingerprint,
    session.coverSite, session.siteState, session.metadataState, session.metadataError ?? null, +session.tmdbMapped,
    session.round, +session.firstRoundSettled, at, at, at + ttl];
  const bytes = children.reduce((size, row) => size + Buffer.byteLength(stringifyJSONValue(row.params)),
    Buffer.byteLength(stringifyJSONValue(params)));
  return [expire(at), remove(key), {
    sql: `INSERT INTO film_search_cache_sessions
      (cache_key,query_text,sources_fingerprint,rules_revision,tmdb_fingerprint,cover_site_key,site_state,
      metadata_state,metadata_error,tmdb_mapped,round,first_round_settled,updated_at_ms,last_used_at_ms,expires_at_ms,estimated_bytes)
      VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
    params: [...params, bytes],
  }, ...children, trim];
}

export function createSearchCache(dataRoot, openDatabase) {
  const db = openDatabase(dataRoot, { role: 'cache' });
  const ready = db.transaction([expire(Date.now())]);

  async function restore(session) {
    const key = session.cacheKey, at = Date.now();
    const [,, [row], cursors, sites, tmdb, orders] = await db.transaction([
      { sql: 'DELETE FROM film_search_cache_sessions WHERE cache_key=? AND expires_at_ms<=?', params: [key, at] },
      { sql: 'UPDATE film_search_cache_sessions SET last_used_at_ms=? WHERE cache_key=?', params: [at, key] },
      { sql: 'SELECT * FROM film_search_cache_sessions WHERE cache_key=?', params: [key], rows: true },
      ...['cursors', 'site_items', 'tmdb_items'].map(table => ({
        sql: `SELECT * FROM film_search_cache_${table} WHERE cache_key=? ORDER BY position`, params: [key], rows: true,
      })),
      { sql: 'SELECT kind,display_key FROM film_search_cache_orders WHERE cache_key=? ORDER BY kind,position',
        params: [key], rows: true },
    ]);
    if (!row) return false;
    const progress = cursors.map(c => ({
      sourceKey: c.source_key, page: c.next_page, confirmedPage: c.confirmed_page, ended: Boolean(c.ended),
      failed: Boolean(c.failed), recovery: Boolean(c.recovery),
    }));
    if (failedEmptyRound({ firstRoundSettled: row.first_round_settled, metadataState: row.metadata_state,
      siteItems: sites, tmdbItems: tmdb, cursors: progress })) return false;
    Object.assign(session, {
      query: row.query_text, queryKey: normalizeWorkKey(row.query_text),
      round: row.round, firstRoundSettled: Boolean(row.first_round_settled),
      siteState: row.site_state, metadataState: row.metadata_state, metadataError: row.metadata_error,
      tmdbMapped: Boolean(row.tmdb_mapped), metadataSearchCompleted: Boolean(row.tmdb_mapped),
    });
    for (const { kind, display_key } of orders) {
      (kind === 'aggregate' ? session.order : session.rawOrder).push(display_key);
    }
    const sources = new Map(session.cursors.map(c => [c.source.key, c]));
    for (const { sourceKey, ...cursor } of progress) Object.assign(sources.get(sourceKey), cursor);
    for (const r of sites) {
      const { source, order } = sources.get(r.site_key);
      const detailId = r.detail_id_kind === 'number' ? Number(r.detail_id_text) : r.detail_id_text;
      const id = stringifyJSONValue([source.key, detailId]);
      const item = {
        id: 'site:' + id, sourceKind: 'site', siteKey: source.key, siteId: source.siteId,
        installationId: source.installationId, generation: source.generation, siteName: source.name,
        siteDetail: r.detail_id_text, detailId, title: r.title, rawTitle: r.raw_title, displayTitle: stripDisplaySeasonTitle(r.raw_title, { kind: r.content_kind ?? undefined }), contentKind: r.content_kind ?? null, keyword: r.keyword,
        contentKey: r.raw_title, aggregateContentKey: r.aggregate_content_key, poster: r.poster,
        textBadge: r.text_badge, siteLabel: source.name, score: r.score, siteOrder: source.order ?? order,
        sitePage: r.site_page, seq: r.seq, groupKey: r.group_key, seasonHint: r.season_hint ?? 0,
        seasonHintLabel: r.season_hint_label, raw: { vod_id: detailId, vod_name: r.raw_title,
          vod_remarks: r.text_badge, kind: r.content_kind, vod_year: r.release_year, seasonHint: r.season_hint },
      };
      session.identities.set(id, item);
      session.siteItems.push(item);
    }
    for (const r of tmdb) {
      const id = `${r.tmdb_type}:${r.tmdb_id}`;
      if (r.detail_completed) session.detailCompleted.add(id);
      session.tmdbItems.push({
        id: 'tmdb:' + id, contentKey: r.content_key, keyword: r.keyword, sourceKind: 'tmdb',
        siteKey: 'tmdb', siteName: 'TMDB', siteDetail: String(r.tmdb_id), title: r.title,
        originalTitle: r.original_title, voteAverage: r.vote_average, poster: r.poster, backdrop: r.backdrop,
        year: r.year, textBadge: r.text_badge, siteLabel: r.tmdb_type === 'movie' ? '电影' : '剧集',
        score: r.score, seq: r.seq, groupKey: r.group_key, tmdbId: r.tmdb_id, tmdbType: r.tmdb_type, tmdbRank: r.seq + 1,
      });
    }
    return true;
  }

  return {
    ready, restore,
    save: session => db.transaction(statements(session)),
    clear: () => db.execute('DELETE FROM film_search_cache_sessions', []),
    close: () => db.close(),
  };
}
