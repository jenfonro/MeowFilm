// SPDX-License-Identifier: GPL-3.0-only
// Fixed api-enhanced, QQMusicApi and KuGouMusicApi account recipes.
import { constants, publicEncrypt, randomUUID } from 'node:crypto';
import { aes, cookieFields, cookieHeader, decrypt, form, hex, kgPublicKey, kgSalt, md5, responseCookies as setCookies, wySuccess } from '../protocols.mjs';
import { decodeJSON, encodeProtocolJSON, first, image, input, object, protocolInteger, required, scalar, text, utf8 } from '../model.mjs';
import { fail, MusicPlatformError } from '../errors.mjs';
import { kgRights, txRights, unknownRights, wyRights } from '../entitlements.mjs';

const kgWebSalt = 'NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt';
const qqJump = 'https://graph.qq.com/oauth2.0/login_jump';
const qqRedirect = 'https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/';
const hash33 = (value, seed = 0) => [...value].reduce((hash, ch) => (Math.imul(hash, 33) + ch.charCodeAt(0)) >>> 0, seed) & 0x7fffffff;
export function profile(platform, userId, name, avatar) {
  return { platform, userId: required(userId), displayName: text(name),
    avatar: image(avatar) || null };
}
const wyCredentialKeys = ['MUSIC_U', 'MUSIC_A', '__csrf', 'JSESSIONID', 'NMTID', 'deviceId', '_ntes_nuid', '_ntes_nnid', 'WNMCID',
  'os', 'osver', 'appver', 'buildver', 'sDeviceId'];
export function credentialID(platform, cookie) {
  const fields = cookieFields(cookie);
  return platform === 'wy' ? '' : required(platform === 'tx' ? first(fields.musicid, fields.str_musicid) : fields.userid, 'INVALID_CREDENTIALS');
}
export function expectedIdentity(expected, actual) {
  if (expected && scalar(expected) !== actual) fail('INVALID_CREDENTIALS');
}
async function authenticateTx(c, userId) {
  try {
    const auth = await c.tx('music.UserInfo.userInfoServer', 'GetLoginUserInfo', {}, false);
    if (auth.code != null) {
      const code = required(auth.code);
      if (!Number.isInteger(Number(code))) fail('INVALID_RESPONSE');
      if (code !== '0') fail('AUTH_EXPIRED');
    }
    for (const row of [auth, auth.userInfo, auth.data].filter(Boolean))
      for (const key of ['musicid', 'str_musicid']) if (row[key] != null) expectedIdentity(row[key], userId);
  } catch (error) {
    if (error.code === 'AUTH_REQUIRED' || error.status === 401) fail('AUTH_EXPIRED');
    throw error;
  }
}
export function kgRaw(value) {
  const bytes = Buffer.from(encodeProtocolJSON(value)), block = Buffer.alloc(128);
  if (bytes.length > block.length) fail('INVALID_CREDENTIALS');
  bytes.copy(block);
  return publicEncrypt({ key: kgPublicKey, padding: constants.RSA_NO_PADDING }, block).toString('hex');
}
export function qqCredential(data, previous = {}) {
  const result = {};
  for (const key of ['musicid', 'musickey', 'encrypt_uin', 'login_type', 'openid', 'refresh_token', 'access_token',
    'unionid', 'refresh_key', 'expired_at', 'musickey_create_time', 'key_expires_in']) {
    const value = first(data[key], key === 'musicid' ? data.str_musicid : key === 'encrypt_uin' ? data.encryptUin :
      key === 'login_type' ? data.loginType : undefined, previous[key], key === 'musicid' ? previous.str_musicid : undefined);
    if (value != null) result[key] = scalar(value);
  }
  result.musicid = required(result.musicid); result.musickey = required(result.musickey);
  result.login_type ||= result.musickey.startsWith('W_X') ? '1' : '2';
  result.str_musicid = result.musicid;
  if (data.str_musicid != null) expectedIdentity(data.str_musicid, result.musicid);
  return cookieHeader(result);
}
export async function prepareKgAccount(c) {
  const client = c.client(), account = c.accountRequired(), fields = cookieFields(account.cookie);
  expectedIdentity(account.userId, credentialID('kg', account.cookie));
  const seed = fields.KUGOU_API_GUID ?? client.seed, mid = fields.KUGOU_API_MID ?? client.mid;
  if (BigInt('0x' + md5(seed)).toString() !== mid) fail('DEVICE_CONTEXT_REQUIRED');
  const device = await c.registerKg({ seed, mid, dfid: fields.dfid ?? (seed === client.seed ? client.dfid : null) });
  const nextAccount = { ...account, cookie: cookieHeader({ ...fields, KUGOU_API_GUID: seed, KUGOU_API_MID: mid,
    ...(device.dfid ? { dfid: device.dfid } : {}) }) };
  return { client, device, account: nextAccount };
}
export function kgLoginData(raw, key) {
  if (!text(raw.secu_params)) return {};
  // Buffer.from(hex) silently truncates invalid input; this field is an actual
  // CBC ciphertext, not an arbitrary account identifier.
  if (!/^(?:[\da-f]{2})+$/i.test(raw.secu_params)) fail('INVALID_RESPONSE');
  const plain = decrypt(Buffer.from(raw.secu_params, 'hex'), key, 'cbc', key.slice(16));
  try { return object(decodeJSON(plain)); } catch { return { token: utf8(plain) }; }
}
export async function readProfile(c, expected = c.account?.userId, authenticate = false, requireIdentity = authenticate) {
  const account = c.accountRequired();
  let result, cookie = account.cookie;
  try {
    if (c.platform === 'wy') {
      if (!cookieFields(cookie).MUSIC_U) fail('INVALID_CREDENTIALS');
      const response = await c.wy('/api/w/nuser/account/get', {}, true, { response: true });
      const raw = response.value.profile;
      if (raw === null) fail('AUTH_EXPIRED');
      const userId = required(raw?.userId);
      expectedIdentity(expected, userId);
      if (authenticate && response.value.account?.id != null) expectedIdentity(response.value.account.id, userId);
      cookie = cookieHeader(setCookies(response.cookies, wyCredentialKeys,
        { ...c.client().cookies, ...cookieFields(cookie) }, 'music.163.com'));
      result = profile('wy', userId, raw.nickname, raw.avatarUrl);
    } else if (c.platform === 'tx') {
      const fields = cookieFields(cookie), userId = credentialID('tx', cookie);
      expectedIdentity(expected, userId);
      if (authenticate) await authenticateTx(c, userId);
      const encrypted = first(fields.encrypt_uin, fields.encryptUin);
      if (encrypted) {
        const data = await c.tx('music.UnifiedHomepage.UnifiedHomepageSrv', 'GetHomepageHeader',
          { uin: encrypted, IsQueryTabDetail: 1 }, false);
        const raw = object(data.Info?.BaseInfo);
        if (authenticate && raw.EncryptedUin != null) expectedIdentity(encrypted, scalar(raw.EncryptedUin));
        result = profile('tx', userId, raw.Name, raw.Avatar);
      } else {
        const key = required(fields.musickey, 'INVALID_CREDENTIALS');
        const data = await c.read({ url: 'https://c6.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?' + form({
          g_tk: hash33(key, 5381), format: 'json', inCharset: 'utf-8', outCharset: 'utf-8', notice: 0,
          cid: 205360838, needNewCode: 0, loginUin: userId, hostUin: 0, userid: userId, reqfrom: 1 }),
        headers: { Cookie: cookieHeader({ uin: userId, qqmusic_uin: userId, qm_keyst: key, qqmusic_key: key }) } });
        if (required(data.code) !== '0') fail('UPSTREAM_ERROR');
        const raw = object(data.data?.creator);
        if (authenticate) expectedIdentity(first(raw.uin, raw.musicid), userId);
        const encryptUin = first(raw.encrypt_uin, raw.encryptUin);
        if (encryptUin) cookie = cookieHeader({ ...fields, encrypt_uin: scalar(encryptUin) });
        result = profile('tx', userId, first(raw.nick, raw.nickname), first(raw.headpic, raw.avatar));
      }
    } else if (c.platform === 'kg') {
      const fields = cookieFields(cookie), userId = credentialID('kg', cookie), time = Math.floor(Date.now() / 1000);
      expectedIdentity(expected, userId);
      const p = kgRaw({ clienttime: time, token: required(fields.token, 'INVALID_CREDENTIALS') });
      const data = await c.kg('/v3/get_my_info', { plat: 1 }, 'usercenter.kugou.com',
        { visit_time: time, usertype: 1, p, userid: protocolInteger(userId) });
      const raw = object(data.data);
      if (authenticate && requireIdentity && raw.userid == null) fail('VERIFICATION_REQUIRED');
      if (authenticate && raw.userid != null) expectedIdentity(raw.userid, userId);
      result = profile('kg', userId, raw.nickname, raw.pic);
    } else fail('UNSUPPORTED');
  } catch (error) {
    if (error.code === 'AUTH_REQUIRED' || (c.platform === 'tx' && error.status === 401)) fail('AUTH_EXPIRED');
    throw error;
  }
  return { profile: result, account: { ...account, userId: result.userId, cookie } };
}
export async function rights(c) {
  const now = Date.now();
  try {
    if (c.platform === 'wy') {
      const result = await c.wy('/api/music-vip-membership/client/vip/info', { userId: c.account.userId }, true, { dataStatus: true });
      return wyRights(object(result.data), now);
    }
    if (c.platform === 'tx') return txRights(await c.tx('VipLogin.VipLoginInter', 'vip_login_base', {}, false), now);
    if (c.platform === 'kg') {
      const result = await c.kg('/v1/get_union_vip', { busi_type: 'concept' }, null, undefined, 'https://kugouvip.kugou.com');
      return kgRights(object(result.data), now);
    }
    fail('UNSUPPORTED');
  } catch (error) {
    if (['NETWORK_ERROR', 'UPSTREAM_ERROR', 'UPSTREAM_HTTP', 'INVALID_RESPONSE', 'RATE_LIMITED'].includes(error.code))
      return unknownRights(now, error.code, c.platform);
    if (error.code === 'AUTH_REQUIRED') fail('AUTH_EXPIRED');
    throw error;
  }
}
export async function observation(c, { expectedUserId } = {}, authenticate = true, includeRights = false,
  requireIdentity = authenticate, kgPrepared = null) {
  const client = authenticate ? c.client() : null;
  const used = authenticate && c.platform === 'wy' ? { ...client.cookies, ...cookieFields(c.accountRequired().cookie) } : null;
  if (authenticate && c.platform === 'kg' && !kgPrepared) {
    kgPrepared = await prepareKgAccount(c);
  }
  const preparedContext = kgPrepared?.account ? c.withAccount(kgPrepared.account) : c;
  const requestContext = preparedContext;
  let observed = await readProfile(preparedContext.withAccount(kgPrepared?.account ?? c.account), expectedUserId ?? c.account?.userId, authenticate, requireIdentity);
  let result = observed.profile, account = observed.account;
  if (authenticate && c.platform === 'wy') {
    let next = cookieFields(account.cookie);
    if (['MUSIC_U', 'MUSIC_A', '__csrf', 'JSESSIONID'].some(key => used[key] !== next[key])) {
      const authorized = next;
      observed = await readProfile(preparedContext.withAccount(account), result.userId, true);
      result = observed.profile; account = observed.account;
      next = cookieFields(account.cookie);
      if (['MUSIC_U', 'MUSIC_A', '__csrf', 'JSESSIONID'].some(key => authorized[key] !== next[key])) fail('VERIFICATION_REQUIRED');
    }
    await c.acceptWyAccount(client, used, next);
    account = { ...account, cookie: cookieHeader(Object.fromEntries(wyCredentialKeys.filter(key => next[key] != null)
      .map(key => [key, next[key]]))) };
  }
  if (kgPrepared) await requestContext.acceptKgAccount(kgPrepared.client, kgPrepared.device);
  return { profile: result, profileFetchedAt: Date.now(),
    entitlements: includeRights ? await rights(preparedContext) : unknownRights(Date.now(), null, c.platform),
    userId: result.userId, cookie: account.cookie };
}
function qqURL(address, host, path) {
  let url;
  try { url = new URL(address); } catch { fail('REDIRECT_DENIED'); }
  if (url.protocol !== 'https:' || url.hostname !== host || url.pathname !== path ||
    url.username || url.password) fail('REDIRECT_DENIED');
  return url.searchParams;
}
function qqGet(host, path, data, cookie) {
  return { url: `https://${host}${path}?${form(data)}`, json: false,
    headers: { Referer: 'https://xui.ptlogin2.qq.com/', ...(cookie ? { Cookie: cookie } : {}) } };
}
function callback(bytes) {
  const source = utf8(bytes).trim();
  const match = /^ptuiCB\(([\s\S]*)\);?$/.exec(source);
  if (!match) fail('INVALID_RESPONSE');
  const args = [], pattern = /\s*'((?:[^'\\]|\\(?:[\\'/]|x[\da-f]{2}|u[\da-f]{4}))*)'\s*(,|$)/igy;
  let at = 0;
  while (at < match[1].length) {
    pattern.lastIndex = at;
    const row = pattern.exec(match[1]);
    if (!row) fail('INVALID_RESPONSE');
    args.push(row[1].replace(/\\(x[\da-f]{2}|u[\da-f]{4}|[\\'/])/gi, (_raw, escaped) =>
      escaped.length === 1 ? escaped : String.fromCharCode(Number.parseInt(escaped.slice(1), 16))));
    at = pattern.lastIndex;
  }
  return args;
}
export function createAuthOperations() {
  return {
    async verifyTxFeedback(c) {
      const account = c.accountRequired(), fields = cookieFields(account.cookie), id = credentialID('tx', account.cookie);
      expectedIdentity(account.userId, id);
      if (fields.str_musicid != null) expectedIdentity(fields.str_musicid, id);
      await authenticateTx(c, id);
      const encrypted = required(fields.encrypt_uin, 'INVALID_CREDENTIALS');
      try {
        const raw = await c.tx('music.UnifiedHomepage.UnifiedHomepageSrv', 'GetHomepageHeader',
          { uin: encrypted, IsQueryTabDetail: 1 }, false);
        expectedIdentity(encrypted, required(raw.Info?.BaseInfo?.EncryptedUin));
      } catch (error) {
        if (error.code === 'AUTH_REQUIRED' || error.status === 401) fail('AUTH_EXPIRED');
        throw error;
      }
    },
    'account.verify': (c, p) => observation(c, p),
    'account.profile': (c, p) => observation(c, p, false, true),
    async 'account.refresh'(c, p) {
      const original = c.accountRequired();
      // Registration is anonymous and precedes the token-bearing refresh.
      // Only a successfully verified replacement may accept it into the owner.
      const prepared = c.platform === 'kg' ? await prepareKgAccount(c) : null;
      const fields = cookieFields((prepared?.account ?? original).cookie);
      if (c.platform === 'wy') {
        required(fields.MUSIC_U, 'INVALID_CREDENTIALS');
        const response = await c.wy('/api/login/token/refresh', {}, false, { response: true });
        var nextCookie = cookieHeader(setCookies(response.cookies, wyCredentialKeys, fields, 'interfacepc.music.163.com'));
      } else if (c.platform === 'tx') {
        expectedIdentity(original.userId, credentialID('tx', original.cookie));
        if (!fields.refresh_token && !fields.refresh_key) fail('VERIFICATION_REQUIRED');
        const params = { loginMode: 2, expired_in: protocolInteger(fields.expired_at ?? 0) };
        for (const key of ['openid', 'access_token', 'refresh_token', 'str_musicid', 'musicid', 'musickey', 'unionid', 'refresh_key',
          'login_type', 'musickey_create_time', 'key_expires_in'])
          if (fields[key] != null) params[key] = ['musicid', 'login_type', 'musickey_create_time', 'key_expires_in'].includes(key) ?
            protocolInteger(fields[key]) : fields[key];
        const data = await c.tx('music.login.LoginServer', 'Login', params, true);
        var nextCookie = qqCredential(data, fields);
      } else if (c.platform === 'kg') {
        const time = Date.now(), seed = hex(8), key = md5(seed);
        const kgFields = cookieFields(prepared.account.cookie);
        const p3 = aes(JSON.stringify({ clienttime: Math.floor(time / 1000), token: required(kgFields.token) }),
          '90b8382a1bb4ccdcf063102053fd75b8', 'cbc', 'f063102053fd75b8').toString('hex');
        const kgContext = c.withAccount(prepared.account);
        const data = await kgContext.kg('/v5/login_by_token', {}, 'login.user.kugou.com', {
          dfid: kgFields.dfid ?? prepared.client.dfid ?? '-', p3, plat: 1, t1: 0, t2: 0, t3: 'MCwwLDAsMCwwLDAsMCwwLDA=',
          pk: kgRaw({ clienttime_ms: time, key: seed }), params: aes('{}', key, 'cbc', key.slice(16)).toString('hex'),
          userid: protocolInteger(original.userId), clienttime_ms: time });
        const raw = object(data.data);
        const secured = kgLoginData(raw, key);
        const token = required(first(secured.token, raw.token));
        expectedIdentity(raw.userid, original.userId);
        expectedIdentity(secured.userid, original.userId);
        const updated = { ...fields, token };
        for (const key of ['t1', 'vip_type', 'vip_token'])
          if (first(secured[key], raw[key]) != null) updated[key] = scalar(first(secured[key], raw[key]));
        var nextCookie = cookieHeader(updated);
      } else fail('UNSUPPORTED');
      const nextAccount = { ...original, cookie: nextCookie };
      return observation(c.withAccount(nextAccount), { ...p, expectedUserId: original.userId }, true, false, false,
        prepared ? { ...prepared, account: nextAccount } : null);
    },
  };
}
