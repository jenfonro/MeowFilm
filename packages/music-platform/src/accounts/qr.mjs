// SPDX-License-Identifier: GPL-3.0-only
// Fixed api-enhanced, QQMusicApi and KuGouMusicApi account recipes.
import { randomUUID } from 'node:crypto';
import { cookieFields, cookieHeader, form, hex, responseCookies as setCookies, wySuccess } from '../protocols.mjs';
import { first, input, object, required, scalar } from '../model.mjs';
import { fail } from '../errors.mjs';
import { credentialID, kgLoginData, kgRaw, observation, qqCredential } from './auth.mjs';

const kgWebSalt = 'NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt';
const qqJump = 'https://graph.qq.com/oauth2.0/login_jump';
const qqRedirect = 'https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/';
const hash33 = (value, seed = 0) => [...value].reduce((hash, ch) => (Math.imul(hash, 33) + ch.charCodeAt(0)) >>> 0, seed) & 0x7fffffff;
const wyCredentialKeys = ['MUSIC_U', 'MUSIC_A', '__csrf', 'JSESSIONID', 'NMTID', 'deviceId', '_ntes_nuid', '_ntes_nnid', 'WNMCID', 'os', 'osver', 'appver', 'buildver', 'sDeviceId'];
function qqURL(address, host, path) { let url; try { url = new URL(address); } catch { fail('REDIRECT_DENIED'); }
  if (url.protocol !== 'https:' || url.hostname !== host || url.pathname !== path || url.username || url.password) fail('REDIRECT_DENIED'); return url.searchParams; }
function qqGet(host, path, data, cookie) { return { url: `https://${host}${path}?${form(data)}`, json: false, headers: { Referer: 'https://xui.ptlogin2.qq.com/', ...(cookie ? { Cookie: cookie } : {}) } }; }
function callback(bytes) { const source = new TextDecoder().decode(bytes).trim(), match = /^ptuiCB\(([\s\S]*)\);?$/.exec(source); if (!match) fail('INVALID_RESPONSE');
  const args = [], pattern = /\s*'((?:[^'\\]|\\(?:[\\'/]|x[\da-f]{2}|u[\da-f]{4}))*)'\s*(,|$)/igy; let at = 0;
  while (at < match[1].length) { pattern.lastIndex = at; const row = pattern.exec(match[1]); if (!row) fail('INVALID_RESPONSE');
    args.push(row[1].replace(/\\(x[\da-f]{2}|u[\da-f]{4}|[\\'/])/gi, (_raw, e) => e.length === 1 ? e : String.fromCharCode(Number.parseInt(e.slice(1), 16)))); at = pattern.lastIndex; } return args; }
async function pollQQ(c, current) {
  const response = await c.response(qqGet('ssl.ptlogin2.qq.com', '/ptqrlogin', { u1: qqJump, ptqrtoken: hash33(current.key), ptredirect: 0,
    h: 1, t: 1, g: 1, from_ui: 1, ptlang: 2052, action: '0-0-' + Date.now(), js_ver: '20102616', js_type: 1,
    pt_uistyle: 40, aid: 716027609, daid: 383, pt_3rd_aid: 100497308, has_onekey: 1 }, 'qrsig=' + current.key));
  const args = callback(response.value), status = { 66: 'waiting', 67: 'confirming', 65: 'expired', 68: 'refused', 0: 'authenticated' }[args[0]];
  if (!status) fail('INVALID_RESPONSE'); if (status !== 'authenticated') return { status };
  const redirect = qqURL(required(args[2]), 'ssl.ptlogin2.graph.qq.com', '/check_sig'), uin = required(redirect.get('uin')), sig = required(redirect.get('ptsigx'));
  const signed = await c.response({ ...qqGet('ssl.ptlogin2.graph.qq.com', '/check_sig', { uin, pttype: 1, service: 'ptqrlogin', nodirect: 0,
    ptsigx: sig, s_url: qqJump, ptlang: 2052, ptredirect: 100, aid: 716027609, daid: 383, j_later: 0, low_login_hour: 0,
    regmaster: 0, pt_login_type: 3, pt_aid: 0, pt_aaid: 16, pt_light: 0, pt_3rd_aid: 100497308 }), allowRedirect: true });
  const jump = signed.headers.get('location'); if (jump) qqURL(jump, 'graph.qq.com', '/oauth2.0/login_jump');
  const cookies = setCookies(signed.cookies, ['p_skey', 'p_uin', 'pt4_token', 'hash', 'uin', 'skey'], {}, 'ssl.ptlogin2.graph.qq.com');
  const authorized = await c.response({ url: 'https://graph.qq.com/oauth2.0/authorize', method: 'POST', headers: { Cookie: cookieHeader(cookies), 'Content-Type': 'application/x-www-form-urlencoded' },
    body: form({ response_type: 'code', client_id: 100497308, redirect_uri: qqRedirect, scope: 'get_user_info,get_app_friends', state: 'state', switch: '',
      from_ptlogin: 1, src: 1, update_auth: 1, openapi: '1010_1030', g_tk: hash33(required(cookies.p_skey), 5381), auth_time: Math.floor(Date.now() / 1000) * 1000, ui: randomUUID() }), allowRedirect: true, json: false });
  const location = qqURL(authorized.headers.get('location'), 'y.qq.com', '/portal/wx_redirect.html'); if (location.get('state') !== 'state') fail('REDIRECT_DENIED');
  const data = await c.tx('QQConnectLogin.LoginServer', 'QQLogin', { code: required(location.get('code')) }, true, { comm: { tmeLoginType: 2 } });
  const cookie = qqCredential(data); if (cookieFields(cookie).login_type !== '2') fail('INVALID_CREDENTIALS'); return { status, cookie };
}
export { pollQQ };
export function createQrOperations() {
  const qr = new Map();
  const stop = current => { current.cancel?.(); return Promise.all([current.drain?.(), current.poll?.catch(() => {})]); };
  return { operations: {
    async 'qr.create'(c, { challengeId = randomUUID() }) {
      if (!['wy', 'tx', 'kg'].includes(c.platform)) fail('UNSUPPORTED');
      challengeId = input(challengeId);
      const old = qr.get(c.platform);
      if (old) { await stop(old); if (qr.get(c.platform) === old) qr.delete(c.platform); }
      const current = { challengeId, key: null, expiresAt: 0, cancel: c.cancel, drain: c.drain };
      qr.set(c.platform, current);
      const scoped = c.withAccount(null);
      let key, url = '', imageBase64 = null;
      try {
      scoped.signal.throwIfAborted();
      if (c.platform === 'wy') {
        const data = await scoped.wy('/api/login/qrcode/unikey', { type: 3 }, false,
          { dataStatus: raw => first(raw.unikey) === undefined });
        key = required(first(data.unikey, data.data?.unikey));
        url = 'https://music.163.com/login?codekey=' + encodeURIComponent(key);
      } else if (c.platform === 'kg') {
        await scoped.registerKg();
        const data = await scoped.kg('/v2/qrcode', { appid: 1001, type: 1, plat: 4, srcappid: 2919,
          qrcode_txt: 'https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=1005&' },
        null, undefined, 'https://login-user.kugou.com', kgWebSalt);
        key = required(data.data?.qrcode);
        url = 'https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=' + encodeURIComponent(key);
      } else {
        const response = await scoped.response(qqGet('ssl.ptlogin2.qq.com', '/ptqrshow', {
          appid: 716027609, e: 2, l: 'M', s: 3, d: 72, v: 4, t: '0.' + Number.parseInt(hex(4), 16), daid: 383, pt_3rd_aid: 100497308 }));
        key = required(setCookies(response.cookies, ['qrsig'], {}, 'ssl.ptlogin2.qq.com').qrsig);
        if (!response.value.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) fail('INVALID_RESPONSE');
        imageBase64 = response.value.toString('base64');
      }
      scoped.signal.throwIfAborted();
      if (qr.get(c.platform) !== current) fail('CANCELLED');
      const expiresAt = Date.now() + 180000;
      Object.assign(current, { key, expiresAt, cancel: undefined, drain: undefined });
      return { platform: c.platform, challengeId, url, imageBase64, expiresAt };
      } catch (error) {
        if (qr.get(c.platform) === current) qr.delete(c.platform);
        throw error;
      }
    },
    async 'qr.poll'(c, { challengeId }) {
      const current = qr.get(c.platform), id = input(challengeId);
      if (!current || current.challengeId !== id || current.expiresAt <= Date.now()) return { platform: c.platform, challengeId: id, status: 'expired' };
      current.cancel = c.cancel; current.drain = c.drain;
      const pollingContext = c.withAccount(null);
      const polling = (async () => {
        let result;
        if (c.platform === 'wy') {
          const response = await pollingContext.wy('/api/login/qrcode/client/login', { key: current.key, type: 3 }, false,
            { raw: true, response: true });
          const status = { 800: 'expired', 801: 'waiting', 802: 'confirming', 803: 'authenticated' }[scalar(response.value.code)];
          if (!status) { wySuccess(response.value); fail('INVALID_RESPONSE'); }
          result = { status, ...(status === 'authenticated' ? {
            cookie: cookieHeader(setCookies(response.cookies, wyCredentialKeys, {}, 'interfacepc.music.163.com')),
            userId: scalar(response.value.profile?.userId) } : {}) };
        } else if (c.platform === 'kg') {
          const client = c.client(), dev = client.seed.slice(0, 10).toUpperCase();
          const data = await pollingContext.kg('/v2/get_userinfo_qrcode', { plat: 4, srcappid: 2919, qrcode: current.key, dev },
            null, undefined, 'https://login-user.kugou.com', kgWebSalt);
          const raw = object(data.data), status = { 0: 'expired', 1: 'waiting', 2: 'confirming', 4: 'authenticated' }[scalar(raw.status)];
          if (!status) fail('INVALID_RESPONSE');
          result = { status };
          if (status === 'authenticated') result.cookie = cookieHeader({ userid: required(raw.userid), token: required(raw.token),
            KUGOU_API_MID: client.mid, KUGOU_API_GUID: client.seed, KUGOU_API_DEV: dev, KUGOU_API_MAC: '02:00:00:00:00:00',
            KUGOU_API_WEBGL: client.seed, ...(client.dfid ? { dfid: client.dfid } : {}),
            ...Object.fromEntries(['t1', 'vip_token', 'vip_type'].filter(key => raw[key] != null).map(key => [key, scalar(raw[key])])) });
        } else if (c.platform === 'tx') result = await pollQQ(pollingContext, current);
        else fail('UNSUPPORTED');
        pollingContext.signal.throwIfAborted();
        if (qr.get(c.platform) !== current) fail('CANCELLED');
        if (current.expiresAt <= Date.now()) fail('QR_EXPIRED');
        if (result.status === 'authenticated') {
          const account = { cookie: result.cookie, userId: result.userId ?? credentialID(c.platform, result.cookie) };
          result.account = await observation(pollingContext.withAccount(account), {}, true, false, false);
          delete result.cookie; delete result.userId;
        }
        pollingContext.signal.throwIfAborted();
        if (qr.get(c.platform) !== current) fail('CANCELLED');
        if (current.expiresAt <= Date.now()) fail('QR_EXPIRED');
        if (['expired', 'refused', 'authenticated'].includes(result.status)) qr.delete(c.platform);
        return { platform: c.platform, challengeId: id, ...result };
      })();
      current.poll = polling;
      try { return await polling; } finally { if (current.poll === polling) current.poll = null; }
    },
    async 'qr.cancel'(c, { challengeId }) {
      const current = qr.get(c.platform);
      if (current && (challengeId == null || current.challengeId === input(challengeId))) {
        qr.delete(c.platform); await stop(current);
      }
      return { cancelled: true };
    },
  },
    async invalidate(platform) { const current = qr.get(platform); qr.delete(platform); if (current) await stop(current); },
    async close() { const entries = [...qr.values()]; qr.clear(); await Promise.all(entries.map(stop)); },
  };
}
