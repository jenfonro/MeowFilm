import { constants, publicEncrypt } from 'node:crypto';
import { PanError, requireValue } from '../errors.js';
import { CookieJar, mergeCookie } from '@meowfilm/runtime-bridge/cookies';
import { VIDEO_FILE_PATTERN as video, active, requireRecord as record, httpAddress as url, joinPath, fileSize, followRedirects, videoMetadata } from './shared.js';
import { parseJSON, text } from '../values.js';

const cloud = 'https://cloud.189.cn';
const authOrigin = 'https://open.e.189.cn';
const ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/144.0.0.0 Safari/537.36';
const pageSize = 200;
const authFailureCodes = new Set(['-2', '-10101', '-10102', '-10103', '-10104', '10002', '10003']);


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
      throw new PanError('AUTH_REQUIRED');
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

async function api(ctx, path, query, { mode, referer = `${cloud}/` } = {}) {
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
    let value, parseError;
    try { value = record(parseJSON(response.body)); }
    catch (error) {
      if (httpOK && mode !== 'streaming') throw error;
      parseError = error;
    }
    const code = value?.res_code ?? (mode ? value?.resCode : undefined);
    const success = text(code).trim() === '0';
    const failed = !httpOK || parseError || !success;
    const message = failed
      ? (!httpOK || parseError || mode === 'streaming' ? response.body.toString('utf8')
        : [code, value.res_message, ...(mode ? [value.resMessage] : [])].map(text).join(' '))
      : '';
    return { response, value, parseError, httpOK, code, success, failed, message };
  };
  const usedCookie = await ensureCookie(ctx);
  let result = await sendApiRequest(usedCookie);
  if (result.failed && (result.response.status === 401 || /invalidsessionkey|usersessionbo is null|session expired|session失效|会话失效/i.test(result.message)) && canLogin(ctx.credentials)) {
    const cookie = ctx.credentials.cookie !== usedCookie ? ctx.credentials.cookie : (await ctx.refresh(), ctx.credentials.cookie);
    result = await sendApiRequest(cookie);
  }
  {
    const { response, value, parseError, httpOK, code, success, failed, message } = result;
    if (failed && (response.status === 401 || /invalidsessionkey|usersessionbo is null|session expired|session失效|会话失效/i.test(message))) {
      throw new PanError('AUTH_REQUIRED');
    }
    if (failed && /captcha|验证码|validatecode|challenge/i.test(message)) {
      throw new PanError('CHALLENGE_REQUIRED');
    }
    if (mode && (!httpOK || parseError) && /filetoolarge|file too large/i.test(message)) {
      return { tooLarge: true };
    }
    requireValue(httpOK, 'UPSTREAM_HTTP');
    if (parseError) throw parseError;
    requireValue(code !== undefined, 'UPSTREAM_FORMAT');
    if (!success) {
      if (/accesscode|访问码|提取码|密码/i.test(message)) throw new PanError('INVALID_REQUEST');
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
    validateStatus: response => requireValue(response.status >= 200 && response.status < 300,
      options.authentication && response.status === 401 ? 'AUTH_REQUIRED' : 'UPSTREAM_HTTP'),
  });
}

function loginJSON(response, { authentication = false } = {}) {
  const value = record(parseJSON(response.body));
  const code = text(value.result).trim();
  requireValue(/^-?\d+$/.test(code), 'UPSTREAM_FORMAT');
  if (!resultOK(code)) {
    const message = text(value.msg);
    if (/captcha|验证码|validatecode|challenge|短信|otp/i.test(message)) throw new PanError('CHALLENGE_REQUIRED');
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
        if (error?.code !== 'AUTH_REQUIRED' || !canLogin(ctx.credentials)) throw error;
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
      }, { referer: `${cloud}/web/share?code=${parsed.id}` });
      shareId = identity(checked.value.shareId);
    }
    const { value: info } = await api(ctx, '/api/open/share/getShareInfoByCodeV2.action', {
      key: 'noCache', shareCode: parsed.id, ...(accessCode ? { accessCode } : {}),
    }, { referer: parsed.url });
    if (flag(info.needAccessCode) && !accessCode) throw new PanError('INVALID_REQUEST');
    if (!shareId) {
      shareId = text(info.shareId).trim();
      requireValue(shareId, accessCode ? 'UPSTREAM_FORMAT' : 'INVALID_REQUEST');
    }
    const rootId = text(info.fileId).trim() || '0';
    const rootName = info.fileName;
    requireValue(rootName === undefined || typeof rootName === 'string', 'UPSTREAM_FORMAT');
    const files = [];
    const emitted = new Set();
    const addFile = (item, parent) => {
      const fileId = identity(item.id);
      requireValue(typeof item.name === 'string' && item.name.length > 0, 'UPSTREAM_FORMAT');
      if (!video.test(item.name.trim()) || emitted.has(fileId)) return;
      emitted.add(fileId);
      const path = joinPath(parent, item.name);
      files.push({
        ...videoMetadata(item),
        name: item.name, rawName: item.name, path,
        playId: encodePlayId({ fileId, shareCode: parsed.id, shareId, accessCode: parsed.password, name: item.name }),
        ...(item.size === undefined ? {} : { size: fileSize(item.size) }),
      });
    };
    if (info.isFolder === false || info.isFolder === 0 || info.isFolder === '0' || info.isFolder === 'false') {
      identity(info.fileId);
      addFile({ ...info, id: rootId, name: rootName, size: info.size }, '/');
      return { share: parsed, files };
    }
    const first = await api(ctx, '/api/open/share/listShareDir.action', {
      key: 'noCache', noCache: String(ctx.now()), shareId, fileId: rootId, shareDirFileId: rootId,
      isFolder: 'true', iconOption: '5', shareMode: text(info.shareMode).trim() || '3',
      pageNum: '1', pageSize: String(pageSize), orderBy: 'lastOpTime', descending: 'true',
      ...(accessCode ? { accessCode } : {}),
    });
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
    const queue = [{ id: startId, path: unwrapped ? '/' : rootName ? joinPath('/', rootName) : '/' }];
    const directories = new Set([startId]);
    let rootEmpty = false;
    for (let index = 0; index < queue.length; index++) {
      const current = queue[index];
      const seen = new Set();
      let total;
      for (let page = 1; ; page++) {
        const { value } = page === 1 && current.id === rootId && !unwrapped ? first : await api(ctx, '/api/open/share/listShareDir.action', {
          key: 'noCache', noCache: String(ctx.now()), shareId, fileId: current.id, shareDirFileId: current.id,
          isFolder: 'true', iconOption: '5', shareMode: text(info.shareMode).trim() || '3',
          pageNum: String(page), pageSize: String(pageSize), orderBy: 'lastOpTime', descending: 'true',
          ...(accessCode ? { accessCode } : {}),
        });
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
            if (!directories.has(fileId)) {
              directories.add(fileId);
              queue.push({ id: fileId, path: joinPath(current.path, item.name) });
            }
          } else {
            addFile(item, current.path);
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
      if (index === 0) rootEmpty = seen.size === 0;
    }
    if (rootEmpty && info.isFolder == null && rootName && info.fileId !== undefined) {
      addFile({ id: rootId, name: rootName, size: info.size }, '/');
    }
    return { share: parsed, files };
  },

  async play({ id }, ctx) {
    const { fileId, shareCode, shareId, accessCode } = decodePlayId(id);
    for (const dt of ['1', '3']) {
      const { value, tooLarge } = await api(ctx, '/api/portal/getNewVlcVideoPlayUrl.action', {
        shareId, fileId, dt, type: '4', ...(accessCode ? { accessCode } : {}),
      }, { mode: 'streaming' });
      if (tooLarge) continue;
      const link = text(value.fileDownloadUrl).trim() || text(value.normal?.url).trim();
      requireValue(typeof link === 'string' && link.length > 0, 'UPSTREAM_FORMAT');
      const headers = { 'User-Agent': ua };
      return { parse: 0, url: await mediaURL(ctx, link), header: headers, headers };
    }
    throw new PanError('UPSTREAM_ERROR');
  },
};
