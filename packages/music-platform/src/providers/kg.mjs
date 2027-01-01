// SPDX-License-Identifier: GPL-3.0-only
// Pinned KuGouMusicApi / meowmusic recipes; see LICENSES/NOTICE.md.
import { array, record, collection, first, hasMoreFlag, images, input, kgSong, mediaURL, number, optionalNumber, page, pageNumber, protocolInteger, required, rows, scalar, text } from '../model.mjs';
import { cookieFields, form, kgSuccess, kgSalt, md5 } from '../protocols.mjs';
import { krcLyrics } from '../lyrics.mjs';
import { fail } from '../errors.mjs';
import { kgIdentity } from './kg-identity.mjs';
import { kgHome, kgChannels, kgChannel } from './kg-discovery.mjs';

// This exact hash/MixSongID association is consumed only by remote
// mutations and CSCC feedback, never by ordinary catalog reads.
export async function kgMixRow(c, hash, mix) {
  let mapped;
  if (!mix || mix === '0') {
    const client = c.client(), cookies = cookieFields(c.accountRequired().cookie),
      time = Math.floor(Date.now() / 1000);
    const raw = kgSuccess(await c.read({ url: 'https://gateway.kugou.com/v2/album_audio/audio',
      method: 'POST', headers: { 'Content-Type': 'application/json;charset=utf-8',
        'x-router': 'kmr.service.kugou.com', 'Cache-Control': 'no-store',
        mid: cookies.KUGOU_API_MID ?? client.mid, dfid: cookies.dfid ?? client.dfid ?? '-', clienttime: String(time),
        'User-Agent': 'Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi',
        'kg-rc': '1', 'kg-thash': '5d816a0', 'kg-rec': '1', 'kg-rf': 'B9EDA08A64250DEFFBCADDEE00F8F25F' },
      body: JSON.stringify({ appid: 1005, clienttime: time, clientver: 20489, data: [{ hash: hash.toLowerCase() }],
        dfid: cookies.dfid ?? client.dfid ?? '-', key: md5('1005' + kgSalt + '20489' + time),
        mid: cookies.KUGOU_API_MID ?? client.mid, show_privilege: 0, show_author_alias: 0,
        show_rel_album_audio_info: 0, show_remarks: 0 }) }));
    let values = rows(raw.data);
    if (values.length === 1 && Array.isArray(values[0])) values = values[0];
    if (values.length !== 1) fail('REMOTE_CHANGED');
    mix = required(values[0].album_audio_id);
    mapped = required(values[0].audio_info?.hash ?? values[0].hash).toUpperCase();
  }
  const raw = await c.kg('/kmr/v2/audio', {}, 'openapi.kugou.com',
    { data: [{ entity_id: protocolInteger(mix) }], fields: 'base,audio_info,album_info,authors.base' },
    undefined, undefined, { headers: { 'KG-TID': '238', 'Cache-Control': 'no-store' } });
  const values = rows(raw.data), row = values[0], audio = row?.audio_info;
  if (values.length !== 1 || Number(row?.__status) !== 1 || scalar(row.base?.album_audio_id) !== mix ||
      !['hash', 'hash_320', 'hash_flac', 'hash_high'].some(key => scalar(audio?.[key]).toUpperCase() === hash) ||
      mapped && mapped !== scalar(audio?.hash).toUpperCase()) fail('REMOTE_CHANGED');
  return row;
}

const flagNumber = value => typeof value === 'boolean' ? Number(value) :
  value === 'false' ? 0 : value === 'true' ? 1 : number(required(value));
async function details(c, id) {
  const { mid, dfid, uid, token } = kgIdentity(c), time = Date.now();
  const raw = await c.kg('/v1/audio/audio', {}, 'kmr.service.kugou.com', {
    appid: 1005, clientver: 20489, clienttime: time, data: [{ hash: id, audio_id: 0 }], dfid,
    key: md5('1005' + kgSalt + '20489' + time), mid, ...(uid ? { userid: uid } : {}), ...(token ? { token } : {}) });
  return kgSong(array(raw?.data)[0]);
}
async function playlist(c, p) {
  const { id, page: current, limit } = p;
  if (p.personal?.kind === 'kugou-owned' || id.startsWith('0:')) {
    c.accountRequired();
    const { uid, token } = kgIdentity(c), listid = input(p.personal?.listId ?? id.slice(2));
    const raw = await c.kg('/v4/get_list_all_file_v3', {}, 'cloudlist.service.kugou.com', {
      listid, userid: uid, type: 0, page: current, pagesize: Math.min(30, limit), area_code: 1, allplatform: 1, show_cover: 1, token });
    const data = record(raw?.data ?? raw), info = record(data.list_info), values = first(data.info, data.songs, raw?.info);
    const source = array(values), total = optionalNumber(first(data.count, data.total, info.count, raw?.count, raw?.total));
    const pageSize = Math.min(30, limit), rawMore = data.has_more != null ? hasMoreFlag(data.has_more) : null;
    const pageFull = source.length >= pageSize;
    const more = rawMore ?? ((total != null ? current * pageSize < total : true) && pageFull);
    const truncated = (rawMore === true && source.length === 0) ||
      (rawMore === false && total != null && current * pageSize < total && pageFull) ||
      (rawMore === null && !more && (total == null || current * pageSize < total));
    return page('kg', source.map(kgSong), { page: current, limit: pageSize },
      { id, name: p.personal?.systemDefault ? '酷狗默认收藏' : text(first(info.name, p.personal?.name)), cover: images(info.cover, info.imgurl),
        total, more, truncated,
        consumed: source.length, memberIds: source.map(row => scalar(row?.fileid)),
        memberSorts: source.map(row => optionalNumber(row?.sort)), version: scalar(first(info.list_ver, data.list_ver)), source: 'kg', engine: 'Kugou' });
  }
  const offset = p.offset;
  const raw = await c.kg('/pubsongs/v2/get_other_list_file_nofilt', { area_code: 1, begin_idx: offset,
    plat: 1, type: 1, mode: 1, personal_switch: 1, extend_fields: 'abtags,hot_cmt,popularization', pagesize: limit, global_collection_id: id });
  const data = record(raw?.data), info = record(data.list_info), values = first(data.songs, data.info);
  const source = array(values), total = optionalNumber(first(info.count, data.count));
  const more = hasMoreFlag(data.has_more, offset + source.length < total);
  return { ...page('kg', source.map(kgSong), { page: current, limit }, { id: scalar(info.global_collection_id) || id,
    name: text(info.name), cover: images(info.cover, info.imgurl), total, consumed: source.length,
    more, source: 'kg', engine: 'Kugou' }),
    continuation: more && source.length ? { page: current + 1, offset: offset + source.length } : null };
}
export const kgProvider = {
  home: kgHome, channels: kgChannels, channel: kgChannel,
  async search(c, { keyword, kind = 'songs', page: current = 1, limit = 30 }) {
    current = pageNumber(current); limit = pageNumber(limit, 30);
    const songs = kind === 'songs', args = { keyword: input(keyword), page: current, pagesize: limit,
      platform: 'AndroidFilter', iscorrection: 1, area_code: 1, ...(songs ? { privilegefilter: 0, dopicfull: 1 } : { albumhide: 0, nocollect: 0 }) };
    const raw = await c.kg(songs ? '/v2/search/song' : '/v1/search/special', args, 'complexsearch.kugou.com'), data = record(raw?.data);
    const source = array(first(data.lists, data.info)), total = optionalNumber(data.total);
    return page('kg', source.map(songs ? kgSong : row => collection('kg', row)), { page: current, limit },
      { total, more: hasMoreFlag(data.has_next, current * limit < total), consumed: source.length });
  },
  song(c, { id }) {
    id = input(id).toUpperCase();
    return c.cached(['song', id], fc => details(fc, id), 3600000);
  },
  playlist(c, p) {
    const id = input(p.id), current = pageNumber(p.page), limit = pageNumber(p.limit, 100);
    const params = { ...p, id, page: current, limit }, parts = ['playlist', id, current, limit, p.personal?.kind ?? ''];
    if (p.personal?.kind !== 'kugou-owned' && !id.startsWith('0:')) {
      params.offset = number(p.offset ?? p.continuation?.offset, (current - 1) * limit, 'INVALID_REQUEST');
      parts.push(params.offset);
    }
    return c.cached(parts, fc => playlist(fc, params), 3600000);
  },
  async 'playlist.complete'(c, p) {
    const id = input(p.id);
    const pageSize = p.personal?.kind === 'kugou-owned' || id.startsWith('0:') ? 30 : 100;
    let result, current = 1, offset = 0, lastConsumed = 0;
    const items = [], members = [], sorts = [];
    do {
      result = await playlist(c, { ...p, id, page: current, offset, limit: pageSize });
      items.push(...result.items); members.push(...result.memberIds ?? []); sorts.push(...result.memberSorts ?? []);
      lastConsumed = result.consumed;
      if (!result.consumed) break;
      offset += result.consumed; current++;
    } while (result.more);
    // Private lists carry a global sort position; sort once after all protocol pages.
    if (sorts.length === items.length && sorts.every(value => value !== null)) {
      const order = items.map((_, index) => index).sort((a, b) => sorts[a] - sorts[b]);
      return { ...result, items: order.map(index => items[index]), memberIds: order.map(index => members[index]),
        memberSorts: order.map(index => sorts[index]),
        count: items.length, continuation: null, complete: !result.more && !result.truncated &&
          !(result.total != null && items.length < result.total && lastConsumed >= pageSize) };
    }
    return { ...result, items, memberIds: members, memberSorts: sorts,
      count: items.length, continuation: null, complete: !result.more && !result.truncated &&
        !(result.total != null && items.length < result.total && lastConsumed >= pageSize) };
  },
  async personalPlaylists(c, { page: current = 1, limit = 30 }) {
    c.accountRequired();
    current = pageNumber(current); limit = Math.min(30, pageNumber(limit, 30));
    const { uid, token } = kgIdentity(c);
    const raw = await c.kg('/v7/get_all_list', { plat: 1, userid: uid, token }, 'cloudlist.service.kugou.com',
      { userid: uid, token, total_ver: 979, type: 2, page: current, pagesize: limit });
    const data = record(raw?.data ?? raw), values = first(data.info, data.songs, raw?.info);
    const source = array(values).map(record);
    const total = optionalNumber(first(data.count, data.total, raw?.count, raw?.total)) ??
      (['list_count', 'collect_count'].some(key => data[key] != null) ?
        ['list_count', 'collect_count'].reduce((sum, key) => sum + (optionalNumber(data[key]) ?? 0), 0) : null);
    const items = source.map(row => {
      const listId = scalar(row.listid), type = optionalNumber(row.type), owner = scalar(row.list_create_userid);
      const own = type === 0 && owner === uid && optionalNumber(row.source) !== 2;
      const name = text(row.name), special = [1, 2].includes(optionalNumber(row.is_def)) || optionalNumber(row.is_default) === 1;
      const global = scalar(first(row.global_collection_id, row.list_create_gid));
      const id = listId && type !== null ? type + ':' + listId : '', locator = { kind: own ? 'kugou-owned' : 'public', listId, name,
        totalVersion: scalar(first(data.total_ver, raw?.total_ver, row.total_ver)),
        creatorId: owner, creatorListId: scalar(row.list_create_listid) };
      const isFavorites = own && special && ['我喜欢', '我喜欢的音乐'].includes(name);
      const isDefaultCollection = own && !isFavorites && (name === '默认收藏' || (special && listId === '2'));
      if (isDefaultCollection) Object.assign(locator, { systemDefault: true, rawName: name });
      for (const key of ['sort', 'tags', 'intro', 'pic']) if (row[key] != null) locator[key] = row[key];
      return { id, name: isDefaultCollection ? '酷狗默认收藏' : name, cover: images(row.cover, row.imgurl), count: optionalNumber(row.count),
        source: 'kg', engine: 'Kugou', ownerId: owner, owned: own, relationship: own ? 'owned' : 'subscribed',
        kind: isFavorites ? 'favorites' : 'playlist',
        writable: own && (isFavorites || isDefaultCollection || !special), locator,
        action: { type: own || global ? 'playlist' : 'unsupported', id: own ? id : global, locator: own ? locator : null },
        available: own || Boolean(global) };
    });
    const rawMore = data.has_more != null ? hasMoreFlag(data.has_more) : null;
    const pageFull = source.length >= limit;
    const more = rawMore ?? ((total != null ? current * limit < total : true) && pageFull);
    const truncated = (rawMore === true && source.length === 0) ||
      (rawMore === false && total != null && current * limit < total && pageFull) ||
      (rawMore === null && !more && (total == null || current * limit < total));
    return { ...page('kg', items, { page: current, limit }, { total, more, truncated, accountId: uid }),
      continuation: more && source.length ? { page: current + 1 } : null };
  },
  async recommendations(c, { kind }) {
    c.accountRequired();
    const { mid, uid, token } = kgIdentity(c), time = Date.now();
    let raw;
    if (kind === 'daily') raw = await c.kg('/everyday_song_recommend', { platform: 'ios' }, 'everydayrec.service.kugou.com', {});
    else if (kind === 'fm') raw = await c.kg('/v2/personal_recommend', {}, 'persnfm.service.kugou.com', {
      appid: 1005, clienttime: time, mid, action: 'login', recommend_source_locked: 0, song_pool_id: 0,
      callerid: 0, m_type: 1, platform: 'ios', area_code: 1, remain_songcnt: 0, clientver: 20489,
      is_overplay: 0, mode: 'normal', fakem: 'ca981cfc583a4c37f28d2d49000013c16a0a',
      key: md5('1005' + kgSalt + '20489' + time), userid: uid, kguid: uid, token });
    else fail('UNSUPPORTED');
    const source = array(raw?.data?.song_list).map(record);
    return { platform: 'kg', kind, items: source.map(row => kgSong({ ...row, name: row.filename,
      Duration: row.time_length, AlbumName: row.album_name, cover: images(row.sizable_cover, row.trans_param?.union_cover),
      filesize: first(row.file_size, row.filesize_128) })), more: false, continuation: null };
  },
  async lyrics(c, { id, musicInfo = {} }) {
    const hash = input(first(id, musicInfo.hash, musicInfo.songmid)).toUpperCase();
    const args = { album_audio_id: scalar(musicInfo.albumAudioId) || '0', appid: 1005, clientver: 20489,
      duration: Math.round(number(musicInfo.duration, 0, 'INVALID_REQUEST') * 1000), hash, keyword: '', lrctxt: 1, man: 'no' };
    args.signature = md5(kgSalt + Object.keys(args).sort().map(key => `${key}=${scalar(args[key])}`).join('') + kgSalt);
    const data = await c.read({ url: 'https://lyrics.kugou.com/v1/search?' + form(args) });
    if (number(data.status) === 404) return { text: '', translation: '', romanization: '' };
    kgSuccess(data);
    if (number(required(data.status)) !== 200) fail('UPSTREAM_ERROR');
    const candidate = array(data.candidates).map(record).find(row => scalar(row.id) && scalar(row.accesskey));
    if (!candidate) return { text: '', translation: '', romanization: '' };
    const download = { ver: 1, client: 'android', id: required(candidate.id),
      accesskey: required(candidate.accesskey), fmt: 'krc', charset: 'utf8' };
    download.signature = md5(kgSalt + Object.keys(download).sort().map(key => `${key}=${scalar(download[key])}`).join('') + kgSalt);
    const result = kgSuccess(await c.read({ url: 'https://lyrics.kugou.com/download?' + form(download) }));
    if (number(required(result.status)) !== 200 || number(required(result.error_code)) !== 0) fail('UPSTREAM_ERROR');
    return text(result.content) ? krcLyrics(result.content) : { text: '', translation: '', romanization: '' };
  },
  async chorus(c, { id, musicInfo = {} }) {
    id = input(first(id, musicInfo.hash, musicInfo.songmid)).toUpperCase();
    const raw = await c.read({ url: 'https://expendablekmrcdn.kugou.com/v1/audio_climax/audio?' +
      form({ data: JSON.stringify([{ hash: id }]) }) });
    if (number(required(raw.status)) !== 1) fail('UPSTREAM_ERROR');
    const row = array(raw.data)[0];
    const start = optionalNumber(row?.start_time), end = optionalNumber(row?.end_time);
    return { platform: 'kg', id, point: start !== null && end !== null && start >= 0 && end > start ?
      { start: start / 1000, end: end / 1000 } : null };
  },
  async audio(c, { id, musicInfo = {}, quality = '128k', qualities }) {
    const hash = input(first(id, musicInfo.hash, musicInfo.songmid)).toUpperCase();
    if (qualities != null && !Array.isArray(qualities)) fail('INVALID_REQUEST');
    qualities = qualities?.map(input);
    const { mid, uid } = kgIdentity(c);
    const levels = { '128k': '128', '320k': '320', flac: 'flac', flac24bit: 'high' };
    const requested = qualities ? qualities.filter(value => Object.hasOwn(levels, value))
      : (Object.hasOwn(levels, quality) ? [quality] : []);
    if (!requested.length) fail('UNSUPPORTED');
    quality = requested[0];
    let info = musicInfo;
    if (quality !== '128k' && !info._types?.[quality] || requested.length > 1)
      info = (await kgProvider.song(c, { id: hash })).sources[0]?.musicInfo ?? {};
    quality = requested.find(value => value === '128k' || info._types?.[value]) ?? quality;
    if (quality !== '128k' && !info._types?.[quality]) fail('QUALITY_UNAVAILABLE');
    const resourceHash = quality === '128k' ? hash : required(info._types?.[quality]?.hash);
    const raw = await c.kg('/v5/url', { album_id: scalar(info.albumId) || '0', area_code: 1, hash: resourceHash.toLowerCase(),
      ssa_flag: 'is_fromtrack', version: 11430, page_id: 151369488, quality: levels[quality],
      album_audio_id: scalar(info.albumAudioId) || '0', behavior: 'play', pid: 2, cmd: 26, pidversion: 3001,
      IsFreePart: 0, ppage_id: '463467626,350369493,788954147', cdnBackup: 1, module: '', clientver: 11430,
      key: md5(resourceHash.toLowerCase() + '57ae12eb6890223e355ccfcb74edf70d' + '1005' + mid + uid) },
      'trackercdn.kugou.com', undefined, undefined, undefined, { raw: true });
    const result = raw.url == null ? raw.data : raw;
    const url = Array.isArray(result?.url) ? result.url[0] : result?.url;
    const records = [raw, result, raw.trans_param, result?.trans_param].filter(Boolean);
    const tokensOf = value => (Array.isArray(value) ? value : [value])
      .filter(item => item != null && item !== '')
      .map(item => required(item).trim().toLowerCase());
    const valuesOf = value => tokensOf(value).map(item => number(item));
    const codes = records.flatMap(record => ['error_code', 'errcode', 'err_code']
      .flatMap(key => Array.isArray(record[key]) ? record[key] : [record[key]])
      .filter(value => value != null && value !== '')).map(value => {
      const code = required(value);
      if (!Number.isInteger(number(code))) fail('INVALID_RESPONSE');
      return code;
    });
    if (raw.status == null && codes.length === 0 && !url) fail('INVALID_RESPONSE');
    if (codes.includes('20018')) fail('AUTH_REQUIRED');
    if (codes.includes('20028') || raw.ssaCode || raw['ssa-code']) fail('VERIFICATION_REQUIRED');
    if (codes.includes('404') || scalar(raw.status) === '404') fail('NOT_FOUND');
    if (!url && (codes.includes('20010') || records.some(record =>
      valuesOf(record.privilege).includes(5) || tokensOf(record.fail_process).some(token => ['12', '15'].includes(token)))))
      fail('NO_COPYRIGHT');
    for (const record of records) {
      for (const key of ['is_free_part', 'IsFreePart', 'free_part'])
        if (record[key] != null && record[key] !== '' && flagNumber(record[key]) !== 0) fail('TRIAL_ONLY');
    }
    if (!url) {
      for (const record of records) {
        const fails = tokensOf(record.fail_process);
        if (fails.some(token => ['4', 'vip', 'svip', 'pkg', 'buy', 'pay'].includes(token)) ||
            valuesOf(record.pay_type).some(v => v !== 0) ||
            valuesOf(record.privilege).some(v => v >= 8)) fail('TRIAL_ONLY');
      }
      for (const record of records) {
        for (const key of ['pay_type', 'privilege'])
          if (valuesOf(record[key]).some(v => v !== 0)) fail('MEDIA_UNAVAILABLE');
        if (tokensOf(record.fail_process).some(token => token !== '0')) fail('MEDIA_UNAVAILABLE');
      }
      if (codes.every(code => code === '0')) fail('MEDIA_UNAVAILABLE');
    }
    for (const record of records) {
      for (const key of ['error_code', 'errcode', 'err_code'])
        if (valuesOf(record[key]).some(v => v !== 0)) fail('UPSTREAM_ERROR');
      if (record.status != null && record.status !== '' && number(required(record.status)) !== 1 ||
          record.code != null && record.code !== '' && ![0, 200].includes(number(required(record.code))) ||
          record.error != null && ![false, 0, 'false', '0', ''].includes(record.error)) fail('UPSTREAM_ERROR');
    }
    if (!result || !url) fail('MEDIA_UNAVAILABLE');
    return { url: mediaURL(url), headers: {}, requestQuality: quality, actualQuality: '', qualityVerified: false,
      duration: info.duration ?? null, size: number(first(result.fileSize, result.filesize)), expiresAt: null, full: true };
  },
  async 'audio.options'(c, { id }) {
    const info = (await kgProvider.song(c, { id: input(id) })).sources[0]?.musicInfo ?? {};
    return { qualities: ['128k', ...['320k', 'flac', 'flac24bit'].filter(quality => info._types?.[quality])] };
  },
};
