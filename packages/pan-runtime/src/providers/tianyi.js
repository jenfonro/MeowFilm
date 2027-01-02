import { constants, publicEncrypt } from 'node:crypto';
import { PanError, isAccountAuthError, requireValue } from '../errors.js';
import { CookieJar, mergeCookie } from '@meowfilm/runtime-bridge/cookies';
import {
  VIDEO_FILE_PATTERN as video, active, requireRecord as record, httpAddress as url,
  joinPath, fileSize, followRedirects, videoMetadata,
  decodeBodyTextSafe, parseJsonBodySafe, classifyHttpFallback, traverseDirectoriesConcurrent,
} from './shared.js';
import { object, parseJSON, text } from '../values.js';

const cloud = 'https://cloud.189.cn';
const authOrigin = 'https://open.e.189.cn';
const ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/144.0.0.0 Safari/537.36';
const pageSize = 200;
const authFailureCodes = new Set(['-2', '-10101', '-10102', '-10103', '-10104', '10002', '10003']);
const sessionExpiredPattern = /invalidsessionkey|usersessionbo is null|session expired|session失效|会话失效|未登录|登录(?:态)?已?(?:过期|失效)/i;
const challengePattern = /captcha|验证码|validatecode|challenge|安全验证/i;
const rateLimitPattern = /toomanyrequests|频繁|限流|too\s*many|rate\s*limit/i;
const shareExpiredCodePattern = /^(?:ShareExpired|ShareCancel|ShareAuditNotPass)$/i;
const shareExpiredMsgPattern = /shareexpired|sharecancel|shareauditnotpass|已取消|已过期|已失效|分享取消|分享过期|审核未通过|违规/i;
const shareNotFoundCodePattern = /^(?:ShareNotFound|FileNotFound)$/i;
const shareNotFoundMsgPattern = /sharenotfound|filenotfound|不存在|已删除/i;
const permissionDeniedCodePattern = /^(?:ShareAuditWaiting|ShareNoPermission)$/i;
const permissionDeniedMsgPattern = /shareauditwaiting|sharenopermission|审核中|无权限|没有权限|禁止访问|无权访问/i;
const sharePasswordInvalidPattern = /invalidaccesscode|(?:提取码|访问码|密码)(?:错误|不正确|无效)/i;
const sharePasswordRequiredPattern = /needaccesscode|需要(?:提取码|访问码)|请输入(?:提取码|访问码)/i;


function identity(value) {
  const result = text(value).trim();
  requireValue(result, 'UPSTREAM_FORMAT');
  return result;
}

function flag(value) {
  if (typeof value === 'number') return Math.trunc(value) !== 0;
  return value === true || ['1', 'true', 'yes'].includes(text(value).trim().toLowerCase());
}

function clientType(value) {
  if (typeof value === 'number') return String(Math.trunc(value));
  const raw = text(value).trim();
  return /^[+-]?\d+$/.test(raw) ? BigInt(raw).toString() : '10020';
}

function resultOK(value) {
  return ['0', '00', '0000'].includes(text(value).trim());
}

function canLogin(credentials) {
  return typeof credentials.username === 'string' && credentials.username.trim().length > 0
    && typeof credentials.password === 'string' && credentials.password.trim().length > 0;
}

async function confirmCookie(ctx) {
  const original = ctx.credentials.cookie;
  requireValue(typeof original === 'string' && original.trim(), 'NOT_CONFIGURED');
  const jar = new CookieJar();
  jar.set(`${cloud}/`, original.split(';').map(value => `${value.trim()}; Path=/`));
  try {
    const target = new URL('/api/portal/loginUrl.action', cloud);
    target.search = new URLSearchParams({ redirectURL: `${cloud}/main.action` }).toString();
    const response = await loginRequest(ctx, jar, target.href, {
      authentication: true, headers: { Referer: `${cloud}/`, Accept: 'text/html,application/xhtml+xml' },
    });
    const terminal = url(response.url);
    if (terminal.origin === authOrigin && terminal.pathname === '/api/logbox/separate/web/index.html') {
      throw new PanError('AUTH_FAILED');
    }
    requireValue(terminal.origin === cloud && /^\/web\/main\/?$/.test(terminal.pathname), 'UPSTREAM_FORMAT');
    const cookie = jar.header(`${cloud}/`);
    if (cookie && cookie !== original) await ctx.updateCredentials({ cookie });
    return { refreshed: true };
  } finally {
    jar.clear();
  }
}

function shareInput(share) {
  requireValue(share && typeof share.url === 'string');
  requireValue(share.password === undefined || typeof share.password === 'string');
  const parsed = url(share.url, undefined, 'INVALID_REQUEST');
  requireValue(['cloud.189.cn', 'h5.cloud.189.cn'].includes(parsed.hostname));
  const path = parsed.hostname === 'cloud.189.cn' && /^\/t\/([A-Za-z0-9]+)\/?$/.exec(parsed.pathname);
  const query = parsed.hash.indexOf('?');
  const fragment = new URLSearchParams(query === -1 ? '' : parsed.hash.slice(query + 1));
  const shareId = path?.[1] || parsed.searchParams.get('shareCode') || fragment.get('shareCode');
  requireValue(shareId && /^[A-Za-z0-9]+$/.test(shareId));
  return {
    id: shareId, url: `${cloud}/t/${shareId}`,
    password: share.password ?? parsed.searchParams.get('accessCode') ?? fragment.get('accessCode') ?? '',
  };
}

async function ensureCookie(ctx) {
  if (typeof ctx.credentials.cookie === 'string' && ctx.credentials.cookie.trim()) return ctx.credentials.cookie;
  requireValue(canLogin(ctx.credentials), 'NOT_CONFIGURED');
  await ctx.refresh();
  requireValue(typeof ctx.credentials.cookie === 'string' && ctx.credentials.cookie.trim(), 'AUTH_REQUIRED');
  return ctx.credentials.cookie;
}

function classifyTianyiError({ status, errorCode, message, isShareRequest = false, hasPassword = false, hasCredentials = false }) {
  if (/^InvalidAccessCode$/i.test(errorCode) || sharePasswordInvalidPattern.test(message)) {
    return 'SHARE_PASSWORD_INVALID';
  }
  if (/^NeedAccessCode$/i.test(errorCode) || sharePasswordRequiredPattern.test(message)) {
    return 'SHARE_PASSWORD_REQUIRED';
  }
  if (isShareRequest && /accesscode|访问码|提取码/i.test(message)) {
    return hasPassword ? 'SHARE_PASSWORD_INVALID' : 'SHARE_PASSWORD_REQUIRED';
  }
  if (status === 401 || /^InvalidSessionKey$/i.test(errorCode) || sessionExpiredPattern.test(message)) {
    return hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  }
  if (challengePattern.test(message)) return 'CHALLENGE_REQUIRED';
  if (status === 429 || /^TooManyRequests$/i.test(errorCode) || rateLimitPattern.test(message)) {
    return 'RATE_LIMITED';
  }
  if (shareExpiredCodePattern.test(errorCode) || shareExpiredMsgPattern.test(message)) {
    return 'SHARE_EXPIRED';
  }
  if (shareNotFoundCodePattern.test(errorCode) || shareNotFoundMsgPattern.test(message)) {
    return isShareRequest ? 'SHARE_NOT_FOUND' : 'NOT_FOUND';
  }
  if (permissionDeniedCodePattern.test(errorCode) || permissionDeniedMsgPattern.test(message)) {
    return 'PERMISSION_DENIED';
  }
  return null;
}

async function api(ctx, path, query, { mode, referer = `${cloud}/`, isShareRequest = true, hasPassword = false } = {}) {
  const target = new URL(path, cloud);
  target.search = new URLSearchParams(query).toString();
  const sendApiRequest = async cookie => {
    active(ctx);
    const response = await ctx.http.request({
      url: target.href, method: 'GET', signal: ctx.signal,
      headers: { 'User-Agent': ua, Accept: 'application/json;charset=UTF-8', 'Accept-Encoding': 'identity', Referer: referer, Cookie: cookie },
    });
    active(ctx);
    const httpOK = response.status >= 200 && response.status < 300;
    const rawText = decodeBodyTextSafe(response);
    const parsed = parseJsonBodySafe(rawText);
    const value = object(parsed) ? parsed : null;
    const code = value ? (value.res_code ?? (mode ? value.resCode : undefined)) : undefined;
    const errorCode = value ? text(value.errorCode ?? code).trim() : '';
    const success = httpOK && value !== null && text(code).trim() === '0';
    const failed = !success;
    const messageParts = value
      ? [value.errorCode, value.res_code, mode ? value.resCode : undefined, value.errorMsg, value.res_message, mode ? value.resMessage : undefined, value.msg]
        .map(text).filter(Boolean)
      : [];
    const message = failed ? (messageParts.length ? messageParts.join(' ') : rawText) : '';
    return { response, value, rawText, httpOK, code, errorCode, success, failed, message };
  };
  const usedCookie = await ensureCookie(ctx);
  let result = await sendApiRequest(usedCookie);
  if (result.failed && isAccountAuthError(classifyTianyiError({
    status: result.response.status,
    errorCode: result.errorCode,
    message: result.message,
    isShareRequest,
    hasPassword,
    hasCredentials: true,
  })) && canLogin(ctx.credentials)) {
    const cookie = ctx.credentials.cookie !== usedCookie ? ctx.credentials.cookie : (await ctx.refresh(), ctx.credentials.cookie);
    result = await sendApiRequest(cookie);
  }
  {
    const { response, value, rawText, httpOK, code, errorCode, success, failed, message } = result;
    if (failed) {
      if (mode && (!httpOK || !value) && /filetoolarge|file too large/i.test(rawText)) {
        return { tooLarge: true };
      }
      const mapped = classifyTianyiError({
        status: response.status, errorCode, message, isShareRequest, hasPassword, hasCredentials: true,
      });
      if (mapped) throw new PanError(mapped);
      const httpCode = classifyHttpFallback(response.status, { isShareRequest, hasCredentials: true });
      if (httpCode) throw new PanError(httpCode);
      if (!value || code === undefined) throw new PanError('UPSTREAM_FORMAT');
      throw new PanError('UPSTREAM_ERROR');
    }
    const cookies = response.headers['set-cookie'] || [];
    if (cookies.length) {
      await ctx.updateCredentials(current => {
        const next = mergeCookie(current.cookie || '', cookies);
        return next && next !== (current.cookie || '') ? { cookie: next } : null;
      });
    }
    return { value };
  }
}

function loginRequest(ctx, jar, value, options = {}) {
  return followRedirects(ctx, url(value).href, {
    method: options.method ?? 'GET',
    form: options.form,
    jar,
    persistentHeaders: { 'User-Agent': ua, 'Accept-Encoding': 'identity' },
    headers: options.headers ?? {},
    validateStatus: response => {
      const httpCode = classifyHttpFallback(response.status, {
        isShareRequest: false,
        hasCredentials: Boolean(options.authentication),
      });
      if (httpCode) throw new PanError(httpCode);
    },
  });
}

function loginJSON(response, { authentication = false } = {}) {
  const value = record(parseJSON(response.body));
  const code = text(value.result).trim();
  requireValue(/^-?\d+$/.test(code), 'UPSTREAM_FORMAT');
  if (!resultOK(code)) {
    const message = text(value.msg);
    if (/captcha|验证码|validatecode|challenge|短信|otp/i.test(message)) throw new PanError('CHALLENGE_REQUIRED');
    if (rateLimitPattern.test(message)) throw new PanError('RATE_LIMITED');
    if (authentication && !/繁忙|维护|系统异常|系统错误|稍后再试|busy|maintenance|temporarily/i.test(message) &&
        (authFailureCodes.has(code) ||
          /密码|用户名|账号|帐号|不存在|冻结|禁用|锁定|登录失败|认证失败|password|username|account|credential|invalid|incorrect|locked|frozen/i.test(message))) {
      throw new PanError('AUTH_FAILED');
    }
    throw new PanError('UPSTREAM_ERROR');
  }
  return value;
}

function encrypt(publicKey, value) {
  try {
    const key = publicKey.includes('BEGIN PUBLIC KEY') ? publicKey : `-----BEGIN PUBLIC KEY-----\n${publicKey}\n-----END PUBLIC KEY-----`;
    return publicEncrypt({ key, padding: constants.RSA_PKCS1_PADDING }, Buffer.from(value, 'utf8')).toString('hex').toUpperCase();
  } catch {
    throw new PanError('UPSTREAM_FORMAT');
  }
}

async function mediaURL(ctx, value) {
  const response = await followRedirects(ctx, url(value).href, {
    method: 'GET',
    responseMode: 'headers',
    persistentHeaders: { 'User-Agent': ua, Range: 'bytes=0-0', 'Accept-Encoding': 'identity' },
  });
  return response.url;
}

function encodePlayId({ fileId, shareCode, shareId, accessCode, name }) {
  return `${Buffer.from(JSON.stringify({ f: fileId, c: shareCode, s: shareId, a: accessCode, n: name }), 'utf8').toString('base64url')}***${name}`;
}
function decodePlayId(id) {
  const marker = id.indexOf('***');
  requireValue(marker > 0, 'INVALID_REQUEST');
  const prefix = id.slice(0, marker), tail = id.slice(marker + 3);
  requireValue(/^[A-Za-z0-9_-]+$/.test(prefix), 'INVALID_REQUEST');
  let value;
  try { value = JSON.parse(Buffer.from(prefix, 'base64url').toString('utf8')); } catch { throw new PanError('INVALID_REQUEST'); }
  requireValue(value !== null && typeof value === 'object' && !Array.isArray(value) && typeof value.f === 'string' && value.f && typeof value.c === 'string' && value.c &&
    typeof value.s === 'string' && value.s && typeof value.a === 'string' && typeof value.n === 'string' && value.n && tail === value.n,
  'INVALID_REQUEST');
  return { fileId: value.f, shareCode: value.c, shareId: value.s, accessCode: value.a, name: value.n };
}

export const tianyi = {
  id: 'tianyi',
  credentialFields: { cookie: 'string', username: 'string', password: 'string' },

  async refresh({}, ctx) {
    const hasCookie = typeof ctx.credentials.cookie === 'string' && ctx.credentials.cookie.trim().length > 0;
    if (hasCookie) {
      try {
        return await confirmCookie(ctx);
      } catch (error) {
        if (!isAccountAuthError(error?.code) || !canLogin(ctx.credentials)) throw error;
      }
    } else if (!canLogin(ctx.credentials)) {
      throw new PanError('NOT_CONFIGURED');
    }
    const { username, password } = ctx.credentials;
    const jar = new CookieJar();
    try {
      const encryption = loginJSON(await loginRequest(ctx, jar,
        `${authOrigin}/api/logbox/config/encryptConf.do?${new URLSearchParams({ appId: '8025431004', timeStamp: String(ctx.now()) })}`,
        { headers: { Referer: authOrigin, Accept: 'application/json, text/plain, */*' } }));
      const config = record(encryption.data);
      const publicKey = identity(config.pubKey);
      const loginURL = `${cloud}/api/portal/loginUrl.action?${new URLSearchParams({ redirectURL: `${cloud}/main.action` })}`;
      const login = await loginRequest(ctx, jar, loginURL, { headers: { Referer: `${cloud}/` } });
      const contextURL = url(login.url);
      const lt = contextURL.searchParams.get('lt')?.trim();
      const reqId = contextURL.searchParams.get('reqId')?.trim();
      const appId = contextURL.searchParams.get('appId')?.trim() || 'cloud';
      requireValue(lt && reqId, 'UPSTREAM_FORMAT');
      const headers = { Lt: lt, Reqid: reqId, Referer: authOrigin };
      const application = loginJSON(await loginRequest(ctx, jar, `${authOrigin}/api/logbox/oauth2/appConf.do`, {
        method: 'POST', headers, form: { version: '2.0', appKey: appId },
      }));
      const app = record(application.data);
      const returnUrl = identity(app.returnUrl);
      const paramId = identity(app.paramId);
      const prefix = text(config.pre).trim() || '{RSA}';
      const submit = loginJSON(await loginRequest(ctx, jar, `${authOrigin}/api/logbox/oauth2/loginSubmit.do`, {
        method: 'POST', headers, authentication: true, form: {
          appKey: appId, version: 'v2.0', apToken: '', accountType: text(app.accountType).trim() || '01',
          userName: prefix + encrypt(publicKey, username.trim()), password: prefix + encrypt(publicKey, password),
          validateCode: '', captchaToken: '', returnUrl, mailSuffix: text(app.mailSuffix).trim() || '@189.cn',
          paramId, dynamicCheck: 'FALSE', clientType: clientType(app.clientType), cb_SaveName: '3',
          isOauth2: flag(app.isOauth2) ? 'true' : 'false', state: '',
        },
      }), { authentication: true });
      await loginRequest(ctx, jar, identity(submit.toUrl));
      const cookie = jar.header(`${cloud}/`);
      requireValue(cookie, 'UPSTREAM_FORMAT');
      await ctx.updateCredentials({ cookie });
      return { refreshed: true };
    } finally {
      jar.clear();
    }
  },

  async list({ share }, ctx) {
    const parsed = shareInput(share);
    const accessCode = parsed.password.trim();
    let shareId;
    if (accessCode) {
      const checked = await api(ctx, '/api/open/share/checkAccessCode.action', {
        key: 'noCache', shareCode: parsed.id, accessCode,
      }, { referer: `${cloud}/web/share?code=${parsed.id}`, isShareRequest: true, hasPassword: true });
      shareId = identity(checked.value.shareId);
    }
    const { value: info } = await api(ctx, '/api/open/share/getShareInfoByCodeV2.action', {
      key: 'noCache', shareCode: parsed.id, ...(accessCode ? { accessCode } : {}),
    }, { referer: parsed.url, isShareRequest: true, hasPassword: Boolean(accessCode) });
    if (flag(info.needAccessCode) && !accessCode) throw new PanError('SHARE_PASSWORD_REQUIRED');
    if (!shareId) {
      shareId = text(info.shareId).trim();
      requireValue(shareId, accessCode ? 'UPSTREAM_FORMAT' : 'SHARE_PASSWORD_REQUIRED');
    }
    const rootId = text(info.fileId).trim() || '0';
    const rootName = info.fileName;
    requireValue(rootName === undefined || typeof rootName === 'string', 'UPSTREAM_FORMAT');
    const buildFile = (item, parent) => {
      const fileId = identity(item.id);
      requireValue(typeof item.name === 'string' && item.name.length > 0, 'UPSTREAM_FORMAT');
      if (!video.test(item.name.trim())) return null;
      const path = joinPath(parent, item.name);
      return {
        key: fileId,
        entry: {
          ...videoMetadata(item),
          name: item.name, rawName: item.name, path,
          playId: encodePlayId({ fileId, shareCode: parsed.id, shareId, accessCode: parsed.password, name: item.name }),
          ...(item.size === undefined ? {} : { size: fileSize(item.size) }),
        },
      };
    };
    if (info.isFolder === false || info.isFolder === 0 || info.isFolder === '0' || info.isFolder === 'false') {
      identity(info.fileId);
      const single = buildFile({ ...info, id: rootId, name: rootName, size: info.size }, '/');
      return { share: parsed, files: single ? [single.entry] : [] };
    }
    const first = await api(ctx, '/api/open/share/listShareDir.action', {
      key: 'noCache', noCache: String(ctx.now()), shareId, fileId: rootId, shareDirFileId: rootId,
      isFolder: 'true', iconOption: '5', shareMode: text(info.shareMode).trim() || '3',
      pageNum: '1', pageSize: String(pageSize), orderBy: 'lastOpTime', descending: 'true',
      ...(accessCode ? { accessCode } : {}),
    }, { isShareRequest: true, hasPassword: Boolean(accessCode) });
    const firstAO = record(first.value.fileListAO);
    const firstPlain = firstAO.fileList;
    const firstFolders = firstAO.folderList;
    requireValue(Array.isArray(firstPlain) || Array.isArray(firstFolders), 'UPSTREAM_FORMAT');
    requireValue((firstPlain == null || Array.isArray(firstPlain)) &&
      (firstFolders == null || Array.isArray(firstFolders)), 'UPSTREAM_FORMAT');
    const rootFolders = [
      ...(firstFolders ?? []).map(item => ({ item: record(item), directory: true })),
      ...(firstPlain ?? []).map(item => {
        record(item);
        const folder = item.isFolder ?? item.isfolder;
        return { item, directory: folder === true || ['1', 'true'].includes(text(folder).trim()) };
      }),
    ].filter(entry => entry.directory);
    const rootFiles = (firstPlain ?? []).filter(item => {
      record(item);
      const folder = item.isFolder ?? item.isfolder;
      return !(folder === true || ['1', 'true'].includes(text(folder).trim()));
    });
    const unwrapped = rootFiles.length === 0 && rootFolders.length === 1;
    const startId = unwrapped ? identity(rootFolders[0].item.id) : rootId;
    let rootEmpty = false;
    const files = await traverseDirectoriesConcurrent(ctx, [{
      id: startId,
      path: unwrapped ? '/' : rootName ? joinPath('/', rootName) : '/',
      isRoot: true,
    }], async (current, layerSignal) => {
      const dirCtx = { ...ctx, signal: layerSignal };
      const seen = new Set();
      const directories = [];
      const foundFiles = [];
      let total;
      for (let page = 1; ; page++) {
        const { value } = page === 1 && current.id === rootId && !unwrapped ? first : await api(dirCtx, '/api/open/share/listShareDir.action', {
          key: 'noCache', noCache: String(ctx.now()), shareId, fileId: current.id, shareDirFileId: current.id,
          isFolder: 'true', iconOption: '5', shareMode: text(info.shareMode).trim() || '3',
          pageNum: String(page), pageSize: String(pageSize), orderBy: 'lastOpTime', descending: 'true',
          ...(accessCode ? { accessCode } : {}),
        }, { isShareRequest: true, hasPassword: Boolean(accessCode) });
        const list = record(value.fileListAO);
        const plain = list.fileList;
        const folders = list.folderList;
        requireValue(Array.isArray(plain) || Array.isArray(folders), 'UPSTREAM_FORMAT');
        requireValue((plain == null || Array.isArray(plain)) && (folders == null || Array.isArray(folders)), 'UPSTREAM_FORMAT');
        const items = [
          ...(folders ?? []).map(item => ({ item: record(item), directory: true })),
          ...(plain ?? []).map(item => {
            record(item);
            const folder = item.isFolder ?? item.isfolder;
            return { item, directory: folder === true || ['1', 'true'].includes(text(folder).trim()) };
          }),
        ];
        let added = 0;
        for (const entry of items) {
          const item = entry.item;
          const fileId = identity(item.id);
          requireValue(typeof item.name === 'string' && item.name.length > 0, 'UPSTREAM_FORMAT');
          if (seen.has(fileId)) continue;
          seen.add(fileId);
          added++;
          if (entry.directory) {
            directories.push({ id: fileId, path: joinPath(current.path, item.name), isRoot: false });
          } else {
            const built = buildFile(item, current.path);
            if (built) foundFiles.push(built);
          }
        }
        const count = list.count ?? list.Count;
        if (count !== undefined) {
          requireValue(/^\d+$/.test(text(count)), 'UPSTREAM_FORMAT');
          const declared = BigInt(text(count));
          if (declared > 0n && (total === undefined || declared > total)) total = declared;
        }
        const more = total === undefined ? items.length >= pageSize : total > BigInt(seen.size);
        if (more && total !== undefined && !added) break;
        if (!more) break;
      }
      if (current.isRoot) rootEmpty = seen.size === 0;
      return { directories, files: foundFiles };
    }, { concurrency: 4, fileKey: item => item.key });
    if (rootEmpty && info.isFolder == null && rootName && info.fileId !== undefined) {
      const single = buildFile({ id: rootId, name: rootName, size: info.size }, '/');
      if (single) files.push(single.entry);
    }
    return { share: parsed, files };
  },

  async play({ id }, ctx) {
    const { fileId, shareCode, shareId, accessCode } = decodePlayId(id);
    for (const dt of ['1', '3']) {
      const { value, tooLarge } = await api(ctx, '/api/portal/getNewVlcVideoPlayUrl.action', {
        shareId, fileId, dt, type: '4', ...(accessCode ? { accessCode } : {}),
      }, { mode: 'streaming', isShareRequest: true, hasPassword: Boolean(accessCode) });
      if (tooLarge) continue;
      const link = text(value.fileDownloadUrl).trim() || text(value.normal?.url).trim();
      requireValue(typeof link === 'string' && link.length > 0, 'UPSTREAM_FORMAT');
      const headers = { 'User-Agent': ua };
      return { parse: 0, url: await mediaURL(ctx, link), header: headers, headers };
    }
    throw new PanError('UPSTREAM_ERROR');
  },
};
