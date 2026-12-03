import { PanError, requireValue } from '../errors.js';
import { isRawJSON, stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { decodeUTF8, parseJSON } from '../values.js';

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

export async function requestJSON(ctx, url, options = {}) {
  const result = await ctx.http.request({ url, ...requestOptions(ctx, options) });
  const { body, ...rest } = result;
  return { ...rest, value: parseJSON(body) };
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
    else if (result.status < 200 || result.status >= 300) throw new PanError('UPSTREAM_HTTP');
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
