import { createCipheriv, createDecipheriv, createHash, randomBytes } from 'node:crypto';
import { parseShare as parseBridgeShare } from '@meowfilm/runtime-bridge/pan-resource';
import { PanError, requireValue } from '../errors.js';
import { decodeUTF8, object, parseJSON, text } from '../values.js';
import {
  VIDEO_FILE_PATTERN as videoName, active, httpAddress, fileSize, videoMetadata,
  decodeBodyTextSafe, classifyHttpFallback, traverseDirectoriesConcurrent,
} from './shared.js';

const outlinkBase = 'https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IOutLink/';
const refreshURL = 'https://aas.caiyun.feixin.10086.cn:443/tellin/authTokenRefresh.do';
const outlinkKey = Buffer.from('PVGDwmcvfs1uV3d1');
const userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const shareDevice = '||3|12.27.0|chrome|131.0.0.0|5c7c68368f048245e1ce47f1c0f8f2d0||windows 10|1536X695|zh-CN|||';
const accountDevice = '||9|12.27.0|chrome|143.0.0.0|pda50460feabd10141fb59a3ba787afb||windows 10|1624X1305|zh-CN|||';
const pageSize = 200;
const refreshPeriod = 12 * 60 * 60 * 1000;
const shareID = /^[A-Za-z0-9_-]+$/;
const shareExpiredCodes = new Set(['9186', '9187', '9189', '9190', '9527']);
const shareNotFoundCodes = new Set(['9184', '9185']);
const authCodes = new Set(['401', '9100', '9101']);
const challengeMessagePattern = /captcha|安全验证|滑块|人机|验证码/i;
const rateLimitMessagePattern = /频繁|限流|too\s*many|rate\s*limit/i;
const authMessagePattern = /token|未登录|登录(?:态)?已?(?:过期|失效)|unauthoriz|认证失败|鉴权失败/i;
const sharePasswordInvalidPattern = /提取码错误|密码错误|提取码不正确|密码不正确|提取码无效/i;
const sharePasswordRequiredPattern = /需要提取码|请输入提取码|请输入密码|提取码/i;
const permissionDeniedPattern = /无权限|没有权限|禁止访问|无权访问/i;
const shareExpiredPattern = /已失效|已过期|已取消|取消分享|分享过期|分享失效|违规/i;
const shareNotFoundPattern = /不存在|已删除/i;

function parseShare(share) {
  requireValue(object(share) && typeof share.url === 'string');
  requireValue(share.password === undefined || typeof share.password === 'string');
  const parsed = parseBridgeShare(share.url, share.password);
  requireValue(parsed?.provider === 'yidong', 'INVALID_REQUEST');
  requireValue(shareID.test(parsed.shareId));
  return { id: parsed.shareId, url: `https://caiyun.139.com/w/i/${parsed.shareId}`, password: parsed.password };
}

function base64Bytes(value, code) {
  const encoded = value.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
  requireValue(/^[A-Za-z0-9+/]+={0,2}$/.test(encoded) && encoded.length % 4 !== 1, code);
  return Buffer.from(encoded, 'base64');
}

function authorizationParts(value) {
  requireValue(typeof value === 'string' && value.trim(), 'NOT_CONFIGURED');
  const raw = value.trim().replace(/^Basic\s+/i, '');
  let decoded = raw;
  if (!raw.includes(':')) decoded = base64Bytes(raw, 'AUTH_FAILED').toString('utf8');
  const match = /^([^:]+):([^:]+):([\s\S]+)$/.exec(decoded);
  requireValue(match && match[1].trim() && match[2].trim() && match[3].trim(), 'AUTH_FAILED');
  const [prefix, account, token] = match.slice(1).map(part => part.trim());
  return { prefix, account, token, authorization: Buffer.from(`${prefix}:${account}:${token}`).toString('base64') };
}

function encrypt(plain) {
  const iv = randomBytes(16);
  const cipher = createCipheriv('aes-128-cbc', outlinkKey, iv);
  return JSON.stringify(Buffer.concat([iv, cipher.update(plain, 'utf8'), cipher.final()]).toString('base64'));
}

function parseResponseSafe(body, encrypted) {
  let raw = decodeBodyTextSafe(body).replace(/^\uFEFF/, '').trim();
  if (!raw) return null;
  try {
    if (encrypted && !raw.startsWith('{')) {
      const encoded = raw.startsWith('"') ? parseJSON(raw) : raw;
      if (typeof encoded !== 'string') return null;
      const bytes = base64Bytes(encoded, 'UPSTREAM_FORMAT');
      if (bytes.length < 32 || bytes.length % 16 !== 0) return null;
      const decipher = createDecipheriv('aes-128-cbc', outlinkKey, bytes.subarray(0, 16));
      raw = decodeUTF8(Buffer.concat([decipher.update(bytes.subarray(16)), decipher.final()]));
    }
    const value = parseJSON(raw);
    return object(value) ? value : null;
  } catch {
    return null;
  }
}

function resultCode(value) {
  return text(value.code ?? value.resultCode ?? value.result_code).trim();
}

function yidongMessage(value) {
  return [value.desc, value.message, value.msg, value.resultDesc, value.errorMsg].map(text).filter(Boolean).join(' ');
}

function classifyYidongError(value, { hasPassword = false, hasCredentials = false, isShareRequest = false } = {}) {
  const code = resultCode(value);
  const msg = yidongMessage(value);
  if (code === '9188') return hasPassword ? 'SHARE_PASSWORD_INVALID' : 'SHARE_PASSWORD_REQUIRED';
  if (shareExpiredCodes.has(code)) return 'SHARE_EXPIRED';
  if (shareNotFoundCodes.has(code)) return 'SHARE_NOT_FOUND';
  if (authCodes.has(code)) return hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  if (sharePasswordInvalidPattern.test(msg)) return 'SHARE_PASSWORD_INVALID';
  if (sharePasswordRequiredPattern.test(msg)) return hasPassword ? 'SHARE_PASSWORD_INVALID' : 'SHARE_PASSWORD_REQUIRED';
  if (challengeMessagePattern.test(msg)) return 'CHALLENGE_REQUIRED';
  if (rateLimitMessagePattern.test(msg)) return 'RATE_LIMITED';
  if (authMessagePattern.test(msg)) return hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  if (permissionDeniedPattern.test(msg)) return 'PERMISSION_DENIED';
  if (shareExpiredPattern.test(msg)) return 'SHARE_EXPIRED';
  if (shareNotFoundPattern.test(msg)) return isShareRequest ? 'SHARE_NOT_FOUND' : 'NOT_FOUND';
  return null;
}

function assertResult(value, { hasPassword = false, hasCredentials = false, isShareRequest = false } = {}) {
  const code = resultCode(value);
  if (!code || ['0', '200', 'success'].includes(code.toLowerCase())) return;
  const mapped = classifyYidongError(value, { hasPassword, hasCredentials, isShareRequest });
  throw new PanError(mapped ?? 'UPSTREAM_ERROR');
}

function anonymousHeaders(id) {
  return {
    'User-Agent': userAgent, Accept: 'application/json, text/plain, */*', 'Content-Type': 'application/json',
    'hcy-cool-flag': '1', 'x-deviceinfo': shareDevice, Referer: `https://caiyun.139.com/w/i/${id}`,
  };
}

function md5(value) {
  return createHash('md5').update(value).digest('hex');
}

function signedHeaders(auth, plain, now) {
  const timestamp = new Date(now + 8 * 60 * 60 * 1000).toISOString().slice(0, 19).replace('T', ' ');
  const alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  const random = Array.from(randomBytes(16), value => alphabet[value % alphabet.length]).join('');
  const sorted = encodeURIComponent(plain).split('').sort().join('');
  const signature = md5(md5(Buffer.from(sorted).toString('base64')) + md5(`${timestamp}:${random}`)).toUpperCase();
  return {
    Accept: 'application/json, text/plain, */*', 'Accept-Encoding': 'gzip, deflate',
    'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8', Authorization: `Basic ${auth.authorization}`,
    'Content-Type': 'application/json;charset=UTF-8', 'Hcy-Cool-Flag': '1',
    'Mcloud-Sign': `${timestamp},${random},${signature}`, Origin: 'https://yun.139.com',
    Referer: 'https://yun.139.com/', 'User-Agent': userAgent, 'X-Deviceinfo': accountDevice,
    'Accept-Charset': 'utf-8', 'X-Requested-With': 'XMLHttpRequest',
  };
}

async function post(ctx, endpoint, payload, { encrypted = false, auth, id, hasPassword = false, isShareRequest = true } = {}) {
  const plain = JSON.stringify(payload);
  const hasCredentials = Boolean(auth);
  const headers = auth ? signedHeaders(auth, plain, ctx.now()) : id ? anonymousHeaders(id) : {
    'User-Agent': userAgent, Accept: 'application/json, text/plain, */*',
    'Content-Type': 'application/json', 'Accept-Encoding': 'identity',
  };
  const response = await ctx.http.request({
    url: outlinkBase + endpoint, method: 'POST', headers, body: encrypted ? encrypt(plain) : plain,
    signal: ctx.signal,
  });
  const value = parseResponseSafe(response.body, encrypted);
  const httpOk = response.status >= 200 && response.status < 300;
  if (value) {
    if (!httpOk) {
      const mapped = classifyYidongError(value, { hasPassword, hasCredentials, isShareRequest });
      throw new PanError(mapped ?? classifyHttpFallback(response.status, { isShareRequest, hasCredentials }));
    }
    return value;
  }
  const httpCode = classifyHttpFallback(response.status, { isShareRequest, hasCredentials });
  if (httpCode) throw new PanError(httpCode);
  throw new PanError('UPSTREAM_FORMAT');
}

function listArray(data, key) {
  const value = data[key];
  if (value == null) return [];
  if (Array.isArray(value)) return value;
  requireValue(object(value) && Object.hasOwn(value, 'item') && (value.item == null || Array.isArray(value.item)), 'UPSTREAM_FORMAT');
  return value.item ?? [];
}

function itemID(value) {
  const id = text(value);
  requireValue(id.length > 0, 'UPSTREAM_FORMAT');
  return id;
}

function fileItem(raw) {
  requireValue(object(raw) && typeof raw.coName === 'string' && raw.coName.length > 0, 'UPSTREAM_FORMAT');
  const coID = itemID(raw.coID ?? raw.coId);
  const type = text(raw.coType);
  requireValue(type.length > 0, 'UPSTREAM_FORMAT');
  const contentId = raw.contentId ?? raw.contentID;
  return { ...raw, coID, ...(contentId == null ? {} : { contentId: itemID(contentId) }) };
}

async function* directoryPages(ctx, share, parentId) {
  const directories = new Set(), files = new Set();
  for (let page = 1; ; page += 1) {
    const value = await post(ctx, 'getOutLinkInfoV6', {
      getOutLinkInfoReq: {
        account: '', linkID: share.id, passwd: share.password, caSrt: 0, coSrt: 0, srtDr: 1,
        bNum: page, pCaID: parentId, eNum: pageSize,
      },
      commonAccountInfo: { account: '', accountType: 1 },
    }, { encrypted: true, id: share.id, hasPassword: Boolean(share.password), isShareRequest: true });
    assertResult(value, { hasPassword: Boolean(share.password), hasCredentials: false, isShareRequest: true });
    const data = value.data;
    requireValue(object(data) && (Object.hasOwn(data, 'caLst') || Object.hasOwn(data, 'coLst')), 'UPSTREAM_FORMAT');
    const ca = listArray(data, 'caLst'), co = listArray(data, 'coLst');
    const nextDirectories = [], nextFiles = [];
    for (const raw of ca) {
      requireValue(object(raw) && typeof raw.caName === 'string' && raw.caName.length > 0, 'UPSTREAM_FORMAT');
      const id = itemID(raw.path);
      if (directories.has(id)) continue;
      directories.add(id);
      nextDirectories.push({ id, name: raw.caName });
    }
    for (const raw of co) {
      const item = fileItem(raw);
      if (files.has(item.coID)) continue;
      files.add(item.coID);
      nextFiles.push(item);
    }
    const hasNext = (ca.length >= pageSize || co.length >= pageSize) && (nextDirectories.length + nextFiles.length > 0);
    yield { directories: nextDirectories, files: nextFiles };
    if (!hasNext) return;
  }
}

async function list({ share: input }, ctx) {
  const share = parseShare(input);
  const files = await traverseDirectoriesConcurrent(ctx, [{ id: 'root', path: '' }], async (directory, layerSignal) => {
    const dirCtx = { ...ctx, signal: layerSignal };
    const directories = [];
    const foundFiles = [];
    for await (const page of directoryPages(dirCtx, share, directory.id)) {
      for (const child of page.directories) {
        directories.push({ id: child.id, path: `${directory.path}/${child.name}` });
      }
      for (const item of page.files) {
        if (text(item.coType) !== '3' || !videoName.test(item.coName.trim())) continue;
        const path = `${directory.path}/${item.coName}`, size = fileSize(item.coSize);
        foundFiles.push({
          ...videoMetadata(item),
          name: item.coName, rawName: item.coName, path,
          playId: encodePlayId({ coID: item.coID, shareId: share.id, contentId: String(item.contentId ?? ''), password: share.password, name: item.coName }),
          ...(size === undefined ? {} : { size }),
        });
      }
    }
    return { directories, files: foundFiles };
  }, { concurrency: 4 });
  return { share, files };
}

function encodePlayId({ coID, shareId, contentId, password, name }) {
  return `${Buffer.from(JSON.stringify({ o: coID, s: shareId, c: contentId, p: password, n: name }), 'utf8').toString('base64url')}***${name}`;
}
function parsePlayId(id) {
  const marker = id.indexOf('***');
  requireValue(marker > 0, 'INVALID_REQUEST');
  const prefix = id.slice(0, marker), tail = id.slice(marker + 3);
  requireValue(/^[A-Za-z0-9_-]+$/.test(prefix), 'INVALID_REQUEST');
  let value;
  try { value = JSON.parse(Buffer.from(prefix, 'base64url').toString('utf8')); } catch { throw new PanError('INVALID_REQUEST'); }
  requireValue(object(value) && typeof value.o === 'string' && value.o && typeof value.s === 'string' && shareID.test(value.s) &&
    typeof value.c === 'string' && typeof value.p === 'string' && (value.c || value.o) && typeof value.n === 'string' && value.n && tail === value.n,
  'INVALID_REQUEST');
  return { coID: value.o, shareId: value.s, contentId: value.c, password: value.p, name: value.n };
}

async function currentAuthorization(ctx) {
  const credentials = ctx.credentials;
  authorizationParts(credentials.authorization);
  const refreshedAt = credentials.refreshedAt, now = ctx.now();
  if (!Number.isFinite(refreshedAt) || refreshedAt <= 0 || refreshedAt > now || now - refreshedAt >= refreshPeriod) {
    try {
      const refreshed = await ctx.refresh();
      return authorizationParts(refreshed.authorization);
    } catch (error) {
      if (['AUTH_FAILED', 'AUTH_REQUIRED', 'CHALLENGE_REQUIRED', 'NOT_CONFIGURED', 'STALE_ACCOUNT', 'CANCELLED', 'CLOSED'].includes(error?.code)) throw error;
      return authorizationParts(ctx.credentials.authorization);
    }
  }
  return authorizationParts(credentials.authorization);
}

function downloadURL(value) {
  const data = object(value.data) ? value.data : value;
  for (const key of ['redrUrl', 'redrUrlNew', 'downloadUrl', 'url', 'dlUrl']) {
    if (typeof data[key] === 'string' && data[key].trim().startsWith('http')) return httpAddress(data[key], undefined).href;
  }
  return '';
}

async function play({ id }, ctx) {
  const file = parsePlayId(id);
  const streamingWork = async () => {
    if (file.coID) {
      const value = await post(ctx, 'getContentInfoFromOutLink', {
      getContentInfoFromOutLinkReq: { contentId: file.coID, linkID: file.shareId, account: '' },
      commonAccountInfo: { account: '', accountType: 1 },
      }, { hasPassword: Boolean(file.password), isShareRequest: true });
      assertResult(value, { hasPassword: Boolean(file.password), hasCredentials: false, isShareRequest: true });
      const info = value.data?.contentInfo;
      requireValue(object(info), 'UPSTREAM_FORMAT');
      return httpAddress(text(info.presentURL).trim() || text(info.presentUrl).trim(), undefined).href;
    }
    return '';
  };
  const streamUrl = await streamingWork();
  let auth;
  try { auth = await currentAuthorization(ctx); }
  catch (error) {
    if (error?.code !== 'NOT_CONFIGURED' || !streamUrl) throw error;
    return { parse: 0, url: streamUrl, header: {}, headers: {} };
  }
  const request = async useCoID => post(ctx, 'dlFromOutLinkV3', {
    ...(useCoID && file.coID ? {
      dlFromOutLinkReqV3: { account: auth.account, linkID: file.shareId, coIDLst: { item: [file.coID] } },
    } : {
      dlFromOutLinkReq: { contentId: file.contentId, linkID: file.shareId, account: auth.account },
    }),
    commonAccountInfo: { account: auth.account, accountType: 1 },
  }, { encrypted: true, auth, hasPassword: Boolean(file.password), isShareRequest: true });
  let value = await request(Boolean(file.coID));
  let url = downloadURL(value);
  if (!url && resultCode(value) === '9530' && file.coID && file.contentId) {
    value = await request(false);
    url = downloadURL(value);
  }
  if (!url) {
    assertResult(value, { hasPassword: Boolean(file.password), hasCredentials: true, isShareRequest: true });
    throw new PanError('UPSTREAM_FORMAT');
  }
  if (resultCode(value) !== '9530') {
    assertResult(value, { hasPassword: Boolean(file.password), hasCredentials: true, isShareRequest: true });
  }
  return { parse: 0, url: streamUrl && streamUrl !== url ? ['原画', url, '流式', streamUrl] : url,
    header: {}, headers: {} };
}

function escapeXML(value) {
  return value.replace(/[&<>"']/g, char => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&apos;' })[char]);
}

function unescapeXML(value) {
  return value.replace(/^<!\[CDATA\[([\s\S]*?)\]\]>$/, '$1')
    .replace(/&(?:amp|lt|gt|quot|apos|#(\d+)|#x([0-9a-fA-F]+));/g, (raw, dec, hex) =>
      dec ? String.fromCodePoint(Number(dec)) : hex ? String.fromCodePoint(parseInt(hex, 16))
        : ({ '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&apos;': "'" })[raw]);
}

function refreshToken(body) {
  const xml = decodeUTF8(body).trim();
  const code = /<return\s*>([\s\S]*?)<\/return>/.exec(xml)?.[1]?.trim() ?? '';
  const desc = unescapeXML(/<desc\s*>([\s\S]*?)<\/desc>/.exec(xml)?.[1]?.trim() ?? '').trim();
  requireValue(/^-?\d+$/.test(code), 'UPSTREAM_FORMAT');
  if (code !== '0') {
    if (challengeMessagePattern.test(desc)) throw new PanError('CHALLENGE_REQUIRED');
    if (rateLimitMessagePattern.test(desc)) throw new PanError('RATE_LIMITED');
    const authFailure = code === '1' ||
      /登录|认证|授权|鉴权|token|authorization|unauthoriz|expired|失效|过期|无效/i.test(desc);
    throw new PanError(authFailure ? 'AUTH_FAILED' : 'UPSTREAM_ERROR');
  }
  const rawToken = /<token\s*>([\s\S]*?)<\/token>/.exec(xml)?.[1]?.trim() ?? '';
  const token = unescapeXML(rawToken).trim();
  requireValue(token, 'UPSTREAM_FORMAT');
  return token;
}

async function refresh(_, ctx) {
  const auth = authorizationParts(ctx.credentials.authorization);
  const response = await ctx.http.request({
    url: refreshURL, method: 'POST', signal: ctx.signal,
    headers: { 'Content-Type': 'application/xml', Accept: 'application/xml', 'User-Agent': userAgent },
    body: `<root><token>${escapeXML(auth.token)}</token><account>${escapeXML(auth.account)}</account><clienttype>656</clienttype></root>`,
  });
  active(ctx);
  const httpCode = classifyHttpFallback(response.status, { isShareRequest: false, hasCredentials: true });
  if (httpCode) throw new PanError(httpCode);
  const token = refreshToken(response.body);
  await ctx.updateCredentials({
    authorization: Buffer.from(`${auth.prefix}:${auth.account}:${token}`).toString('base64'), refreshedAt: ctx.now(),
  });
  return { refreshed: true };
}

export const yidong = {
  id: 'yidong', credentialFields: { authorization: 'string', refreshedAt: 'number' },
  list, play, refresh,
};
