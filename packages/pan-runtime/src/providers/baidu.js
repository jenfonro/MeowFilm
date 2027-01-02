import { randomBytes } from 'node:crypto';
import { posix } from 'node:path';
import { PanError, requireValue } from '../errors.js';
import { CookieJar, mergeCookie } from '@meowfilm/runtime-bridge/cookies';
import {
  VIDEO_FILE_PATTERN as video, active, requireRecord as record, httpAddress as address,
  joinPath, fileSize, requestJSON, followRedirects, videoMetadata,
  parseJsonBodySafe, classifyHttpFallback, traverseDirectoriesConcurrent,
} from './shared.js';
import { jsonObject, object, parseJSON, text } from '../values.js';

const pan = 'https://pan.baidu.com';
const passport = 'https://passport.baidu.com';
const webUA = 'Mozilla/5.0 (Linux; Android 12; V2238A) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/101.0.4951.40 Safari/537.36';
const qrUA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36';
const netdiskUA = 'netdisk;12.11.9;V2238A;android-android;12;JSbridge4.4.0;jointBridge;1.1.0;';
const playUA = 'com.android.chrome/131.0.6778.200 (Linux;Android 10) AndroidXMedia3/1.5.1';
const pageSize = 10000;
const shareExpiredErrnos = new Set(['115', '117', '118', '145', '-7']);
const shareNotFoundErrnos = new Set(['-3', '2']);
const permissionDeniedErrnos = new Set(['31024', '111']);
const challengeErrnos = new Set(['-62', '132', '133']);
const rateLimitErrnos = new Set(['31034', '9019', '9013', '31326']);
const authMessagePattern = /未登录|登录(?:态)?已?(?:过期|失效)|(?:not|need)\s*login|unauthoriz/i;
const challengeMessagePattern = /验证码|安全验证|captcha|滑块|人机/i;
const rateLimitMessagePattern = /频繁|限流|too\s*many|rate\s*limit/i;
const permissionDeniedPattern = /无权限|没有权限|禁止访问|无权访问/i;
const shareExpiredPattern = /取消|过期|失效|违规|和谐/i;
const shareNotFoundPattern = /不存在|已删除/i;
const sharePasswordInvalidPattern = /提取码错误|密码错误|提取码不正确|密码不正确|提取码无效/i;
const sharePasswordRequiredPattern = /需要提取码|请输入提取码|提取码不能为空|缺少提取码/i;

function id(value) {
  const result = text(value).trim();
  requireValue(result, 'UPSTREAM_FORMAT');
  return result;
}

function isDirectory(value) {
  return value === true || text(value) === '1' || text(value).trim() === 'true';
}

function entryId(item) {
  return text(item.fs_id).trim() || text(item.fsid).trim();
}

function entryName(item) {
  return typeof item.server_filename === 'string' && item.server_filename.trim() ? item.server_filename : item.name;
}

function entryPath(item) {
  return typeof item.path === 'string' && item.path.trim() ? item.path : item.server_path;
}

function persistentSetCookies(headers) {
  const list = typeof headers === 'string' ? [headers] : Array.isArray(headers) ? headers : [];
  // BDCLND is a per-share verification cookie and must never be written into permanent pan_accounts.
  return list.filter(entry => typeof entry === 'string' && !/^BDCLND\s*=/i.test(entry.trim()));
}

function shareInput(share) {
  requireValue(share && typeof share.url === 'string');
  requireValue(share.password === undefined || typeof share.password === 'string');
  const url = address(share.url, undefined, 'INVALID_REQUEST');
  requireValue(url.hostname === 'pan.baidu.com', 'INVALID_REQUEST');
  const match = /^\/s\/([A-Za-z0-9_-]+)\/?$/.exec(url.pathname);
  const surl = match ? match[1].replace(/^1/, '') : url.searchParams.get('surl') || '';
  requireValue(/^[A-Za-z0-9_-]+$/.test(surl), 'INVALID_REQUEST');
  return { id: surl, url: `${pan}/s/1${surl}`, password: share.password ?? url.searchParams.get('pwd') ?? '' };
}

function authorization(ctx) {
  const cookie = ctx.credentials.cookie;
  requireValue(typeof cookie === 'string' && cookie.trim(), 'NOT_CONFIGURED');
  return { cookie: cookie.trim() };
}

function baiduMessage(value) {
  return [value.show_msg, value.errmsg, value.msg, value.message].map(text).filter(Boolean).join(' ');
}

function classifyBaiduError(value, {
  isShareRequest = false,
  isVerifyRequest = false,
  hasPassword = false,
  hasCredentials = false,
} = {}) {
  const code = text(value.errno).trim();
  const msg = baiduMessage(value);
  if (code === '-6') return hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  if (isVerifyRequest && (code === '-12' || code === '-9')) {
    return hasPassword ? 'SHARE_PASSWORD_INVALID' : 'SHARE_PASSWORD_REQUIRED';
  }
  if (code === '-12') return hasPassword ? 'SHARE_PASSWORD_INVALID' : 'SHARE_PASSWORD_REQUIRED';
  if (code === '-9') {
    if (shareExpiredPattern.test(msg)) return 'SHARE_EXPIRED';
    if (sharePasswordInvalidPattern.test(msg)) return 'SHARE_PASSWORD_INVALID';
    if (sharePasswordRequiredPattern.test(msg)) return 'SHARE_PASSWORD_REQUIRED';
    if (isShareRequest) return hasPassword ? 'SHARE_EXPIRED' : 'SHARE_PASSWORD_REQUIRED';
  }
  if (code === '105') {
    if (shareNotFoundPattern.test(msg) && !shareExpiredPattern.test(msg)) return 'SHARE_NOT_FOUND';
    return 'SHARE_EXPIRED';
  }
  if (shareExpiredErrnos.has(code)) return 'SHARE_EXPIRED';
  if (shareNotFoundErrnos.has(code)) return isShareRequest ? 'SHARE_NOT_FOUND' : 'NOT_FOUND';
  if (permissionDeniedErrnos.has(code)) return 'PERMISSION_DENIED';
  if (challengeErrnos.has(code)) return 'CHALLENGE_REQUIRED';
  if (rateLimitErrnos.has(code)) return 'RATE_LIMITED';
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

function success(value, allowed = [], options = {}) {
  const code = text(value.errno).trim();
  requireValue(code !== '', 'UPSTREAM_FORMAT');
  if (code === '0' || allowed.includes(code)) return value;
  const mapped = classifyBaiduError(value, options);
  throw new PanError(mapped ?? 'UPSTREAM_ERROR');
}

function loginStatusToken(login, hasCredentials = true) {
  const info = record(login.login_info);
  const state = info.loginstate ?? login.loginstate;
  const authCode = hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  requireValue(!(state === 0 || state === '0'), authCode);
  const token = typeof info.bdstoken === 'string' ? info.bdstoken.trim() : '';
  requireValue(token, authCode);
  return token;
}

async function api(ctx, auth, path, query = {}, {
  allowed = [], optionalErrno = false, validate,
  isShareRequest = false, isVerifyRequest = false, hasPassword = false, ...options
} = {}) {
  active(ctx);
  const hasCredentials = Boolean(auth?.cookie);
  const url = new URL(path, pan);
  url.search = new URLSearchParams(query).toString();
  const response = await requestJSON(ctx, url.href, {
    ...options,
    headers: {
      'User-Agent': webUA, Referer: `${pan}/`, Origin: pan,
      Accept: 'application/json, text/plain, */*', Cookie: auth.cookie,
      ...options.headers,
    },
  });
  const httpOk = response.status >= 200 && response.status < 300;
  const value = response.json;
  const errorContext = { isShareRequest, isVerifyRequest, hasPassword, hasCredentials };
  if (object(value)) {
    if (!httpOk) {
      const mapped = classifyBaiduError(value, errorContext);
      throw new PanError(mapped ?? classifyHttpFallback(response.status, { isShareRequest, hasCredentials }));
    }
    if (text(value.errno).trim() === '-6') {
      throw new PanError(hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED');
    }
    if (validate) validate(value);
    else if (!optionalErrno || value.errno !== undefined) success(value, allowed, errorContext);
  } else {
    const httpCode = classifyHttpFallback(response.status, { isShareRequest, hasCredentials });
    throw new PanError(httpCode ?? 'UPSTREAM_FORMAT');
  }
  const cookies = response.headers['set-cookie'] || [];
  if (cookies.length) {
    auth.cookie = mergeCookie(auth.cookie, cookies);
    const permanent = persistentSetCookies(cookies);
    if (permanent.length) {
      await ctx.updateCredentials(current => {
        const updated = mergeCookie(current.cookie || '', permanent);
        return updated && updated !== (current.cookie || '') ? { cookie: updated } : null;
      });
    }
  }
  return value;
}

async function verify(ctx, auth, surl, password) {
  const pwd = password.trim();
  if (!pwd) return;
  await api(ctx, auth, '/share/verify', { surl, t: String(ctx.now()) }, {
    method: 'POST', form: { pwd }, headers: { 'User-Agent': qrUA },
    isShareRequest: true, isVerifyRequest: true, hasPassword: true,
  });
}

function morePages(root, content, length, limit) {
  const signal = root.has_more ?? content.has_more;
  let more;
  if (signal !== undefined) {
    requireValue([true, false, 0, 1, '0', '1'].includes(signal), 'UPSTREAM_FORMAT');
    more = signal === true || signal === 1 || signal === '1';
  }
  return more ?? length >= limit;
}

async function pages(ctx, auth, path, query, limit, consume, options = {}) {
  const seen = new Set();
  for (let page = 1; ; page++) {
    const root = await api(ctx, auth, path, { ...query, page: String(page), num: String(limit) }, options);
    let content = root;
    let pagination = root;
    while (content.list === undefined && content.data !== undefined) {
      content = record(content.data);
      pagination = { has_more: pagination.has_more ?? content.has_more, total: pagination.total ?? content.total };
    }
    requireValue(Array.isArray(content.list), 'UPSTREAM_FORMAT');
    let added = 0;
    for (const raw of content.list) {
      const item = record(raw);
      const directoryItem = isDirectory(item.isdir);
      const identity = entryId(item) || (directoryItem ? entryPath(item) || entryName(item) : '');
      requireValue(typeof identity === 'string' && identity.length > 0, 'UPSTREAM_FORMAT');
      const key = `${directoryItem ? 'd' : 'f'}:${identity}`;
      if (!seen.has(key)) {
        seen.add(key);
        added++;
        consume(item, root);
      }
    }
    const more = morePages(pagination, content, content.list.length, limit);
    if (more && (!content.list.length || !added)) requireValue(false, 'UPSTREAM_FORMAT');
    if (!more) return root;
  }
}

function reference(file) {
  for (const field of ['shareId', 'uk', 'fileId', 'surl', 'name', 'path']) {
    requireValue(typeof file[field] === 'string' && file[field].length > 0);
  }
  requireValue(file.path.startsWith('/') && !file.path.includes('\0'));
  requireValue(/^[A-Za-z0-9_-]+$/.test(file.surl));
  requireValue(typeof file.password === 'string');
  return file;
}

function transferredFile(entries, source, directory) {
  requireValue(Array.isArray(entries), 'UPSTREAM_FORMAT');
  const matches = entries.map(record).filter(item => item.from_fs_id === undefined
    ? item.from === source.path : text(item.from_fs_id) === source.fileId);
  requireValue(matches.length === 1, 'UPSTREAM_FORMAT');
  const item = matches[0];
  if (item.errno !== undefined) success(item, [], { isShareRequest: true, hasCredentials: true });
  const fileId = id(item.to_fs_id);
  const path = item.to;
  requireValue(typeof path === 'string' && !path.includes('\0') &&
    posix.normalize(path) === path && posix.dirname(path) === directory, 'UPSTREAM_FORMAT');
  return { kind: 'stored', fileId, path, name: posix.basename(path) };
}

async function transferFile(file, ctx) {
  reference(file);
  const auth = authorization(ctx);
  const login = await api(ctx, auth, '/api/loginStatus', { clienttype: '1', web: '1', channel: 'web', version: '0' },
    { optionalErrno: true });
  const token = loginStatusToken(login);
  let directory = '/';
  for (const segment of ctx.savePathSegments ?? ['MeowFilm']) {
    directory = posix.join(directory, segment);
    await api(ctx, auth, '/api/create', { a: 'commit', bdstoken: token, clienttype: '0', web: '1' }, {
      method: 'POST', form: { path: directory, isdir: '1', block_list: '[]' }, allowed: ['31066', '-8'],
    });
  }
  await verify(ctx, auth, file.surl, file.password);
  let fsid = file.fileId;
  if (/^[+-]?\d+$/.test(fsid)) {
    const numeric = BigInt(fsid);
    if (numeric >= -9223372036854775808n && numeric <= 9223372036854775807n) fsid = numeric;
  }
  const value = await api(ctx, auth, '/share/transfer', {
    shareid: file.shareId, from: file.uk, ondup: 'newcopy',
  }, {
    method: 'POST', isShareRequest: true, hasPassword: Boolean(file.password.trim()), form: {
      fsidlist: typeof fsid === 'bigint' ? `[${fsid}]` : JSON.stringify([fsid]), path: directory,
    },
  });
  return { file: transferredFile(value.extra?.list, file, directory), auth };
}

function baiduPlayId(file) {
  return `${Buffer.from(JSON.stringify({ shareid: file.shareId, uk: file.uk, fs_id: file.fileId,
    surl: file.surl, pwd: file.password, realName: file.name }), 'utf8').toString('base64url')}***${file.name}`;
}

async function resolveMedia(ctx, value) {
  const response = await followRedirects(ctx, address(value).href, {
    method: 'GET',
    responseMode: 'headers',
    persistentHeaders: { 'User-Agent': playUA, Range: 'bytes=0-0' },
  });
  return response.url;
}

function qrRequest(ctx, session, value, { timeoutMs = 30000 } = {}) {
  return followRedirects(ctx, address(value).href, {
    jar: session.jar,
    timeoutMs,
    expiresAt: session.expiresAt,
    persistentHeaders: { 'User-Agent': qrUA },
    headers: { Referer: `${pan}/` },
  });
}

function qrImage(response) {
  const body = response.body;
  requireValue(body.length > 0, 'UPSTREAM_FORMAT');
  let type = text(response.headers['content-type']).split(';')[0].trim();
  if (!type) {
    const prefix = body.subarray(0, 16).toString('hex');
    if (prefix.startsWith('89504e470d0a1a0a')) type = 'image/png';
    else if (prefix.startsWith('ffd8ff')) type = 'image/jpeg';
    else if (prefix.startsWith('474946383761') || prefix.startsWith('474946383961')) type = 'image/gif';
    else if (prefix.startsWith('52494646') && prefix.slice(16, 28) === '57454250565038') type = 'image/webp';
    else if (prefix.startsWith('424d')) type = 'image/bmp';
    else if (prefix.startsWith('00000100') || prefix.startsWith('00000200')) type = 'image/x-icon';
  }
  requireValue(/^image\/[a-z0-9.+-]+$/i.test(type), 'UPSTREAM_FORMAT');
  return { type: 'image', url: `data:${type};base64,${body.toString('base64')}` };
}

export const baidu = {
  id: 'baidu',
  credentialFields: { cookie: 'string' },

  async refresh({}, ctx) {
    const auth = authorization(ctx);
    active(ctx);
    const url = new URL('/api/loginStatus', pan);
    url.search = new URLSearchParams({ clienttype: '1', web: '1', channel: 'web', version: '0' }).toString();
    const response = await ctx.http.request({
      url: url.href, method: 'GET', signal: ctx.signal,
      headers: { 'User-Agent': webUA, Referer: `${pan}/`, Accept: 'application/json, text/plain, */*', Cookie: auth.cookie },
    });
    active(ctx);
    const httpOk = response.status >= 200 && response.status < 300;
    const value = parseJsonBodySafe(response);
    if (object(value)) {
      if (!httpOk) {
        const mapped = classifyBaiduError(value, { isShareRequest: false, hasCredentials: true });
        throw new PanError(mapped ?? classifyHttpFallback(response.status, { isShareRequest: false, hasCredentials: true }));
      }
      if (text(value.errno).trim() === '-6') throw new PanError('AUTH_FAILED');
      if (value.errno !== undefined) success(value, [], { isShareRequest: false, hasCredentials: true });
      loginStatusToken(value, true);
    } else {
      const httpCode = classifyHttpFallback(response.status, { isShareRequest: false, hasCredentials: true });
      throw new PanError(httpCode ?? 'UPSTREAM_FORMAT');
    }
    const permanent = persistentSetCookies(response.headers['set-cookie']);
    if (permanent.length) {
      await ctx.updateCredentials(current => {
        const cookie = mergeCookie(current.cookie || '', permanent);
        return cookie && cookie !== (current.cookie || '') ? { cookie } : null;
      });
    }
    return { refreshed: true };
  },

  async list({ share }, ctx) {
    const parsed = shareInput(share);
    const auth = authorization(ctx);
    await verify(ctx, auth, parsed.id, parsed.password);
    let shareId;
    let uk;
    const files = await traverseDirectoriesConcurrent(ctx, [{ path: '/', root: true }], async (current, layerSignal) => {
      const dirCtx = { ...ctx, signal: layerSignal };
      const directories = [];
      const foundFiles = [];
      await pages(dirCtx, auth, '/share/list', {
        shorturl: parsed.id, root: current.root ? '1' : '0',
        ...(current.root ? {} : { dir: current.path, t: String(ctx.now() * 1000) }),
        order: current.root ? 'time' : 'other', desc: '1', showempty: '0',
      }, pageSize, (item, root) => {
        shareId ||= text(root.shareid).trim() || text(root.share_id).trim() ||
          text(root.data?.shareid).trim() || text(root.data?.share_id).trim();
        uk ||= text(root.uk).trim() || text(root.share_uk).trim() ||
          text(root.data?.uk).trim() || text(root.data?.share_uk).trim();
        const name = entryName(item);
        const folder = isDirectory(item.isdir);
        const itemId = folder ? entryId(item) : id(entryId(item));
        let itemPath = entryPath(item);
        if (!itemPath || !folder) {
          requireValue(typeof name === 'string' && name.length > 0, 'UPSTREAM_FORMAT');
          itemPath ||= joinPath(current.path, name);
        }
        requireValue(typeof itemPath === 'string' && itemPath.startsWith('/') && !itemPath.includes('\0'), 'UPSTREAM_FORMAT');
        if (folder) {
          const key = posix.normalize(itemPath);
          directories.push({ path: key, id: itemId || '', root: false });
        } else if (video.test(name.trim())) {
          requireValue(shareId && uk, 'UPSTREAM_FORMAT');
          foundFiles.push({
            key: itemId,
            entry: {
              ...videoMetadata(item),
              name, rawName: name, path: itemPath, playId: baiduPlayId({
                fileId: itemId, shareId, uk, surl: parsed.id, password: parsed.password, name,
              }), ...(item.size === undefined ? {} : { size: fileSize(item.size) }),
            },
          });
        }
      }, { headers: { 'User-Agent': qrUA }, isShareRequest: true, hasPassword: Boolean(parsed.password.trim()) });
      return { directories, files: foundFiles };
    }, {
      concurrency: 4,
      dirKeys: dir => [dir.path, dir.id ? `id:${dir.id}` : ''],
      fileKey: item => item.key,
    });
    return { share: parsed, files };
  },

  async play({ id: playId }, ctx) {
    const nameIndex = playId.indexOf('***');
    requireValue(nameIndex > 0, 'INVALID_REQUEST');
    const name = playId.slice(nameIndex + 3);
    const decoded = jsonObject(Buffer.from(playId.slice(0, nameIndex), 'base64url').toString('utf8'));
    const shareFile = reference({
      shareId: String(decoded.shareid), uk: String(decoded.uk), fileId: String(decoded.fs_id),
      surl: String(decoded.surl), password: String(decoded.pwd), name, path: `/${name}` });
    const { file: stored, auth } = await transferFile(shareFile, ctx);
    const value = await api(ctx, auth, '/api/mediainfo', {
      type: 'M3U8_FLV_264_480', path: stored.path, origin: 'dlna', check_blue: '1', app_id: '250528',
      devuid: 'kx1cK7VGweDrdrLiQpQRZduW5KTFvBHU|YyLyiRidC', clienttype: '80',
      channel: 'android_12_V2238A_bd-netdisk_1024266g', network_type: 'wifi', version: '12.11.9',
    }, {
      headers: { 'User-Agent': netdiskUA, 'Content-Type': 'application/x-www-form-urlencoded' },
      validate: data => {
        const link = text(data.info?.dlink).trim();
        if (!link && data.errno !== undefined) success(data, [], { isShareRequest: false, hasCredentials: true });
        requireValue(link, 'UPSTREAM_FORMAT');
      },
    });
    const link = text(value.info?.dlink).trim();
    const headers = { 'User-Agent': playUA };
    return { parse: 0, url: await resolveMedia(ctx, link), header: headers, headers };
  },

  async loginStart({}, ctx) {
    const session = {
      jar: new CookieJar(), gid: randomBytes(16).toString('hex').toUpperCase(),
      callback: `bd__cbs__${randomBytes(6).toString('hex')}`, expiresAt: ctx.now() + 180000,
    };
    try {
      await qrRequest(ctx, session, `${pan}/`);
      const url = new URL('/v2/api/getqrcode', passport);
      url.search = new URLSearchParams({ lp: 'pc', tt: String(ctx.now()), gid: session.gid, callback: session.callback }).toString();
      const response = await qrRequest(ctx, session, url);
      const value = record(jsonObject(response.body));
      success(value);
      session.sign = id(value.sign);
      const image = text(value.imgurl).trim();
      requireValue(image, 'UPSTREAM_FORMAT');
      const imageURL = address(image.startsWith('//') || image.startsWith('http') ? image : `https://${image}`, passport);
      const challenge = qrImage(await qrRequest(ctx, session, imageURL));
      return { session, challenge, expiresAt: session.expiresAt };
    } catch (error) {
      session.jar.clear();
      throw error;
    }
  },

  async loginPoll(session, ctx) {
    active(ctx);
    if (session.cancelled || ctx.now() >= session.expiresAt) {
      session.jar.clear();
      return { status: 'expired' };
    }
    if (session.credentials) return { status: 'confirmed', credentials: session.credentials };
    const url = new URL('/channel/unicast', passport);
    url.search = new URLSearchParams({
      channel_id: session.sign, tpl: 'netdisk', apiver: 'v3', tt: String(ctx.now()),
      gid: session.gid, callback: session.callback,
    }).toString();
    const response = await qrRequest(ctx, session, url, { timeoutMs: 40_000 });
    const value = record(jsonObject(response.body));
    if (text(value.errno) === '1') return { status: 'pending' };
    success(value);
    if (!value.channel_v) return { status: 'pending' };
    let channel = typeof value.channel_v === 'string' ? parseJSON(value.channel_v) : value.channel_v;
    channel = record(typeof channel === 'string' ? parseJSON(channel) : channel);
    const status = text(channel.status);
    requireValue(/^-?\d+$/.test(status), 'UPSTREAM_FORMAT');
    if (status !== '0') return { status: status === '1' ? 'scanned' : 'pending' };
    requireValue(typeof channel.v === 'string' && channel.v, 'UPSTREAM_FORMAT');
    const finalize = new URL('/v3/login/main/qrbdusslogin', passport);
    finalize.search = new URLSearchParams({ bduss: channel.v, u: `${pan}/`, tpl: 'netdisk', apiver: 'v3', tt: String(ctx.now()) }).toString();
    await qrRequest(ctx, session, finalize);
    await qrRequest(ctx, session, `${pan}/`);
    let cookie = session.jar.header(`${pan}/`);
    if (!/(?:^|;\s*)BDUSS=[^;]+/.test(cookie)) {
      cookie = mergeCookie(cookie, session.jar.header(`${passport}/`).split(';').map(value => value.trim()).filter(Boolean));
    }
    requireValue(/(?:^|;\s*)BDUSS=[^;]+/.test(cookie), 'AUTH_FAILED');
    session.credentials = { cookie };
    return { status: 'confirmed', credentials: session.credentials };
  },

  loginCancel(session) {
    session.cancelled = true;
    session.jar.clear();
    delete session.credentials;
    delete session.sign;
  },
};
