// SPDX-License-Identifier: GPL-3.0-only
import { array, encodeProtocolJSON, first, image, input, protocolInteger, record, scalar, text, wySong } from '../../model.mjs';
import { fail } from '../../errors.mjs';
import { wyDetails } from './details.mjs';
import { settleWrite } from '../../write.mjs';

function idOf(song) { return song.sources[0]?.musicInfo.songmid ?? ''; }
function wyBatch(c, kind, source, context, extra = {}, algorithms = {}, feedbackSources = {}, defaultSource = '', items = source.map(wySong)) {
  return { platform: 'wy', kind, items, count: items.length, empty: items.length === 0, context, recommendations: items.map((song, index) => { const raw = source[index] ?? {}, nested = first(raw.songInfo, raw.songData, raw.song) ?? {}, id = idOf(song); return { id, alg: text(algorithms?.[id] ?? raw.alg ?? nested.alg), source: kind, ...(raw.source || nested.source || defaultSource ? { feedbackSource: text(raw.source ?? nested.source ?? defaultSource) } : {}), ...(first(raw.sourceId, nested.sourceId) == null ? {} : { feedbackSourceId: scalar(first(raw.sourceId, nested.sourceId)) }) }; }), fetchedAt: Date.now(), expiresAt: null, ...extra };
}
async function sparseSongs(c, rows) {
  const source = rows.map(record);
  const ids = [...new Set(source.map(row => scalar(first(row.id, row.songId))).filter(Boolean))];
  const details = new Map((ids.length ? await wyDetails(c, ids) : []).map(song => [idOf(song), song]));
  const matched = source.flatMap(row => { const id = scalar(first(row.id, row.songId)), song = details.get(id); return song ? [{ ...row, songInfo: song.sources[0]?.musicInfo, id }] : []; });
  return { source: matched, items: matched.map(row => details.get(scalar(row.id))) };
}
const integerArray = values => { if (!Array.isArray(values)) fail('INVALID_REQUEST'); return encodeProtocolJSON(values.map(protocolInteger)); };
const wySceneRuleIds = {"CHINESE":"1370000","SWEET":"575000","JINGDIAN":"24002","ENGLISH":"1372000","ELECTRONIC":"40000","YINGSHI":"1373000","RAP":"37002","MANYAO":"38000","YUEYU":"32000","EXERCISE":"34000","GUOFENG":"39000","RHYTHM_BLUES":"28000","FOLK":"27000","ROCK":"27001","ACG":"27002","K_POP":"1371000","COMMUTE":"579001","GUDIAN":"37001","JAZZ":"29000","COUNTRY":"577000","PUNK":"579000","BLUE":"578000","GAMES":"566000","LIGHT":"41000","RELAX":"568000","JAPANESE":"37003","FRANCH":"567000","DANCE":"569000","LATIN":"43000","GLOBAL":"574000","FOCUS":"29001","SLEEP_HELP":"37000"};
export const wyRecommendations = {
  async daily(c, { branch = 'default' }) {
    c.accountRequired();
    return c.cached(['daily', branch], async fc => {
      const data = await fc.xeapi(branch === 'style' ? '/api/homepage/category/daily/song/list' : '/api/v3/discovery/recommend/songs',
        branch === 'style' ? {} : { ispush: false },
        { dataStatus: raw => first(raw.data?.dailySongs, raw.data?.tags) !== undefined || first(raw.recommend) === undefined });
      const body = record(data?.data ?? data);
      const source = array(first(body.dailySongs, data?.recommend));
      const now = Date.now(), local = new Date(now + 8 * 3600000), next = Date.UTC(local.getUTCFullYear(), local.getUTCMonth(), local.getUTCDate(), 6) - 8 * 3600000;
      const expiry = branch === 'style' ? now + 60000 : next > now ? next : next + 86400000;
      return wyBatch(fc, 'daily', source, { branch }, { id: 'daily:' + branch, branch,
        name: branch === 'style' ? '风格推荐' : '每日推荐', source: 'wy',
        engine: 'NeteaseCollection', more: false, cover: image(source[0]?.al?.picUrl), expiresAt: expiry,
        category: scalar(body.tags?.categoryId),
        tags: array(body.tags?.tagVOList).map(record).map(tag => ({ id: scalar(first(tag.id, tag.tagId)), name: text(first(tag.name, tag.tagName)) })) },
      {}, {}, branch === 'style' ? '' : 'dailySongRecommend');
    }, branch === 'style' ? 60000 : 600000);
  },
  async fm(c, { mode = 'default', submode = '', preview = false, ruleId = '', tabTagId = '', unplaySongIds = [] }) {
    const isContinuation = !preview && unplaySongIds.length > 0;
    const protocolMode = { default: 'DEFAULT', familiar: 'FAMILIAR', explore: 'EXPLORE', puzzle: 'PUZZLE_MODE_RCMD', scene: 'SCENE_RCMD' }[mode] ?? input(mode);
    const sub = text(submode), explicitRule = Boolean(ruleId || tabTagId);
    if (protocolMode === 'SCENE_RCMD' && !explicitRule && !wySceneRuleIds[sub]) fail('INVALID_REQUEST');
    const rule = scalar(ruleId) || (!c.account && protocolMode === 'SCENE_RCMD' ? wySceneRuleIds[sub] ?? '' : '');
    const tab = scalar(tabTagId);
    if (rule || tab) {
      const cacheKey = explicitRule ? ['fm', 'rule', rule, tab] : ['fm', 'mode', protocolMode, sub];
      const context = explicitRule ? { provider: 'rule', ruleId: rule, tabTagId: tab } : { mode: protocolMode, submode: sub };
      const unplaySet = isContinuation ? new Set(unplaySongIds.map(scalar).filter(Boolean)) : null;
      const load = async fc => {
        const requestLimit = unplaySet?.size ? Math.min(25, 5 + unplaySet.size) : 5;
        const data = await fc.wy('/api/tag/tab/fm/recommends', { ruleType: 1, ruleId: rule, tabTagId: tab,
          firstSongId: '', firstSongAlg: '', limit: requestLimit }, false, { dataStatus: true });
        let rawRows = array(data?.data).map(record);
        if (unplaySet?.size) rawRows = rawRows.filter(row => !unplaySet.has(scalar(row.id))).slice(0, 5);
        const { source: matched, items } = await sparseSongs(fc, rawRows);
        return wyBatch(fc, 'fm', matched, context,
          { cover: image(items[0]?.cover_url) }, {}, {}, '', items);
      };
      return isContinuation ? load(c) : c.cached(cacheKey, load, 3600000);
    }
    const unplay = integerArray(unplaySongIds);
    const load = async fc => {
      const data = await fc.wy('/api/v1/radio/get', { mode: protocolMode, subMode: sub, limit: '3',
        openAidj: 'false', aidjReqTimes: '0', unplaySongIds: unplay }, false, { dataStatus: true });
      const { source: rawRows, items } = await sparseSongs(fc, array(Array.isArray(data?.data) ? data.data : data?.data?.songs));
      return wyBatch(fc, 'fm', rawRows, { mode: protocolMode, submode: sub },
        { cover: image(items[0]?.cover_url) }, {}, {}, 'userfm', items);
    };
    return isContinuation ? load(c) : c.cached(['fm', 'mode', protocolMode, sub], load, 3600000);
  },
  async similar(c, { sourceIds, sourceType = 'song', unplaySongIds = [] }) {
    if (!Array.isArray(sourceIds) || !sourceIds.length) fail('INVALID_REQUEST');
    const data = await c.wy('/api/v1/radio/get', { limit: '3', mode: 'SIMILAR', sourceType,
      sourceIds: integerArray(sourceIds), unplaySongIds: integerArray(unplaySongIds) }, true, { dataStatus: true });
    const { source, items } = await sparseSongs(c, array(Array.isArray(data?.data) ? data.data : data?.data?.songs));
    return wyBatch(c, 'similar', source, { sourceIds, sourceType }, {}, {}, {}, '', items);
  },
  async 'dailyStyle.get'(c) {
    c.accountRequired();
    const root = await c.xeapi('/api/homepage/daily/song/config/get', {}, { dataStatus: true }), data = record(root?.data ?? root);
    return { categories: array(data.categorys).map(record).map(row => ({ id: scalar(row.categoryId), name: text(row.categoryName),
      tags: array(row.tagVOList).map(record).map(tag => ({ id: scalar(tag.tagId), name: text(tag.tagName) })) })) };
  },
  async 'dailyStyle.save'(c, { tagIds, categoryId = '' }) {
    c.accountRequired();
    if (!Array.isArray(tagIds)) fail('INVALID_REQUEST');
    const encodedTags = encodeProtocolJSON({ categoryId: protocolInteger(categoryId), tagIds: tagIds.map(protocolInteger) });
    const expectedCategory = scalar(categoryId);
    const expectedTagIds = tagIds.map(scalar);
    c.invalidateCache();
    const write = await settleWrite(c, async callbacks => {
      await c.xeapi('/api/homepage/daily/song/tag/save', { tags: encodedTags }, { dataStatus: true, ...callbacks });
      return {};
    });
    const { status } = write; let error = write.errorCode;
    c.invalidateCache();
    let readback = null;
    const receipt = { ...write, readback: null, selectionMatches: null };
    if (c.isCurrent()) {
      try {
        const value = await c.readback(receipt, () => wyRecommendations.daily(c, { branch: 'style' }));
        if (c.isCurrent()) readback = value;
      } catch (failure) {
        const code = c.errorCode(failure);
        if (!['STALE_SESSION', 'CANCELLED', 'CLOSED'].includes(code)) error ??= code;
      }
    }
    return { status, readback, selectionMatches: readback ? readback.category === expectedCategory &&
      new Set(readback.tags.map(tag => tag.id)).size === new Set(expectedTagIds).size &&
      expectedTagIds.every(id => readback.tags.some(tag => tag.id === id)) : null, errorCode: error };
  },
};
