// SPDX-License-Identifier: GPL-3.0-only
import { constants, publicEncrypt, randomInt, randomUUID } from 'node:crypto';
import { aes, cookieFields, decrypt, form, kgPublicKey, kgSalt, kgSuccess, md5, wySuccess } from '../protocols.mjs';
import { decodeJSON, encodeProtocolJSON, first, input, kgSong, number, protocolInteger, required, rows, scalar, text } from '../model.mjs';
import { fail } from '../errors.mjs';
import { image } from '../model.mjs';
import { wyProvider } from '../providers/wy/index.mjs';
import { txProvider } from '../providers/tx.mjs';
import { settleWrite } from '../write.mjs';
import { mapConcurrent } from '../concurrency.mjs';
import { kgMixRow, kgProvider } from '../providers/kg.mjs';
const PREPARATION_TTL_MS = 5 * 60 * 1000;
const providers = { wy: wyProvider, tx: txProvider, kg: kgProvider };
async function kgCloud(c, path, body, callbacks) {
  const cookies = cookieFields(c.accountRequired().cookie), client = c.client();
  const alphabet = path === '/v2/delete_list' ? '0123456789abcdefghijklmnopqrstuvwxyz' :
    '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';
  const secret = Array.from({ length: 6 }, () => alphabet[randomInt(alphabet.length)]).join('');
  const digest = md5(secret), key = digest.slice(0, 16), iv = digest.slice(16);
  const encrypted = aes(encodeProtocolJSON(body), key, 'cbc', iv);
  const portrait = publicEncrypt({ key: kgPublicKey, padding: constants.RSA_PKCS1_PADDING },
    Buffer.from(JSON.stringify({ aes: secret, uid: c.account.userId, token: required(cookies.token) }))).toString('hex').toUpperCase();
  const time = String(Math.floor(Date.now() / 1000)), query = { appid: 1005, clientver: 20489, mid: cookies.KUGOU_API_MID ?? client.mid,
    dfid: cookies.dfid ?? client.dfid ?? '-', clienttime: time, key: md5('1005' + kgSalt + '20489' + time), p: portrait };
  let content = encrypted, contentType = 'application/json; charset=utf-8';
  if (path === '/v2/delete_list') {
    content = encrypted.toString('base64'); contentType = 'application/x-www-form-urlencoded';
    Object.assign(query, { last_area: 'gztx', last_time: time, uuid: '-', userid: c.account.userId, token: cookies.token });
    query.signature = md5(kgSalt + Object.keys(query).sort().map(key => key + '=' + scalar(query[key])).join('') + content + kgSalt);
  }
  const response = await c.response({ url: 'https://gateway.kugou.com' + path + '?' + form(query), method: 'POST', json: false,
    body: content, headers: { 'Content-Type': contentType, 'x-router': 'cloudlist.service.kugou.com',
      mid: query.mid, dfid: query.dfid, clienttime: time, 'kg-rc': '1', 'kg-thash': '5d816a0',
      'kg-rec': '1', 'kg-rf': 'B9EDA08A64250DEFFBCADDEE00F8F25F' } }, callbacks);
  if (response.headers.get('ssa-code')) { callbacks.rejected(); fail('VERIFICATION_REQUIRED'); }
  let plain;
  try { plain = decrypt(response.value, key, 'cbc', iv); }
  catch {
    // A plaintext business rejection is meaningful; bad encrypted success is
    // not a confirmed write and must never be accepted as one.
    const rejection = decodeJSON(response.value);
    try { kgSuccess(rejection); }
    catch (error) { if (error.code !== 'INVALID_RESPONSE') callbacks.rejected(); throw error; }
    fail('CLOUD_RESPONSE_UNCONFIRMED');
  }
  const raw = decodeJSON(plain);
  try { kgSuccess(raw); }
  catch (error) { if (error.code !== 'INVALID_RESPONSE') callbacks.rejected(); throw error; }
  return raw;
}

export function createSyncWriteOperations(prepared) {
  function prunePrepared(now) { for (const [key, entry] of prepared) if (entry.expiresAt <= now) prepared.delete(key); }
  return {  async 'sync.prepare'(c, { action, id }) {
    c.accountRequired(); id = input(id);
    if (c.platform !== 'wy' || !['subscribe', 'unsubscribe'].includes(action)) fail('UNSUPPORTED');
    prunePrepared(Date.now());
    const token = await c.token(), preparationId = randomUUID();
    if (!c.isCurrent()) fail('STALE_SESSION');
    if (prepared.size >= 256) prepared.delete(prepared.keys().next().value);
    prepared.set(preparationId, { platform: c.platform, preparationId, account: c.account, action, id, token,
      expiresAt: Date.now() + PREPARATION_TTL_MS });
    return { preparationId };
  },
  async 'sync.target'(c, { id, name, cover = '', count = 0 }) {
    c.accountRequired(); id = input(id);
    if (c.platform !== 'kg') return { id, remoteId: id, relationId: id, name: text(name), cover: image(cover), count, locator: {} };
    const cookies = cookieFields(c.account.cookie);
    const result = await c.kg('/v3/get_list_info', {}, 'pubsongs.kugou.com', { userid: c.account.userId,
      token: required(cookies.token), data: [{ global_collection_id: id }] });
    const row = rows(result.data)[0];
    if (!row) fail('NOT_FOUND');
    return { id: required(row.global_collection_id), name: text(row.name), cover: image(row.pic), count: number(row.count),
      locator: { creatorId: required(row.list_create_userid), creatorListId: required(row.list_create_listid) } };
  },
  async 'sync.write'(c, { action, remote = {}, id, name, ids = [], songs = {}, members, preparationId }) {
    c.accountRequired();
    const platform = c.platform;
    if (!providers[platform]) fail('UNSUPPORTED');
    if (platform === 'tx' && action === 'order') return { status: 'notSent', errorCode: 'UNSUPPORTED' };
    // All extra fields are ignored. The native journal supplies only the chosen mutation.
    return settleWrite(c, async callbacks => {
      let raw;
      if (platform === 'wy') {
        switch (action) {
          case 'create':
            raw = await c.wy('/api/playlist/create', { name: input(name), privacy: 10, type: 'NORMAL' }, true, callbacks);
            c.invalidateCache();
            return { createdId: required(first(raw.id, raw.playlist?.id)), createdName: text(first(raw.playlist?.name, name)) };
          case 'delete': raw = await c.wy('/api/playlist/remove', { ids: JSON.stringify([input(id ?? remote?.id)]) }, true,
            { ...callbacks, dataStatus: true }); break;
          case 'rename':
            raw = await c.wy('/api/batch', { '/api/playlist/update/name': JSON.stringify({ id: input(id ?? remote?.id), name: input(name) }) }, false, callbacks);
            try { wySuccess(raw['/api/playlist/update/name'] ?? {}); }
            catch (error) { if (error.code !== 'INVALID_RESPONSE') callbacks.rejected(); throw error; }
            break;
          case 'add': case 'remove':
            if (!Array.isArray(ids)) fail('INVALID_REQUEST');
            ids = ids.map(input);
            if (remote?.kind === 'favorites' && ids.length === 1) {
              raw = await c.wy('/api/radio/like', { trackId: ids[0], like: action === 'add', alg: 'itembased', time: '3' }, true, callbacks);
            } else raw = await c.wy('/api/playlist/manipulate/tracks', { pid: input(id ?? remote?.id), op: action === 'add' ? 'add' : 'del',
              trackIds: JSON.stringify(ids), imme: 'true' }, false, callbacks);
            break;
          case 'order':
            if (!Array.isArray(ids)) fail('INVALID_REQUEST');
            raw = await c.wy('/api/playlist/manipulate/tracks', { pid: input(id ?? remote?.id), op: 'update', trackIds: JSON.stringify(ids.map(input)) }, false, callbacks); break;
          case 'subscribe': case 'unsubscribe': {
            id = input(id ?? remote?.id);
            let token;
            if (preparationId != null) {
              prunePrepared(Date.now());
              const prepId = input(preparationId);
              const entry = prepared.get(prepId);
              if (!entry || entry.platform !== c.platform || (entry.account?.scope !== c.account?.scope || entry.account?.userId !== c.account?.userId) || entry.action !== action || entry.id !== id)
                fail('STALE_SESSION');
              prepared.delete(prepId); token = entry.token;
            } else token = await c.token();
            raw = await c.wy('/api/playlist/' + action, { id }, false, { ...callbacks, token }); break;
          }
          default: fail('UNSUPPORTED');
        }
      } else if (platform === 'tx') {
        const cookies = cookieFields(c.account.cookie);
        let method, module = 'music.musicasset.PlaylistBaseWrite', params;
        switch (action) {
          case 'create': method = 'AddPlaylist'; params = { dirName: input(name) }; break;
          case 'delete': method = 'DelPlaylist'; params = { dirId: protocolInteger(remote?.locator?.dirId) }; break;
          case 'rename': method = 'EditPlaylist'; params = { dirId: protocolInteger(remote?.locator?.dirId), dirName: input(name) }; break;
          case 'subscribe': case 'unsubscribe':
            id ??= remote?.id;
            module = 'music.musicasset.PlaylistFavWrite'; method = action === 'subscribe' ? 'FavPlaylist' : 'CancelFavPlaylist';
            params = { uin: input(first(cookies.encrypt_uin, cookies.encryptUin)), v_playlistId: [protocolInteger(id)] }; break;
          case 'add': case 'remove': {
            if (!Array.isArray(ids)) fail('INVALID_REQUEST');
            ids = ids.map(input);
            module = 'music.musicasset.PlaylistDetailWrite'; method = action === 'add' ? 'AddSonglist' : 'DelSonglist';
            const values = [];
            params = { dirId: protocolInteger(remote?.locator?.dirId), tid: remote?.kind === 'favorites' ? 0 : protocolInteger(id ?? remote?.id),
              bFmtUtf8: action === 'add' ? true : 1, v_songInfo: values };
            const byMid = new Map();
            const unique = [...new Set(ids)];
            for (let offset = 0; offset < unique.length; offset += 50) {
              const batch = unique.slice(offset, offset + 50);
              const raw = await c.tx('music.trackInfo.UniformRuleCtrl', 'CgiGetTrackInfo',
                { ctx: 0, client: 1, types: batch.map(() => 0), modify_stamp: batch.map(() => 0), mids: batch });
              for (const track of rows(raw.tracks)) {
                const mid = scalar(track?.mid);
                if (mid) byMid.set(mid, track);
              }
            }
            for (const mid of ids) {
              const source = byMid.get(mid);
              if (!source) fail('NOT_FOUND');
              values.push({ songId: protocolInteger(required(source.id)),
                songType: action === 'remove' ? 0 : number(required(source.type)) });
            }
            break;
          }
          default: fail('UNSUPPORTED');
        }
        raw = await c.tx(module, method, params, true, callbacks);
        if (['subscribe', 'unsubscribe'].includes(action)) {
          const result = required(raw.result);
          if (!Number.isInteger(Number(result))) fail('INVALID_RESPONSE');
          if (Number(result) !== 0 ||
              rows(raw.v_failedPlaylistId ?? []).some(value => scalar(value) === scalar(id))) {
            callbacks.rejected(); fail('UPSTREAM_ERROR');
          }
        }
        if (raw.retCode != null) {
          const code = required(raw.retCode);
          if (!Number.isInteger(Number(code))) fail('INVALID_RESPONSE');
          if (Number(code) !== 0) { callbacks.rejected(); fail('UPSTREAM_ERROR'); }
        }
        if (action === 'create') {
          c.invalidateCache();
          const createdDirId = scalar(first(raw.result?.dirId, raw.result?.dirid));
          return { createdId: required(raw.result?.tid), createdName: text(first(raw.result?.dirName, name)),
            ...(createdDirId ? { createdDirId } : {}) };
        }
      } else {
        const cookies = cookieFields(c.account.cookie), credential = { userid: c.account.userId, token: required(cookies.token) };
        let path, router = 'cloudlist.service.kugou.com', query = {}, body;
        switch (action) {
          case 'create': case 'subscribe':
            path = '/cloudlist.service/v5/add_list'; router = null;
            query = action === 'create' ? { last_time: Math.floor(Date.now() / 1000), last_area: 'gztx' } : {};
            body = { ...credential, total_ver: 0, name: input(name ?? remote?.name), type: action === 'create' ? 0 : 1,
              source: 1, is_pri: action === 'create' ? 1 : 0, list_create_gid: action === 'create' ? '' : input(id ?? remote?.id), from_shupinmv: 0,
              ...(action === 'subscribe' ? { list_create_userid: input(remote?.locator?.creatorId), list_create_listid: input(remote?.locator?.creatorListId) } : {}) };
            break;
          case 'unsubscribe': {
            let listId = remote?.locator?.listId;
            if (listId == null) { id = input(id ?? remote?.id); listId = id.slice(id.indexOf(':') + 1); }
            raw = await kgCloud(c, '/v2/delete_list', { listid: protocolInteger(listId), total_ver: 0, type: 1 }, callbacks); break;
          }
          case 'delete': {
            let listId = remote?.locator?.listId;
            if (listId == null) { id = input(id ?? remote?.id); listId = id.slice(id.indexOf(':') + 1); }
            if (remote?.locator?.systemDefault === true) {
              const result = await kgProvider['playlist.complete'](c, { id: remote.id ?? ('0:' + listId),
                personal: remote.locator, refresh: true });
              if (!result.complete) fail('INCOMPLETE_PAGE');
              const memberIds = result.memberIds ?? [];
              for (let offset = 0; offset < memberIds.length; offset += 100) {
                await c.kg('/v4/delete_songs', {}, 'cloudlist.service.kugou.com', { ...credential,
                  listid: input(listId), list_ver: 0, type: 0,
                  data: memberIds.slice(offset, offset + 100).map(fileid => ({ fileid: protocolInteger(fileid) })) },
                undefined, undefined, callbacks);
              }
              c.invalidateCache();
              return { clearedDefaultCollection: true };
            }
            raw = await kgCloud(c, '/v2/delete_list', { listid: protocolInteger(listId), total_ver: 0, type: 1 }, callbacks); break;
          }
          case 'rename': {
            const locator = remote?.locator ?? {};
            if (locator.systemDefault === true) fail('UNSUPPORTED');
            let listId = locator.listId;
            if (listId == null) { id = input(id ?? remote?.id); listId = id.slice(id.indexOf(':') + 1); }
            body = { total_ver: protocolInteger(locator.totalVersion), listid: protocolInteger(listId), type: 0, name: input(name) };
            for (const key of ['sort', 'tags', 'intro', 'pic']) if (locator[key] != null) body[key] = locator[key];
            raw = await kgCloud(c, '/v1/modify_list', body, callbacks); break;
          }
          case 'add': {
            let listId = remote?.locator?.listId;
            if (listId == null) { id = input(id ?? remote?.id); listId = id.slice(id.indexOf(':') + 1); }
            if (!Array.isArray(ids)) fail('INVALID_REQUEST');
            const requested = ids.map(hash => {
              hash = input(hash);
              try { return { hash, hint: songs[hash]?.musicInfo ?? songs[hash]?.sources?.find(row => row.source === 'kg')?.musicInfo ?? songs[hash] ?? {} }; }
              catch { fail('INVALID_REQUEST'); }
            });
            const targetListId = input(listId);
            const usable = value => value != null && value !== '' && scalar(value) !== '0';
            for (const { hash, hint } of requested) {
              const exact = hash.toUpperCase();
              if (first(hint.hash, hint.songmid) && scalar(first(hint.hash, hint.songmid)).toUpperCase() !== exact) fail('REMOTE_CHANGED');
            }
            const values = await mapConcurrent(requested, 5, async ({ hash, hint }) => {
              const exact = hash.toUpperCase();
              let nameValue = text(hint.name);
              let albumId = usable(hint.albumId) ? scalar(hint.albumId) : '';
              let albumAudioId = usable(hint.albumAudioId) ? scalar(hint.albumAudioId) : '';
              if (!nameValue || nameValue === '未知歌曲' || !albumId || !albumAudioId) {
                const source = (await kgProvider.song(c, { id: exact })).sources[0]?.musicInfo;
                if (!source) fail('NOT_FOUND');
                if (source.hash !== exact) fail('REMOTE_CHANGED');
                if (text(source.name) && source.name !== '未知歌曲') nameValue = source.name;
                if (usable(source.albumId)) albumId = scalar(source.albumId);
                if (usable(source.albumAudioId)) albumAudioId = scalar(source.albumAudioId);
                if (!nameValue || nameValue === '未知歌曲' || !albumId || !albumAudioId) {
                  const mixRaw = await kgMixRow(c, exact, albumAudioId || scalar(first(hint.albumAudioId, source.albumAudioId)));
                  const next = kgSong({ ...mixRaw, hash: first(mixRaw?.hash, mixRaw?.FileHash, mixRaw?.audio_info?.hash, mixRaw?.audio_info?.hash_128, exact) }).sources[0].musicInfo;
                  if (text(next.name) && next.name !== '未知歌曲') nameValue = next.name;
                  if (usable(next.albumId)) albumId = scalar(next.albumId);
                  if (usable(next.albumAudioId)) albumAudioId = scalar(next.albumAudioId);
                }
              }
              if (!nameValue || nameValue === '未知歌曲' || !albumId || !albumAudioId) fail('NOT_FOUND');
              return { number: 1, name: input(nameValue), hash, size: 0, sort: 0, timelen: 0, bitrate: 0,
                album_id: protocolInteger(albumId), mixsongid: protocolInteger(albumAudioId) };
            });
            path = '/cloudlist.service/v6/add_song'; router = null;
            query = { last_time: Math.floor(Date.now() / 1000), last_area: 'gztx' };
            body = { ...credential, listid: targetListId, list_ver: 0, type: 0, slow_upload: 1, scene: 'false;null', data: values };
            break;
          }
          case 'remove': {
            let listId = remote?.locator?.listId;
            if (listId == null) { id = input(id ?? remote?.id); listId = id.slice(id.indexOf(':') + 1); }
            if (!Array.isArray(members)) fail('INVALID_REQUEST');
            path = '/v4/delete_songs'; body = { ...credential, listid: input(listId), list_ver: 0, type: 0,
              data: members.map(row => ({ fileid: protocolInteger(row?.key) })) }; break;
          }
          case 'order': {
            const locator = remote?.locator ?? {};
            let listId = locator.listId;
            if (listId == null) { id = input(id ?? remote?.id); listId = id.slice(id.indexOf(':') + 1); }
            if (!Array.isArray(members)) fail('INVALID_REQUEST');
            raw = await kgCloud(c, '/v1/modify_song_sort', { listid: protocolInteger(listId),
              list_ver: protocolInteger(locator.version), type: 0,
              data: members.map((row, sort) => ({ fileid: protocolInteger(row?.key), sort })) }, callbacks); break;
          }
          default: fail('UNSUPPORTED');
        }
        if (path) raw = await c.kg(path, query, router, body, undefined, undefined, callbacks);
        if (action === 'create') {
          c.invalidateCache();
          return { createdId: '0:' + required(first(raw.data?.listid, raw.listid)), createdName: text(name) };
        }
      }
      c.invalidateCache();
      return {};
    });
  },
  };
}
