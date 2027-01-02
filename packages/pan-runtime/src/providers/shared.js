import { PanError, requireValue } from '../errors.js';
import { isRawJSON, stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { decodeUTF8, parseJSON } from '../values.js';
import { qualityBadgeFromDimensions } from '@meowfilm/film-rules/quality';

export function videoMetadata(item) {
  const source = item.video_meta && typeof item.video_meta === 'object' ? { ...item, ...item.video_meta } : item;
  const number = value => typeof value === 'number' || typeof value === 'string' && value.trim()
    ? Number(value) : NaN;
  const width = number(source.video_width ?? source.width ?? source.vwidth);
  const height = number(source.video_height ?? source.height ?? source.vheight);
  const dimensions = Number.isSafeInteger(width) && width > 0 && Number.isSafeInteger(height) && height > 0;
  const rawFPS = source.fps ?? source.frameRate ?? source.frame_rate;
  const rational = /^(\d+)\/(\d+)$/.exec(String(rawFPS));
  const fps = rational ? Number(rational[1]) / Number(rational[2]) : number(rawFPS);
  const codec = source.video_codec ?? source.codec;
  const resolution = dimensions ? `${width}x${height}`
    : typeof source.resolution === 'string' && source.resolution.trim() ? source.resolution.trim() : undefined;
  const quality = typeof source.quality === 'string' && source.quality.trim()
    || (dimensions ? qualityBadgeFromDimensions(width, height) : '');
  return {
    ...(quality ? { quality } : {}),
    ...(resolution === undefined ? {} : { resolution }),
    ...(Number.isFinite(fps) && fps > 0 && fps < 1000 ? { fps } : {}),
    ...(typeof codec === 'string' && codec.trim() ? { codec: codec.trim() } : {}),
  };
}

export const VIDEO_FILE_PATTERN = /\.(?:mp4|mkv|mov|iso|flv|ts|m2ts|avi|wmv|rmvb|webm|m4v|mpg|mpeg)$/i;
export function active(ctx) { if (ctx.signal?.aborted) throw new PanError('CANCELLED'); }
export function requireRecord(value, code = 'UPSTREAM_FORMAT') {
  requireValue(value !== null && typeof value === 'object' && !isRawJSON(value) && !Array.isArray(value), code);
  return value;
}
export function httpAddress(value, base, code = 'UPSTREAM_FORMAT') {
  try { const url = new URL(value, base); requireValue(['https:', 'http:'].includes(url.protocol) && !url.username && !url.password, code); return url; }
  catch { throw new PanError(code); }
}
export const joinPath = (parent, name) => `${parent === '/' ? '' : parent}/${name}`;
export function fileSize(value) {
  if (value === undefined || value === null || value === '') return undefined;
  const raw = isRawJSON(value) ? value.rawJSON : typeof value === 'number' ? String(value) : value;
  requireValue(typeof raw === 'string' && /^\d+$/.test(raw), 'UPSTREAM_FORMAT');
  return BigInt(raw) <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(raw) : raw;
}
export function requestOptions(ctx, options = {}) {
  const { json, form, body, headers: inputHeaders = {}, timeoutMs, ...rest } = options;
  requireValue([json, form, body].filter(value => value !== undefined).length <= 1, 'INVALID_REQUEST');
  const headers = { ...inputHeaders };
  let encodedBody = body;
  if (json !== undefined) {
    encodedBody = Buffer.from(stringifyJSONValue(json));
    headers['content-type'] ??= 'application/json';
  } else if (form !== undefined) {
    encodedBody = Buffer.from(new URLSearchParams(form).toString());
    headers['content-type'] ??= 'application/x-www-form-urlencoded';
  }
  return { ...rest, headers, body: encodedBody, signal: ctx.signal,
    ...(timeoutMs === undefined ? {} : { timeoutMs }) };
}

export function decodeBodyTextSafe(input) {
  const raw = input && typeof input === 'object' && !Buffer.isBuffer(input)
    ? (input.body ?? input.text)
    : input;
  if (raw === undefined || raw === null) return '';
  try {
    return decodeUTF8(raw);
  } catch {
    return '';
  }
}

export function parseJsonBodySafe(input) {
  const rawText = decodeBodyTextSafe(input).replace(/^\uFEFF/, '').trim();
  if (!rawText) return null;
  try {
    return parseJSON(rawText);
  } catch {
    return null;
  }
}

export function classifyHttpFallback(status, { isShareRequest = false, hasCredentials = false } = {}) {
  if (status >= 200 && status < 300) return null;
  if (status === 429) return 'RATE_LIMITED';
  if (status === 401) return hasCredentials ? 'AUTH_FAILED' : 'AUTH_REQUIRED';
  if (status === 404 && isShareRequest) return 'SHARE_NOT_FOUND';
  return 'UPSTREAM_HTTP';
}

export async function requestJSON(ctx, url, options = {}) {
  const result = await ctx.http.request({ url, ...requestOptions(ctx, options) });
  return { ...result, json: parseJsonBodySafe(result.body) };
}
export async function requestText(ctx, url, options = {}) {
  const result = await ctx.http.request({ url, ...requestOptions(ctx, options) });
  const { body, ...rest } = result;
  return { ...rest, text: decodeUTF8(body) };
}
export async function followRedirects(ctx, initialURL, options = {}) {
  const { maxHops = 10, jar, responseMode, timeoutMs, expiresAt, expiredCode, isCancelled,
    validateStatus, persistentHeaders = {}, ...request } = options;
  let current = new URL(initialURL);
  {
    if (ctx.signal?.aborted) throw new PanError('CANCELLED');
    isCancelled?.();
    const remaining = expiresAt === undefined ? undefined : expiresAt - ctx.now();
    if (remaining !== undefined) requireValue(remaining > 0, expiredCode ?? 'LOGIN_EXPIRED');
    const headers = { ...persistentHeaders, ...(request.headers ?? {}) };
    const result = await ctx.http.request({ url: current.href, ...requestOptions(ctx, {
      ...request, headers, ...(responseMode === undefined ? {} : { responseMode }),
      ...(jar === undefined ? {} : { jar }),
      ...(timeoutMs === undefined ? {} : { timeoutMs: remaining === undefined ? timeoutMs : Math.min(timeoutMs, remaining) }),
      expiresAt, expiredCode, follow: maxHops,
    }) });
    if (ctx.signal?.aborted) throw new PanError('CANCELLED');
    if (expiresAt !== undefined) requireValue(ctx.now() < expiresAt, expiredCode ?? 'LOGIN_EXPIRED');
    if (validateStatus) validateStatus(result);
    else {
      const httpCode = classifyHttpFallback(result.status);
      if (httpCode) throw new PanError(httpCode);
    }
    return result;
  }
}
export function delay(ms, signal) {
  if (ms <= 0) return Promise.resolve();
  return new Promise((resolve, reject) => {
    let timer;
    const finish = error => { clearTimeout(timer); signal?.removeEventListener('abort', abort); error ? reject(error) : resolve(); };
    const abort = () => finish(new PanError('CANCELLED'));
    if (signal?.aborted) { abort(); return; }
    signal?.addEventListener('abort', abort, { once: true });
    timer = setTimeout(() => finish(), ms);
  });
}

const TRAVERSE_ABORT_CODES = new Set([
  'CANCELLED', 'AUTH_REQUIRED', 'AUTH_FAILED', 'LOGIN_EXPIRED',
  'SHARE_EXPIRED', 'SHARE_NOT_FOUND', 'SHARE_PASSWORD_REQUIRED', 'SHARE_PASSWORD_INVALID',
]);

export async function traverseDirectoriesConcurrent(
  ctx,
  initialDirs,
  visitDir,
  { concurrency = 4, dirKeys = dir => [dir.id ?? dir.path], fileKey = null } = {},
) {
  active(ctx);
  const limit = Math.max(1, Math.trunc(concurrency) || 4);
  const seenDirs = new Set();
  const seenFiles = new Set();
  const files = [];
  let level = [];
  for (const dir of initialDirs) {
    const keys = dirKeys(dir).filter(Boolean);
    if (keys.some(key => seenDirs.has(key))) continue;
    for (const key of keys) seenDirs.add(key);
    level.push(dir);
  }
  while (level.length > 0) {
    active(ctx);
    const controller = new AbortController();
    const onAbort = () => controller.abort();
    if (ctx.signal?.aborted) throw new PanError('CANCELLED');
    ctx.signal?.addEventListener('abort', onAbort, { once: true });
    const slots = new Array(level.length);
    let cursor = 0;
    let firstError = null;
    const workerCount = Math.min(limit, level.length);
    try {
      await Promise.all(Array.from({ length: workerCount }, async () => {
        for (;;) {
          if (controller.signal.aborted || firstError) return;
          const index = cursor;
          if (index >= level.length) return;
          cursor += 1;
          try {
            slots[index] = await visitDir(level[index], controller.signal);
          } catch (error) {
            if (!firstError) firstError = error;
            if (TRAVERSE_ABORT_CODES.has(error?.code) || !controller.signal.aborted) {
              controller.abort();
            }
            return;
          }
        }
      }));
    } finally {
      ctx.signal?.removeEventListener('abort', onAbort);
    }
    if (ctx.signal?.aborted) throw new PanError('CANCELLED');
    if (firstError) throw firstError;
    const nextLevel = [];
    for (const slot of slots) {
      if (!slot) continue;
      for (const dir of slot.directories ?? []) {
        const keys = dirKeys(dir).filter(Boolean);
        if (keys.some(key => seenDirs.has(key))) continue;
        for (const key of keys) seenDirs.add(key);
        nextLevel.push(dir);
      }
      for (const item of slot.files ?? []) {
        if (fileKey) {
          const key = fileKey(item);
          if (key) {
            if (seenFiles.has(key)) continue;
            seenFiles.add(key);
          }
          files.push(item.entry ?? item);
        } else {
          files.push(item);
        }
      }
    }
    level = nextLevel;
  }
  return files;
}
