import { randomUUID } from 'node:crypto';
import { PanError, requireValue } from '../errors.js';
import { CookieJar, mergeCookie } from '@meowfilm/runtime-bridge/cookies';
import { decodeUTF8, object, parseJSON, text } from '../values.js';
import {
  VIDEO_FILE_PATTERN, active, requireRecord, httpAddress, fileSize, delay,
  followRedirects, requestJSON, requestText, videoMetadata,
  parseJsonBodySafe, classifyHttpFallback, traverseDirectoriesConcurrent,
} from './shared.js';

const browserUA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36 Edg/121.0.0.0';
const htmlAccept = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8';
const driveUA = (name) => `Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ${name}-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch`;
const quarkConfig = {
  id: 'quark', host: 'pan.quark.cn', api: 'https://drive.quark.cn/1/clouddrive/',
  query: { pr: 'ucpro', fr: 'pc' }, referer: 'https://pan.quark.cn/', ua: driveUA('quark'),
  sso: 'https://uop.quark.cn', clientId: '532', qrURL: 'https://su.quark.cn/4_eMHBJ',
};
const ucConfig = {
  id: 'uc', host: 'drive.uc.cn', api: 'https://pc-api.uc.cn/1/clouddrive/',
  query: { pr: 'UCBrowser', fr: 'pc' }, referer: 'https://drive.uc.cn', ua: driveUA('uc'),
  sso: 'https://api.open.uc.cn', clientId: '381', qrURL: 'https://su.uc.cn/1_n0ZCv',
};
const shareExpiredCodes = new Set(['41008', '41010', '41011', '41012']);
const shareNotFoundCodes = new Set(['41004', '41009', '41013']);
const sharePasswordRequiredCodes = new Set(['41002', '41006']);
const sharePasswordInvalidCodes = new Set(['41003']);
const permissionDeniedCodes = new Set(['41005', '41007']);
const rateLimitCodes = new Set(['31002']);
const apiAuthCodes = new Set(['401', '31001', '40100', 'UNLOGIN', 'NOT_LOGIN']);
const authMessagePattern = /(?:not|need)\s*login|unauthoriz|未登录|请先?登录|登录(?:态)?已?(?:过期|失效)/i;
const challengeMessagePattern = /captcha|安全验证|滑块|人机|风控验证|验证码/i;
const rateLimitMessagePattern = /频繁|限流|too\s*many|rate\s*limit/i;
const sharePasswordInvalidPattern = /提取码错误|密码错误|访问码错误|提取码不正确|提取码无效/i;
const sharePasswordRequiredPattern = /需要提取码|请输入提取码|提取码不能为空|缺少提取码/i;
const permissionDeniedPattern = /无权限|没有权限|禁止访问|无权访问/i;
const shareExpiredPattern = /取消|过期|失效|违规|和谐|违禁/i;
const shareNotFoundPattern = /不存在|已删除/i;

function stringField(value) {
  return text(value).trim();
}

function pickField(containers, names, stringOnly = false) {
  const lower = names.map(name => name.toLowerCase());
  for (const container of containers) {
    if (!object(container)) continue;
    for (const target of lower) {
      for (const [key, value] of Object.entries(container)) {
        if (key.trim().toLowerCase() !== target) continue;
        if (stringOnly ? typeof value === 'string' && value.trim()
          : value !== undefined && value !== null && value !== '') return value;
      }
    }
  }
  return undefined;
}

function pickText(containers, names) {
  for (const name of names) {
    const value = pickField(containers, [name], true);
    if (typeof value === 'string' && value.trim()) return value.trim();
  }
  return '';
}

function classifyQuarkBusinessError(value, { isShareRequest = false, hasCredentials = false } = {}) {
  const code = stringField(value.code);
  const upperCode = code.toUpperCase();
  const status = stringField(value.status);
  const msg = stringField(value.message ?? value.msg);
  if (shareExpiredCodes.has(code)) return 'SHARE_EXPIRED';
  if (shareNotFoundCodes.has(code)) return 'SHARE_NOT_FOUND';
  if (sharePasswordRequiredCodes.has(code)) return 'SHARE_PASSWORD_REQUIRED';
  if (sharePasswordInvalidCodes.has(code)) return 'SHARE_PASSWORD_INVALID';
  if (permissionDeniedCodes.has(code)) return 'PERMISSION_DENIED';
  if (rateLimitCodes.has(code)) return 'RATE_LIMITED';
  if (status === '401' || apiAuthCodes.has(upperCode)) {
    return hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  }
  if (authMessagePattern.test(msg)) return hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  if (challengeMessagePattern.test(msg)) return 'CHALLENGE_REQUIRED';
  if (rateLimitMessagePattern.test(msg)) return 'RATE_LIMITED';
  if (sharePasswordInvalidPattern.test(msg)) return 'SHARE_PASSWORD_INVALID';
  if (sharePasswordRequiredPattern.test(msg)) return 'SHARE_PASSWORD_REQUIRED';
  if (permissionDeniedPattern.test(msg)) return 'PERMISSION_DENIED';
  if (shareExpiredPattern.test(msg)) return 'SHARE_EXPIRED';
  if (shareNotFoundPattern.test(msg)) return isShareRequest ? 'SHARE_NOT_FOUND' : 'NOT_FOUND';
  return null;
}

function assertApiResponse(response, { isShareRequest = false, hasCredentials = false } = {}) {
  const value = response.json;
  const httpOk = response.status >= 200 && response.status < 300;
  if (object(value)) {
    const code = value.code === undefined ? '' : stringField(value.code);
    if (httpOk && value.code !== undefined) requireValue(code !== '', 'UPSTREAM_FORMAT');
    const businessError = (value.code !== undefined && code !== '0' && code !== '200') || !httpOk;
    if (businessError) {
      const mapped = classifyQuarkBusinessError(value, { isShareRequest, hasCredentials });
      if (mapped) throw new PanError(mapped);
      const httpCode = classifyHttpFallback(response.status, { isShareRequest, hasCredentials });
      if (httpCode) throw new PanError(httpCode);
      throw new PanError('UPSTREAM_ERROR');
    }
    return value;
  }
  const httpCode = classifyHttpFallback(response.status, { isShareRequest, hasCredentials });
  if (httpCode) throw new PanError(httpCode);
  throw new PanError('UPSTREAM_FORMAT');
}

function apiURL(config, pathname, query = {}) {
  const url = new URL(pathname, config.api);
  url.search = new URLSearchParams({ ...config.query, ...query }).toString();
  return url.href;
}

function webHeaders(config, cookie) {
  return {
    'User-Agent': config.ua, Referer: config.referer,
    Accept: 'application/json, text/plain, */*',
    ...(cookie ? { Cookie: cookie } : {}),
  };
}

async function persistCookie(ctx, headers) {
  if ((headers['set-cookie'] || []).length > 0) await ctx.updateCredentials(current => {
    const next = mergeCookie(current.cookie || '', headers['set-cookie']);
    return next && next !== (current.cookie || '') ? { cookie: next } : null;
  });
}

function jarCookies(jar, urls) {
  let cookie = '';
  for (const url of urls) {
    const header = jar.header(url);
    if (!header) continue;
    cookie = mergeCookie(cookie, header.split(';').map(value => value.trim()).filter(Boolean));
  }
  return cookie;
}

async function webJSON(config, ctx, url, { isShareRequest = false, ...options } = {}) {
  active(ctx);
  const cookie = ctx.credentials.cookie;
  const hasCredentials = typeof cookie === 'string' && cookie.trim().length > 0;
  const response = await requestJSON(ctx, url, {
    ...options, headers: webHeaders(config, cookie),
  });
  const value = assertApiResponse(response, { isShareRequest, hasCredentials });
  await persistCookie(ctx, response.headers);
  return value;
}

function shareInput(config, share) {
  requireValue(object(share) && typeof share.url === 'string');
  requireValue(share.password === undefined || typeof share.password === 'string');
  let url;
  try { url = new URL(share.url); } catch { throw new PanError('INVALID_REQUEST'); }
  requireValue(['https:', 'http:'].includes(url.protocol) && url.hostname === config.host
    && !url.username && !url.password);
  const match = /^\/s\/([^/]+)\/?$/.exec(url.pathname);
  requireValue(match);
  let id;
  try { id = decodeURIComponent(match[1]); } catch { throw new PanError('INVALID_REQUEST'); }
  requireValue(id && !/[\/\\\s?#]/.test(id));
  return {
    id, url: `https://${config.host}/s/${encodeURIComponent(id)}`,
    password: share.password ?? url.searchParams.get('pwd') ?? url.searchParams.get('passcode') ?? '',
  };
}

function cookieRequired(ctx) {
  requireValue(typeof ctx.credentials.cookie === 'string' && ctx.credentials.cookie.trim(), 'NOT_CONFIGURED');
}

async function refresh(config, ctx) {
  cookieRequired(ctx);
  active(ctx);
  const url = new URL('/account/info', `https://${config.host}`);
  url.search = new URLSearchParams({ fr: 'pc', platform: 'pc' }).toString();
  const response = await ctx.http.request({
    url: url.href, method: 'GET', signal: ctx.signal, headers: webHeaders(config, ctx.credentials.cookie),
  });
  active(ctx);
  const httpOk = response.status >= 200 && response.status < 300;
  const value = parseJsonBodySafe(response);
  if (!object(value)) {
    const httpCode = classifyHttpFallback(response.status, { isShareRequest: false, hasCredentials: true });
    throw new PanError(httpCode ?? 'UPSTREAM_FORMAT');
  }
  if (!httpOk || value.code !== 'OK' || value.success !== true) {
    const mapped = classifyQuarkBusinessError(value, { isShareRequest: false, hasCredentials: true });
    if (mapped) throw new PanError(mapped);
    const httpCode = classifyHttpFallback(response.status, { isShareRequest: false, hasCredentials: true });
    if (httpCode) throw new PanError(httpCode);
    requireValue(typeof value.code === 'string' && typeof value.success === 'boolean', 'UPSTREAM_FORMAT');
    throw new PanError('UPSTREAM_ERROR');
  }
  requireRecord(value.data);
  requireValue(Object.keys(value.data).length > 0, 'AUTH_FAILED');
  await persistCookie(ctx, response.headers);
  await webJSON(config, ctx, apiURL(config, 'file/sort', {
    pdir_fid: '0', _fetch_total: '1', _size: '1', _sort: 'file_type:asc,file_name:asc',
  }));
  return { refreshed: true };
}

async function shareToken(config, share, ctx) {
  const body = { pwd_id: share.id, ...(share.password ? { passcode: share.password } : {}) };
  const response = await webJSON(config, ctx, apiURL(config, 'share/sharepage/token'), {
    method: 'POST', json: body, isShareRequest: true,
  });
  const token = pickText([response.data, response], ['stoken']);
  requireValue(token, 'UPSTREAM_FORMAT');
  return token;
}

function itemId(item) {
  return stringField(item.fid) || stringField(item.file_id) || stringField(item.id);
}

function itemName(item) {
  return typeof item.file_name === 'string' && item.file_name
    ? item.file_name : (typeof item.name === 'string' ? item.name : '');
}

function isDirectory(item) {
  return item.dir === true || item.file === false || stringField(item.file_type) === '0'
    || ['folder', 'dir', 'directory'].includes(stringField(item.type).toLowerCase());
}

function itemToken(item) {
  return stringField(item.share_fid_token) || stringField(item.fid_token)
    || stringField(item.fidToken) || stringField(item.token);
}

function totalCount(value) {
  if (value === undefined || value === null) return undefined;
  const raw = stringField(value);
  requireValue(/^\d+$/.test(raw), 'UPSTREAM_FORMAT');
  return BigInt(raw);
}

async function directory(config, ctx, { share, token, parent = '0' } = {}) {
  const size = share ? 200 : 500;
  const items = [];
  const seen = new Set();
  let page = 1;
  let total;
  for (;;) {
    const query = { pdir_fid: parent, _page: String(page), _size: String(size), _sort: 'file_type:asc,file_name:asc' };
    if (share) Object.assign(query, { pwd_id: share.id, stoken: token, force: '0' });
    else query._fetch_total = '1';
    const result = await webJSON(config, ctx, apiURL(config, share ? 'share/sharepage/detail' : 'file/sort', query), {
      isShareRequest: Boolean(share),
    });
    const data = result.data;
    requireValue(object(data) && Array.isArray(data.list), 'UPSTREAM_FORMAT');
    let added = 0;
    for (const item of data.list) {
      requireRecord(item);
      const id = itemId(item);
      requireValue(id, 'UPSTREAM_FORMAT');
      if (seen.has(id)) continue;
      seen.add(id);
      items.push(item);
      added += 1;
    }
    const declaredTotal = totalCount(data.total ?? data._total ?? result.metadata?._total);
    if (declaredTotal !== undefined && (total === undefined || declaredTotal > total)) total = declaredTotal;
    const hasMore = data.has_more ?? data.hasMore;
    requireValue(hasMore === undefined || typeof hasMore === 'boolean', 'UPSTREAM_FORMAT');
    const nextRaw = data.next_page ?? data.nextPage;
    requireValue(nextRaw === undefined || /^\d+$/.test(stringField(nextRaw)), 'UPSTREAM_FORMAT');
    const next = nextRaw === undefined ? 0 : Number(nextRaw);
    requireValue(Number.isSafeInteger(next) && (!next || next > page), 'UPSTREAM_FORMAT');
    const more = next > page || hasMore === true
      || (hasMore !== false && data.list.length > 0
        && (total !== undefined ? BigInt(seen.size) < total : data.list.length >= size));
    if ((hasMore === true || next > page) && (!data.list.length || !added)) requireValue(false, 'UPSTREAM_FORMAT');
    if (!more) return items;
    page = next > page ? next : page + 1;
  }
}

async function list(config, { share: input }, ctx) {
  const share = shareInput(config, input);
  cookieRequired(ctx);
  const token = await shareToken(config, share, ctx);
  const rootItems = await directory(config, ctx, { share, token, parent: '0' });
  const rootDirectories = rootItems.filter(isDirectory);
  const rootFiles = rootItems.filter(item => !isDirectory(item));
  const logicalRoot = rootDirectories.length === 1 && rootFiles.length === 0 ? itemId(rootDirectories[0]) : '0';
  const files = await traverseDirectoriesConcurrent(ctx, [{ id: logicalRoot, path: '' }], async (current, layerSignal) => {
    const dirCtx = { ...ctx, signal: layerSignal };
    const items = current.id === '0' ? rootItems
      : await directory(config, dirCtx, { share, token, parent: current.id });
    const directories = [];
    const foundFiles = [];
    for (const item of items) {
      const id = itemId(item);
      const name = itemName(item);
      if (isDirectory(item)) {
        requireValue(name, 'UPSTREAM_FORMAT');
        directories.push({ id, path: `${current.path}/${name}` });
      } else if (VIDEO_FILE_PATTERN.test(name.trim())) {
        const fileToken = itemToken(item);
        requireValue(fileToken, 'UPSTREAM_FORMAT');
        const path = `${current.path}/${name}`;
        const entry = {
          name, rawName: name, path,
          playId: `${share.id}*${token}*${id}*${fileToken}***${name}`, ...videoMetadata(item),
        };
        if (item.size !== undefined && item.size !== null) {
          const rawSize = fileSize(item.size);
          if (rawSize !== undefined) entry.size = rawSize;
        }
        foundFiles.push({ key: id, entry });
      }
    }
    return { directories, files: foundFiles };
  }, { concurrency: 4, fileKey: item => item.key });
  return { share, files };
}

function shareFile(file) {
  requireValue(object(file) && file.kind === 'share');
  for (const name of ['shareId', 'stoken', 'fileId', 'fileToken']) {
    requireValue(typeof file[name] === 'string' && file[name].trim());
  }
  return file;
}

async function destination(config, ctx) {
  let parent = '0';
  for (const segment of ctx.savePathSegments ?? ['MeowFilm']) {
    parent = await childDirectory(config, ctx, parent, segment);
  }
  return parent;
}

async function childDirectory(config, ctx, parent, segment) {
  const matches = (await directory(config, ctx, { parent })).filter(item => isDirectory(item) && itemName(item) === segment);
  requireValue(matches.length <= 1, 'UPSTREAM_FORMAT');
  if (matches.length === 1) return itemId(matches[0]);
  const result = await webJSON(config, ctx, apiURL(config, 'file'), {
    method: 'POST', json: { pdir_fid: parent, file_name: segment, dir_path: '', dir_init_lock: false },
  });
  const id = object(result.data) ? itemId(result.data) : '';
  requireValue(id && id !== '0', 'UPSTREAM_FORMAT');
  return id;
}

async function transferCookie(config, file, ctx) {
  if (config.id !== 'uc') return;
  if (/(?:^|;\s*)__puus=/.test(ctx.credentials.cookie) && /(?:^|;\s*)Video-Auth=/.test(ctx.credentials.cookie)) return;
  const response = await requestText(ctx, `https://drive.uc.cn/s/${encodeURIComponent(file.shareId)}?platform=pc`, {
    headers: { ...webHeaders(config, ctx.credentials.cookie), Accept: htmlAccept },
  });
  const httpCode = classifyHttpFallback(response.status, {
    isShareRequest: true,
    hasCredentials: typeof ctx.credentials.cookie === 'string' && ctx.credentials.cookie.trim().length > 0,
  });
  if (httpCode) throw new PanError(httpCode);
  await persistCookie(ctx, response.headers);
  await webJSON(config, ctx, apiURL(config, 'transfer/upload/pdir'), { method: 'POST', json: {} });
}

function savedId(value) {
  const names = new Set(['save_as_top_fids', 'save_as_top_fid', 'save_as_select_top_fids']);
  const containers = [value?.data?.save_as, value?.data, value?.save_as, value];
  let saved = '';
  for (const current of containers) {
    if (!object(current)) continue;
    for (const [name, entry] of Object.entries(current)) {
      if (!names.has(name.toLowerCase())) continue;
      if (Array.isArray(entry)) requireValue(entry.length === 1, 'UPSTREAM_FORMAT');
      const id = stringField(Array.isArray(entry) ? entry[0] : entry);
      requireValue(id && id !== '0' && (!saved || saved === id), 'UPSTREAM_FORMAT');
      saved = id;
    }
  }
  return saved;
}

async function transferShare(config, file, ctx) {
  shareFile(file);
  cookieRequired(ctx);
  const parent = await destination(config, ctx);
  requireValue(parent && parent !== '0', 'UPSTREAM_FORMAT');
  await transferCookie(config, file, ctx);
  let result = await webJSON(config, ctx, apiURL(config, 'share/sharepage/save'), {
    method: 'POST', isShareRequest: true, json: {
      fid_list: [file.fileId], fid_token_list: [file.fileToken], to_pdir_fid: parent,
      pwd_id: file.shareId, stoken: file.stoken, pdir_fid: '0', scene: 'link', share_id: file.shareId,
    },
  });
  if (result.task_sync === true) {
    const id = savedId(result);
    if (id) return { file: { kind: 'stored', fileId: id, parentFileId: parent } };
  }
  const taskId = stringField(pickField([result.data, result], ['task_id', 'taskid']));
  requireValue(taskId, 'UPSTREAM_FORMAT');
  const expiresAt = ctx.now() + 30_000;
  for (;;) {
    active(ctx);
    const remaining = expiresAt - ctx.now();
    requireValue(remaining > 0, 'TIMEOUT');
    result = await webJSON(config, ctx, apiURL(config, 'task', { task_id: taskId }), {
      timeoutMs: remaining, isShareRequest: true,
    });
    const data = result.data;
    requireRecord(data);
    const state = stringField(data.state ?? data.status);
    const finished = ['2', '3', '100'].includes(state) || data.finished === true || data.finish === true
      || [data.finished, data.finish].some((flag) => stringField(flag).toLowerCase() === 'true')
      || stringField(data.finish) === '1';
    if (finished) {
      const id = savedId(result);
      requireValue(id && id !== '0', 'UPSTREAM_FORMAT');
      return { file: { kind: 'stored', fileId: id, parentFileId: parent } };
    }
    await delay(Math.min(300, Math.max(0, expiresAt - ctx.now())), ctx.signal);
  }
}

function playFile(id) {
  const marker = id.indexOf('***');
  const name = marker < 0 ? '' : id.slice(marker + 3);
  const parts = (marker < 0 ? id : id.slice(0, marker)).split('*');
  requireValue(parts.length === 4 && parts.every(Boolean) && name, 'INVALID_REQUEST');
  return { kind: 'share', shareId: parts[0], stoken: parts[1], fileId: parts[2],
    fileToken: parts[3], name, path: `/${name}`, password: '' };
}

async function play(config, { id }, ctx) {
  const file = shareFile(playFile(id));
  cookieRequired(ctx);
  const transferred = await transferShare(config, file, ctx).then(value => value.file);
  requireValue(object(transferred) && typeof transferred.fileId === 'string' && transferred.fileId.trim() &&
    transferred.fileId !== '0', 'UPSTREAM_FORMAT');
  const resolve = async token => {
    const result = await webJSON(config, ctx, apiURL(config, 'file/download'), {
      method: 'POST', json: {
        fid: transferred.fileId, fids: [transferred.fileId],
        ...(token ? { fid_token: token, fid_token_list: [token] } : {}),
      },
    });
    let data = result.data;
    if (Array.isArray(data)) {
      const exact = data.filter((item) => object(item) && itemId(item) === transferred.fileId);
      requireValue(exact.length <= 1, 'UPSTREAM_FORMAT');
      data = exact[0] ?? (data.length === 1 && object(data[0]) && !itemId(data[0]) ? data[0] : undefined);
    }
    requireValue(object(data) && (!itemId(data) || itemId(data) === transferred.fileId), 'UPSTREAM_FORMAT');
    const playUrl = pickText([data], ['play_url', 'url']);
    const downloadUrl = pickText([data], ['download_url', 'url']);
    requireValue((playUrl || downloadUrl) && [playUrl, downloadUrl].filter(Boolean).every(url => /^https?:\/\//i.test(url)), 'UPSTREAM_FORMAT');
    return { playUrl, downloadUrl };
  };
  const items = await directory(config, ctx, { parent: transferred.parentFileId });
  const exact = items.find(item => itemId(item) === transferred.fileId);
  requireValue(exact && !isDirectory(exact), 'NOT_FOUND');
  const token = itemToken(exact);
  requireValue(token, 'UPSTREAM_FORMAT');
  const { playUrl, downloadUrl } = await resolve(token);
  const headers = webHeaders(config, ctx.credentials.cookie);
  return { parse: 0,
    url: downloadUrl && playUrl && downloadUrl !== playUrl ? ['原画', downloadUrl, '流式', playUrl] : downloadUrl || playUrl,
    header: headers, headers };
}

async function qrRequest(config, session, ctx, input, options = {}) {
  const initial = httpAddress(input, undefined, 'UPSTREAM_FORMAT');
  const response = await followRedirects(ctx, initial.href, {
    method: options.method || 'GET',
    json: options.json,
    jar: session.jar,
    timeoutMs: 30_000,
    expiresAt: session.expiresAt,
    isCancelled: () => requireValue(!session.cancelled, 'LOGIN_EXPIRED'),
    validateStatus: response => {
      const httpCode = classifyHttpFallback(response.status, { isShareRequest: false, hasCredentials: false });
      if (httpCode) throw new PanError(httpCode);
    },
    persistentHeaders: {
      'User-Agent': browserUA,
      Accept: options.accept || 'application/json, text/plain, */*',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
    },
    headers: {
      Referer: options.referer || `https://${config.host}/`,
      Origin: options.origin || initial.origin,
    },
  });
  return { ...response, text: decodeUTF8(response.body) };
}

function qrValue(response) {
  const value = parseJSON(response.text);
  requireRecord(value);
  return value;
}

function loginQuery(config, ctx, pathname, token) {
  const now = ctx.now();
  const url = new URL(pathname, config.sso);
  url.search = new URLSearchParams({
    client_id: config.clientId, v: '1.2', __dt: String(1000 + Math.abs(now % 9000)),
    __t: String(now), request_id: randomUUID(), ...(token ? { token } : {}),
  }).toString();
  return url.href;
}

async function loginStart(config, ctx) {
  active(ctx);
  const session = { provider: config.id, jar: new CookieJar(), expiresAt: ctx.now() + 180_000, cancelled: false };
  try {
    const response = qrValue(await qrRequest(config, session, ctx,
      loginQuery(config, ctx, '/cas/ajax/getTokenForQrcodeLogin'), { referer: `${config.sso}/cas/custom/login` }));
    const containers = [response.data?.members, response.data, response];
    session.token = pickText(containers, ['token']);
    requireValue(session.token, 'UPSTREAM_FORMAT');
    let challengeURL = config.id === 'quark' ? pickText(containers, ['qrcode_url', 'qrcodeurl', 'qr_url', 'qrurl']) : '';
    if (challengeURL) challengeURL = httpAddress(challengeURL, undefined, 'UPSTREAM_FORMAT').href;
    else {
      const url = new URL(config.qrURL);
      url.searchParams.set('token', session.token);
      url.searchParams.set('client_id', config.clientId);
      if (config.id === 'quark') {
        url.searchParams.set('ssb', 'weblogin');
        url.searchParams.set('uc_param_str', '');
        url.searchParams.set('uc_biz_str', 'S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0');
      } else {
        url.searchParams.set('uc_param_str', 'dsdnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmt');
        url.searchParams.set('uc_biz_str', 'S:custom|C:titlebar_fix');
      }
      challengeURL = url.href;
    }
    return { session, challenge: { type: 'url', url: challengeURL }, expiresAt: session.expiresAt };
  } catch (error) {
    loginCancel(session);
    throw error;
  }
}

async function quarkLoginCookie(config, session, ctx, ticket, redirect) {
  const query = `st=${encodeURIComponent(ticket)}&fr=pc&platform=pc`;
  const candidates = [];
  if (redirect) candidates.push(httpAddress(redirect).href);
  candidates.push(
    `https://drive.quark.cn/account/info?${query}`,
    `https://pan.quark.cn/account/info?${query}`,
    `https://drive-h.quark.cn/account/info?${query}`,
    `https://drive.quark.cn/?${query}`,
    `https://pan.quark.cn/?${query}`,
  );
  let validated = false;
  for (const accountURL of candidates) {
    const origin = new URL(accountURL).origin;
    try {
      await qrRequest(config, session, ctx, accountURL, { referer: `${origin}/`, origin, accept: htmlAccept });
      await qrRequest(config, session, ctx, 'https://pan.quark.cn/', { referer: 'https://pan.quark.cn/' });
      await qrRequest(config, session, ctx, 'https://drive.quark.cn/',
        { referer: 'https://drive.quark.cn/', accept: htmlAccept });
      const validation = qrValue(await qrRequest(config, session, ctx,
        apiURL(config, 'file/sort', { pdir_fid: '0', _fetch_total: '1', _size: '1', _sort: 'file_type:asc,file_name:asc' }),
        { origin: 'https://pan.quark.cn' }));
      if (stringField(validation.code) === '0') { validated = true; break; }
    } catch { /* try next account endpoint */ }
  }
  requireValue(validated, 'AUTH_FAILED');
  const cookie = jarCookies(session.jar,
    ['https://pan.quark.cn/', 'https://drive.quark.cn/', 'https://drive-pc.quark.cn/']);
  requireValue(cookie, 'AUTH_FAILED');
  return cookie;
}

async function ucLoginCookie(config, session, ctx, ticket) {
  await qrRequest(config, session, ctx,
    `https://drive.uc.cn/account/info?st=${encodeURIComponent(ticket)}&fr=pc&platform=pc`);
  await qrRequest(config, session, ctx, apiURL(config, 'transfer/upload/pdir'),
    { method: 'POST', json: {} });
  const cookie = jarCookies(session.jar,
    ['https://drive.uc.cn/', 'https://api.open.uc.cn/', 'https://pc-api.uc.cn/']);
  requireValue(cookie && /(?:^|;\s*)(?:__)?pu{1,2}s=/i.test(cookie), 'AUTH_FAILED');
  return cookie;
}

async function loginPoll(config, session, ctx) {
  active(ctx);
  requireValue(object(session) && session.provider === config.id, 'INVALID_REQUEST');
  if (session.cancelled || ctx.now() >= session.expiresAt) {
    loginCancel(session);
    return { status: 'expired' };
  }
  if (session.cookie) return { status: 'confirmed', credentials: { cookie: session.cookie } };
  const response = qrValue(await qrRequest(config, session, ctx,
    loginQuery(config, ctx, '/cas/ajax/getServiceTicketByQrcodeToken', session.token),
    { referer: `${config.sso}/cas/custom/login` }));
  const topFirst = [response, response.data, response.data?.members];
  const memberFirst = [response.data?.members, response.data, response];
  const status = stringField(pickField(topFirst, ['status'])).toLowerCase();
  const message = pickText(topFirst, ['message']);
  if (status === 'expired' || /过期|expired/i.test(message)) {
    loginCancel(session);
    return { status: 'expired' };
  }
  if (/验证码|captcha/i.test(message)) throw new PanError('CHALLENGE_REQUIRED');
  if (['error', 'failed', 'failure', 'denied', 'rejected'].includes(status)
    || /失败|错误|拒绝|无效|异常|不可用|繁忙|\b(?:error|fail(?:ed|ure)?|denied|invalid|rejected|unavailable)\b/i.test(message)) {
    throw new PanError('AUTH_FAILED');
  }
  const ticket = pickText(memberFirst, ['service_ticket']);
  if (status === '2000000' || ticket) {
    requireValue(ticket, 'UPSTREAM_FORMAT');
    session.cookie = config.id === 'quark'
      ? await quarkLoginCookie(config, session, ctx, ticket, pickText(memberFirst, ['redirect_url', 'redirecturl', 'redirect_uri', 'redirecturi']))
      : await ucLoginCookie(config, session, ctx, ticket);
    active(ctx);
    requireValue(!session.cancelled && ctx.now() < session.expiresAt, 'LOGIN_EXPIRED');
    return { status: 'confirmed', credentials: { cookie: session.cookie } };
  }
  if (/未(?:扫码|扫描)|(?:等待|待|请)(?:扫码|扫描)|\bnot[\s_-]+scanned\b|\bwaiting\b.*\bscan\b|\bpending\b/i.test(message)) {
    return { status: 'pending' };
  }
  if (status === 'scanned' || /已(?:扫码|扫描)|\bscanned\b/i.test(message)) return { status: 'scanned' };
  if (status === 'pending' || status === '50004001') return { status: 'pending' };
  throw new PanError('UPSTREAM_FORMAT');
}

function loginCancel(session) {
  session.cancelled = true;
  session.token = '';
  session.cookie = '';
  session.jar.clear();
}

function createProvider(config) {
  return {
    id: config.id, credentialFields: { cookie: 'string' },
    list: (params, ctx) => list(config, params, ctx),
    play: (params, ctx) => play(config, params, ctx),
    refresh: (_params, ctx) => refresh(config, ctx),
    loginStart: (_params, ctx) => loginStart(config, ctx),
    loginPoll: (session, ctx) => loginPoll(config, session, ctx),
    loginCancel,
  };
}

export const quark = createProvider(quarkConfig);
export const uc = createProvider(ucConfig);
