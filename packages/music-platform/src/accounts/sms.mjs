// SPDX-License-Identifier: GPL-3.0-only
// Fixed api-enhanced, QQMusicApi and KuGouMusicApi account recipes.
import { aes, cookieFields, cookieHeader, hex, kgSalt, md5, responseCookies as setCookies, wySuccess } from '../protocols.mjs';
import { first, input, object, required, scalar } from '../model.mjs';
import { fail, MusicPlatformError } from '../errors.mjs';
import { kgLoginData, kgRaw, observation, expectedIdentity } from './auth.mjs';
function smsResponse(raw, sending = false) {
  let code = raw.code;
  if (!Number.isInteger(code)) fail('INVALID_RESPONSE');
  if (code === 200 && raw.data?.code != null && ![0, 200].includes(raw.data.code)) code = raw.data.code;
  if (!Number.isInteger(code)) fail('INVALID_RESPONSE');
  if ([400, 502, 503].includes(code)) fail(sending ? 'INVALID_PHONE' : 'INVALID_CODE');
  if ([301, 401].includes(code)) fail('AUTH_EXPIRED');
  return wySuccess({ ...raw, code });
}
export function createSmsOperations() {
  const sms = new Map();
  function pruneSms(now) { for (const [key, value] of sms) if (!value.busy && now >= value.until) sms.delete(key); }
  const smsKey = (platform, phone, countryCode) => `${platform}:${countryCode}:${phone}`;
  return {
    async 'sms.send'(c, { phone, countryCode = '86' }) {
      if (!['wy', 'kg'].includes(c.platform)) fail('UNSUPPORTED');
      phone = input(phone); countryCode = input(countryCode);
      if (c.platform === 'kg' && countryCode !== '86') fail('UNSUPPORTED');
      pruneSms(Date.now());
      const key = smsKey(c.platform, phone, countryCode);
      const old = sms.get(key);
      if (old?.busy) fail('BUSY');
      if (old?.until > Date.now()) throw new MusicPlatformError('RATE_LIMITED', Math.ceil((old.until - Date.now()) / 1000));
      const limit = { until: 0, busy: true }; sms.set(key, limit);
      let dispatched = false;
      const markDispatch = () => { c.dispatched(); dispatched = true; limit.until = Date.now() + 60000; };
      try {
        if (c.platform === 'wy') {
          smsResponse(await c.wy('/api/sms/captcha/sent', {
            cellphone: phone, ctcode: countryCode, secrete: 'music_middleuser_pclogin',
          }, true, { raw: true, dispatched: markDispatch }), true);
        } else {
          await c.registerKg();
          await c.kg('/v7/send_mobile_code', {}, 'login.user.kugou.com',
            { businessid: 5, mobile: phone, plat: 3 }, undefined, undefined,
            { dispatched: markDispatch });
        }
        return { platform: c.platform, confirmed: true, retryAfterSeconds: 60 };
      } catch (error) {
        if (error.beforeSend) limit.until = 0;
        if (error.status === 429) throw new MusicPlatformError('RATE_LIMITED', 60);
        if (error.status === 403) fail('FORBIDDEN');
        if (dispatched && !error.beforeSend &&
            ['NETWORK_ERROR', 'UPSTREAM_HTTP', 'TIMEOUT', 'CANCELLED', 'CLOSED', 'INVALID_RESPONSE'].includes(error.code))
          throw new MusicPlatformError('SMS_SEND_UNCONFIRMED', 60);
        throw error;
      } finally {
        limit.busy = false;
        if (Date.now() >= limit.until && sms.get(key) === limit) sms.delete(key);
      }
    },
    async 'sms.login'(c, { phone, countryCode = '86', captcha }) {
      if (!['wy', 'kg'].includes(c.platform)) fail('UNSUPPORTED');
      phone = input(phone); countryCode = input(countryCode); captcha = input(captcha);
      if (c.platform === 'kg' && countryCode !== '86') fail('UNSUPPORTED');
      pruneSms(Date.now());
      const key = smsKey(c.platform, phone, countryCode), old = sms.get(key);
      if (old?.busy) fail('BUSY');
      const limit = old ?? { until: 0, busy: false };
      limit.busy = true; sms.set(key, limit);
      let account;
      try {
      if (c.platform === 'wy') {
        const response = await c.wy('/api/w/login/cellphone', { type: '1', https: 'true', phone,
          countrycode: countryCode, captcha, remember: 'true', secureCaptcha: '' }, true,
        { raw: true, response: true });
        const raw = smsResponse(response.value);
        account = { cookie: cookieHeader(setCookies(response.cookies, ['MUSIC_U', 'MUSIC_A', '__csrf', 'JSESSIONID', 'NMTID', 'deviceId', '_ntes_nuid', '_ntes_nnid', 'WNMCID', 'os', 'osver', 'appver', 'buildver', 'sDeviceId'], {}, 'music.163.com')),
          userId: required(raw.profile?.userId) };
        expectedIdentity(raw.account?.id, account.userId);
      } else {
        const client = await c.registerKg(), time = Date.now(), seed = hex(8), secret = md5(seed);
        const response = await c.kg('/v7/login_by_verifycode', {}, null, {
          plat: 1, support_multi: 1, t1: 0, t2: 0, t3: 'MCwwLDAsMCwwLDAsMCwwLDA=',
          clienttime_ms: time, mobile: phone.slice(0, 2) + '*****' + phone.slice(-1),
          key: md5('1005' + kgSalt + '20489' + time),
          pk: kgRaw({ clienttime_ms: time, key: seed }).toUpperCase(),
          params: aes(JSON.stringify({ mobile: phone, code: captcha }), secret, 'cbc', secret.slice(16)).toString('hex'),
        }, 'https://loginserviceretry.kugou.com', undefined, {
          headers: { 'support-calm': '1', 'User-Agent': 'Android16-1070-11440-130-0-LOGIN-wifi' } });
        const raw = object(response.data);
        if (Array.isArray(raw.info_list)) fail('ACCOUNT_SELECTION_REQUIRED');
        const secured = kgLoginData(raw, secret);
        const userId = required(first(secured.userid, raw.userid));
        expectedIdentity(raw.userid, userId);
        account = { userId, cookie: cookieHeader({ userid: userId, token: required(first(secured.token, raw.token)),
          KUGOU_API_MID: client.mid, KUGOU_API_GUID: client.seed, KUGOU_API_DEV: client.seed.slice(0, 10).toUpperCase(),
          KUGOU_API_MAC: '02:00:00:00:00:00', ...(client.dfid ? { dfid: client.dfid } : {}),
          ...(first(secured.t1, raw.t1) == null ? {} : { t1: scalar(first(secured.t1, raw.t1)) }) }) };
      }
      return await observation(c.withAccount(account), {}, true, false, false);
      } catch (error) {
        if (error.status === 429) throw new MusicPlatformError('RATE_LIMITED', 60);
        if (error.status === 403) fail('FORBIDDEN');
        throw error;
      } finally {
        limit.busy = false;
        if (Date.now() >= limit.until && sms.get(key) === limit) sms.delete(key);
      }
    },
  };
}
